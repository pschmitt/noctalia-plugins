--!nonstrict
-- Local daemon snapshots only. No cross-host SSH and no replay of edge hooks:
-- a fresh widget immediately recovers current state.
--
-- Snapshots are streamed (`lan-mouse cli input-state --watch` prints one JSON
-- line per routing change), so an idle shell spawns nothing per second. While
-- lan-mouse.service is inactive the stream script only re-checks the unit
-- every STREAM_RETRY_S seconds. poll_interval is a slow safety net that
-- re-reads a snapshot when the unit is known to be running.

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

local STATUS_KEY = "lan_mouse_status"
local COMMAND_KEY = "lan_mouse_cmd"
local ACTION_KEY = "lan_mouse_action"
local STREAM_RETRY_S = 10

local polling = false
local generation = 0
local lastSentinel = nil
local lastCommand = 0

local function pollMs()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 30), 1, 300) * 1000
end

local function validSnapshot(snapshot)
  return type(snapshot) == "table" and type(snapshot.incoming) == "table" and type(snapshot.peers) == "table"
end

local function publish(snapshot, active)
  local known = type(snapshot) == "table"
  local incoming = known and snapshot.incoming or {}
  noctalia.state.set(STATUS_KEY, {
    serviceActive = active,
    controlKnown = known and snapshot.pending == nil,
    pendingPeer = known and snapshot.pending or nil,
    away = known and snapshot.outgoing ~= nil,
    peerName = known and snapshot.outgoing or nil,
    incoming = #incoming > 0,
    incomingFrom = table.concat(incoming, ", "),
    captureEnabled = known and snapshot.capture_enabled == true,
    emulationEnabled = known and snapshot.emulation_enabled == true,
    peers = known and snapshot.peers or {},
  })
end

local function publishAction(cmd, ok, err)
  noctalia.state.set(ACTION_KEY, {
    n = cmd.n,
    action = cmd.action,
    peerId = cmd.peerId,
    ok = ok,
    error = err or "",
  })
end

local function poll()
  if polling then
    return
  end
  polling = true
  generation += 1
  local request = generation
  runAsync({ "lan-mouse", "cli", "input-state" }, function(result)
    if request ~= generation then
      return
    end
    local ok, snapshot = false, nil
    if result.exitCode == 0 then
      ok, snapshot = pcall(noctalia.json.decode, result.stdout or "")
    end
    if ok and validSnapshot(snapshot) then
      polling = false
      publish(snapshot, true)
      return
    end
    -- Check the unit to distinguish stopped from running-but-state-unavailable,
    -- publishing once with the confirmed unit state.
    runAsync({ "@systemctl@", "--user", "is-active", "--quiet", "lan-mouse.service" }, function(status)
      if request == generation then
        polling = false
        publish(nil, status.exitCode == 0)
      end
    end, 1000)
  end, 1500)
end

local function controlService(cmd)
  local start = cmd.start == true
  local action = start and "start" or "stop"
  local configured = noctalia.string.trim(noctalia.getConfig(action .. "_command") or "")
  local target = configured ~= "" and configured or { "@systemctl@", "--user", action, "lan-mouse.service" }
  runAsync(target, function(result)
    local ok = result.exitCode == 0
    local err = noctalia.string.trim(result.stderr or "")
    if not ok then
      noctalia.log("lan-mouse " .. action .. " command failed: " .. err)
    else
      noctalia.osd.show(
        start and "mouse" or "mouse-off",
        start and "Lan Mouse started" or "Lan Mouse stopped",
        { inactive = not start }
      )
      lastSentinel = nil
      poll()
    end
    publishAction(cmd, ok, err)
  end, 5000)
end

