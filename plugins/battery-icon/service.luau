--!nonstrict
-- Battery icon poller — renders a small Material 3 Expressive-style PNG
-- (clipped charge level and percentage inside the battery body, plus a
-- terminal or charging bolt) via ImageMagick whenever the charge level,
-- power state, or relevant settings change.
--
-- The bar-widget ui.* framework has no overlay/z-stack primitive, and even
-- Noctalia's built-in "graphic" battery display places its percentage beside
-- the icon rather than inside it. A live-generated bitmap is the only way to
-- draw the number literally inside the shape.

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

local MAGICK_BIN = bin("@magick@", "magick")
local FONT_PATH = bin("@font@", "DejaVu-Sans-Bold")
local PKEXEC_BIN = bin("@pkexec@", "pkexec")
local POWERPROFILESCTL_BIN = bin("@powerprofilesctl@", "powerprofilesctl")
local RYZENADJ_TDP_BIN = bin("@ryzenadj_tdp@", "ryzenadj-tdp")
local BUSCTL_BIN = bin("@busctl@", "busctl")
local SYSTEMCTL_BIN = bin("@systemctl@", "systemctl")
local SYSTEMD_INHIBIT_BIN = bin("@systemd_inhibit@", "systemd-inhibit")
local SYSTEMD_RUN_BIN = bin("@systemd_run@", "systemd-run")
local SLEEP_BIN = bin("@sleep@", "sleep")
local STDBUF_BIN = bin("@stdbuf@", "stdbuf")
local UPOWER_BIN = bin("@upower@", "upower")
local FIND_BIN = bin("@find@", "find")

local STATE_KEY = "battery_icon.state"
local COMMAND = "battery_icon.command"
local CAFFEINE_FALLBACK_UNIT = "noctalia-battery-caffeine"

local POWER_PROFILES = {
  ["power-saver"] = true,
  balanced = true,
  performance = true,
}
local PROFILE_ORDER = { "power-saver", "balanced", "performance" }
local PROFILE_OSD = {
  ["power-saver"] = { glyph = "leaf", key = "panel.power_saver" },
  balanced = { glyph = "scale", key = "panel.balanced" },
  performance = { glyph = "rocket", key = "panel.performance" },
}

local KNOWN_HWMON = { dell_smm = true, gpdfan = true }
local MAX_HWMON_CHANNELS = 8
local MIN_LEARNABLE_LIMIT = 50
local TDP_DEFAULT_MIN_WATTS = 5
local TDP_DEFAULT_MAX_WATTS = 28
local PERIPHERAL_BG_INTERVAL_MS = 120000
local ICON_CACHE_PREFIX = "battery-m3e-v8-"

local function trim(s)
  return noctalia.string.trim(s or "")
end

local function sanitize(s)
  return tostring(s):gsub("[^%w]", "")
end

local function shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function parseNumber(s)
  local raw = trim(s)
  local n = tonumber(raw:match("^%a%s+(.+)$") or raw)
  return n ~= nil and math.round(n) or nil
end

local function parseProfile(output)
  local text = trim(output)
  return text:match('^s "([^"]*)"$') or text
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

local lastKey = ""
local lastCharging = nil
local lastPowerSaver = false
local lastProfile = nil
local learnedLimit = nil
local lastLoggedLimit = nil
local soundReady = { charging = false, unplug = false }
local renderedPaths = {}

local panelOpen = false
local suspended = false
local pollInFlight = false
local pollQueued = false
local pollGen = 0
local lastPeripheralReadMs = 0
local cachedDevices = {}

local fanBackend = "none"
local fanDir = nil
local fanChannels = {}
local fanCurrentPwm = nil
local fanDetected = false

local tdpReading = false
local tdpReadDone = false
local tdpRefreshDueAt = nil

local function tdpRange()
  local minimum = math.clamp(math.floor(tonumber(noctalia.getConfig("tdp_min_watts")) or TDP_DEFAULT_MIN_WATTS), 1, 1000)
  local maximum = math.clamp(math.floor(tonumber(noctalia.getConfig("tdp_max_watts")) or TDP_DEFAULT_MAX_WATTS), 1, 1000)
  if maximum < minimum then
    maximum = minimum
  end
  return minimum, maximum
end

local initMinWatts, initMaxWatts = tdpRange()

local state = {
  icon = {
    path = nil,
    percent = 0,
    charging = false,
    powerSaver = false,
  },
  details = {
    percent = 0,
    charging = false,
    plugged = false,
    status = "",
    powerProfile = "",
    chargeLimit = 100,
    thresholdGuessed = false,
    caffeineEnabled = false,
    health = nil,
    thresholdStart = nil,
    thresholdEnd = nil,
    rateWatts = nil,
    timeToFull = nil,
    timeToEmpty = nil,
    devices = {},
  },
  system = {
    temp = nil,
    loadAvg = nil,
    cpuCount = 1,
  },
  fan = {
    available = false,
    backend = "none",
    mode = "auto",
    percent = 0,
    rpm = 0,
  },
  tdp = {
    available = false,
    watts = initMaxWatts,
    minWatts = initMinWatts,
    maxWatts = initMaxWatts,
  },
}

local function publishState()
  noctalia.state.set(STATE_KEY, {
    icon = {
      path = state.icon.path,
      percent = state.icon.percent,
      charging = state.icon.charging,
      powerSaver = state.icon.powerSaver,
    },
    details = {
      percent = state.details.percent,
      charging = state.details.charging,
      plugged = state.details.plugged,
      status = state.details.status,
      powerProfile = state.details.powerProfile,
      chargeLimit = state.details.chargeLimit,
      thresholdGuessed = state.details.thresholdGuessed,
      caffeineEnabled = state.details.caffeineEnabled,
      health = state.details.health,
      thresholdStart = state.details.thresholdStart,
      thresholdEnd = state.details.thresholdEnd,
      rateWatts = state.details.rateWatts,
      timeToFull = state.details.timeToFull,
      timeToEmpty = state.details.timeToEmpty,
      devices = state.details.devices,
    },
    system = {
      temp = state.system.temp,
      loadAvg = state.system.loadAvg,
      cpuCount = state.system.cpuCount,
    },
    fan = {
      available = state.fan.available,
      backend = state.fan.backend,
      mode = state.fan.mode,
      percent = state.fan.percent,
      rpm = state.fan.rpm,
    },
    tdp = {
      available = state.tdp.available,
      watts = state.tdp.watts,
      minWatts = state.tdp.minWatts,
      maxWatts = state.tdp.maxWatts,
    },
  })
end

-- Read logical CPU count once via sysfs (zero subprocesses).
readFileAsync(SYSFS_ROOT .. "/sys/devices/system/cpu/online", function(raw, _err)
  local count = parseCpuOnline(raw)
  if count then
    state.system.cpuCount = count
  end
end)

