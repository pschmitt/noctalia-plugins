--!nonstrict
-- Syncthing detail panel — the [[panel]] entry.
--
-- Header with live state + refresh and a pause toggle that targets whatever
-- is on screen (bulk pause-all/resume-all on the list views, the single
-- selected folder/device in a detail view), segmented Folders/Devices tabs,
-- list views with right-click context menus and live sync progress rings, and
-- folder/device detail pages with clickable file reveal and QR pairing.

local statusIcon = require("./lib/status_icon.luau")
local stateColors = require("./lib/state_colors.luau")
local rowIcons = require("./lib/row_icons.luau")

local PANEL_PADDING = 14

local snapshot = nil
local isOpen = false
local cmdNonce = 0
-- Active view: "folders" | "devices" | "folder" | "device"
local view = "folders"
local devicesVisible = false
local selectedFolderId = nil
local selectedDeviceId = nil
local folderDetail = nil
local folderDetailLoading = false
local deviceQr = nil
local deviceQrLoading = false
local render

-- Busy / optimistic states with timeout fallbacks so failed commands never
-- leave controls wedged.
local RESCAN_TIMEOUT_MS = 5000
local START_TIMEOUT_MS = 15000
local PAUSE_TIMEOUT_MS = 8000
local SPIN_INTERVAL_MS = 100
local SPIN_STEP_DEG = 30
local BUSY_GLYPHS = { "hourglass-empty", "hourglass-low", "hourglass-high", "hourglass" }
local BUSY_INTERVAL_MS = 200

local rescanSince = nil
local startingSince = nil
-- { target = "bulk-folders" | "bulk-devices" | "folder:<id>" | "device:<id>", expectedPaused = bool, since = ms }
local pausePending = nil
local spinAngle = 0
local spinElapsedMs = 0
local busyFrame = 1
local busyElapsedMs = 0

local function tr(key, subst)
  return noctalia.tr(key, subst)
end

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function sendCmd(action, folderId, deviceId)
  cmdNonce += 1
  local command = {
    n = `{noctalia.nowMs()}-{cmdNonce}`,
    action = action,
  }
  if folderId then
    command.folder = folderId
  end
  if deviceId then
    command.device = deviceId
  end
  noctalia.state.set("st.cmd", command)
end

local function selectedFolder()
  if not snapshot or not selectedFolderId then
    return nil
  end
  for _, folder in snapshot.folders do
    if folder.id == selectedFolderId then
      return folder
    end
  end
  return nil
end

local function selectedDevice()
  if not snapshot or not selectedDeviceId then
    return nil
  end
  for _, device in snapshot.devicesList do
    if device.id == selectedDeviceId then
      return device
    end
  end
  return nil
end

local function deviceSyncing(device)
  local completion = device.completion or -1
  return device.connected and not device.paused and completion >= 0 and completion < 100
end

local function deviceState(device)
  if device.paused then
    return "paused"
  end
  if not device.connected then
    return "error"
  end
  return deviceSyncing(device) and "syncing" or "idle"
end

local function splitTimestamp(value)
  return (value or ""):match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d)")
end

local function shortTimestamp(value)
  local date, time = splitTimestamp(value)
  return date and `{date} {time}` or value or ""
end

local function formatBytes(bytes)
  local units = { "B", "KB", "MB", "GB", "TB" }
  local value = tonumber(bytes) or 0
  local index = 1
  while value >= 1024 and index < #units do
    value /= 1024
    index += 1
  end
  local rounded = (value >= 10 or index == 1) and tostring(math.round(value)) or string.format("%.1f", value)
  return `{rounded} {units[index]}`
end

local UNCONFIGURED_DETAILS = {
  ["no-url"] = "detail.no-url",
  ["no-api-key"] = "detail.no-api-key",
  ["no-folders"] = "detail.no-folders",
}

local function statusSummary()
  if not snapshot then
    return tr("state.connecting")
  end
  local state = snapshot.state
  if state == "unconfigured" and UNCONFIGURED_DETAILS[snapshot.detail] then
    return tr(UNCONFIGURED_DETAILS[snapshot.detail])
  end
  if state == "idle" then
    if snapshot.devices.configured > 0 then
      return tr("summary.idle-devices", {
        connected = snapshot.devices.connected,
        configured = snapshot.devices.configured,
      })
    end
    return tr("summary.idle-no-devices")
  end
  if state == "syncing" then
    local count = math.max(snapshot.totals.syncingFolders, 1)
    local key = count == 1 and "summary.syncing-folder" or "summary.syncing-folders"
    return tr(key, { count = count })
  end
  return tr(`summary.{state}`)
end

local function allFoldersPaused()
  return snapshot ~= nil
    and snapshot.totals.monitoredFolders > 0
    and snapshot.totals.pausedFolders >= snapshot.totals.monitoredFolders
end

local function allDevicesPaused()
  return snapshot ~= nil
    and snapshot.devices.configured > 0
    and snapshot.devices.paused >= snapshot.devices.configured
end

local function bulkPauseKind()
  return (view == "folders" or view == "folder") and "folders" or "devices"
end

local function bulkPaused()
  return bulkPauseKind() == "folders" and allFoldersPaused() or allDevicesPaused()
end

local function bulkPauseLabel(paused)
  local kind = bulkPauseKind()
  return tr(paused and `panel.resume-all-{kind}` or `panel.pause-all-{kind}`)
end

