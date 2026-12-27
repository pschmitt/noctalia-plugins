--!nonstrict
-- Screencast indicator poller — the headless [[service]] entry.
--
-- A live xdg-desktop-portal capture appears as a PipeWire link touching an
-- xdg-desktop-portal node. Query that graph directly instead of depending on
-- an external busctl watcher or a shared /tmp state file. `@pw-cli@` is
-- substituted by the Nix package, so the only prerequisite is the PipeWire
-- session that portal-based screensharing already requires.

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

local PW_CLI = "@pw-cli@"
local POLL_TIMEOUT_MS = 5000
local lastKey = ""
local initialized = false
local prevActive = false
local polling = false
local stopPending = false
local lastCommand = 0
local poll

local function pollMs()
  return math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 2), 1, 30) * 1000
end

local function parseListing(raw, wantedType)
  local objects = {}
  local current = nil

  for line in raw:gmatch("[^\r\n]+") do
    local id, objectType = line:match("^%s*id%s+(%d+),%s+type%s+([^/]+)/")
    if id then
      current = nil
      if objectType == wantedType then
        current = { id = id }
        table.insert(objects, current)
      end
    elseif current then
      local key, value = line:match("^%s+([%w_.%-]+)%s*=%s*\"(.*)\"%s*$")
      if key then
        current[key] = value
      end
    end
  end

  return objects
end

local function portalGraph(nodeRaw, linkRaw)
  local portalNodes = {}
  local nodeInfo = {}
  for _, node in ipairs(parseListing(nodeRaw, "PipeWire:Interface:Node")) do
    local name = node["node.name"] or ""
    nodeInfo[node.id] = { name = name, clientId = node["client.id"] }
    if name:find("xdg-desktop-portal", 1, true) then
      portalNodes[node.id] = true
    end
  end

  local records = {}
  local seen = {}
  local linkIds = {}
  for _, link in ipairs(parseListing(linkRaw, "PipeWire:Interface:Link")) do
    local input = link["link.input.node"] or ""
    local output = link["link.output.node"] or ""
    if portalNodes[input] or portalNodes[output] then
      table.insert(linkIds, link.id)
      for _, id in ipairs({ input, output }) do
        if id ~= "" and not portalNodes[id] then
          local info = nodeInfo[id]
          if info and info.name ~= "" then
            local key = info.clientId or info.name
            if not seen[key] then
              seen[key] = true
              table.insert(records, { name = info.name, clientId = info.clientId })
            end
          end
        end
      end
    end
  end

  table.sort(linkIds, function(left, right)
    return tonumber(left) < tonumber(right)
  end)
  return records, linkIds
end

local function fetchClientInfo(clientIds, index, results, callback)
  if index > #clientIds then
    callback(results)
    return
  end
  local id = clientIds[index]
  runAsync({ PW_CLI, "info", id }, function(result)
    if result.exitCode == 0 then
      local out = result.stdout or ""
      results[id] = {
        pid = out:match('application%.process%.id = "(%d+)"'),
        name = out:match('application%.name = "([^"]*)"'),
      }
    end
    fetchClientInfo(clientIds, index + 1, results, callback)
  end, POLL_TIMEOUT_MS)
end

local function publish(apps)
  local active = #apps > 0
  local parts = {}
  local names = {}
  for _, app in ipairs(apps) do
    table.insert(parts, (app.name or "") .. ":" .. tostring(app.pid or ""))
    if app.name and app.name ~= "" then
      table.insert(names, app.name)
    end
  end
  local key = tostring(active) .. "|" .. table.concat(parts, ",")
  if key == lastKey then
    return
  end
  lastKey = key

  if initialized and active ~= prevActive then
    if active then
      local label = #names > 0 and ("Sharing: " .. table.concat(names, ", ")) or "Screen sharing started"
      noctalia.osd.show("screen-share", label)
    else
      noctalia.osd.show("screen-share-off", "Screen sharing stopped", { inactive = true })
    end
  end
  initialized = true
  prevActive = active

  noctalia.state.set("screencast_status", {
    active = active,
    apps = apps,
  })
end

local function fail(message)
  polling = false
  noctalia.log("pw-cli failed: " .. noctalia.string.trim(message or "unknown error"))
  publish({})
end

