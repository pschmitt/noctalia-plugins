--!nonstrict
-- Timewarrior poller — the headless [[service]] entry.
--
-- Calls the `timew` CLI directly and decodes its JSON export with Noctalia's
-- built-in JSON API. Publishes one consolidated "tw_snapshot" table per
-- refresh ({ status, summary, intervals }) so bar.luau and panel.luau run
-- their watchers at most once per poll, and reuses the single breakdown export
-- for today's status instead of running a duplicate `timew export :day`.
--
-- Owns starting, stopping, syncing, and editing/deleting intervals via commands
-- on "tw_cmd" and reports lifecycle status back on "tw_action".

local function trim(s)
  return noctalia.string.trim(s or "")
end

local function breakdownDays()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("breakdown_days")) or 14), 2, 62)
end

-- Anchor to local noon so 23h/25h DST transition days never shift the window
-- by a day.
local function localNoonEpoch(daysOffset)
  local t = os.date("*t")
  return os.time({
    year = t.year,
    month = t.month,
    day = t.day + (daysOffset or 0),
    hour = 12,
    min = 0,
    sec = 0,
  })
end

local function breakdownStartDate()
  return noctalia.formatTime("%Y-%m-%d", localNoonEpoch(-(breakdownDays() - 1)))
end

local function localDayStart(epoch)
  local t = os.date("*t", epoch)
  return os.time({ year = t.year, month = t.month, day = t.day, hour = 0, min = 0, sec = 0 })
end

local function nextLocalMidnight(epoch)
  local t = os.date("*t", epoch)
  return os.time({ year = t.year, month = t.month, day = t.day + 1, hour = 0, min = 0, sec = 0 })
end

local function pollMs()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 60), 2, 300) * 1000
end

local function databasePath()
  local configured = noctalia.string.trim(noctalia.getConfig("database_path") or "")
  if configured == "" then
    configured = noctalia.getenv("TIMEWARRIORDB") or "~/.config/timewarrior"
  end
  return noctalia.expandPath(configured)
end

local COMMAND = "tw_cmd"
local ACTION = "tw_action"
local SNAPSHOT = "tw_snapshot"

-- Last known good data, preserved on transient `timew` failures rather than
-- wiping the bar and panel to 0:00.
local lastStatus = { active = false, duration = "", today = "0:00", since = "", closed = 0 }
local lastSummary = { week = "0:00", month = "0:00", year = "0:00", days = {} }
local lastIntervals = {}

local tracking = false
local pending = nil
local syncing = false
local pollGeneration = 0
local actionNonce = 0
local runSync

local function runTimew(args, callback, timeoutMs)
  local argv = { "env", "TIMEWARRIORDB=" .. databasePath(), "timew" }
  for _, arg in ipairs(args) do
    table.insert(argv, arg)
  end
  local started = noctalia.runAsync(argv, callback, timeoutMs or 5000)
  if not started then
    callback({ exitCode = -1, stdout = "", stderr = "could not start timew" })
  end
end

local function runShellWithDb(command, callback, timeoutMs)
  local argv = { "env", "TIMEWARRIORDB=" .. databasePath(), "/bin/sh", "-c", command }
  local started = noctalia.runAsync(argv, callback, timeoutMs)
  if not started then
    callback({ exitCode = -1, stdout = "", stderr = "could not start command" })
  end
end

-- Timewarrior timestamps are UTC in YYYYMMDDTHHMMSSZ form. Convert them to a
-- Unix timestamp without a shell/date dependency (Howard Hinnant's civil-date
-- algorithm).
local function utcEpoch(timestamp)
  local year, month, day, hour, minute, second = timestamp:match("^(%d%d%d%d)(%d%d)(%d%d)T(%d%d)(%d%d)(%d%d)Z$")
  if not year then
    return nil
  end

  local y = tonumber(year)
  local m = tonumber(month)
  local d = tonumber(day)
  local h = tonumber(hour)
  local min = tonumber(minute)
  local s = tonumber(second)
  if not y or not m or not d or not h or not min or not s then
    return nil
  end

  if m <= 2 then
    y -= 1
  end
  local era = math.floor(y / 400)
  local yearOfEra = y - era * 400
  local monthOfYear = m + (m > 2 and -3 or 9)
  local dayOfYear = math.floor((153 * monthOfYear + 2) / 5) + d - 1
  local dayOfEra = yearOfEra * 365 + math.floor(yearOfEra / 4) - math.floor(yearOfEra / 100) + dayOfYear
  local daysSinceEpoch = era * 146097 + dayOfEra - 719468
  return daysSinceEpoch * 86400 + h * 3600 + min * 60 + s
end