local function pauseConfirmedBySnapshot(snap)
  if not pausePending or not snap then
    return false
  end
  local target = pausePending.target
  if target == "bulk-folders" then
    local allP = snap.totals.monitoredFolders > 0 and snap.totals.pausedFolders >= snap.totals.monitoredFolders
    return allP == pausePending.expectedPaused
  elseif target == "bulk-devices" then
    local allP = snap.devices.configured > 0 and snap.devices.paused >= snap.devices.configured
    return allP == pausePending.expectedPaused
  elseif target:sub(1, 7) == "folder:" then
    local id = target:sub(8)
    for _, f in snap.folders do
      if f.id == id then
        return f.paused == pausePending.expectedPaused
      end
    end
  elseif target:sub(1, 7) == "device:" then
    local id = target:sub(8)
    for _, d in snap.devicesList do
      if d.id == id then
        return d.paused == pausePending.expectedPaused
      end
    end
  end
  return false
end

local function joinFolderPath(basePath, relPath)
  local base = noctalia.string.trim(basePath or "")
  local rel = noctalia.string.trim(relPath or "")
  if base == "" or rel == "" then
    return nil
  end
  base = base:gsub("/+$", "")
  rel = rel:gsub("^/+", "")
  return `{base}/{rel}`
end

-- Forward declarations.
local folderStateText
local deviceStateText

-- ── Per-row actions ──────────────────────────────────────────────────────────

local function togglePaused(kind, id, paused)
  if pausePending ~= nil then
    return
  end
  local verb = paused and "resume" or "pause"
  pausePending = {
    target = `{kind}:{id}`,
    expectedPaused = not paused,
    since = noctalia.nowMs(),
  }
  render()
  sendCmd(`{kind}_{verb}`, id)
end

local function openFolderDetails(folder)
  selectedFolderId = folder.id
  selectedDeviceId = nil
  view = "folder"
  folderDetail = nil
  folderDetailLoading = true
  rescanSince = nil
  render()
  sendCmd("folder_details", folder.id)
end

local function openDeviceDetails(device)
  selectedDeviceId = device.id
  selectedFolderId = nil
  view = "device"
  deviceQr = nil
  deviceQrLoading = true
  rescanSince = nil
  render()
  sendCmd("device_qr", nil, device.id)
end

local function copyDeviceId(device)
  if noctalia.copyToClipboard(device.id, "text/plain") then
    noctalia.notify(tr("toast.title"), tr("panel.device-id-copied"))
  else
    noctalia.notifyError(tr("toast.title"), tr("panel.device-id-copy-failed"))
  end
end

local function openFolderContextMenu(folder)
  panel.openContextMenu({
    items = {
      { kind = "header", label = folder.label },
      { id = "folder:rescan", label = tr("panel.folder-rescan"), enabled = not folder.paused },
      {
        id = folder.paused and "folder:resume" or "folder:pause",
        label = folder.paused and tr("panel.folder-resume") or tr("panel.folder-pause"),
        enabled = pausePending == nil,
      },
      { kind = "separator" },
      { id = "folder:open", label = tr("panel.open-folder"), enabled = folder.path ~= "" },
    },
    onActivate = "onRowMenuAction",
    context = folder.id,
  })
end

local function openDeviceContextMenu(device)
  panel.openContextMenu({
    items = {
      { kind = "header", label = device.name },
      {
        id = device.paused and "device:resume" or "device:pause",
        label = device.paused and tr("panel.device-resume") or tr("panel.device-pause"),
        enabled = not device.isSelf and pausePending == nil,
      },
      { kind = "separator" },
      { id = "device:copy-id", label = tr("panel.copy-device-id") },
    },
    onActivate = "onRowMenuAction",
    context = device.id,
  })
end

function onRowMenuAction(actionId, targetId)
  if type(targetId) ~= "string" or targetId == "" then
    return
  end
  if actionId == "folder:rescan" then
    sendCmd("rescan", targetId)
  elseif actionId == "folder:pause" then
    togglePaused("folder", targetId, false)
  elseif actionId == "folder:resume" then
    togglePaused("folder", targetId, true)
  elseif actionId == "folder:open" then
    sendCmd("open_folder", targetId)
  elseif actionId == "device:pause" then
    togglePaused("device", targetId, false)
  elseif actionId == "device:resume" then
    togglePaused("device", targetId, true)
  elseif actionId == "device:copy-id" and snapshot then
    for _, device in snapshot.devicesList do
      if device.id == targetId then
        copyDeviceId(device)
        break
      end
    end
  end
end

-- ── Animation / tick checks ──────────────────────────────────────────────────

local function hasRotatingSyncRow()
  if not snapshot or not animationsEnabled() then
    return false
  end
  if view == "folders" then
    for _, folder in snapshot.folders do
      local usesRing = folder.state == "syncing" and (folder.completion or -1) >= 0 and folder.completion < 100
      if not usesRing and rowIcons.folder(folder) == "refresh" then
        return true
      end
    end
  elseif view == "devices" then
    for _, device in snapshot.devicesList do
      if deviceSyncing(device) then
        return true
      end
    end
  end
  return false
end

local function needsFrameTick()
  if not isOpen or not animationsEnabled() then
    return false
  end
  return rescanSince ~= nil
    or startingSince ~= nil
    or pausePending ~= nil
    or hasRotatingSyncRow()
end

local function needsTimeoutTick()
  return isOpen and (rescanSince ~= nil or startingSince ~= nil or pausePending ~= nil)
end

