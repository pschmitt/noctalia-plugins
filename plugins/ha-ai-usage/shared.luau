--!nonstrict

local M = {}

local INVALID_STATES = { unknown = true, unavailable = true, none = true, [""] = true }

function M.trim(value)
  return noctalia.string.trim(tostring(value or ""))
end

function M.config(key, fallback)
  local value = noctalia.getConfig(key)
  if value == nil or value == "" then return fallback end
  return value
end

function M.number(value)
  local result = tonumber(value)
  return result and math.max(0, math.min(100, result)) or nil
end

function M.validState(value)
  return value ~= nil and not INVALID_STATES[M.trim(value):lower()]
end

function M.displayPercent(used, remaining)
  if used == nil then return "—" end
  local value = remaining and (100 - used) or used
  return string.format("%d%%", math.floor(value + 0.5))
end

function M.colorFor(used)
  if used == nil then return "on_surface_variant" end
  local critical = tonumber(M.config("critical_threshold", 90)) or 90
  local warning = tonumber(M.config("warning_threshold", 75)) or 75
  if used >= critical then return M.config("critical_color", "error") end
  if used >= warning then return M.config("warning_color", "tertiary") end
  return M.config("normal_color", "primary")
end

local function contains(value, fragment)
  return value:lower():find(fragment:lower(), 1, true) ~= nil
end

local TINTABLE_SVGS = {
  claude = '<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path fill="__FILL__" fill-rule="evenodd" clip-rule="evenodd" d="M20.998 10.949H24v3.102h-3v3.028h-1.487V20H18v-2.921h-1.487V20H15v-2.921H9V20H7.488v-2.921H6V20H4.487v-2.921H3V14.05H0V10.95h3V5h17.998v5.949zM6 10.949h1.488V8.102H6v2.847zm10.51 0H18V8.102h-1.49v2.847z"/></svg>',
  antigravity = '<svg role="img" viewBox="13 18 85 78" xmlns="http://www.w3.org/2000/svg"><path fill="__FILL__" d="M89.6992 93.695C94.3659 97.195 101.366 94.8617 94.9492 88.445C75.6992 69.7783 79.7825 18.445 55.8659 18.445C31.9492 18.445 36.0325 69.7783 16.7825 88.445C9.78251 95.445 17.3658 97.195 22.0325 93.695C40.1159 81.445 38.9492 59.8617 55.8659 59.8617C72.7825 59.8617 71.6159 81.445 89.6992 93.695Z"/></svg>',
}

local tintedSvgCache = {}
local tintedSvgFailed = {}

function M.normalizeHex(value)
  local raw = M.trim(value)
  if raw == "" then return nil end
  local hex6 = raw:match("^#?(%x%x%x%x%x%x)$")
  if hex6 then return "#" .. hex6:lower() end
  local hex3 = raw:match("^#?(%x%x%x)$")
  if hex3 then
    local r, g, b = hex3:sub(1, 1), hex3:sub(2, 2), hex3:sub(3, 3)
    return ("#" .. r .. r .. g .. g .. b .. b):lower()
  end
  return nil
end

function M.cardIconColor(card)
  local colors = noctalia.getConfig("card_icon_colors")
  if type(colors) ~= "table" then return nil end
  local haystack = ((card.label or "") .. " " .. (card.id or "")):lower()
  local bestKey, bestColor = nil, nil
  for key, value in pairs(colors) do
    local fragment = M.trim(key):lower()
    local color = type(value) == "string" and M.trim(value) or ""
    if fragment ~= "" and color ~= "" and haystack:find(fragment, 1, true) then
      if bestKey == nil or #fragment > #bestKey or (#fragment == #bestKey and fragment < bestKey) then
        bestKey = fragment
        bestColor = color
      end
    end
  end
  return bestColor
end

