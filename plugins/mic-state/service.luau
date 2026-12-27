--!nonstrict
-- The mute button and volume control target the selected physical source that
-- feeds the processed voice source. The device list excludes virtual sources.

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

local STATE_KEY = "mic_state"
local COMMAND_KEY = "mic_state.command"
local ACTION_KEY = "mic_state.action"

local state = { known = false, muted = false, volume = 100, sources = {}, activeSource = "", error = "" }
local polling = false
local pollAgain = false
local volumeRevision = 0
local applyingPreferred = false
local cachedPersistedSource = nil
local persistedLoaded = false
local selectCaptureSource
local setVolume
local poll

local function pollIntervalMs()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval_ms")) or 5000), 250, 60000)
end

local function maxVolume()
  return noctalia.getConfig("allow_volume_boost") == true and 150 or 100
end

local function finishPoll()
  polling = false
  if pollAgain then
    pollAgain = false
    poll()
  end
end

local function settingsPath()
  local dataDir = noctalia.pluginDataDir()
  return dataDir and (dataDir .. "/settings.json") or nil
end

local function loadPersistedSource()
  local path = settingsPath()
  if not path then
    persistedLoaded = true
    return
  end
  local queued = noctalia.readFileAsync(path, function(raw, _err)
    persistedLoaded = true
    if raw then
      local ok, data = pcall(noctalia.json.decode, raw)
      if ok and type(data) == "table" and type(data.captureSource) == "string" and data.captureSource ~= "" then
        cachedPersistedSource = data.captureSource
      else
        cachedPersistedSource = nil
      end
    else
      cachedPersistedSource = nil
    end
    poll()
  end)
  if not queued then
    persistedLoaded = true
  end
end

local function preferredSource()
  if cachedPersistedSource and cachedPersistedSource ~= "" then
    return cachedPersistedSource
  end
  local configured = noctalia.string.trim(noctalia.getConfig("capture_source") or "auto")
  if configured ~= "" and configured ~= "auto" then
    return configured
  end
  return nil
end

local function publish()
  noctalia.state.set(STATE_KEY, state)
end

local function publishAction(requestId, action, ok, err)
  if not requestId then
    return
  end
  noctalia.state.set(ACTION_KEY, {
    requestId = requestId,
    action = action,
    ok = ok,
    error = err or "",
  })
end

local function setError(message)
  state.error = message
  publish()
end

local function findRnnoiseFilterId(raw)
  local currentId = nil
  for line in (raw or ""):gmatch("[^\r\n]+") do
    local id, objectType = line:match("^%s*id%s+(%d+),%s+type%s+([^/]+)/")
    if id then
      currentId = objectType == "PipeWire:Interface:Node" and id or nil
    elseif currentId and line:find('node.name = "rnnoise_source"', 1, true) then
      return currentId
    end
  end
  return nil
end

