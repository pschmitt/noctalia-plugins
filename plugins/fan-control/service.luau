--!nonstrict
-- Fan Control — headless [[service]] entry.
--
-- Fork of piero-93/thinkpad-fan, generalized past thinkpad_acpi to also drive
-- any fan exposed through the standard Linux hwmon PWM ABI (pwmN / pwmN_enable
-- / fanN_input under /sys/class/hwmon/hwmonN) — e.g. dell-smm-hwmon (Dell) or
-- gpdfan (GPD Pocket). All sysfs/procfs reads use noctalia.readFileAsync and
-- noctalia.systemStats() so idle polling spawns zero subprocesses.

-- Noctalia caps async work per plugin entry (4 file reads, 8 commands) and
-- across all plugins (32 commands). Beyond a cap the call returns false and
-- never runs its callback, which would leave a poll in flight forever. Queue
-- up to the per-entry cap and report a refused call as a failed one.
local function limitAsync(start, limit, refused)
  local active, head, tail = 0, 1, 0
  local waiting = {}
  local launch

  local function pump()
    while active < limit and head <= tail do
      local job = waiting[head]
      waiting[head] = nil
      head += 1
      launch(job[1], job[2], job[3])
    end
  end

  launch = function(target, callback, timeoutMs)
    active += 1
    local function done(...)
      active -= 1
      pump()
      callback(...)
    end
    if not start(target, done, timeoutMs) then
      done(refused())
    end
  end

  return function(target, callback, timeoutMs)
    tail += 1
    waiting[tail] = { target, callback, timeoutMs }
    pump()
  end
end

local runAsync = limitAsync(noctalia.runAsync, 8, function()
  return { exitCode = -1, stdout = "", stderr = "too many commands in flight" }
end)

local readFileAsync = limitAsync(function(path, callback)
  return noctalia.readFileAsync(path, callback)
end, 4, function()
  return nil, "too many reads in flight"
end)

local SYSFS_ROOT = noctalia.getenv("NOCTALIA_SYSFS_ROOT") or ""

local function bin(subst, fallback)
  if subst:find("@", 1, true) then
    return fallback
  end
  return subst
end

local BUSCTL_BIN = bin("@busctl@", "busctl")
local POWERPROFILESCTL_BIN = bin("@powerprofilesctl@", "powerprofilesctl")

local SNAPSHOT = "fan.snapshot"
local COMMAND = "fan.command"

local THINKPAD_FAN_PATH = SYSFS_ROOT .. "/proc/acpi/ibm/fan"
local HWMON_ROOT = SYSFS_ROOT .. "/sys/class/hwmon"
local LOADAVG_PATH = SYSFS_ROOT .. "/proc/loadavg"
local KNOWN_HWMON_NAMES = { dell_smm = true, gpdfan = true }
local MAX_HWMON_CHANNELS = 8

local FAST_POLL_MS = 2500
local WRITE_TIMEOUT_MS = 4000
local READ_TIMEOUT_MS = 4000

local POWER_PROFILES = {
  ["power-saver"] = true,
  balanced = true,
  performance = true,
}

local function trim(s)
  return noctalia.string.trim(s or "")
end

local function readFilesAsync(paths, cb)
  local remaining = #paths
  local results = {}
  if remaining == 0 then
    cb(results)
    return
  end
  for i, path in ipairs(paths) do
    readFileAsync(path, function(contents, _err)
      results[i] = contents
      remaining -= 1
      if remaining == 0 then
        cb(results)
      end
    end)
  end
end

local function parseCpuOnline(raw)
  if type(raw) ~= "string" or raw == "" then
    return nil
  end
  local count = 0
  for part in trim(raw):gmatch("[^,]+") do
    local a, b = part:match("^(%d+)%-(%d+)$")
    if a and b then
      count += math.max(0, tonumber(b) - tonumber(a) + 1)
    elseif part:match("^%d+$") then
      count += 1
    end
  end
  return count > 0 and count or nil
end

-- ── Runtime state ────────────────────────────────────────────────────────────

local panelOpen = false
local suspended = false
local configGen = 0

local backend = nil
local hwmonDir = nil
local hwmonChannels = {}
local hwmonMaxMode = nil
local detecting = false
local detected = false
local pollInFlight = false

local snapshot = {
  backend = "none",
  available = false,
  temp = 0,
  mode = "auto",
  level = "auto",
  percent = 0,
  rpm = 0,
  fanCount = 0,
  fans = {},
  loadAvg = { one = 0, five = 0, fifteen = 0 },
  cpuCount = 0,
  powerProfile = "",
}

