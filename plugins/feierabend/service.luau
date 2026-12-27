--!nonstrict
-- Feierabend countdown poller — headless [[service]] entry.
--
-- Tails state_file and event_file asynchronously with noctalia.readFileAsync,
-- accepts instant IPC pushes via onIpc(), publishes state only on change, and
-- shows a shell OSD popup on abort/achieved transitions.

local STATE_KEY = "feierabend_countdown"

local cachedStatePath = ""
local cachedEventPath = ""
local cachedPollMs = 1000

local polling = false
local pollGen = 0
local suspended = false

local lastPublished = nil -- { active = bool, seconds = number, event = string }

local function trim(s)
  return noctalia.string.trim(s or "")
end

local function refreshConfig()
  cachedPollMs = math.clamp(math.floor(tonumber(noctalia.getConfig("poll_interval")) or 1), 1, 10) * 1000

  local sf = trim(noctalia.getConfig("state_file") or "")
  if sf == "" then
    sf = "~/.local/state/feierabend-countdown"
  end
  cachedStatePath = noctalia.expandPath(sf)

  local ef = trim(noctalia.getConfig("event_file") or "")
  if ef == "" then
    ef = "~/.local/state/feierabend-event"
  end
  cachedEventPath = noctalia.expandPath(ef)

  noctalia.setUpdateInterval(cachedPollMs)
end

local function applyState(active, seconds, event)
  local prevEvent = lastPublished and lastPublished.event or ""
  if
    lastPublished ~= nil
    and lastPublished.active == active
    and lastPublished.seconds == seconds
    and prevEvent == event
  then
    return
  end

  lastPublished = {
    active = active,
    seconds = seconds,
    event = event,
  }

  noctalia.state.set(STATE_KEY, {
    active = active,
    seconds = seconds,
    event = event,
  })

  if event ~= prevEvent then
    if event == "cancelled" then
      noctalia.osd.show("beer", noctalia.tr("event.cancelled"), { inactive = true })
    elseif event == "achieved" then
      noctalia.osd.show("beer", noctalia.tr("event.achieved"))
    end
  end
end

local function poll()
  if suspended or polling then
    return
  end
  polling = true
  local myGen = pollGen

  local stateRaw = nil
  local eventRaw = nil
  local remaining = 2

  local function finish()
    remaining -= 1
    if remaining > 0 then
      return
    end
    if myGen ~= pollGen then
      return
    end
    polling = false

    local seconds = stateRaw and tonumber(trim(stateRaw)) or nil
    local event = eventRaw and trim(eventRaw) or ""
    if event ~= "cancelled" and event ~= "achieved" then
      event = ""
    end

    applyState(seconds ~= nil, seconds or 0, event)
  end

  if not noctalia.readFileAsync(cachedStatePath, function(contents, _err)
    stateRaw = contents
    finish()
  end) then
    finish()
  end

  if not noctalia.readFileAsync(cachedEventPath, function(contents, _err)
    eventRaw = contents
    finish()
  end) then
    finish()
  end
end

function update()
  poll()
end

function onConfigChanged()
  pollGen += 1
  polling = false
  refreshConfig()
  poll()
end

function onSuspend()
  suspended = true
end

function onResume()
  suspended = false
  pollGen += 1
  polling = false
  poll()
end

-- Allow external scripts (`zhj feierabend`) to push countdown ticks or
-- terminal events immediately without waiting for the next poll interval:
--   noctalia msg plugin pschmitt/feierabend:poller countdown 120
--   noctalia msg plugin pschmitt/feierabend:poller cancelled
--   noctalia msg plugin pschmitt/feierabend:poller achieved
--   noctalia msg plugin pschmitt/feierabend:poller clear
--   noctalia msg plugin pschmitt/feierabend:poller refresh
function onIpc(event, payload)
  if event == "countdown" then
    local sec = tonumber(trim(payload))
    if sec ~= nil then
      applyState(true, sec, "")
    end
  elseif event == "cancelled" or event == "achieved" then
    applyState(false, 0, event)
  elseif event == "clear" then
    applyState(false, 0, "")
  elseif event == "refresh" then
    poll()
  end
end

refreshConfig()
poll()
