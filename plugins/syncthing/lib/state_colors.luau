--!nonstrict
-- State colors shared by the bar, desktop widget, and detail panel.

local DEFAULTS = {
  idle = "primary",
  syncing = "secondary",
  paused = "outline_variant",
  disconnected = "secondary",
  offline = "error",
  unauthorized = "error",
  error = "error",
  unconfigured = "outline_variant",
  connecting = "secondary",
  disabled = "outline_variant",
}

-- Whitelist of states that actually have a declared `<state>_color` setting in
-- plugin.toml; reading an undeclared config key logs a warning per read.
local CONFIG_KEYS = {
  idle = "idle_color",
  syncing = "syncing_color",
  paused = "paused_color",
  disconnected = "disconnected_color",
  offline = "offline_color",
  unauthorized = "unauthorized_color",
  error = "error_color",
  unconfigured = "unconfigured_color",
}

local function get(state)
  local key = CONFIG_KEYS[state]
  if key ~= nil then
    local configured = noctalia.getConfig(key)
    if configured ~= nil and configured ~= "" then
      return configured
    end
  end
  return DEFAULTS[state] or "outline_variant"
end

return {
  defaults = DEFAULTS,
  get = get,
}