local function tintedSvgPath(kind, hex)
  local template = TINTABLE_SVGS[kind]
  if not template then return nil end
  local key = kind .. ":" .. hex
  local cached = tintedSvgCache[key]
  if cached ~= nil then return cached end
  if tintedSvgFailed[key] then return nil end
  local dataDir = noctalia.pluginDataDir()
  if not dataDir or dataDir == "" then return nil end
  local path = dataDir .. "/icon-" .. kind .. "-" .. hex:sub(2) .. ".svg"
  local svg = template:gsub("__FILL__", hex, 1)
  if not noctalia.writeFile(path, svg) then
    tintedSvgFailed[key] = true
    return nil
  end
  tintedSvgCache[key] = path
  return path
end

function M.providerIcon(card, size, fallbackColor)
  local custom = M.cardIconColor(card)
  local hex = custom and M.normalizeHex(custom) or nil
  if card.image then
    local path = (hex and tintedSvgPath(card.integration, hex)) or card.image
    return ui.image({ path = path, width = size, height = size, fit = "contain" })
  end
  return ui.glyph({ name = card.glyph, size = size, color = hex or custom or fallbackColor })
end

local PROVIDERS = {
  claude = { label = "Claude", image = "assets/claude-code.svg", order = 1 },
  codex = { label = "Codex", glyph = "brand-openai", order = 2 },
  copilot = { label = "GitHub Copilot", glyph = "brand-github-copilot", order = 3 },
  antigravity = { label = "Google Antigravity", image = "assets/antigravity.svg", order = 4 },
}

local function cardDetails(item)
  local integration = M.trim(item.integration)
  local provider = PROVIDERS[integration] or { label = integration, glyph = "chart-donut-3", order = 99 }
  local source = M.trim(item.name)
  local label = provider.label
  if integration == "claude" then
    local account = source:match("%((.-)%)") or ""
    account = account:gsub("^Philipp%s*%-%s*", "")
    account = account:gsub("^Philipp Schmitt%s*", "")
    if account ~= "" then label ..= " · " .. account end
  end
  return integration .. ":" .. label, label, provider.glyph, provider.image, provider.order
end

local function antigravityBucket(entity, source)
  if contains(source, "3p models") or entity:find("_3p_models_", 1, true) then
    return "3P", 1
  end
  if contains(source, "argon") or entity:find("_argon_", 1, true) then
    return "Argon", 2
  end
  if contains(source, "gemini") or entity:find("_gemini_", 1, true) then
    return "Gemini", 0
  end
  local custom = source:match("%)%s+(.-)%s+Session Usage$") or source:match("%)%s+(.-)%s+Weekly Usage$")
  if custom ~= nil and custom ~= "" then
    custom = custom:gsub("%s+[Mm]odels$", "")
    return custom, 3
  end
  return nil, 0
end

local function metricDetails(item)
  local entity = M.trim(item.entity_id)
  local source = M.trim(item.name)
  local window = "other"
  local label = "Usage"
  if entity:find("_session_usage$", 1, false) or entity:find("_5h_used$", 1, false) then
    window = "short"
    label = entity:find("_5h_used$", 1, false) and "5h" or "Session"
  -- Each integration spells its weekly entity differently: Claude uses
  -- _week_usage, Codex _weekly_used, Antigravity _weekly_usage. Missing one here
  -- silently demotes it to the "other" bucket, where the weekly bar mode can
  -- no longer find it.
  elseif entity:find("_week_usage$", 1, false) or entity:find("_weekly_used$", 1, false) or entity:find("_weekly_usage$", 1, false) then
    window = "weekly"
    label = "Weekly"
  elseif contains(source, "premium") then
    label = "Premium"
  elseif contains(source, "completion") then
    label = "Completions"
  elseif contains(source, "chat") then
    label = "Chat"
  end
  -- Antigravity exposes multiple model quota buckets on the same account card
  -- (Gemini, 3P models, Gemini 4 Argon); prefix each bucket's window label and
  -- rank non-primary buckets after Gemini so the bar widget always renders the
  -- main Gemini session/weekly quota while pairing Gemini and 3P cleanly in the
  -- two-column panel before standalone weekly-only buckets (Argon).
  local tier = 0
  if M.trim(item.integration) == "antigravity" then
    local bucket, bucketTier = antigravityBucket(entity, source)
    tier = bucketTier
    if bucket ~= nil then
      label = bucket .. " " .. label
    end
  end
  return window, label, tier