-- Prune stale cached icon PNGs from older schema versions on startup.
do
  local dataDir = noctalia.pluginDataDir()
  if dataDir and dataDir ~= "" then
    runAsync({
      FIND_BIN,
      dataDir,
      "-maxdepth",
      "1",
      "-type",
      "f",
      "-name",
      "battery-m3e-*.png",
      "-not",
      "-name",
      ICON_CACHE_PREFIX .. "*",
      "-delete",
    }, function(result)
      if result.exitCode ~= 0 and trim(result.stderr) ~= "" then
        noctalia.log("battery-icon: cache prune failed: " .. trim(result.stderr))
      end
    end, 5000)
  end
end

for _, name in ipairs({ "charging", "unplug" }) do
  noctalia.sound.load(name, "sounds/" .. name .. ".oga", function(ok, err)
    soundReady[name] = ok
    if not ok then
      noctalia.log("battery-icon: " .. name .. " sound failed to load: " .. tostring(err))
    end
  end)
end

-- ── Settings & color resolution ──────────────────────────────────────────────

local function resolveColor(value, fallback)
  if type(value) ~= "string" or value == "" then
    return fallback
  end
  if value:match("^#%x+$") then
    return value
  end
  return noctalia.getColor(value) or fallback
end

local function settings()
  local rawDevice = trim(noctalia.getConfig("battery_device") or "BAT0")
  rawDevice = rawDevice:gsub("/+$", ""):match("[^/]+$") or "BAT0"
  return {
    device = rawDevice,
    pollMs = math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 60), 5, 300) * 1000,
    lowThreshold = tonumber(noctalia.getConfig("low_threshold")) or 20,
    mediumThreshold = tonumber(noctalia.getConfig("medium_threshold")) or 50,
    chargeLimitAsFull = noctalia.getConfig("charge_limit_as_full") == true,
    scalePercentageToChargeLimit = noctalia.getConfig("scale_percentage_to_charge_limit") == true,
    fullAt = math.clamp(tonumber(noctalia.getConfig("full_at")) or 0, 0, 100),
    lowColor = resolveColor(noctalia.getConfig("low_color"), "#EA4335"),
    mediumColor = resolveColor(noctalia.getConfig("medium_color"), "#9AA0A6"),
    highColor = resolveColor(noctalia.getConfig("high_color"), "#9AA0A6"),
    chargingColor = resolveColor(noctalia.getConfig("charging_color"), "#34A853"),
    chargingBoltColor = resolveColor(noctalia.getConfig("charging_bolt_color"), "#FFFFFF"),
    powerSaverPlusColor = resolveColor(noctalia.getConfig("power_saver_plus_color"), "#F1F3F4"),
    textColor = resolveColor(noctalia.getConfig("text_color"), "#202124"),
    emptyColor = resolveColor(noctalia.getConfig("empty_color"), "#F1F3F4"),
  }
end

local function normalizedPercent(cfg, percent)
  if (cfg.chargeLimitAsFull or cfg.scalePercentageToChargeLimit) and cfg.fullAt > 0 and cfg.fullAt < 100 then
    return math.min(percent / cfg.fullAt * 100, 100)
  end
  return percent
end

local function tierColor(cfg, percent, charging)
  if charging then
    return cfg.chargingColor
  end
  local level = cfg.chargeLimitAsFull and normalizedPercent(cfg, percent) or percent
  if level <= cfg.lowThreshold then
    return cfg.lowColor
  end
  if level <= cfg.mediumThreshold then
    return cfg.mediumColor
  end
  return cfg.highColor
end

local function effectiveLimit(cfg, reported)
  local limit = 100
  local source = "unlimited"
  if cfg.fullAt > 0 then
    limit, source = cfg.fullAt, "configured"
  elseif reported ~= nil and reported > 0 and reported < 100 then
    limit, source = reported, "reported"
  elseif learnedLimit ~= nil and learnedLimit < 100 then
    limit, source = learnedLimit, "learned"
  end
  if limit ~= lastLoggedLimit then
    lastLoggedLimit = limit
    noctalia.log("battery-icon: charge limit " .. tostring(limit) .. "% (" .. source .. ")")
  end
  return limit, source
end

local function hasLowPeripheral(cfg, devices)
  if noctalia.getConfig("show_peripheral_low_badge") == false then
    return false
  end
  for _, device in ipairs(devices or {}) do
    if (device.percent or 0) <= cfg.lowThreshold then
      return true
    end
  end
  return false
end

-- ── Bitmap icon generation (argv-only ImageMagick) ───────────────────────────

local BODY_PATH = "M4,21 C4,12.716 8.925,6 15,6 H81 C85.971,6 90,11.373 90,18 V46 C90,52.627 85.971,58 81,58 H15 C8.925,58 4,51.284 4,43 Z"
local TERMINAL = "94,21 101,43 3,3"
local BOLT_POLYGON = "96,56 99,39 86,39 109,8 114,8 111,27 126,27 101,56"
local BOLT_STROKE_WIDTH = 3.5
local PLUS_ARMS = { "82,28 112,37", "93,17 102,47" }
local PLUS_GAP_ARMS = { "78,24 116,41", "89,13 106,51" }
local PERIPHERAL_BADGE_DRAW = "circle 113,13 113,2"

local ANIM_SETTLE_MS = 150
local pendingAnim = nil

local function buildMagickArgv(cfg, bg, fg, fillPercent, boltColor, label, charging, powerSaver, lowPeripheral, outPath)
  local fillX = 4 + math.floor(86 * math.clamp(fillPercent, 0, 100) / 100)
  local argv = {
    MAGICK_BIN,
    "-size", "128x64", "xc:none",
    "-fill", cfg.emptyColor,
    "-draw", 'path "' .. BODY_PATH .. '"',
    "(",
    "-size", "128x64", "xc:none",
    "-fill", bg,
    "-draw", "rectangle 4,6 " .. tostring(fillX) .. ",58",
    "(",
    "-size", "128x64", "xc:none",
    "-fill", "white",
    "-draw", 'path "' .. BODY_PATH .. '"',
    ")",
    "-compose", "DstIn", "-composite",
    ")",
    "-compose", "Over", "-composite",
  }

  if charging then
    table.insert(argv, "-fill")
    table.insert(argv, boltColor)
    table.insert(argv, "-stroke")
    table.insert(argv, fg)
    table.insert(argv, "-strokewidth")
    table.insert(argv, tostring(BOLT_STROKE_WIDTH))
    table.insert(argv, "-draw")
    table.insert(argv, "polygon " .. BOLT_POLYGON)
  elseif powerSaver then
    table.insert(argv, "(")
    table.insert(argv, "-size")
    table.insert(argv, "128x64")
    table.insert(argv, "xc:none")
    table.insert(argv, "-fill")
    table.insert(argv, "white")
    for _, arm in ipairs(PLUS_GAP_ARMS) do
      table.insert(argv, "-draw")
      table.insert(argv, "rectangle " .. arm)
    end
    table.insert(argv, ")")
    table.insert(argv, "-compose")
    table.insert(argv, "DstOut")
    table.insert(argv, "-composite")
    table.insert(argv, "-compose")
    table.insert(argv, "Over")
    table.insert(argv, "-fill")
    table.insert(argv, cfg.powerSaverPlusColor)
    for _, arm in ipairs(PLUS_ARMS) do
      table.insert(argv, "-draw")
      table.insert(argv, "rectangle " .. arm)
    end
  else
    table.insert(argv, "-fill")
    table.insert(argv, cfg.emptyColor)
    table.insert(argv, "-draw")
    table.insert(argv, "roundrectangle " .. TERMINAL)
  end

  table.insert(argv, "-gravity")
  table.insert(argv, "center")
  table.insert(argv, "-fill")
  table.insert(argv, fg)
  table.insert(argv, "-stroke")
  table.insert(argv, "none")
  table.insert(argv, "-font")
  table.insert(argv, FONT_PATH)
  table.insert(argv, "-pointsize")
  table.insert(argv, "48")
  table.insert(argv, "-annotate")
  table.insert(argv, "-17+2")
  table.insert(argv, label)

  if lowPeripheral then
    table.insert(argv, "-fill")
    table.insert(argv, cfg.lowColor)
    table.insert(argv, "-stroke")
    table.insert(argv, "none")
    table.insert(argv, "-draw")
    table.insert(argv, PERIPHERAL_BADGE_DRAW)
  end

  table.insert(argv, outPath)
  return argv
