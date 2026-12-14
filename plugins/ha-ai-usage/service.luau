--!nonstrict
-- Inspect just the supported Home Assistant integration domains, then ask HA
-- for the active quota metrics belonging to loaded instances. This avoids both
-- a user-maintained source list and decoding HA's complete state/config registry.

local shared = require("./shared.luau")
local inFlight = false
local generation = 0

local SUPPORTED_INTEGRATIONS = {
  { domain = "hass_claude_usage", id = "claude", prefix = "sensor.claude_usage_" },
  { domain = "openai_usage_monitor", id = "codex", prefix = "sensor.codex_usage_" },
  { domain = "github_copilot_usage", id = "copilot", prefix = "sensor.github_copilot_" },
  { domain = "google_antigravity_usage", id = "antigravity", prefix = "sensor.google_antigravity_" },
}

local function intervalMs()
  local seconds = tonumber(shared.config("refresh_interval", 60)) or 60
  return math.max(10, math.min(3600, seconds)) * 1000
end

-- Secrets are read from disk through a short per-path cache. Every request
-- used to re-read the server and token files, and a synchronous readFile on a
-- busy disk (seen on a loaded laptop) stalled the callback past Noctalia's CPU
-- budget. They only change when sops-nix rotates them, so a minute is plenty;
-- failures are never cached.
local SECRET_TTL_MS = 60000
local secretCache = {}

local function readSecret(setting)
  local path = shared.trim(noctalia.getConfig(setting))
  if path == "" then return nil, "not configured" end
  local cached = secretCache[path]
  local now = noctalia.nowMs()
  if cached ~= nil and now - cached.at < SECRET_TTL_MS then
    return cached.value
  end
  local content, err = noctalia.readFile(path)
  local value = content and shared.trim(content) or ""
  if value == "" then
    secretCache[path] = nil
    return nil, err or "empty or unreadable"
  end
  secretCache[path] = { value = value, at = now }
  return value
end

local function publishError(message)
  noctalia.state.set("ha_ai_usage.error", message)
  noctalia.state.set("ha_ai_usage.refreshing", false)
end