local function checkTimeouts()
  local now = noctalia.nowMs()
  local changed = false
  if rescanSince ~= nil and now - rescanSince >= RESCAN_TIMEOUT_MS then
    rescanSince = nil
    changed = true
  end
  if startingSince ~= nil and now - startingSince >= START_TIMEOUT_MS then
    startingSince = nil
    changed = true
  end
  if pausePending ~= nil and now - pausePending.since >= PAUSE_TIMEOUT_MS then
    pausePending = nil
    changed = true
  end
  return changed
end

-- ── Sections ─────────────────────────────────────────────────────────────────

local function busyHourglassGlyph()
  if animationsEnabled() then
    return BUSY_GLYPHS[busyFrame]
  end
  return "hourglass"
end

local function header()
  local folder = selectedFolder()
  local device = selectedDevice()
  local selected = folder or device
  local state = snapshot and snapshot.state or "connecting"

  local pauseTarget = folder and `folder:{folder.id}`
    or device and `device:{device.id}`
    or `bulk-{bulkPauseKind()}`
  local isPauseBusy = pausePending ~= nil and pausePending.target == pauseTarget
  local effectivePaused
  if isPauseBusy then
    effectivePaused = pausePending.expectedPaused
  elseif folder then
    effectivePaused = folder.paused
  elseif device then
    effectivePaused = device.paused
  else
    effectivePaused = bulkPaused()
  end

  local pauseGlyph, pauseTooltip, pauseOnClick
  local pauseVisible = true
  if folder then
    pauseGlyph = isPauseBusy and busyHourglassGlyph() or (effectivePaused and "player-play" or "player-pause")
    pauseTooltip = effectivePaused and tr("panel.folder-resume") or tr("panel.folder-pause")
    pauseOnClick = function()
      togglePaused("folder", folder.id, folder.paused)
    end
  elseif device then
    pauseVisible = not device.isSelf
    pauseGlyph = isPauseBusy and busyHourglassGlyph() or (effectivePaused and "player-play" or "player-pause")
    pauseTooltip = effectivePaused and tr("panel.device-resume") or tr("panel.device-pause")
    pauseOnClick = function()
      togglePaused("device", device.id, device.paused)
    end
  else
    pauseGlyph = isPauseBusy and busyHourglassGlyph() or (effectivePaused and "player-play" or "player-pause")
    pauseTooltip = bulkPauseLabel(effectivePaused)
    pauseOnClick = effectivePaused and onResumeAll or onPauseAll
  end

  local primaryGlyph, primaryTooltip, primaryVisible, primaryOnClick
  if folder then
    primaryGlyph = "folder"
    primaryTooltip = tr("panel.open-folder")
    primaryVisible = folder.path ~= ""
    primaryOnClick = function()
      sendCmd("open_folder", folder.id)
    end
  elseif device then
    primaryGlyph = "external-link"
    primaryTooltip = tr("panel.open-gui")
    primaryVisible = false
    primaryOnClick = onOpenGui
  else
    primaryGlyph = "external-link"
    primaryTooltip = tr("panel.open-gui")
    primaryVisible = snapshot ~= nil and snapshot.sources.resolvedUrl ~= ""
    primaryOnClick = onOpenGui
  end

  local title = folder and folder.label or device and device.name or tr("panel.title")
  local subtitle = folder and folderStateText(folder)
    or device and (device.isSelf and tr("device.this-device") or deviceStateText(device))
    or (state == "syncing" and statusSummary())
    or tr(`state.{state}`)

  local dSyncing = device and deviceSyncing(device) or false
  local dState = device and deviceState(device) or nil
  local subtitleState = folder and folder.state or dState or state

  local headerChildren = {}
  if selected then
    table.insert(headerChildren, ui.button({
      glyph = "chevron-left",
      variant = "ghost",
      controlSize = "sm",
      tooltip = tr("panel.back"),
      onClick = "onBack",
    }))
    if folder then
      table.insert(headerChildren, ui.glyph({
        name = "folder",
        size = 34,
        color = stateColors.get(folder.state),
      }))
    elseif device then
      table.insert(headerChildren, ui.glyph({
        name = "devices-pc",
        size = 34,
        color = rowIcons.deviceColor(device, stateColors.get(dState), dSyncing),
      }))
    end
  else
    table.insert(headerChildren, ui.image({
      path = statusIcon.path(state),
      width = 34,
      height = 34,
      fit = "contain",
    }))
  end

  table.insert(headerChildren, ui.column({ gap = 0, flexGrow = 1 }, {
    ui.label({ text = title, fontSize = 16, fontWeight = "bold", maxLines = 1 }),
    ui.label({ text = subtitle, fontSize = 12, color = stateColors.get(subtitleState), maxLines = 1 }),
  }))
  table.insert(headerChildren, ui.button({
    glyph = primaryGlyph,
    variant = "ghost",
    controlSize = "sm",
    enabled = true,
    tooltip = primaryTooltip,
    visible = primaryVisible,
    onClick = primaryOnClick,
  }))
  table.insert(headerChildren, ui.button({
    glyph = (rescanSince ~= nil and animationsEnabled())
      and ui.glyph({ name = "refresh", rotation = spinAngle })
      or "refresh",
    variant = "ghost",
    controlSize = "sm",
    enabled = folder ~= nil and not folder.paused and rescanSince == nil,
    tooltip = tr("panel.folder-rescan"),
    visible = folder ~= nil,
    onClick = function()
      if rescanSince ~= nil then
        return
      end
      rescanSince = noctalia.nowMs()
      render()
      sendCmd("folder_rescan_details", folder.id)
    end,
  }))
  table.insert(headerChildren, ui.button({
    glyph = pauseGlyph,
    variant = "ghost",
    controlSize = "sm",
    enabled = pausePending == nil,
    tooltip = pauseTooltip,
    visible = pauseVisible,
    onClick = pauseOnClick,
  }))
  table.insert(headerChildren, ui.button({
    glyph = "settings",
    variant = "ghost",
    controlSize = "sm",
    enabled = true,
    tooltip = tr("panel.open-settings"),
    visible = not selected,
    onClick = "onSettings",
  }))

  return ui.row({ gap = 8, align = "center" }, headerChildren)
