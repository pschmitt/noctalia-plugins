--!nonstrict

-- Visual entity widgets: a lamp that fills up with its brightness, a heating
-- dial and a window with blinds. Each one is a fixed-size layered tile that
-- only draws; state, optimistic values and commands stay with the caller.

local shared = require("./shared.luau")

local M = {}

M.HEIGHT = 160
M.GAP = 8

-- Panel content width: 420 minus the host's and the panel's own padding and
-- the scrollbar gutter.
local CONTENT_WIDTH = 348
local TILE_RADIUS = 14
local TILE_FILL = "surface_container/0.58"
local CLEAR = "#00000000"
-- Slider geometry of the host: the track is inset by this much on both ends,
-- and "lg" is the tallest named control size.
local SLIDER_INSET = 2
local SLIDER_HEIGHT = 44
M.LEVEL_STEP = 5

-- Covers whose device class looks like a window covering. Garage doors, gates
-- and doors keep the plain card.
local WINDOW_COVERS = { [""] = true, awning = true, blind = true, curtain = true, shade = true, shutter = true, window = true }

function M.supports(entity)
  if type(entity) ~= "table" or entity.panel_controls ~= nil then return false end
  local domain = shared.domainOf(entity.entity_id)
  if domain == "cover" then return WINDOW_COVERS[tostring(entity.device_class or "")] == true end
  return domain == "light" or domain == "climate"
end