end

local function regenerate(cfg, percent, charging, powerSaver, dataDir, bgOverride, fillOverride, boltColorOverride, lowPeripheral, onSettled)
  local bg = bgOverride or tierColor(cfg, percent, charging)
  local fg = cfg.textColor
  local labelPercent = cfg.scalePercentageToChargeLimit and normalizedPercent(cfg, percent) or percent
  local label = tostring(math.floor(labelPercent + 0.5))
  local fillPercent = fillOverride or (cfg.chargeLimitAsFull and normalizedPercent(cfg, percent) or percent)
  local boltColor = boltColorOverride or cfg.chargingBoltColor
  local outPath = dataDir
    .. "/"
    .. ICON_CACHE_PREFIX
    .. tostring(percent)
    .. (charging and "c" or "d")
    .. (powerSaver and "s" or "n")
    .. "-"
    .. sanitize(bg)
    .. "-"
    .. sanitize(fg)
    .. "-"
    .. sanitize(cfg.emptyColor)
    .. "-"
    .. sanitize(boltColor)
    .. "-"
    .. sanitize(cfg.powerSaverPlusColor)
    .. "-"
    .. tostring(fillPercent)
    .. "-"
    .. tostring(labelPercent)
    .. (lowPeripheral and "-lp" or "")
    .. ".png"

  if renderedPaths[outPath] then
    state.icon = { path = outPath, percent = percent, charging = charging, powerSaver = powerSaver }
    if onSettled then
      onSettled(true)
    else
      publishState()
    end
    return
  end

  local argv = buildMagickArgv(cfg, bg, fg, fillPercent, boltColor, label, charging, powerSaver, lowPeripheral, outPath)
  runAsync(argv, function(result)
    if result.exitCode == 0 then
      renderedPaths[outPath] = true
      state.icon = { path = outPath, percent = percent, charging = charging, powerSaver = powerSaver }
      if onSettled then
        onSettled(true)
      else
        publishState()
      end
    else
      noctalia.log("battery-icon: magick failed: " .. trim(result.stderr))
      if onSettled then
        onSettled(false)
      end
    end
  end, 5000)
end

local function advanceAnim()
  if pendingAnim == nil then
    return false
  end
  local anim = pendingAnim
  if anim.loop and anim.index > #anim.frames then
    anim.index = 1
  end
  local frame = anim.index <= #anim.frames and anim.frames[anim.index] or nil
  if anim.loop then
    anim.index += 1
    if anim.index > #anim.frames then
      anim.index = 1
    end
    noctalia.setUpdateInterval((frame and frame.ms) or ANIM_SETTLE_MS)
    regenerate(
      anim.cfg,
      anim.percent,
      anim.charging,
      anim.powerSaver,
      anim.dataDir,
      frame and frame.color,
      frame and frame.fillPercent,
      frame and frame.boltColor,
      anim.lowPeripheral
    )
    return true
  end
  anim.index += 1
  local finished = anim.index > #anim.frames + 1
  if finished then
    pendingAnim = nil
  else
    noctalia.setUpdateInterval((frame and frame.ms) or ANIM_SETTLE_MS)
  end
  regenerate(
    anim.cfg,
    anim.percent,
    anim.charging,
    anim.powerSaver,
    anim.dataDir,
    frame and frame.color,
    frame and frame.fillPercent,
    frame and frame.boltColor,
    anim.lowPeripheral
  )
  return not finished
end

local function strobeFrames(targetColor, flashColor, blinks, onMs, offMs)
  local frames = {}
  for _ = 1, blinks do
    table.insert(frames, { color = flashColor, ms = onMs })
    table.insert(frames, { color = targetColor, ms = offMs })
  end
  return frames
end

local function startStrobe(cfg, percent, charging, powerSaver, dataDir, frames, lowPeripheral, loop)
  pendingAnim = {
    cfg = cfg,
    percent = percent,
    charging = charging,
    powerSaver = powerSaver,
    dataDir = dataDir,
    frames = frames,
    index = 1,
    lowPeripheral = lowPeripheral,
    loop = loop == true,
  }
  advanceAnim()
end

local function isStrobeSafe(color)
  return color:match("^#%x%x%x%x%x%x$") ~= nil
end

local CHARGE_FILL_STEPS = 4
local CHARGE_FILL_STEP_MS = 260
local CHARGE_FILL_CYCLES = 3

local function chargeSweepFrames(cfg, percent)
  local frames = {}
  local startPercent = math.clamp(cfg.chargeLimitAsFull and normalizedPercent(cfg, percent) or percent, 0, 100)
  for _ = 1, CHARGE_FILL_CYCLES do
    for step = 1, CHARGE_FILL_STEPS do
      local fillPercent = startPercent + (100 - startPercent) * step / CHARGE_FILL_STEPS
      table.insert(frames, { fillPercent = math.floor(fillPercent + 0.5), ms = CHARGE_FILL_STEP_MS })
    end
  end
  return frames
end

local CRITICAL_BLINKS = 3
local CRITICAL_ON_MS = 350
local CRITICAL_OFF_MS = 350
local CRITICAL_COLOR = "#FF1E1E"

