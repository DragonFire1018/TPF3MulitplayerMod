-- Fuhrpark und Linien des gemeinsamen Unternehmens: jeder Spieler darf alle
-- Fahrzeuge und Linien kaufen, ändern, umrüsten und verkaufen.
--
-- Lokale Entity-IDs sind pro Rechner verschieden. Deshalb bekommt jedes
-- Fahrzeug/jede Linie eine Netzwerk-ID ("NID"), z.B. "p2:v17". Das Präfix
-- nennt nur, wer sie angelegt hat (damit zwei Rechner nie dieselbe NID
-- vergeben). Jeder Rechner führt eine Zuordnung NID <-> lokale ID, die im
-- Spielstand gespeichert wird.

local util = require "/lanmp/util.lua"

local Fleet = {}
Fleet.__index = Fleet

local function stopsSig(stops)
  local t = {}
  for i, s in ipairs(stops or {}) do
    t[i] = { util.rvec(s.pos, 1), s.terminal or 0, s.cfg }
  end
  return t
end

local function lineSig(l)
  return util.signature({ l.name or "", stopsSig(l.stops), l.color })
end

-- Nur Modelle und Richtung: Ladeeinstellungen, Farbe und Kaufzeit gehen zwar
-- mit (für einen genauen Nachbau), ändern aber nicht die Erkennung.
local function configSig(cfg)
  local m = {}
  for i, p in ipairs((cfg or {}).models or {}) do m[i] = { p.model, p.reversed and true or false } end
  return util.signature(m)
end

function Fleet.new(api, log, store)
  local self = setmetatable({}, Fleet)
  self.api = api
  self.log = log or function() end
  self.store = store                -- persistente Tabelle (Teil des Spielstands)
  store.map = store.map or { v = {}, l = {} }
  store.counter = store.counter or {}
  self.rev = { v = {}, l = {} }     -- lokale ID -> NID
  for kind, m in pairs(store.map) do
    for nid, id in pairs(m) do self.rev[kind][id] = nid end
  end
  self.vehicles = {}                -- lokale ID -> letzter bekannter Zustand
  self.lines = {}
  self.playerId = "p1"
  -- Fremde Neuanlagen, deren Objekt hier (noch) keiner NID zugeordnet ist:
  -- taucht es später auf, gehört es zu dieser NID und ist keine eigene
  -- Aktion (sonst ginge es als neue Linie/neues Fahrzeug zurück – Echo).
  self.expect = { l = {}, v = {} }
  return self
end

local EXPECT_MAX = 64