local function togglePeer(cmd)
  local peerId = cmd.peerId
  if peerId == nil then
    publishAction(cmd, false, "Missing peer id")
    return
  end
  local activate = cmd.activate == true
  local action = activate and "activate" or "deactivate"
  local peerLabel = (type(cmd.peerName) == "string" and cmd.peerName ~= "")
    and cmd.peerName
    or ("Peer " .. tostring(peerId))
  runAsync({ "lan-mouse", "cli", action, tostring(peerId) }, function(result)
    local ok = result.exitCode == 0
    local err = noctalia.string.trim(result.stderr or "")
    if not ok then
      noctalia.log("lan-mouse cli " .. action .. " " .. tostring(peerId) .. " failed: " .. err)
    else
      noctalia.osd.show(
        activate and "plug-connected" or "plug-off",
        peerLabel .. (activate and " enabled" or " disabled"),
        { inactive = not activate }
      )
      poll()
    end
    publishAction(cmd, ok, err)
  end, 3000)
end

local function goBack(cmd)
  local configured = noctalia.string.trim(noctalia.getConfig("go_back_command") or "")
  if configured == "" then
    configured = "~/.config/lan-mouse/go-back"
  end
  local path = noctalia.expandPath(configured)
  runAsync({ path }, function(result)
    local ok = result.exitCode == 0
    local err = noctalia.string.trim(result.stderr or "")
    if not ok then
      noctalia.log("lan-mouse go-back failed: " .. err)
    else
      noctalia.osd.show("mouse", "Input returned")
      poll()
    end
    publishAction(cmd, ok, err)
  end, 5000)
end

local function openGui()
  local command = noctalia.string.trim(noctalia.getConfig("gui_command") or "")
  -- Launch detached in a transient user unit with no callback or timeout so
  -- Noctalia neither kills the GUI after 5 s nor tears it down on reload.
  if command == "" or command == "lan-mouse" then
    noctalia.runAsync({ "@systemd-run@", "--user", "--collect", "--", "lan-mouse" })
  else
    noctalia.runAsync({ "@systemd-run@", "--user", "--collect", "--", "sh", "-c", command })
  end
end

local initialCommand = noctalia.state.get(COMMAND_KEY)
if type(initialCommand) == "table" then
  lastCommand = tonumber(initialCommand.n) or 0
end

noctalia.state.watch(COMMAND_KEY, function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  local nonce = tonumber(cmd.n) or 0
  if nonce <= lastCommand then
    return
  end
  lastCommand = nonce
  if cmd.action == "control_service" then
    controlService(cmd)
  elseif cmd.action == "toggle_peer" then
    togglePeer(cmd)
  elseif cmd.action == "go_back" then
    goBack(cmd)
  elseif cmd.action == "open_gui" then
    openGui()
  end
end)

-- Stdout lines: a JSON snapshot, "inactive" (unit stopped) or "down" (unit
-- running but the watch ended / IPC unavailable). Sentinels repeat while the
-- condition lasts, so only publish when one changes.
local function onStreamLine(line)
  if line == "inactive" or line == "down" then
    if lastSentinel == line then
      return
    end
    lastSentinel = line
    generation += 1
    polling = false
    publish(nil, line == "down")
    return
  end
  local ok, snapshot = pcall(noctalia.json.decode, line)
  if ok and validSnapshot(snapshot) then
    lastSentinel = nil
    generation += 1
    polling = false
    publish(snapshot, true)
  end
end

local STREAM_SCRIPT = "while :; do "
  .. "if @systemctl@ --user is-active --quiet lan-mouse.service; then "
  .. "lan-mouse cli input-state --watch 2>/dev/null; "
  .. "if @systemctl@ --user is-active --quiet lan-mouse.service; then echo down; else echo inactive; fi; "
  .. "else echo inactive; fi; "
  .. "sleep " .. tostring(STREAM_RETRY_S) .. "; done"

publish(nil, false)
noctalia.setUpdateInterval(pollMs())
noctalia.runStream(STREAM_SCRIPT, onStreamLine)

function update()
  noctalia.setUpdateInterval(pollMs())
  -- The stream reports the unit stopping within STREAM_RETRY_S; skip the
  -- safety-net read while it is known to be inactive.
  if lastSentinel == "inactive" then
    return
  end
  poll()
end

function onConfigChanged()
  noctalia.setUpdateInterval(pollMs())
end

function onResume()
  lastSentinel = nil
  polling = false
  poll()
end
