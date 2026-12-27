--!nonstrict
-- OBS Studio — headless [[service]] entry.
--
-- Talks to obs-websocket through `obs-cli` rather than reimplementing its
-- protocol. Custom buttons can call obs-cli or any host-configured command
-- through the same argument-array runAsync() every action here uses -- no
-- shell, no quoting to get wrong, and no dependency on private utilities.

local configFile = require("./lib/config.luau")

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

local SNAPSHOT = "obs.snapshot"
local COMMAND = "obs.command"
local PANEL_OPEN_KEY = "obs.panel_open"
local STATUS_TIMEOUT_MS = 4000
local ACTION_TIMEOUT_MS = 8000
local CUSTOM_BUTTONS_FILE = "obs-studio.yaml"
local FILE_CACHE_TTL_MS = 60000

local snapshot = {
  connected = false,
  currentScene = "",
  scenes = {}, -- array of { name = ..., index = ... }
  recording = false,
  streaming = false,
  virtualcam = false,
  micMuted = nil, -- boolean, or nil when mic_input_name isn't configured
  error = "",
  customButtons = {},
  previewPath = "",
}

local polling = false
local panelIsOpen = noctalia.state.get(PANEL_OPEN_KEY) == true

-- After a launch, poll faster than the configured refresh_interval for a
-- while so the bar/panel pick up the new connection within a couple of
-- seconds of OBS actually starting. When OBS stays disconnected, back off to
-- a slower interval so we don't fork obs-cli every few seconds while idle.
local FAST_POLL_MS = 1000
local FAST_POLL_TICKS = 30
local fastPollTicksLeft = 0

-- Async file caches for password_file and obs-studio.yaml to avoid blocking
-- the main thread with synchronous readFile() on every poll.
local cachedPassword = ""
local cachedPasswordPath = ""
local passwordLoadedAt = 0
local passwordLoading = false
local passwordWaiters = {}

local cachedCustomButtons = {}
local customButtonsLoadedAt = 0
local customButtonsLoading = false
local customButtonsWaiters = {}

local function trim(value)
  return noctalia.string.trim(tostring(value or ""))
end

local function normalIntervalMs()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("refresh_interval")) or 5), 2, 60) * 1000
end

local function disconnectedIntervalMs()
  return math.min(60000, math.max(normalIntervalMs() * 2, 15000))
end

local function syncPollInterval()
  if fastPollTicksLeft > 0 then
    noctalia.setUpdateInterval(FAST_POLL_MS)
  elseif snapshot.connected then
    noctalia.setUpdateInterval(normalIntervalMs())
  else
    noctalia.setUpdateInterval(disconnectedIntervalMs())
  end
end

local function passwordPath()
  local raw = trim(noctalia.getConfig("password_file"))
  if raw == "" then
    return ""
  end
  return noctalia.expandPath(raw)
end

local function ensurePassword(onReady)
  local path = passwordPath()
  if path == "" then
    cachedPassword = ""
    cachedPasswordPath = ""
    passwordLoadedAt = noctalia.nowMs()
    onReady()
    return
  end
  local now = noctalia.nowMs()
  if path == cachedPasswordPath and passwordLoadedAt > 0 and (now - passwordLoadedAt) < FILE_CACHE_TTL_MS then
    onReady()
    return
  end
  table.insert(passwordWaiters, onReady)
  if passwordLoading then
    return
  end
  passwordLoading = true
  local targetPath = path
  local queued = noctalia.readFileAsync(targetPath, function(content, _err)
    passwordLoading = false
    cachedPasswordPath = targetPath
    cachedPassword = content and trim(content) or ""
    passwordLoadedAt = noctalia.nowMs()
    local waiters = passwordWaiters
    passwordWaiters = {}
    for _, cb in ipairs(waiters) do
      cb()
    end
  end)
  if not queued then
    passwordLoading = false
    local waiters = passwordWaiters
    passwordWaiters = {}
    for _, cb in ipairs(waiters) do
      cb()
    end
  end
end

local function customButtonsPath()
  local xdg = noctalia.getenv("XDG_CONFIG_HOME")
  if type(xdg) == "string" and xdg ~= "" then
    return xdg .. "/noctalia/" .. CUSTOM_BUTTONS_FILE
  end
  return noctalia.expandPath("~/.config/noctalia/" .. CUSTOM_BUTTONS_FILE)
end