local function startCriticalPulse(cfg, percent, charging, powerSaver, dataDir, lowPeripheral, onSettled)
  local target = cfg.emptyColor
  if not isStrobeSafe(target) then
    regenerate(cfg, percent, charging, powerSaver, dataDir, nil, nil, nil, lowPeripheral, onSettled)
    return
  end
  startStrobe(
    cfg,
    percent,
    charging,
    powerSaver,
    dataDir,
    strobeFrames(target, CRITICAL_COLOR, CRITICAL_BLINKS, CRITICAL_ON_MS, CRITICAL_OFF_MS),
    lowPeripheral,
    true
  )
  if onSettled then
    onSettled(true)
  end
end

-- ── System telemetry (decoupled from fan controls) ───────────────────────────

local function readSystemTelemetry(cb)
  local stats = SYSFS_ROOT == "" and noctalia.systemStats() or nil
  local needTemp = true
  local needLoad = true

  if stats ~= nil then
    if stats.cpu and stats.cpu.tempC ~= nil then
      state.system.temp = math.floor(stats.cpu.tempC + 0.5)
      needTemp = false
    end
    if stats.loadAvg and #stats.loadAvg >= 3 then
      state.system.loadAvg = {
        one = tonumber(stats.loadAvg[1]) or 0,
        five = tonumber(stats.loadAvg[2]) or 0,
        fifteen = tonumber(stats.loadAvg[3]) or 0,
      }
      needLoad = false
    end
  end

  if not needTemp and not needLoad then
    cb()
    return
  end

  local paths = {}
  local tempIdx, loadIdx = nil, nil
  if needTemp then
    tempIdx = #paths + 1
    paths[tempIdx] = SYSFS_ROOT .. "/sys/class/thermal/thermal_zone0/temp"
  end
  if needLoad then
    loadIdx = #paths + 1
    paths[loadIdx] = SYSFS_ROOT .. "/proc/loadavg"
  end

  readFilesAsync(paths, function(res)
    if tempIdx and res[tempIdx] then
      local rawTemp = tonumber(trim(res[tempIdx]))
      if rawTemp then
        state.system.temp = math.floor(rawTemp / 1000 + 0.5)
      end
    end
    if loadIdx and res[loadIdx] then
      local one, five, fifteen = res[loadIdx]:match("^%s*(%S+)%s+(%S+)%s+(%S+)")
      if one then
        state.system.loadAvg = {
          one = tonumber(one) or 0,
          five = tonumber(five) or 0,
          fifteen = tonumber(fifteen) or 0,
        }
      end
    end
    cb()
  end)
end

-- ── Fan detection & sysfs/procfs reads ───────────────────────────────────────

local function detectFanBackend(cb)
  if fanDetected then
    cb()
    return
  end

  readFileAsync(SYSFS_ROOT .. "/proc/acpi/ibm/fan", function(raw, _err)
    if raw and raw ~= "" then
      fanBackend = "thinkpad"
      fanDir = nil
      fanChannels = {}
      fanDetected = true
      cb()
      return
    end

    local hwmonRoot = SYSFS_ROOT .. "/sys/class/hwmon"
    local entries = noctalia.listDir(hwmonRoot)
    if type(entries) ~= "table" or #entries == 0 then
      fanBackend = "none"
      fanDir = nil
      fanChannels = {}
      fanDetected = true
      cb()
      return
    end

    table.sort(entries)
    local dirs = {}
    local namePaths = {}
    for _, entry in ipairs(entries) do
      if entry:match("^hwmon%d+$") then
        local d = hwmonRoot .. "/" .. entry
        table.insert(dirs, d)
        table.insert(namePaths, d .. "/name")
      end
    end

    readFilesAsync(namePaths, function(names)
      fanBackend = "none"
      fanDir = nil
      fanChannels = {}
      for i = 1, #dirs do
        local content = names[i]
        local name = trim(content)
        if KNOWN_HWMON[name] then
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
            fanBackend = "hwmon"
            fanDir = dir
            fanChannels = chans
            break
          end
        end
      end
      fanDetected = true
      cb()
    end)
  end)
end

local function readFanAsync(cb)
  if noctalia.getConfig("show_fan_controls") == false then
    state.fan.available = false
    cb()
    return
  end

  detectFanBackend(function()
    state.fan.backend = fanBackend
    if fanBackend == "thinkpad" then
      readFileAsync(SYSFS_ROOT .. "/proc/acpi/ibm/fan", function(body, _err)
        if not body or body == "" then
          state.fan.available = false
          cb()
          return
        end
        local speed = tonumber(body:match("speed:%s*(%d+)"))
        local level = trim(body:match("level:%s*(%S+)") or "auto"):lower()
        state.fan.available = speed ~= nil
        state.fan.rpm = speed or 0
        if level == "disengaged" then
          state.fan.mode, state.fan.percent = "full", 100
        elseif level == "auto" then
          state.fan.mode, state.fan.percent = "auto", 0
        else
          local numeric = tonumber(level)
          state.fan.mode = "manual"
          state.fan.percent = numeric and math.floor(numeric * 100 / 7 + 0.5) or 50
        end
        cb()
      end)
    elseif fanBackend == "hwmon" and fanDir and #fanChannels > 0 then
      local paths = {}
      for _, ch in ipairs(fanChannels) do
        local s = tostring(ch)
        table.insert(paths, fanDir .. "/pwm" .. s)
        table.insert(paths, fanDir .. "/pwm" .. s .. "_enable")
        table.insert(paths, fanDir .. "/fan" .. s .. "_input")
      end
      readFilesAsync(paths, function(res)
        local maxRpm = 0
        local firstPwm, firstEnable = nil, nil
        for i = 1, #fanChannels do
          local base = (i - 1) * 3
          local pwm = tonumber(trim(res[base + 1]))
          local enable = tonumber(trim(res[base + 2]))
          local rpm = tonumber(trim(res[base + 3])) or 0
          if i == 1 then
            firstPwm, firstEnable = pwm, enable
          end
          if rpm > maxRpm then
            maxRpm = rpm
          end
        end
        fanCurrentPwm = firstPwm
        state.fan.available = #fanChannels > 0
        state.fan.rpm = maxRpm
        if firstEnable == 2 then
          state.fan.mode, state.fan.percent = "auto", 0
        elseif firstEnable == 1 and firstPwm == 255 then
          state.fan.mode, state.fan.percent = "full", 100
        elseif firstEnable == 1 then
          state.fan.mode = "manual"
          state.fan.percent = firstPwm and math.floor(firstPwm * 100 / 255 + 0.5) or 50
        end
        cb()
      end)
    else
      state.fan.available = false
      cb()
    end
  end)
end

local function manualStartPercent()
  if fanBackend == "hwmon" and fanCurrentPwm ~= nil then
    return math.clamp(math.floor(fanCurrentPwm * 100 / 255 + 0.5), 0, 100)
  end
  return 50
end