local function formatDuration(seconds)
  local totalSeconds = math.max(0, math.floor(seconds or 0))
  return string.format("%d:%02d", math.floor(totalSeconds / 3600), math.floor(totalSeconds % 3600 / 60))
end

-- Returns nil on transient failure so callers keep the last known snapshot.
local function parseExport(result)
  if result.exitCode ~= 0 then
    noctalia.log("timew export failed: " .. trim(result.stderr))
    return nil
  end
  local decoded = noctalia.json.decode(result.stdout)
  if type(decoded) ~= "table" then
    noctalia.log("timew export returned invalid JSON")
    return nil
  end
  return decoded
end

-- Returns nil on transient failure; "No filtered data found" exits 0 and maps
-- cleanly to "0:00".
local function summaryTotal(result)
  if result.exitCode ~= 0 then
    noctalia.log("timew summary failed: " .. trim(result.stderr))
    return nil
  end
  local out = result.stdout or ""
  local lineEnd = #out
  while lineEnd > 0 and string.byte(out, lineEnd) <= 32 do
    lineEnd -= 1
  end
  local lineStart = lineEnd
  while lineStart > 0 do
    local byte = string.byte(out, lineStart)
    if byte == 10 or byte == 13 then
      break
    end
    lineStart -= 1
  end
  local last = trim(string.sub(out, lineStart + 1, lineEnd))
  local hours, minutes, seconds = last:match("^(%d+):(%d%d):(%d%d)$")
  if hours == nil then
    return formatDuration(0)
  end
  return formatDuration(tonumber(hours) * 3600 + tonumber(minutes) * 60 + tonumber(seconds))
end

-- Splits each interval across local midnight boundaries so a midnight-spanning
-- interval contributes only its post-midnight seconds to today (and its
-- pre-midnight seconds to yesterday), keeping bar `today` and panel `Today`
-- completely consistent.
local function computeBreakdownAndStatus(intervals, now)
  local todayDate = noctalia.formatTime("%Y-%m-%d", now)
  local todayStart = localDayStart(now)
  local tomorrowStart = nextLocalMidnight(now)
  local startDateCutoff = breakdownStartDate()

  local totals = {}
  local byDate = {}
  local openInterval = nil
  local openStartEpoch = nil
  local closedToday = 0

  for _, interval in ipairs(intervals) do
    local start = utcEpoch(interval.start or "")
    if start then
      local finishEpoch = utcEpoch(interval["end"] or "")
      local finish: number = if finishEpoch ~= nil then finishEpoch else now
      if finish < start then
        finish = start
      end

      -- Attribute duration to each local calendar day spanned by [start, finish].
      if finish == start then
        local date = noctalia.formatTime("%Y-%m-%d", start)
        if date >= startDateCutoff then
          local entry = totals[date] or { date = date, dow = noctalia.formatTime("%a", start), seconds = 0 }
          totals[date] = entry
        end
      else
        local cursor = start
        while cursor < finish do
          local nextMid = nextLocalMidnight(cursor)
          local segEnd = math.min(finish, nextMid)
          local date = noctalia.formatTime("%Y-%m-%d", cursor)
          if date >= startDateCutoff then
            local entry = totals[date] or { date = date, dow = noctalia.formatTime("%a", cursor), seconds = 0 }
            entry.seconds += (segEnd - cursor)
            totals[date] = entry
          end
          if nextMid <= cursor then
            break
          end
          cursor = segEnd
        end
      end

      if finishEpoch == nil then
        openInterval = interval
        openStartEpoch = start
      elseif finishEpoch >= todayStart and finishEpoch < tomorrowStart then
        closedToday += 1
      end

      local row = {
        id = tonumber(interval.id) or 0,
        startEpoch = start,
        endEpoch = finishEpoch,
        open = finishEpoch == nil,
        duration = formatDuration(finish - start),
      }
      local startDate = noctalia.formatTime("%Y-%m-%d", start)
      local rows = byDate[startDate] or {}
      table.insert(rows, row)
      byDate[startDate] = rows

      -- If an open interval started before midnight, also list it under today
      -- so the panel's Today view shows the running session.
      if finishEpoch == nil and startDate ~= todayDate then
        local todayRows = byDate[todayDate] or {}
        table.insert(todayRows, row)
        byDate[todayDate] = todayRows
      end
    end
  end

  for _, rows in pairs(byDate) do
    table.sort(rows, function(a, b)
      return a.startEpoch < b.startEpoch
    end)
  end

  local days = {}
  for _, entry in pairs(totals) do
    table.insert(days, {
      date = entry.date,
      dow = entry.dow,
      duration = formatDuration(entry.seconds),
    })
  end
  table.sort(days, function(a, b)
    return a.date > b.date
  end)

  local todaySeconds = totals[todayDate] and totals[todayDate].seconds or 0
  local isTracking = openInterval ~= nil
  local status = {
    active = isTracking,
    duration = (isTracking and openStartEpoch ~= nil) and formatDuration(math.max(0, now - openStartEpoch)) or "",
    today = formatDuration(todaySeconds),
    since = (isTracking and openStartEpoch ~= nil) and noctalia.formatTime("%H:%M", openStartEpoch) or "",
    closed = closedToday,
  }

  return status, days, byDate