local function parseCustomButtons(text)
  if not text or text == "" then
    return {}
  end
  local ok, parsed = pcall(configFile.parse, text)
  if not ok or type(parsed) ~= "table" then
    noctalia.log("obs-studio: failed to parse " .. CUSTOM_BUTTONS_FILE)
    return {}
  end
  local buttons = {}
  for _, button in parsed.buttons or {} do
    if type(button.label) == "string" and button.label ~= "" then
      table.insert(buttons, {
        label = button.label,
        icon = type(button.icon) == "string" and button.icon ~= "" and button.icon or "player-play",
        obs_cli = type(button.obs_cli) == "table" and button.obs_cli or nil,
        command = type(button.command) == "table" and button.command or nil,
        filter_source = type(button.filter_source) == "string" and button.filter_source ~= "" and button.filter_source or nil,
        filter_name = type(button.filter_name) == "string" and button.filter_name ~= "" and button.filter_name or nil,
        filter_action = type(button.filter_action) == "string" and button.filter_action ~= "" and button.filter_action or "toggle",
        state_filter_source = type(button.state_filter_source) == "string" and button.state_filter_source ~= "" and button.state_filter_source or nil,
        state_filter_name = type(button.state_filter_name) == "string" and button.state_filter_name ~= "" and button.state_filter_name or nil,
        active_scene = type(button.active_scene) == "string" and button.active_scene ~= "" and button.active_scene or nil,
        bg = type(button.bg) == "string" and button.bg ~= "" and button.bg or nil,
        fg = type(button.fg) == "string" and button.fg ~= "" and button.fg or nil,
      })
    end
  end
  return buttons
end

local function ensureCustomButtons(force, onReady)
  local now = noctalia.nowMs()
  if not force and customButtonsLoadedAt > 0 and (now - customButtonsLoadedAt) < FILE_CACHE_TTL_MS then
    snapshot.customButtons = cachedCustomButtons
    if onReady then onReady() end
    return
  end
  if onReady then
    table.insert(customButtonsWaiters, onReady)
  end
  if customButtonsLoading then
    return
  end
  customButtonsLoading = true
  local queued = noctalia.readFileAsync(customButtonsPath(), function(text, _err)
    customButtonsLoading = false
    cachedCustomButtons = parseCustomButtons(text)
    snapshot.customButtons = cachedCustomButtons
    customButtonsLoadedAt = noctalia.nowMs()
    local waiters = customButtonsWaiters
    customButtonsWaiters = {}
    for _, cb in ipairs(waiters) do
      cb()
    end
  end)
  if not queued then
    customButtonsLoading = false
    local waiters = customButtonsWaiters
    customButtonsWaiters = {}
    for _, cb in ipairs(waiters) do
      cb()
    end
  end
end

local function invalidateCaches()
  passwordLoadedAt = 0
  customButtonsLoadedAt = 0
end

-- Base argv shared by every obs-cli invocation: binary, connection flags, and
-- (only when configured) the cached password flag.
local function obsCliArgv(subArgs, wantJson)
  local cli = trim(noctalia.getConfig("obs_cli_path"))
  local host = trim(noctalia.getConfig("host"))
  local argv = {
    cli ~= "" and cli or "obs-cli",
    "-H", host ~= "" and host or "localhost",
    "-P", tostring(tonumber(noctalia.getConfig("port")) or 6277),
  }
  if cachedPassword ~= "" then
    table.insert(argv, "-p")
    table.insert(argv, cachedPassword)
  end
  if wantJson then
    table.insert(argv, "-j")
  end
  for _, arg in subArgs do
    table.insert(argv, tostring(arg))
  end
  return argv
end

local function publish()
  noctalia.state.set(SNAPSHOT, snapshot)
end

-- ── Scene screenshot preview ─────────────────────────────────────────────────

local previewToggle = false
local capturingScreenshot = false

