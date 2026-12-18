-- Beobachtung ohne Spiel-Ereignisse (0.5.28): Bäume/Steine und Geländehöhen.
--
-- Befund aus dem Test mit 0.5.26 (Spiel-Log des Gastgebers): Keine einzige
-- Zeile "[LAN-MP] Ereignis …" – die Ereignis-Funktion des Game-Scripts
-- (guiHandleEvent) wurde im Spiel nie aufgerufen, obwohl gebaut, geformt,
-- gemalt und gepflanzt wurde. Alles, was nur über Ereignisse erfasst wurde
-- (Geländeformung), kam deshalb nie beim Mitspieler an. Bauten kamen nur über
-- den Kamera-Scan an. Dieses Modul erfasst darum auch Bäume/Steine und
-- Geländehöhen durch Nachsehen:
--
--  * Assets: Gruppen von Bäumen/Pflanzen/Steinen (ASSET_GROUP) um den
--    Mauszeiger. Neu, verändert oder verschwunden => Bauaktion { assets }.
--    Nur nahe der Stelle, an der der Mauszeiger in den letzten Sekunden war:
--    Wiederaufforstung und Stadtwachstum laufen auf jedem PC selbst.
--  * Gelände: Grundhöhen in einem Raster um den Mauszeiger. Geänderte Punkte
--    gehen gesammelt als Bauaktion { terrain = { x0, y0, step, w, h, z } },
--    sobald die Formung eine Weile ruht. Höhen, die ein Bau (Gleis, Straße,
--    Bahnhof) mit verändert hat, gehen nicht mit: derselbe Bau formt sie beim
--    Mitspieler selbst (unterdrückte Bereiche).
--
-- Reine Logik: Das Spiel wird über api erreicht (getAssetGroupsInArea,
-- getAssetModels, entityExists, terrainHeight), damit es sich testen lässt.

local util = require "/lanmp/util.lua"

local W = {}

