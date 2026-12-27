--!nonstrict
-- Touch keyboard controller service.
--
-- Polls Squeekboard's running state with zero-fork `noctalia.processMatches`
-- and runs the packaged helper only for explicit user actions (`toggle`,
-- `show`, `hide`). Actions arriving while another command is in flight are
-- queued rather than dropped.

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

local STATE_KEY = "touch_keyboard"
local POLL_MS = 5000

local busy = false
local polling = false
local pendingAction = nil
local lastEnabled, lastError = nil, nil

local runAction

local function publish(enabled, failed)
  if enabled == lastEnabled and failed == lastError then
    return
  end
  lastEnabled, lastError = enabled, failed
  noctalia.state.set(STATE_KEY, { enabled = enabled, error = failed })
end

local function pollStatus()
  if busy or polling then
    return
  end
  polling = true
  local accepted = noctalia.processMatches(function(matched)
    polling = false
    if not busy then
      publish(matched == true, false)
    end
  end, "squeekboard", ".squeekboard-wr")
  if not accepted then
    polling = false
  end
end

runAction = function(action)
  if busy then
    pendingAction = action
    return
  end
  busy = true
  runAsync({ "touch-keyboard", action }, function(result)
    busy = false
    local enabled = noctalia.string.trim(result.stdout or "") == "enabled"
    local failed = result.exitCode ~= 0
    publish(enabled, failed)
    if not failed then
      noctalia.osd.show(
        enabled and "keyboard" or "keyboard-off",
        enabled and "Touch keyboard on" or "Touch keyboard off",
        { inactive = not enabled }
      )
    end
    if pendingAction ~= nil then
      local nextAction = pendingAction
      pendingAction = nil
      runAction(nextAction)
    end
  end, 3000)
end

function onIpc(action)
  if action == "toggle" or action == "show" or action == "hide" then
    runAction(action)
  end
end

function update()
  pollStatus()
end

function onResume()
  pollStatus()
end

noctalia.setUpdateInterval(POLL_MS)
pollStatus()
