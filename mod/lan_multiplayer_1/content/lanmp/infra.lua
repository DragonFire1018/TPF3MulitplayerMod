-- Gemeinsame Infrastruktur: Gleise, Straßen, Brücken, Tunnel, Signale,
-- Wegpunkte, Bahnhöfe, Depots, Häfen, Flughäfen, Assets.
--
-- Prinzip: Die Mod hält einen Cache aller vom Spieler gebauten Kanten
-- (Gleis/Straße), Kanten-Objekte (Signale, Wegpunkte, Haltestellen am
-- Straßenrand) und Konstruktionen. Nach jeder Bauaktion (oder periodisch im
-- Kamerabereich) wird ein Bereich neu eingelesen und mit dem Cache verglichen.
-- Die Differenz ist die lokale Änderung, die an die Mitspieler geht.
--
-- Lokale Entity-IDs unterscheiden sich zwischen den Rechnern. Infrastruktur
-- wird deshalb über die POSITION identifiziert (mit Toleranz), nicht über IDs.

local util = require "/lanmp/util.lua"

local Infra = {}
Infra.__index = Infra

local function midpoint(e)
  return { x = (e.p0.x + e.p1.x) / 2, y = (e.p0.y + e.p1.y) / 2, z = ((e.p0.z or 0) + (e.p1.z or 0)) / 2 }
end

local function less(a, b)
  if a.x ~= b.x then return a.x < b.x end
  if a.y ~= b.y then return a.y < b.y end
  return (a.z or 0) < (b.z or 0)
end

local function edgeKey(p0, p1)
  local a, b = util.rvec(p0), util.rvec(p1)
  local s1, s2 = table.concat(a, ","), table.concat(b, ",")
  if s2 < s1 then s1, s2 = s2, s1 end
  return s1 .. "|" .. s2
end
Infra.edgeKey = edgeKey

local function edgeSig(e)
  return util.signature({ util.rvec(e.p0), util.rvec(e.p1), util.rvec(e.t0 or { x = 0, y = 0, z = 0 }),
    util.rvec(e.t1 or { x = 0, y = 0, z = 0 }), e.kind, e.data })
end

local function conSig(c)
  return util.signature({ c.fileName, util.rvec(c.pos), c.params })
end

-- Kanten-Objekt normalisieren: Endpunkte sortiert, param/Seite entsprechend
local function normObject(e, o)
  local p0, p1, param, left = e.p0, e.p1, o.param or 0.5, o.left and true or false
  if less(p1, p0) then
    p0, p1, param, left = p1, p0, 1 - param, not left
  end
  return { p0 = p0, p1 = p1, param = param, left = left, oneWay = o.oneWay and true or false,
    model = o.model, kind = o.kind, name = o.name }
end

local function objectKey(o)
  return edgeKey(o.p0, o.p1) .. "|" .. string.format("%.2f", o.param) .. "|" .. tostring(o.model) ..
    "|" .. tostring(o.left)
end

local function objectSig(o)
  return util.signature({ o.oneWay, o.kind, o.name })
end

-- Netzwerk-Darstellung (ohne lokale ID)
local function edgeNet(e)
  return { p0 = e.p0, p1 = e.p1, t0 = e.t0, t1 = e.t1, kind = e.kind, data = e.data,
    lanes = e.lanes, dist = e.dist, locked = e.locked, town = (e.owned == false) or nil,
    rt = e.rt, prec = e.prec }
end

local function conNet(c)
  return { fileName = c.fileName, params = c.params, transf = c.transf, pos = c.pos, name = c.name }
end

function Infra.new(api, log)
  local self = setmetatable({}, Infra)
  self.api = api
  self.log = log or function() end
  self.edges = {}    -- lokale ID -> { rec, sig }
  self.cons = {}
  self.objects = {}  -- Objekt-Schlüssel -> { rec, sig }
  -- Kanten, die keinem Spieler gehören (Stadtstraßen). Sie werden nicht für
  -- sich übertragen (Städte wachsen bei allen gleich), aber ein Bau des
  -- Spielers teilt sie (Kreuzung, Einmündung) oder ersetzt sie. Diese
  -- Änderungen gehen mit der Bauaktion mit – ohne sie lehnte das Spiel des
  -- Mitspielers den Bau ab. Nicht im Fingerabdruck.
  self.town = {}     -- lokale ID -> { rec, sig }
  self.scanned = false
  return self