end

-- Runs one breakdown export + three summary totals in parallel, guarded by a
-- generation counter so overlapping refreshes never cross-contaminate, and
-- publishes a single consolidated `tw_snapshot` when all four finish.
local function poll(onIntervalsRefreshed)
  pollGeneration += 1
  local gen = pollGeneration
  local remaining = 4

  local exportIntervals = nil
  local weekTotal = nil
  local monthTotal = nil
  local yearTotal = nil

  local function partDone()
    if gen ~= pollGeneration then
      return
    end
    remaining -= 1
    if remaining > 0 then
      return
    end

    local nextStatus = lastStatus
    local nextIntervals = lastIntervals
    local nextDays = lastSummary.days

    if exportIntervals ~= nil then
      local now = math.floor(noctalia.nowMs() / 1000)
      nextStatus, nextDays, nextIntervals = computeBreakdownAndStatus(exportIntervals, now)
    end

    local nextSummary = {
      week = weekTotal or lastSummary.week,
      month = monthTotal or lastSummary.month,
      year = yearTotal or lastSummary.year,
      days = nextDays,
    }

    lastStatus = nextStatus
    lastSummary = nextSummary
    lastIntervals = nextIntervals
    tracking = nextStatus.active == true

    noctalia.state.set(SNAPSHOT, {
      status = nextStatus,
      summary = nextSummary,
      intervals = nextIntervals,
    })

    if onIntervalsRefreshed ~= nil then
      onIntervalsRefreshed()
    end
  end

  runTimew({ "export", breakdownStartDate(), "-", "tomorrow" }, function(r)
    if gen ~= pollGeneration then
      return
    end
    exportIntervals = parseExport(r)
    partDone()
  end)

  runTimew({ "summary", ":week" }, function(r)
    if gen ~= pollGeneration then
      return
    end
    weekTotal = summaryTotal(r)
    partDone()
  end)

  runTimew({ "summary", ":month" }, function(r)
    if gen ~= pollGeneration then
      return
    end
    monthTotal = summaryTotal(r)
    partDone()
  end)

  runTimew({ "summary", ":year" }, function(r)
    if gen ~= pollGeneration then
      return
    end
    yearTotal = summaryTotal(r)
    partDone()
  end)
end

-- ── Starting, stopping, syncing ───────────────────────────────────────────

local function commandTimeoutMs()
  return (tonumber(noctalia.getConfig("command_timeout")) or 120) * 1000
end

local function configuredCommand(action)
  return trim(noctalia.getConfig(action == "stop" and "stop_command" or "start_command") or "")
end

local function publishAction(action, running, success, message)
  actionNonce += 1
  noctalia.state.set(ACTION, {
    n = `{noctalia.nowMs()}-{actionNonce}`,
    action = action,
    running = running,
    success = success,
    message = message or "",
  })
end

local function lastLine(text)
  local result = ""
  for line in trim(text):gmatch("[^\n]+") do
    local candidate = trim(line)
    if candidate ~= "" then
      result = candidate
    end
  end
  return result
end

local FAILURE_TEXT = {
  start = "Could not start tracking: ",
  stop = "Could not stop tracking: ",
  modify = "Could not change the interval: ",
  delete = "Could not delete the interval: ",
  sync = "Could not sync: ",
}

local function finishCommand(action, result)
  if action ~= "sync" then
    pending = nil
  end
  if result.exitCode == 0 then
    if (action == "modify" or action == "delete") and noctalia.getConfig("sync_after_changes") == true then
      poll(function()
        if not runSync(true) then
          publishAction(action, false, true, "")
        end
      end)
      return
    end
    if (action == "start" or action == "stop")
      and noctalia.getConfig("sync_after_changes") == true
      and runSync(true)
    then
      return
    end
    publishAction(action, false, true, "")
  else
    local message = lastLine(result.stderr or "")
    if message == "" then
      message = lastLine(result.stdout or "")
    end
    if message == "" then
      message = "exit code " .. tostring(result.exitCode)
    end
    noctalia.log("timewarrior " .. action .. " failed: " .. message)
    noctalia.notifyError("Timewarrior", (FAILURE_TEXT[action] or "Timewarrior failed: ") .. message)
    publishAction(action, false, false, message)
  end
  poll()
end