end

local function metricOrder(metric)
  local penalty = (metric.tier or 0) * 10
  if metric.window == "short" then return 1 + penalty end
  if metric.window == "weekly" then return 2 + penalty end
  if metric.label == "Premium" then return 3 + penalty end
  if metric.label == "Chat" then return 4 + penalty end
  if metric.label == "Completions" then return 5 + penalty end
  return 99 + penalty
end

function M.metricReset(item)
  for _, key in ipairs({ "reset_time", "resets_at", "quota_reset_date_utc" }) do
    local value = M.trim(item[key])
    if M.validState(value) then return value end
  end
  if item.entity_id:find("_weekly_used$", 1, false) then return M.trim(item.secondary_reset_time) end
  if item.entity_id:find("_5h_used$", 1, false) then return M.trim(item.primary_reset_time) end
  return M.trim(item.primary_reset_time)
end

function M.cards(items)
  local byId = {}
  for _, item in ipairs(items) do
    local entity = M.trim(item.entity_id)
    local used = M.number(item.state)
    if entity ~= "" and used ~= nil then
      local id, label, glyph, image, order = cardDetails(item)
      local card = byId[id]
      if not card then
        card = { id = id, integration = M.trim(item.integration), label = label, glyph = glyph, image = image, order = order, metrics = {} }
        byId[id] = card
      end
      -- Codex-only: manually redeemable rate-limit resets ("banked resets")
      -- that accrue over time and expire; every codex_usage_* entity carries
      -- these as flattened attributes, so any matched item can supply them.
      local bankedAvailable = tonumber(item.reset_credits_available)
      if bankedAvailable ~= nil then
        card.bankedAvailable = bankedAvailable
        local bankedExpiry = M.trim(item.reset_credits_next_expiry)
        if M.validState(bankedExpiry) then card.bankedExpiry = bankedExpiry end
      end
      local window, metricLabel, tier = metricDetails(item)
      local reset = M.metricReset(item)
      -- Category quotas with no fixed session/weekly cadence (Copilot's
      -- chat/completions/premium) still carry their own reset target
      -- (quota_reset_date_utc); approximate their window as a month so one
      -- of them can still get a countdown ring instead of none at all.
      if window == "other" and M.validState(reset) then window = "monthly" end
      local pace = tonumber(item.pace)
      card.metrics[#card.metrics + 1] = {
        entity = entity,
        label = metricLabel,
        window = window,
        tier = tier,
        secondary = tier > 0,
        used = used,
        reset = reset,
        -- Percentage points versus a flat linear schedule to the next reset
        -- (used% - elapsed%): positive means burning faster than budget (quota
        -- risks running out early), negative means under budget. Home Assistant
        -- only publishes this for weekly/category metrics so far, never
        -- session/5h ones.
        pace = pace,
        available = true,
      }
    end
  end
  local cards = {}
  for _, card in pairs(byId) do
    table.sort(card.metrics, function(a, b)
      if metricOrder(a) == metricOrder(b) then return a.label < b.label end
      return metricOrder(a) < metricOrder(b)
    end)
    card.primary = card.metrics[1]
    cards[#cards + 1] = card
  end
  table.sort(cards, function(a, b)
    if a.order == b.order then return a.label < b.label end
    return a.order < b.order
  end)
  return cards
end

function M.select(cards, limit)
  local selected = {}
  for _, card in ipairs(cards) do
    selected[#selected + 1] = card
    if #selected >= limit then break end
  end
  return selected
end

-- Ordered by the filter itself, not by provider/label: "Codex, Pro" means
-- Codex first, then Claude Pro, whatever cardDetails' own ordering would
-- otherwise have put first. Walking terms in the outer loop and cards in the
-- inner one puts each card right after the first term that matched it, while
-- cards sharing a term keep their original relative order among themselves.
function M.filterCards(cards, filter)
  local terms = {}
  for term in tostring(filter or ""):gmatch("[^,]+") do
    term = M.trim(term):lower()
    if term ~= "" then terms[#terms + 1] = term end
  end
  if #terms == 0 then return cards end
  local filtered = {}
  local seen = {}
  for _, term in ipairs(terms) do
    for _, card in ipairs(cards) do
      if not seen[card.id] then
        local value = (card.label .. " " .. card.id):lower()
        if value:find(term, 1, true) then
          filtered[#filtered + 1] = card
          seen[card.id] = true
        end
      end
    end
  end
  return filtered
end

-- The metrics worth a dedicated countdown/tooltip line: any fixed-length
-- session/weekly window (including all of Antigravity's model quota buckets:
-- Gemini, 3P, and Argon), never a provider's non-windowed per-category counters
-- (Copilot chat/completions/premium), which don't map to a single fixed-length
-- window.
function M.isHeadline(metric)
  return metric.window == "short" or metric.window == "weekly"
end

-- Row count panel.luau's card() would render for this card, used only to
-- pick a panel_size "Auto" bucket -- mirrors its headline/rest split and the
-- promoted-primary fallback for windowless providers (Copilot) exactly, so
-- the estimate matches what actually renders instead of drifting from it.
function M.panelRowCount(card, allMetrics)
  local headline, rest = 0, 0
  for _, metric in ipairs(card.metrics) do
    if M.isHeadline(metric) then
      headline += 1
    else
      rest += 1
    end
  end
  if headline == 0 and card.primary ~= nil and card.primary.reset ~= "" then
    headline = 1
    rest = math.max(0, rest - 1)
  end
  if headline == 0 and not (allMetrics and rest > 0) then return 0 end
  return headline + (allMetrics and rest or 0)
end

function M.metricWindow(card)
  return card.primary and card.primary.window or "other"
end

function M.metricForWindow(card, window)
  if window == "all" then return card.primary end
  for _, metric in ipairs(card.metrics or {}) do
    if metric.window == window then return metric end
  end
  -- Providers such as Copilot expose quota categories rather than paired
  -- time windows. Keep their representative quota visible in either view.
  return card.primary
end

-- Pick the metric whose HA pace sensor represents `card` in pace bar mode:
-- prefer the requested window if it publishes a pace sensor, then fall back
-- to weekly pace, then any metric on the card with a pace sensor, and finally
-- the regular window metric so the card still renders with "—".
function M.paceMetricForWindow(card, window)
  local metrics = card.metrics or {}
  if window == "short" or window == "weekly" then
    for _, metric in ipairs(metrics) do
      if metric.window == window and metric.pace ~= nil then return metric end
    end
  end
  for _, metric in ipairs(metrics) do
    if metric.window == "weekly" and metric.pace ~= nil then return metric end
  end
  for _, metric in ipairs(metrics) do
    if metric.pace ~= nil then return metric end
  end
  return M.metricForWindow(card, window == "both" and "weekly" or window)
end

function M.selectWindow(cards, window, limit)
  local selected = {}
  for _, card in ipairs(cards) do
    if M.metricForWindow(card, window) then
      selected[#selected + 1] = card
      if #selected >= limit then break end
    end
  end
  return selected
end

-- Pure civil-calendar epoch calculation (Howard Hinnant's algorithm): avoids
-- os.time() / local-TZ / DST ambiguities completely when converting UTC or
-- fixed-offset ISO-8601 timestamps to Unix epoch seconds.
local function daysFromCivil(year, month, day)
  if month <= 2 then year -= 1 end
  local era = math.floor(year / 400)
  local yoe = year - era * 400
  local doy = math.floor((153 * (month + (month > 2 and -3 or 9)) + 2) / 5) + day - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

local function timestamp(value)
  if type(value) ~= "string" then return nil end
  local year, month, day, hour, minute, second, zone = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
  if not year then return nil end
  local y, mo, d = tonumber(year), tonumber(month), tonumber(day)
  local h, mi, s = tonumber(hour), tonumber(minute), tonumber(second)
  if not y or not mo or not d or not h or not mi or not s then return nil end
  -- Strip optional fractional seconds (e.g. ".123456+00:00" or ".000Z").
  local tz = (zone or ""):gsub("^%.%d+", "")
  if tz == "Z" or tz == "z" then
    return daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s
  end
  local sign, zoneHour, zoneMinute = tz:match("^([+-])(%d%d):?(%d%d)$")
  if sign then
    local offset = (tonumber(zoneHour) * 3600) + (tonumber(zoneMinute) * 60)
    if sign == "-" then offset = -offset end
    return daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - offset
  end
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s })
end

M.timestamp = timestamp

local function roundInt(value)
  return value >= 0 and math.floor(value + 0.5) or math.ceil(value - 0.5)
end

-- Signed percentage points vs linear schedule ("-23%", "+11%", "0%"), or "—"
-- when unavailable. Avoids "+0%" / "-0%".
function M.pacePercentText(pace)
  if pace == nil then return "—" end
  local rounded = roundInt(pace)
  if rounded == 0 then return "0%" end
  return string.format("%+d%%", rounded)
end

-- Positive pace = burning quota faster than a flat linear schedule to reset
-- (risks running out early); negative = under budget. Thresholds are
-- deliberately looser than the usage color ones: pace is inherently noisy
-- (a single heavy session skews it) and is a secondary signal in the panel.
function M.paceGlyph(pace)
  if pace == nil then return nil end
  if pace > 5 then return "trending-up" end
  if pace < -5 then return "trending-down" end
  return "equal"
end

function M.paceColor(pace)
  if pace == nil then return "on_surface_variant" end
  if pace > 5 then return M.config("critical_color", "error") end
  return "on_surface_variant"
end

-- Primary bar color when pace itself is the displayed metric: calm normal
-- color while under budget or within the ±5% on-track band, warning above
-- +5%, critical at +10% and up.
function M.barPaceColor(pace)
  if pace == nil then return "on_surface_variant" end
  if pace >= 10 then return M.config("critical_color", "error") end
  if pace > 5 then return M.config("warning_color", "tertiary") end
  return M.config("normal_color", "primary")
end

function M.paceText(pace)
  if pace == nil then return "" end
  return M.pacePercentText(pace)
end

function M.paceTooltip(pace)
  if pace == nil then return nil end
  local formatted = M.pacePercentText(pace)
  if pace > 5 then
    return string.format("Pace %s vs linear schedule — burning faster than budget", formatted)
  end
  if pace < -5 then
    return string.format("Pace %s vs linear schedule — under budget", formatted)
  end
  return string.format("Pace %s vs linear schedule — on track", formatted)
end

-- Codex-only: manually redeemable rate-limit resets ("banked resets") granted
-- over time, each expiring roughly a month after being granted. `available`
-- is the count still redeemable; `expiry` (when known) is the soonest of
-- those expirations, so a lingering unused reset doesn't quietly vanish.
function M.bankedResetsText(available, expiry)
  if available == nil or available <= 0 then return nil end
  local label = available == 1 and "1 banked reset" or (available .. " banked resets")
  if M.validState(expiry) then label ..= " · expires " .. M.resetText(expiry) end
  return label
end

-- Home Assistant gives us only the reset target, never when the current
-- window started, so there's no way to compute an exact elapsed/remaining
-- fraction. Short/weekly are the fixed cadences every supported
-- integration's session/weekly windows actually run on (5h and 7d);
-- "monthly" is a rough 30-day stand-in for category quotas (Copilot) whose
-- true window length varies with the calendar.
local WINDOW_SECONDS = { short = 5 * 3600, weekly = 7 * 86400, monthly = 30 * 86400 }

function M.windowSeconds(window)
  return WINDOW_SECONDS[window]
end

function M.remainingSeconds(value)
  if not M.validState(value) then return nil end
  local epoch = timestamp(value)
  if not epoch then return nil end
  return os.difftime(epoch, os.time())
end

-- `omitIn` drops the leading "in " from the relative-countdown branch --
-- for the bar, which already prefixes the text with a ↻ glyph ("↻ in 6d
-- 21h" reads worse than "↻ 6d 21h"). The panel's "Reset in 3h 20m" line
-- wants the word, so it's opt-in, not the default.
function M.resetText(value, omitIn)
  if not M.validState(value) then return "—" end
  local epoch = timestamp(value)
  if not epoch then return value end
  local format = M.config("reset_time_format", "relative")
  if format == "local_short" then return noctalia.formatTime("%a %H:%M", epoch) end
  if format == "local_long" then return noctalia.formatTime("%a, %d %b %Y %H:%M", epoch) end
  if format == "iso" then return noctalia.formatTime("%Y-%m-%d %H:%M", epoch) end
  local seconds = math.floor(os.difftime(epoch, os.time()))
  if seconds <= 0 then return "now" end
  local days = math.floor(seconds / 86400)
  local hours = math.floor((seconds % 86400) / 3600)
  local minutes = math.floor((seconds % 3600) / 60)
  local prefix = omitIn and "" or "in "
  if days > 0 then return string.format("%s%dd %dh", prefix, days, hours) end
  if hours > 0 then return string.format("%s%dh %dm", prefix, hours, minutes) end
  return string.format("%s%dm", prefix, math.max(1, minutes))
end

-- The absolute end time, short form (weekday + time) -- tacked onto the
-- relative "Reset in 3h 20m" line with a " · " separator so the fixed
-- timestamp behind the countdown is visible without any hover.
function M.resetAbsoluteText(value)
  if not M.validState(value) then return "—" end
  local epoch = timestamp(value)
  if not epoch then return value end
  return noctalia.formatTime("%a %H:%M", epoch)
end

function M.resetFullText(value)
  if not M.validState(value) then return nil end
  local epoch = timestamp(value)
  if not epoch then return value end
  return noctalia.formatTime("%a, %d %b %Y %H:%M", epoch)
end

-- The remaining-time fraction of a metric's window, and whether it has one at
-- all (Copilot's category quotas don't).
function M.ringFraction(metric)
  local remaining = M.remainingSeconds(metric.reset)
  local windowSeconds = M.windowSeconds(metric.window)
  if remaining == nil or windowSeconds == nil or windowSeconds <= 0 then
    return 0, false
  end
  return math.clamp(remaining / windowSeconds, 0, 1), true
end

-- The ring warms up as its window runs out (orange on the last quarter, red on
-- the last tenth) regardless of how much of the quota is actually spent;
-- windowless metrics get the muted role.
local CRITICAL_REMAINING = 0.10
local WARNING_REMAINING = 0.25

function M.ringColor(fraction, hasWindow)
  if not hasWindow then
    return "on_surface_variant"
  end
  if fraction <= CRITICAL_REMAINING then
    return M.config("panel_ring_critical_color", "error")
  end
  if fraction <= WARNING_REMAINING then
    return M.config("panel_ring_warning_color", "#F5A97F")
  end
  return M.config("panel_ring_normal_color", "primary")
end

function M.ringTooltip(metric)
  local fraction, hasWindow = M.ringFraction(metric)
  local parts = {}
  if hasWindow then
    parts[#parts + 1] = string.format("%d%% of window remaining", math.floor(fraction * 100 + 0.5))
  end
  local full = M.resetFullText(metric.reset)
  if full ~= nil then
    parts[#parts + 1] = "Resets " .. full
  end
  return #parts > 0 and table.concat(parts, "\n") or nil
end

return M
