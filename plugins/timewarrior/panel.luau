--!nonstrict
-- Timewarrior panel — a start/stop toggle, workday progress ring, week/month/
-- year totals, editable per-day interval list with right-click context menu,
-- and a collapsible daily breakdown.
--
-- Publishes commands through "tw_cmd" and watches the service's consolidated
-- "tw_snapshot" and "tw_action" state keys.

local duration = require("./lib/duration.luau")
local formats = require("./lib/formats.luau")
local overtime = require("./lib/overtime.luau")

local panelIsOpen = false

local summary = { week = "0:00", month = "0:00", year = "0:00", days = {} }
local status = { active = false, duration = "", today = "0:00", since = "", closed = 0 }
local intervals = {}
local action = nil

local cmdNonce = 0
local pendingToggle = nil
local pendingSettleSince = nil
local SETTLE_MS = 3000
local EDIT_TIMEOUT_MS = 10000
local DELETE_TIMEOUT_MS = 10000
local pendingEdit = nil
local breakdownExpanded = false
local editing = nil
local revealed = nil
local pendingDelete = nil
-- Tracked by immutable { startEpoch, endEpoch } so deleting a non-oldest
-- interval is never confused by positional @id renumbering.
local deleting = nil
local fadingDelete = nil
local deleteFadeDurationMs = 240
local selectedDate = nil
local render

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function currentFormat()
  return formats.get("panel_time_format")
end

local BUSY_STATES = {
  start = { text = "Starting…", glyph = "player-play", variant = "primary" },
  stop = { text = "Stopping…", glyph = "player-stop", variant = "destructive" },
  sync = { text = "Syncing…", glyph = "refresh", variant = "secondary" },
  modify = { text = "Saving…", glyph = "pencil", variant = "secondary" },
  delete = { text = "Deleting…", glyph = "trash", variant = "secondary" },
}

local spinAngle = 0
local spinElapsedMs = 0
local SPIN_INTERVAL_MS = 100
local SPIN_STEP_DEG = 30
local BUSY_GLYPH_FRAMES = { "hourglass-empty", "hourglass-low", "hourglass-high", "hourglass" }
local BUSY_GLYPH_INTERVAL_MS = 200
local glyphFrame = 1
local glyphElapsedMs = 0

local function syncBusy()
  return action ~= nil and action.action == "sync" and action.running == true
end

local function animationActive()
  if not panelIsOpen or not animationsEnabled() then
    return false
  end
  local actionBusy = action ~= nil and action.running == true
  return actionBusy or deleting ~= nil or fadingDelete ~= nil
end

local function hasPendingTimeout()
  return panelIsOpen and (
    pendingSettleSince ~= nil
    or pendingEdit ~= nil
    or deleting ~= nil
  )
end

local function checkTimeouts()
  local now = noctalia.nowMs()
  local changed = false
  if pendingSettleSince ~= nil and now - pendingSettleSince >= SETTLE_MS then
    pendingToggle = nil
    pendingSettleSince = nil
    changed = true
  end
  if pendingEdit ~= nil and now - pendingEdit.since >= EDIT_TIMEOUT_MS then
    pendingEdit = nil
    changed = true
  end
  if deleting ~= nil and now - deleting.since >= DELETE_TIMEOUT_MS then
    deleting = nil
    changed = true
  end
  return changed
end

local function spinningRefreshGlyph(size, color)
  return ui.glyph({
    name = "refresh",
    size = size,
    color = color,
    rotation = animationsEnabled() and spinAngle or nil,
  })
end

local function buttonGlyphForBusy(busy)
  if busy.glyph == "refresh" then
    return animationsEnabled() and ui.glyph({ name = "refresh", rotation = spinAngle }) or "refresh"
  end
  if not animationsEnabled() then
    return busy.glyph
  end
  return BUSY_GLYPH_FRAMES[glyphFrame]
end

