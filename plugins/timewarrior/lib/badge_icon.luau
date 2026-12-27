--!nonstrict
-- Composited "main icon + corner state badge" bitmap for the bar widget's
-- optional badge_mode -- an alternative to swapping the whole icon per state
-- (tracking_glyph/stopped_glyph/clock_out_glyph normally replace the icon
-- outright; in badge mode they become a small overlay instead).
--
-- Maintains an in-memory readyPaths cache (zero sync fileExists after first
-- hit) and an inFlight dedup map so rapid pulse ticks never race concurrent
-- magick/rsvg-convert processes against the same output path.

local tablerCodepoint = require("./tabler_codepoint.luau")

local M = {}

local SUPERSAMPLE = 4
local BADGE_DIAMETER_RATIO = 0.62
local BADGE_MARGIN_RATIO = 0.03
local BADGE_FONT_RATIO = 0.62 -- of the badge diameter
local MAIN_FONT_RATIO = 0.72 -- of the full icon size, unaffected by the badge

local PULSE_FRAME_COUNT = 20
local MAIN_DILATE_RADIUS = 1

local CACHE_KEY = "@cacheKey@"
local MAGICK = "@magick@"
local RSVG_CONVERT = "@rsvgConvert@"
local FIND = "@find@"

-- In-memory caches:
-- readyPaths[path] = true once verified/generated in this runtime (avoids
-- synchronous fileExists on every render/pulse tick).
-- inFlight[path] = array of callbacks waiting on an active generation.
local readyPaths = {}
local inFlight = {}
local readyMainPaths = {}
local inFlightMain = {}

local function sanitize(s)
  return tostring(s or ""):gsub("[^%w]", "_")
end

local function quantizeAlpha(alpha)
  if alpha == nil then
    return nil
  end
  local clamped = math.clamp(tonumber(alpha) or 1, 0, 1)
  local step = math.floor(clamped * PULSE_FRAME_COUNT + 0.5)
  return step / PULSE_FRAME_COUNT
end

local function withAlpha(hexColor, alpha)
  if alpha == nil then
    return hexColor
  end
  local hex = tostring(hexColor or "")
  if not hex:match("^#%x%x%x%x%x%x$") then
    return hexColor
  end
  return hex .. string.format("%02x", math.floor(alpha * 255 + 0.5))
end

local function badgeCenter(position, workingSize, diameter, margin)
  local r = math.floor(diameter / 2)
  if position == "top_left" then
    return margin + r, margin + r
  elseif position == "top_right" then
    return workingSize - margin - r, margin + r
  elseif position == "bottom_left" then
    return margin + r, workingSize - margin - r
  end
  return workingSize - margin - r, workingSize - margin - r -- bottom_right, the default
end

local function path(key)
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return nil
  end
  return dir .. "/badge-" .. CACHE_KEY .. "-" .. sanitize(key) .. ".png"
end

local function mainRasterPath(workingSize)
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return nil
  end
  return dir .. "/main-" .. CACHE_KEY .. "-" .. tostring(workingSize) .. ".png"
end

local function drainCallbacks(map, key, value)
  local waiters = map[key]
  map[key] = nil
  if waiters ~= nil then
    for _, cb in ipairs(waiters) do
      cb(value)
    end
  end
end

local function ensureMainRaster(svgPath, workingSize, callback)
  local outPath = mainRasterPath(workingSize)
  if outPath == nil then
    callback(nil)
    return
  end
  if readyMainPaths[outPath] then
    callback(outPath)
    return
  end
  if inFlightMain[outPath] ~= nil then
    table.insert(inFlightMain[outPath], callback)
    return
  end
  if noctalia.fileExists(outPath) then
    readyMainPaths[outPath] = true
    callback(outPath)
    return
  end

  inFlightMain[outPath] = { callback }
  local dir = noctalia.pluginDataDir()
  local rawPath = dir .. "/main-raw-" .. tostring(workingSize) .. ".png"

  local rsvgStarted = noctalia.runAsync({
    RSVG_CONVERT,
    "-w",
    tostring(workingSize),
    "-h",
    tostring(workingSize),
    "-o",
    rawPath,
    svgPath,
  }, function(rsvgResult)
    if rsvgResult.exitCode ~= 0 then
      noctalia.log(
        "timewarrior: main icon SVG render failed: " .. noctalia.string.trim(rsvgResult.stderr or "unknown error")
      )
      drainCallbacks(inFlightMain, outPath, nil)
      return
    end

    local magickStarted = noctalia.runAsync({
      MAGICK,
      rawPath,
      "-morphology",
      "Dilate",
      "Disk:" .. tostring(MAIN_DILATE_RADIUS),
      outPath,
    }, function(dilateResult)
      if dilateResult.exitCode == 0 then
        readyMainPaths[outPath] = true
        drainCallbacks(inFlightMain, outPath, outPath)
      else
        noctalia.log(
          "timewarrior: main icon dilate failed: " .. noctalia.string.trim(dilateResult.stderr or "unknown error")
        )
        drainCallbacks(inFlightMain, outPath, nil)
      end
    end, 5000)

    if not magickStarted then
      drainCallbacks(inFlightMain, outPath, nil)
    end
  end, 5000)

  if not rsvgStarted then
    drainCallbacks(inFlightMain, outPath, nil)
  end