end

local function formatRate(bytesPerSec)
  if bytesPerSec < 1024 then
    return nil
  end
  return `{formatBytes(bytesPerSec)}/s`
end

local function ratesLabel()
  local down = snapshot and formatRate(snapshot.rateIn or 0) or nil
  local up = snapshot and formatRate(snapshot.rateOut or 0) or nil
  return ui.label({
    text = `↓ {down or "0 B/s"} · ↑ {up or "0 B/s"}`,
    fontSize = 11,
    color = "secondary",
    visible = (down or up) ~= nil,
  })
end

local RAW_STATE_LABELS = {
  ["scanning"] = "state.scanning",
  ["sync-preparing"] = "state.sync-preparing",
  ["sync-waiting"] = "state.waiting",
  ["scan-waiting"] = "state.waiting",
  ["clean-waiting"] = "state.waiting",
  ["cleaning"] = "state.cleaning",
}

folderStateText = function(folder)
  local progress = folder.state ~= "idle" and folder.completion >= 0 and ` {folder.completion}%` or ""
  local rawKey = folder.state ~= "paused" and folder.state ~= "error" and RAW_STATE_LABELS[folder.rawState] or nil
  local base = `{tr(rawKey or `state.{folder.state}`)}{progress}`
  if folder.state == "syncing" then
    if folder.needItems > 0 then
      base = tr("panel.folder-state", { state = base, count = folder.needItems })
    end
    return base
  end
  if folder.state == "error" and folder.detail ~= "" then
    return `{base} — {folder.detail}`
  end
  return base
end

local function tabs()
  local folderCount = snapshot and snapshot.totals.monitoredFolders or 0
  local connected = snapshot and snapshot.devices.connected or 0
  local configured = snapshot and snapshot.devices.configured or 0
  return ui.segmented({
    options = {
      {
        label = `{tr("panel.tab-folders")} ({folderCount})`,
        value = "folders",
        glyph = "folder",
      },
      {
        label = `{tr("panel.tab-devices")} ({connected}/{configured})`,
        value = "devices",
        glyph = "devices-pc",
      },
    },
    selectedIndex = view == "devices" and 1 or 0,
    onChange = "onTabChanged",
  })
end

local function folderRow(folder)
  local color = stateColors.get(folder.state)
  local usesRing = folder.state == "syncing" and (folder.completion or -1) >= 0 and folder.completion < 100
  local statusGlyphName = rowIcons.folder(folder)
  local statusIndicator
  if usesRing then
    statusIndicator = ui.ring({
      progress = math.clamp(folder.completion / 100, 0, 1),
      fill = color,
      track = "outline_variant/0.4",
      thickness = 2.5,
      width = 18,
      height = 18,
    })
  else
    statusIndicator = ui.glyph({
      name = statusGlyphName,
      size = 18,
      color = folder.state == "idle" and rowIcons.CHECK_COLOR or color,
      rotation = (statusGlyphName == "refresh" and animationsEnabled()) and spinAngle or nil,
    })
  end

  return ui.row({
    key = `folder-{folder.id}`,
    gap = 8,
    padding = 8,
    align = "center",
    fill = "surface_container/0.5",
    radius = 8,
    onClick = function()
      openFolderDetails(folder)
    end,
  }, {
    ui.glyph({ name = "folder", size = 20, color = "on_surface/0.5" }),
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({ text = folder.label, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
      ui.label({
        text = folderStateText(folder),
        fontSize = 10,
        color = folder.state == "idle" and "on_surface/0.65" or color,
        maxLines = 1,
      }),
      ui.progress({
        progress = math.clamp((folder.completion or 0) / 100, 0, 1),
        height = 3,
        fill = color,
        visible = folder.state == "syncing",
      }),
    }),
    ui.row({
      width = 26,
      height = 26,
      align = "center",
      justify = "center",
      tooltip = folderStateText(folder),
    }, { statusIndicator }),
    ui.button({
      glyph = "chevron-right",
      variant = "ghost",
      width = 24,
      height = 24,
      glyphSize = 15,
      tooltip = tr("panel.row-menu-hint"),
      onClick = function()
        openFolderDetails(folder)
      end,
      onRightClick = function()
        openFolderContextMenu(folder)
      end,
    }),
  })
end

deviceStateText = function(device)
  if device.paused then
    return tr("device.paused")
  end
  return device.connected and tr("device.connected") or tr("device.disconnected")
end

local function folderHasDevice(folder, deviceId)
  for _, id in (folder.deviceIds or {}) do
    if id == deviceId then
      return true
    end
  end
  return false
end

local function deviceSyncStatusText(device, syncing)
  if device.paused then
    return tr("device.paused")
  end
  if not device.connected then
    return tr("device.disconnected")
  end
  if (device.completion or -1) < 0 then
    return tr("device.connected")
  end
  return syncing and tr("device.syncing") or tr("device.up-to-date")
end