local function captureScreenshot(onDone)
  if not panelIsOpen or noctalia.getConfig("panel_show_screenshot") == false or not snapshot.connected or snapshot.currentScene == "" then
    if onDone then onDone() end
    return
  end
  if capturingScreenshot then
    if onDone then onDone() end
    return
  end
  capturingScreenshot = true
  ensurePassword(function()
    if not panelIsOpen or not snapshot.connected or snapshot.currentScene == "" then
      capturingScreenshot = false
      if onDone then onDone() end
      return
    end
    previewToggle = not previewToggle
    local runtimeDir = noctalia.getenv("XDG_RUNTIME_DIR") or "/tmp"
    local targetPath = string.format("%s/noctalia-obs-preview-%s.jpg", runtimeDir, previewToggle and "1" or "2")
    local argv = obsCliArgv({
      "source", "screenshot",
      "-o", targetPath,
      "-f", "jpg",
      "--compression-quality", "75",
      "--width", "480",
      "--height", "270",
      snapshot.currentScene,
    }, false)
    runAsync(argv, function(result)
      capturingScreenshot = false
      if result.exitCode == 0 then
        snapshot.previewPath = targetPath
        publish()
      end
      if onDone then onDone() end
    end, STATUS_TIMEOUT_MS)
  end)
end

-- ── Polling ──────────────────────────────────────────────────────────────────

local function pollButtonStates(onDone)
  local buttons = snapshot.customButtons
  local filterChecks = {}
  for _, button in ipairs(buttons) do
    if button.active_scene then
      button.active = snapshot.currentScene == button.active_scene
    else
      local filterSource = button.state_filter_source or button.filter_source
      local filterName = button.state_filter_name or button.filter_name
      if filterSource and filterName then
        table.insert(filterChecks, { button = button, source = filterSource, name = filterName })
      else
        button.active = nil
      end
    end
  end

  if #filterChecks == 0 then
    onDone()
    return
  end

  local remaining = #filterChecks
  for _, check in ipairs(filterChecks) do
    runAsync(
      obsCliArgv({ "-q", "filter", "status", check.source, check.name }, false),
      function(result)
        check.button.active = result.exitCode == 0
        remaining -= 1
        if remaining == 0 then
          onDone()
        end
      end,
      STATUS_TIMEOUT_MS
    )
  end
end

local function pollMicMute(onDone)
  local micInput = trim(noctalia.getConfig("mic_input_name"))
  if micInput == "" then
    snapshot.micMuted = nil
    onDone()
    return
  end
  runAsync(obsCliArgv({ "input", "is-muted", micInput }, false), function(result)
    if result.exitCode == 0 then
      snapshot.micMuted = trim(result.stdout) == "enabled"
    end
    onDone()
  end, STATUS_TIMEOUT_MS)
end

local function pollVirtualcam(onDone)
  runAsync(obsCliArgv({ "-q", "virtualcam", "status" }, false), function(result)
    snapshot.virtualcam = result.exitCode == 0
    onDone()
  end, STATUS_TIMEOUT_MS)
end

local function pollStream(onDone)
  runAsync(obsCliArgv({ "-q", "stream", "status" }, false), function(result)
    snapshot.streaming = result.exitCode == 0
    onDone()
  end, STATUS_TIMEOUT_MS)
end

local function pollRecord(onDone)
  runAsync(obsCliArgv({ "-q", "record", "status" }, false), function(result)
    snapshot.recording = result.exitCode == 0
    onDone()
  end, STATUS_TIMEOUT_MS)
end

local function pollScenes(onDone)
  runAsync(obsCliArgv({ "scene", "list" }, true), function(result)
    if result.exitCode ~= 0 then
      onDone()
      return
    end
    local ok, decoded = pcall(noctalia.json.decode, result.stdout or "")
    if not ok or type(decoded) ~= "table" then
      onDone()
      return
    end
    local scenes = {}
    for _, scene in decoded do
      if type(scene) == "table" and type(scene.sceneName) == "string" then
        table.insert(scenes, {
          name = scene.sceneName,
          index = tonumber(scene.sceneIndex) or 0,
        })
      end
    end
    table.sort(scenes, function(a, b) return a.index < b.index end)
    snapshot.scenes = scenes
    onDone()
  end, STATUS_TIMEOUT_MS)
end

