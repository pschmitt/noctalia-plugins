--!nonstrict
-- Duo Status background service:
-- Monitors battery power & wireless network connectivity using async sysfs
-- reads and argv subprocesses, renders the SVG badge on change, and
-- publishes a single consolidated state table per refresh.

local svg = require("./svg.luau")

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

local NMCLI_BIN = bin("@nmcli@", "nmcli")
local IP_BIN = bin("@ip@", "ip")
local BUSCTL_BIN = bin("@busctl@", "busctl")
local POWERPROFILESCTL_BIN = bin("@powerprofilesctl@", "powerprofilesctl")

local STATE_KEY = "duo_status.state"
local COMMAND_KEY = "duo_status.command"

local POWER_PROFILES = {
  ["power-saver"] = true,
  balanced = true,
  performance = true,
}
local PROFILE_OSD = {
  ["power-saver"] = { glyph = "leaf", key = "panel.power_saver" },
  balanced = { glyph = "scale", key = "panel.balanced" },
  performance = { glyph = "rocket", key = "panel.performance" },
}

svg.prune()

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

-- Split an `nmcli -t` line on unescaped colons and unescape `\:` and `\\`.
local function splitNmcliLine(line: string)
  local fields = {}
  local buf = {}
  local i = 1
  local len = string.len(line)
  while i <= len do
    local ch = line:sub(i, i)
    if ch == "\\" and i < len then
      local nxt = line:sub(i + 1, i + 1)
      if nxt == ":" or nxt == "\\" then
        table.insert(buf, nxt)
        i += 2
      else
        table.insert(buf, ch)
        i += 1
      end
    elseif ch == ":" then
      table.insert(fields, table.concat(buf))
      buf = {}
      i += 1
    else
      table.insert(buf, ch)
      i += 1
    end
  end
  table.insert(fields, table.concat(buf))
  return fields
end

local function unescapeNmcli(s: string)
  local out = {}
  local i = 1
  local len = string.len(s)
  while i <= len do
    local ch = s:sub(i, i)
    if ch == "\\" and i < len then
      local nxt = s:sub(i + 1, i + 1)
      if nxt == ":" or nxt == "\\" then
        table.insert(out, nxt)
        i += 2
      else
        table.insert(out, ch)
        i += 1
      end
    else
      table.insert(out, ch)
      i += 1
    end
  end
  return table.concat(out)
end

-- ── State & theme resolution ─────────────────────────────────────────────────

local state = {
  battery = {
    percent = 100,
    charging = false,
    status = "Unknown",
    powerSaver = false,
    profile = "balanced",
    watts = 0,
    timeRemaining = "",
  },
  network = {
    connected = false,
    wifiEnabled = true,
    type = "none", -- "wifi", "ethernet", "none"
    ssid = "",
    device = "",
    signal = 0,
    ip = "",
    frequency = "",
  },
  iconPath = "",
  networks = {},
  connectError = nil,
}

local batteryInFlight = false
local networkInFlight = false
local scanInFlight = false
local suspended = false

local function resolveColor(value, fallback)
  if type(value) ~= "string" or value == "" then
    return fallback
  end
  if value:match("^#%x+$") then
    return value
  end
  return noctalia.getColor(value) or fallback
end

local function buildIconColors()
  return {
    normal = resolveColor(noctalia.getConfig("normal_color"), noctalia.getColor("primary") or "#E2E8F0"),
    charging = resolveColor(noctalia.getConfig("charging_color"), "#34C759"),
    powerSaver = resolveColor(noctalia.getConfig("power_saver_color"), "#FFCC00"),
    critical = resolveColor(noctalia.getConfig("critical_color"), noctalia.getColor("error") or "#FF3B30"),
    track = noctalia.getColor("outline_variant") or "#475569",
    bg = noctalia.getColor("surface_container") or "#16161E",
    lowThreshold = tonumber(noctalia.getConfig("low_battery_threshold")) or 20,
    criticalThreshold = tonumber(noctalia.getConfig("critical_battery_threshold")) or 10,
    dark = noctalia.isDarkMode(),
  }
end

local function publish()
  local path = svg.ensure(
    state.battery.percent,
    state.network.signal,
    state.battery.charging,
    state.battery.powerSaver,
    state.network.type,
    buildIconColors()
  )
  if path and path ~= "" then
    state.iconPath = path
  end

  noctalia.state.set(STATE_KEY, {
    battery = {
      percent = state.battery.percent,
      charging = state.battery.charging,
      status = state.battery.status,
      powerSaver = state.battery.powerSaver,
      profile = state.battery.profile,
      watts = state.battery.watts,
      timeRemaining = state.battery.timeRemaining,
    },
    network = {
      connected = state.network.connected,
      wifiEnabled = state.network.wifiEnabled,
      type = state.network.type,
      ssid = state.network.ssid,
      device = state.network.device,
      signal = state.network.signal,
      ip = state.network.ip,
      frequency = state.network.frequency,
    },
    iconPath = state.iconPath,
    networks = state.networks,
    connectError = state.connectError,
  })
