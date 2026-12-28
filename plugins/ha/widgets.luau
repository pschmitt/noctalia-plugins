--!nonstrict

-- Visual entity widgets: a lamp that fills up with its brightness, a heating
-- dial and a window with blinds. Each one is a fixed-size layered tile that
-- only draws; state, optimistic values and commands stay with the caller.

local shared = require("./shared.luau")

local M = {}

-- Reached through this module: panel.luau has no room for another local.
M.overview = require("./overview.luau")
M.search = require("./search.luau")
M.camera = require("./camera.luau")
M.habits = require("./habits.luau")

local HEIGHT = 160
local COMPACT_HEIGHT = 52
local COMPACT_STRIP = 3
local COVER_FOOTER = 54
local ICON_SIZE = 30

-- Panel content width: 420 minus the host's margin on both sides.
M.CONTENT_WIDTH = 392
-- The host's ui.scroll pads its content and reserves this for its scrollbar.
M.SCROLL_PADDING = 4
M.SCROLLBAR_LANE = 12
local TILE_RADIUS = 14
local TILE_FILL = "surface_container/0.58"
local CLEAR = "#00000000"
local SOFT_TEXT = "on_surface/0.78"
-- Slider geometry of the host: the track is inset by this much on both ends,
-- and "lg" is the tallest named control size.
local SLIDER_INSET = 2
local SLIDER_HEIGHT = 44
-- The host gives every slider this length whatever its width prop says, so the
-- wanted length is reached by scaling.
local SLIDER_LENGTH = 180
M.LEVEL_STEP = 5

-- Compact mode draws slim tiles that are dragged sideways. rows() updates it.
local compact = false

function M.isCompact()
  return noctalia.getConfig("panel_compact") == true
end

function M.gap()
  return M.isCompact() and 6 or 8
end

-- Covers whose device class looks like a window covering. Garage doors, gates
-- and doors keep the plain card.
local WINDOW_COVERS = { [""] = true, awning = true, blind = true, curtain = true, shade = true, shutter = true, window = true }

function M.isWindowCover(entity)
  return WINDOW_COVERS[tostring(entity.device_class or "")] == true
end

function M.supports(entity)
  if type(entity) ~= "table" or entity.panel_controls ~= nil then return false end
  local domain = shared.domainOf(entity.entity_id)
  if domain == "cover" then return M.isWindowCover(entity) end
  return domain == "light" or domain == "climate"
end