-- Three per row, but never a single tile alone in the last row.
local function rowSizes(count)
  local sizes = {}
  while count > 0 do
    local size = (count == 4 or count == 2) and 2 or math.min(3, count)
    sizes[#sizes + 1] = size
    count -= size
  end
  return sizes
end

local function tileWidth(perRow)
  return math.floor((CONTENT_WIDTH - M.GAP * (perRow - 1)) / perRow)
end

function M.roundLevel(value)
  local rounded = math.floor((tonumber(value) or 0) / M.LEVEL_STEP + 0.5) * M.LEVEL_STEP
  return math.max(0, math.min(100, rounded))
end

function M.lightIsDimmable(entity)
  local modes = entity.supported_color_modes
  if type(modes) == "string" and modes ~= "" then return modes ~= "onoff" and modes ~= "unknown" end
  return entity.brightness ~= nil
end

-- CoverEntityFeature.SET_POSITION is bit 3 (value 4) of supported_features.
function M.coverHasPosition(entity)
  local features = tonumber(entity.supported_features)
  return entity.position ~= nil and features ~= nil and math.floor(features / 4) % 2 == 1
end

function M.formatTemperature(value)
  local number = tonumber(value)
  if number == nil then return "—" end
  local text = string.format("%.1f", number):gsub("%.0$", "")
  return text .. "°"
end

-- Overlapping children: a column lays them out below each other, and each one
-- is then painted (and hit-tested) back at its own x/y. Later layers are on
-- top. Every layer is { x, y, height, node props…, build = constructor }.
local function stack(props, layers)
  local children = {}
  local offset = 0
  for index, layer in ipairs(layers) do
    local node = layer.props
    node.key = node.key or ("layer-" .. tostring(layer.id or index))
    node.translateX = layer.x or 0
    node.translateY = (layer.y or 0) - offset
    offset += layer.height
    children[index] = layer.build(node, layer.children)
  end
  props.gap = 0
  props.align = "start"
  props.clip = true
  return ui.column(props, children)
end

-- An invisible slider turned upright over the given area. Up is more.
local function verticalSlider(area, slider)
  local length = area.height + SLIDER_INSET * 2
  return {
    id = "slider",
    x = area.x + (area.width - length) / 2,
    y = area.y + (area.height - SLIDER_HEIGHT) / 2,
    height = SLIDER_HEIGHT,
    build = ui.slider,
    props = {
      min = 0,
      max = 100,
      step = M.LEVEL_STEP,
      value = slider.value,
      width = length,
      controlSize = "lg",
      opacity = 0,
      rotation = -90,
      scaleY = area.width / SLIDER_HEIGHT,
      onChange = slider.onChange,
      onDragEnd = slider.onDragEnd,
    },
  }
end

-- A label sizes itself by its text, which would shift the layers after it and
-- only center it within itself, so a row of fixed size holds it.
local function text(id, x, y, width, height, props, justify)
  props.maxWidth = width
  props.maxLines = 1
  return {
    id = id,
    x = x,
    y = y,
    height = height,
    build = ui.row,
    props = { width = width, height = height, justify = justify or "start", align = "center" },
    children = { ui.label(props) },
  }
end

-- The host colors a button's own glyph by its variant, which is unreadable on
-- a lit lamp. So the glyph is a layer below a button that only adds its hover
-- tint.
local function addIconButton(layers, id, x, y, glyph, color, props)
  layers[#layers + 1] = {
    id = id .. "-glyph",
    x = x,
    y = y,
    height = 30,
    build = ui.row,
    props = { width = 30, height = 30, justify = "center", align = "center" },
    children = { ui.glyph({ name = glyph, size = 18, color = color }) },
  }
  -- Needs some content; its own copy of the glyph is too small to see.
  props.glyph = glyph
  props.glyphSize = 1
  props.variant = "ghost"
  props.width = 30
  props.height = 30
  props.opacity = 0.35
  layers[#layers + 1] = { id = id, x = x, y = y, height = 30, build = ui.button, props = props }
end

local function addMenuButton(layers, x, y, color, ctx)
  addIconButton(layers, "menu", x, y, "dots-vertical", color, {
    tooltip = "Details (right-click for menu)",
    onClick = ctx.openDetails,
    onRightClick = ctx.openMenu,
  })
end

local function tileProps(entity, width, ctx)
  return {
    key = ctx.key,
    width = width,
    height = M.HEIGHT,
    radius = TILE_RADIUS,
    fill = TILE_FILL,
    border = ctx.selected and "primary" or "outline_variant/0",
    borderWidth = ctx.selected and 1 or 0,
  }
end

-- Readable text color on top of a fill.
local function inkOn(color)
  local red, green, blue = tostring(color):match("^#(%x%x)(%x%x)(%x%x)")
  if not red then return "on_primary" end
  local luminance = 0.299 * tonumber(red, 16) + 0.587 * tonumber(green, 16) + 0.114 * tonumber(blue, 16)
  return luminance > 140 and "#1f1a14" or "#ffffff"
end

-- ctx: key, selected, on, level (0-100), busyGlyph, slider (value and handlers),
-- toggle, openDetails, openMenu
function M.light(entity, width, ctx)
  local height = M.HEIGHT
  local unavailable = shared.isUnavailable(entity.state)
  local dimmable = M.lightIsDimmable(entity)
  local level = (ctx.on and not unavailable) and (dimmable and ctx.level or 100) or 0
  local color = shared.iconColor({ entity_id = entity.entity_id, state = "on", rgb = entity.rgb, rgb_g = entity.rgb_g, rgb_b = entity.rgb_b })
  local ink = inkOn(color)
  -- Low levels keep a visible, fully rounded base.
  local filled = level > 0 and math.max(TILE_RADIUS * 2, math.floor(height * level / 100 + 0.5)) or 0
  local label = unavailable and "Unavailable" or (level == 0 and "Off" or (dimmable and (tostring(math.floor(level + 0.5)) .. "%") or "On"))
  local bottomInk = filled >= 34 and ink or "on_surface"
  local topInk = filled >= height - 14 and ink or "on_surface"
  local muted = filled >= 34 and ink or "on_surface_variant"

  local layers = {
    {
      id = "fill",
      y = height - filled,
      height = filled,
      build = ui.box,
      props = { width = width, height = filled, radius = TILE_RADIUS, fill = filled > 0 and color or CLEAR },
    },
    text("value", 12, height - 46, width - 24, 22, { text = label, fontSize = unavailable and 12 or 17, fontWeight = "bold", color = bottomInk }),
    text("name", 12, height - 24, width - 24, 16, { text = entity.name or entity.entity_id, fontSize = 11, color = muted }),
  }
  if not unavailable then
    if dimmable then
      layers[#layers + 1] = verticalSlider({ x = 0, y = 0, width = width, height = height }, ctx.slider)
    else
      layers[#layers + 1] = {
        id = "switch",
        height = height,
        build = ui.box,
        props = { width = width, height = height, fill = CLEAR, onClick = ctx.toggle, tooltip = ctx.on and "Turn off" or "Turn on" },
      }
    end
    addIconButton(layers, "toggle", 5, 5, ctx.busyGlyph or shared.glyphFor("light", entity.icon, ctx.on and "on" or "off"), topInk, {
      tooltip = ctx.on and "Turn off" or "Turn on",
      enabled = ctx.busyGlyph == nil,
      onClick = ctx.toggle,
      onRightClick = ctx.openMenu,
    })
  end
  addMenuButton(layers, width - 33, 5, topInk, ctx)
  return stack(tileProps(entity, width, ctx), layers)
end

local ACTION_COLORS = { heating = "#ff8f75", preheating = "#ff8f75", cooling = "#7fb4ff" }

-- ctx: key, selected, on, target, busyGlyph, step(direction), toggle,
-- openDetails, openMenu
function M.climate(entity, width, ctx)
  local unavailable = shared.isUnavailable(entity.state)
  local active = ctx.on and not unavailable
  local minimum = tonumber(entity.min_temp) or 7
  local maximum = tonumber(entity.max_temp) or 35
  local target = active and tonumber(ctx.target) or nil
  local progress = 0
  if target ~= nil and maximum > minimum then
    progress = math.max(0.02, math.min(1, (target - minimum) / (maximum - minimum)))
  end
  local ringSize = 80
  local ringX = math.floor((width - ringSize) / 2)
  local buttonWidth = math.floor((width - 24 - 6) / 2)
  local current = tonumber(entity.current_temperature)

  local layers = {
    {
      id = "ring",
      x = ringX,
      y = 10,
      height = ringSize,
      build = ui.ring,
      props = {
        width = ringSize,
        height = ringSize,
        progress = progress,
        thickness = 7,
        fill = ACTION_COLORS[tostring(entity.hvac_action or "")] or "primary",
        track = "outline_variant/0.6",
      },
    },
    text("target", ringX, 31, ringSize, 22, {
      text = target ~= nil and M.formatTemperature(target) or (active and "On" or (unavailable and "—" or "Off")),
      fontSize = 17,
      fontWeight = "bold",
      color = "on_surface",
    }, "center"),
    text("current", ringX, 53, ringSize, 16, {
      text = current ~= nil and M.formatTemperature(current) or "",
      fontSize = 11,
      color = "on_surface_variant",
    }, "center"),
  }
  if not unavailable then
    addIconButton(layers, "power", 2, 2, ctx.busyGlyph or "power", ctx.on and "primary" or "on_surface_variant", {
      tooltip = ctx.on and "Turn off" or "Turn on",
      enabled = ctx.busyGlyph == nil,
      onClick = ctx.toggle,
      onRightClick = ctx.openMenu,
    })
  end
  for index, direction in ipairs({ -1, 1 }) do
    layers[#layers + 1] = {
      id = direction < 0 and "cooler" or "warmer",
      x = 12 + (index - 1) * (buttonWidth + 6),
      y = 98,
      height = 30,
      build = ui.button,
      props = {
        -- A button with only a glyph would become a square.
        text = direction < 0 and "−" or "+",
        fontSize = 16,
        variant = "secondary",
        width = buttonWidth,
        height = 30,
        enabled = target ~= nil,
        tooltip = direction < 0 and "Cooler" or "Warmer",
        onClick = function() ctx.step(direction) end,
        onRightClick = ctx.openMenu,
      },
    }
  end
  layers[#layers + 1] = text("name", 10, M.HEIGHT - 24, width - 20, 16, {
    text = entity.name or entity.entity_id,
    fontSize = 11,
    color = "on_surface_variant",
  }, "center")
  addMenuButton(layers, width - 32, 2, "on_surface_variant", ctx)
  return stack(tileProps(entity, width, ctx), layers)
end

-- ctx: key, selected, position (0 closed - 100 open), slider, command(name),
-- openDetails, openMenu
function M.cover(entity, width, ctx)
  local unavailable = shared.isUnavailable(entity.state)
  local state = tostring(entity.state or ""):lower()
  local moving = state == "opening" or state == "closing"
  local position = tonumber(ctx.position) or (state == "closed" and 0 or 100)
  local window = { x = 7, y = 7, width = width - 14, height = M.HEIGHT - 58 }
  local label
  if unavailable then
    label = "Unavailable"
  elseif moving then
    label = state == "opening" and "Opening" or "Closing"
  elseif position <= 0 then
    label = "Closed"
  elseif position >= 100 then
    label = "Open"
  else
    label = tostring(math.floor(position + 0.5)) .. "%"
  end

  local layers = {
    {
      id = "window",
      x = window.x,
      y = window.y,
      height = window.height,
      build = stack,
      props = { width = window.width, height = window.height, radius = 4, opacity = unavailable and 0.4 or 1 },
      children = {
        {
          id = "view",
          height = window.height,
          build = ui.image,
          props = { path = "assets/window-view.svg", width = window.width, height = window.height, fit = "cover" },
        },
        {
          id = "slats",
          y = -math.floor(window.height * position / 100 + 0.5),
          height = window.height,
          build = ui.image,
          props = { path = "assets/window-slats.svg", width = window.width, height = window.height, fit = "stretch" },
        },
      },
    },
    text("value", 12, M.HEIGHT - 46, width - 46, 22, { text = label, fontSize = (unavailable or moving) and 13 or 17, fontWeight = "bold", color = "on_surface" }),
    text("name", 12, M.HEIGHT - 24, width - 24, 16, { text = entity.name or entity.entity_id, fontSize = 11, color = "on_surface_variant" }),
  }
  if not unavailable then
    if M.coverHasPosition(entity) then
      layers[#layers + 1] = verticalSlider(window, ctx.slider)
    else
      -- No position support: the upper half opens, the lower half closes.
      local half = math.floor(window.height / 2)
      for index, command in ipairs({ "open", "close" }) do
        layers[#layers + 1] = {
          id = command,
          x = window.x,
          y = window.y + (index - 1) * half,
          height = half,
          build = ui.box,
          props = {
            width = window.width,
            height = half,
            fill = CLEAR,
            tooltip = command == "open" and "Open" or "Close",
            onClick = function() ctx.command(command) end,
          },
        }
      end
    end
    if moving then
      layers[#layers + 1] = {
        id = "stop",
        x = math.floor(width / 2) - 18,
        y = window.y + math.floor(window.height / 2) - 18,
        height = 36,
        build = ui.button,
        props = {
          glyph = "player-stop",
          variant = "primary",
          width = 36,
          height = 36,
          tooltip = "Stop",
          onClick = function() ctx.command("stop") end,
        },
      }
    end
  end
  addMenuButton(layers, width - 33, M.HEIGHT - 50, "on_surface_variant", ctx)
  return stack(tileProps(entity, width, ctx), layers)
end

-- Splits a group into widgets first and plain cards after them, both in their
-- configured order. A single widget would leave most of its row empty, so it
-- stays a card.
function M.split(ids, rowFor)
  if noctalia.getConfig("panel_widgets") == false then return {}, ids end
  local tiles, cards = {}, {}
  for _, id in ipairs(ids) do
    if M.supports(rowFor(id)) then
      tiles[#tiles + 1] = id
    else
      cards[#cards + 1] = id
    end
  end
  if #tiles < 2 then return {}, ids end
  return tiles, cards
end

-- build(entity, width, selected) makes one widget. register(id) adds it to
-- the keyboard order and returns whether it is selected.
function M.rows(ids, rowFor, build, register)
  local rows = {}
  local index = 1
  for _, size in ipairs(rowSizes(#ids)) do
    local tiles = {}
    local key = "ha-widgets-" .. ids[index]
    for _ = 1, size do
      local id = ids[index]
      tiles[#tiles + 1] = build(rowFor(id), tileWidth(size), register(id))
      index += 1
    end
    rows[#rows + 1] = ui.row({ key = key, gap = M.GAP }, tiles)
  end
  return rows
end

return M
