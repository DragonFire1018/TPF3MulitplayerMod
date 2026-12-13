-- Fuhrpark und Linien: jedes Fahrzeug und jede Linie gehört einer Firma (Spieler).
--
-- Lokale Entity-IDs sind pro Rechner verschieden. Deshalb bekommt jedes
-- Fahrzeug/jede Linie eine Netzwerk-ID ("NID"), z.B. "p2:v17". Das Präfix ist
-- der Besitzer. Jeder Rechner führt eine Zuordnung NID <-> lokale ID, die im
-- Spielstand gespeichert wird.

local util = require "lanmp/util"

local Fleet = {}
Fleet.__index = Fleet

local function stopsSig(stops)
  local t = {}
  for i, s in ipairs(stops or {}) do
    t[i] = { util.rvec(s.pos, 1), s.terminal or 0 }
  end
  return t
end

local function lineSig(l)
  return util.signature({ l.name or "", stopsSig(l.stops) })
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
  self.warnings = {}
  return self
end

function Fleet:setPlayer(pid) self.playerId = pid end

function Fleet.ownerOf(nid)
  return type(nid) == "string" and nid:match("^([^:]+):") or nil
end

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

function Fleet:newNid(kind)
  local c = (self.store.counter[self.playerId .. kind] or 0) + 1
  self.store.counter[self.playerId .. kind] = c
  return string.format("%s:%s%d", self.playerId, kind, c)
end

function Fleet:warn(msg)
  self.warnings[#self.warnings + 1] = msg
  self.log("WARNUNG: " .. msg)
end

-- Bestand ohne Senden übernehmen (Sitzungsstart). Unbekannte, bereits
-- existierende Objekte gehören dem Gastgeber (p1). Da beide Rechner vom
-- gleichen Spielstand starten, sind die IDs dort gleich -> gleiche NIDs.
function Fleet:baseline()
  for id, l in pairs(self.api.listLines() or {}) do
    if not self.rev.l[id] then self:mapNid("l", "p1:legacyL" .. id, id) end
    self.lines[id] = { rec = l, sig = lineSig(l) }
  end
  for id, v in pairs(self.api.listVehicles() or {}) do
    if not self.rev.v[id] then self:mapNid("v", "p1:legacyV" .. id, id) end
    self.vehicles[id] = { line = v.line, stop = v.stop, name = v.name }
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
  local me = self.playerId

  -- Linien zuerst (Fahrzeuge verweisen auf Linien)
  local nowL = self.api.listLines() or {}
  for id, l in pairs(nowL) do
    local known = self.lines[id]
    local sig = lineSig(l)
    if not known then
      local nid = self:newNid("l")
      self:mapNid("l", nid, id)
      ops[#ops + 1] = { op = "line.add", nid = nid, name = l.name, stops = l.stops, color = l.color }
      self.lines[id] = { rec = l, sig = sig }
    elseif known.sig ~= sig then
      local nid = self:nidOf("l", id)
      if Fleet.ownerOf(nid) ~= me then
        self:warn("Linie '" .. tostring(l.name) .. "' gehört " .. tostring(Fleet.ownerOf(nid)) ..
          " – Änderung wird rückgängig gemacht.")
        self.api.updateLine(id, known.rec, function() end)
      else
        ops[#ops + 1] = { op = "line.update", nid = nid, name = l.name, stops = l.stops, color = l.color }
        self.lines[id] = { rec = l, sig = sig }
      end
    end
  end
  for id, known in pairs(self.lines) do
    if not nowL[id] then
      local nid = self:nidOf("l", id)
      if Fleet.ownerOf(nid) ~= me then
        self:warn("Fremde Linie '" .. tostring(known.rec.name) .. "' wurde gelöscht (Regelverstoß).")
      end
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
      local nid = self:newNid("v")
      self:mapNid("v", nid, id)
      ops[#ops + 1] = { op = "vehicle.add", nid = nid, pos = v.pos, config = v.config,
        name = v.name, lineNid = lineNid, stop = v.stop }
      self.vehicles[id] = { line = v.line, stop = v.stop, name = v.name }
    else
      local nid = self:nidOf("v", id)
      local foreign = Fleet.ownerOf(nid) ~= me
      if known.line ~= v.line then
        if foreign then
          self:warn("Fahrzeug '" .. tostring(v.name) .. "' gehört " .. tostring(Fleet.ownerOf(nid)) ..
            " – Linienänderung wird rückgängig gemacht.")
          if known.line then self.api.setVehicleLine(id, known.line, known.stop or 0, function() end) end
        else
          ops[#ops + 1] = { op = "vehicle.setLine", nid = nid, lineNid = lineNid, stop = v.stop }
          known.line, known.stop = v.line, v.stop
        end
      end
      if known.name ~= v.name then
        if foreign then
          self.api.renameEntity(id, known.name or "", function() end)
        else
          ops[#ops + 1] = { op = "vehicle.rename", nid = nid, name = v.name }
          known.name = v.name
        end
      end
    end
  end
  for id in pairs(self.vehicles) do
    if not nowV[id] then
      local nid = self:nidOf("v", id)
      if Fleet.ownerOf(nid) ~= me then
        self:warn("Fremdes Fahrzeug " .. tostring(nid) .. " wurde verkauft (Regelverstoß).")
      end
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
    api.createLine({ name = op.name, stops = op.stops, color = op.color }, function(ok, id)
      if ok and id then
        self:mapNid("l", op.nid, id)
        local rec = { name = op.name, stops = op.stops, color = op.color }
        self.lines[id] = { rec = rec, sig = lineSig(rec) }
      end
      done(ok and id ~= nil, ok and nil or "Linie konnte nicht erstellt werden")
    end)

  elseif kind == "line.update" then
    local id = self:localId("l", op.nid)
    if not id then return done(false, "Linie unbekannt: " .. tostring(op.nid)) end
    local rec = { name = op.name, stops = op.stops, color = op.color }
    api.updateLine(id, rec, function(ok)
      if ok then self.lines[id] = { rec = rec, sig = lineSig(rec) } end
      done(ok, ok and nil or "Linie konnte nicht geändert werden")
    end)

  elseif kind == "line.remove" then
    local id = self:localId("l", op.nid)
    if not id then return done(true) end
    api.deleteLine(id, function(ok)
      self:unmapNid("l", op.nid)
      self.lines[id] = nil
      done(ok, ok and nil or "Linie konnte nicht gelöscht werden")
    end)

  elseif kind == "vehicle.add" then
    if self:localId("v", op.nid) then return done(true) end
    api.buyVehicle({ pos = op.pos, config = op.config, name = op.name }, function(ok, vid)
      if not (ok and vid) then return done(false, "Fahrzeug konnte nicht gekauft werden") end
      self:mapNid("v", op.nid, vid)
      local state = { name = op.name }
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
      done(ok, ok and nil or "Linienzuweisung fehlgeschlagen")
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
      done(ok, ok and nil or "Verkauf fehlgeschlagen")
    end)

  else
    done(false, "Unbekannte Fuhrpark-Operation " .. tostring(kind))
  end
end

-- Fahrzeuge je Besitzer zählen (für Anzeige und Kostenaufteilung)
function Fleet:countByOwner()
  local res = {}
  for id in pairs(self.vehicles) do
    local o = Fleet.ownerOf(self:nidOf("v", id)) or "?"
    res[o] = (res[o] or 0) + 1
  end
  return res
end

function Fleet:lineOwner(lineId) return Fleet.ownerOf(self:nidOf("l", lineId)) end
function Fleet:vehicleOwner(vid) return Fleet.ownerOf(self:nidOf("v", vid)) end

return Fleet
