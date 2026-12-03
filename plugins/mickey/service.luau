noctalia.state.set("mickey_input_state", { mode = "local" })
noctalia.state.set("mickey_away_cursor", false)

local away = false
local revision = 0

local function updateCursor()
  revision += 1
  local request = revision
  noctalia.state.set("mickey_away_cursor", false)
  if not away then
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
      local x, y = point.x - output.x, point.y - output.y
      if x >= 0 and y >= 0 and x < output.width and y < output.height then
        noctalia.state.set("mickey_away_cursor", { output = output.name, x = x, y = y })
        return
      end
    end
  end, 1000)
end

function onOutputsChanged()
  updateCursor()
end

-- Mickey's control socket answers `follow` with one tab-separated status line
-- now and one per change: the focused PC (0 is this PC, n the nth peer),
-- `here` or `elsewhere` (whether this PC is the one controlled now), then
-- `online:<name>` or `offline:<name>` per peer. The loop prints `off` while
-- no Mickey is running and reconnects every STREAM_RETRY_S seconds.
local STREAM_RETRY_S = 2
local STREAM_SCRIPT = "while :; do "
  .. "printf \"follow\\n\" | @socat@ -t 1000000000 - "
  .. "\"UNIX-CONNECT:$XDG_RUNTIME_DIR/mickey/control.sock\" 2>/dev/null; "
  .. "echo off; sleep " .. tostring(STREAM_RETRY_S) .. "; done"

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

noctalia.runStream("sh -c '" .. STREAM_SCRIPT .. "'", function(line)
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
  noctalia.state.set("mickey_input_state", state)
  local nowAway = status ~= nil and not status.here
  if nowAway ~= away then
    away = nowAway
    updateCursor()
  end
end)
