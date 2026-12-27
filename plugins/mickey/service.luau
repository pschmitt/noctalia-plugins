--!nonstrict

local STATE_KEY = "mickey_input_state"
local CURSOR_KEY = "mickey_away_cursor"
local COMMAND_KEY = "mickey_command"
local ACTION_KEY = "mickey_action"

noctalia.state.set(STATE_KEY, { mode = "local" })
noctalia.state.set(CURSOR_KEY, false)

local away = false
local revision = 0
local lastCommand = 0
local recalling = false

local function updateCursor()
  revision += 1
  local request = revision
  noctalia.state.set(CURSOR_KEY, false)
  if not away then
    return
  end
  if noctalia.compositor.name() ~= "hyprland" then
    return
  end

  noctalia.runAsync({ "@hyprctl@", "-j", "cursorpos" }, function(result)
    if request ~= revision or result.exitCode ~= 0 then
      return
    end
    local ok, point = pcall(noctalia.json.decode, result.stdout)
    if not ok or type(point) ~= "table" or type(point.x) ~= "number" or type(point.y) ~= "number" then
      return
    end
    for _, output in noctalia.outputs() do
      local outW = output.width or ((output.pixelWidth or 0) / (output.scaleFactor or output.scale or 1))
      local outH = output.height or ((output.pixelHeight or 0) / (output.scaleFactor or output.scale or 1))
      local x, y = point.x - output.x, point.y - output.y
      if x >= 0 and y >= 0 and x < outW and y < outH then
        noctalia.state.set(CURSOR_KEY, { output = output.name, x = x, y = y })
        return
      end
    end
  end, 1000)
end

local function recallInput(cmd)
  if recalling then
    return
  end
  recalling = true
  local accepted = noctalia.runAsync({ "@mickey@", "home" }, function(result)
    recalling = false
    local ok = result.exitCode == 0
    if ok then
      noctalia.osd.show("mouse", "Input returned")
    end
    noctalia.state.set(ACTION_KEY, {
      n = cmd.n,
      action = "recall",
      ok = ok,
    })
  end, 3000)
  if not accepted then
    recalling = false
    noctalia.state.set(ACTION_KEY, {
      n = cmd.n,
      action = "recall",
      ok = false,
    })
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
  if cmd.action == "recall" then
    recallInput(cmd)
  end
end)

function onOutputsChanged()
  updateCursor()
end

-- Mickey's control socket answers `follow` with one tab-separated status line
-- now and one per change: the focused PC (0 is this PC, n the nth peer),
-- `here` or `elsewhere` (whether this PC is the one controlled now), then
-- `online:<name>` or `offline:<name>` per peer. When the socket does not exist
-- we back off to IDLE_RETRY_S seconds without spawning socat.
local STREAM_RETRY_S = 2
local IDLE_RETRY_S = 8
local STREAM_SCRIPT = "while :; do "
  .. "if [ -S \"$XDG_RUNTIME_DIR/mickey/control.sock\" ]; then "
  .. "printf \"follow\\n\" | @socat@ -t 1000000000 - "
  .. "\"UNIX-CONNECT:$XDG_RUNTIME_DIR/mickey/control.sock\" 2>/dev/null; "
  .. "echo off; sleep " .. tostring(STREAM_RETRY_S) .. "; "
  .. "else echo off; sleep " .. tostring(IDLE_RETRY_S) .. "; fi; "
  .. "done"

local lastLine = nil

local function parseStatus(line)
  local fields = string.split(line, "\t")
  local focus = tonumber(fields[1])
  local here = fields[2]
  if focus == nil or (here ~= "here" and here ~= "elsewhere") then
    return nil
  end
  local peers = {}
  for index = 3, #fields do
    local name = fields[index]:match("^online:(.*)$") or fields[index]:match("^offline:(.*)$")
    if name == nil then
      return nil
    end
    table.insert(peers, name)
  end
  if focus > #peers then
    return nil
  end
  return { focus = focus, here = here == "here", peers = peers }
end

noctalia.runStream(STREAM_SCRIPT, function(line)
  if line == lastLine then
    return
  end
  lastLine = line
  local status = parseStatus(line)
  local state = { mode = "local", connected = status ~= nil }
  if status ~= nil then
    if status.focus > 0 then
      state.mode = "recallable"
      state.destination = status.peers[status.focus]
    elseif not status.here then
      state.mode = "away"
    end
  end
  noctalia.state.set(STATE_KEY, state)
  local nowAway = status ~= nil and not status.here
  if nowAway ~= away then
    away = nowAway
    updateCursor()
  end
end)

function onResume()
  lastLine = nil
  if away then
    updateCursor()
  end
end