local function dist2(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

-- Assets ------------------------------------------------------------------------------

local Assets = {}
Assets.__index = Assets
W.Assets = Assets

Assets.CELL = 100          -- m: Raster der bereits angesehenen Flächen
Assets.CURSOR_R = 120      -- m um den Mauszeiger
Assets.CURSOR_KEEP = 4     -- s: so lange zählen frühere Mauspositionen
Assets.SCAN_R = 250        -- m: Kreis um den Mauszeiger, der angesehen wird
Assets.MAX_KNOWN = 200000

function Assets.new(api, log)
  return setmetatable({ api = api, log = log or function() end, known = {}, nKnown = 0,
    cells = {}, cursor = {}, stats = { added = 0, removed = 0 } }, Assets)
end

local function cellKey(x, y, c)
  return math.floor(x / c) .. ":" .. math.floor(y / c)
end

function Assets:noteCursor(p, now)
  local keep = {}
  for _, c in ipairs(self.cursor) do
    if now - c.t <= self.CURSOR_KEEP then keep[#keep + 1] = c end
  end
  if p then keep[#keep + 1] = { x = p.x, y = p.y, t = now } end
  self.cursor = keep
end

function Assets:nearCursor(pos)
  local r2 = self.CURSOR_R * self.CURSOR_R
  for _, c in ipairs(self.cursor) do
    if dist2(pos, c) <= r2 then return true end
  end
  return false
end

local function sig(r)
  return string.format("%s|%d|%.1f|%.1f", tostring(r.model), r.n or 0, r.pos.x, r.pos.y)
end

local function remRec(r)
  return { n = r.n, model = r.model, pos = { x = r.pos.x, y = r.pos.y, z = r.pos.z or 0 } }
end

-- Kreis ansehen. silent: nur merken (nach einem Fremd-Bau, beim ersten Mal).
-- Gibt { add = { { models, pos } }, remove = { … } } zurück oder nil.
function Assets:scan(area, silent)
  local api = self.api
  local recs = api.getAssetGroupsInArea(area) or {}
  local seen = {}
  local add, remove = {}, {}
  local C = self.CELL
  for _, r in ipairs(recs) do
    seen[r.id] = true
    local old = self.known[r.id]
    local cellKnown = self.cells[cellKey(r.pos.x, r.pos.y, C)]
    if not old then
      if not silent and cellKnown and self:nearCursor(r.pos) then add[#add + 1] = r end
      self.nKnown = self.nKnown + 1
    elseif sig(old) ~= sig(r) then
      if not silent and (self:nearCursor(r.pos) or self:nearCursor(old.pos)) then
        remove[#remove + 1] = remRec(old)
        add[#add + 1] = r
      end
    end
    self.known[r.id] = r
  end
  -- verschwunden (nur deutlich innerhalb des Kreises: die Gruppe liegt um ihr erstes Modell)
  local inner = { x = area.x, y = area.y, r = math.max(area.r - 20, 0) }
  for id, old in pairs(self.known) do
    if not seen[id] and util.inCircle(old.pos, inner) and not api.entityExists(id) then
      if not silent and self:nearCursor(old.pos) then remove[#remove + 1] = remRec(old) end
      self.known[id] = nil
      self.nKnown = self.nKnown - 1
    end
  end
  -- Zellen ganz im Kreis gelten jetzt als bekannt
  local r = area.r - C * 0.75
  if r > 0 then
    for x = math.floor((area.x - r) / C), math.floor((area.x + r) / C) do
      for y = math.floor((area.y - r) / C), math.floor((area.y + r) / C) do
        local cx, cy = (x + 0.5) * C, (y + 0.5) * C
        if dist2({ x = cx, y = cy }, area) <= r * r then self.cells[x .. ":" .. y] = true end
      end
    end
  end
  if self.nKnown > self.MAX_KNOWN then
    self.known, self.nKnown, self.cells = {}, 0, {}
  end
  if silent or #add + #remove == 0 then return nil end
  local out = { add = {}, remove = remove }
  for _, a in ipairs(add) do
    local models = api.getAssetModels(a.id) or {}
    if #models > 0 then out.add[#out.add + 1] = { models = models, pos = a.pos, n = a.n } end
  end
  if #out.add + #out.remove == 0 then return nil end
  self.stats.added = self.stats.added + #out.add
  self.stats.removed = self.stats.removed + #out.remove
  return out
end

-- Bereich einer Asset-Bauaktion (für das stille Nach-Einlesen)
function W.assetArea(assets)
  local pts = {}
  for _, a in ipairs(assets.add or {}) do
    for _, m in ipairs(a.models or {}) do pts[#pts + 1] = { x = m.tf[13], y = m.tf[14], z = m.tf[15] } end
  end
  for _, r in ipairs(assets.remove or {}) do pts[#pts + 1] = r.pos end
  return util.boundingCircle(pts, 40)
end

-- Gelände ------------------------------------------------------------------------------

local Terrain = {}
Terrain.__index = Terrain
W.Terrain = Terrain

Terrain.STEP = 4           -- m Rasterabstand (das Gelände hat 4-m-Zellen)
Terrain.RADIUS = 96        -- m um den Mauszeiger
Terrain.EPS = 0.05         -- m: kleinere Änderungen zählen nicht
Terrain.QUIET = 1.5        -- s ohne neue Änderung, dann wird geschickt
Terrain.MAX_WAIT = 8       -- s: spätestens dann wird geschickt
Terrain.TILE = 48          -- Punkte je Richtung und Bauaktion (höchstens)
Terrain.MAX_KNOWN = 400000

function Terrain.new(api, log)
  return setmetatable({ api = api, log = log or function() end, h = {}, nKnown = 0,
    pending = {}, nPending = 0, firstAt = nil, lastAt = nil, suppress = {},
    stats = { sent = 0, points = 0, dropped = 0 } }, Terrain)
end

-- Bereich (Kreis) bis zum Zeitpunkt `untilT` nicht als Geländeformung werten
function Terrain:suppressArea(area, untilT)
  if not area then return end
  self.suppress[#self.suppress + 1] = { x = area.x, y = area.y, r = area.r, ["until"] = untilT }
end

function Terrain:suppressed(x, y, now)
  local keep, hit = {}, false
  for _, s in ipairs(self.suppress) do
    if now <= s["until"] then
      keep[#keep + 1] = s
      local dx, dy = x - s.x, y - s.y
      if dx * dx + dy * dy <= s.r * s.r then hit = true end
    end
  end
  self.suppress = keep
  return hit
end

local function key(ix, iy) return ix .. ":" .. iy end

function Terrain:sample(ix, iy)
  return self.api.terrainHeight(ix * self.STEP, iy * self.STEP)
end

-- Höhen in einem Kreis neu merken (still, z.B. nach einem Fremd-Bau)
function Terrain:rebase(area)
  if not area then return end
  local s = self.STEP
  for ix = math.floor((area.x - area.r) / s), math.ceil((area.x + area.r) / s) do
    for iy = math.floor((area.y - area.r) / s), math.ceil((area.y + area.r) / s) do
      local k = key(ix, iy)
      if self.h[k] ~= nil then
        local z = self:sample(ix, iy)
        if z then self.h[k] = z end
        if self.pending[k] then self.pending[k] = nil; self.nPending = self.nPending - 1 end
      end
    end
  end
end

-- Einmal je Sekunde: Raster um den Mauszeiger ansehen; gibt eine Liste von
-- Gelände-Bauaktionen zurück (leer, wenn nichts zu schicken ist).
function Terrain:tick(cursor, now)
  local s = self.STEP
  if cursor then
    local n = math.floor(self.RADIUS / s)
    local cx, cy = math.floor(cursor.x / s + 0.5), math.floor(cursor.y / s + 0.5)
    for ix = cx - n, cx + n do
      for iy = cy - n, cy + n do
        local z = self:sample(ix, iy)
        if z then
          local k = key(ix, iy)
          local old = self.h[k]
          if old == nil then
            self.nKnown = self.nKnown + 1
          elseif math.abs(z - old) > self.EPS then
            if self:suppressed(ix * s, iy * s, now) then
              self.stats.dropped = self.stats.dropped + 1
            elseif not self.pending[k] then
              self.pending[k] = { ix = ix, iy = iy }
              self.nPending = self.nPending + 1
              self.firstAt = self.firstAt or now
              self.lastAt = now
            else
              self.lastAt = now
            end
          end
          self.h[k] = z
        end
      end
    end
  end
  if self.nKnown > self.MAX_KNOWN then self.h, self.nKnown = {}, 0 end
  if self.nPending == 0 then return {} end
  if not (now - (self.lastAt or now) >= self.QUIET or now - (self.firstAt or now) >= self.MAX_WAIT) then
    return {}
  end
  -- Punkte, die inzwischen ein Bau erklärt (unterdrückt), fallen weg
  local pts = {}
  for k, p in pairs(self.pending) do
    if self:suppressed(p.ix * s, p.iy * s, now) then
      self.stats.dropped = self.stats.dropped + 1
    else
      pts[#pts + 1] = p
    end
    self.pending[k] = nil
  end
  self.nPending, self.firstAt, self.lastAt = 0, nil, nil
  if #pts == 0 then return {} end
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(pts) do
    minx, maxx = math.min(minx, p.ix), math.max(maxx, p.ix)
    miny, maxy = math.min(miny, p.iy), math.max(maxy, p.iy)
  end
  -- ein Punkt Rand ringsum (unveränderte Höhen: der Übergang bleibt glatt)
  minx, miny, maxx, maxy = minx - 1, miny - 1, maxx + 1, maxy + 1
  local out = {}
  local T = self.TILE
  for tx = minx, maxx - 1, T - 1 do
    for ty = miny, maxy - 1, T - 1 do
      local w = math.min(T, maxx - tx + 1)
      local h = math.min(T, maxy - ty + 1)
      if w >= 2 and h >= 2 then
        local z, ok = {}, true
        for j = 0, h - 1 do
          for i = 0, w - 1 do
            local v = self:sample(tx + i, ty + j)
            if not v then ok = false; break end
            z[#z + 1] = math.floor(v * 100 + 0.5) / 100
            self.h[key(tx + i, ty + j)] = v
          end
          if not ok then break end
        end
        if ok then
          local x0, y0 = tx * s, ty * s
          out[#out + 1] = { x0 = x0, y0 = y0, step = s, w = w, h = h, z = z,
            area = { x = x0 + (w - 1) * s / 2, y = y0 + (h - 1) * s / 2, r = math.max(w, h) * s * 0.75 + 10 } }
          self.stats.sent = self.stats.sent + 1
          self.stats.points = self.stats.points + w * h
        end
      end
    end
  end
  return out
end

return W
