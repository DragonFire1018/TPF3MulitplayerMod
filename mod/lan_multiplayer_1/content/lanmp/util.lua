-- Kleine Hilfsfunktionen ohne Abhängigkeit zur Spiel-API.

local json = require "/lanmp/json.lua"

local util = {}

function util.round(v, step)
  step = step or 0.1
  return math.floor(v / step + 0.5) * step
end

function util.vec(p)
  if not p then return nil end
  return { x = p.x or p[1] or 0, y = p.y or p[2] or 0, z = p.z or p[3] or 0 }
end

function util.dist2d(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

function util.dist3d(a, b)
  local dx, dy, dz = a.x - b.x, a.y - b.y, (a.z or 0) - (b.z or 0)
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function util.copy(t)
  if type(t) ~= "table" then return t end
  local r = {}
  for k, v in pairs(t) do r[k] = util.copy(v) end
  return r
end

function util.count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

-- Gerundeter Vektor für Vergleiche/Signaturen (Fließkomma-Rauschen ignorieren).
function util.rvec(p, step)
  return { util.round(p.x, step), util.round(p.y, step), util.round(p.z or 0, step) }
end

-- Signatur eines Objekts: erkennt Änderungen bei gleicher lokaler ID.
function util.signature(t)
  local ok, s = pcall(json.encode, t)
  return ok and s or tostring(t)
end

-- Begrenzungskreis über eine Liste von Punkten.
function util.boundingCircle(points, margin)
  if #points == 0 then return nil end
  local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(points) do
    if p.x < minX then minX = p.x end
    if p.y < minY then minY = p.y end
    if p.x > maxX then maxX = p.x end
    if p.y > maxY then maxY = p.y end
  end
  local cx, cy = (minX + maxX) / 2, (minY + maxY) / 2
  local r = math.sqrt((maxX - cx) ^ 2 + (maxY - cy) ^ 2)
  return { x = cx, y = cy, r = r + (margin or 50) }
end

function util.inCircle(p, area)
  return util.dist2d(p, area) <= area.r
end

-- Text-Hash ohne Bit-Operationen (Lua 5.1), Ergebnis < 2^31
local MOD = 2147483629
function util.hash(s)
  local h = 5381
  for i = 1, #s do
    h = (h * 33 + s:byte(i)) % MOD
  end
  return h
end

-- Reihenfolge-unabhängige Kombination von Hashes
function util.hashAdd(a, b)
  return (a + b) % MOD
end

function util.formatMoney(v)
  local neg = v < 0
  local s = string.format("%d", math.floor(math.abs(v) + 0.5))
  local out = s:reverse():gsub("(%d%d%d)", "%1."):reverse()
  if out:sub(1, 1) == "." then out = out:sub(2) end
  return (neg and "-" or "") .. out .. " $"
end

return util