local function publishCommand(command, success, message)
  noctalia.state.set("screencast_action", {
    n = command.n,
    action = command.action,
    success = success,
    message = message or "",
  })
end

local function finishStop(command, failed)
  stopPending = false
  if #failed == 0 then
    publishCommand(command, true, "Screen sharing stopped")
  else
    publishCommand(command, false, `Could not remove PipeWire link(s): {table.concat(failed, ", ")}`)
  end
  poll()
end

local function destroyLinks(command, linkIds, index, failed)
  if index > #linkIds then
    finishStop(command, failed)
    return
  end

  local linkId = linkIds[index]
  runAsync({ PW_CLI, "destroy", linkId }, function(result)
    if result.exitCode ~= 0 then
      table.insert(failed, linkId)
    end
    destroyLinks(command, linkIds, index + 1, failed)
  end, POLL_TIMEOUT_MS)
end

local function stopSharing(command)
  if stopPending then
    return
  end
  stopPending = true

  runAsync({ PW_CLI, "ls", "Node" }, function(result)
    if result.exitCode ~= 0 then
      stopPending = false
      publishCommand(command, false, noctalia.string.trim(result.stderr or "pw-cli failed"))
      return
    end

    local nodeOut = result.stdout or ""
    if not nodeOut:find("xdg-desktop-portal", 1, true) then
      stopPending = false
      publishCommand(command, false, "No active screencast links found")
      publish({})
      return
    end

    runAsync({ PW_CLI, "ls", "Link" }, function(linkResult)
      if linkResult.exitCode ~= 0 then
        stopPending = false
        publishCommand(command, false, noctalia.string.trim(linkResult.stderr or "pw-cli failed"))
        return
      end

      local _, linkIds = portalGraph(nodeOut, linkResult.stdout or "")
      if #linkIds == 0 then
        stopPending = false
        publishCommand(command, false, "No active screencast links found")
        poll()
        return
      end
      destroyLinks(command, linkIds, 1, {})
    end, POLL_TIMEOUT_MS)
  end, POLL_TIMEOUT_MS)
end

poll = function()
  if polling then
    return
  end
  polling = true

  runAsync({ PW_CLI, "ls", "Node" }, function(result)
    if result.exitCode ~= 0 then
      fail(result.stderr)
      return
    end

    local nodeOut = result.stdout or ""
    -- Fast path: skip parsing and skip spawning `pw-cli ls Link` when no
    -- portal capture node exists at all.
    if not nodeOut:find("xdg-desktop-portal", 1, true) then
      polling = false
      publish({})
      return
    end

    runAsync({ PW_CLI, "ls", "Link" }, function(linkResult)
      if linkResult.exitCode ~= 0 then
        fail(linkResult.stderr)
        return
      end

      local records = portalGraph(nodeOut, linkResult.stdout or "")
      local clientIds = {}
      for _, record in ipairs(records) do
        if record.clientId then
          table.insert(clientIds, record.clientId)
        end
      end

      fetchClientInfo(clientIds, 1, {}, function(infoByClient)
        polling = false
        local apps = {}
        for _, record in ipairs(records) do
          local info = record.clientId and infoByClient[record.clientId]
          table.insert(apps, {
            name = (info and info.name and info.name ~= "" and info.name) or record.name,
            pid = info and info.pid,
          })
        end
        table.sort(apps, function(left, right)
          return left.name < right.name
        end)
        publish(apps)
      end)
    end, POLL_TIMEOUT_MS)
  end, POLL_TIMEOUT_MS)
end

local initialCommand = noctalia.state.get("screencast_cmd")
if type(initialCommand) == "table" then
  lastCommand = tonumber(initialCommand.n) or 0
end

noctalia.state.watch("screencast_cmd", function(command)
  if type(command) ~= "table" then
    return
  end
  local nonce = tonumber(command.n) or 0
  if nonce <= lastCommand then
    return
  end
  lastCommand = nonce
  if command.action == "stop" then
    stopSharing(command)
  end
end)

noctalia.setUpdateInterval(pollMs())
poll()

function update()
  noctalia.setUpdateInterval(pollMs())
  poll()
end

function onConfigChanged()
  noctalia.setUpdateInterval(pollMs())
end

function onResume()
  poll()
end