end

function M.ensure(opts, callback)
  local size = math.max(1, math.floor(tonumber(opts.size) or 16))
  local pulseAlpha = quantizeAlpha(opts.pulseAlpha)
  local key = table.concat({
    opts.mainGlyph or "",
    opts.badgeGlyph or "",
    opts.position or "",
    opts.mainColor or "",
    opts.badgeColor or "",
    opts.badgeBgColor or "",
    tostring(size),
    pulseAlpha ~= nil and string.format("p%.3f", pulseAlpha) or "static",
  }, "|")
  local outPath = path(key)
  if outPath == nil then
    callback(nil)
    return
  end
  if readyPaths[outPath] then
    callback(outPath)
    return
  end
  if inFlight[outPath] ~= nil then
    table.insert(inFlight[outPath], callback)
    return
  end
  if noctalia.fileExists(outPath) then
    readyPaths[outPath] = true
    callback(outPath)
    return
  end

  inFlight[outPath] = { callback }

  local workingSize = size * SUPERSAMPLE
  local badgeDiameter = math.floor(workingSize * BADGE_DIAMETER_RATIO)
  local badgeMargin = math.max(1, math.floor(workingSize * BADGE_MARGIN_RATIO))
  local font = opts.assetsDir .. "/noctalia-tabler.ttf"

  local function buildComposite(mainChar, badgeChar, mainSource)
    local args = { MAGICK }
    local function push(v) table.insert(args, v) end

    if mainChar ~= nil then
      push("-size")
      push(workingSize .. "x" .. workingSize)
      push("xc:none")
      push("-gravity")
      push("center")
      push("-fill")
      push(opts.mainColor)
      push("-font")
      push(font)
      push("-pointsize")
      push(tostring(math.floor(workingSize * MAIN_FONT_RATIO)))
      push("-annotate")
      push("+0+0")
      push(mainChar)
    else
      push(mainSource)
    end

    if badgeChar ~= nil then
      local cx, cy = badgeCenter(opts.position, workingSize, badgeDiameter, badgeMargin)
      local r = math.floor(badgeDiameter / 2)
      push("-fill")
      push(withAlpha(opts.badgeBgColor, pulseAlpha))
      push("-draw")
      push(string.format("circle %d,%d %d,%d", cx, cy, cx + r, cy))
      push("-gravity")
      push("center")
      push("-fill")
      push(opts.badgeColor)
      push("-font")
      push(font)
      push("-pointsize")
      push(tostring(math.floor(badgeDiameter * BADGE_FONT_RATIO)))
      push("-annotate")
      push(string.format("%+d%+d", cx - math.floor(workingSize / 2), cy - math.floor(workingSize / 2)))
      push(badgeChar)
    end

    push("-resize")
    push(size .. "x" .. size)
    push(outPath)

    local started = noctalia.runAsync(args, function(result)
      if result.exitCode == 0 then
        readyPaths[outPath] = true
        drainCallbacks(inFlight, outPath, outPath)
      else
        noctalia.log(
          "timewarrior: badge icon render failed: " .. noctalia.string.trim(result.stderr or "unknown error")
        )
        drainCallbacks(inFlight, outPath, nil)
      end
    end, 5000)

    if not started then
      drainCallbacks(inFlight, outPath, nil)
    end
  end

  local function afterChars(mainChar, badgeChar)
    if mainChar ~= nil then
      buildComposite(mainChar, badgeChar, nil)
    else
      ensureMainRaster(opts.logoSvgPath, workingSize, function(mainSource)
        if mainSource == nil then
          drainCallbacks(inFlight, outPath, nil)
          return
        end
        buildComposite(nil, badgeChar, mainSource)
      end)
    end
  end

  local function resolveBadge(mainChar)
    if (opts.badgeGlyph or "") == "" then
      afterChars(mainChar, nil)
      return
    end
    tablerCodepoint.charAsync(opts.badgeGlyph, opts.assetsDir, function(badgeChar)
      if badgeChar == nil then
        drainCallbacks(inFlight, outPath, nil)
        return
      end
      afterChars(mainChar, badgeChar)
    end)
  end

  if (opts.mainGlyph or "") == "" then
    resolveBadge(nil)
  else
    tablerCodepoint.charAsync(opts.mainGlyph, opts.assetsDir, function(mainChar)
      if mainChar == nil then
        drainCallbacks(inFlight, outPath, nil)
        return
      end
      resolveBadge(mainChar)
    end)
  end
end

-- Drop every generation but this build's using direct argv (no shell).
function M.prune()
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return
  end
  noctalia.runAsync({
    FIND,
    dir,
    "-maxdepth",
    "1",
    "-type",
    "f",
    "(",
    "-name",
    "badge-*.png",
    "-o",
    "-name",
    "main-*.png",
    ")",
    "-not",
    "-name",
    "main-raw-*.png",
    "-not",
    "-name",
    `*-{CACHE_KEY}-*`,
    "-delete",
  }, function(result)
    if result.exitCode ~= 0 then
      noctalia.log("timewarrior: badge cache prune failed: " .. noctalia.string.trim(result.stderr or "unknown error"))
    end
  end, 5000)
end

return M