-- Read CPU count once at startup via sysfs.
readFileAsync(SYSFS_ROOT .. "/sys/devices/system/cpu/online", function(raw, _err)
  local count = parseCpuOnline(raw)
  if count then
    snapshot.cpuCount = count
  end
end)

local function thermalZoneName()
  local z = noctalia.getConfig("thermal_zone")
  if type(z) ~= "string" or z == "" then
    return "thermal_zone0"
  end
  return trim(z):gsub("/+$", ""):match("[^/]+$") or "thermal_zone0"
end

local function thermalPath()
  return SYSFS_ROOT .. "/sys/class/thermal/" .. thermalZoneName() .. "/temp"
end

local function extraHwmonName()
  local extra = trim(noctalia.getConfig("hwmon_name") or "")
  return extra ~= "" and extra or nil
end

local function publish()
  local fansCopy = {}
  for i, f in ipairs(snapshot.fans) do
    fansCopy[i] = { pwm = f.pwm, enable = f.enable, rpm = f.rpm }
  end
  noctalia.state.set(SNAPSHOT, {
    backend = snapshot.backend,
    available = snapshot.available,
    controlMode = noctalia.getConfig("alt_mode") == true and "power-profile" or "direct",
    temp = snapshot.temp,
    mode = snapshot.mode,
    level = snapshot.level,
    percent = snapshot.percent,
    rpm = snapshot.rpm,
    fanCount = snapshot.fanCount,
    fans = fansCopy,
    loadAvg = {
      one = snapshot.loadAvg.one,
      five = snapshot.loadAvg.five,
      fifteen = snapshot.loadAvg.fifteen,
    },
    cpuCount = snapshot.cpuCount,
    powerProfile = snapshot.powerProfile,
  })
end

-- ── ThinkPad (thinkpad_acpi) backend ─────────────────────────────────────────

local function thinkpadModeAndPercent(level)
  if level == "auto" then
    return "auto", 0
  elseif level == "disengaged" then
    return "full", 100
  end
  local n = tonumber(level)
  if n then
    return "manual", math.floor(n * 100 / 7 + 0.5)
  end
  return "auto", 0
end

local function thinkpadLevelFromPercent(percent)
  return tostring(math.clamp(math.floor(percent * 7 / 100 + 0.5), 0, 7))
end

local function parseThinkpad(content)
  if not content or content == "" then
    snapshot.available = false
    return
  end
  snapshot.available = true
  for line in content:gmatch("[^\n]+") do
    local rpm = line:match("^speed:%s*(%d+)")
    if rpm then
      snapshot.rpm = tonumber(rpm) or 0
      snapshot.fanCount = 1
      snapshot.fans = { { rpm = snapshot.rpm } }
    end
    local level = line:match("^level:%s*(%S+)")
    if level then
      level = trim(level):lower()
      snapshot.level = level
      snapshot.mode, snapshot.percent = thinkpadModeAndPercent(level)
    end
  end
end

local function thinkpadWriteArgv(level)
  return {
    "/bin/sh",
    "-c",
    'printf "level %s\\n" "$1" > "$2"',
    "_",
    level,
    THINKPAD_FAN_PATH,
  }
end

-- ── hwmon (generic PWM) backend ──────────────────────────────────────────────

local function hwmonModeAndPercent(channels)
  local first = channels[1]
  if not first then
    return "auto", 0
  end
  if first.enable == 2 then
    return "auto", 0
  elseif first.enable == 0 then
    return "full", 100
  elseif first.enable == 1 and first.pwm == 255 then
    return hwmonMaxMode or "full", 100
  end
  return "manual", math.floor((first.pwm or 0) * 100 / 255 + 0.5)
end

local function hwmonWriteArgv(enable, pwmValue, selectedIndex)
  local script = 'en="$1"; pwm="$2"; dir="$3"; sel="$4"; shift 4; idx=0; for ch in "$@"; do idx=$((idx + 1)); printf "%s\\n" "$en" > "$dir/pwm${ch}_enable" || exit 1; if [ -n "$pwm" ] && { [ -z "$sel" ] || [ "$idx" = "$sel" ]; }; then printf "%s\\n" "$pwm" > "$dir/pwm${ch}" || exit 1; fi; done'
  local argv = {
    "/bin/sh",
    "-c",
    script,
    "_",
    tostring(enable),
    pwmValue ~= nil and tostring(pwmValue) or "",
    hwmonDir,
    selectedIndex ~= nil and tostring(selectedIndex) or "",
  }
  for _, chan in ipairs(hwmonChannels) do
    table.insert(argv, tostring(chan))
  end
  return argv
