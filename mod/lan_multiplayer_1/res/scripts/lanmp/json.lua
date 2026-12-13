-- Minimaler JSON-Encoder/-Decoder in reinem Lua (5.1 / 5.2 / LuaJIT kompatibel).
-- Wird für den Datenaustausch zwischen Mod und Bridge benutzt.

local json = {}

-- Marker für ein leeres JSON-Array (ein leeres Lua-Table wird sonst als {} kodiert).
json.EMPTY_ARRAY = setmetatable({}, { __tostring = function() return "[]" end })
json.NULL = setmetatable({}, { __tostring = function() return "null" end })

local escapes = {
  ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
  ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function escapeString(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    return escapes[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function isArray(t)
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
    if k > n then n = k end
  end
  for i = 1, n do
    if t[i] == nil then return false end
  end
  return n > 0, n
end

local function formatNumber(v)
  if v ~= v or v == math.huge or v == -math.huge then return "null" end
  if v % 1 == 0 and v > -1e15 and v < 1e15 then
    return string.format("%d", v)
  end
  return string.format("%.10g", v)
end

local encodeValue

local function encodeTable(t, seen)
  if t == json.EMPTY_ARRAY then return "[]" end
  if t == json.NULL then return "null" end
  if seen[t] then error("json: zyklische Tabelle") end
  seen[t] = true
  local out = {}
  local arr, n = isArray(t)
  if arr then
    for i = 1, n do out[i] = encodeValue(t[i], seen) end
    seen[t] = nil
    return "[" .. table.concat(out, ",") .. "]"
  end
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = t[k]
    if v == nil then v = t[tonumber(k)] end
    local tv = type(v)
    if tv ~= "function" and tv ~= "userdata" and tv ~= "thread" then
      out[#out + 1] = escapeString(k) .. ":" .. encodeValue(v, seen)
    end
  end
  seen[t] = nil
  return "{" .. table.concat(out, ",") .. "}"
end

encodeValue = function(v, seen)
  local tv = type(v)
  if tv == "nil" then return "null"
  elseif tv == "boolean" then return v and "true" or "false"
  elseif tv == "number" then return formatNumber(v)
  elseif tv == "string" then return escapeString(v)
  elseif tv == "table" then return encodeTable(v, seen)
  end
  return "null"
end

function json.encode(v)
  return encodeValue(v, {})
end

-- Decoder ------------------------------------------------------------------

local function decodeError(str, pos, msg)
  error(string.format("json: %s an Position %d", msg, pos), 0)
end

local function skipWs(str, pos)
  local _, e = str:find("^[ \n\r\t]*", pos)
  return e + 1
end

local decodeAt

local function utf8char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return string.char(0xF0 + math.floor(cp / 0x40000),
    0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local function decodeString(str, pos)
  local buf = {}
  local i = pos + 1
  while true do
    local c = str:sub(i, i)
    if c == "" then decodeError(str, i, "unterminierter String") end
    if c == '"' then return table.concat(buf), i + 1 end
    if c == "\\" then
      local n = str:sub(i + 1, i + 1)
      local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
      if map[n] then
        buf[#buf + 1] = map[n]; i = i + 2
      elseif n == "u" then
        local hex = str:sub(i + 2, i + 5)
        local cp = tonumber(hex, 16)
        if not cp then decodeError(str, i, "ungültiges \\u") end
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF and str:sub(i, i + 1) == "\\u" then
          local lo = tonumber(str:sub(i + 2, i + 5), 16)
          if lo and lo >= 0xDC00 and lo <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
            i = i + 6
          end
        end
        buf[#buf + 1] = utf8char(cp)
      else
        decodeError(str, i, "ungültiges Escape")
      end
    else
      local s, e = str:find('^[^"\\]+', i)
      buf[#buf + 1] = str:sub(s, e)
      i = e + 1
    end
  end
end

local function decodeNumber(str, pos)
  local s, e = str:find("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
  if not s then decodeError(str, pos, "ungültige Zahl") end
  local n = tonumber(str:sub(s, e))
  if not n then decodeError(str, pos, "ungültige Zahl") end
  return n, e + 1
end

decodeAt = function(str, pos)
  pos = skipWs(str, pos)
  local c = str:sub(pos, pos)
  if c == "{" then
    local obj = {}
    pos = skipWs(str, pos + 1)
    if str:sub(pos, pos) == "}" then return obj, pos + 1 end
    while true do
      pos = skipWs(str, pos)
      if str:sub(pos, pos) ~= '"' then decodeError(str, pos, "Schlüssel erwartet") end
      local key
      key, pos = decodeString(str, pos)
      pos = skipWs(str, pos)
      if str:sub(pos, pos) ~= ":" then decodeError(str, pos, "':' erwartet") end
      local val
      val, pos = decodeAt(str, pos + 1)
      obj[key] = val
      pos = skipWs(str, pos)
      local d = str:sub(pos, pos)
      if d == "}" then return obj, pos + 1 end
      if d ~= "," then decodeError(str, pos, "',' oder '}' erwartet") end
      pos = pos + 1
    end
  elseif c == "[" then
    local arr = {}
    pos = skipWs(str, pos + 1)
    if str:sub(pos, pos) == "]" then return arr, pos + 1 end
    while true do
      local val
      val, pos = decodeAt(str, pos)
      arr[#arr + 1] = val
      pos = skipWs(str, pos)
      local d = str:sub(pos, pos)
      if d == "]" then return arr, pos + 1 end
      if d ~= "," then decodeError(str, pos, "',' oder ']' erwartet") end
      pos = pos + 1
    end
  elseif c == '"' then
    return decodeString(str, pos)
  elseif c == "-" or c:match("%d") then
    return decodeNumber(str, pos)
  elseif str:sub(pos, pos + 3) == "true" then
    return true, pos + 4
  elseif str:sub(pos, pos + 4) == "false" then
    return false, pos + 5
  elseif str:sub(pos, pos + 3) == "null" then
    return nil, pos + 4
  end
  decodeError(str, pos, "unerwartetes Zeichen '" .. c .. "'")
end

function json.decode(str)
  local val, pos = decodeAt(str, 1)
  pos = skipWs(str, pos)
  if pos <= #str then decodeError(str, pos, "Zeichen nach Ende") end
  return val
end

-- Sicheres Dekodieren: gibt nil, fehler zurück statt zu werfen.
function json.tryDecode(str)
  local ok, res = pcall(json.decode, str)
  if ok then return res end
  return nil, res
end

return json
