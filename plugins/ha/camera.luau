--!nonstrict

-- Live camera pictures. camera-stream.py loads and decodes them and hands the
-- frames to a ui.pixelStream through a socket; nothing of that passes through
-- here. A view is live as long as it is drawn: the helper ends by itself a few
-- seconds after the last one is gone, and view() starts it again when needed.

local shared = require("./shared.luau")

local M = {}

-- The helper says something every few seconds; after this silence it is gone.
local SILENCE_MS = 15000
local RETRY_MS = 3000
local PLACEHOLDER_RATIO = 9 / 16

local streams = {} -- by entity id
local serial = 0
local entry = "view"
local onChange = function() end

-- name keeps the sockets of the panel and the popup apart.
function M.setup(name, changed)
  entry = name
  onChange = changed
end

local function quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

local function isRunning(stream)
  return stream.running and noctalia.nowMs() - stream.heardAt < SILENCE_MS
end

local function start(entityId, stream)
  local now = noctalia.nowMs()
  if now - (stream.startedAt or -RETRY_MS) < RETRY_MS then return end
  local pluginDir, dataDir = noctalia.pluginDir(), noctalia.pluginDataDir()
  if not pluginDir or not dataDir then return end
  serial += 1
  local path = dataDir .. "/" .. entry .. "-" .. tostring(serial) .. ".sock"
  local command = "exec " .. quote(pluginDir .. "/camera-stream.py")
    .. " " .. quote(shared.trim(noctalia.getConfig("server_file")))
    .. " " .. quote(shared.trim(noctalia.getConfig("token_file")))
    .. " " .. quote(entityId)
    .. " " .. quote(path)
  if noctalia.getConfig("allow_insecure_tls") == true then command = command .. " --insecure" end
  stream.startedAt = now
  stream.heardAt = now
  stream.path = path
  stream.connected = false
  stream.source = nil
  stream.running = noctalia.runStream(command, function(line)
    if stream.path ~= path then return end
    stream.heardAt = noctalia.nowMs()
    local word, rest = line:match("^(%S+)%s*(.*)$")
    if word == "size" then
      local width, height = rest:match("^(%d+) (%d+)$")
      stream.width, stream.height = tonumber(width), tonumber(height)
      stream.connected = true
      stream.error = nil
      noctalia.state.set("ha.camera_live", entityId)
    elseif word == "pictures" or word == "video" then
      stream.source = word
    elseif word == "error" then
      stream.error = rest
    elseif word == "closed" then
      stream.running = false
      stream.connected = false
      if noctalia.state.get("ha.camera_live") == entityId then noctalia.state.set("ha.camera_live", "") end
    else
      return
    end
    onChange()
  end) == true
end

-- "Live" once there are pictures, otherwise what is going on.
function M.statusText(entityId)
  local stream = streams[entityId]
  if stream ~= nil and stream.connected then return "Live" end
  if stream ~= nil and stream.error then return "No picture" end
  return "Connecting…"
end

-- The picture, as wide as asked for. snapshot is shown until it is live.
function M.view(entityId, width, maxHeight, snapshot)
  local stream = streams[entityId]
  if stream == nil then
    stream = {}
    streams[entityId] = stream
  end
  if not isRunning(stream) then start(entityId, stream) end
  local ratio = stream.width and stream.height / stream.width or PLACEHOLDER_RATIO
  local height = math.floor(math.min(maxHeight, width * ratio))
  if stream.connected then
    return ui.pixelStream({
      key = "camera-" .. stream.path,
      path = stream.path,
      width = width,
      height = height,
      radius = 12,
      -- Rounded corners need a filled area; only a tall picture gets bars.
      fit = width * ratio > maxHeight and "contain" or "cover",
    })
  end
  if type(snapshot) == "string" and snapshot ~= "" then
    return ui.image({ key = "camera-snapshot-" .. entityId, path = snapshot, width = width, height = height, radius = 12, fit = "contain" })
  end
  return ui.column({
    key = "camera-wait-" .. entityId,
    width = width,
    height = height,
    radius = 12,
    fill = "surface_container/0.58",
    align = "center",
    justify = "center",
    gap = 8,
  }, {
    ui.glyph({ name = stream.error and "camera-off" or "camera", size = 28, color = "on_surface_variant" }),
    ui.label({ text = stream.error or M.statusText(entityId), fontSize = 12, color = "on_surface/0.78", maxLines = 2 }),
  })
end

return M