local function deviceRow(device)
  local syncing = deviceSyncing(device)
  local color = stateColors.get(deviceState(device))
  local subtitle = deviceStateText(device)
  if device.connected and not device.paused and device.address ~= "" then
    subtitle = device.address
  end
  if device.isSelf then
    subtitle = tr("device.this-device")
  end
  local stateGlyph = rowIcons.device(device, syncing)
  return ui.row({
    key = `device-{device.shortId}`,
    gap = 8,
    padding = 8,
    align = "center",
    fill = "surface_container/0.5",
    radius = 8,
    opacity = device.connected and 1 or 0.7,
    onClick = function()
      openDeviceDetails(device)
    end,
  }, {
    ui.glyph({ name = "devices-pc", size = 20, color = "on_surface/0.5" }),
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.row({ gap = 6, align = "center" }, {
        ui.label({ text = device.name, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
        ui.label({
          text = device.version,
          fontSize = 10,
          color = "on_surface/0.5",
          maxLines = 1,
          visible = device.connected and not device.paused and device.version ~= "",
        }),
      }),
      ui.label({
        text = subtitle,
        fontSize = 11,
        color = (device.connected and not device.paused) and "on_surface/0.65" or color,
        maxLines = 1,
      }),
    }),
    ui.row({ gap = 0, align = "center" }, {
      ui.row({
        width = 26,
        height = 26,
        align = "center",
        justify = "center",
        tooltip = deviceSyncStatusText(device, syncing),
      }, {
        ui.glyph({
          name = stateGlyph,
          size = 18,
          color = rowIcons.deviceColor(device, color, syncing),
          rotation = (stateGlyph == "refresh" and animationsEnabled()) and spinAngle or nil,
        }),
      }),
      ui.row({
        width = 26,
        height = 26,
        align = "center",
        justify = "center",
        tooltip = device.isSelf and tr("device.this-device") or tr(`device.conn-{rowIcons.connKind(device)}`),
      }, {
        ui.glyph({
          name = device.isSelf and "home" or rowIcons.signal(device),
          size = 18,
          color = (device.connected and not device.paused) and color or "on_surface/0.35",
        }),
      }),
    }),
    ui.button({
      glyph = "chevron-right",
      variant = "ghost",
      width = 24,
      height = 24,
      glyphSize = 15,
      tooltip = tr("panel.row-menu-hint"),
      onClick = function()
        openDeviceDetails(device)
      end,
      onRightClick = function()
        openDeviceContextMenu(device)
      end,
    }),
  })
end

local function infoStat(value, label)
  return ui.column({ gap = 1, align = "center", flexGrow = 1 }, {
    ui.label({ text = tostring(value), fontSize = 14, fontWeight = "bold", maxLines = 1 }),
    ui.label({ text = label, fontSize = 10, color = "on_surface/0.6", maxLines = 1 }),
  })
end

local function offlinePrompt()
  local starting = startingSince ~= nil
  return ui.column({ key = "st-offline-prompt", gap = 10, paddingV = 12, align = "center", justify = "center" }, {
    ui.glyph({ name = "cloud-off", size = 32, color = "on_surface_variant" }),
    ui.button({
      key = "st-start-button",
      text = starting and tr("panel.starting_syncthing") or tr("panel.start_syncthing"),
      glyph = starting and busyHourglassGlyph() or "player-play",
      variant = "primary",
      enabled = not starting,
      width = 240,
      height = 56,
      onClick = function()
        if startingSince ~= nil then
          return
        end
        startingSince = noctalia.nowMs()
        render()
        sendCmd("start")
      end,
    }),
  })
end

local function hintLabel(text)
  local label = { text = text, fontSize = 11, color = "on_surface/0.6" }
  local family = noctalia.getConfig("italic_font_family")
  if family ~= nil and family ~= "" then
    label.fontFamily = family
  end
  return ui.label(label)
end

local function detailSection(title, rows, emptyText, glyph)
  local titleNode = glyph and ui.row({ gap = 6, align = "center" }, {
    ui.glyph({ name = glyph, size = 14, color = "on_surface/0.6" }),
    ui.label({ text = title, fontSize = 12, fontWeight = "bold" }),
  }) or ui.label({ text = title, fontSize = 12, fontWeight = "bold" })
  local children = { titleNode }
  if #rows == 0 and emptyText then
    table.insert(children, hintLabel(emptyText))
  else
    for _, row in rows do
      table.insert(children, row)
    end
  end
  return ui.column({ gap = 5, padding = 8, fill = "surface_container/0.5", radius = 8 }, children)
end

local function detailFileRow(name, subtitle, color, revealTarget)
  local props = { gap = 1, padding = 6, fill = "surface/0.35", radius = 6 }
  if revealTarget ~= nil then
    props.tooltip = tr("panel.reveal-file")
    props.onClick = function()
      noctalia.revealPath(revealTarget)
    end
  end
  return ui.column(props, {
    ui.label({ text = name, fontSize = 11, maxLines = 2, color = color }),
    ui.label({ text = subtitle, fontSize = 10, color = "on_surface/0.6", maxLines = 2, visible = subtitle ~= "" }),
  })
end

local function changeColor(action)
  local normalized = string.lower(action or "")
  if normalized == "deleted" or normalized == "delete" or normalized == "removed" or normalized == "remove" then
    return "error"
  end
  if normalized == "created" or normalized == "create" or normalized == "added" or normalized == "add" then
    return stateColors.get("idle")
  end
  if normalized == "modified" or normalized == "modify" or normalized == "updated" or normalized == "update" then
    return "secondary"
  end
  if normalized == "renamed" or normalized == "rename" then
    return "tertiary"
  end
  return "on_surface_variant"