local function toggle()
  local active = status.active == true
  local busy = nil
  if action ~= nil and action.running == true then
    busy = BUSY_STATES[action.action]
  end

  local label = busy and busy.text or (active and "Stop" or "Start")
  if busy ~= nil and action.action == "sync" and pendingToggle ~= nil then
    label = (pendingToggle == "start" and "Started" or "Stopped") .. " · Syncing…"
  elseif busy == nil and pendingToggle ~= nil then
    label = pendingToggle == "start" and "Started" or "Stopped"
  end
  local targetActive = active
  if pendingToggle ~= nil then
    targetActive = pendingToggle == "start"
  end
  local buttonBusy = busy ~= nil or pendingToggle ~= nil

  local glyph = busy and buttonGlyphForBusy(busy) or (targetActive and "player-stop" or "player-play")

  return ui.column({ gap = 4 }, {
    ui.row({ gap = 6, align = "center" }, {
      ui.button({
        text = label,
        glyph = glyph,
        glyphSize = 18,
        variant = busy and busy.variant or (targetActive and "destructive" or "primary"),
        enabled = not buttonBusy,
        height = 44,
        flexGrow = 1,
        tooltip = buttonBusy and label or (active and "Stop tracking" or "Start tracking"),
        onClick = "onToggle",
      }),
    }),
    ui.row({ justify = "center", visible = action ~= nil and (action.message or "") ~= "" }, {
      ui.label({
        text = action and action.message or "",
        fontSize = 11,
        color = "error",
        maxLines = 2,
      }),
    }),
  })
end

local function sendCommand(cmd)
  cmdNonce += 1
  cmd.n = `{noctalia.nowMs()}-{cmdNonce}`
  noctalia.state.set("tw_cmd", cmd)
end

local PANEL_PADDING = 12
local TIME_FONT_SIZE = 13

local function todayDate()
  return noctalia.formatTime("%Y-%m-%d", math.floor(noctalia.nowMs() / 1000))
end

local function activeDate()
  return selectedDate or todayDate()
end

local function sameInterval(a, b)
  return a ~= nil and b ~= nil and a.startEpoch == b.startEpoch and a.endEpoch == b.endEpoch
end

local function findIntervalByEpoch(date, target, source)
  for _, row in ipairs((source or intervals)[date] or {}) do
    if sameInterval(row, target) then
      return row
    end
  end
  return nil
end

local function secondsPrecision()
  return noctalia.getConfig("interval_precision") == "seconds"
end

local function clockText(epoch)
  if epoch == nil then
    return ""
  end
  return noctalia.formatTime(secondsPrecision() and "%H:%M:%S" or "%H:%M", epoch)
end

local function normalizedClockText(value)
  local hour, minute, second = value:match("^(%d%d?):(%d%d):(%d%d)$")
  if hour == nil then
    hour, minute = value:match("^(%d%d?):(%d%d)$")
    second = "00"
  end
  if hour == nil then
    return nil
  end
  local h, m, s = tonumber(hour), tonumber(minute), tonumber(second)
  if h == nil or m == nil or s == nil or h > 23 or m > 59 or s > 59 then
    return nil
  end
  if secondsPrecision() then
    return string.format("%02d:%02d:%02d", h, m, s)
  end
  return string.format("%02d:%02d", h, m)
end

local function breakdownTitle()
  local days = math.floor(tonumber(noctalia.getConfig("breakdown_days")) or 14)
  return `Last {days} days`
end

local function breakdownHeading()
  return ui.row({
    gap = 6,
    align = "center",
    paddingV = 2,
    tooltip = breakdownExpanded and "Collapse daily breakdown" or "Expand daily breakdown",
    onClick = function()
      breakdownExpanded = not breakdownExpanded
      render()
    end,
  }, {
    ui.glyph({
      name = breakdownExpanded and "chevron-down" or "chevron-right",
      size = 14,
      color = "on_surface_variant",
    }),
    ui.label({ text = breakdownTitle(), fontSize = 14, fontWeight = "bold", flexGrow = 1 }),
  })