local function poll(forceButtons)
  if polling then return end
  polling = true

  ensurePassword(function()
    runAsync(obsCliArgv({ "scene", "current" }, false), function(result)
      if result.exitCode ~= 0 then
        local wasConnected = snapshot.connected
        snapshot.connected = false
        snapshot.currentScene = ""
        snapshot.scenes = {}
        snapshot.recording = false
        snapshot.streaming = false
        snapshot.virtualcam = false
        snapshot.micMuted = nil
        snapshot.previewPath = ""
        local reason = trim(result.stderr)
        if reason ~= "" and wasConnected then
          noctalia.log("obs-studio: not reachable: " .. reason)
        end
        snapshot.error = noctalia.tr("panel.not_reachable")
        syncPollInterval()
        publish()
        polling = false
        return
      end

      local previousScene = snapshot.currentScene
      local newScene = trim(result.stdout)
      local sceneChanged = (previousScene ~= "" and previousScene ~= newScene)
      local needInitialScreenshot = (snapshot.previewPath == "")

      snapshot.connected = true
      snapshot.currentScene = newScene
      snapshot.error = ""
      if fastPollTicksLeft > 0 then
        fastPollTicksLeft = 0
      end
      syncPollInterval()

      -- Run independent status queries in parallel; gate panel-only queries
      -- (scene list, custom button filter states, screenshots) on panelIsOpen.
      local tasks = { pollRecord, pollStream, pollVirtualcam, pollMicMute }
      if panelIsOpen then
        table.insert(tasks, pollScenes)
        table.insert(tasks, function(done)
          ensureCustomButtons(forceButtons == true, function()
            pollButtonStates(done)
          end)
        end)
      end

      local remaining = #tasks
      local function taskDone()
        remaining -= 1
        if remaining == 0 then
          publish()
          polling = false
          if panelIsOpen and (sceneChanged or needInitialScreenshot) then
            captureScreenshot()
          end
        end
      end

      for _, fn in ipairs(tasks) do
        fn(taskDone)
      end
    end, STATUS_TIMEOUT_MS)
  end)
end

-- ── Commands ─────────────────────────────────────────────────────────────────

-- Start OBS as a transient user service (no `--scope`) with no callback or
-- timeout so Noctalia launches it detached, never kills it after a timeout,
-- and restarts of noctalia.service never tear down OBS's cgroup.
local function launchArgv()
  local cmd = trim(noctalia.getConfig("launch_command"))
  if cmd == "" then cmd = "obs" end
  local argv = { "systemd-run", "--user", "--collect", "--" }
  for token in cmd:gmatch("%S+") do
    table.insert(argv, token)
  end
  return argv
end

local function launchObs()
  local argv = launchArgv()
  noctalia.log("obs-studio: launching " .. table.concat(argv, " "))
  fastPollTicksLeft = FAST_POLL_TICKS
  syncPollInterval()
  if not noctalia.runAsync(argv) then
    noctalia.notifyError(noctalia.tr("notify.launch_failed_title"), table.concat(argv, " "))
  end
end

function onRecordingSavedAction(id, savedPath)
  if type(savedPath) ~= "string" or savedPath == "" then
    return
  end
  if id == "open" then
    noctalia.openPath(savedPath)
  elseif id == "reveal" then
    noctalia.revealPath(savedPath)
  end
end

local function extractSavedPath(stdout)
  for line in (stdout or ""):gmatch("[^\r\n]+") do
    local candidate = trim(line):match("(/[%S]+%.%w+)%s*$") or trim(line)
    if candidate:sub(1, 1) == "/" and noctalia.fileExists(candidate) then
      return candidate
    end
  end
  return nil
end

local function run(argv, notifyOnError, onSuccess)
  runAsync(argv, function(result)
    if result.exitCode ~= 0 then
      if notifyOnError then
        noctalia.notifyError(noctalia.tr("notify.action_failed_title"), trim(result.stderr))
      end
    elseif onSuccess then
      onSuccess(result)
    end
    poll()
    if panelIsOpen then
      captureScreenshot()
    end
  end, ACTION_TIMEOUT_MS)
end

local function runObs(subArgs, notifyOnError, onSuccess)
  ensurePassword(function()
    run(obsCliArgv(subArgs, false), notifyOnError, onSuccess)
  end)
end

local function switchScene(name)
  if type(name) ~= "string" or name == "" then return end
  runObs({ "scene", "switch", name }, true, function()
    noctalia.osd.show("movie", name)
  end)
end