end

function Infra:storeEdge(e)
  self.edges[e.id] = { rec = e, sig = edgeSig(e) }
  for _, o in ipairs(e.objects or {}) do
    local n = normObject(e, o)
    self.objects[objectKey(n)] = { rec = n, sig = objectSig(n) }
  end
end

function Infra:storeTown(e)
  self.town[e.id] = { rec = e, sig = edgeSig(e) }
  -- Haltestellen und andere Objekte des Spielers auf Stadtstraßen
  for _, o in ipairs(e.objects or {}) do
    local n = normObject(e, o)
    self.objects[objectKey(n)] = { rec = n, sig = objectSig(n) }
  end
end

function Infra:storeCon(c) self.cons[c.id] = { rec = c, sig = conSig(c) } end

-- Komplettes Einlesen beim Sitzungsstart (still, ohne zu senden).
function Infra:fullScan()
  self.edges, self.cons, self.objects, self.town = {}, {}, {}, {}
  local world = { x = 0, y = 0, r = 1e9 }
  for _, e in ipairs(self.api.getEdgesInArea(world) or {}) do
    if e.owned ~= false then self:storeEdge(e) else self:storeTown(e) end
  end
  for _, c in ipairs(self.api.getConstructionsInArea(world) or {}) do
    if c.owned ~= false then self:storeCon(c) end
  end
  self.scanned = true
  self.log(string.format("Infrastruktur eingelesen: %d Kanten, %d Stadtkanten, %d Signale/Wegpunkte, %d Konstruktionen",
    util.count(self.edges), util.count(self.town), util.count(self.objects), util.count(self.cons)))
end

local function emptyOp()
  return { edgesAdd = {}, edgesRemove = {}, objectsAdd = {}, objectsRemove = {},
    consAdd = {}, consRemove = {}, consUpdate = {} }
end

function Infra.isEmpty(op)
  return #op.edgesAdd + #op.edgesRemove + #op.objectsAdd + #op.objectsRemove
    + #op.consAdd + #op.consRemove + #op.consUpdate == 0
end

-- Bereich neu einlesen. Gibt eine Bau-Operation (oder nil) zurück.
-- silent=true: nur Cache aktualisieren (z.B. nach Anwenden einer Fremd-Operation).
-- byBuild=true: Bereich einer eigenen Bauaktion – dann gehen auch geteilte oder
-- entfernte Stadtstraßen mit (siehe Infra.town).
-- 0.5.27: Abriss vollständig erfassen. Bis 0.5.26 galt eine Kante nur als
-- entfernt, wenn ihr Anfang, Ende oder ihre Mitte im eingelesenen Kreis lag.
-- Wer eine lange Strecke abriss, deren Teile über den Kreis hinausgingen,
-- schickte nur einen Teil davon – beim Mitspieler blieb der Rest stehen und
-- überlappte später. Hat ein Einlesen etwas Entferntes gefunden, werden alle
-- bekannten Kanten und Bauwerke auf ihr Fortbestehen geprüft; liegen
-- verschwundene außerhalb, wird ein Kreis um alles zusammen noch einmal
-- eingelesen (so gehen auch Ersatzteile dort mit, z.B. geteilte Kanten).
local GROW_MARGIN = 30
local GROW_MAX = 2000
-- Ist eine gemerkte Kante weg? (auch wenn ihre Kennung schon neu vergeben ist)
local function edgeGone(api, id, rec)
  if api.edgeStillThere then
    local ok, still = pcall(api.edgeStillThere, id, rec.p0, rec.p1)
    if ok then return not still end
  end
  return not api.entityExists(id)
end

-- Radius um den Mauszeiger, in dem eine geänderte Stadtkante als Ausbau gilt
Infra.UPGRADE_CURSOR_R = 60

