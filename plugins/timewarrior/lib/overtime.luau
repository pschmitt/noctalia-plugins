--!nonstrict
-- Overtime colouring, shared by bar.luau and panel.luau so the bar's tracked
-- duration and the panel's per-day totals agree on what counts as overtime and
-- which colour says so.
--
-- Every duration in this plugin is "H:MM" text; compare total minutes strictly
-- against threshold * 60 so 7:00 is not overtime on a 7h threshold, while 7:01
-- is.

local M = {}

function M.totalMinutes(duration)
  local h, m = string.match(duration or "", "^(%d+):(%d+)")
  local hours = tonumber(h)
  local minutes = tonumber(m)
  if hours == nil or minutes == nil then
    return nil
  end
  return hours * 60 + minutes
end

function M.isOvertime(duration)
  local total = M.totalMinutes(duration)
  local threshold = tonumber(noctalia.getConfig("overtime_hours")) or 7
  return total ~= nil and total > threshold * 60
end

function M.color(duration)
  if M.isOvertime(duration) then
    return noctalia.getConfig("label_overtime_color") or "error"
  end
  return noctalia.getConfig("label_color") or "on_surface"
end

return M