local function stepSceneWithList(direction)
  local scenes = snapshot.scenes
  if #scenes == 0 then return end
  local currentIndex = 1
  for i, scene in scenes do
    if scene.name == snapshot.currentScene then
      currentIndex = i
      break
    end
  end
  local nextIndex = ((currentIndex - 1 + direction) % #scenes) + 1
  switchScene(scenes[nextIndex].name)
end

local function stepScene(direction)
  if #snapshot.scenes > 0 then
    stepSceneWithList(direction)
    return
  end
  ensurePassword(function()
    pollScenes(function()
      stepSceneWithList(direction)
    end)
  end)
end

local FILTER_ACTIONS = { toggle = true, enable = true, disable = true }

local function runFilter(source, name, action)
  if type(source) ~= "string" or source == "" or type(name) ~= "string" or name == "" then return end
  if not FILTER_ACTIONS[action] then action = "toggle" end
  runObs({ "filter", action, source, name }, true)
end

local function toggleMute()
  local micInput = trim(noctalia.getConfig("mic_input_name"))
  if micInput ~= "" then
    local nextMuted = not (snapshot.micMuted == true)
    runObs({ "input", "toggle-mute", micInput }, true, function()
      noctalia.osd.show(
        nextMuted and "microphone-off" or "microphone",
        nextMuted and "OBS mic muted" or "OBS mic unmuted",
        { inactive = nextMuted }
      )
    end)
  else
    noctalia.notifyError(noctalia.tr("notify.mic_input_missing_title"), noctalia.tr("notify.mic_input_missing_message"))
  end
end

noctalia.state.watch(PANEL_OPEN_KEY, function(open)
  local isOpen = open == true
  if isOpen == panelIsOpen then
    return
  end
  panelIsOpen = isOpen
  if panelIsOpen then
    poll(false)
    if snapshot.connected then
      captureScreenshot()
    end
  end
end)

noctalia.state.watch(COMMAND, function(cmd)
  if type(cmd) ~= "table" then return end
  local action = cmd.action

  if action == "switch_scene" then
    switchScene(cmd.scene)
  elseif action == "next_scene" then
    stepScene(1)
  elseif action == "prev_scene" then
    stepScene(-1)
  elseif action == "toggle_record" then
    local nextRec = not snapshot.recording
    runObs({ "record", "toggle" }, true, function(result)
      noctalia.osd.show(
        "player-record",
        nextRec and "Recording started" or "Recording stopped",
        { inactive = not nextRec }
      )
      if not nextRec then
        local savedPath = extractSavedPath(result.stdout)
        if savedPath then
          noctalia.notify(noctalia.tr("notify.recording_saved_title"), savedPath, {
            actions = {
              { id = "open", label = noctalia.tr("notify.open") },
              { id = "reveal", label = noctalia.tr("notify.reveal") },
            },
            onAction = "onRecordingSavedAction",
            context = savedPath,
          })
        end
      end
    end)
  elseif action == "toggle_stream" then
    local nextStream = not snapshot.streaming
    runObs({ "stream", "toggle" }, true, function()
      noctalia.osd.show(
        "broadcast",
        nextStream and "Stream started" or "Stream stopped",
        { inactive = not nextStream }
      )
    end)
  elseif action == "toggle_virtualcam" then
    local nextVcam = not snapshot.virtualcam
    runObs({ "virtualcam", "toggle" }, true, function()
      noctalia.osd.show(
        "camera",
        nextVcam and "Virtual camera on" or "Virtual camera off",
        { inactive = not nextVcam }
      )
    end)
  elseif action == "toggle_mute" then
    toggleMute()
  elseif action == "refresh" then
    poll(true)
    if panelIsOpen and snapshot.connected then
      captureScreenshot()
    end
  elseif action == "screenshot" then
    captureScreenshot()
  elseif action == "obs_cmd" then
    launchObs()
  elseif action == "run_obs_cli" and type(cmd.args) == "table" then
    runObs(cmd.args, true)
  elseif action == "run_command" and type(cmd.args) == "table" and #cmd.args > 0 then
    run(cmd.args, true)
  elseif action == "run_filter" then
    runFilter(cmd.source, cmd.name, cmd.filter_action)
  end
end)

function update()
  poll()
  if panelIsOpen and snapshot.connected and fastPollTicksLeft == 0 then
    captureScreenshot()
  end
  if fastPollTicksLeft > 0 then
    fastPollTicksLeft -= 1
    if snapshot.connected or fastPollTicksLeft == 0 then
      fastPollTicksLeft = 0
      syncPollInterval()
    end
  end
end

function onConfigChanged()
  invalidateCaches()
  syncPollInterval()
  poll(true)
end

function onResume()
  invalidateCaches()
  poll(true)
end

syncPollInterval()
ensureCustomButtons(true)
publish()
poll()