end

local function timeCellWidth()
  return secondsPrecision() and 104 or 84
end

local function startDeleting(row)
  pendingDelete = nil
  revealed = nil
  editing = nil
  deleting = {
    startEpoch = row.startEpoch,
    endEpoch = row.endEpoch,
    date = activeDate(),
    row = row,
    since = noctalia.nowMs(),
  }
  action = { action = "delete", running = true, message = "" }
  sendCommand({ action = "delete", id = row.id })
  render()
end

local function openIntervalMenu(row)
  panel.openContextMenu({
    items = {
      { kind = "header", label = `Interval @{row.id}` },
      { id = "edit-start", label = "Edit start time" },
      { id = "edit-end", label = "Edit end time", enabled = not row.open },
      { kind = "separator" },
      { id = "delete", label = "Delete interval" },
    },
    onActivate = "onIntervalMenuAction",
    context = tostring(row.id),
  })
end

function onIntervalMenuAction(actionId, intervalIdStr)
  local targetId = tonumber(intervalIdStr)
  if targetId == nil then
    return
  end
  local targetRow = nil
  for _, row in ipairs(intervals[activeDate()] or {}) do
    if row.id == targetId then
      targetRow = row
      break
    end
  end
  if targetRow == nil then
    return
  end
  if actionId == "edit-start" then
    editing = { id = targetRow.id, field = "start" }
    pendingDelete = nil
    revealed = nil
    render()
  elseif actionId == "edit-end" and not targetRow.open then
    editing = { id = targetRow.id, field = "end" }
    pendingDelete = nil
    revealed = nil
    render()
  elseif actionId == "delete" then
    revealed = targetRow.id
    pendingDelete = targetRow.id
    editing = nil
    render()
  end
end

local function timeCell(row, field, value)
  local cellWidth = timeCellWidth()
  if pendingEdit ~= nil and sameInterval(row, pendingEdit) and pendingEdit.field == field then
    value = pendingEdit.value
  end
  if editing ~= nil and editing.id == row.id and editing.field == field then
    local boundaryEpoch = field == "start" and row.startEpoch or row.endEpoch
    local boundaryDate = boundaryEpoch ~= nil and noctalia.formatTime("%Y-%m-%d", boundaryEpoch) or activeDate()
    return ui.row({ gap = 2, align = "center" }, {
      ui.input({
        key = `edit-{field}-{row.id}-{row.startEpoch}`,
        value = value,
        width = cellWidth,
        fontSize = TIME_FONT_SIZE,
        focus = true,
        selectAll = true,
        submitOnEnter = true,
        onSubmit = function(entered)
          editing = nil
          pendingEdit = {
            id = row.id,
            startEpoch = row.startEpoch,
            endEpoch = row.endEpoch,
            field = field,
            value = entered,
            since = noctalia.nowMs(),
          }
          sendCommand({
            action = "modify",
            field = field,
            id = row.id,
            value = entered,
            boundaryDate = boundaryDate,
          })
          render()
        end,
      }),
      ui.button({
        glyph = "x",
        variant = "ghost",
        width = 20,
        height = 20,
        glyphSize = 11,
        tooltip = "Cancel",
        onClick = function()
          editing = nil
          render()
        end,
      }),
    })
  end

  return ui.row({
    key = `show-{field}-{row.id}-{row.startEpoch}`,
    width = cellWidth,
    justify = "center",
    padding = 3,
    tooltip = `Click to edit {field} time`,
    onClick = function()
      editing = { id = row.id, field = field }
      pendingDelete = nil
      render()
    end,
  }, {
    ui.label({ text = value, fontSize = TIME_FONT_SIZE }),
  })
end

