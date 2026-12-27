--!nonstrict
-- Duo Status popup panel:
-- Unified Control Center view combining battery & power controls with
-- network status, Wi-Fi toggle, nearby networks, and context menus.

local STATE_KEY = "duo_status.state"
local COMMAND_KEY = "duo_status.command"

local state = noctalia.state.get(STATE_KEY) or {}
local panelIsOpen = false
local render

local showAllNetworks = false
local activePasswordSSID = nil
local passwordDraft = ""
local passwordInputRev = 0
local passwordSelectAll = false

local PENDING_TIMEOUT_MS = 8000
local FRAME_STEP_MS = 40
local pendingProfile = nil -- { id, since }
local pendingRescanSince = nil
local pendingConnectSince = nil
local spinnerAngle = 0
local animElapsedMs = 0
local commandSeq = 0
local lastHandledErrorTime = 0

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function pendingActive()
  return pendingProfile ~= nil or pendingRescanSince ~= nil or pendingConnectSince ~= nil
end

local function needsFrameTick()
  return panelIsOpen and animationsEnabled() and pendingActive()
end

local function sendCommand(cmd)
  commandSeq += 1
  cmd.n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSeq)
  noctalia.state.set(COMMAND_KEY, cmd)
end

local function busyGlyphNode(name)
  if animationsEnabled() then
    return ui.glyph({ name = name, rotation = spinnerAngle })
  end
  return name
end

local function configuredColor(key, fallback)
  local val = noctalia.getConfig(key)
  if type(val) == "string" and val ~= "" then
    return val
  end
  return fallback
end

-- ── Context Menu Callback (must be global for panel.openContextMenu) ─────────

function onNetworkContextAction(actionId, ctx)
  local net = state.network or {}
  if actionId == "disconnect" then
    sendCommand({ action = "disconnect", device = net.device })
  elseif actionId == "copy_ip" then
    if type(net.ip) == "string" and net.ip ~= "" then
      noctalia.copyToClipboard(net.ip, "text/plain")
      noctalia.osd.show("copy", noctalia.tr("osd.ip_copied", { ip = net.ip }))
    end
  elseif actionId == "forget" and type(ctx) == "string" and ctx ~= "" then
    sendCommand({ action = "forget", ssid = ctx })
  elseif actionId == "connect" and type(ctx) == "string" and ctx ~= "" then
    sendCommand({ action = "connect", ssid = ctx })
    pendingConnectSince = noctalia.nowMs()
    render()
  end
end

local function openApContextMenu(ap)
  local net = state.network or {}
  local items = {
    { kind = "header", label = ap.ssid or noctalia.tr("panel.hidden_network") },
  }
  if ap.inUse then
    table.insert(items, { id = "disconnect", label = noctalia.tr("panel.menu_disconnect") })
    if net.ip and net.ip ~= "" then
      table.insert(items, { id = "copy_ip", label = noctalia.tr("panel.menu_copy_ip") })
    end
  else
    table.insert(items, { id = "connect", label = noctalia.tr("panel.menu_connect") })
  end
  if ap.saved then
    table.insert(items, { kind = "separator" })
    table.insert(items, { id = "forget", label = noctalia.tr("panel.menu_forget") })
  end
  panel.openContextMenu({
    items = items,
    onActivate = "onNetworkContextAction",
    context = ap.ssid or "",
  })
end

-- ── Battery Card ─────────────────────────────────────────────────────────────

local PROFILES = {
  { id = "power-saver", glyph = "leaf", label = "panel.power_saver" },
  { id = "balanced", glyph = "scale", label = "panel.balanced" },
  { id = "performance", glyph = "rocket", label = "panel.performance" },
}

local function batteryColor(bat)
  local lowThr = tonumber(noctalia.getConfig("low_battery_threshold")) or 20
  local critThr = tonumber(noctalia.getConfig("critical_battery_threshold")) or 10
  local pct = bat.percent or 100
  if bat.charging then
    return configuredColor("charging_color", "#34C759")
  end
  if bat.powerSaver then
    return configuredColor("power_saver_color", "#FFCC00")
  end
  if pct <= critThr then
    return configuredColor("critical_color", "error")
  end
  if pct <= lowThr then
    return configuredColor("power_saver_color", "#FFCC00")
  end
  return configuredColor("normal_color", "primary")
end