local function runCommand(action)
  if pending ~= nil or syncing then
    return
  end
  pending = action
  publishAction(action, true, nil, "")

  local custom = configuredCommand(action)
  local finish = function(result)
    finishCommand(action, result)
  end

  if custom == "" then
    runTimew({ action }, finish, commandTimeoutMs())
  else
    runShellWithDb(custom, finish, commandTimeoutMs())
  end
end

local function syncEnabled()
  return noctalia.getConfig("sync_enabled") == true
end

runSync = function(automatic)
  if syncing or pending ~= nil or (not automatic and not syncEnabled()) then
    return false
  end
  syncing = true
  publishAction("sync", true, nil, "")

  local command = trim(noctalia.getConfig("sync_command") or "")
  if command == "" then
    command = "timewsync"
  end

  runShellWithDb(command, function(result)
    syncing = false
    finishCommand("sync", result)
  end, commandTimeoutMs())
  return true
end

-- ── Editing & deleting intervals ──────────────────────────────────────────

local function normalizeTime(value)
  local hour, minute, second = value:match("^(%d%d?):(%d%d):(%d%d)$")
  if hour == nil then
    hour, minute = value:match("^(%d%d?):(%d%d)$")
    second = "00"
  end
  if hour == nil then
    return nil
  end
  local h, m, sec = tonumber(hour), tonumber(minute), tonumber(second)
  if h == nil or m == nil or sec == nil or h > 23 or m > 59 or sec > 59 then
    return nil
  end
  return string.format("%02d:%02d:%02d", h, m, sec)
end

local function resolveBoundaryDate(intervalId, field, explicitDate)
  if type(explicitDate) == "string" and explicitDate:match("^%d%d%d%d%-%d%d%-%d%d$") then
    return explicitDate
  end
  for _, rows in pairs(lastIntervals) do
    for _, row in ipairs(rows) do
      if row.id == intervalId then
        local epoch = field == "start" and row.startEpoch or row.endEpoch
        if epoch ~= nil then
          return noctalia.formatTime("%Y-%m-%d", epoch)
        end
      end
    end
  end
  return noctalia.formatTime("%Y-%m-%d", math.floor(noctalia.nowMs() / 1000))
end

local function modifyInterval(field, id, value, boundaryDate)
  if pending ~= nil or syncing then
    return
  end
  local intervalId = math.floor(tonumber(id) or 0)
  if field ~= "start" and field ~= "end" then
    return
  end
  if intervalId < 1 then
    return
  end

  local raw = trim(tostring(value or ""))
  local time = normalizeTime(raw)
  if time == nil then
    publishAction("modify", false, false, `"{raw}" is not a HH:MM time`)
    return
  end

  local date = resolveBoundaryDate(intervalId, field, boundaryDate)
  local timestamp = `{date}T{time}`
  pending = "modify"
  publishAction("modify", true, nil, "")
  runTimew({ "rc.confirmation=off", "modify", field, `@{intervalId}`, timestamp }, function(result)
    finishCommand("modify", result)
  end, commandTimeoutMs())
end

local function deleteInterval(id)
  if pending ~= nil or syncing then
    return
  end
  local intervalId = math.floor(tonumber(id) or 0)
  if intervalId < 1 then
    return
  end

  pending = "delete"
  publishAction("delete", true, nil, "")
  runTimew({ "rc.confirmation=off", "delete", `@{intervalId}` }, function(result)
    finishCommand("delete", result)
  end, commandTimeoutMs())
end

local function dispatch(cmd, showOsd)
  local action = cmd.action
  if action == "toggle" then
    action = tracking and "stop" or "start"
  end
  if action == "start" or action == "stop" then
    if showOsd and pending == nil and not syncing then
      if action == "start" then
        noctalia.osd.show("player-play", "Timewarrior: starting")
      else
        noctalia.osd.show("player-stop", "Timewarrior: stopping", { inactive = true })
      end
    end
    runCommand(action)
  elseif action == "modify" then
    modifyInterval(cmd.field, cmd.id, cmd.value, cmd.boundaryDate)
  elseif action == "delete" then
    deleteInterval(cmd.id)
  elseif action == "sync" then
    if showOsd and not syncing and pending == nil and syncEnabled() then
      noctalia.osd.show("refresh", "Timewarrior: syncing")
    end
    runSync(false)
  end
end

noctalia.state.watch(COMMAND, function(cmd)
  if type(cmd) == "table" then
    dispatch(cmd, false)
  end
end)

function onConfigChanged()
  noctalia.setUpdateInterval(pollMs())
  poll()
end

function onSuspend()
end

function onResume()
  poll()
end

function onIpc(event)
  dispatch({ action = event }, true)
end

noctalia.setUpdateInterval(pollMs())
poll()

function update()
  noctalia.setUpdateInterval(pollMs())
  poll()
end