end

-- ── Battery polling ──────────────────────────────────────────────────────────

local function batteryDevice()
  local d = trim(noctalia.getConfig("battery_device") or "BAT0")
  return d:gsub("/+$", ""):match("[^/]+$") or "BAT0"
end

-- Battery names vary (BAT0, BAT1, BATT, ...). When the configured one does not
-- exist, use the first system battery instead of showing made-up values.
local detectedBattery = nil
local detectedFor = nil

local function resolveBattery(cb)
  local configured = batteryDevice()
  if detectedFor == configured then
    cb(detectedBattery)
    return
  end
  local psRoot = SYSFS_ROOT .. "/sys/class/power_supply"
  local names = noctalia.listDir(psRoot) or {}
  table.sort(names)
  local paths = {}
  for _, name in ipairs(names) do
    if name == configured then
      detectedFor, detectedBattery = configured, configured
      cb(configured)
      return
    end
    table.insert(paths, psRoot .. "/" .. name .. "/type")
    table.insert(paths, psRoot .. "/" .. name .. "/scope")
  end
  readFilesAsync(paths, function(files)
    local found = configured
    for i, name in ipairs(names) do
      -- Peripherals such as mice report the scope "Device"
      if trim(files[2 * i - 1]) == "Battery" and trim(files[2 * i]) ~= "Device" then
        found = name
        break
      end
    end
    detectedFor, detectedBattery = configured, found
    cb(found)
  end)
end

local function readPowerProfileAsync(cb)
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "net.hadess.PowerProfiles", "/net/hadess/PowerProfiles",
    "net.hadess.PowerProfiles", "ActiveProfile",
  }, function(res)
    if res.exitCode == 0 and res.stdout ~= "" then
      local prof = trim(res.stdout)
      prof = prof:match('^s "([^"]*)"$') or prof
      if prof ~= "" then
        cb(prof)
        return
      end
    end
    runAsync({ POWERPROFILESCTL_BIN, "get" }, function(res2)
      local prof = res2.exitCode == 0 and trim(res2.stdout) or ""
      cb(prof ~= "" and prof or nil)
    end, 4000)
  end, 4000)
end

local function readTimeRemainingAsync(device, charging, cb)
  local upowerDevice = "/org/freedesktop/UPower/devices/battery_" .. device
  local prop = charging and "TimeToFull" or "TimeToEmpty"
  runAsync({
    BUSCTL_BIN, "--system", "get-property",
    "org.freedesktop.UPower", upowerDevice, "org.freedesktop.UPower.Device", prop,
  }, function(res)
    if res.exitCode == 0 and res.stdout ~= "" then
      local sec = tonumber(res.stdout:match("(%d+)"))
      if sec and sec > 60 and sec < 172800 then
        local hours = math.floor(sec / 3600)
        local mins = math.floor((sec % 3600) / 60)
        cb(hours > 0 and string.format("%dh %02dm", hours, mins) or string.format("%dm", mins))
        return
      end
      cb("")
      return
    end
    cb(nil)
  end, 4000)
end

local function pollBattery(onDone)
  if batteryInFlight then
    if onDone then onDone() end
    return
  end
  batteryInFlight = true
  resolveBattery(function(device)
    local root = SYSFS_ROOT .. "/sys/class/power_supply/" .. device

    readFilesAsync({
      root .. "/capacity",
      root .. "/status",
      root .. "/power_now",
      root .. "/current_now",
      root .. "/voltage_now",
    }, function(files)
      local cap = tonumber(trim(files[1]))
      if cap then
        state.battery.percent = math.clamp(math.floor(cap + 0.5), 0, 100)
      end

      local status = trim(files[2])
      if status ~= "" then
        state.battery.status = status
        state.battery.charging = (status == "Charging")
      end

      local powerNow = tonumber(trim(files[3]))
      if powerNow then
        state.battery.watts = math.floor((math.abs(powerNow) / 1e6) * 10 + 0.5) / 10.0
      else
        local curr = tonumber(trim(files[4])) or 0
        local volt = tonumber(trim(files[5])) or 0
        if curr ~= 0 and volt > 0 then
          -- current_now is µA, voltage_now is µV -> µA * µV / 1e12 = Watts.
          state.battery.watts = math.floor((math.abs(curr) * volt / 1e12) * 10 + 0.5) / 10.0
        else
          state.battery.watts = 0
        end
      end

      local pending = 2
      local function doneSub()
        pending -= 1
        if pending > 0 then
          return
        end
        batteryInFlight = false
        if onDone then
          onDone()
        else
          publish()
        end
      end

      readPowerProfileAsync(function(prof)
        if prof and POWER_PROFILES[prof] then
          state.battery.profile = prof
          state.battery.powerSaver = (prof == "power-saver")
        end
        doneSub()
      end)

      readTimeRemainingAsync(device, state.battery.charging, function(eta)
        if eta ~= nil then
          state.battery.timeRemaining = eta
        end
        doneSub()
      end)
    end)
  end)