local function profileSegmented(bat)
  local activeProfile = pendingProfile ~= nil and pendingProfile.id or bat.profile
  local selectedIndex = nil
  local options = {}
  for i, spec in ipairs(PROFILES) do
    local waiting = pendingProfile ~= nil and pendingProfile.id == spec.id
    if activeProfile == spec.id then
      selectedIndex = i - 1
    end
    table.insert(options, {
      label = noctalia.tr(spec.label),
      value = spec.id,
      glyph = waiting and busyGlyphNode("loader-2") or spec.glyph,
      tooltip = noctalia.tr(spec.label),
    })
  end
  return ui.segmented({
    options = options,
    selectedIndex = selectedIndex,
    onChange = function(_idx, val)
      if val and val ~= "" then
        pendingProfile = { id = val, since = noctalia.nowMs() }
        render()
        sendCommand({ action = "set_profile", profile = val })
      end
    end,
  })
end

local function batteryCard()
  local bat = state.battery or {
    percent = 100,
    charging = false,
    status = "Discharging",
    profile = "balanced",
    watts = 0,
    timeRemaining = "",
  }

  local color = batteryColor(bat)
  local statusText = noctalia.tr("panel.discharging")
  if bat.charging then
    statusText = noctalia.tr("panel.charging")
  elseif bat.status == "Full" or (bat.percent == 100 and not bat.charging) then
    statusText = noctalia.tr("panel.full")
  elseif bat.status == "Not charging" then
    statusText = noctalia.tr("panel.not_charging")
  end

  local rightParts = {}
  if bat.timeRemaining and bat.timeRemaining ~= "" then
    local suffix = bat.charging and noctalia.tr("panel.to_full") or noctalia.tr("panel.remaining")
    rightParts[#rightParts + 1] = bat.timeRemaining .. " " .. suffix
  end
  if bat.watts and bat.watts > 0 then
    rightParts[#rightParts + 1] = string.format("(%s%.1f W)", bat.charging and "+" or "−", bat.watts)
  end
  local rightText = table.concat(rightParts, " ")

  local progress = math.clamp((bat.percent or 0) / 100, 0, 1)

  return ui.column({
    fill = "surface_container",
    radius = 12,
    padding = 12,
    gap = 10,
  }, {
    ui.row({ align = "center", justify = "space_between", gap = 10 }, {
      ui.row({ align = "center", gap = 10 }, {
        ui.ring({
          progress = progress,
          fill = color,
          track = "on_surface/0.14",
          thickness = 4,
          width = 30,
          height = 30,
        }),
        ui.column({ gap = 1 }, {
          ui.row({ align = "center", gap = 6 }, {
            ui.label({
              text = string.format("%d%%", bat.percent or 0),
              fontSize = 15,
              fontWeight = "bold",
            }),
            ui.glyph({
              name = bat.charging and "bolt" or ((bat.percent or 0) <= 20 and "battery-1" or "battery-4"),
              size = 15,
              color = color,
            }),
          }),
          ui.label({
            text = statusText,
            fontSize = 11,
            color = "on_surface_variant",
          }),
        }),
      }),
      rightText ~= "" and ui.label({
        text = rightText,
        fontSize = 11,
        color = "on_surface_variant",
      }) or ui.box({}),
    }),

    ui.progress({
      progress = progress,
      fill = color,
      track = "on_surface/0.14",
      height = 6,
      radius = 3,
    }),

    profileSegmented(bat),
  })
end

-- ── Network Card ─────────────────────────────────────────────────────────────

local function networkCard()
  local net = state.network or {
    connected = false,
    wifiEnabled = true,
    type = "none",
    ssid = "",
    device = "",
    signal = 0,
    ip = "",
  }
  local connectError = state.connectError

  local isConnected = net.connected and net.type ~= "none"
  local typeGlyph = "wifi-off"
  if net.type == "ethernet" then
    typeGlyph = "device-desktop"
  elseif isConnected then
    typeGlyph = "wifi-2"
  end

  local titleText = (net.ssid and net.ssid ~= "") and net.ssid
    or (net.type == "ethernet" and noctalia.tr("panel.ethernet")
      or (isConnected and noctalia.tr("panel.connected") or noctalia.tr("panel.disconnected")))

  local subParts = {}
  if net.ip and net.ip ~= "" then
    subParts[#subParts + 1] = net.ip .. (net.device ~= "" and (" (" .. net.device .. ")") or "")
  end
  if net.type == "wifi" and isConnected and net.signal then
    subParts[#subParts + 1] = string.format("%d%%", net.signal)
  end
  local subText = #subParts > 0 and table.concat(subParts, " • ") or (isConnected and noctalia.tr("panel.active") or "")

  local cardChildren = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.row({ align = "center", gap = 8, flexGrow = 1 }, {
        ui.glyph({
          name = typeGlyph,
          size = 18,
          color = isConnected and "primary" or "on_surface_variant",
        }),
        ui.column({ gap = 2, flexGrow = 1 }, {
          ui.label({
            text = titleText,
            fontSize = 14,
            fontWeight = "semibold",
            maxLines = 1,
          }),
          subText ~= "" and ui.label({
            text = subText,
            fontSize = 11,
            color = "on_surface_variant",
            maxLines = 1,
          }) or ui.box({}),
        }),
      }),

      ui.row({ align = "center", gap = 6 }, {
        ui.toggle({
          checked = net.wifiEnabled ~= false,
          onChange = function(val)
            sendCommand({ action = "wifi_toggle", enabled = (val == "true") })
          end,
        }),
        ui.button({
          glyph = pendingRescanSince ~= nil and busyGlyphNode("refresh") or "refresh",
          variant = "ghost",
          controlSize = "sm",
          tooltip = noctalia.tr("panel.rescan_wifi"),
          enabled = pendingRescanSince == nil and net.wifiEnabled ~= false,
          onClick = function()
            pendingRescanSince = noctalia.nowMs()
            render()
            sendCommand({ action = "rescan" })
          end,
        }),
      }),
    }),
  }

  if connectError and connectError.message then
    table.insert(cardChildren, ui.row({
      align = "center",
      gap = 6,
      paddingH = 8,
      paddingV = 6,
      radius = 8,
      fill = "error/0.14",
    }, {
      ui.glyph({ name = "alert-triangle", size = 14, color = "error" }),
      ui.label({
        text = (connectError.ssid and connectError.ssid ~= "")
          and (connectError.ssid .. ": " .. connectError.message)
          or connectError.message,
        fontSize = 11,
        color = "error",
        flexGrow = 1,
        maxLines = 2,
      }),
      ui.button({
        glyph = "x",
        variant = "ghost",
        controlSize = "sm",
        tooltip = noctalia.tr("panel.dismiss"),
        onClick = function()
          sendCommand({ action = "clear_connect_error" })
        end,
      }),
    }))
  end

  table.insert(cardChildren, ui.row({ align = "center", justify = "space_between" }, {
    ui.button({
      text = showAllNetworks and noctalia.tr("panel.hide_networks") or noctalia.tr("panel.nearby_networks"),
      variant = "ghost",
      controlSize = "sm",
      glyph = showAllNetworks and "chevron-up" or "chevron-down",
      onClick = function()
        showAllNetworks = not showAllNetworks
        if showAllNetworks then
          sendCommand({ action = "scan_networks" })
        end
        render()
      end,
    }),

    ui.button({
      glyph = "external-link",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.network_settings"),
      onClick = function()
        panel.close()
        noctalia.runAsync({ "noctalia", "msg", "panel-open", "control-center", "network" }, function(_res) end, 5000)
      end,
    }),
  }))

  return ui.column({
    fill = "surface_container",
    radius = 12,
    padding = 12,
    gap = 10,
  }, cardChildren)
end

-- ── Nearby Networks List ─────────────────────────────────────────────────────

local function networkRows()
  local networks = state.networks or {}
  if not showAllNetworks or #networks == 0 then
    return nil
  end

  local connectError = state.connectError
  local rows = {}
  for _, ap in ipairs(networks) do
    local isCurrent = ap.inUse == true
    local secGlyph = (ap.security and ap.security ~= "" and ap.security ~= "--") and "lock" or nil
    local requiresPassword = (ap.secured or secGlyph ~= nil) and not ap.saved

    local subDetails = {}
    if secGlyph then
      subDetails[#subDetails + 1] = ui.glyph({ name = secGlyph, size = 10, color = "on_surface_variant" })
    end
    if ap.signal then
      subDetails[#subDetails + 1] = ui.label({
        text = string.format("%d%%", ap.signal),
        fontSize = 10,
        color = "on_surface_variant",
      })
    end
    if isCurrent then
      subDetails[#subDetails + 1] = ui.label({
        text = "• " .. noctalia.tr("panel.connected"),
        fontSize = 10,
        fontWeight = "medium",
        color = "primary",
      })
    end

    local function handleConnectClick()
      if isCurrent then
        return
      end
      if requiresPassword then
        if activePasswordSSID == ap.ssid then
          activePasswordSSID = nil
          passwordDraft = ""
          passwordSelectAll = false
        else
          activePasswordSSID = ap.ssid
          passwordDraft = ""
          passwordSelectAll = false
          passwordInputRev += 1
        end
        render()
      else
        pendingConnectSince = noctalia.nowMs()
        render()
        sendCommand({ action = "connect", ssid = ap.ssid, requiresPassword = false })
      end
    end

    local actionBtn = ui.button({
      glyph = isCurrent and "check" or (activePasswordSSID == ap.ssid and "chevron-up" or "arrow-right"),
      variant = "ghost",
      controlSize = "sm",
      tooltip = isCurrent and noctalia.tr("panel.network_actions_hint")
        or (requiresPassword and noctalia.tr("panel.enter_password")
          or noctalia.tr("panel.connect_to", { ssid = ap.ssid or noctalia.tr("panel.network") })),
      onClick = isCurrent and function() end or handleConnectClick,
      onRightClick = function()
        openApContextMenu(ap)
      end,
    })

    local rowItem = ui.row({
      key = "ap-" .. (ap.ssid or ""),
      align = "center",
      justify = "space_between",
      paddingV = 6,
      paddingH = 8,
      radius = 8,
      fill = isCurrent and "primary/0.10" or "#00000000",
      onClick = not isCurrent and handleConnectClick or nil,
    }, {
      ui.row({ align = "center", gap = 10, flexGrow = 1 }, {
        ui.glyph({
          name = isCurrent and "check" or "wifi",
          size = 16,
          color = isCurrent and "primary" or "on_surface_variant",
        }),
        ui.column({ gap = 1, flexGrow = 1 }, {
          ui.label({
            text = ap.ssid or noctalia.tr("panel.hidden_network"),
            fontSize = 12,
            fontWeight = isCurrent and "bold" or "medium",
            color = isCurrent and "primary" or "on_surface",
            maxLines = 1,
          }),
          #subDetails > 0 and ui.row({ align = "center", gap = 4 }, subDetails) or ui.box({}),
        }),
      }),
      actionBtn,
    })

    if activePasswordSSID == ap.ssid then
      local function submitPassword(rawPwd)
        local p = rawPwd or passwordDraft
        if p and p ~= "" then
          passwordDraft = p
          pendingConnectSince = noctalia.nowMs()
          render()
          sendCommand({ action = "connect", ssid = ap.ssid, password = p, requiresPassword = true })
        end
      end

      local pwdItems = {
        ui.row({ align = "center", gap = 6, paddingH = 6, paddingV = 4 }, {
          ui.input({
            key = "wifi-pwd-" .. (ap.ssid or "") .. "-" .. tostring(passwordInputRev),
            placeholder = noctalia.tr("panel.password_placeholder", { ssid = ap.ssid or noctalia.tr("panel.network") }),
            password = true,
            value = passwordDraft,
            flexGrow = 1,
            fontSize = 12,
            focus = true,
            selectAll = passwordSelectAll,
            submitOnEnter = true,
            onChange = function(val)
              passwordDraft = val or ""
            end,
            onSubmit = function(val)
              submitPassword(val)
            end,
          }),
          ui.button({
            glyph = pendingConnectSince ~= nil and busyGlyphNode("loader-2") or "check",
            variant = "primary",
            controlSize = "sm",
            tooltip = noctalia.tr("panel.menu_connect"),
            enabled = pendingConnectSince == nil,
            onClick = function()
              submitPassword(passwordDraft)
            end,
          }),
          ui.button({
            glyph = "x",
            variant = "ghost",
            controlSize = "sm",
            tooltip = noctalia.tr("panel.cancel"),
            onClick = function()
              activePasswordSSID = nil
              passwordDraft = ""
              passwordSelectAll = false
              render()
            end,
          }),
        }),
      }

      if connectError and connectError.ssid == ap.ssid then
        table.insert(pwdItems, ui.row({ paddingH = 8, paddingV = 2 }, {
          ui.label({
            text = connectError.message or noctalia.tr("panel.connection_failed"),
            fontSize = 11,
            color = "error",
            maxLines = 2,
          }),
        }))
      end

      rows[#rows + 1] = ui.column({
        gap = 2,
        radius = 8,
        fill = "surface_container_highest/0.4",
        padding = 4,
      }, {
        rowItem,
        ui.column({ gap = 2 }, pwdItems),
      })
    else
      rows[#rows + 1] = rowItem
    end
  end

  return ui.column({
    fill = "surface_container",
    radius = 12,
    padding = 8,
    gap = 2,
  }, {
    ui.scroll({ gap = 2 }, rows),
  })
end

-- ── Header ───────────────────────────────────────────────────────────────────

local function header()
  local iconPath = state.iconPath
  local iconWidget
  if type(iconPath) == "string" and iconPath ~= "" then
    iconWidget = ui.image({
      path = iconPath,
      width = 36,
      height = 36,
      fit = "contain",
    })
  else
    iconWidget = ui.glyph({ name = "wifi-2", size = 28, color = "primary" })
  end

  return ui.row({ align = "center", justify = "space_between" }, {
    ui.row({ align = "center", gap = 10 }, {
      iconWidget,
      ui.label({ text = noctalia.tr("panel.title"), fontSize = 16, fontWeight = "bold" }),
    }),
    ui.row({ align = "center", gap = 4 }, {
      ui.button({
        glyph = "refresh",
        variant = "ghost",
        controlSize = "sm",
        tooltip = noctalia.tr("panel.refresh"),
        onClick = function()
          sendCommand({ action = "refresh" })
        end,
      }),
      ui.button({
        glyph = "settings",
        variant = "ghost",
        controlSize = "sm",
        tooltip = noctalia.tr("panel.open_settings"),
        onClick = function()
          noctalia.openSettings()
        end,
      }),
      ui.button({
        glyph = "x",
        variant = "ghost",
        controlSize = "sm",
        tooltip = noctalia.tr("panel.close"),
        onClick = function()
          panel.close()
        end,
      }),
    }),
  })
end

-- ── Main Render & Lifecycle ──────────────────────────────────────────────────

local function expirePending(now)
  local changed = false
  if pendingProfile ~= nil and now - pendingProfile.since >= PENDING_TIMEOUT_MS then
    pendingProfile = nil
    changed = true
  end
  if pendingRescanSince ~= nil and now - pendingRescanSince >= PENDING_TIMEOUT_MS then
    pendingRescanSince = nil
    changed = true
  end
  if pendingConnectSince ~= nil and now - pendingConnectSince >= 16000 then
    pendingConnectSince = nil
    changed = true
  end
  return changed
end

render = function()
  if not panelIsOpen then
    return
  end
  panel.setNeedsFrameTick(needsFrameTick())
  local children = {
    header(),
    batteryCard(),
    networkCard(),
  }

  local netList = networkRows()
  if netList then
    children[#children + 1] = netList
  end

  panel.render(ui.column({
    padding = 12,
    gap = 10,
  }, children))
end

noctalia.state.watch(STATE_KEY, function(s)
  if type(s) ~= "table" then
    return
  end
  local oldNetworks = state.networks
  state = s

  local profile = state.battery and state.battery.profile
  if pendingProfile ~= nil and profile == pendingProfile.id then
    pendingProfile = nil
  end
  if pendingRescanSince ~= nil and state.networks ~= oldNetworks then
    pendingRescanSince = nil
  end

  local err = state.connectError
  if err and err.time and err.time ~= lastHandledErrorTime then
    lastHandledErrorTime = err.time
    pendingConnectSince = nil
    if err.needsPassword and err.ssid then
      showAllNetworks = true
      activePasswordSSID = err.ssid
      passwordSelectAll = true
      passwordInputRev += 1
    end
  elseif pendingConnectSince ~= nil and state.network and state.network.connected and state.network.ssid == activePasswordSSID then
    pendingConnectSince = nil
    activePasswordSSID = nil
    passwordDraft = ""
    passwordSelectAll = false
  end

  render()
end)

function onOpen()
  panelIsOpen = true
  state = noctalia.state.get(STATE_KEY) or state
  panel.setWantsSecondTicks(true)
  sendCommand({ action = "refresh" })
  render()
end

function onConfigChanged()
  if not animationsEnabled() then
    panel.setNeedsFrameTick(false)
  end
  render()
end

function onClose()
  panelIsOpen = false
  panel.setWantsSecondTicks(false)
  pendingProfile = nil
  pendingRescanSince = nil
  pendingConnectSince = nil
  panel.setNeedsFrameTick(false)
end

function onFrameTick(deltaMs)
  if not panelIsOpen or not animationsEnabled() then
    panel.setNeedsFrameTick(false)
    return
  end
  local now = noctalia.nowMs()
  local changed = expirePending(now)

  local dt = tonumber(deltaMs) or FRAME_STEP_MS
  animElapsedMs += dt
  if animElapsedMs >= FRAME_STEP_MS then
    local step = animElapsedMs
    animElapsedMs = 0
    if pendingActive() then
      spinnerAngle = (spinnerAngle + step * 0.36) % 360
      changed = true
    end
  end

  if not needsFrameTick() then
    panel.setNeedsFrameTick(false)
  end
  if changed then
    render()
  end
end

function update()
  if not panelIsOpen then
    return
  end
  if expirePending(noctalia.nowMs()) then
    render()
  end
end
