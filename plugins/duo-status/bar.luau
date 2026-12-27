--!nonstrict
-- Duo Status bar widget:
-- Displays the iPhone Duo status badge in the bar, with tooltips and click-to-open panel.

local STATE_KEY = "duo_status.state"
local state = noctalia.state.get(STATE_KEY)

local function updateTooltip()
  if not state then
    barWidget.setTooltip({
      { key = noctalia.tr("panel.title"), value = noctalia.tr("tooltip.initializing") },
    })
    return
  end

  local bat = state.battery or {}
  local net = state.network or {}

  local statusLabel = bat.status or noctalia.tr("panel.discharging")
  if bat.charging then
    statusLabel = noctalia.tr("panel.charging")
  elseif bat.status == "Full" or (bat.percent == 100 and not bat.charging) then
    statusLabel = noctalia.tr("panel.full")
  elseif bat.status == "Discharging" then
    statusLabel = noctalia.tr("panel.discharging")
  end

  local batText = string.format("%d%% (%s)", bat.percent or 0, statusLabel)
  if bat.timeRemaining and bat.timeRemaining ~= "" then
    local suffix = bat.charging and noctalia.tr("panel.to_full") or noctalia.tr("panel.remaining")
    batText = batText .. " • " .. bat.timeRemaining .. " " .. suffix
  end
  if bat.watts and bat.watts > 0 then
    batText = batText .. string.format(" (%s%.1f W)", bat.charging and "+" or "−", bat.watts)
  end

  local netText
  if net.connected then
    local netName = (net.ssid and net.ssid ~= "") and net.ssid
      or (net.type == "ethernet" and noctalia.tr("panel.ethernet") or noctalia.tr("panel.connected"))
    netText = string.format("%s (%d%%)", netName, net.signal or 0)
    if net.ip and net.ip ~= "" then
      netText = netText .. " • " .. net.ip
    end
  else
    netText = noctalia.tr("panel.disconnected")
  end

  barWidget.setTooltip({
    { key = noctalia.tr("tooltip.battery"), value = batText },
    { key = noctalia.tr("tooltip.network"), value = netText },
  })
end

local function render()
  local size = tonumber(noctalia.getConfig("icon_size")) or 24
  local showLabel = noctalia.getConfig("show_label") == true
  local iconPath = state and state.iconPath or nil

  local children = {}
  if type(iconPath) == "string" and iconPath ~= "" then
    children[#children + 1] = ui.image({
      path = iconPath,
      width = size,
      height = size,
      fit = "contain",
    })
  else
    children[#children + 1] = ui.glyph({
      name = "wifi-2",
      size = size * 0.8,
      color = "primary",
    })
  end

  if showLabel and state and state.battery then
    children[#children + 1] = ui.label({
      text = string.format("%d%%", state.battery.percent or 0),
      fontSize = 11,
      fontWeight = "semibold",
      color = "on_surface",
    })
  end

  barWidget.render(ui.row({
    align = "center",
    gap = 6,
  }, children))

  updateTooltip()
end

noctalia.state.watch(STATE_KEY, function(s)
  if type(s) == "table" then
    state = s
    render()
  end
end)

function onConfigChanged()
  render()
end

function onClick()
  noctalia.togglePanel("pschmitt/duo-status:panel")
end

function onRightClick()
  noctalia.runAsync({ "noctalia", "msg", "panel-open", "control-center", "network" }, function(_res) end, 5000)
end

render()