end

local function changeGlyph(action)
  local normalized = string.lower(action or "")
  if normalized == "deleted" or normalized == "delete" or normalized == "removed" or normalized == "remove" then
    return "file-minus"
  end
  if normalized == "created" or normalized == "create" or normalized == "added" or normalized == "add" then
    return "file-plus"
  end
  if normalized == "modified" or normalized == "modify" or normalized == "updated" or normalized == "update" then
    return "pencil"
  end
  if normalized == "renamed" or normalized == "rename" then
    return "arrow-right"
  end
  return "file"
end

-- DST-safe local calendar day comparison: anchor to local noon so a 23h or
-- 25h DST transition day never skips or duplicates yesterday.
local function changeDayLabel(date)
  if not date then
    return ""
  end
  local nowTable = os.date("*t")
  local todayEpoch = os.time({ year = nowTable.year, month = nowTable.month, day = nowTable.day, hour = 12, min = 0, sec = 0 })
  local today = noctalia.formatTime("%Y-%m-%d", todayEpoch)
  if date == today then
    return tr("panel.today")
  end
  local yesterdayEpoch = os.time({ year = nowTable.year, month = nowTable.month, day = nowTable.day - 1, hour = 12, min = 0, sec = 0 })
  local yesterday = noctalia.formatTime("%Y-%m-%d", yesterdayEpoch)
  if date == yesterday then
    return tr("panel.yesterday")
  end
  return date
end

local function sourceColor(source)
  return source == "remote" and "#22D3EE" or "on_surface/0.6"
end