poll = function()
  if polling then
    pollAgain = true
    return
  end
  polling = true
  local requestedVolumeRevision = volumeRevision

  runAsync({ "pactl", "-f", "json", "list", "sources" }, function(result)
    if result.exitCode ~= 0 then
      state.known = false
      state.sources = {}
      setError("Could not read audio sources")
      finishPoll()
      return
    end

    local ok, sources = pcall(noctalia.json.decode, result.stdout or "[]")
    if not ok or type(sources) ~= "table" then
      state.known = false
      state.sources = {}
      setError("Could not parse audio sources")
      finishPoll()
      return
    end

    local filtered = {}
    local known = false
    for _, source in ipairs(sources) do
      local props = source.properties or {}
      local api = props["device.api"]
      local mediaClass = props["media.class"] or ""
      local name = source.name or ""
      if api and mediaClass == "Audio/Source" and not name:match("%.monitor$") then
        filtered[#filtered + 1] = {
          name = name,
          description = source.description or name,
          muted = source.mute == true,
          volume = (function()
            local volume = source.volume or {}
            local first = volume["front-left"] or volume["mono"] or volume["front-center"]
            return first and first.value_percent and tonumber(first.value_percent:match("[%d%.]+")) or nil
          end)(),
        }
      end

      if name == "rnnoise_source" then
        known = true
      end
    end
    table.sort(filtered, function(a, b) return a.description < b.description end)
    state.known = known
    state.sources = filtered

    runAsync({ "pw-link", "-l" }, function(linkResult)
      state.activeSource = ""
      if linkResult.exitCode == 0 then
        local inCaptureInputs = false
        for line in (linkResult.stdout or ""):gmatch("[^\r\n]+") do
          if line:match("^capture%.rnnoise_source:input_") then
            inCaptureInputs = true
          elseif inCaptureInputs and line:match("^%S") then
            inCaptureInputs = false
          elseif inCaptureInputs then
            local name = line:match("|<%- ([^:]+):")
            if name then
              state.activeSource = name
              break
            end
          end
        end
      end
      local clampTarget = nil
      for _, source in ipairs(state.sources) do
        if source.name == state.activeSource then
          state.muted = source.muted
          if requestedVolumeRevision == volumeRevision then
            local maximum = maxVolume()
            if source.volume and source.volume > maximum then
              clampTarget = maximum
              state.volume = maximum
              source.volume = maximum
            else
              state.volume = source.volume or state.volume
            end
          end
          break
        end
      end
      state.error = state.known and "" or "Processed microphone is unavailable"
      publish()
      if clampTarget ~= nil then
        setVolume(clampTarget, true)
      end
      if persistedLoaded then
        local preferred = preferredSource()
        local sourceAvailable = false
        for _, source in ipairs(state.sources) do
          if source.name == preferred then
            sourceAvailable = true
            break
          end
        end
        if preferred and sourceAvailable and state.activeSource ~= preferred and not applyingPreferred then
          applyingPreferred = true
          selectCaptureSource(preferred, false, function() applyingPreferred = false end)
        end
      end
      finishPoll()
    end, 1000)
  end, 1500)
end

local function toggleMute()
  local sourceName = state.activeSource
  if sourceName == "" then
    setError("Could not find the active microphone input")
    return
  end
  local muted = not state.muted
  local previous = state.muted
  state.muted = muted
  for _, source in ipairs(state.sources) do
    if source.name == sourceName then
      source.muted = muted
      break
    end
  end
  publish()
  local target = muted and "1" or "0"
  runAsync({ "pactl", "set-source-mute", sourceName, target }, function(result)
    if result.exitCode ~= 0 then
      state.muted = previous
      for _, source in ipairs(state.sources) do
        if source.name == sourceName then
          source.muted = previous
          break
        end
      end
      setError("Could not change microphone mute")
    else
      noctalia.osd.show(
        muted and "microphone-off" or "microphone",
        muted and "Muted" or "Microphone on",
        { inactive = muted }
      )
      poll()
    end
  end, 1000)
end

setVolume = function(value, silent)
  local sourceName = state.activeSource
  if sourceName == "" then
    if not silent then
      setError("Could not find the active microphone input")
    end
    return
  end
  local target = math.clamp(math.floor(tonumber(value) or state.volume), 0, maxVolume())
  local previous = state.volume
  volumeRevision += 1
  state.volume = target
  for _, source in ipairs(state.sources) do
    if source.name == sourceName then
      source.volume = target
      break
    end
  end
  if not silent then
    publish()
  end
  runAsync({ "pactl", "set-source-volume", sourceName, tostring(target) .. "%" }, function(result)
    if result.exitCode ~= 0 then
      state.volume = previous
      for _, source in ipairs(state.sources) do
        if source.name == sourceName then
          source.volume = previous
          break
        end
      end
      if not silent then
        setError("Could not change microphone volume")
      end
    elseif not silent then
      noctalia.osd.show(
        state.muted and "microphone-off" or "microphone",
        (target > 100 and "Boost · " or "") .. tostring(target) .. "%",
        { progress = math.clamp(target / 100, 0, 1), inactive = state.muted }
      )
      poll()
    end
  end, 1000)
