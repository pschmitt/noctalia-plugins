--!nonstrict
-- iPhone Duo parametric SVG generator:
-- Draws a circular status badge with an outer 270° battery arc, a center
-- Wi-Fi/Ethernet glyph, and 4 signal dots curved along the bottom opening.

local M = {}

local CACHE_KEY = "@cacheKey@"
if CACHE_KEY:find("@", 1, true) then
  CACHE_KEY = "v4"
end

local FIND_BIN = "@find@"
if FIND_BIN:find("@", 1, true) then
  FIND_BIN = "find"
end

local SIZE = 64
local CENTER = SIZE / 2
local RADIUS = 24
local STROKE_W = 5.6
local CIRCUMFERENCE = 2 * math.pi * RADIUS
local ARC_SPAN_DEG = 270
local GAP_DEG = 360 - ARC_SPAN_DEG
local ARC_LENGTH = (ARC_SPAN_DEG / 360.0) * CIRCUMFERENCE
local START_ANGLE = 90 + GAP_DEG / 2.0

-- 4 signal dots spaced evenly across the 90° bottom opening (centered at 90°).
local DOT_ANGLES = { 120, 100, 80, 60 }
local DOT_RADIUS = 3.0

-- In-memory cache of generated SVG paths so repeated renders skip sync fileExists.
local readyPaths = {}

local function keyToken(s)
  return tostring(s or ""):gsub("[^%w]", "")
end

local function generateSvg(batteryPct, signalPct, charging, powerSaver, netType, colors)
  local fgNormal = colors.normal or "#E2E8F0"
  local trackColor = colors.track or "#475569"
  local bgColor = colors.bg or "#16161E"
  local criticalColor = colors.critical or "#FF3B30"
  local chargingColor = colors.charging or "#34C759"
  local powerSaverColor = colors.powerSaver or "#FFCC00"

  local batteryColor = fgNormal
  if charging then
    batteryColor = chargingColor
  elseif powerSaver then
    batteryColor = powerSaverColor
  elseif batteryPct <= (colors.criticalThreshold or 10) then
    batteryColor = criticalColor
  elseif batteryPct <= (colors.lowThreshold or 20) then
    batteryColor = powerSaverColor
  end

  local fillFraction = math.clamp(batteryPct / 100.0, 0.0, 1.0)
  local fillLength = math.max(0.1, fillFraction * ARC_LENGTH)

  -- 4 signal dots
  local dotsActive = 0
  if netType == "wifi" then
    if signalPct > 75 then
      dotsActive = 4
    elseif signalPct > 50 then
      dotsActive = 3
    elseif signalPct > 25 then
      dotsActive = 2
    elseif signalPct > 0 then
      dotsActive = 1
    end
  elseif netType == "ethernet" then
    dotsActive = 4
  end

  local dotsParts = {}
  for i, deg in ipairs(DOT_ANGLES) do
    local rad = math.rad(deg)
    local cx = CENTER + RADIUS * math.cos(rad)
    local cy = CENTER + RADIUS * math.sin(rad)
    local isDotActive = (i <= dotsActive)
    local dotColor = isDotActive and fgNormal or trackColor
    local dotOpacity = isDotActive and "1" or "0.4"
    dotsParts[#dotsParts + 1] = string.format(
      '<circle cx="%.2f" cy="%.2f" r="%.2f" fill="%s" opacity="%s" />',
      cx, cy, DOT_RADIUS, dotColor, dotOpacity
    )
  end

  -- Center connectivity glyph
  local rInner = 6.8
  local rOuter = 13.0
  local swInner = 3.2
  local swOuter = 3.4
  local wedgeR = 2.8
  local fy = CENTER + (rOuter + swOuter / 2.0 - 1.2) / 2.0

  local dx1 = rInner * 0.7071
  local dy1 = -rInner * 0.7071
  local innerArc = string.format(
    "M %.2f %.2f A %.2f %.2f 0 0 1 %.2f %.2f",
    CENTER - dx1, fy + dy1, rInner, rInner, CENTER + dx1, fy + dy1
  )

  local dx2 = rOuter * 0.7071
  local dy2 = -rOuter * 0.7071
  local outerArc = string.format(
    "M %.2f %.2f A %.2f %.2f 0 0 1 %.2f %.2f",
    CENTER - dx2, fy + dy2, rOuter, rOuter, CENTER + dx2, fy + dy2
  )

  local wx = wedgeR * 0.7071
  local wy = -wedgeR * 0.7071
  local wedge = string.format(
    "M %.2f %.2f L %.2f %.2f A %.2f %.2f 0 0 1 %.2f %.2f Z",
    CENTER, fy + 1.2, CENTER - wx, fy + wy, wedgeR, wedgeR, CENTER + wx, fy + wy
  )

  local centerGlyph
  if netType == "ethernet" then
    centerGlyph = string.format([[
    <g transform="translate(32, 32)" stroke="%s" stroke-linecap="round" stroke-linejoin="round" fill="none">
      <rect x="-6" y="-5.5" width="12" height="9" rx="2" stroke-width="2.2" />
      <path d="M -3 3.5 L -3 6.5 M 3 3.5 L 3 6.5 M -6 6.5 L 6 6.5" stroke-width="2.0" />
    </g>]], fgNormal)
  elseif netType == "disconnected" or netType == "none" then
    centerGlyph = string.format([[
    <g stroke="%s" stroke-linecap="round" fill="none">
      <path d="%s" fill="%s" stroke="none" opacity="0.35" />
      <path d="%s" stroke-width="%.1f" opacity="0.35" />
      <path d="%s" stroke-width="%.1f" opacity="0.35" />
      <path d="M 23 23 L 41 41" stroke="%s" stroke-width="2.6" />
    </g>]], trackColor, wedge, trackColor, innerArc, swInner, outerArc, swOuter, criticalColor)
  else
    centerGlyph = string.format([[
    <g stroke="%s" stroke-linecap="round" fill="none">
      <path d="%s" fill="%s" stroke="none" />
      <path d="%s" stroke-width="%.1f" />
      <path d="%s" stroke-width="%.1f" />
    </g>]], fgNormal, wedge, fgNormal, innerArc, swInner, outerArc, swOuter)
  end

  local boltGlyph = ""
  if charging then
    boltGlyph = string.format([[
    <g transform="translate(44, 11)" fill="%s" stroke="%s" stroke-width="1.0">
      <path d="M 2.5 -5 L -2 0.5 L 0.5 0.8 L -2 5 L 3.5 -0.5 L 1 -0.8 Z" />
    </g>]], chargingColor, bgColor)
  end

  return string.format([[<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">
  <!-- Battery Background Track -->
  <circle cx="%d" cy="%d" r="%d" fill="none"
          stroke="%s" stroke-opacity="0.35" stroke-width="%.1f"
          stroke-linecap="round"
          stroke-dasharray="%.2f %.2f"
          transform="rotate(%.1f %d %d)" />

  <!-- Battery Progress Fill -->
  <circle cx="%d" cy="%d" r="%d" fill="none"
          stroke="%s" stroke-width="%.1f"
          stroke-linecap="round"
          stroke-dasharray="%.2f %.2f"
          transform="rotate(%.1f %d %d)" />

  <!-- Signal Dots -->
  %s

  <!-- Center Connectivity Glyph -->
  %s

  <!-- Charging Badge -->
  %s
</svg>]],
    SIZE, SIZE, SIZE, SIZE,
    CENTER, CENTER, RADIUS, trackColor, STROKE_W, ARC_LENGTH, CIRCUMFERENCE, START_ANGLE, CENTER, CENTER,
    CENTER, CENTER, RADIUS, batteryColor, STROKE_W, fillLength, CIRCUMFERENCE, START_ANGLE, CENTER, CENTER,
    table.concat(dotsParts, "\n  "),
    centerGlyph,
    boltGlyph
  )
