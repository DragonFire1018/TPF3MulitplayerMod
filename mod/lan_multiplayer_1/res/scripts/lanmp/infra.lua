-- Gemeinsame Infrastruktur: Gleise, Straßen, Bahnhöfe, Depots, Häfen, Flughäfen.
--
-- Prinzip: Die Mod hält einen Cache aller vom Spieler gebauten Kanten
-- (Gleis/Straße) und Konstruktionen. Nach jeder Bauaktion (oder periodisch im
-- Kamerabereich) wird ein Bereich neu eingelesen und mit dem Cache verglichen.
-- Die Differenz ist die lokale Änderung, die an die Mitspieler geht.
--
-- Lokale Entity-IDs unterscheiden sich zwischen den Rechnern. Infrastruktur
-- wird deshalb über die POSITION identifiziert (mit Toleranz), nicht über IDs.

local util = require "lanmp/util"

local Infra = {}
Infra.__index = Infra

local function midpoint(e)
  return { x = (e.p0.x + e.p1.x) / 2, y = (e.p0.y + e.p1.y) / 2, z = ((e.p0.z or 0) + (e.p1.z or 0)) / 2 }
end

local function edgeSig(e)
  return util.signature({ util.rvec(e.p0), util.rvec(e.p1), util.rvec(e.t0 or { x = 0, y = 0, z = 0 }),
    util.rvec(e.t1 or { x = 0, y = 0, z = 0 }), e.kind, e.data })
end

local function conSig(c)
  return util.signature({ c.fileName, util.rvec(c.pos), c.params })
end

-- Netzwerk-Darstellung (ohne lokale ID)
local function edgeNet(e)
  return { p0 = e.p0, p1 = e.p1, t0 = e.t0, t1 = e.t1, kind = e.kind, data = e.data }
end

local function conNet(c)
  return { fileName = c.fileName, params = c.params, transf = c.transf, pos = c.pos, name = c.name }
end

function Infra.new(api, log)
  local self = setmetatable({}, Infra)
  self.api = api
  self.log = log or function() end
  self.edges = {}  -- lokale ID -> { rec, sig }
  self.cons = {}
  self.scanned = false
  return self
end

function Infra:storeEdge(e) self.edges[e.id] = { rec = e, sig = edgeSig(e) } end
function Infra:storeCon(c) self.cons[c.id] = { rec = c, sig = conSig(c) } end

-- Komplettes Einlesen beim Sitzungsstart (still, ohne zu senden).
function Infra:fullScan()
  self.edges, self.cons = {}, {}
  local world = { x = 0, y = 0, r = 1e9 }
  for _, e in ipairs(self.api.getEdgesInArea(world) or {}) do
    if e.owned ~= false then self:storeEdge(e) end
  end
  for _, c in ipairs(self.api.getConstructionsInArea(world) or {}) do
    if c.owned ~= false then self:storeCon(c) end
  end
  self.scanned = true
  self.log(string.format("Infrastruktur eingelesen: %d Kanten, %d Konstruktionen",
    util.count(self.edges), util.count(self.cons)))
end

-- Bereich neu einlesen. Gibt eine Bau-Operation (oder nil) zurück.
-- silent=true: nur Cache aktualisieren (z.B. nach Anwenden einer Fremd-Operation).
function Infra:scanArea(area, silent)
  local api = self.api
  local op = { edgesAdd = {}, edgesRemove = {}, consAdd = {}, consRemove = {}, consUpdate = {} }

  -- Kanten ------------------------------------------------------------------
  local seen = {}
  for _, e in ipairs(api.getEdgesInArea(area) or {}) do
    if e.owned ~= false then
      seen[e.id] = true
      local old = self.edges[e.id]
      local sig = edgeSig(e)
      if not old then
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
      elseif old.sig ~= sig then
        op.edgesRemove[#op.edgesRemove + 1] = { p0 = old.rec.p0, p1 = old.rec.p1, kind = old.rec.kind }
        op.edgesAdd[#op.edgesAdd + 1] = edgeNet(e)
      end
      self.edges[e.id] = { rec = e, sig = sig }
    end
  end
  for id, entry in pairs(self.edges) do
    if not seen[id] and (util.inCircle(entry.rec.p0, area) or util.inCircle(entry.rec.p1, area)
        or util.inCircle(midpoint(entry.rec), area)) then
      if not api.entityExists(id) then
        op.edgesRemove[#op.edgesRemove + 1] = { p0 = entry.rec.p0, p1 = entry.rec.p1, kind = entry.rec.kind }
        self.edges[id] = nil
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

  if silent then return nil end
  if #op.edgesAdd + #op.edgesRemove + #op.consAdd + #op.consRemove + #op.consUpdate == 0 then
    return nil
  end
  return op
end

-- Bereich, den eine Bau-Operation berührt (für das stille Nach-Einlesen).
function Infra.opArea(op)
  local pts = {}
  local function add(p) if p then pts[#pts + 1] = util.vec(p) end end
  for _, e in ipairs(op.edgesAdd or {}) do add(e.p0); add(e.p1) end
  for _, e in ipairs(op.edgesRemove or {}) do add(e.p0); add(e.p1) end
  for _, c in ipairs(op.consAdd or {}) do add(c.pos) end
  for _, c in ipairs(op.consRemove or {}) do add(c.pos) end
  for _, c in ipairs(op.consUpdate or {}) do add(c.pos); add(c.match and c.match.pos) end
  return util.boundingCircle(pts, 150)
end

-- Grobe Prüfsumme über die Infrastruktur (Diagnose: sind beide Welten gleich?)
function Infra:checksum()
  local n, sx, sy = 0, 0, 0
  for _, e in pairs(self.edges) do
    n = n + 1
    sx = sx + util.round(e.rec.p0.x + e.rec.p1.x, 1)
    sy = sy + util.round(e.rec.p0.y + e.rec.p1.y, 1)
  end
  local c = 0
  for _, k in pairs(self.cons) do
    c = c + 1
    sx = sx + util.round(k.rec.pos.x, 1)
  end
  return string.format("%d/%d/%d/%d", n, c, math.floor(sx) % 100000, math.floor(sy) % 100000)
end

return Infra
