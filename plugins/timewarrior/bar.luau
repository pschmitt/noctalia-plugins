--!nonstrict
-- Timewarrior bar widget entry.
--
-- Declarative render (barWidget.render) showing the Timewarrior logo or state
-- badge beside the configured metric (today's total by default). Watches the
-- service's consolidated "tw_snapshot" table and only schedules frequent ticks
-- when the tracking badge pulse is actively animating.

local duration = require("./lib/duration.luau")
local formats = require("./lib/formats.luau")
local overtime = require("./lib/overtime.luau")
local badgeIcon = require("./lib/badge_icon.luau")

local initialSnapshot = noctalia.state.get("tw_snapshot")
local state = (type(initialSnapshot) == "table" and initialSnapshot.status)
  or { active = false, duration = "", today = "", since = "", closed = 0 }
local summary = (type(initialSnapshot) == "table" and initialSnapshot.summary)
  or { week = "", month = "" }
local previewKind = nil
local pruned = false

local function maybePruneBadgeCache()
  if not pruned and noctalia.getConfig("badge_mode") == true then
    pruned = true
    badgeIcon.prune()
  end
end

maybePruneBadgeCache()

-- Forward-declared: badgeModeIcon() calls render() once an async composite finishes.
local render

local LOGO_TRACKING = "assets/timewarrior-logo.svg"
local LOGO_STOPPED = "assets/pause.svg"
local LOGO_SIMPLE_SVG = noctalia.pluginDir() .. "/assets/timewarrior-logo-simple.svg"

local GLYPH_SETTINGS = {
  tracking = "tracking_glyph",
  stopped = "stopped_glyph",
  clock_out = "clock_out_glyph",
}

local LOGOS = {
  tracking = LOGO_TRACKING,
  stopped = LOGO_STOPPED,
  clock_out = LOGO_STOPPED,
}

local BUNDLED_BADGES = {
  tracking = "assets/status-tracking.png",
  stopped = "assets/status-stopped.png",
  clock_out = "assets/status-clock-out.png",
}

local BUNDLED_BADGE_GLYPHS = {
  tracking = { [""] = true, ["player-play"] = true },
  stopped = { [""] = true, ["player-pause"] = true },
  clock_out = { [""] = true, beer = true },
}

local PULSE_FRAME_MS = 100
local WORKDAY_TICK_MS = 60000
local SLEEP_TICK_MS = 3600000
local PULSE_MIN_ALPHA = 0.25
local BUNDLED_BADGE_MAX_SIZE = 23
local BUNDLED_PULSE_FRAMES = 8

local function resolveHexColor(value, fallback)
  if type(value) ~= "string" or value == "" then
    return fallback
  end
  if value:match("^#%x+$") then
    return value
  end
  return noctalia.getColor(value) or fallback
end

local function badgePulseAlpha()
  local periodMs = math.max(300, tonumber(noctalia.getConfig("badge_pulse_period_ms")) or 1200)
  local phase = (noctalia.nowMs() % periodMs) / periodMs
  local wave = 0.5 - 0.5 * math.cos(phase * 2 * math.pi)
  return PULSE_MIN_ALPHA + (1 - PULSE_MIN_ALPHA) * wave
end

local function icon(kind, color)
  local size = tonumber(noctalia.getConfig("icon_size")) or 16
  local glyph = noctalia.string.trim(noctalia.getConfig(GLYPH_SETTINGS[kind]) or "")

  if glyph ~= "" then
    return ui.glyph({ name = glyph, size = size, color = color })
  end

  local logoPath = LOGOS[kind]
  return ui.image({
    path = logoPath,
    width = size,
    height = size,
    fit = "contain",
    colorize = logoPath == LOGO_STOPPED,
  })
end

local function bundledBadgeIcon(kind, size)
  if size > BUNDLED_BADGE_MAX_SIZE then
    return nil
  end
  if noctalia.string.trim(noctalia.getConfig("main_glyph") or "") ~= "" then
    return nil
  end
  if (noctalia.getConfig("badge_position") or "bottom_right") ~= "bottom_right" then
    return nil
  end

  local glyph = noctalia.string.trim(noctalia.getConfig(GLYPH_SETTINGS[kind]) or "")
  if BUNDLED_BADGE_GLYPHS[kind] == nil or BUNDLED_BADGE_GLYPHS[kind][glyph] ~= true then
    return nil
  end

  local path = BUNDLED_BADGES[kind]
  if kind == "tracking" and noctalia.getConfig("badge_pulse_enabled") == true then
    local level = (badgePulseAlpha() - PULSE_MIN_ALPHA) / (1 - PULSE_MIN_ALPHA)
    local frame = math.floor(level * (BUNDLED_PULSE_FRAMES - 1) + 0.5)
    path = `assets/status-tracking-pulse-{frame}.png`
  end
  return ui.image({ path = path, width = size, height = size, fit = "contain" })
end

local function badgeModeIcon(kind, color)
  if noctalia.getConfig("badge_mode") ~= true then
    return nil
  end

  local size = tonumber(noctalia.getConfig("icon_size")) or 16
  local bundled = bundledBadgeIcon(kind, size)
  if bundled ~= nil then
    return bundled
  end

  local assetsDir = noctalia.string.trim(noctalia.getConfig("noctalia_assets_dir") or "")
  if assetsDir == "" then
    return nil
  end

  local opts = {
    mainGlyph = noctalia.string.trim(noctalia.getConfig("main_glyph") or ""),
    badgeGlyph = noctalia.string.trim(noctalia.getConfig(GLYPH_SETTINGS[kind]) or ""),
    position = noctalia.getConfig("badge_position") or "bottom_right",
    mainColor = resolveHexColor(noctalia.getConfig("label_color") or "on_surface", "#9AA0A6"),
    badgeColor = resolveHexColor(color, "#9AA0A6"),
    badgeBgColor = resolveHexColor("surface_container", "#1E1F27"),
    logoSvgPath = LOGO_SIMPLE_SVG,
    assetsDir = assetsDir,
    size = size,
    pulseAlpha = (kind == "tracking" and noctalia.getConfig("badge_pulse_enabled") == true) and badgePulseAlpha()
      or nil,
  }

  local resultPath = nil
  local sync = true
  badgeIcon.ensure(opts, function(iconPath)
    resultPath = iconPath
    if not sync then
      render()
    end
  end)
  sync = false

  if resultPath == nil then
    return nil
  end
  return ui.image({ path = resultPath, width = size, height = size, fit = "contain" })
end

local function clockedOut(active)
  if active then
    return false
  end
  local after = math.floor(tonumber(noctalia.getConfig("clock_out_after")) or 0)
  if after < 1 then
    return false
  end
  return (tonumber(state.closed) or 0) >= after
end

local VISIBILITY_MODES = {
  always = true,
  workdays = true,
  working_hours = true,
}

local function visibility()
  local value = noctalia.getConfig("visibility")
  return VISIBILITY_MODES[value] and value or "tracking"
end

local DEFAULT_WORKING_DAYS = "1-5"
local cachedWorkingDaysRaw = nil
local cachedWorkingDaysSet = nil

local function workingDays()
  local raw = noctalia.string.trim(noctalia.getConfig("working_days") or "")
  if raw == "" then
    raw = DEFAULT_WORKING_DAYS
  end
  if raw == cachedWorkingDaysRaw and cachedWorkingDaysSet ~= nil then
    return cachedWorkingDaysSet
  end

  local days = {}
  for part in raw:gmatch("[^,]+") do
    local first, last = part:match("^%s*(%d)%s*%-%s*(%d)%s*$")
    if first ~= nil then
      local a, b = tonumber(first), tonumber(last)
      if a ~= nil and b ~= nil and a >= 1 and a <= 7 and b >= 1 and b <= 7 then
        local from = math.min(a, b)
        local to = math.max(a, b)
        for day = from, to do
          days[day] = true
        end
      end
    else
      local day = tonumber(part:match("^%s*(%d)%s*$"))
      if day ~= nil and day >= 1 and day <= 7 then
        days[day] = true
      end
    end
  end

  if next(days) == nil then
    noctalia.log(`timewarrior: could not read working_days ("{raw}"), falling back to {DEFAULT_WORKING_DAYS}`)
    days = { [1] = true, [2] = true, [3] = true, [4] = true, [5] = true }
  end
  cachedWorkingDaysRaw = raw
  cachedWorkingDaysSet = days
  return days
end

local function isWorkday()
  local weekday = tonumber(noctalia.formatTime("%u", math.floor(noctalia.nowMs() / 1000)))
  if weekday == nil then
    noctalia.log("timewarrior: could not read the local weekday, assuming a workday")
    return true
  end
  return workingDays()[weekday] == true
end

local function withinWorkingHours()
  local startHour = math.clamp(math.floor(tonumber(noctalia.getConfig("working_hours_start")) or 6), 0, 23)
  local endHour = math.clamp(math.floor(tonumber(noctalia.getConfig("working_hours_end")) or 20), 1, 24)
  local hour = tonumber(noctalia.formatTime("%H", math.floor(noctalia.nowMs() / 1000)))
  if hour == nil then
    noctalia.log("timewarrior: could not read the local hour, assuming working hours")
    return true
  end
  if startHour == endHour then
    return true
  end
  if startHour < endHour then
    return hour >= startHour and hour < endHour
  end
  return hour >= startHour or hour < endHour
end

local function keepSlotWhileIdle()
  local mode = visibility()
  if mode == "always" then
    return true
  elseif mode == "workdays" then
    return isWorkday()
  elseif mode == "working_hours" then
    return isWorkday() and withinWorkingHours()
  end
  return false
end

local METRICS = {
  icon = { source = "none", label = "icon only", overtime = false },
  interval = { source = "interval", label = "running interval", overtime = true },
  day = { source = "day", label = "today", overtime = true },
  week = { source = "week", label = "this week", overtime = false },
  month = { source = "month", label = "this month", overtime = false },
}

local function metric(active)
  if active then
    return METRICS[noctalia.getConfig("bar_metric")] or METRICS.day
  end

  local stopped = noctalia.getConfig("bar_metric_stopped")
  if stopped == nil or stopped == "" or stopped == "same" then
    stopped = noctalia.getConfig("bar_metric")
  end
  return METRICS[stopped] or METRICS.day
end

local function metricValue(spec)
  if spec.source == "none" then
    return ""
  elseif spec.source == "interval" then
    return state.duration or ""
  elseif spec.source == "day" then
    return state.today or ""
  elseif spec.source == "week" then
    return summary.week or ""
  end
  return summary.month or ""
end

local function tooltipRows(active, clockOut)
  local rows = {
    { key = "Timewarrior", value = active and "tracking" or (clockOut and "clocked out" or "not tracking") },
  }

  if active then
    if (state.since or "") ~= "" then
      table.insert(rows, { key = "Started", value = state.since })
    end
    table.insert(rows, {
      key = "Interval",
      value = duration.format(state.duration, formats.get("panel_time_format")),
    })
  end

  if (state.today or "") ~= "" then
    table.insert(rows, { key = "Today", value = duration.format(state.today, formats.get("panel_time_format")) })
  end
  local closed = tonumber(state.closed) or 0
  if closed > 0 then
    table.insert(rows, { key = "Intervals", value = tostring(closed) })
  end
  if (summary.week or "") ~= "" then
    table.insert(rows, { key = "Week", value = duration.format(summary.week, formats.get("week_time_format")) })
  end
  if (summary.month or "") ~= "" then
    table.insert(rows, { key = "Month", value = duration.format(summary.month, formats.get("month_time_format")) })
  end

  return rows
end

render = function()
  local active = state.active == true
  local clockOut = clockedOut(active)
  local container = barWidget.isVertical() and ui.column or ui.row

  if not active and previewKind == nil and not keepSlotWhileIdle() then
    barWidget.setVisible(false)
    return
  end

  local spec = metric(active)
  local value = metricValue(spec)
  if spec.source == "interval" and not active then
    value = ""
  end

  local color = (spec.overtime and value ~= "") and overtime.color(value)
    or (noctalia.getConfig("label_color") or "on_surface")

  local kind = previewKind or (active and "tracking" or (clockOut and "clock_out" or "stopped"))
  local children = { badgeModeIcon(kind, color) or icon(kind, color) }
  if value ~= "" then
    table.insert(children, ui.label({ text = duration.format(value, formats.get("bar_time_format")), color = color }))
  end

  barWidget.setVisible(true)
  barWidget.render(container({ gap = 5, align = "center" }, children))
  barWidget.setTooltip(tooltipRows(active, clockOut))
end

local function isPulsing()
  return (previewKind == "tracking" or state.active == true)
    and noctalia.getConfig("badge_mode") == true
    and noctalia.getConfig("badge_pulse_enabled") == true
end

local function needsScheduleCheck()
  local mode = visibility()
  return mode == "workdays" or mode == "working_hours"
end

local function syncTickRate()
  if isPulsing() then
    noctalia.setUpdateInterval(PULSE_FRAME_MS)
  elseif needsScheduleCheck() then
    noctalia.setUpdateInterval(WORKDAY_TICK_MS)
  else
    noctalia.setUpdateInterval(SLEEP_TICK_MS)
  end
end

noctalia.state.watch("tw_snapshot", function(snap)
  if type(snap) ~= "table" then
    return
  end
  if type(snap.status) == "table" then
    state = snap.status
  end
  if type(snap.summary) == "table" then
    summary = snap.summary
  end
  syncTickRate()
  render()
end)

function onConfigChanged()
  cachedWorkingDaysRaw = nil
  cachedWorkingDaysSet = nil
  maybePruneBadgeCache()
  syncTickRate()
  render()
end

local PREVIEW_KINDS = {
  ["preview-tracking"] = "tracking",
  ["preview-stopped"] = "stopped",
  ["preview-clock-out"] = "clock_out",
}

function onIpc(event)
  if event == "preview-clear" then
    previewKind = nil
  elseif PREVIEW_KINDS[event] ~= nil then
    previewKind = PREVIEW_KINDS[event]
  else
    return
  end
  syncTickRate()
  render()
end

render()
syncTickRate()

function update()
  syncTickRate()
  if isPulsing() or needsScheduleCheck() then
    render()
  end
end