-- Letzte Mauszeiger-Positionen (von der Sitzung gesetzt)
function Infra:noteCursor(p, now)
  self.recentCursor = self.recentCursor or {}
  local keep = {}
  for _, c in ipairs(self.recentCursor) do if now - c.t <= 10 then keep[#keep + 1] = c end end
  if p and p.x and p.y then keep[#keep + 1] = { x = p.x, y = p.y, t = now } end
  self.recentCursor = keep
end

function Infra:goneOutside(area)
  local pts = {}
  local api = self.api
  -- (weiter als GROW_MAX vom Kreis: hat mit diesem Abriss nichts zu tun)
  local function out(p)
    if not p or util.inCircle(p, area) then return false end
    return util.dist2d(p, area) <= area.r + GROW_MAX
  end
  for id, entry in pairs(self.edges) do
    local r = entry.rec
    if (out(r.p0) or out(r.p1)) and edgeGone(api, id, r) then
      pts[#pts + 1] = r.p0; pts[#pts + 1] = r.p1
    end
  end
  for id, entry in pairs(self.town) do
    local r = entry.rec
    if (out(r.p0) or out(r.p1)) and edgeGone(api, id, r) then
      pts[#pts + 1] = r.p0; pts[#pts + 1] = r.p1
    end
  end
  for id, entry in pairs(self.cons) do
    if out(entry.rec.pos) and not api.entityExists(id) then pts[#pts + 1] = entry.rec.pos end
  end
  return pts
end

-- Kreis um einen Kreis und weitere Punkte (Mittelpunkt der Umrandung)
function Infra.enclose(area, pts)
  local x0, x1, y0, y1 = area.x - area.r, area.x + area.r, area.y - area.r, area.y + area.r
  for _, p in ipairs(pts) do
    x0, x1 = math.min(x0, p.x), math.max(x1, p.x)
    y0, y1 = math.min(y0, p.y), math.max(y1, p.y)
  end
  local cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
  local r = math.sqrt((x1 - cx) ^ 2 + (y1 - cy) ^ 2) + GROW_MARGIN
  return { x = cx, y = cy, z = area.z, r = r }
end

local function mergeOps(a, b)
  if not a then return b end
  if not b then return a end
  for k, list in pairs(b) do
    if type(list) == "table" and type(a[k]) == "table" then
      for _, v in ipairs(list) do a[k][#a[k] + 1] = v end
    end
  end
  return a
end

function Infra:scanArea(area, silent, byBuild)
  self.lastRemoved = 0
  local op = self:scanAreaOnce(area, silent, byBuild)
  if (self.lastRemoved or 0) == 0 then return op end
  local pts = self:goneOutside(area)
  if #pts == 0 then return op end
  local big = Infra.enclose(area, pts)
  self.log(string.format("[lanmp-bau] Abriss reicht über den Bereich hinaus (%d Punkte): lese r=%.0f m statt %.0f m",
    #pts, big.r, area.r))
  return mergeOps(op, self:scanAreaOnce(big, silent, byBuild))
end

function Infra:scanAreaOnce(area, silent, byBuild)
  local api = self.api
  local op = emptyOp()
  local townNow = {}         -- Stadtstraßen jetzt im Bereich

  -- Kanten ------------------------------------------------------------------
  local seen = {}
  local scannedKeys = {}     -- Kanten (per Endpunkte), die jetzt im Bereich existieren
  local addedKeys = {}       -- neu hinzugekommene Kanten (ihre Objekte gehen mit)
  local nowObjects = {}
  for _, e in ipairs(api.getEdgesInArea(area) or {}) do
    if e.owned == false then
      townNow[#townNow + 1] = e
      scannedKeys[edgeKey(e.p0, e.p1)] = true
      for _, o in ipairs(e.objects or {}) do
        local n = normObject(e, o)
        nowObjects[objectKey(n)] = n
      end
    else
      seen[e.id] = true
      local key = edgeKey(e.p0, e.p1)
      scannedKeys[key] = true
      local old = self.edges[e.id]
      local sig = edgeSig(e)
      if not old then
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
        addedKeys[key] = true
      elseif old.sig ~= sig then
        -- Ausbau (Oberleitung, Gleistyp, Straßentyp …): ersetzen
        op.edgesRemove[#op.edgesRemove + 1] = { p0 = old.rec.p0, p1 = old.rec.p1, t0 = old.rec.t0, t1 = old.rec.t1, kind = old.rec.kind }
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
        addedKeys[key] = true
      end
      self.edges[e.id] = { rec = e, sig = sig }
      for _, o in ipairs(e.objects or {}) do
        local n = normObject(e, o)
        nowObjects[objectKey(n)] = n
      end
    end
  end
  local removedKeys = {}
  for id, entry in pairs(self.edges) do
    if not seen[id] and (util.inCircle(entry.rec.p0, area) or util.inCircle(entry.rec.p1, area)
        or util.inCircle(midpoint(entry.rec), area)) then
      if edgeGone(api, id, entry.rec) then
        op.edgesRemove[#op.edgesRemove + 1] = { p0 = entry.rec.p0, p1 = entry.rec.p1, t0 = entry.rec.t0, t1 = entry.rec.t1, kind = entry.rec.kind }
        removedKeys[edgeKey(entry.rec.p0, entry.rec.p1)] = true
        self.edges[id] = nil
      end
    end
  end

  -- byBuild == "auto" (Kamera-Scan, 0.5.26): Stadtstraßen gehen mit, wenn sich
  -- im Bereich eigene Kanten geändert haben. Im Spiel (0.5.24) kamen die
  -- Bau-Ereignisse nie an; erfasst hat nur dieser Scan – ohne die geteilten
  -- Stadtstraßen, also scheiterte jeder Anschluss an eine Stadtstraße.
  if byBuild == "auto" then
    byBuild = (#op.edgesAdd + #op.edgesRemove) > 0
    -- 0.5.29: Ausbau einer Stadtstraße (Straßentyp) ändert keine eigene Kante,
    -- ging darum bis 0.5.28 nie hinaus ("Straßen-Upgrade geht nicht"). Eine
    -- geänderte Stadtkante nahe am Mauszeiger der letzten Sekunden ist ein
    -- Ausbau durch den Spieler (Stadtwachstum passiert beim Mitspieler selbst).
    if not byBuild and self.recentCursor and #self.recentCursor > 0 then
      local function nearCursor(rec)
        local m = midpoint(rec)
        for _, c in ipairs(self.recentCursor) do
          local dx, dy = m.x - c.x, m.y - c.y
          if dx * dx + dy * dy <= Infra.UPGRADE_CURSOR_R * Infra.UPGRADE_CURSOR_R then return true end
        end
        return false
      end
      for _, e in ipairs(townNow) do
        local old = self.town[e.id]
        if old and old.sig ~= edgeSig(e) and nearCursor(e) then byBuild = true; break end
      end
      if not byBuild then
        for id, entry in pairs(self.town) do
          if nearCursor(entry.rec) and util.inCircle(midpoint(entry.rec), area) then
            local still = false
            for _, e in ipairs(townNow) do if e.id == id then still = true; break end end
            if not still and edgeGone(api, id, entry.rec) then byBuild = true; break end
          end
        end
      end
    end
  end

  -- Stadtstraßen, die eine eigene Bauaktion geteilt, ersetzt oder entfernt hat.
  -- Neue Stadtkanten gehen nur mit, wenn sie an einem Punkt der Bauaktion
  -- liegen (neue eigene Kante oder entfernte Stadtkante) – so bleibt
  -- gleichzeitiges Stadtwachstum außen vor (das passiert beim Mitspieler
  -- ohnehin gleich; doppelt Gebautes überspringt der Empfänger).
  local townSeen = {}
  local touch = {}
  local function pk(p) return table.concat(util.rvec(p), ",") end
  for _, e in ipairs(op.edgesAdd) do touch[pk(e.p0)] = true; touch[pk(e.p1)] = true end
  local townRemoved = {}
  for _, e in ipairs(townNow) do townSeen[e.id] = true end
  for id, entry in pairs(self.town) do
    if not townSeen[id] and (util.inCircle(entry.rec.p0, area) or util.inCircle(entry.rec.p1, area)
        or util.inCircle(midpoint(entry.rec), area)) and edgeGone(api, id, entry.rec) then
      townRemoved[#townRemoved + 1] = entry.rec
      self.town[id] = nil
    end
  end
  for _, r in ipairs(townRemoved) do touch[pk(r.p0)] = true; touch[pk(r.p1)] = true end
  local townOps = 0
  for _, e in ipairs(townNow) do
    local old = self.town[e.id]
    local sig = edgeSig(e)
    if byBuild then
      local key = edgeKey(e.p0, e.p1)
      if not old and (touch[pk(e.p0)] or touch[pk(e.p1)]) then
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
        addedKeys[key] = true
        townOps = townOps + 1
      elseif old and old.sig ~= sig then
        -- Ausbau einer Stadtstraße durch den Spieler
        op.edgesRemove[#op.edgesRemove + 1] = { p0 = old.rec.p0, p1 = old.rec.p1, t0 = old.rec.t0, t1 = old.rec.t1, kind = old.rec.kind }
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
        addedKeys[key] = true
        townOps = townOps + 1
      end
    end
    self.town[e.id] = { rec = e, sig = sig }
  end
  for _, r in ipairs(townRemoved) do
    removedKeys[edgeKey(r.p0, r.p1)] = true
    if byBuild then
      op.edgesRemove[#op.edgesRemove + 1] = { p0 = r.p0, p1 = r.p1, t0 = r.t0, t1 = r.t1, kind = r.kind }
      townOps = townOps + 1
    end
  end
  if townOps > 0 then self.log(string.format("Bauaktion ändert %d Stadtstraßen-Kante(n) – gehen mit", townOps)) end

  -- Kanten-Objekte (Signale, Wegpunkte, Haltestellen …) ------------------------
  for key, o in pairs(nowObjects) do
    local old = self.objects[key]
    local sig = objectSig(o)
    local ek = edgeKey(o.p0, o.p1)
    if addedKeys[ek] then
      -- Neue/ersetzte Kante: der Empfänger baut die Kante neu, also alle
      -- ihre Objekte mitschicken (sonst gingen Signale beim Ausbau verloren).
      op.objectsAdd[#op.objectsAdd + 1] = o
    elseif not old then
      op.objectsAdd[#op.objectsAdd + 1] = o
    elseif old.sig ~= sig then
      op.objectsRemove[#op.objectsRemove + 1] = old.rec
      op.objectsAdd[#op.objectsAdd + 1] = o
    end
    self.objects[key] = { rec = o, sig = sig }
  end
  for key, entry in pairs(self.objects) do
    if not nowObjects[key] then
      local ek = edgeKey(entry.rec.p0, entry.rec.p1)
      if scannedKeys[ek] then
        op.objectsRemove[#op.objectsRemove + 1] = entry.rec
        self.objects[key] = nil
      elseif removedKeys[ek] then
        self.objects[key] = nil      -- geht mit der Kante weg
      end
    end
  end

  -- Konstruktionen ------------------------------------------------------------
  local seenC = {}
  local added, removed = {}, {}
  for _, c in ipairs(api.getConstructionsInArea(area) or {}) do
    if c.owned ~= false then
      seenC[c.id] = true
      local old = self.cons[c.id]
      local sig = conSig(c)
      if not old then
        added[#added + 1] = c
      elseif old.sig ~= sig then
        op.consUpdate[#op.consUpdate + 1] = {
          match = { fileName = old.rec.fileName, pos = old.rec.pos },
          fileName = c.fileName, params = c.params, transf = c.transf, pos = c.pos,
        }
      end
      self.cons[c.id] = { rec = c, sig = sig }
    end
  end
  for id, entry in pairs(self.cons) do
    if not seenC[id] and util.inCircle(entry.rec.pos, area) and not api.entityExists(id) then
      removed[#removed + 1] = entry.rec
      self.cons[id] = nil
    end
  end
  -- Ein Ausbau (Upgrade) erzeugt teils eine neue ID am selben Ort:
  -- entfernt + hinzugefügt am gleichen Punkt => Update.
  local usedAdd = {}
  for _, r in ipairs(removed) do
    local paired = false
    for i, a in ipairs(added) do
      if not usedAdd[i] and util.dist3d(r.pos, a.pos) < 1.0 then
        usedAdd[i] = true
        paired = true
        op.consUpdate[#op.consUpdate + 1] = {
          match = { fileName = r.fileName, pos = r.pos },
          fileName = a.fileName, params = a.params, transf = a.transf, pos = a.pos,
        }
        break
      end
    end
    if not paired then
      op.consRemove[#op.consRemove + 1] = { fileName = r.fileName, pos = r.pos }
    end
  end
  for i, a in ipairs(added) do
    if not usedAdd[i] then op.consAdd[#op.consAdd + 1] = conNet(a) end
  end

  self.lastRemoved = (self.lastRemoved or 0) + #op.edgesRemove + #op.consRemove + #op.consUpdate
    + #removed
  if silent or Infra.isEmpty(op) then return nil end
  -- Fehlersuche (0.5.24): was als Bauaktion hinausgeht
  self.log(string.format("[lanmp-bau] erfasst: %d Kanten neu, %d weg, %d Objekte neu, %d weg, %d Bauwerke neu, %d weg, %d Ausbau",
    #op.edgesAdd, #op.edgesRemove, #op.objectsAdd, #op.objectsRemove, #op.consAdd, #op.consRemove, #op.consUpdate))
  for i, e in ipairs(op.edgesAdd) do
    self.log(string.format("[lanmp-bau]   Kante %d: %s%s %s rt=%s spuren=%s %.1f/%.1f/%.1f -> %.1f/%.1f/%.1f", i,
      tostring(e.kind), e.town and " (Stadt)" or "", tostring(e.data and e.data.template), tostring(e.rt),
      tostring(type(e.lanes) == "table" and #e.lanes or "-"),
      e.p0.x, e.p0.y, e.p0.z or 0, e.p1.x, e.p1.y, e.p1.z or 0))
  end
  return op
end

-- Bereich, den eine Bau-Operation berührt (für das stille Nach-Einlesen).
function Infra.opArea(op)
  local pts = {}
  local function add(p) if p then pts[#pts + 1] = util.vec(p) end end
  for _, e in ipairs(op.edgesAdd or {}) do add(e.p0); add(e.p1) end
  for _, e in ipairs(op.edgesRemove or {}) do add(e.p0); add(e.p1) end
  for _, o in ipairs(op.objectsAdd or {}) do add(o.p0); add(o.p1) end
  for _, o in ipairs(op.objectsRemove or {}) do add(o.p0); add(o.p1) end
  for _, c in ipairs(op.consAdd or {}) do add(c.pos) end
  for _, c in ipairs(op.consRemove or {}) do add(c.pos) end
  for _, c in ipairs(op.consUpdate or {}) do add(c.pos); add(c.match and c.match.pos) end
  -- 0.5.28: Bäume/Steine (op.assets)
  if type(op.assets) == "table" then
    for _, a in ipairs(op.assets.add or {}) do
      for _, m in ipairs(a.models or {}) do add({ x = m.tf[13], y = m.tf[14], z = m.tf[15] }) end
    end
    for _, r in ipairs(op.assets.remove or {}) do add(r.pos) end
    if #pts > 0 then return util.boundingCircle(pts, 40) end
  end
  if #pts == 0 and type(op.terrain) == "table" and type(op.terrain.area) == "table" then
    local a = op.terrain.area
    if tonumber(a.x) and tonumber(a.y) then return { x = a.x, y = a.y, r = tonumber(a.r) or 600 } end
  end
  return util.boundingCircle(pts, 150)
end

-- Fingerabdruck der Infrastruktur für die Desync-Erkennung.
-- Zahlen werden mit Toleranz verglichen (Fließkomma), Texte exakt (Hash).
function Infra:fingerprint()
  local fp = { edges = 0, ex = 0, ey = 0, ez = 0, eh = 0, cons = 0, cx = 0, cy = 0, ch = 0, objs = 0, oh = 0 }
  for _, e in pairs(self.edges) do
    local r = e.rec
    fp.edges = fp.edges + 1
    fp.ex = fp.ex + r.p0.x + r.p1.x
    fp.ey = fp.ey + r.p0.y + r.p1.y
    fp.ez = fp.ez + (r.p0.z or 0) + (r.p1.z or 0)
    fp.eh = util.hashAdd(fp.eh, util.hash(tostring(r.kind) .. util.signature(r.data)))
  end
  for _, c in pairs(self.cons) do
    fp.cons = fp.cons + 1
    fp.cx = fp.cx + c.rec.pos.x
    fp.cy = fp.cy + c.rec.pos.y
    fp.ch = util.hashAdd(fp.ch, util.hash(tostring(c.rec.fileName) .. util.signature(c.rec.params)))
  end
  for _, o in pairs(self.objects) do
    fp.objs = fp.objs + 1
    fp.oh = util.hashAdd(fp.oh, util.hash(tostring(o.rec.model) .. tostring(o.rec.left) .. tostring(o.rec.oneWay)))
  end
  return fp
end

return Infra