local function setFan(mode, percent)
  local argv = nil
  if fanBackend == "thinkpad" then
    local level = "auto"
    if mode == "full" then
      level = "disengaged"
    elseif mode == "manual" then
      local normalized = math.clamp(math.floor(tonumber(percent) or manualStartPercent()), 0, 100)
      level = tostring(math.clamp(math.floor(normalized * 7 / 100 + 0.5), 0, 7))
    end
    argv = {
      "/bin/sh",
      "-c",
      'printf "level %s\\n" "$1" > "$2"',
      "_",
      level,
      SYSFS_ROOT .. "/proc/acpi/ibm/fan",
    }
  elseif fanBackend == "hwmon" and fanDir and #fanChannels > 0 then
    local enableStr = mode == "auto" and "2" or "1"
    local targetPct = mode == "full" and 100 or math.clamp(math.floor(tonumber(percent) or manualStartPercent()), 0, 100)
    local pwmStr = mode == "auto" and "" or tostring(math.clamp(math.floor(targetPct * 255 / 100 + 0.5), 0, 255))
    local script = 'en="$1"; pwm="$2"; dir="$3"; shift 3; for ch in "$@"; do printf "%s\\n" "$en" > "$dir/pwm${ch}_enable" || exit 1; if [ -n "$pwm" ]; then printf "%s\\n" "$pwm" > "$dir/pwm${ch}" || exit 1; fi; done'
    argv = { "/bin/sh", "-c", script, "_", enableStr, pwmStr, fanDir }
    for _, ch in ipairs(fanChannels) do
      table.insert(argv, tostring(ch))
    end
  end

  if argv == nil then
    return
  end
  runAsync(argv, function(result)
    if result.exitCode ~= 0 then
      noctalia.notifyError(noctalia.tr("notify.fan_error_title"), noctalia.tr("notify.fan_error_body"))
      noctalia.log("battery-icon: fan change failed: " .. trim(result.stderr))
    end
    readFanAsync(function()
      publishState()
    end)
  end, 5000)
end

-- ── TDP control ──────────────────────────────────────────────────────────────

local function parseTdp(output)
  local limits = {}
  for line in (output or ""):gmatch("[^\n]+") do
    local name, value = line:match("^|%s*(.-)%s*|%s*([%d%.]+)%s*|")
    if name and value then
      limits[name] = tonumber(value)
    end
  end
  local current = limits["STAPM LIMIT"] or limits["PPT LIMIT FAST"] or limits["PPT LIMIT SLOW"]
  if current == nil then
    return nil
  end
  return math.floor(current + 0.5)
end

local function readTdp(force, cb)
  if noctalia.getConfig("show_tdp_controls") ~= true then
    state.tdp.available = false
    if cb then cb() end
    return
  end
  if tdpReading or (tdpReadDone and not force) then
    if cb then cb() end
    return
  end
  tdpReading = true
  runAsync({ PKEXEC_BIN, RYZENADJ_TDP_BIN, "--info" }, function(result)
    tdpReading = false
    tdpReadDone = true
    local minimum, maximum = tdpRange()
    state.tdp.minWatts = minimum
    state.tdp.maxWatts = maximum
    local watts = result.exitCode == 0 and parseTdp(result.stdout) or nil
    if watts == nil then
      state.tdp.available = false
      noctalia.log("battery-icon: TDP read failed: " .. trim(result.stderr))
    else
      state.tdp.available = true
      state.tdp.watts = math.clamp(watts, minimum, maximum)
    end
    if cb then
      cb()
    else
      publishState()
    end
  end, 5000)
end

local function scheduleTdpRefresh()
  if noctalia.getConfig("show_tdp_controls") ~= true then
    return
  end
  tdpRefreshDueAt = noctalia.nowMs() + 1000
  if pendingAnim == nil then
    noctalia.setUpdateInterval(250)
  end
end

local function setTdp(value)
  if noctalia.getConfig("show_tdp_controls") ~= true then
    return
  end
  local minimum, maximum = tdpRange()
  local watts = math.clamp(math.floor(tonumber(value) or state.tdp.watts), minimum, maximum)
  local milliwatts = tostring(watts * 1000)
  runAsync({
    PKEXEC_BIN,
    RYZENADJ_TDP_BIN,
    "--stapm-limit=" .. milliwatts,
    "--fast-limit=" .. milliwatts,
    "--slow-limit=" .. milliwatts,
    "--apu-slow-limit=" .. milliwatts,
  }, function(result)
    if result.exitCode ~= 0 then
      noctalia.notifyError(noctalia.tr("notify.tdp_error_title"), noctalia.tr("notify.tdp_error_body"))
      noctalia.log("battery-icon: TDP change failed: " .. trim(result.stderr))
      return
    end
    state.tdp.available = true
    state.tdp.minWatts = minimum
    state.tdp.maxWatts = maximum
    state.tdp.watts = watts
    publishState()
  end, 5000)
end

-- ── Peripheral devices (UPower, gated to panel-open or slow cadence) ─────────

local function parseUpowerInfo(path, output)
  local percent = nil
  local model = nil
  local kind = ""
  local devState = ""
  local serial = ""
  for line in (output or ""):gmatch("[^\n]+") do
    local p = line:match("^%s*percentage:%s*(%d+)%%")
    if p then
      percent = tonumber(p)
    else
      local m = line:match("^%s*model:%s*(.+)$")
      if m then
        model = trim(m)
      else
        local s = line:match("^%s*state:%s*(.+)$")
        if s then
          devState = trim(s)
        else
          local ser = line:match("^%s*serial:%s*(.+)$")
          if ser then
            serial = trim(ser)
          else
            local k = trim(line)
            if k == "mouse" or k == "keyboard" or k == "phone" or k == "tablet" or k == "touchpad" or k == "headset" or k == "headphones" then
              kind = k
            end
          end
        end
      end
    end
  end
  if percent == nil then
    return nil
  end
  local fallbackLabel = path:match("([^/]+)$") or path
  return {
    label = (model and model ~= "") and model or fallbackLabel,
    percent = percent,
    kind = kind,
    state = devState,
    serial = serial,
  }
end