-- Three per row, but never a single tile alone in the last row. Slim tiles go
-- in pairs, and a last one takes the whole row.
local function rowSizes(count)
  local sizes = {}
  while count > 0 do
    local size = compact and math.min(2, count) or (count == 4 or count == 2) and 2 or math.min(3, count)
    sizes[#sizes + 1] = size
    count -= size
  end
  return sizes
end

-- The first tiles take the pixels that do not divide evenly.
local function tileWidth(perRow, index)
  local total = M.CONTENT_WIDTH - M.gap() * (perRow - 1)
  return math.floor(total / perRow) + (index <= total % perRow and 1 or 0)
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

-- An invisible slider over the given area: upright (up is more) or lying down.
local function dragArea(area, slider, upright)
  local length = upright and area.height or area.width
  return {
    id = "slider",
    x = area.x + (area.width - SLIDER_LENGTH) / 2,
    y = area.y + (area.height - SLIDER_HEIGHT) / 2,
    height = SLIDER_HEIGHT,
    build = ui.slider,
    props = {
      min = 0,
      max = 100,
      step = M.LEVEL_STEP,
      value = slider.value,
      width = SLIDER_LENGTH,
      controlSize = "lg",
      opacity = 0,
      rotation = upright and -90 or 0,
      scaleX = length / (SLIDER_LENGTH - SLIDER_INSET * 2),
      scaleY = (upright and area.width or area.height) / SLIDER_HEIGHT,
      onChange = slider.onChange,
      onDragEnd = slider.onDragEnd,
    },
  }
end

-- Shows only this part of its layers. The host cannot round single corners or
-- change a text's color halfway, but a clipped full-size copy can do both.
local function window(id, x, y, width, height, layers)
  return { id = id, x = x, y = y, height = height, build = stack, props = { width = width, height = height }, children = layers }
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

local function valueText(x, y, width, value, color)
  return text("value", x, y, width, 26, { text = value, fontSize = #value * 12 > width and 15 or 20, fontWeight = "bold", color = color })
end

local function nameText(x, y, width, entity, color, justify)
  return text("name", x, y, width, 18, { text = entity.name or entity.entity_id, fontSize = 12, fontWeight = "medium", color = color }, justify)
end

local function icon(id, x, y, name, color)
  return {
    id = id .. "-glyph",
    x = x,
    y = y,
    height = ICON_SIZE,
    build = ui.row,
    props = { width = ICON_SIZE, height = ICON_SIZE, justify = "center", align = "center" },
    children = { ui.glyph({ name = name, size = 18, color = color }) },
  }
end

-- The host colors a button's own glyph by its variant, which is unreadable on
-- a lit lamp. So icon() draws the glyph and this button above it only adds the
-- click and a hover tint.
local function iconButton(id, x, y, props)
  -- Needs some content; this one is too small to see.
  props.glyph = "point"
  props.glyphSize = 1
  props.variant = "ghost"
  props.width = ICON_SIZE
  props.height = ICON_SIZE
  props.opacity = 0.35
  return { id = id, x = x, y = y, height = ICON_SIZE, build = ui.button, props = props }
end

local function menuButton(x, y, ctx)
  return iconButton("menu", x, y, {
    tooltip = "Details (right-click for menu)",
    onClick = ctx.openDetails,
    onRightClick = ctx.openMenu,
  })
end

local function powerButton(id, x, y, ctx)
  return iconButton(id, x, y, {
    tooltip = ctx.on and "Turn off" or "Turn on",
    enabled = ctx.busyGlyph == nil,
    onClick = ctx.toggle,
    onRightClick = ctx.openMenu,
  })
end

local function clickArea(id, x, y, width, height, tooltip, onClick)
  return {
    id = id,
    x = x,
    y = y,
    height = height,
    build = ui.box,
    props = { width = width, height = height, fill = CLEAR, tooltip = tooltip, onClick = onClick },
  }
end

local function roundedFill(width, height, color)
  return { id = "fill", height = height, build = ui.box, props = { width = width, height = height, radius = TILE_RADIUS, fill = color } }
end

local function tile(width, ctx, layers)
  return stack({
    key = ctx.key,
    width = width,
    height = compact and COMPACT_HEIGHT or HEIGHT,
    radius = TILE_RADIUS,
    fill = TILE_FILL,
    border = ctx.selected and "primary" or "outline_variant/0",
    borderWidth = ctx.selected and 1 or 0,
  }, layers)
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
  local height = compact and COMPACT_HEIGHT or HEIGHT
  local unavailable = shared.isUnavailable(entity.state)
  local dimmable = M.lightIsDimmable(entity)
  local level = (ctx.on and not unavailable) and (dimmable and ctx.level or 100) or 0
  local color = shared.iconColor({ entity_id = entity.entity_id, state = "on", rgb = entity.rgb, rgb_g = entity.rgb_g, rgb_b = entity.rgb_b })
  local glyph = ctx.busyGlyph or shared.glyphFor("light", entity.icon, ctx.on and "on" or "off")
  local value = unavailable and "Unavailable" or (level == 0 and "Off" or (dimmable and (tostring(math.floor(level + 0.5)) .. "%") or "On"))
  local toggleAt = compact and { x = 6, y = 11 } or { x = 5, y = 5 }
  local menuAt = compact and { x = width - 32, y = 11 } or { x = width - 33, y = 5 }

  local extent = level > 0 and math.max(3, math.floor((compact and width or height) * level / 100 + 0.5)) or 0
  -- The edge of a low fill would cut through the texts, so it lifts them.
  local nameY, valueY = height - 26, height - 50
  if extent > 8 and extent <= 18 then
    nameY -= extent - 8
    valueY -= extent - 8
  elseif extent > 18 and extent < 50 then
    valueY = math.min(valueY, height - extent - 27)
  end

  -- Everything readable. Large tiles draw it a second time inside the fill.
  local function face(main, soft, dy, iconColor)
    local layers = {
      icon("toggle", toggleAt.x, toggleAt.y + dy, glyph, iconColor),
      icon("menu", menuAt.x, menuAt.y + dy, "dots-vertical", main),
    }
    if compact then
      layers[3] = text("name", 42, 8 + dy, width - 76, 18, { text = entity.name or entity.entity_id, fontSize = 13, fontWeight = "semibold", color = main })
      layers[4] = text("value", 42, 26 + dy, width - 76, 18, { text = value, fontSize = 12, fontWeight = "medium", color = soft })
    else
      layers[3] = valueText(12, valueY + dy, width - 24, value, main)
      layers[4] = nameText(12, nameY + dy, width - 24, entity, soft)
    end
    return layers
  end

  local layers = face("on_surface", SOFT_TEXT, 0, compact and level > 0 and color or "on_surface")
  if level > 0 and compact then
    -- Some level always ends inside the name here, so the fill is only a tint
    -- that light text stays readable on, with the full color along the bottom.
    local tint = roundedFill(width, height, color)
    tint.props.opacity = 0.28
    local strip = roundedFill(width, height, color)
    strip.y = COMPACT_STRIP - height
    table.insert(layers, 1, window("lit", 0, 0, extent, height, { tint }))
    table.insert(layers, 2, window("strip", 0, height - COMPACT_STRIP, extent, COMPACT_STRIP, { strip }))
  elseif level > 0 then
    local ink = inkOn(color)
    local top = height - extent
    local lit = face(ink, ink, -top, ink)
    local fill = roundedFill(width, height, color)
    fill.y = -top
    table.insert(lit, 1, fill)
    layers[#layers + 1] = window("lit", 0, top, width, extent, lit)
  end
  if not unavailable then
    if dimmable then
      if compact then
        -- The icon sits where a low level is grabbed, so it is no button.
        ctx.slider.tapBelow = (toggleAt.x + ICON_SIZE) / width * 100
        ctx.slider.onTap = function()
          if ctx.busyGlyph == nil then ctx.toggle() end
        end
      end
      layers[#layers + 1] = dragArea({ x = 0, y = 0, width = width, height = height }, ctx.slider, not compact)
    else
      layers[#layers + 1] = clickArea("switch", 0, 0, width, height, ctx.on and "Turn off" or "Turn on", ctx.toggle)
    end
    if not (compact and dimmable) then layers[#layers + 1] = powerButton("toggle", toggleAt.x, toggleAt.y, ctx) end
  end
  layers[#layers + 1] = menuButton(menuAt.x, menuAt.y, ctx)
  return tile(width, ctx, layers)
end

local ACTION_COLORS = { heating = "#ff9b85", preheating = "#ff9b85", cooling = "#8fbcff" }

-- The host's ring is a full circle starting at the top. Two turned ones make a
-- dial that is open at the bottom.
local function addDial(layers, x, y, size, thickness, progress, color)
  for index, part in ipairs({ { 1, "outline_variant/0.7" }, { progress, color } }) do
    layers[#layers + 1] = {
      id = index == 1 and "track" or "dial",
      x = x,
      y = y,
      height = size,
      build = ui.ring,
      props = {
        width = size,
        height = size,
        progress = part[1] * 0.75,
        thickness = thickness,
        fill = part[2],
        track = CLEAR,
        rotation = -135,
        opacity = part[1] > 0 and 1 or 0,
      },
    }
  end
end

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
  local color = ACTION_COLORS[tostring(entity.hvac_action or "")] or "primary"
  local targetText = target ~= nil and M.formatTemperature(target) or (active and "On" or (unavailable and "—" or "Off"))
  local current = tonumber(entity.current_temperature)
  local currentText = unavailable and "Unavailable" or (current ~= nil and M.formatTemperature(current) or "")
  local layers = {}

  if compact then
    addDial(layers, 5, 5, 42, 4, progress, color)
    layers[#layers + 1] = text("target", 5, 16, 42, 18, { text = targetText, fontSize = #targetText > 4 and 10 or 12, fontWeight = "bold", color = "on_surface" }, "center")
    layers[#layers + 1] = text("name", 54, 8, width - 120, 18, { text = entity.name or entity.entity_id, fontSize = 13, fontWeight = "semibold", color = "on_surface" })
    layers[#layers + 1] = text("current", 54, 26, width - 120, 18, { text = currentText, fontSize = 12, fontWeight = "medium", color = SOFT_TEXT })
    layers[#layers + 1] = clickArea("menu", 5, 5, width - 70, 42, "Details", ctx.openDetails)
    if target ~= nil then
      for index, direction in ipairs({ -1, 1 }) do
        local id = direction < 0 and "cooler" or "warmer"
        local x = width - 64 + (index - 1) * ICON_SIZE
        layers[#layers + 1] = icon(id, x, 11, direction < 0 and "minus" or "plus", "on_surface")
        layers[#layers + 1] = iconButton(id, x, 11, {
          tooltip = direction < 0 and "Cooler" or "Warmer",
          onClick = function() ctx.step(direction) end,
          onRightClick = ctx.openMenu,
        })
      end
    elseif not unavailable then
      layers[#layers + 1] = icon("power", width - 34, 11, ctx.busyGlyph or "power", ctx.on and "primary" or "on_surface")
      layers[#layers + 1] = powerButton("power", width - 34, 11, ctx)
    end
    return tile(width, ctx, layers)
  end

  local size = 88
  local x = math.floor((width - size) / 2)
  local buttonWidth = math.floor((width - 24 - 6) / 2)
  addDial(layers, x, 8, size, 8, progress, color)
  layers[#layers + 1] = text("target", x, 32, size, 24, { text = targetText, fontSize = 19, fontWeight = "bold", color = "on_surface" }, "center")
  layers[#layers + 1] = text("current", x, 55, size, 17, { text = unavailable and "" or currentText, fontSize = 12, fontWeight = "medium", color = SOFT_TEXT }, "center")
  if not unavailable then
    layers[#layers + 1] = icon("power", 2, 2, ctx.busyGlyph or "power", ctx.on and "primary" or SOFT_TEXT)
    layers[#layers + 1] = powerButton("power", 2, 2, ctx)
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
        fontSize = 18,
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
  layers[#layers + 1] = nameText(10, HEIGHT - 26, width - 20, entity, SOFT_TEXT, "center")
  layers[#layers + 1] = icon("menu", width - 32, 2, "dots-vertical", SOFT_TEXT)
  layers[#layers + 1] = menuButton(width - 32, 2, ctx)
  return tile(width, ctx, layers)
end

-- The view with the blinds hanging `drop` pixels down. Both pictures have the
-- full size and corners of their area; the blinds are cut off at their edge.
local function addView(layers, x, y, width, height, radius, drop)
  local function picture(id, path, fit)
    return { id = id, height = height, build = ui.image, props = { path = path, width = width, height = height, radius = radius, fit = fit } }
  end
  local view = picture("view", "assets/window-view.svg", "cover")
  view.x, view.y = x, y
  layers[#layers + 1] = view
  if drop <= 0 then return end
  -- Less than the corner radius would show the rail outside of the corners.
  drop = math.max(radius, math.floor(drop + 0.5))
  local blinds = { picture("slats", "assets/window-slats.svg", "stretch") }
  if drop < height then
    blinds[2] = { id = "rail", y = drop - 3, height = 3, build = ui.box, props = { width = width, height = 3, fill = "#6f7288" } }
  end
  layers[#layers + 1] = window("blinds", x, y, width, drop, blinds)
end

-- ctx: key, selected, position (0 closed - 100 open), slider, command(name),
-- openDetails, openMenu
function M.cover(entity, width, ctx)
  local unavailable = shared.isUnavailable(entity.state)
  local state = tostring(entity.state or ""):lower()
  local moving = state == "opening" or state == "closing"
  local position = tonumber(ctx.position) or (state == "closed" and 0 or 100)
  local draggable = not unavailable and M.coverHasPosition(entity)
  local value
  if unavailable then
    value = "Unavailable"
  elseif moving then
    value = state == "opening" and "Opening" or "Closing"
  elseif position <= 0 then
    value = "Closed"
  elseif position >= 100 then
    value = "Open"
  else
    value = tostring(math.floor(position + 0.5)) .. "%"
  end
  local function command(name) return function() ctx.command(name) end end
  local layers = {}

  if compact then
    addView(layers, 6, 6, 40, 40, 9, 40 * (100 - position) / 100)
    local textWidth = width - 54 - 36
    layers[#layers + 1] = text("name", 54, 8, textWidth, 18, { text = entity.name or entity.entity_id, fontSize = 13, fontWeight = "semibold", color = "on_surface" })
    layers[#layers + 1] = text("value", 54, 26, textWidth, 18, { text = value, fontSize = 12, fontWeight = "medium", color = SOFT_TEXT })
    local toggle = command(position > 0 and "close" or "open")
    if draggable then
      -- Pulled up and down anywhere on the tile. A click toggles.
      ctx.slider.tapAnywhere = true
      ctx.slider.onTap = toggle
      layers[#layers + 1] = dragArea({ x = 0, y = 0, width = width - 36, height = COMPACT_HEIGHT }, ctx.slider, true)
    elseif unavailable then
      layers[#layers + 1] = clickArea("details", 0, 0, width - 36, COMPACT_HEIGHT, "Details", ctx.openDetails)
    else
      layers[#layers + 1] = clickArea("details", 0, 0, width - 36, COMPACT_HEIGHT, position > 0 and "Close" or "Open", toggle)
    end
    local function action(y, buttonHeight, glyph, tooltip, name)
      layers[#layers + 1] = icon(name, width - 34, y + (buttonHeight - ICON_SIZE) / 2, glyph, "on_surface")
      local button = iconButton(name, width - 34, y, { tooltip = tooltip, onClick = command(name), onRightClick = ctx.openMenu })
      button.height = buttonHeight
      button.props.height = buttonHeight
      layers[#layers + 1] = button
    end
    if unavailable then
      layers[#layers + 1] = icon("menu", width - 32, 11, "dots-vertical", "on_surface")
      layers[#layers + 1] = menuButton(width - 32, 11, ctx)
    elseif moving then
      action(11, ICON_SIZE, "player-stop", "Stop", "stop")
    else
      action(2, 24, "chevron-up", "Open (right-click for menu)", "open")
      action(26, 24, "chevron-down", "Close (right-click for menu)", "close")
    end
    return tile(width, ctx, layers)
  end

  local glass = HEIGHT - COVER_FOOTER
  addView(layers, 0, 0, width, HEIGHT, TILE_RADIUS, glass * (100 - position) / 100)
  layers[1].props.opacity = unavailable and 0.4 or 1
  -- The hills reach down behind the text, so its colors do not follow the theme.
  layers[#layers + 1] = valueText(12, HEIGHT - 50, width - 46, value, "#ffffff")
  layers[#layers + 1] = nameText(12, HEIGHT - 26, width - 24, entity, "#d3d8e6")
  if draggable then
    layers[#layers + 1] = dragArea({ x = 0, y = 0, width = width, height = glass }, ctx.slider, true)
  elseif not unavailable then
    -- No position support: the upper half opens, the lower half closes.
    local half = math.floor(glass / 2)
    for index, name in ipairs({ "open", "close" }) do
      local y = (index - 1) * half
      if not moving then
        layers[#layers + 1] = {
          id = name .. "-hint",
          x = math.floor((width - ICON_SIZE) / 2),
          y = y + math.floor((half - ICON_SIZE) / 2),
          height = ICON_SIZE,
          build = ui.box,
          props = { width = ICON_SIZE, height = ICON_SIZE, radius = ICON_SIZE / 2, fill = "#11131a99" },
        }
        layers[#layers + 1] = icon(name, math.floor((width - ICON_SIZE) / 2), y + math.floor((half - ICON_SIZE) / 2), index == 1 and "chevron-up" or "chevron-down", "#ffffff")
      end
      layers[#layers + 1] = clickArea(name, 0, y, width, half, index == 1 and "Open" or "Close", command(name))
    end
  end
  if moving then
    layers[#layers + 1] = {
      id = "stop",
      x = math.floor(width / 2) - 18,
      y = math.floor(glass / 2) - 18,
      height = 36,
      build = ui.button,
      props = { glyph = "player-stop", variant = "primary", width = 36, height = 36, tooltip = "Stop", onClick = command("stop") },
    }
  end
  layers[#layers + 1] = icon("menu", width - 33, HEIGHT - 41, "dots-vertical", "#ffffff")
  layers[#layers + 1] = menuButton(width - 33, HEIGHT - 41, ctx)
  return tile(width, ctx, layers)
end

-- A full ring with a text in its middle. progress is 0-1.
function M.progressRing(size, thickness, progress, color, value, caption)
  local middle = math.floor(size / 2)
  local width = size - thickness * 2 - 12
  local top = caption == "" and middle - 16 or middle - 24
  return stack({ key = "progress-ring", width = size, height = size }, {
    {
      id = "ring",
      height = size,
      build = ui.ring,
      props = { width = size, height = size, progress = progress, thickness = thickness, fill = color, track = "on_surface/0.14" },
    },
    text("value", thickness + 6, top, width, 32, { text = value, fontSize = #value > 6 and 18 or 26, fontWeight = "bold", color = "on_surface" }, "center"),
    text("caption", thickness + 6, middle + 8, width, 18, { text = caption, fontSize = 12, color = SOFT_TEXT }, "center"),
  })
end

-- Splits a group into widgets first and plain cards after them, both in their
-- configured order. A single large widget would leave most of its row empty,
-- so it stays a card.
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
  if #tiles < 2 and not M.isCompact() then return {}, ids end
  return tiles, cards
end

-- build(entity, width, selected) makes one widget. register(id) adds it to
-- the keyboard order and returns whether it is selected.
function M.rows(ids, rowFor, build, register)
  compact = M.isCompact()
  local rows = {}
  local index = 1
  for _, size in ipairs(rowSizes(#ids)) do
    local tiles = {}
    local key = "ha-widgets-" .. ids[index]
    for column = 1, size do
      local id = ids[index]
      tiles[#tiles + 1] = build(rowFor(id), tileWidth(size, column), register(id))
      index += 1
    end
    rows[#rows + 1] = ui.row({ key = key, gap = M.gap() }, tiles)
  end
  return rows
end

return M
