--!nonstrict
-- Syncthing global pause — the [[shortcut]] control-center tile.
--
-- Active while Syncthing is running normally; click to pause all devices
-- (Syncthing's global pause), click again to resume. Mirrors the state
-- published by the poller service.

local initial = noctalia.state.get("st.snapshot")
local snapshot = type(initial) == "table" and initial or nil
local cmdNonce = 0

local function allPaused()
  return snapshot ~= nil
    and snapshot.devices.configured > 0
    and snapshot.devices.paused >= snapshot.devices.configured
end

local function reachable()
  if not snapshot then
    return false
  end
  local s = snapshot.state
  return s ~= "offline" and s ~= "unconfigured" and s ~= "unauthorized"
end

local function render()
  shortcut.setLabel(noctalia.tr("shortcut.label"))
  shortcut.setIcon("cloud-network", "cloud-pause")
  shortcut.setActive(reachable() and not allPaused())
  shortcut.setEnabled(reachable())
end

noctalia.state.watch("st.snapshot", function(val)
  snapshot = type(val) == "table" and val or nil
  render()
end)

function onClick()
  local paused = allPaused()
  local action = paused and "resume_all" or "pause_all"
  cmdNonce += 1
  noctalia.state.set("st.cmd", {
    n = `{noctalia.nowMs()}-{cmdNonce}`,
    action = action,
  })
  if paused then
    noctalia.osd.show("cloud-network", noctalia.tr("osd.resumed-all"))
  else
    noctalia.osd.show("cloud-pause", noctalia.tr("osd.paused-all"), { inactive = true })
  end
end

render()