local function readPeripheralsAsync(mainDevice, cb)
  local now = noctalia.nowMs()
  local wantBg = noctalia.getConfig("show_peripheral_low_badge") ~= false
  local due = lastPeripheralReadMs == 0 or (now - lastPeripheralReadMs) >= PERIPHERAL_BG_INTERVAL_MS
  if not panelOpen and (not wantBg or not due) then
    cb(cachedDevices)
    return
  end

  local mainPath = "/org/freedesktop/UPower/devices/battery_" .. mainDevice
  runAsync({ UPOWER_BIN, "-e" }, function(res)
    if res.exitCode ~= 0 then
      cb(cachedDevices)
      return
    end
    local targets = {}
    for line in (res.stdout or ""):gmatch("[^\n]+") do
      local d = trim(line)
      if d ~= "" and d ~= mainPath and d ~= "/org/freedesktop/UPower/devices/DisplayDevice" then
        table.insert(targets, d)
      end
    end
    if #targets == 0 then
      lastPeripheralReadMs = noctalia.nowMs()
      cachedDevices = {}
      cb(cachedDevices)
      return
    end

    local collected = {}
    local seenSerials = {}
    local idx = 1
    local function nextDev()
      if idx > #targets then
        lastPeripheralReadMs = noctalia.nowMs()
        cachedDevices = collected
        cb(collected)
        return
      end
      local devPath = targets[idx]
      idx += 1
      runAsync({ UPOWER_BIN, "-i", devPath }, function(infoRes)
        if infoRes.exitCode == 0 then
          local parsed = parseUpowerInfo(devPath, infoRes.stdout)
          if parsed and (parsed.serial == "" or not seenSerials[parsed.serial]) then
            if parsed.serial ~= "" then
              seenSerials[parsed.serial] = true
            end
            table.insert(collected, {
              label = parsed.label,
              percent = parsed.percent,
              kind = parsed.kind,
              state = parsed.state,
            })
          end
        end
        nextDev()
      end, 3000)
    end
    nextDev()
  end, 4000)
end

-- ── Async probes (sysfs + D-Bus) ─────────────────────────────────────────────

local function readSysfsMainsOnline(cb)
  local psRoot = SYSFS_ROOT .. "/sys/class/power_supply"
  local entries = noctalia.listDir(psRoot)
  if type(entries) ~= "table" or #entries == 0 then
    cb(nil)
    return
  end
  local dirs = {}
  local typePaths = {}
  for _, entry in ipairs(entries) do
    local d = psRoot .. "/" .. entry
    table.insert(dirs, d)
    table.insert(typePaths, d .. "/type")
  end
  readFilesAsync(typePaths, function(types)
    local onlinePaths = {}
    for i = 1, #dirs do
      if trim(types[i]) == "Mains" then
        table.insert(onlinePaths, dirs[i] .. "/online")
      end
    end
    if #onlinePaths == 0 then
      cb(nil)
      return
    end
    readFilesAsync(onlinePaths, function(onlines)
      for i = 1, #onlinePaths do
        if trim(onlines[i]) == "1" then
          cb(true)
          return
        end
      end
      cb(false)
    end)
  end)
end

local function readUpowerDeviceProps(device, cb)
  local devObj = "/org/freedesktop/UPower/devices/battery_" .. device
  local results = {}
  local pending = 2

  local function doneOne()
    pending -= 1
    if pending == 0 then
      cb(results)
    end
  end

  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "org.freedesktop.UPower", devObj, "org.freedesktop.UPower.Device", "Percentage",
  }, function(r)
    if r.exitCode == 0 then
      results.percent = parseNumber(r.stdout)
    end
    doneOne()
  end, 4000)

  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "org.freedesktop.UPower", devObj, "org.freedesktop.UPower.Device", "ChargeThresholdEnabled",
  }, function(r)
    if r.exitCode == 0 and trim(r.stdout) == "b true" then
      runAsync({
        BUSCTL_BIN, "--system", "get-property",
        "org.freedesktop.UPower", devObj, "org.freedesktop.UPower.Device", "ChargeEndThreshold",
      }, function(r2)
        if r2.exitCode == 0 then
          results.chargeEndThreshold = parseNumber(r2.stdout)
        end
        results.thresholdChecked = true
        doneOne()
      end, 4000)
    else
      results.thresholdChecked = r.exitCode == 0
      doneOne()
    end
  end, 4000)
end

local function readUpowerEta(device, status, cb)
  if not panelOpen then
    cb(state.details.timeToFull, state.details.timeToEmpty)
    return
  end
  local prop = status == "Charging" and "TimeToFull" or "TimeToEmpty"
  local devObj = "/org/freedesktop/UPower/devices/battery_" .. device
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "org.freedesktop.UPower", devObj, "org.freedesktop.UPower.Device", prop,
  }, function(r)
    local val = r.exitCode == 0 and parseNumber(r.stdout) or nil
    if prop == "TimeToFull" then
      cb(val, nil)
    else
      cb(nil, val)
    end
  end, 4000)
end

local function readAcOnline(cb)
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "org.freedesktop.UPower", "/org/freedesktop/UPower", "org.freedesktop.UPower", "OnBattery",
  }, function(res)
    local out = trim(res.stdout)
    if res.exitCode == 0 and out:match("^b ") ~= nil then
      cb(out == "b false")
      return
    end
    readSysfsMainsOnline(cb)
  end, 4000)
end

local function readPowerProfile(cb)
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "net.hadess.PowerProfiles", "/net/hadess/PowerProfiles",
    "net.hadess.PowerProfiles", "ActiveProfile",
  }, function(res)
    local profile = res.exitCode == 0 and parseProfile(res.stdout) or ""
    if profile ~= "" then
      cb(profile)
      return
    end
    runAsync({ POWERPROFILESCTL_BIN, "get" }, function(res2)
      cb(res2.exitCode == 0 and parseProfile(res2.stdout) or "")
    end, 4000)
  end, 4000)
end

local function readCaffeine(cb)
  runAsync({ SYSTEMCTL_BIN, "--user", "is-active", "--quiet", CAFFEINE_FALLBACK_UNIT }, function(res)
    if res.exitCode == 0 then
      cb(true)
      return
    end
    runAsync({ SYSTEMD_INHIBIT_BIN, "--list" }, function(res2)
      local active = false
      if res2.exitCode == 0 then
        for line in (res2.stdout or ""):gmatch("[^\n]+") do
          if line:find("noctalia", 1, true) and line:find("Caffeine", 1, true) then
            active = true
            break
          end
        end
      end
      cb(active)
    end, 4000)
  end, 4000)
end

-- ── Main poll (re-entrancy guarded, single consolidated publish) ─────────────

local poll

local function finishPoll(gen)
  if gen ~= pollGen then
    return
  end
  pollInFlight = false
  if pollQueued and not suspended then
    pollQueued = false
    poll()
  end
end