local function intervalRow(row, fmt, options)
  options = options or {}
  local isDeleting = options.deleting == true
  local opacity = options.opacity or 1
  local toggleReveal = function()
    revealed = if revealed == row.id then nil else row.id
    pendingDelete = nil
    render()
  end

  local children = {
    ui.button({
      text = `@{row.id}`,
      variant = "ghost",
      width = 44,
      height = 26,
      fontSize = 11,
      contentAlign = "end",
      tooltip = "Click to reveal delete · Right-click for actions",
      onClick = toggleReveal,
      onRightClick = function()
        openIntervalMenu(row)
      end,
    }),
    timeCell(row, "start", clockText(row.startEpoch)),
    ui.label({ text = "→", fontSize = 12, color = "on_surface_variant" }),
  }

  if row.open then
    table.insert(children, ui.row({ width = timeCellWidth(), justify = "center" }, {
      ui.label({ text = "running", fontSize = TIME_FONT_SIZE, color = "primary" }),
    }))
  else
    table.insert(children, timeCell(row, "end", clockText(row.endEpoch)))
  end

  table.insert(children, ui.row({
    justify = "end",
    flexGrow = 1,
    padding = 3,
    tooltip = "Click to reveal delete",
    onClick = toggleReveal,
  }, {
    ui.label({ text = duration.format(row.duration, fmt), fontSize = 12 }),
  }))

  if isDeleting then
    table.insert(children, ui.row({ width = 22, height = 22, align = "center", justify = "center" }, {
      spinningRefreshGlyph(16, "on_surface_variant"),
    }))
  elseif revealed ~= row.id then
    table.insert(children, ui.row({ width = 22 }, {}))
  elseif pendingDelete == row.id then
    table.insert(children, ui.button({
      glyph = "trash",
      variant = "destructive",
      controlSize = "sm",
      glyphSize = 12,
      tooltip = `Delete interval @{row.id} — this cannot be undone`,
      onClick = function()
        startDeleting(row)
      end,
    }))
    table.insert(children, ui.button({
      glyph = "x",
      variant = "ghost",
      width = 22,
      height = 22,
      glyphSize = 11,
      tooltip = "Keep it",
      onClick = function()
        pendingDelete = nil
        revealed = nil
        render()
      end,
    }))
  else
    table.insert(children, ui.button({
      glyph = "trash",
      variant = "ghost",
      width = 22,
      height = 22,
      glyphSize = 11,
      tooltip = "Delete interval",
      onClick = function()
        pendingDelete = row.id
        editing = nil
        render()
      end,
    }))
  end

  local rowKey = `interval-{row.startEpoch}-{tostring(row.endEpoch or "open")}`
  return ui.row({ key = rowKey, gap = 6, align = "center", opacity = opacity }, children)
end

local function weekdayFor(date)
  for _, day in ipairs(summary.days or {}) do
    if day.date == date then
      return day.dow or ""
    end
  end
  local rows = intervals[date]
  if rows ~= nil and rows[1] ~= nil then
    return noctalia.formatTime("%a", rows[1].startEpoch)
  end
  return ""
end

local function editHint()
  local family = noctalia.getConfig("italic_font_family")
  local label = {
    text = "click a time to edit",
    fontSize = 10,
    color = "on_surface_variant",
  }
  if family ~= nil and family ~= "" then
    label.fontFamily = family
  end

  return ui.row({ gap = 3, align = "center" }, {
    ui.glyph({ name = "pencil", size = 10, color = "on_surface_variant" }),
    ui.label(label),
  })
end