end

-- ── Network polling ──────────────────────────────────────────────────────────

local function parseWireless(raw)
  if type(raw) ~= "string" then
    return nil, nil
  end
  for line in raw:gmatch("[^\r\n]+") do
    local iface, quality = line:match("^%s*([%w%-_]+):%s*%x+%s*([%d%.]+)")
    if iface and quality then
      local q = tonumber(quality) or 0
      local pct = math.floor((math.min(q, 70.0) / 70.0) * 100 + 0.5)
      return iface, pct
    end
  end
  return nil, nil
end

local function pollNetwork(onDone)
  if networkInFlight then
    if onDone then onDone() end
    return
  end
  networkInFlight = true

  local function finish()
    networkInFlight = false
    if onDone then
      onDone()
    else
      publish()
    end
  end

  readFileAsync(SYSFS_ROOT .. "/proc/net/wireless", function(wirelessRaw, _err)
    local _wifiIface, qualityPct = parseWireless(wirelessRaw)

    local radioDone = false
    local devDone = false
    local function checkBoth()
      if radioDone and devDone then
        finish()
      end
    end

    runAsync({ NMCLI_BIN, "radio", "wifi" }, function(radioRes)
      if radioRes.exitCode == 0 then
        state.network.wifiEnabled = trim(radioRes.stdout):lower() == "enabled"
      end
      radioDone = true
      checkBoth()
    end, 4000)

    runAsync({ NMCLI_BIN, "-t", "-f", "TYPE,STATE,DEVICE,CONNECTION", "dev" }, function(res)
      if res.exitCode ~= 0 then
        devDone = true
        checkBoth()
        return
      end

      local foundActive = false
      for line in (res.stdout or ""):gmatch("[^\r\n]+") do
        local parts = splitNmcliLine(line)
        local devType = parts[1]
        local devState = parts[2]
        local devName = parts[3] or ""
        local connName = parts[4] or ""

        if devState == "connected" then
          if devType == "wifi" then
            state.network.connected = true
            state.network.type = "wifi"
            state.network.device = devName
            state.network.ssid = connName
            state.network.signal = qualityPct or state.network.signal
            foundActive = true
            break
          elseif devType == "ethernet" then
            state.network.connected = true
            state.network.type = "ethernet"
            state.network.device = devName
            state.network.ssid = connName
            state.network.signal = 100
            foundActive = true
            break
          end
        end
      end

      if not foundActive then
        state.network.connected = false
        state.network.type = "none"
        state.network.ssid = ""
        state.network.device = ""
        state.network.signal = 0
        state.network.ip = ""
        devDone = true
        checkBoth()
        return
      end

      if state.network.device ~= "" then
        runAsync({ IP_BIN, "-br", "-4", "addr", "show", state.network.device }, function(ipRes)
          if ipRes.exitCode == 0 and ipRes.stdout ~= "" then
            state.network.ip = ipRes.stdout:match("%s+(%d+%.%d+%.%d+%.%d+)/") or ""
          else
            state.network.ip = ""
          end
          devDone = true
          checkBoth()
        end, 4000)
      else
        state.network.ip = ""
        devDone = true
        checkBoth()
      end
    end, 5000)
  end)
end

local function scanNetworks()
  if scanInFlight then
    return
  end
  scanInFlight = true
  runAsync({ NMCLI_BIN, "-t", "-f", "NAME", "connection", "show" }, function(savedRes)
    local saved = {}
    if savedRes and savedRes.exitCode == 0 and savedRes.stdout then
      for line in savedRes.stdout:gmatch("[^\r\n]+") do
        saved[unescapeNmcli(line)] = true
      end
    end

    runAsync({ NMCLI_BIN, "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY,CHAN,FREQ", "dev", "wifi" }, function(res)
      scanInFlight = false
      if res.exitCode ~= 0 or not res.stdout then
        publish()
        return
      end
      local list = {}
      local seen = {}

      for line in res.stdout:gmatch("[^\r\n]+") do
        local parts = splitNmcliLine(line)
        local inUse = (parts[1] == "*")
        local ssid = parts[2] or ""
        local signal = tonumber(parts[3]) or 0
        local security = parts[4] or ""
        local chan = parts[5] or ""
        local freq = parts[6] or ""

        if ssid ~= "" and not seen[ssid] then
          seen[ssid] = true
          local isSecured = (security ~= "" and security ~= "--")
          list[#list + 1] = {
            inUse = inUse,
            ssid = ssid,
            signal = signal,
            security = security,
            secured = isSecured,
            saved = (saved[ssid] == true),
            channel = chan,
            frequency = freq,
          }
        end
      end

      table.sort(list, function(a, b)
        if a.inUse ~= b.inUse then
          return a.inUse
        end
        return a.signal > b.signal
      end)

      state.networks = list
      publish()
    end, 8000)
  end, 5000)