end

-- ── Backend detection (pure Luau, zero shell interpolation) ──────────────────

local function runDetect(gen, cb)
  if detecting then
    return
  end
  detecting = true
  readFileAsync(THINKPAD_FAN_PATH, function(raw, _err)
    if gen ~= configGen then
      return
    end
    if raw and raw ~= "" then
      backend = "thinkpad"
      hwmonDir = nil
      hwmonChannels = {}
      hwmonMaxMode = nil
      detecting = false
      detected = true
      snapshot.backend = backend
      cb()
      return
    end

    local entries = noctalia.listDir(HWMON_ROOT)
    if type(entries) ~= "table" or #entries == 0 then
      backend = "none"
      hwmonDir = nil
      hwmonChannels = {}
      hwmonMaxMode = nil
      detecting = false
      detected = true
      snapshot.backend = backend
      cb()
      return
    end

    table.sort(entries)
    local extra = extraHwmonName()
    local dirs = {}
    local namePaths = {}
    for _, entry in ipairs(entries) do
      if entry:match("^hwmon%d+$") then
        local d = HWMON_ROOT .. "/" .. entry
        table.insert(dirs, d)
        table.insert(namePaths, d .. "/name")
      end
    end

    readFilesAsync(namePaths, function(names)
      if gen ~= configGen then
        return
      end
      backend = "none"
      hwmonDir = nil
      hwmonChannels = {}
      hwmonMaxMode = nil

      for i = 1, #dirs do
        local content = names[i]
        local name = trim(content)
        if name ~= "" and (KNOWN_HWMON_NAMES[name] or (extra ~= nil and name == extra)) then
          local dir = dirs[i]
          local files = noctalia.listDir(dir) or {}
          local fileSet = {}
          for _, f in ipairs(files) do
            fileSet[f] = true
          end
          local chans = {}
          for ch = 1, MAX_HWMON_CHANNELS do
            if fileSet["pwm" .. tostring(ch)] then
              table.insert(chans, ch)
            end
          end
          if #chans > 0 then
            backend = "hwmon"
            hwmonDir = dir
            hwmonChannels = chans
            break
          end
        end
      end

      detecting = false
      detected = true
      snapshot.backend = backend
      cb()
    end)
  end)
end

-- ── Polling (coalesced single publish per tick) ──────────────────────────────

local function readPowerProfileAsync(gen, cb)
  if noctalia.getConfig("alt_mode") ~= true then
    cb()
    return
  end
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "net.hadess.PowerProfiles", "/net/hadess/PowerProfiles",
    "net.hadess.PowerProfiles", "ActiveProfile",
  }, function(res)
    if gen ~= configGen then
      return
    end
    local profile = res.exitCode == 0 and trim(res.stdout) or ""
    profile = profile:match('^s "([^"]*)"$') or profile
    if POWER_PROFILES[profile] then
      snapshot.powerProfile = profile
      cb()
      return
    end
    runAsync({ POWERPROFILESCTL_BIN, "get" }, function(res2)
      if gen ~= configGen then
        return
      end
      local fallback = res2.exitCode == 0 and trim(res2.stdout) or ""
      -- Preserve snapshot.powerProfile on transient read failure.
      if POWER_PROFILES[fallback] then
        snapshot.powerProfile = fallback
      end
      cb()
    end, READ_TIMEOUT_MS)
  end, READ_TIMEOUT_MS)
end