poll = function()
  if suspended then
    return
  end
  if pollInFlight then
    pollQueued = true
    return
  end
  pollInFlight = true
  local myGen = pollGen
  local cfg = settings()
  local root = SYSFS_ROOT .. "/sys/class/power_supply/" .. cfg.device

  local sysfsPaths = {
    root .. "/capacity",
    root .. "/status",
    root .. "/charge_control_start_threshold",
    root .. "/charge_control_end_threshold",
    root .. "/energy_full",
    root .. "/charge_full",
    root .. "/energy_full_design",
    root .. "/charge_full_design",
    root .. "/power_now",
    root .. "/current_now",
    root .. "/voltage_now",
  }

  local sysfsData = nil
  local upowerProps = nil
  local acOnline = nil
  local profile = nil
  local caffeineEnabled = false
  local devices = cachedDevices
  local remaining = 8

  local function onStageDone()
    remaining -= 1
    if remaining > 0 then
      return
    end
    if myGen ~= pollGen then
      return
    end

    local sysCap = parseNumber(sysfsData and sysfsData[1] or "")
    local percent = (upowerProps and upowerProps.percent) or sysCap
    if percent == nil then
      publishState()
      finishPoll(myGen)
      return
    end

    local status = trim(sysfsData and sysfsData[2] or "")
    local sysStart = tonumber(trim(sysfsData and sysfsData[3] or ""))
    local sysEnd = tonumber(trim(sysfsData and sysfsData[4] or ""))
    local fullVal = tonumber(trim(sysfsData and (sysfsData[5] or sysfsData[6]) or ""))
    local designVal = tonumber(trim(sysfsData and (sysfsData[7] or sysfsData[8]) or ""))
    local powerNow = tonumber(trim(sysfsData and sysfsData[9] or ""))
    local currentNow = tonumber(trim(sysfsData and sysfsData[10] or ""))
    local voltageNow = tonumber(trim(sysfsData and sysfsData[11] or ""))

    local reportedLimit = nil
    if upowerProps and upowerProps.thresholdChecked then
      reportedLimit = upowerProps.chargeEndThreshold
    else
      reportedLimit = sysEnd
    end

    local charging
    if acOnline ~= nil then
      charging = acOnline
    else
      charging = status == "Charging" or status == "Full" or status == "Not charging"
    end

    if charging and (status == "Not charging" or status == "Full") then
      local observed = status == "Full" and 100 or percent
      if observed >= MIN_LEARNABLE_LIMIT and (learnedLimit == nil or observed > learnedLimit) then
        learnedLimit = observed
      end
    end

    local limit, limitSource = effectiveLimit(cfg, reportedLimit)
    cfg.fullAt = limit

    local powerSaver
    if profile == nil or profile == "" then
      powerSaver = lastPowerSaver
    else
      if profile ~= lastProfile then
        noctalia.log("battery-icon: power profile -> " .. profile)
        lastProfile = profile
      end
      powerSaver = profile == "power-saver"
      lastPowerSaver = powerSaver
    end

    local edge = lastCharging ~= nil and lastCharging ~= charging
    if edge and noctalia.getConfig("charging_sound_enabled") == true then
      if charging and soundReady.charging then
        noctalia.sound.play("charging")
      elseif not charging and soundReady.unplug then
        noctalia.sound.play("unplug")
      end
    end
    lastCharging = charging

    local health = nil
    if fullVal and designVal and designVal > 0 then
      health = math.clamp(math.round(fullVal * 100 / designVal), 0, 100)
    end

    local rateWatts = nil
    if powerNow then
      rateWatts = math.abs(powerNow) / 1000000
    elseif currentNow and voltageNow then
      rateWatts = math.abs(currentNow) * voltageNow / 1e12
    end

    readUpowerEta(cfg.device, status, function(toFull, toEmpty)
      if myGen ~= pollGen then
        return
      end

      local effectiveProfile = (profile and profile ~= "") and profile or (lastProfile or "")
      state.details = {
        percent = percent,
        charging = status == "Charging",
        plugged = charging,
        status = status,
        powerProfile = POWER_PROFILES[effectiveProfile] and effectiveProfile or "",
        chargeLimit = cfg.fullAt,
        thresholdGuessed = limitSource == "learned",
        caffeineEnabled = caffeineEnabled,
        health = health,
        thresholdStart = sysStart,
        thresholdEnd = sysEnd,
        rateWatts = rateWatts,
        timeToFull = toFull,
        timeToEmpty = toEmpty,
        devices = devices or {},
      }

      local lowPeripheral = hasLowPeripheral(cfg, state.details.devices)
      local isLow = not charging and tierColor(cfg, percent, false) == cfg.lowColor

      local key = tostring(percent)
        .. (charging and "c" or "d")
        .. (powerSaver and "s" or "n")
        .. tostring(cfg.fullAt)
        .. tostring(cfg.chargeLimitAsFull)
        .. tostring(cfg.scalePercentageToChargeLimit)
        .. tostring(cfg.lowThreshold)
        .. tostring(cfg.mediumThreshold)
        .. cfg.lowColor
        .. cfg.mediumColor
        .. cfg.highColor
        .. cfg.chargingColor
        .. cfg.chargingBoltColor
        .. cfg.powerSaverPlusColor
        .. cfg.textColor
        .. cfg.emptyColor
        .. tostring(lowPeripheral)

      if key == lastKey then
        publishState()
        finishPoll(myGen)
        return
      end

      local dataDir = noctalia.pluginDataDir()
      if dataDir == nil or dataDir == "" then
        publishState()
        finishPoll(myGen)
        return
      end

      local function onIconSettled(ok)
        if ok then
          lastKey = key
        else
          lastKey = ""
        end
        publishState()
        finishPoll(myGen)
      end

      if edge and charging then
        lastKey = key
        startStrobe(cfg, percent, charging, powerSaver, dataDir, chargeSweepFrames(cfg, percent), lowPeripheral, false)
        publishState()
        finishPoll(myGen)
      elseif isLow then
        lastKey = key
        startCriticalPulse(cfg, percent, charging, powerSaver, dataDir, lowPeripheral, onIconSettled)
      else
        pendingAnim = nil
        regenerate(cfg, percent, charging, powerSaver, dataDir, nil, nil, nil, lowPeripheral, onIconSettled)
      end
    end)
  end

  readFilesAsync(sysfsPaths, function(res)
    sysfsData = res
    onStageDone()
  end)
  readUpowerDeviceProps(cfg.device, function(props)
    upowerProps = props
    onStageDone()
  end)
  readAcOnline(function(val)
    acOnline = val
    onStageDone()
  end)
  readPowerProfile(function(prof)
    profile = prof
    onStageDone()
  end)
  readCaffeine(function(enabled)
    caffeineEnabled = enabled
    onStageDone()
  end)
  readPeripheralsAsync(cfg.device, function(list)
    devices = list
    onStageDone()
  end)
  readSystemTelemetry(onStageDone)
  readFanAsync(function()
    readTdp(false, onStageDone)
  end)
end

-- ── Actions & commands ───────────────────────────────────────────────────────

local function setPowerProfile(targetProfile, showOsd)
  if not POWER_PROFILES[targetProfile] then
    return
  end
  runAsync({ POWERPROFILESCTL_BIN, "set", targetProfile }, function(result)
    if result.exitCode ~= 0 then
      noctalia.notifyError(
        noctalia.tr("notify.power_profile_error_title"),
        noctalia.tr("notify.power_profile_error_body")
      )
      noctalia.log("battery-icon: power-profile change failed: " .. trim(result.stderr))
    elseif showOsd then
      local osd = PROFILE_OSD[targetProfile]
      if osd then
        noctalia.osd.show(osd.glyph, noctalia.tr(osd.key))
      end
    end
    scheduleTdpRefresh()
    poll()
  end, 5000)
