--!nonstrict
-- Resolves a Tabler icon glyph name (the same names the glyph settings
-- already take) to the literal UTF-8 character its codepoint maps to, so
-- ImageMagick can -annotate it using Noctalia's own bundled icon font.
--
-- Reads ~480 KB tabler.json asynchronously via noctalia.readFileAsync (API 23)
-- so main-thread callbacks never stall on disk I/O, caches the raw text and
-- resolved characters in memory, and uses a two-phase plain-string search +
-- tiny window match instead of json.decode on ~5900 entries.

local M = {}

-- rawByDir[dir] = string (loaded) | false (read error) | nil (not loaded yet)
local rawByDir = {}
-- pendingByDir[dir] = array of callbacks waiting on an in-flight readFileAsync
local pendingByDir = {}
local cache = {}

-- Tabler's codepoints live in Unicode private-use areas (U+E000-U+F8FF),
-- always in the Basic Multilingual Plane, so a single utf8.char() call is
-- enough -- no surrogate-pair handling needed.
local function charFromHex(hex)
  local code = tonumber(hex, 16)
  if code == nil then
    return nil
  end
  return utf8.char(code)
end

local function lookupInRaw(raw, name, cacheKey)
  local start = raw:find('"' .. name .. '"', 1, true)
  local char = nil
  if start ~= nil then
    local window = raw:sub(start, start + 200)
    local escaped = name:gsub("(%p)", "%%%1")
    local hex = window:match('"' .. escaped .. '"%s*:%s*{[^}]-"codepoint"%s*:%s*"U%+(%x+)"')
    char = hex ~= nil and charFromHex(hex) or nil
  end
  cache[cacheKey] = char or false
  return char
end

-- Synchronous cache-only lookup (returns nil if tabler.json has not loaded yet).
function M.char(name, assetsDir)
  if name == nil or name == "" or assetsDir == nil or assetsDir == "" then
    return nil
  end
  local cacheKey = assetsDir .. ":" .. name
  local cached = cache[cacheKey]
  if cached ~= nil then
    return cached ~= false and cached or nil
  end
  local raw = rawByDir[assetsDir]
  if type(raw) ~= "string" then
    return nil
  end
  return lookupInRaw(raw, name, cacheKey)
end

-- Async lookup: invokes callback(charOrNil) synchronously on cache hit or once
-- tabler.json is already in memory; otherwise queues a single readFileAsync
-- per assetsDir and invokes all waiting callbacks when it completes.
function M.charAsync(name, assetsDir, callback)
  if name == nil or name == "" or assetsDir == nil or assetsDir == "" then
    callback(nil)
    return
  end

  local cacheKey = assetsDir .. ":" .. name
  local cached = cache[cacheKey]
  if cached ~= nil then
    callback(cached ~= false and cached or nil)
    return
  end

  local raw = rawByDir[assetsDir]
  if type(raw) == "string" then
    callback(lookupInRaw(raw, name, cacheKey))
    return
  end
  if raw == false then
    callback(nil)
    return
  end

  local waiters = pendingByDir[assetsDir]
  if waiters ~= nil then
    table.insert(waiters, { name = name, cacheKey = cacheKey, cb = callback })
    return
  end

  waiters = { { name = name, cacheKey = cacheKey, cb = callback } }
  pendingByDir[assetsDir] = waiters

  local queued = noctalia.readFileAsync(assetsDir .. "/tabler.json", function(contents, _err)
    local list = pendingByDir[assetsDir] or {}
    pendingByDir[assetsDir] = nil
    if type(contents) == "string" then
      rawByDir[assetsDir] = contents
      for _, w in ipairs(list) do
        local c = cache[w.cacheKey]
        if c == nil then
          w.cb(lookupInRaw(contents, w.name, w.cacheKey))
        else
          w.cb(c ~= false and c or nil)
        end
      end
    else
      rawByDir[assetsDir] = false
      for _, w in ipairs(list) do
        w.cb(nil)
      end
    end
  end)

  if not queued then
    -- Queue full: do not cache false so the next call retries cleanly.
    pendingByDir[assetsDir] = nil
    callback(nil)
  end
end

return M