local function readTelemetryAndFan(gen, cb)
  local stats = SYSFS_ROOT == "" and noctalia.systemStats() or nil
  local customThermal = thermalZoneName() ~= "thermal_zone0"
  local needTempFile = customThermal or SYSFS_ROOT ~= "" or stats == nil or stats.cpu == nil or stats.cpu.tempC == nil
  local needLoadFile = SYSFS_ROOT ~= "" or stats == nil or stats.loadAvg == nil or #stats.loadAvg < 3

  if stats ~= nil then
    if not needTempFile and stats.cpu and stats.cpu.tempC ~= nil then
      snapshot.temp = math.floor(stats.cpu.tempC + 0.5)
    end
    if not needLoadFile and stats.loadAvg and #stats.loadAvg >= 3 then
      snapshot.loadAvg = {
        one = tonumber(stats.loadAvg[1]) or 0,
        five = tonumber(stats.loadAvg[2]) or 0,
        fifteen = tonumber(stats.loadAvg[3]) or 0,
      }
    end
  end

  local paths = {}
  local fanStartIdx = nil
  if backend == "thinkpad" then
    fanStartIdx = #paths + 1
    table.insert(paths, THINKPAD_FAN_PATH)
  elseif backend == "hwmon" and hwmonDir and #hwmonChannels > 0 then
    fanStartIdx = #paths + 1
    for _, chan in ipairs(hwmonChannels) do
      local s = tostring(chan)
      table.insert(paths, hwmonDir .. "/pwm" .. s)
      table.insert(paths, hwmonDir .. "/pwm" .. s .. "_enable")
      table.insert(paths, hwmonDir .. "/fan" .. s .. "_input")
    end
  end

  local tempIdx = nil
  if needTempFile then
    tempIdx = #paths + 1
    table.insert(paths, thermalPath())
  end
  local loadIdx = nil
  if needLoadFile then
    loadIdx = #paths + 1
    table.insert(paths, LOADAVG_PATH)
  end

  readFilesAsync(paths, function(files)
    if gen ~= configGen then
      return
    end
    if backend == "thinkpad" and fanStartIdx then
      parseThinkpad(files[fanStartIdx])
    elseif backend == "hwmon" and fanStartIdx then
      local channels = {}
      local maxRpm = 0
      for i = 1, #hwmonChannels do
        local base = fanStartIdx + (i - 1) * 3
        local pwm = tonumber(trim(files[base]))
        local enable = tonumber(trim(files[base + 1]))
        local rpm = tonumber(trim(files[base + 2])) or 0
        if rpm > maxRpm then
          maxRpm = rpm
        end
        table.insert(channels, { pwm = pwm, enable = enable, rpm = rpm })
      end
      if #channels == 0 then
        snapshot.available = false
      else
        snapshot.available = true
        snapshot.rpm = maxRpm
        snapshot.fanCount = #channels
        snapshot.fans = channels
        snapshot.mode, snapshot.percent = hwmonModeAndPercent(channels)
      end
    else
      snapshot.available = false
    end

    if tempIdx and files[tempIdx] then
      local raw = tonumber(trim(files[tempIdx]))
      if raw then
        snapshot.temp = math.floor(raw / 1000 + 0.5)
      end
    elseif needTempFile and stats ~= nil and stats.cpu and stats.cpu.tempC ~= nil then
      snapshot.temp = math.floor(stats.cpu.tempC + 0.5)
    end

    if loadIdx and files[loadIdx] then
      local loadOne, loadFive, loadFifteen = files[loadIdx]:match("^%s*(%S+)%s+(%S+)%s+(%S+)")
      if loadOne then
        snapshot.loadAvg = {
          one = tonumber(loadOne) or 0,
          five = tonumber(loadFive) or 0,
          fifteen = tonumber(loadFifteen) or 0,
        }
      end
    end

    cb()
  end)
end

local function poll()
  if suspended or pollInFlight then
    return
  end
  pollInFlight = true
  local myGen = configGen

  local function finish()
    if myGen ~= configGen then
      return
    end
    pollInFlight = false
    publish()
  end

  local function readAll()
    local pending = 2
    local function doneOne()
      pending -= 1
      if pending == 0 then
        finish()
      end
    end
    readPowerProfileAsync(myGen, doneOne)
    readTelemetryAndFan(myGen, doneOne)
  end

  if not detected then
    runDetect(myGen, readAll)
  else
    readAll()
  end
end

-- ── Commands from UI entries ─────────────────────────────────────────────────

local function runWrite(argv, onDone)
  runAsync(argv, function(res)
    if res.exitCode ~= 0 then
      noctalia.notifyError(noctalia.tr("notify.fan_error_title"), noctalia.tr("notify.fan_error_body"))
      noctalia.log("fan control write failed: " .. (res.stderr or ""))
    end
    onDone()
  end, WRITE_TIMEOUT_MS)
end

local function manualStartPercent()
  if backend == "hwmon" then
    local first = snapshot.fans[1]
    local pwm = first and tonumber(first.pwm)
    if pwm then
      return math.clamp(math.floor(pwm * 100 / 255 + 0.5), 0, 100)
    end
  end
  return 50
end

local function showModeOsd(mode, percent)
  if mode == "auto" then
    noctalia.osd.show("car-fan", noctalia.tr("mode.auto"))
  elseif mode == "full" then
    noctalia.osd.show("car-fan", noctalia.tr("mode.full"), { progress = 1.0 })
  else
    local pct = math.clamp(tonumber(percent) or 0, 0, 100)
    noctalia.osd.show("car-fan", tostring(pct) .. "%", { progress = pct / 100 })
  end