local function changeEntry(item, isLast, folderPath)
  local date, time = splitTimestamp(item.time)
  local action = item.action ~= "" and item.action or item.source
  local color = changeColor(action)
  local rail = {
    ui.row({ width = 14, height = 18, align = "center", justify = "center" }, {
      ui.glyph({ name = changeGlyph(action), size = 14, color = color }),
    }),
  }
  if not isLast then
    table.insert(rail, ui.box({ width = 2, height = 10, flexGrow = 1, fill = "outline_variant/0.55" }))
  end
  local revealTarget = joinFolderPath(folderPath, item.path)
  local rowProps = { align = "stretch", gap = 8 }
  if revealTarget ~= nil then
    rowProps.tooltip = tr("panel.reveal-file")
    rowProps.onClick = function()
      noctalia.revealPath(revealTarget)
    end
  end
  return {
    date = date,
    row = ui.row(rowProps, {
      ui.column({ width = 14, align = "center", gap = 4, paddingV = 3 }, rail),
      ui.column({ flexGrow = 1, gap = 1, paddingV = 3 }, {
        ui.row({ align = "start", gap = 8 }, {
          ui.column({ flexGrow = 1, gap = 1 }, {
            ui.label({ text = item.path, fontSize = 11, maxLines = 2 }),
            ui.row({ gap = 3, align = "center" }, {
              ui.label({ text = action, fontSize = 10, color = color, maxLines = 1 }),
              ui.label({ text = "·", fontSize = 10, color = "on_surface/0.5", maxLines = 1 }),
              ui.label({ text = item.source, fontSize = 10, color = sourceColor(item.source), maxLines = 1 }),
            }),
          }),
          ui.label({ text = time or "", width = 40, fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
        }),
      }),
    }),
  }
end

local function folderDetailsView()
  local folder = selectedFolder()
  if not folder then
    return ui.label({ text = tr("panel.no-folders"), fontSize = 12, color = "on_surface/0.6" })
  end

  local children = {
    ui.column({ gap = 2, padding = 8, fill = "surface_container/0.5", radius = 8 }, {
      ui.label({ text = tr("panel.folder-path"), fontSize = 10, color = "on_surface/0.6" }),
      ui.label({
        text = folder.path ~= "" and folder.path or tr("panel.folder-no-path"),
        fontSize = 11,
        maxLines = 2,
      }),
    }),
    ui.row({ gap = 6 }, {
      infoStat(folder.globalFiles, tr("panel.folder-files")),
      infoStat(formatBytes(folder.globalBytes), tr("panel.folder-size")),
      infoStat(folder.needItems, tr("panel.folder-pending")),
      infoStat(folder.deviceCount, tr("panel.folder-devices")),
    }),
  }

  if folder.detail ~= "" then
    table.insert(children, ui.label({ text = folder.detail, fontSize = 11, color = stateColors.get("error"), maxLines = 3 }))
  end
  if folderDetailLoading or not folderDetail then
    table.insert(children, ui.label({ text = tr("panel.folder-loading"), fontSize = 11, color = "on_surface/0.6" }))
  else
    if folderDetail.error ~= "" then
      table.insert(children, ui.label({ text = folderDetail.error, fontSize = 11, color = stateColors.get("error"), maxLines = 3 }))
    end

    local errors = {}
    for _, item in (folderDetail.errors or {}) do
      table.insert(errors, detailFileRow(item.path, item.message, "error/0.9", joinFolderPath(folder.path, item.path)))
    end
    table.insert(children, detailSection(tr("panel.folder-errors"), errors, tr("panel.folder-no-errors"), "alert-triangle"))

    local conflicts = {}
    for _, path in (folderDetail.conflicts or {}) do
      table.insert(conflicts, detailFileRow(path, tr("panel.folder-conflict"), "error/0.9", joinFolderPath(folder.path, path)))
    end
    if #conflicts > 0 then
      table.insert(children, detailSection(tr("panel.folder-conflicts"), conflicts, nil, "alert-circle"))
    end

    local pending = {}
    for _, item in (folderDetail.pending or {}) do
      local subtitle = `{item.queue} · {formatBytes(item.size)}`
      if item.modified ~= "" then
        subtitle = `{subtitle} · {shortTimestamp(item.modified)}`
      end
      table.insert(pending, detailFileRow(item.name, subtitle, "secondary", joinFolderPath(folder.path, item.name)))
    end
    table.insert(children, detailSection(tr("panel.folder-pending-files"), pending, tr("panel.folder-no-pending"), "download"))

    local changes = {}
    local changeItems = folderDetail.changes or {}
    local previousDate = nil
    for index, item in changeItems do
      local entry = changeEntry(item, index == #changeItems, folder.path)
      if entry.date ~= previousDate then
        table.insert(changes, ui.label({
          text = changeDayLabel(entry.date),
          fontSize = 11,
          fontWeight = "semibold",
          color = "on_surface_variant",
        }))
        previousDate = entry.date
      end
      table.insert(changes, entry.row)
    end
    table.insert(children, detailSection(tr("panel.folder-recent-changes"), changes, tr("panel.folder-no-recent-changes"), "history"))
  end
  return ui.scroll({ gap = 8, flexGrow = 1 }, children)
end

local function deviceDetailsView()
  local device = selectedDevice()
  if not device then
    return ui.label({ text = tr("panel.no-devices"), fontSize = 12, color = "on_surface/0.6" })
  end

  local connection = tr(`device.conn-{rowIcons.connKind(device)}`)
  local children = {
    ui.column({ gap = 4, padding = 8, fill = "surface_container/0.5", radius = 8 }, {
      ui.label({ text = tr("panel.device-id"), fontSize = 10, color = "on_surface/0.6" }),
      ui.row({ gap = 6, align = "center" }, {
        ui.label({ text = device.id, fontSize = 11, flexGrow = 1, maxLines = 2 }),
        ui.button({
          text = tr("panel.copy-device-id"),
          glyph = "copy",
          variant = "outline",
          controlSize = "sm",
          onClick = function()
            copyDeviceId(device)
          end,
        }),
      }),
    }),
    detailSection(tr("panel.device-connection"), {
      ui.label({
        text = device.isSelf and tr("device.this-device") or deviceStateText(device),
        fontSize = 11,
        color = stateColors.get(deviceState(device)),
      }),
      ui.label({ text = connection, fontSize = 11, color = "on_surface/0.7", visible = not device.isSelf }),
      ui.label({ text = device.address ~= "" and device.address or tr("panel.device-no-address"), fontSize = 11, color = "on_surface/0.7" }),
      ui.label({ text = device.version ~= "" and device.version or tr("panel.device-no-version"), fontSize = 11, color = "on_surface/0.7" }),
    }, nil, "plug-connected"),
  }

  local folders = {}
  for _, folder in snapshot.folders do
    if folderHasDevice(folder, device.id) then
      table.insert(folders, ui.button({
        text = folder.label,
        glyph = rowIcons.folder(folder),
        variant = "ghost",
        contentAlign = "start",
        tooltip = tr("panel.folder-details"),
        onClick = function()
          openFolderDetails(folder)
        end,
        onRightClick = function()
          openFolderContextMenu(folder)
        end,
      }))
    end
  end
  if #folders == 0 then
    table.insert(folders, hintLabel(tr("panel.device-no-folders")))
  end
  table.insert(children, detailSection(tr("panel.device-folders"), folders, nil, "folder"))
  if deviceQrLoading then
    table.insert(children, ui.label({ text = tr("panel.device-qr-loading"), fontSize = 11, color = "on_surface/0.6" }))
  elseif deviceQr and deviceQr.path then
    table.insert(children, ui.column({ gap = 5, align = "center", padding = 8, fill = "surface_container/0.5", radius = 8 }, {
      ui.label({ text = tr("panel.device-qr"), fontSize = 12, fontWeight = "bold" }),
      ui.image({ path = deviceQr.path, width = 180, height = 180, fit = "contain" }),
    }))
  elseif deviceQr and deviceQr.error then
    table.insert(children, ui.label({ text = deviceQr.error, fontSize = 11, color = stateColors.get("error"), maxLines = 3 }))
  end
  return ui.scroll({ gap = 8, flexGrow = 1 }, children)
end

local function folderList()
  local rows = {}
  if snapshot then
    if view == "devices" then
      for _, device in snapshot.devicesList do
        table.insert(rows, deviceRow(device))
      end
    else
      for _, folder in snapshot.folders do
        table.insert(rows, folderRow(folder))
      end
    end
  end
  if #rows == 0 then
    local emptyKey = view == "devices" and "panel.no-devices" or "panel.no-folders"
    table.insert(rows, ui.label({ text = tr(emptyKey), fontSize = 12, color = "on_surface/0.6" }))
  end
  return ui.scroll({ gap = 6, flexGrow = 1 }, rows)
end

-- Tells the service whether per-device progress is on screen. It is expensive
-- for Syncthing, so nobody asks for it otherwise.
local function updateDevicesVisible()
  local visible = isOpen and (view == "devices" or view == "device")
  if visible ~= devicesVisible then
    devicesVisible = visible
    noctalia.state.set("st.devices-visible", visible)
    if visible then
      sendCmd("refresh")
    end
  end
end

render = function()
  updateDevicesVisible()
  if not isOpen then
    return
  end
  local children = { header() }
  local offline = snapshot and snapshot.state == "offline"
  if offline then
    table.insert(children, offlinePrompt())
  elseif not snapshot then
    -- Nothing has answered yet; the header says so. A busy Syncthing can take
    -- a while, and empty lists would look like a missing setup.
  elseif view == "folder" then
    table.insert(children, folderDetailsView())
  elseif view == "device" then
    table.insert(children, deviceDetailsView())
  else
    table.insert(children, ui.label({
      text = statusSummary(),
      fontSize = 12,
      color = "on_surface/0.8",
      visible = snapshot.state ~= "idle" and snapshot.state ~= "syncing",
    }))
    table.insert(children, tabs())
    table.insert(children, folderList())
  end
  if snapshot and not offline then
    table.insert(children, ratesLabel())
  end
  panel.setNeedsFrameTick(needsFrameTick())
  panel.setWantsSecondTicks(needsTimeoutTick())
  panel.render(ui.column({ gap = 10, padding = PANEL_PADDING, flexGrow = 1 }, children))
end

-- ── Lifecycle & callbacks ────────────────────────────────────────────────────

noctalia.state.watch("st.snapshot", function(val)
  if not isOpen then
    return
  end
  snapshot = type(val) == "table" and val or nil
  if startingSince ~= nil and snapshot and snapshot.state ~= "offline" then
    startingSince = nil
  end
  if pauseConfirmedBySnapshot(snapshot) then
    pausePending = nil
  end
  render()
end)

noctalia.state.watch("st.folder-detail", function(detail)
  if not isOpen then
    return
  end
  if type(detail) == "table" and detail.folderId == selectedFolderId then
    folderDetail = detail
    folderDetailLoading = false
    rescanSince = nil
    render()
  end
end)

noctalia.state.watch("st.device-qr", function(qr)
  if not isOpen then
    return
  end
  if type(qr) == "table" and qr.deviceId == selectedDeviceId then
    deviceQr = qr
    deviceQrLoading = false
    render()
  end
end)

noctalia.state.watch("st.action", function(ev)
  if not isOpen or type(ev) ~= "table" then
    return
  end
  local changed = false
  if ev.action == "start" and ev.ok == false and startingSince ~= nil then
    startingSince = nil
    changed = true
  end
  if ev.ok == false and pausePending ~= nil then
    pausePending = nil
    changed = true
  end
  if ev.action == "folder_rescan_details" and ev.ok == false and rescanSince ~= nil then
    rescanSince = nil
    changed = true
  end
  if changed then
    render()
  end
end)

function onOpen(_context)
  isOpen = true
  local snap = noctalia.state.get("st.snapshot")
  snapshot = type(snap) == "table" and snap or nil
  startingSince = nil
  pausePending = nil
  rescanSince = nil
  render()
  sendCmd("refresh")
end

function onConfigChanged()
  render()
end

function update()
  if not isOpen then
    panel.setWantsSecondTicks(false)
    return
  end
  if checkTimeouts() then
    render()
  end
end

function onFrameTick(deltaMs)
  if not needsFrameTick() then
    panel.setNeedsFrameTick(false)
    return
  end
  local changed = checkTimeouts()
  local elapsed = tonumber(deltaMs) or SPIN_INTERVAL_MS
  if rescanSince ~= nil or hasRotatingSyncRow() then
    spinElapsedMs += elapsed
    if spinElapsedMs >= SPIN_INTERVAL_MS then
      spinElapsedMs = spinElapsedMs % SPIN_INTERVAL_MS
      spinAngle = (spinAngle + SPIN_STEP_DEG) % 360
      changed = true
    end
  end
  if startingSince ~= nil or pausePending ~= nil then
    busyElapsedMs += elapsed
    if busyElapsedMs >= BUSY_INTERVAL_MS then
      busyElapsedMs = busyElapsedMs % BUSY_INTERVAL_MS
      busyFrame = busyFrame % #BUSY_GLYPHS + 1
      changed = true
    end
  end
  if changed then
    render()
  end
end

function onClose()
  isOpen = false
  rescanSince = nil
  startingSince = nil
  pausePending = nil
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
  view = "folders"
  selectedFolderId = nil
  selectedDeviceId = nil
  folderDetail = nil
  folderDetailLoading = false
  deviceQr = nil
  deviceQrLoading = false
  render()
end

function onOpenGui()
  sendCmd("open_gui")
end

function onSettings()
  noctalia.openSettings()
end

function onPauseAll()
  if pausePending ~= nil then
    return
  end
  local kind = bulkPauseKind()
  pausePending = {
    target = `bulk-{kind}`,
    expectedPaused = true,
    since = noctalia.nowMs(),
  }
  render()
  sendCmd(kind == "folders" and "pause_all_folders" or "pause_all_devices")
end

function onResumeAll()
  if pausePending ~= nil then
    return
  end
  local kind = bulkPauseKind()
  pausePending = {
    target = `bulk-{kind}`,
    expectedPaused = false,
    since = noctalia.nowMs(),
  }
  render()
  sendCmd(kind == "folders" and "resume_all_folders" or "resume_all_devices")
end

function onTabChanged(_index, value)
  if value ~= "folders" and value ~= "devices" then
    return
  end
  view = value
  selectedFolderId = nil
  selectedDeviceId = nil
  deviceQr = nil
  deviceQrLoading = false
  rescanSince = nil
  render()
end

function onBack()
  view = selectedDeviceId and "devices" or "folders"
  selectedFolderId = nil
  selectedDeviceId = nil
  folderDetail = nil
  folderDetailLoading = false
  deviceQr = nil
  deviceQrLoading = false
  rescanSince = nil
  render()
end