local function intervalSection(fmt)
  local date = activeDate()
  local isToday = date == todayDate()
  local rows = intervals[date] or {}
  local visibleRows = {}
  for _, row in ipairs(rows) do
    table.insert(visibleRows, { row = row })
  end
  if fadingDelete ~= nil and fadingDelete.date == date then
    if findIntervalByEpoch(date, fadingDelete.row, intervals) == nil then
      table.insert(visibleRows, {
        row = fadingDelete.row,
        opacity = math.max(0, 1 - fadingDelete.elapsedMs / deleteFadeDurationMs),
      })
    end
  end
  local weekday = weekdayFor(date)

  local headingChildren = {
    ui.label({
      text = isToday and "Today" or (weekday ~= "" and `{weekday} {date}` or date),
      fontSize = 14,
      fontWeight = "bold",
      flexGrow = 1,
    }),
    editHint(),
  }
  if not isToday then
    table.insert(headingChildren, ui.button({
      text = "Today",
      glyph = "arrow-back-up",
      variant = "ghost",
      controlSize = "sm",
      onClick = function()
        selectedDate = nil
        editing = nil
        pendingDelete = nil
        revealed = nil
        render()
      end,
    }))
  end
  local heading = ui.row({ align = "center", gap = 6 }, headingChildren)

  local children = { heading }
  if #visibleRows == 0 then
    table.insert(children, ui.label({
      text = isToday and "Nothing tracked today" or "Nothing tracked that day",
      color = "on_surface_variant",
      fontSize = 13,
    }))
  else
    for _, entry in ipairs(visibleRows) do
      local row = entry.row
      local isDeleting = deleting ~= nil and deleting.date == date and sameInterval(row, deleting)
      table.insert(children, intervalRow(row, fmt, {
        deleting = isDeleting,
        opacity = entry.opacity,
      }))
    end
  end

  return ui.column({ gap = 4 }, children)
end

local function statContext(kind)
  local now = math.floor(noctalia.nowMs() / 1000)
  if kind == "week" then
    return noctalia.formatTime("%V", now)
  elseif kind == "month" then
    return noctalia.formatTime("%b", now)
  end
  return noctalia.formatTime("%Y", now)
end

local function statBox(label, kind, value)
  local context = statContext(kind)
  return ui.column({
    flexGrow = 1,
    gap = 2,
    align = "center",
    padding = 10,
    fill = "surface_container",
    radius = 8,
  }, {
    ui.label({ text = value, fontSize = 18, fontWeight = "bold" }),
    ui.label({
      text = context ~= "" and `{label} ({context})` or label,
      fontSize = 12,
      color = "on_surface_variant",
    }),
  })
end

local function dayRow(day, fmt)
  local date = day.date or ""
  local selected = date == activeDate()
  return ui.row({
    key = `day-{date}`,
    justify = "space_between",
    align = "center",
    padding = 3,
    radius = 6,
    fill = selected and "surface_container" or "#00000000",
    onClick = function()
      selectedDate = if selectedDate == date or date == todayDate() then nil else date
      editing = nil
      pendingDelete = nil
      revealed = nil
      render()
    end,
  }, {
    ui.row({ align = "center", gap = 6 }, {
      ui.label({
        text = (day.dow or "") .. " " .. date,
        color = selected and "on_surface" or "on_surface_variant",
        fontSize = 13,
      }),
      ui.row({
        visible = date == todayDate(),
        fill = "primary/0.18",
        radius = 5,
        paddingH = 5,
        paddingV = 1,
      }, {
        ui.label({ text = "TODAY", fontSize = 9, fontWeight = "bold", color = "primary" }),
      }),
    }),
    ui.label({ text = duration.format(day.duration, fmt), fontSize = 13, color = overtime.color(day.duration) }),
  })
end

local function syncButton()
  if noctalia.getConfig("sync_enabled") ~= true and not syncBusy() then
    return nil
  end

  local busy = syncBusy()
  return ui.button({
    glyph = (busy and animationsEnabled())
      and ui.glyph({ name = "refresh", rotation = spinAngle })
      or "refresh",
    variant = "ghost",
    controlSize = "sm",
    enabled = not busy,
    tooltip = busy and "Syncing…" or "Sync now",
    onClick = "onSync",
  })
end