end

local function applyMode(mode, showOsd)
  if backend == "thinkpad" then
    local level
    if mode == "auto" then
      level = "auto"
      snapshot.percent = 0
    elseif mode == "full" then
      level = "disengaged"
      snapshot.percent = 100
    else
      snapshot.percent = manualStartPercent()
      level = thinkpadLevelFromPercent(snapshot.percent)
    end
    snapshot.level = level
    snapshot.mode = mode
    publish()
    if showOsd then
      showModeOsd(mode, snapshot.percent)
    end
    runWrite(thinkpadWriteArgv(level), poll)
  elseif backend == "hwmon" then
    snapshot.mode = mode
    if mode == "auto" then
      hwmonMaxMode = nil
      snapshot.percent = 0
      publish()
      if showOsd then
        showModeOsd("auto", 0)
      end
      runWrite(hwmonWriteArgv(2, nil, nil), poll)
    else
      hwmonMaxMode = mode
      snapshot.percent = mode == "manual" and manualStartPercent() or 100
      local pwmValue = math.floor(snapshot.percent * 255 / 100 + 0.5)
      for _, fan in ipairs(snapshot.fans) do
        fan.pwm = pwmValue
        fan.enable = 1
      end
      publish()
      if showOsd then
        showModeOsd(mode, snapshot.percent)
      end
      runWrite(hwmonWriteArgv(1, pwmValue, nil), poll)
    end
  end
end

local function applyPercent(percent, selectedIndex, showOsd)
  percent = math.clamp(math.floor(tonumber(percent) or 0), 0, 100)
  snapshot.mode = "manual"
  snapshot.percent = percent

  if backend == "thinkpad" then
    local level = thinkpadLevelFromPercent(percent)
    snapshot.level = level
    publish()
    if showOsd then
      showModeOsd("manual", percent)
    end
    runWrite(thinkpadWriteArgv(level), poll)
  elseif backend == "hwmon" then
    hwmonMaxMode = "manual"
    local pwmValue = math.clamp(math.floor(percent * 255 / 100 + 0.5), 0, 255)
    for i, fan in ipairs(snapshot.fans) do
      if selectedIndex == nil or i == selectedIndex then
        fan.pwm = pwmValue
      end
      fan.enable = 1
    end
    publish()
    if showOsd then
      showModeOsd("manual", percent)
    end
    runWrite(hwmonWriteArgv(1, pwmValue, selectedIndex), poll)
  end
end

local function applyPowerProfile(profile)
  if not POWER_PROFILES[profile] then
    return
  end
  snapshot.powerProfile = profile
  publish()
  runAsync({ POWERPROFILESCTL_BIN, "set", profile }, function(res)
    if res.exitCode ~= 0 then
      noctalia.notifyError(
        noctalia.tr("notify.power_profile_error_title"),
        noctalia.tr("notify.power_profile_error_body")
      )
      noctalia.log("power-profile change failed: " .. (res.stderr or ""))
    end
    poll()
  end, WRITE_TIMEOUT_MS)
end

local function applyPollInterval()
  local idleSec = math.max(1, tonumber(noctalia.getConfig("poll_interval")) or 10)
  noctalia.setUpdateInterval(panelOpen and FAST_POLL_MS or idleSec * 1000)
end

noctalia.state.watch(COMMAND, function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  if cmd.action == "panel_visible" then
    panelOpen = cmd.open == true
    applyPollInterval()
    if panelOpen then
      poll()
    end
    return
  end
  if noctalia.getConfig("alt_mode") == true then
    if cmd.action == "set_power_profile" then
      applyPowerProfile(cmd.profile)
    end
    return
  end
  if not detected or backend == "none" then
    return
  end
  if cmd.action == "set_mode" and (cmd.mode == "auto" or cmd.mode == "full" or cmd.mode == "manual") then
    applyMode(cmd.mode, cmd.showOsd == true)
  elseif cmd.action == "set_percent" then
    applyPercent(cmd.value, tonumber(cmd.index), cmd.showOsd == true)
  end
end)

function update()
  poll()
end

function onConfigChanged()
  configGen += 1
  pollInFlight = false
  detecting = false
  detected = false
  applyPollInterval()
  poll()
end

function onSuspend()
  suspended = true
end

function onResume()
  suspended = false
  configGen += 1
  pollInFlight = false
  poll()
end

applyPollInterval()
publish()
poll()