end

local function pollAll()
  if suspended then
    return
  end
  local pending = 2
  local function donePart()
    pending -= 1
    if pending == 0 then
      publish()
    end
  end
  pollBattery(donePart)
  pollNetwork(donePart)
end

-- ── Command handling ─────────────────────────────────────────────────────────

noctalia.state.watch(COMMAND_KEY, function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  local action = cmd.action

  if action == "set_profile" and POWER_PROFILES[cmd.profile] then
    runAsync({ POWERPROFILESCTL_BIN, "set", cmd.profile }, function(res)
      if res.exitCode == 0 then
        local osd = PROFILE_OSD[cmd.profile]
        if osd then
          noctalia.osd.show(osd.glyph, noctalia.tr(osd.key))
        end
      end
      pollBattery()
    end, 5000)
  elseif action == "wifi_toggle" and type(cmd.enabled) == "boolean" then
    local target = cmd.enabled and "on" or "off"
    runAsync({ NMCLI_BIN, "radio", "wifi", target }, function(res)
      if res.exitCode == 0 then
        noctalia.osd.show(
          cmd.enabled and "wifi" or "wifi-off",
          noctalia.tr(cmd.enabled and "osd.wifi_on" or "osd.wifi_off"),
          { inactive = not cmd.enabled }
        )
      end
      pollNetwork()
    end, 5000)
  elseif action == "rescan" then
    runAsync({ NMCLI_BIN, "dev", "wifi", "rescan" }, function(_res)
      scanNetworks()
    end, 15000)
  elseif action == "connect" and type(cmd.ssid) == "string" and cmd.ssid ~= "" then
    local argv = { NMCLI_BIN, "dev", "wifi", "connect", cmd.ssid }
    local usedPassword = false
    if type(cmd.password) == "string" and cmd.password ~= "" then
      table.insert(argv, "password")
      table.insert(argv, cmd.password)
      usedPassword = true
    end
    runAsync(argv, function(res)
      if res and res.exitCode ~= 0 then
        local msg = trim(res.stderr)
        if msg == "" then
          msg = trim(res.stdout)
        end
        if msg == "" then
          msg = noctalia.tr("panel.connection_failed")
        end
        state.connectError = {
          ssid = cmd.ssid,
          message = msg,
          needsPassword = usedPassword or cmd.requiresPassword == true,
          time = noctalia.nowMs(),
        }
      else
        state.connectError = nil
        noctalia.osd.show("wifi", noctalia.tr("osd.connected", { ssid = cmd.ssid }))
      end
      pollNetwork(function()
        publish()
        scanNetworks()
      end)
    end, 15000)
  elseif action == "disconnect" then
    local dev = type(cmd.device) == "string" and cmd.device ~= "" and cmd.device or state.network.device
    if dev ~= "" then
      runAsync({ NMCLI_BIN, "dev", "disconnect", dev }, function(res)
        if res.exitCode == 0 then
          noctalia.osd.show("wifi-off", noctalia.tr("osd.disconnected"), { inactive = true })
        end
        pollNetwork(function()
          publish()
          scanNetworks()
        end)
      end, 5000)
    end
  elseif action == "forget" and type(cmd.ssid) == "string" and cmd.ssid ~= "" then
    runAsync({ NMCLI_BIN, "connection", "delete", "id", cmd.ssid }, function(res)
      if res.exitCode == 0 then
        noctalia.osd.show("trash", noctalia.tr("osd.forgotten", { ssid = cmd.ssid }), { inactive = true })
      end
      pollNetwork(function()
        publish()
        scanNetworks()
      end)
    end, 5000)
  elseif action == "clear_connect_error" then
    state.connectError = nil
    publish()
  elseif action == "scan_networks" then
    scanNetworks()
  elseif action == "refresh" then
    pollAll()
  end
end)

-- ── Lifecycle ────────────────────────────────────────────────────────────────

local function applyPollInterval()
  local intervalSec = math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 30), 1, 300)
  noctalia.setUpdateInterval(intervalSec * 1000)
end

function update()
  pollAll()
end

function onConfigChanged()
  applyPollInterval()
  publish()
  pollAll()
end

function onSuspend()
  suspended = true
end

function onResume()
  suspended = false
  pollAll()
end

applyPollInterval()
pollAll()