end

function M.ensure(batteryPct, signalPct, charging, powerSaver, netType, colors)
  local dataDir = noctalia.pluginDataDir()
  if not dataDir or dataDir == "" then
    return ""
  end

  local bBucket = math.floor(math.clamp(batteryPct or 0, 0, 100) / 2) * 2
  local sBucket = math.floor(math.clamp(signalPct or 0, 0, 100) / 10) * 10
  local cTag = charging and "c1" or "c0"
  local pTag = powerSaver and "p1" or "p0"
  local nTag = keyToken(netType or "wifi")
  local modeTag = colors.dark and "dk" or "lt"

  local colorSig = table.concat({
    keyToken(colors.normal),
    keyToken(colors.charging),
    keyToken(colors.powerSaver),
    keyToken(colors.critical),
    keyToken(colors.track),
    keyToken(colors.bg),
    tostring(colors.lowThreshold or 20),
    tostring(colors.criticalThreshold or 10),
    modeTag,
  }, "-")

  local filename = string.format("duo-%s-%d-%d-%s-%s-%s-%s.svg", CACHE_KEY, bBucket, sBucket, cTag, pTag, nTag, colorSig)
  local filePath = dataDir .. "/" .. filename

  if readyPaths[filePath] then
    return filePath
  end

  local svgCode = generateSvg(bBucket, sBucket, charging, powerSaver, netType or "wifi", colors)
  local ok = noctalia.writeFile(filePath, svgCode)
  if ok then
    readyPaths[filePath] = true
    return filePath
  end
  return ""
end

function M.prune()
  local dataDir = noctalia.pluginDataDir()
  if not dataDir or dataDir == "" then
    return
  end
  noctalia.runAsync({
    FIND_BIN,
    dataDir,
    "-maxdepth",
    "1",
    "-type",
    "f",
    "-name",
    "duo-*.svg",
    "-not",
    "-name",
    "duo-" .. CACHE_KEY .. "-*",
    "-delete",
  }, function(result)
    if result.exitCode ~= 0 and result.stderr ~= "" then
      noctalia.log("duo-status: cache prune failed: " .. result.stderr)
    end
  end, 5000)
end

return M