local function workdayProgressRing()
  local todayMinutes = overtime.totalMinutes(status.today) or 0
  if status.active ~= true and todayMinutes <= 0 then
    return nil
  end
  local thresholdHours = math.max(1, tonumber(noctalia.getConfig("overtime_hours")) or 7)
  local progress = math.clamp(todayMinutes / (thresholdHours * 60), 0, 1)
  local ringColor = overtime.isOvertime(status.today)
    and (noctalia.getConfig("label_overtime_color") or "error")
    or "primary"
  local todayText = duration.format(status.today or "0:00", currentFormat())
  return ui.row({
    width = 28,
    height = 28,
    align = "center",
    justify = "center",
    tooltip = `Today: {todayText} / {thresholdHours}h`,
  }, {
    ui.ring({
      progress = progress,
      fill = ringColor,
      track = "outline_variant/0.4",
      thickness = 2.5,
      width = 20,
      height = 20,
    }),
  })
end

local function header()
  local active = status.active == true
  local children = {
    ui.image({
      path = "assets/timewarrior-logo.svg",
      width = 34,
      height = 34,
      fit = "contain",
    }),
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.label({ text = "Timewarrior", fontSize = 16, fontWeight = "bold" }),
      ui.label({
        text = active and ("Tracking for " .. duration.format(status.duration, currentFormat())) or "Not tracking",
        fontSize = 11,
        color = active and "primary" or "on_surface_variant",
      }),
    }),
  }

  local ring = workdayProgressRing()
  if ring ~= nil then
    table.insert(children, ring)
  end
  local syncBtn = syncButton()
  if syncBtn ~= nil then
    table.insert(children, syncBtn)
  end
  table.insert(children, ui.button({
    glyph = "settings",
    variant = "ghost",
    controlSize = "sm",
    tooltip = "Plugin settings",
    onClick = "onSettings",
  }))

  return ui.row({ gap = 8, align = "center" }, children)
end

render = function()
  if not panelIsOpen then
    return
  end
  panel.setNeedsFrameTick(animationActive())
  panel.setWantsSecondTicks(hasPendingTimeout())

  local fmt = currentFormat()
  local content = {
    header(),
    toggle(),
    ui.row({ gap = 8 }, {
      statBox("Week", "week", duration.format(summary.week, formats.get("week_time_format"))),
      statBox("Month", "month", duration.format(summary.month, formats.get("month_time_format"))),
      statBox("Year", "year", duration.format(summary.year, formats.get("year_time_format"))),
    }),
    ui.separator({}),
    intervalSection(fmt),
    ui.separator({}),
    breakdownHeading(),
  }

  local days = summary.days or {}
  if breakdownExpanded and #days > 0 then
    local rows = {}
    for _, day in ipairs(days) do
      table.insert(rows, dayRow(day, fmt))
    end
    local configuredDays = math.floor(tonumber(noctalia.getConfig("breakdown_days")) or 14)
    if configuredDays <= 14 then
      table.insert(content, ui.column({ gap = 4 }, rows))
    else
      table.insert(content, ui.scroll({ flexGrow = 1, gap = 4 }, rows))
    end
  elseif breakdownExpanded then
    table.insert(content, ui.label({ text = "No tracked time in this window", color = "on_surface_variant", fontSize = 13 }))
  end

  panel.render(ui.column({
    gap = 8,
    padding = PANEL_PADDING,
  }, content))
end

local function applySnapshot(snap)
  if type(snap) ~= "table" then
    return
  end
  if type(snap.status) == "table" then
    status = snap.status
    if (pendingToggle == "start" and status.active == true)
      or (pendingToggle == "stop" and status.active == false)
    then
      pendingToggle = nil
      pendingSettleSince = nil
    end
  end
  if type(snap.summary) == "table" then
    summary = snap.summary
  end
  if type(snap.intervals) == "table" then
    local nextIntervals = snap.intervals
    if pendingEdit ~= nil then
      local target = normalizedClockText(pendingEdit.value)
      if target ~= nil then
        for _, rows in pairs(nextIntervals) do
          for _, row in ipairs(rows) do
            local epoch = pendingEdit.field == "start" and row.startEpoch or row.endEpoch
            if row.id == pendingEdit.id and epoch ~= nil and clockText(epoch) == target then
              pendingEdit = nil
              break
            end
          end
          if pendingEdit == nil then
            break
          end
        end
      end
    end
    if deleting ~= nil and findIntervalByEpoch(deleting.date, deleting, nextIntervals) == nil then
      if animationsEnabled() then
        fadingDelete = { date = deleting.date, row = deleting.row, elapsedMs = 0 }
      end
      deleting = nil
    end
    intervals = nextIntervals
  end