-- Broken integration instances. HA's REST API cannot list Repairs issues or
-- in-progress (re-auth) flows (both are websocket-only), so this works from
-- what REST and templates do show:
--   * an entry that is not `loaded` (setup error/retry, with HA's reason);
--   * an entry that is `loaded` but none of its entities has a value. This is what
--     a runtime ConfigEntryAuthFailed looks like: HA keeps the entry loaded,
--     opens a re-auth repair and every sensor goes unavailable. The metrics
--     template drops unavailable sensors, so before this the account simply
--     vanished from the bar.
-- The no-data case gets a grace period, so an HA restart or a single failed
-- poll does not flash a warning. Some integrations (Antigravity) only refresh
-- every few minutes and stay unavailable for ~5 minutes after HA restarts.
local NO_DATA_GRACE_MS = 600000
local TRANSIENT_STATES = { setup_in_progress = true, unload_in_progress = true }
local STATE_TEXT = {
  setup_error = "Setup failed",
  setup_retry = "Setup failed, retrying",
  migration_error = "Migration failed",
  failed_unload = "Unload failed",
  not_loaded = "Not loaded",
}
local noDataSince = {}

local function setupDetail(entry)
  local text = STATE_TEXT[entry.state] or ("State: " .. tostring(entry.state))
  if type(entry.reason) == "string" and entry.reason ~= "" then
    text ..= ": " .. entry.reason
  end
  return text
end

-- `liveEntries` (entry ids with at least one entity that has a value) is nil
-- when the metrics request itself failed: report the setup problems that are
-- known, but do not call every entry data-less.
local function computeProblems(entries, liveEntries)
  local withData = {}
  for _, entryId in ipairs(liveEntries or {}) do withData[entryId] = true end
  local now = noctalia.nowMs()
  local seen = {}
  local problems = {}
  for _, entry in ipairs(entries) do
    local problem = nil
    if entry.state ~= "loaded" then
      if not TRANSIENT_STATES[entry.state] then
        problem = { kind = "setup", detail = setupDetail(entry) }
      end
    elseif liveEntries ~= nil and not withData[entry.entry_id] then
      seen[entry.entry_id] = noDataSince[entry.entry_id] or now
      local darkMs = now - seen[entry.entry_id]
      if darkMs >= NO_DATA_GRACE_MS then
        -- No way to tell a failing update from a pending re-auth over REST,
        -- so do not claim either: the integration page shows both.
        problem = { kind = "no_data", detail = string.format("All sensors unavailable for %d min (updates failing, or re-authentication needed)", darkMs // 60000) }
      end
    end
    if problem ~= nil then
      problem.entry_id = entry.entry_id
      problem.title = entry.title
      problem.domain = entry.domain
      problem.integration = entry.integration
      problems[#problems + 1] = problem
    end
  end
  if liveEntries ~= nil then noDataSince = seen end
  return problems
end

-- The runtime only takes a command *line*, so a dynamic argument has to be
-- shell-quoted by hand: wrap in single quotes and escape embedded ones.
local function shq(value)
  local quoted = tostring(value or ""):gsub("'", "'\\''")
  return "'" .. quoted .. "'"
end

-- Opens the configured Home Assistant sub-path in the desktop's default
-- browser. gio, not xdg-open: with XDG_CURRENT_DESKTOP=KDE (set for Qt
-- theming under niri) but no KDE session, xdg-open takes the kfmclient path
-- and no-ops with exit 0; gio resolves the x-scheme-handler/http default
-- directly. Ported from this repo's syncthing plugin, which solved the same
-- problem for its own "open web GUI" button.
local function openDashboard(pathOverride)
  local server, serverErr = readSecret("server_file")
  if not server then
    noctalia.state.set("ha_ai_usage.error", "Home Assistant " .. (serverErr or "credentials are unavailable"))
    return
  end
  local path = shared.trim(pathOverride or noctalia.getConfig("panel_dashboard_path"))
  if path == "" then path = "/" end
  if path:sub(1, 1) ~= "/" then path = "/" .. path end
  local url = shq(server:gsub("/+$", "") .. path)
  noctalia.runAsync("gio open " .. url .. " || xdg-open " .. url, function(result)
    if result.exitCode ~= 0 then
      noctalia.log("ha-ai-usage: open dashboard failed: " .. shared.trim(result.stderr))
    end
  end, 10000)
end

local function discoveryTemplate(monitors)
  local encoded = noctalia.json.encode(monitors)
  local template = [[
{%- set monitors = __MONITORS__ -%}
{%- set ns = namespace(items=[]) -%}
{%- for item in states.sensor -%}
  {%- set id = item.entity_id -%}
  {%- for monitor in monitors -%}
    {%- set claude = monitor.id == 'claude' and (id.endswith('_session_usage') or id.endswith('_week_usage')) -%}
    {%- set codex = monitor.id == 'codex' and (id.endswith('_5h_used') or id.endswith('_weekly_used')) -%}
    {%- set copilot = monitor.id == 'copilot' and id.endswith('_used') -%}
    {%- set antigravity = monitor.id == 'antigravity' and id.endswith('_usage') and not id.endswith('_usage_pace') -%}
    {%- if id.startswith(monitor.prefix) and (claude or codex or copilot or antigravity) and item.state | float(-1) >= 0 -%}
      {%- set attrs = item.attributes -%}
      {%- set reset_id = id | replace('_session_usage', '_session_reset_time') | replace('_week_usage', '_weekly_reset_time') | replace('_weekly_usage', '_weekly_reset_time') -%}
      {%- set reset = states[reset_id] if reset_id != id else none -%}
      {%- set pace_a = id ~ '_pace' -%}
      {%- set pace_b = (id[:-5] ~ '_usage_pace') if id.endswith('_used') else '' -%}
      {%- set pace_val = states(pace_a) -%}
      {%- if pace_val in ['unknown', 'unavailable', none] and pace_b != '' -%}
        {%- set pace_val = states(pace_b) -%}
      {%- endif -%}
      {%- set banked_ns = namespace(expiry='') -%}
      {%- for credit in (attrs.get('reset_credits') or []) -%}
        {%- set expires_at = credit.get('expires_at') if credit is mapping else none -%}
        {%- if (credit.get('status') if credit is mapping else none) == 'available' and expires_at and (banked_ns.expiry == '' or expires_at < banked_ns.expiry) -%}
          {%- set banked_ns.expiry = expires_at -%}
        {%- endif -%}
      {%- endfor -%}
      {%- set ns.items = ns.items + [{"integration": monitor.id, "entity_id": id, "state": item.state, "name": item.name, "icon": (attrs.get('icon') or ''), "reset_time": reset.state if monitor.id == 'claude' and reset is not none else (attrs.get('reset_time') or (reset.state if reset is not none else '')), "resets_at": (attrs.get('resets_at') or ''), "quota_reset_date_utc": (attrs.get('quota_reset_date_utc') or ''), "primary_reset_time": (attrs.get('primary_reset_time') or ''), "secondary_reset_time": (attrs.get('secondary_reset_time') or ''), "pace": pace_val if pace_val not in ['unknown', 'unavailable', none] else '', "reset_credits_available": (attrs.get('reset_credits_available') or ''), "reset_credits_next_expiry": banked_ns.expiry}] -%}
    {%- endif -%}
  {%- endfor -%}
{%- endfor -%}
{#- Config entries with at least one entity holding a value. A loaded entry
    missing here has gone dark (typically an auth failure). Checked per
    integration rather than per metric: some metrics come from elsewhere
    (Codex quotas are published over MQTT). Error counters do not count:
    hass_claude_usage keeps `*_api_error` at 1 while every other sensor of a
    re-auth-pending entry is unavailable. -#}
{%- set live = namespace(ids=[]) -%}
{%- for monitor in monitors -%}
  {%- for entity in integration_entities(monitor.domain) -%}
    {%- if has_value(entity) and not entity is search('_errors?$') -%}
      {%- set entry_id = config_entry_id(entity) -%}
      {%- if entry_id and entry_id not in live.ids -%}
        {%- set live.ids = live.ids + [entry_id] -%}
      {%- endif -%}
    {%- endif -%}
  {%- endfor -%}
{%- endfor -%}
{{- {"items": ns.items, "live_entries": live.ids} | tojson -}}
]]
  return template:gsub("__MONITORS__", encoded)
end

local function requestMetrics(server, token, requestGeneration, monitors, failures, entries)
  if #monitors == 0 then
    inFlight = false
    noctalia.state.set("ha_ai_usage.problems", computeProblems(entries, nil))
    noctalia.state.set("ha_ai_usage.items", {})
    publishError(#failures > 0 and ("Integration discovery failed: " .. table.concat(failures, ", ")) or "No supported, enabled AI usage integrations were found")
    return
  end
  local started = noctalia.http({
    url = server .. "/api/template",
    method = "POST",
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
    body = noctalia.json.encode({ template = discoveryTemplate(monitors) }),
    allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
  }, function(response)
    if requestGeneration ~= generation then return end
    inFlight = false
    noctalia.state.set("ha_ai_usage.refreshing", false)
    if not response.ok or response.status ~= 200 then
      noctalia.state.set("ha_ai_usage.problems", computeProblems(entries, nil))
      publishError("Home Assistant usage discovery failed (HTTP " .. tostring(response.status) .. ")")
      return
    end
    local decoded = noctalia.json.decode(response.body or "")
    local items = type(decoded) == "table" and decoded.items or nil
    if type(items) ~= "table" then
      noctalia.state.set("ha_ai_usage.problems", computeProblems(entries, nil))
      publishError("Home Assistant returned invalid usage data")
      return
    end
    local liveEntries = type(decoded.live_entries) == "table" and decoded.live_entries or {}
    noctalia.state.set("ha_ai_usage.problems", computeProblems(entries, liveEntries))
    noctalia.state.set("ha_ai_usage.items", items)
    noctalia.state.set("ha_ai_usage.error", #failures > 0 and ("Integration lookup issue: " .. table.concat(failures, ", ")) or "")
    noctalia.state.set("ha_ai_usage.refreshed_at", os.time())
  end)
  if not started then
    inFlight = false
    publishError("Could not start Home Assistant usage discovery")
  end
end

local function discoverIntegrations(server, token, requestGeneration)
  local pending = #SUPPORTED_INTEGRATIONS
  local monitors = {}
  local failures = {}
  local entries = {}

  local function finish()
    pending -= 1
    if pending == 0 and requestGeneration == generation then
      requestMetrics(server, token, requestGeneration, monitors, failures, entries)
    end
  end

  for _, integration in ipairs(SUPPORTED_INTEGRATIONS) do
    local started = noctalia.http({
      url = server .. "/api/config/config_entries/entry?domain=" .. noctalia.string.urlEncode(integration.domain),
      headers = { "Authorization: Bearer " .. token },
      allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
    }, function(response)
      if requestGeneration ~= generation then return end
      if response.ok and response.status == 200 then
        local decoded = noctalia.json.decode(response.body or "")
        if type(decoded) == "table" then
          local loaded = false
          for _, entry in ipairs(decoded) do
            -- Disabled entries are the user's choice, not a fault.
            if type(entry) == "table" and type(entry.disabled_by) ~= "string" then
              entries[#entries + 1] = {
                entry_id = entry.entry_id,
                title = type(entry.title) == "string" and entry.title or integration.id,
                domain = integration.domain,
                integration = integration.id,
                state = entry.state,
                reason = entry.reason,
              }
              if entry.state == "loaded" then loaded = true end
            end
          end
          if loaded then monitors[#monitors + 1] = integration end
        else
          failures[#failures + 1] = integration.id .. " invalid JSON"
        end
      else
        failures[#failures + 1] = integration.id .. " HTTP " .. tostring(response.status)
      end
      finish()
    end)
    if not started then
      failures[#failures + 1] = integration.id .. " request not started"
      finish()
    end
  end
end

local function refresh()
  if inFlight then return end
  inFlight = true
  noctalia.state.set("ha_ai_usage.refreshing", true)

  local server, serverErr = readSecret("server_file")
  local token, tokenErr = readSecret("token_file")
  if not server or not token then
    inFlight = false
    publishError("Home Assistant " .. (serverErr or tokenErr or "credentials are unavailable"))
    return
  end

  generation += 1
  discoverIntegrations(server:gsub("/+$", ""), token, generation)
end

noctalia.state.watch("ha_ai_usage.command", function(command)
  if type(command) ~= "table" then return end
  if command.action == "refresh" then
    refresh()
  elseif command.action == "open_dashboard" then
    openDashboard()
  elseif command.action == "open_ha" and type(command.path) == "string" then
    openDashboard(command.path)
  end
end)

function update()
  refresh()
end

function onConfigChanged()
  noctalia.setUpdateInterval(intervalMs())
  refresh()
end

function onIpc(event)
  if event == "refresh" then refresh() end
end

noctalia.setUpdateInterval(intervalMs())
refresh()