-- Fremde Neuanlage vormerken (nid, Signatur)
function Fleet:expectAdd(kind, nid, sig)
  if not nid or self.store.map[kind][nid] then return end
  local list = self.expect[kind]
  for _, e in ipairs(list) do
    if e.nid == nid then e.sig = sig; return end
  end
  list[#list + 1] = { nid = nid, sig = sig }
  if #list > EXPECT_MAX then table.remove(list, 1) end
end

-- Vorgemerkte Neuanlage mit dieser Signatur? Dann ihre NID (und austragen).
function Fleet:takeExpected(kind, sig)
  local list = self.expect[kind]
  for i, e in ipairs(list) do
    if self.store.map[kind][e.nid] then
      -- inzwischen anders zugeordnet: nicht mehr erwartet
    elseif e.sig == sig then
      table.remove(list, i)
      return e.nid
    end
  end
  return nil
end

-- nur die Zusammenstellung: den Namen setzt ein eigener Befehl, der beim
-- ersten Einlesen womöglich noch nicht gewirkt hat
local function vehicleSig(_, config)
  return configSig(config)
end

-- Erwartung für eine Fremd-Aktion, falls sie ein Objekt anlegt
function Fleet:expectOp(op)
  if type(op) ~= "table" or not op.nid then return end
  if op.op == "line.add" then
    self:expectAdd("l", op.nid, lineSig({ name = op.name, stops = op.stops, color = op.color }))
  elseif op.op == "vehicle.add" then
    self:expectAdd("v", op.nid, vehicleSig(op.name, op.config))
  end
end

function Fleet:setPlayer(pid) self.playerId = pid end

function Fleet:mapNid(kind, nid, id)
  local old = self.store.map[kind][nid]
  if old then self.rev[kind][old] = nil end
  self.store.map[kind][nid] = id
  self.rev[kind][id] = nid
end

function Fleet:unmapNid(kind, nid)
  local id = self.store.map[kind][nid]
  if id then self.rev[kind][id] = nil end
  self.store.map[kind][nid] = nil
end

function Fleet:localId(kind, nid) return nid and self.store.map[kind][nid] end
function Fleet:nidOf(kind, id) return id and self.rev[kind][id] end

-- Neue, noch nicht vergebene NID. Der Zähler steckt im Spielstand; nach dem
-- Laden der Gastgeber-Karte kann er beim Mitspieler hinter bereits
-- vergebenen NIDs liegen – deshalb vergebene überspringen.
function Fleet:newNid(kind)
  local key = self.playerId .. kind
  local c = self.store.counter[key] or 0
  local nid
  repeat
    c = c + 1
    nid = string.format("%s:%s%d", self.playerId, kind, c)
  until self.store.map[kind][nid] == nil
  self.store.counter[key] = c
  return nid
end

-- Bestand ohne Senden übernehmen (Sitzungsstart). Unbekannte, bereits
-- existierende Objekte bekommen eine NID mit Präfix p1. Da beide Rechner vom
-- gleichen Spielstand starten, sind die IDs dort gleich -> gleiche NIDs.
function Fleet:baseline()
  for id, l in pairs(self.api.listLines() or {}) do
    if not self.rev.l[id] then self:mapNid("l", "p1:legacyL" .. id, id) end
    self.lines[id] = { rec = l, sig = lineSig(l) }
  end
  for id, v in pairs(self.api.listVehicles() or {}) do
    if not self.rev.v[id] then self:mapNid("v", "p1:legacyV" .. id, id) end
    self.vehicles[id] = { line = v.line, stop = v.stop, name = v.name, cfg = configSig(v.config), config = v.config }
  end
  -- Zuordnungen zu nicht mehr existierenden Objekten aufräumen
  for _, kind in ipairs({ "l", "v" }) do
    local cache = kind == "l" and self.lines or self.vehicles
    for nid, id in pairs(util.copy(self.store.map[kind])) do
      if not cache[id] then self:unmapNid(kind, nid) end
    end
  end
end

-- Lokale Änderungen erkennen. Gibt eine Liste von Operationen zurück.
function Fleet:scan()
  local ops = {}

  -- Linien zuerst (Fahrzeuge verweisen auf Linien)
  local nowL = self.api.listLines() or {}
  for id, l in pairs(nowL) do
    local known = self.lines[id]
    local sig = lineSig(l)
    if not known then
      local exp = self:takeExpected("l", sig)
      if exp then
        -- die Linie eines Mitspielers, die hier erst jetzt sichtbar wurde
        self:mapNid("l", exp, id)
        self.log("Fuhrpark: Linie " .. exp .. " eines Mitspielers ist jetzt da (keine eigene Aktion)")
      else
        local nid = self:newNid("l")
        self:mapNid("l", nid, id)
        ops[#ops + 1] = { op = "line.add", nid = nid, name = l.name, stops = l.stops, color = l.color }
      end
      self.lines[id] = { rec = l, sig = sig }
    elseif known.sig ~= sig then
      ops[#ops + 1] = { op = "line.update", nid = self:nidOf("l", id), name = l.name, stops = l.stops,
        color = l.color }
      self.lines[id] = { rec = l, sig = sig }
    end
  end
  for id in pairs(self.lines) do
    if not nowL[id] then
      local nid = self:nidOf("l", id)
      ops[#ops + 1] = { op = "line.remove", nid = nid }
      self:unmapNid("l", nid)
      self.lines[id] = nil
    end
  end

  -- Fahrzeuge
  local nowV = self.api.listVehicles() or {}
  for id, v in pairs(nowV) do
    local known = self.vehicles[id]
    local lineNid = self:nidOf("l", v.line)
    if not known then
      local exp = self:takeExpected("v", vehicleSig(v.name, v.config))
      if exp then
        self:mapNid("v", exp, id)
        self.log("Fuhrpark: Fahrzeug " .. exp .. " eines Mitspielers ist jetzt da (keine eigene Aktion)")
      else
        local nid = self:newNid("v")
        self:mapNid("v", nid, id)
        local det = self.api.vehicleDetails and self.api.vehicleDetails(id) or nil
        ops[#ops + 1] = { op = "vehicle.add", nid = nid, pos = v.pos, config = (det and det.config) or v.config,
          name = v.name, lineNid = lineNid, stop = v.stop, bought = v.bought,
          depot = det and det.depot or nil, carrier = det and det.carrier or nil }
      end
      self.vehicles[id] = { line = v.line, stop = v.stop, name = v.name, cfg = configSig(v.config), config = v.config }
    else
      local nid = self:nidOf("v", id)
      if known.line ~= v.line then
        ops[#ops + 1] = { op = "vehicle.setLine", nid = nid, lineNid = lineNid, stop = v.stop }
        known.line, known.stop = v.line, v.stop
      end
      local cfg = configSig(v.config)
      if known.cfg ~= cfg then
        local det = self.api.vehicleDetails and self.api.vehicleDetails(id) or nil
        ops[#ops + 1] = { op = "vehicle.config", nid = nid, config = (det and det.config) or v.config }
        known.cfg, known.config = cfg, v.config
      end
      if known.name ~= v.name then
        ops[#ops + 1] = { op = "vehicle.rename", nid = nid, name = v.name }
        known.name = v.name
      end
    end
  end
  for id in pairs(self.vehicles) do
    if not nowV[id] then
      local nid = self:nidOf("v", id)
      ops[#ops + 1] = { op = "vehicle.remove", nid = nid }
      self:unmapNid("v", nid)
      self.vehicles[id] = nil
    end
  end
  return ops
end

-- Fremd-Operation anwenden. done(ok, fehler) wird asynchron aufgerufen.
function Fleet:apply(op, done)
  local api = self.api
  local kind = op.op

  if kind == "line.add" then
    if self:localId("l", op.nid) then return done(true) end
    self:expectOp(op)
    api.createLine({ name = op.name, stops = op.stops, color = op.color }, function(ok, id, why)
      if ok and id then
        self:mapNid("l", op.nid, id)
        self:takeExpected("l", lineSig({ name = op.name, stops = op.stops, color = op.color }))
        local rec = { name = op.name, stops = op.stops, color = op.color }
        self.lines[id] = { rec = rec, sig = lineSig(rec) }
      end
      done(ok and id ~= nil, (not (ok and id ~= nil)) and
        ("Linie konnte nicht erstellt werden" .. (why and (": " .. why) or "")) or nil)
    end)

  elseif kind == "line.update" then
    local id = self:localId("l", op.nid)
    if not id then return done(false, "Linie unbekannt: " .. tostring(op.nid)) end
    local rec = { name = op.name, stops = op.stops, color = op.color }
    api.updateLine(id, rec, function(ok)
      if ok then self.lines[id] = { rec = rec, sig = lineSig(rec) } end
      done(ok, (not ok) and "Linie konnte nicht geändert werden" or nil)
    end)

  elseif kind == "line.remove" then
    local id = self:localId("l", op.nid)
    if not id then return done(true) end
    api.deleteLine(id, function(ok)
      self:unmapNid("l", op.nid)
      self.lines[id] = nil
      done(ok, (not ok) and "Linie konnte nicht gelöscht werden" or nil)
    end)

  elseif kind == "vehicle.add" then
    if self:localId("v", op.nid) then return done(true) end
    self:expectOp(op)
    api.buyVehicle({ pos = op.pos, config = op.config, name = op.name, depot = op.depot,
      carrier = op.carrier }, function(ok, vid, why)
      if not (ok and vid) then
        return done(false, "Fahrzeug konnte nicht gekauft werden" .. (why and (": " .. why) or ""))
      end
      self:mapNid("v", op.nid, vid)
      local state = { name = op.name, cfg = configSig(op.config), config = op.config }
      self.vehicles[vid] = state
      local lineId = self:localId("l", op.lineNid)
      if not lineId then return done(true) end
      api.setVehicleLine(vid, lineId, op.stop or 0, function(ok2)
        if ok2 then state.line, state.stop = lineId, op.stop end
        done(true)
      end)
    end)

  elseif kind == "vehicle.setLine" then
    local vid = self:localId("v", op.nid)
    if not vid then return done(false, "Fahrzeug unbekannt: " .. tostring(op.nid)) end
    local lineId = self:localId("l", op.lineNid)
    api.setVehicleLine(vid, lineId, op.stop or 0, function(ok)
      if ok and self.vehicles[vid] then
        self.vehicles[vid].line, self.vehicles[vid].stop = lineId, op.stop
      end
      done(ok, (not ok) and "Linienzuweisung fehlgeschlagen" or nil)
    end)

  elseif kind == "vehicle.config" then
    local vid = self:localId("v", op.nid)
    if not vid then return done(false, "Fahrzeug unbekannt: " .. tostring(op.nid)) end
    api.replaceVehicle(vid, op.config, function(ok)
      if ok and self.vehicles[vid] then
        self.vehicles[vid].cfg, self.vehicles[vid].config = configSig(op.config), op.config
      end
      done(ok, (not ok) and "Umrüstung fehlgeschlagen" or nil)
    end)

  elseif kind == "vehicle.rename" then
    local vid = self:localId("v", op.nid)
    if not vid then return done(false, "Fahrzeug unbekannt") end
    api.renameEntity(vid, op.name, function(ok)
      if self.vehicles[vid] then self.vehicles[vid].name = op.name end
      done(ok)
    end)

  elseif kind == "vehicle.remove" then
    local vid = self:localId("v", op.nid)
    if not vid then return done(true) end
    api.sellVehicle(vid, function(ok)
      self:unmapNid("v", op.nid)
      self.vehicles[vid] = nil
      done(ok, (not ok) and "Verkauf fehlgeschlagen" or nil)
    end)

  else
    done(false, "Unbekannte Fuhrpark-Operation " .. tostring(kind))
  end
end

-- Gleichtakt: eine Fremd-Aktion hat der Simulationsteil (engine_exec.lua)
-- ausgeführt. Dessen Zuordnung NID -> lokale ID übernehmen und den Zustand
-- der betroffenen Objekte neu lesen – sonst hielte scan() sie für eigene
-- Änderungen und schickte sie zurück. mapped = { v = {nid = id|false}, l = {…} }
function Fleet:noteApplied(op, mapped)
  if type(op) ~= "table" then return end
  mapped = type(mapped) == "table" and mapped or {}
  local kind = tostring(op.op)
  local isLine = kind:sub(1, 4) == "line"
  local k = isLine and "l" or "v"
  if op.lineNid and type(mapped.l) == "table" and mapped.l[op.lineNid] then
    self:mapNid("l", op.lineNid, mapped.l[op.lineNid])
  end
  if not op.nid then return end
  if kind == "line.remove" or kind == "vehicle.remove" then
    local old = self:localId(k, op.nid)
    self:unmapNid(k, op.nid)
    if old then
      if isLine then self.lines[old] = nil else self.vehicles[old] = nil end
    end
    return
  end
  local id = type(mapped[k]) == "table" and mapped[k][op.nid] or nil
  if id then self:mapNid(k, op.nid, id) end
  id = self:localId(k, op.nid)
  if not id then
    -- angelegt, aber (noch) nicht zuzuordnen: beim Auftauchen übernehmen
    self:expectOp(op)
    return
  end
  if isLine then
    local l = (self.api.listLines() or {})[id]
    if l then self.lines[id] = { rec = l, sig = lineSig(l) } end
  else
    local v = (self.api.listVehicles() or {})[id]
    if v then
      self.vehicles[id] = { line = v.line, stop = v.stop, name = v.name, cfg = configSig(v.config), config = v.config }
    end
  end
end

-- Lokale IDs der NIDs einer Fuhrpark-Aktion (für den Simulationsteil)
function Fleet:idsFor(op)
  local ids = { v = {}, l = {} }
  if type(op) ~= "table" then return ids end
  local k = tostring(op.op):sub(1, 4) == "line" and "l" or "v"
  if op.nid and self:localId(k, op.nid) then ids[k][op.nid] = self:localId(k, op.nid) end
  if op.lineNid and self:localId("l", op.lineNid) then ids.l[op.lineNid] = self:localId("l", op.lineNid) end
  return ids
end

function Fleet:count()
  local n = 0
  for _ in pairs(self.vehicles) do n = n + 1 end
  return n
end

-- Fingerabdruck für die Desync-Erkennung (nur Netzwerk-IDs, keine lokalen IDs)
function Fleet:fingerprint()
  local fp = { vehicles = 0, vh = 0, lines = 0, lh = 0, sx = 0, sy = 0 }
  for id, v in pairs(self.vehicles) do
    fp.vehicles = fp.vehicles + 1
    local s = tostring(self:nidOf("v", id)) .. "|" .. tostring(self:nidOf("l", v.line)) .. "|" .. tostring(v.cfg)
    fp.vh = util.hashAdd(fp.vh, util.hash(s))
  end
  for id, l in pairs(self.lines) do
    fp.lines = fp.lines + 1
    fp.lh = util.hashAdd(fp.lh, util.hash(tostring(self:nidOf("l", id)) .. "|" .. tostring(l.rec.name) ..
      "|" .. #(l.rec.stops or {})))
    for _, st in ipairs(l.rec.stops or {}) do
      fp.sx, fp.sy = fp.sx + st.pos.x, fp.sy + st.pos.y
    end
  end
  return fp
end

-- Positionen einiger Fahrzeuge (nach NID), um Abweichungen zu messen
function Fleet:positionSample(max)
  local all = self.api.listVehicles() or {}
  local nids = {}
  for id, v in pairs(all) do
    local nid = self:nidOf("v", id)
    if nid and v.pos then nids[#nids + 1] = { nid = nid, pos = v.pos } end
  end
  table.sort(nids, function(a, b) return a.nid < b.nid end)
  local res = {}
  for i = 1, math.min(#nids, max or 40) do
    res[nids[i].nid] = { math.floor(nids[i].pos.x * 10) / 10, math.floor(nids[i].pos.y * 10) / 10 }
  end
  return res
end

return Fleet