end

local function cyclePowerProfile()
  local current = state.details.powerProfile
  local nextIndex = 1
  for i, p in ipairs(PROFILE_ORDER) do
    if p == current then
      nextIndex = (i % #PROFILE_ORDER) + 1
      break
    end
  end
  setPowerProfile(PROFILE_ORDER[nextIndex], true)
end

local function setCaffeine(enabled, showOsd)
  local nativeVerb = enabled and "caffeine-enable" or "caffeine-disable"
  runAsync({ "noctalia", "msg", nativeVerb }, function(nativeResult)
    if nativeResult.exitCode == 0 then
      if showOsd then
        noctalia.osd.show(
          "coffee",
          noctalia.tr(enabled and "osd.caffeine_on" or "osd.caffeine_off"),
          { inactive = not enabled }
        )
      end
      runAsync({ SYSTEMCTL_BIN, "--user", "stop", CAFFEINE_FALLBACK_UNIT }, function(_result)
        poll()
      end, 5000)
      return
    end

    local fallbackArgv
    if enabled then
      fallbackArgv = {
        SYSTEMD_RUN_BIN,
        "--user",
        "--unit=" .. CAFFEINE_FALLBACK_UNIT,
        "--collect",
        SYSTEMD_INHIBIT_BIN,
        "--what=idle",
        "--mode=block",
        "--who=battery-icon",
        "--why=Caffeine",
        SLEEP_BIN,
        "infinity",
      }
    else
      fallbackArgv = { SYSTEMCTL_BIN, "--user", "stop", CAFFEINE_FALLBACK_UNIT }
    end
    runAsync(fallbackArgv, function(fallbackResult)
      if fallbackResult.exitCode ~= 0 then
        noctalia.notifyError(noctalia.tr("notify.caffeine_error_title"), noctalia.tr("notify.caffeine_error_body"))
        noctalia.log("battery-icon: caffeine change failed: " .. trim(fallbackResult.stderr))
      elseif showOsd then
        noctalia.osd.show(
          "coffee",
          noctalia.tr(enabled and "osd.caffeine_on" or "osd.caffeine_off"),
          { inactive = not enabled }
        )
      end
      poll()
    end, 5000)
  end, 5000)
end

noctalia.state.watch(COMMAND, function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  if cmd.action == "panel_visible" then
    panelOpen = cmd.open == true
    if panelOpen then
      poll()
    end
  elseif cmd.action == "refresh" then
    poll()
  elseif cmd.action == "set_power_profile" and POWER_PROFILES[cmd.profile] then
    setPowerProfile(cmd.profile, cmd.showOsd == true)
  elseif cmd.action == "cycle_power_profile" then
    cyclePowerProfile()
  elseif cmd.action == "set_fan_mode" and (cmd.mode == "auto" or cmd.mode == "full" or cmd.mode == "manual") then
    setFan(cmd.mode, cmd.mode == "manual" and manualStartPercent() or nil)
  elseif cmd.action == "set_fan_percent" then
    setFan("manual", math.clamp(math.floor(tonumber(cmd.value) or manualStartPercent()), 0, 100))
  elseif cmd.action == "set_tdp" then
    setTdp(cmd.value)
  elseif cmd.action == "set_caffeine" and type(cmd.enabled) == "boolean" then
    setCaffeine(cmd.enabled, cmd.showOsd == true)
  end
end)

-- ── Edge-triggered streams ───────────────────────────────────────────────────

local function propertiesChangedStream(serviceName, objectPath)
  return shellQuote(STDBUF_BIN)
    .. " -oL "
    .. shellQuote(BUSCTL_BIN)
    .. " --system --json=short --limit-messages=infinity wait "
    .. shellQuote(serviceName)
    .. " "
    .. shellQuote(objectPath)
    .. " org.freedesktop.DBus.Properties PropertiesChanged"
end

local function watchProperties(serviceName, objectPath, properties, onChanged)
  noctalia.runStream(propertiesChangedStream(serviceName, objectPath), function(line)
    if suspended then
      return
    end
    local ok, decoded = pcall(noctalia.json.decode, line)
    if not ok or type(decoded) ~= "table" or type(decoded.data) ~= "table" then
      poll()
      return
    end
    local changed = decoded.data[2]
    if type(changed) ~= "table" then
      return
    end
    for _, property in ipairs(properties) do
      if changed[property] ~= nil then
        if onChanged then
          onChanged()
        end
        poll()
        return
      end
    end
  end)
end

-- Noctalia runs at most 4 streams per entry and silently refuses more, so do
-- not add a fifth here.
watchProperties("org.freedesktop.UPower", "/org/freedesktop/UPower", { "OnBattery" })
watchProperties(
  "org.freedesktop.UPower",
  "/org/freedesktop/UPower/devices/battery_" .. settings().device,
  { "Percentage", "State" }
)
watchProperties(
  "net.hadess.PowerProfiles",
  "/net/hadess/PowerProfiles",
  { "ActiveProfile" },
  scheduleTdpRefresh
)
watchProperties("org.freedesktop.login1", "/org/freedesktop/login1", { "BlockInhibited", "NCurrentInhibitors" })

-- ── Lifecycle callbacks ──────────────────────────────────────────────────────

function update()
  if suspended then
    return
  end
  if tdpRefreshDueAt ~= nil and noctalia.nowMs() >= tdpRefreshDueAt then
    tdpRefreshDueAt = nil
    readTdp(true)
  end
  if advanceAnim() then
    return
  end
  if tdpRefreshDueAt ~= nil then
    noctalia.setUpdateInterval(250)
    return
  end
  noctalia.setUpdateInterval(settings().pollMs)
  poll()
end

function onConfigChanged()
  pollGen += 1
  pollInFlight = false
  pollQueued = false
  lastKey = ""
  fanDetected = false

  local minimum, maximum = tdpRange()
  state.tdp.minWatts = minimum
  state.tdp.maxWatts = maximum
  state.tdp.watts = math.clamp(state.tdp.watts, minimum, maximum)
  if noctalia.getConfig("show_tdp_controls") ~= true then
    state.tdp.available = false
    tdpReadDone = false
  else
    tdpReadDone = false
  end

  noctalia.setUpdateInterval(settings().pollMs)
  poll()
end

function onSuspend()
  suspended = true
  pendingAnim = nil
  tdpRefreshDueAt = nil
end

function onResume()
  suspended = false
  pollGen += 1
  pollInFlight = false
  pollQueued = false
  lastCharging = nil
  noctalia.setUpdateInterval(settings().pollMs)
  poll()
end

function onIpc(event)
  if event == "refresh" or event == "caffeine" then
    poll()
  end
end

noctalia.setUpdateInterval(settings().pollMs)
publishState()
poll()