end

local function changeVolume(detents)
  local step = tonumber(noctalia.getConfig("scroll_step")) or 5
  setVolume((tonumber(state.volume) or 100) + detents * step, false)
end

selectCaptureSource = function(name, persist, done, requestId)
  local actionName = name and "set_capture_source" or "reset_capture_source"
  local function finish(ok, err)
    publishAction(requestId, actionName, ok, err)
    if done then
      done()
    end
  end

  if name then
    local allowed = false
    for _, source in ipairs(state.sources) do
      if source.name == name then
        allowed = true
        break
      end
    end
    if not allowed then
      finish(false, "Selected capture device is not available")
      return
    end
  end

  runAsync({ "pw-cli", "ls", "Node" }, function(result)
    if result.exitCode ~= 0 then
      setError("Could not find the RNNoise filter")
      finish(false, "Could not find the RNNoise filter")
      return
    end

    local filterId = findRnnoiseFilterId(result.stdout or "")
    if not filterId then
      setError("Could not find the RNNoise filter")
      finish(false, "Could not find the RNNoise filter")
      return
    end

    local encodedName = name and noctalia.json.encode(name)
    local target = encodedName and ('{ "node.name" = ' .. encodedName .. ' }')
      or '{ "media.class" = "Audio/Source", "device.api" = "alsa" }'
    runAsync({
      "pw-metadata", "-n", "filters", tostring(filterId), "filter.smart.target", target, "Spa:String:JSON",
    }, function(metadataResult)
      if metadataResult.exitCode ~= 0 then
        setError("Could not switch the RNNoise input")
        finish(false, "Could not switch the RNNoise input")
      else
        if persist then
          cachedPersistedSource = name
          local path = settingsPath()
          if path then
            if name then
              noctalia.writeFile(path, noctalia.json.encode({ captureSource = name }))
            else
              noctalia.removeFile(path)
            end
          end
        end
        poll()
        finish(true, "")
      end
    end, 1500)
  end, 1500)
end

noctalia.state.watch(COMMAND_KEY, function(command)
  if type(command) ~= "table" then
    return
  end
  if command.action == "refresh" then
    poll()
  elseif command.action == "toggle_mute" then
    toggleMute()
  elseif command.action == "set_volume" then
    setVolume(command.value, false)
  elseif command.action == "change_volume" then
    local detents = tonumber(command.delta)
    if detents then
      changeVolume(detents)
    else
      changeVolume(command.direction == "up" and 1 or -1)
    end
  elseif command.action == "set_capture_source" and type(command.name) == "string" then
    selectCaptureSource(command.name, true, nil, command.requestId)
  elseif command.action == "reset_capture_source" then
    selectCaptureSource(nil, true, nil, command.requestId)
  end
end)

function onIpc(event)
  if event == "toggle_mute" then
    toggleMute()
  end
end

-- pactl subscribe reports source volume, mute, server and card changes.
-- Match "on source #" (plain search) rather than "on source", so PipeWire
-- source-output events from our own mic-meter never cause a poll storm.
-- Reconnect automatically if PipeWire restarts.
local SUBSCRIBE_SCRIPT = "while :; do pactl subscribe 2>/dev/null; echo reconnect; sleep 2; done"

noctalia.runStream(SUBSCRIBE_SCRIPT, function(line)
  if line == "reconnect"
    or line:find("on source #", 1, true)
    or line:find("on server", 1, true)
    or line:find("on card", 1, true)
  then
    poll()
  end
end)

noctalia.setUpdateInterval(pollIntervalMs())
loadPersistedSource()
poll()

function update()
  noctalia.setUpdateInterval(pollIntervalMs())
  poll()
end

function onConfigChanged()
  noctalia.setUpdateInterval(pollIntervalMs())
  poll()
end

function onResume()
  poll()
end