end

noctalia.state.watch("tw_snapshot", function(snap)
  applySnapshot(snap)
  render()
end)

noctalia.state.watch("tw_action", function(val)
  if type(val) ~= "table" then
    return
  end
  action = val
  if val.running == true then
    pendingSettleSince = nil
  elseif pendingToggle ~= nil and pendingSettleSince == nil then
    pendingSettleSince = noctalia.nowMs()
  end
  if (val.action == "start" or val.action == "stop") and val.running ~= true and val.success == false then
    pendingToggle = nil
    pendingSettleSince = nil
  end
  if val.action == "modify" and val.running ~= true and val.success == false then
    pendingEdit = nil
  end
  if deleting ~= nil and val.action == "delete" and val.running ~= true then
    if val.success == true and animationsEnabled() and findIntervalByEpoch(deleting.date, deleting, intervals) == nil then
      fadingDelete = { date = deleting.date, row = deleting.row, elapsedMs = 0 }
    end
    deleting = nil
  end
  render()
end)

function onConfigChanged()
  render()
end

function onOpen(context)
  panelIsOpen = true
  applySnapshot(noctalia.state.get("tw_snapshot"))
  local currentAction = noctalia.state.get("tw_action")
  action = type(currentAction) == "table" and currentAction or nil

  editing = nil
  pendingEdit = nil
  breakdownExpanded = false
  if action == nil or action.running ~= true then
    pendingToggle = nil
  end
  pendingSettleSince = nil
  pendingDelete = nil
  revealed = nil
  deleting = nil
  fadingDelete = nil
  selectedDate = nil
  if type(context) == "string" and context:match("^%d%d%d%d%-%d%d%-%d%d$") then
    selectedDate = context
  end
  render()
end

function onClose()
  panelIsOpen = false
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
end

function update()
  if not panelIsOpen then
    panel.setWantsSecondTicks(false)
    return
  end
  if checkTimeouts() then
    render()
  end
end

function onFrameTick(deltaMs)
  local changed = checkTimeouts()
  if not animationActive() then
    panel.setNeedsFrameTick(false)
    if changed then
      render()
    end
    return
  end

  local elapsed = tonumber(deltaMs) or SPIN_INTERVAL_MS
  if fadingDelete ~= nil then
    fadingDelete.elapsedMs += elapsed
    if fadingDelete.elapsedMs >= deleteFadeDurationMs then
      fadingDelete = nil
    end
    changed = true
  end
  if (action ~= nil and action.running == true) or deleting ~= nil then
    glyphElapsedMs += elapsed
    if glyphElapsedMs >= BUSY_GLYPH_INTERVAL_MS then
      glyphElapsedMs = glyphElapsedMs % BUSY_GLYPH_INTERVAL_MS
      glyphFrame = glyphFrame % #BUSY_GLYPH_FRAMES + 1
      changed = true
    end
    spinElapsedMs += elapsed
    if spinElapsedMs >= SPIN_INTERVAL_MS then
      spinElapsedMs = spinElapsedMs % SPIN_INTERVAL_MS
      spinAngle = (spinAngle + SPIN_STEP_DEG) % 360
      changed = true
    end
  end
  if changed then
    render()
  end
end

function onSettings()
  noctalia.openSettings()
end

function onSync()
  pendingToggle = nil
  action = { action = "sync", running = true, message = "" }
  render()
  sendCommand({ action = "sync" })
end

function onToggle()
  pendingToggle = status.active and "stop" or "start"
  action = { action = pendingToggle, running = true, message = "" }
  render()
  sendCommand({ action = "toggle" })
end
