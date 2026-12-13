-- ============================================================================
-- SPIEL-ADAPTER: die EINZIGE Datei, die die Spiel-API (api.*, game.*) benutzt.
-- ============================================================================
--
-- Grundlage ist die Lua-API der Transport-Fever-Reihe (api.engine, api.cmd,
-- api.type, api.res, game.interface, game.gui), wie sie TF2 dokumentiert und
-- TF3 übernimmt. Jede Funktion ist mit pcall abgesichert und meldet in der
-- Diagnose, ob sie funktioniert. Weicht eine TF3-Version ab, muss NUR diese
-- Datei angepasst werden – der Rest der Mod (Netzwerk, Abgleich, Firmen,
-- Eigentum) bleibt gleich.
--
-- Schnittstelle (alle Positionen als { x=, y=, z= }):
--   clock()                         Echtzeit in Sekunden (monoton)
--   wallClock()                     Unix-Zeit
--   getGameTime() / getGameSpeed() / setGameSpeed(s) / getMoney()
--   getCamera() / setCamera(cam) / getCursorPos()
--   getEdgesInArea(area) / getConstructionsInArea(area) / entityExists(id)
--   applyBuild(op, cb(ok, err))
--   listVehicles() / listLines()
--   buyVehicle(rec, cb(ok, id)) / sellVehicle(id, cb) / setVehicleLine(v, l, stop, cb)
--   renameEntity(id, name, cb) / createLine(rec, cb(ok, id)) / updateLine(id, rec, cb)
--   deleteLine(id, cb)
--   replaceVehicle(id, config, cb)
--   isTerrainTool(id, name, param) / captureTerrain(area) / applyTerrain(data, cb)
--   setMarker(id, pos, r, color, filled) / clearMarker(id)
--   eventArea(id, name, param) / persist(tbl) / saveGame(name) / getModDir() / log(msg)
--   diagnose() -> Liste { name, ok, info }

local A = {}

local unpackFn = unpack or table.unpack

local diag = {}
local function note(name, ok, info)
  local d = diag[name]
  if not d then
    d = { name = name, ok = ok, info = info, calls = 0 }
    diag[name] = d
  end
  d.calls = d.calls + 1
  if ok == false or d.ok == nil then d.ok = ok; d.info = info end
end

-- pcall-Hülle: liefert Ergebnis oder nil, protokolliert Fehler einmalig.
local function try(name, fn, ...)
  local res = { pcall(fn, ...) }
  if res[1] then
    note(name, true)
    return unpackFn(res, 2)
  end
  note(name, false, tostring(res[2]))
  return nil
end

local CT = function(n) return api.type.ComponentType[n] end
local function comp(id, n)
  if not id or id < 0 then return nil end
  local ok, c = pcall(api.engine.getComponent, id, CT(n))
  if ok then return c end
  return nil
end

local function vec(p)
  if not p then return nil end
  if type(p) == "table" and p[1] then return { x = p[1], y = p[2], z = p[3] or 0 } end
  return { x = p.x, y = p.y, z = p.z or 0 }
end

-- Engine-Listen (userdata) in Lua-Tabellen umwandeln
local function list(x)
  local r = {}
  if x == nil then return r end
  local ok = pcall(function() for _, v in ipairs(x) do r[#r + 1] = v end end)
  if not ok or (#r == 0 and type(x) ~= "table") then
    r = {}
    pcall(function() for i = 1, #x do r[#r + 1] = x[i] end end)
  end
  return r
end

-- Zeit ------------------------------------------------------------------------

local lastSec, lastClk
function A.clock()
  local s, c = os.time(), os.clock()
  if s ~= lastSec then lastSec, lastClk = s, c end
  return s + math.min(math.max(c - lastClk, 0), 0.999)
end

function A.wallClock() return os.time() end

function A.getGameTime()
  local t = try("getGameTime", function()
    local gt = api.engine.getComponent(api.engine.util.getWorld(), CT("GAME_TIME"))
    return gt.gameTime / 1000
  end)
  if t then return t end
  t = try("getGameTime(interface)", function() return game.interface.getGameTime().time end)
  return t or 0
end

function A.getGameSpeed()
  local s = try("getGameSpeed", function() return game.gui.getGameSpeed() end)
  if s == nil then s = try("getGameSpeed(interface)", function() return game.interface.getGameSpeed() end) end
  return s or 1
end

function A.setGameSpeed(s)
  if try("setGameSpeed", function() game.gui.setGameSpeed(s); return true end) then return end
  if try("setGameSpeed(cmd)", function() api.cmd.sendCommand(api.cmd.make.setGameSpeed(s)); return true end) then return end
  try("setGameSpeed(interface)", function() game.interface.setGameSpeed(s) end)
end

local function player()
  return try("getPlayer", function() return game.interface.getPlayer() end)
end

function A.getMoney()
  local m = try("getMoney", function()
    local p = game.interface.getPlayer()
    return game.interface.getEntity(p).balance
  end)
  if m == nil then
    m = try("getMoney(component)", function()
      return api.engine.getComponent(game.interface.getPlayer(), CT("ACCOUNT")).balance
    end)
  end
  return m or 0
end

-- Kamera / Maus -------------------------------------------------------------------

function A.getCamera()
  return try("getCamera", function()
    local c = game.gui.getCamera()
    if c[1] then return { x = c[1], y = c[2], dist = c[3], angle = c[4], pitch = c[5] } end
    return { x = c.x, y = c.y, dist = c.dist or c.distance, angle = c.angle, pitch = c.pitch }
  end)
end

function A.setCamera(cam)
  try("setCamera", function()
    game.gui.setCamera({ cam.x, cam.y, cam.dist or 400, cam.angle or 0, cam.pitch or 0.6 })
  end)
end

function A.getCursorPos()
  return try("getCursorPos", function()
    local p = game.gui.getTerrainPos()
    if not p then return nil end
    return vec(p)
  end)
end

-- Infrastruktur lesen --------------------------------------------------------------

local function entitiesInArea(area, typ)
  return try("getEntities(" .. typ .. ")", function()
    return game.interface.getEntities({ pos = { area.x, area.y }, radius = area.r }, { type = typ, includeData = false })
  end) or {}
end

local transfToList
local function transfToListLate(t) return transfToList(t) end

local function edgeConstruction(id)
  local ok, c = pcall(function()
    return api.engine.system.streetConnectorSystem.getConstructionEntityForEdge(id)
  end)
  if ok and c and c >= 0 then return c end
  return nil
end

local function readEdge(id)
  local e = comp(id, "BASE_EDGE")
  if not e then return nil end
  local n0, n1 = comp(e.node0, "BASE_NODE"), comp(e.node1, "BASE_NODE")
  if not (n0 and n1) then return nil end
  local rec = {
    id = id, p0 = vec(n0.position), p1 = vec(n1.position),
    t0 = vec(e.tangent0), t1 = vec(e.tangent1),
    owned = comp(id, "PLAYER_OWNED") ~= nil,
  }
  local tr = comp(id, "BASE_EDGE_TRACK")
  if tr then
    rec.kind = "TRACK"
    rec.data = { trackType = api.res.trackTypeRep.getName(tr.trackType), catenary = tr.catenary and true or false }
  else
    local st = comp(id, "BASE_EDGE_STREET")
    rec.kind = "STREET"
    rec.data = st and {
      streetType = api.res.streetTypeRep.getName(st.streetType),
      hasBus = st.hasBus and true or false,
      tramTrackType = st.tramTrackType,
    } or {}
  end
  -- Brücke / Tunnel
  pcall(function()
    if e.type == 1 then
      rec.data.bridge = api.res.bridgeTypeRep.getName(e.typeIndex)
    elseif e.type == 2 then
      rec.data.tunnel = api.res.tunnelTypeRep.getName(e.typeIndex)
    end
  end)
  -- Kanten-Objekte: Signale, Wegpunkte, Haltestellen am Straßenrand
  rec.objects = {}
  pcall(function()
    local p0, p1 = rec.p0, rec.p1
    local len2 = (p1.x - p0.x) ^ 2 + (p1.y - p0.y) ^ 2
    for _, o in ipairs(list(e.objects)) do
      local oid, side = o[1], o[2]
      local ok, obj = pcall(function()
        local mil = comp(oid, "MODEL_INSTANCE_LIST")
        local inst = mil and list(mil.fatInstances)[1]
        local model = inst and api.res.modelRep.getName(inst.modelId)
        local tf = inst and transfToListLate(inst.transf) or {}
        local px, py = tf[13] or p0.x, tf[14] or p0.y
        local param = len2 > 0 and (((px - p0.x) * (p1.x - p0.x) + (py - p0.y) * (p1.y - p0.y)) / len2) or 0.5
        local sl = comp(oid, "SIGNAL_LIST")
        local sig = sl and list(sl.signals)[1]
        return {
          entity = oid, model = model, param = math.max(0, math.min(1, param)),
          left = side == 1 or side == true,
          kind = sig and ((sig.type == 2) and "WAYPOINT" or "SIGNAL") or "OBJECT",
          oneWay = sig and sig.type == 1 or false,
        }
      end)
      if ok and obj and obj.model then rec.objects[#rec.objects + 1] = obj end
    end
  end)
  return rec
end

function A.getEdgesInArea(area)
  local res = {}
  for _, id in ipairs(entitiesInArea(area, "BASE_EDGE")) do
    if not edgeConstruction(id) then   -- Kanten in Bahnhöfen gehören zur Konstruktion
      local ok, rec = pcall(readEdge, id)
      if ok and rec then res[#res + 1] = rec else note("readEdge", ok and true or false, rec) end
    end
  end
  return res
end

transfToList = function(t)
  local r = {}
  local ok = pcall(function() for i = 1, 16 do r[i] = t[i] end end)
  if ok and r[16] then return r end
  r = {}
  pcall(function()
    local cols = { t.cols and t:cols(0), t.cols and t:cols(1), t.cols and t:cols(2), t.cols and t:cols(3) }
    for c = 1, 4 do for k = 1, 4 do r[#r + 1] = cols[c][k] end end
  end)
  return r
end

local function plainParams(p)
  -- Parameter von Konstruktionen sind einfache Werte/Tabellen; userdata wird ausgelassen.
  local function conv(v, depth)
    local t = type(v)
    if t == "number" or t == "string" or t == "boolean" then return v end
    if t == "table" and depth < 6 then
      local r = {}
      for k, x in pairs(v) do
        if k ~= "seed" then r[k] = conv(x, depth + 1) end
      end
      return r
    end
    return nil
  end
  return conv(p, 0) or {}
end

function A.getConstructionsInArea(area)
  local res = {}
  for _, id in ipairs(entitiesInArea(area, "CONSTRUCTION")) do
    local ok, rec = pcall(function()
      local c = comp(id, "CONSTRUCTION")
      if not c then return nil end
      -- Nur vom Spieler gebaute Konstruktionen und Assets (keine Städte, Industrien)
      local isAsset = type(c.fileName) == "string" and c.fileName:match("^asset/") ~= nil
      if comp(id, "PLAYER_OWNED") == nil and not isAsset then return nil end
      local tf = transfToList(c.transf)
      local nameC = comp(id, "NAME")
      return {
        id = id, fileName = c.fileName, params = plainParams(c.params), transf = tf,
        pos = { x = tf[13] or 0, y = tf[14] or 0, z = tf[15] or 0 },
        name = nameC and nameC.name or nil,
      }
    end)
    if ok and rec then res[#res + 1] = rec elseif not ok then note("readConstruction", false, rec) end
  end
  return res
end

function A.entityExists(id)
  local ok, r = pcall(function() return api.engine.entityExists(id) end)
  if ok then return r end
  ok, r = pcall(function() return game.interface.getEntity(id) ~= nil end)
  return ok and r or false
end

-- Infrastruktur bauen --------------------------------------------------------------

local SNAP = 0.5   -- m: Endpunkte so nah an einem bestehenden Knoten werden verbunden

local function findNode(pos, exclude)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = 5 }, "BASE_NODE")) do
    if not exclude[id] then
      local n = comp(id, "BASE_NODE")
      if n then
        local p = vec(n.position)
        local d = math.sqrt((p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2 + (p.z - pos.z) ^ 2)
        if d <= SNAP and (not bestD or d < bestD) then best, bestD = id, d end
      end
    end
  end
  return best
end

local function findEdge(p0, p1)
  local mid = { x = (p0.x + p1.x) / 2, y = (p0.y + p1.y) / 2, r = 20 + math.sqrt((p0.x - p1.x) ^ 2 + (p0.y - p1.y) ^ 2) / 2 }
  for _, id in ipairs(entitiesInArea(mid, "BASE_EDGE")) do
    local r = readEdge(id)
    if r then
      local function near(a, b) return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs(a.z - b.z) < 1.0 end
      if (near(r.p0, p0) and near(r.p1, p1)) or (near(r.p0, p1) and near(r.p1, p0)) then return id end
    end
  end
  return nil
end

local function findConstruction(pos, fileName)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = 10 }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    if c then
      local tf = transfToList(c.transf)
      local d = math.abs((tf[13] or 0) - pos.x) + math.abs((tf[14] or 0) - pos.y)
      if d < 2 and (not bestD or d < bestD) and (not fileName or c.fileName == fileName or d < 0.5) then
        best, bestD = id, d
      end
    end
  end
  return best
end

local function v3(p) return api.type.Vec3f.new(p.x, p.y, p.z or 0) end

local function makeEdge(e, entityId, node0, node1)
  local seg = api.type.SegmentAndEntity.new()
  seg.entity = entityId
  seg.comp.node0 = node0
  seg.comp.node1 = node1
  seg.comp.tangent0 = v3(e.t0)
  seg.comp.tangent1 = v3(e.t1)
  seg.playerOwned = { player = game.interface.getPlayer() }
  if e.kind == "TRACK" then
    seg.type = 1
    seg.trackEdge.trackType = api.res.trackTypeRep.find(e.data.trackType)
    seg.trackEdge.catenary = e.data.catenary and true or false
  else
    seg.type = 0
    seg.streetEdge.streetType = api.res.streetTypeRep.find(e.data.streetType)
    seg.streetEdge.hasBus = e.data.hasBus and true or false
    if e.data.tramTrackType then seg.streetEdge.tramTrackType = e.data.tramTrackType end
  end
  if e.data.bridge then
    seg.comp.type = 1
    seg.comp.typeIndex = api.res.bridgeTypeRep.find(e.data.bridge)
  elseif e.data.tunnel then
    seg.comp.type = 2
    seg.comp.typeIndex = api.res.tunnelTypeRep.find(e.data.tunnel)
  end
  return seg
end

local function near(a, b, tol)
  return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs((a.z or 0) - (b.z or 0)) < (tol or 1.0)
end

-- Objekt-Parameter (normalisiert auf o.p0 -> o.p1) auf die echte Kantenrichtung umrechnen
local function objectOnEdge(o, edgeRec)
  if near(edgeRec.p0, o.p0) then return o.param, o.left end
  return 1 - o.param, not o.left
end

local function mat4(t)
  local m = api.type.Mat4f.new(
    api.type.Vec4f.new(t[1], t[2], t[3], t[4]), api.type.Vec4f.new(t[5], t[6], t[7], t[8]),
    api.type.Vec4f.new(t[9], t[10], t[11], t[12]), api.type.Vec4f.new(t[13], t[14], t[15], t[16]))
  return m
end

local function sendProposal(proposal, cb)
  local cmd = api.cmd.make.buildProposal(proposal, api.type.Context:new(), true)
  api.cmd.sendCommand(cmd, function(res, success)
    cb(success and true or false, success and nil or "Bauvorschlag abgelehnt")
  end)
end

function A.applyBuild(op, cb)
  local ok, err = pcall(function()
    local proposal = api.type.SimpleProposal.new()
    local removedEdges, removedEdgeSet = {}, {}
    for _, r in ipairs(op.edgesRemove or {}) do
      local id = findEdge(r.p0, r.p1)
      if id and not removedEdgeSet[id] then
        removedEdgeSet[id] = true
        removedEdges[#removedEdges + 1] = id
      end
    end
    for i, id in ipairs(removedEdges) do proposal.streetProposal.edgesToRemove[i] = id end

    -- Knoten: bestehende wiederverwenden, neue (negative IDs) innerhalb des
    -- Vorschlags nach Position zusammenfassen
    local nextId = -1
    local newNodes = {}
    local function nodeFor(p)
      local key = string.format("%.1f/%.1f/%.1f", p.x, p.y, p.z or 0)
      if newNodes[key] then return newNodes[key] end
      local existing = findNode(p, {})
      if existing then return existing end
      local n = api.type.NodeAndEntity.new()
      n.entity = nextId
      n.comp.position = v3(p)
      proposal.streetProposal.nodesToAdd[#proposal.streetProposal.nodesToAdd + 1] = n
      newNodes[key] = nextId
      nextId = nextId - 1
      return newNodes[key]
    end
    local i = 0
    local newEdges = {}   -- Endpunkt-Schlüssel -> neue (negative) Entity-ID
    local function ekey(p0, p1)
      local a = string.format("%.0f,%.0f,%.0f", p0.x, p0.y, p0.z or 0)
      local b = string.format("%.0f,%.0f,%.0f", p1.x, p1.y, p1.z or 0)
      if b < a then a, b = b, a end
      return a .. "|" .. b
    end
    for _, e in ipairs(op.edgesAdd or {}) do
      -- Sicherheitsnetz: existiert die Kante schon (z.B. doppelt zugestellt), nicht erneut bauen
      local existing = findEdge(e.p0, e.p1)
      if not existing or removedEdgeSet[existing] then
        local n0, n1 = nodeFor(e.p0), nodeFor(e.p1)
        i = i + 1
        proposal.streetProposal.edgesToAdd[i] = makeEdge(e, nextId, n0, n1)
        newEdges[ekey(e.p0, e.p1)] = { id = nextId, rec = e }
        nextId = nextId - 1
      end
    end

    -- Kanten-Objekte (Signale, Wegpunkte)
    local objRemove, objAdd = 0, 0
    for _, o in ipairs(op.objectsRemove or {}) do
      local eid = findEdge(o.p0, o.p1)
      local rec = eid and readEdge(eid)
      if rec then
        local param, left = objectOnEdge(o, rec)
        for _, x in ipairs(rec.objects or {}) do
          if x.model == o.model and math.abs(x.param - param) < 0.03 and x.left == left then
            objRemove = objRemove + 1
            proposal.streetProposal.edgeObjectsToRemove[objRemove] = x.entity
          end
        end
      end
    end
    for _, o in ipairs(op.objectsAdd or {}) do
      local target, rec = nil, nil
      local ne = newEdges[ekey(o.p0, o.p1)]
      if ne then
        target, rec = ne.id, ne.rec
      else
        target = findEdge(o.p0, o.p1)
        rec = target and readEdge(target)
      end
      if target and rec then
        local param, left = objectOnEdge(o, rec)
        local eo = api.type.SimpleStreetProposal.EdgeObject.new()
        eo.edgeEntity = target
        eo.param = param
        eo.left = left
        eo.oneWay = o.oneWay and true or false
        eo.model = o.model
        eo.playerEntity = game.interface.getPlayer()
        objAdd = objAdd + 1
        proposal.streetProposal.edgeObjectsToAdd[objAdd] = eo
      end
    end

    -- Konstruktionen
    local toRemove = {}
    for _, c in ipairs(op.consRemove or {}) do
      local id = findConstruction(c.pos, c.fileName)
      if id then toRemove[#toRemove + 1] = id end
    end
    for k, id in ipairs(toRemove) do proposal.constructionsToRemove[k] = id end
    for k, c in ipairs(op.consAdd or {}) do
      local ce = api.type.SimpleProposal.ConstructionEntity.new()
      ce.fileName = c.fileName
      ce.params = c.params
      ce.transf = mat4(c.transf)
      ce.playerEntity = game.interface.getPlayer()
      if c.name then ce.name = c.name end
      proposal.constructionsToAdd[k] = ce
    end

    local updates = op.consUpdate or {}
    local hasProposal = #removedEdges + i + #toRemove + #(op.consAdd or {}) + objAdd + objRemove > 0
    local function doUpdates()
      for _, u in ipairs(updates) do
        local id = findConstruction(u.match.pos, u.match.fileName)
        if id then
          try("upgradeConstruction", function()
            game.interface.upgradeConstruction(id, u.fileName, u.params)
          end)
        end
      end
    end
    if hasProposal then
      sendProposal(proposal, function(success, e)
        doUpdates()
        cb(success, e)
      end)
    else
      doUpdates()
      cb(true)
    end
  end)
  note("applyBuild", ok, err)
  if not ok then cb(false, tostring(err)) end
end

-- Fahrzeuge -----------------------------------------------------------------------

local function vehicleModels(tvc)
  local models = {}
  for _, part in ipairs(list(tvc.vehicles)) do
    models[#models + 1] = {
      model = api.res.modelRep.getName(part.part.modelId),
      reversed = part.part.reversed and true or false,
    }
  end
  return models
end

function A.listVehicles()
  local res = {}
  local ids = try("getVehicles", function() return game.interface.getVehicles() end) or {}
  for _, id in ipairs(ids) do
    local ok, rec = pcall(function()
      local tv = comp(id, "TRANSPORT_VEHICLE")
      if not tv then return nil end
      local ent = game.interface.getEntity(id) or {}
      local nameC = comp(id, "NAME")
      return {
        pos = vec(ent.position) or { x = 0, y = 0, z = 0 },
        line = (tv.line and tv.line >= 0) and tv.line or nil,
        stop = tv.stopIndex or 0,
        name = nameC and nameC.name or ent.name,
        config = { models = vehicleModels(tv.transportVehicleConfig) },
      }
    end)
    if ok and rec then res[id] = rec elseif not ok then note("readVehicle", false, rec) end
  end
  return res
end

local function findDepot(pos)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = 300 }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    local depots = c and list(c.depots) or {}
    if #depots > 0 then
      local tf = transfToList(c.transf)
      local d = math.sqrt(((tf[13] or 0) - pos.x) ^ 2 + ((tf[14] or 0) - pos.y) ^ 2)
      if not bestD or d < bestD then best, bestD = depots[1], d end
    end
  end
  return best
end

function A.buyVehicle(rec, cb)
  local ok, err = pcall(function()
    local depot = findDepot(rec.pos)
    if not depot then return cb(false) end
    local cfg = api.type.TransportVehicleConfig.new()
    for i, m in ipairs(rec.config.models or {}) do
      local part = api.type.TransportVehiclePart.new()
      part.part.modelId = api.res.modelRep.find(m.model)
      part.part.reversed = m.reversed and true or false
      part.autoLoadConfig = { 1 }
      cfg.vehicles[i] = part
    end
    api.cmd.sendCommand(api.cmd.make.buyVehicle(game.interface.getPlayer(), depot, cfg), function(res, success)
      local vid = success and res and res.resultVehicleEntity or nil
      if vid and rec.name then pcall(function() api.cmd.sendCommand(api.cmd.make.setName(vid, rec.name)) end) end
      cb(success and vid ~= nil, vid)
    end)
  end)
  note("buyVehicle", ok, err)
  if not ok then cb(false) end
end

local function makeVehicleConfig(config)
  local cfg = api.type.TransportVehicleConfig.new()
  for i, m in ipairs(config.models or {}) do
    local part = api.type.TransportVehiclePart.new()
    part.part.modelId = api.res.modelRep.find(m.model)
    part.part.reversed = m.reversed and true or false
    part.autoLoadConfig = { 1 }
    cfg.vehicles[i] = part
  end
  return cfg
end

local function simpleCmd(name, makeFn, cb)
  local ok, err = pcall(function()
    api.cmd.sendCommand(makeFn(), function(_, success) cb(success and true or false) end)
  end)
  note(name, ok, err)
  if not ok then cb(false) end
end

function A.replaceVehicle(id, config, cb)
  simpleCmd("replaceVehicle", function() return api.cmd.make.replaceVehicle(id, makeVehicleConfig(config)) end, cb)
end

function A.sellVehicle(id, cb)
  simpleCmd("sellVehicle", function() return api.cmd.make.sellVehicle(id) end, cb)
end

function A.setVehicleLine(vid, lineId, stop, cb)
  if not lineId then
    return simpleCmd("sendToDepot", function() return api.cmd.make.sendToDepot(vid, false) end, cb)
  end
  simpleCmd("setLine", function() return api.cmd.make.setLine(vid, lineId, stop or 0) end, cb)
end

function A.renameEntity(id, name, cb)
  simpleCmd("setName", function() return api.cmd.make.setName(id, name) end, cb)
end

-- Linien --------------------------------------------------------------------------

local function stationPos(stationGroup, index)
  local sg = comp(stationGroup, "STATION_GROUP")
  local stations = sg and list(sg.stations) or {}
  local st = stations[(index or 0) + 1]
  if not st then return nil end
  local ent = game.interface.getEntity(st)
  return ent and vec(ent.position) or nil
end

function A.listLines()
  local res = {}
  local ids = try("getLines", function() return game.interface.getLines() end) or {}
  for _, id in ipairs(ids) do
    local ok, rec = pcall(function()
      local l = comp(id, "LINE")
      if not l then return nil end
      local stops = {}
      for _, s in ipairs(list(l.stops)) do
        stops[#stops + 1] = { pos = stationPos(s.stationGroup, s.station) or { x = 0, y = 0, z = 0 },
          terminal = s.terminal or 0 }
      end
      local nameC = comp(id, "NAME")
      local colorC = comp(id, "COLOR")
      return {
        name = nameC and nameC.name or ("Linie " .. id), stops = stops,
        color = colorC and colorC.color and { colorC.color.x, colorC.color.y, colorC.color.z } or nil,
      }
    end)
    if ok and rec then res[id] = rec elseif not ok then note("readLine", false, rec) end
  end
  return res
end

local function stopFor(s)
  for _, st in ipairs(entitiesInArea({ x = s.pos.x, y = s.pos.y, r = 30 }, "STATION")) do
    local group = api.engine.system.stationGroupSystem.getStationGroup(st)
    local sg = comp(group, "STATION_GROUP")
    for idx, member in ipairs(sg and list(sg.stations) or {}) do
      if member == st then
        local p = game.interface.getEntity(st).position
        if math.abs(p[1] - s.pos.x) + math.abs(p[2] - s.pos.y) < 3 then
          local stop = api.type.Line.Stop.new()
          stop.stationGroup = group
          stop.station = idx - 1
          stop.terminal = s.terminal or 0
          return stop
        end
      end
    end
  end
  return nil
end

local function makeLine(rec)
  local line = api.type.Line.new()
  for i, s in ipairs(rec.stops or {}) do
    local stop = stopFor(s)
    if not stop then error("Haltestelle nicht gefunden bei " .. s.pos.x .. "/" .. s.pos.y) end
    line.stops[i] = stop
  end
  return line
end

local function color(rec)
  local c = rec.color or { 0.5, 0.5, 0.5 }
  return api.type.Vec3f.new(c[1], c[2], c[3])
end

function A.createLine(rec, cb)
  local ok, err = pcall(function()
    local cmd = api.cmd.make.createLine(rec.name or "Linie", color(rec), game.interface.getPlayer(), makeLine(rec))
    api.cmd.sendCommand(cmd, function(res, success)
      cb(success and true or false, success and res and res.resultEntity or nil)
    end)
  end)
  note("createLine", ok, err)
  if not ok then cb(false) end
end

function A.updateLine(id, rec, cb)
  simpleCmd("updateLine", function() return api.cmd.make.updateLine(id, makeLine(rec)) end, function(ok)
    if ok and rec.name then pcall(function() api.cmd.sendCommand(api.cmd.make.setName(id, rec.name)) end) end
    if ok and rec.color then
      try("setLineColor", function() api.cmd.sendCommand(api.cmd.make.setLineColor(id, color(rec))) end)
    end
    cb(ok)
  end)
end

function A.deleteLine(id, cb)
  simpleCmd("deleteLine", function() return api.cmd.make.deleteLine(id) end, cb)
end

-- Ereignisse ------------------------------------------------------------------------

-- Bereich einer Bauaktion: alle Positionen im Ereignis-Parameter einsammeln.
function A.eventArea(id, name, param)
  local pts = {}
  local visited = 0
  local function walk(v, depth)
    visited = visited + 1
    if depth > 6 or visited > 4000 then return end
    local ok = pcall(function()
      local x, y = v.x, v.y
      if type(x) == "number" and type(y) == "number" and math.abs(x) < 1e6 then
        pts[#pts + 1] = { x = x, y = y }
      end
    end)
    if type(v) == "table" then
      if #v == 16 and type(v[13]) == "number" then pts[#pts + 1] = { x = v[13], y = v[14] } end
      for _, c in pairs(v) do
        if type(c) == "table" or type(c) == "userdata" then walk(c, depth + 1) end
      end
    elseif type(v) == "userdata" then
      pcall(function()
        for _, k in ipairs({ "proposal", "streetProposal", "addedNodes", "addedSegments", "removedNodes",
          "removedSegments", "nodesToAdd", "edgesToAdd", "comp", "position", "constructionsToAdd", "toAdd",
          "transf", "data", "result" }) do
          local c = v[k]
          if c ~= nil then walk(c, depth + 1) end
        end
        for i = 1, #v do walk(v[i], depth + 1) end
      end)
    end
    return ok
  end
  pcall(walk, param, 0)
  if #pts == 0 then return nil end
  local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(pts) do
    minX, minY = math.min(minX, p.x), math.min(minY, p.y)
    maxX, maxY = math.max(maxX, p.x), math.max(maxY, p.y)
  end
  local cx, cy = (minX + maxX) / 2, (minY + maxY) / 2
  return { x = cx, y = cy, r = math.sqrt((maxX - cx) ^ 2 + (maxY - cy) ^ 2) + 150 }
end

-- Gelände ----------------------------------------------------------------------------
-- Erfassen: Höhenraster im Bereich der Geländebearbeitung.
-- Anwenden: über die mitgelieferte Konstruktion "lanmp/terrain_patch.con", die
-- das Gelände per terrainAlignment auf die Höhen setzt und danach wieder
-- entfernt wird (das Gelände bleibt so). Experimentell – siehe Diagnose.

local TERRAIN_MAX_POINTS = 4096

function A.isTerrainTool(id, name, param)
  return type(id) == "string" and (id:find("terrain") ~= nil or id:find("Terrain") ~= nil)
end

function A.captureTerrain(area)
  return try("captureTerrain", function()
    local r = math.min(area.r, 400)
    local step = 4
    while ((2 * r / step + 1) ^ 2) > TERRAIN_MAX_POINTS do step = step * 2 end
    local x0, y0 = math.floor((area.x - r) / step), math.floor((area.y - r) / step)
    local nx, ny = math.floor(2 * r / step) + 1, math.floor(2 * r / step) + 1
    local heights = {}
    for ix = 0, nx - 1 do
      for iy = 0, ny - 1 do
        local h = api.engine.terrain.getHeightAt(api.type.Vec2f.new((x0 + ix) * step, (y0 + iy) * step))
        heights[#heights + 1] = math.floor(h * 100 + 0.5) / 100
      end
    end
    return { area = { x = area.x, y = area.y, r = r }, step = step, x0 = x0, y0 = y0, nx = nx, ny = ny,
      heights = heights }
  end)
end

function A.applyTerrain(data, cb)
  local ok, err = pcall(function()
    local proposal = api.type.SimpleProposal.new()
    local ce = api.type.SimpleProposal.ConstructionEntity.new()
    ce.fileName = "lanmp/terrain_patch.con"
    ce.params = { seed = 0, lanmpStep = data.step, lanmpNx = data.nx, lanmpNy = data.ny,
      lanmpHeights = data.heights }
    local ox, oy = data.x0 * data.step, data.y0 * data.step
    ce.transf = mat4({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, ox, oy, 0, 1 })
    ce.playerEntity = game.interface.getPlayer()
    proposal.constructionsToAdd[1] = ce
    api.cmd.sendCommand(api.cmd.make.buildProposal(proposal, api.type.Context:new(), true), function(res, success)
      if not success then return cb(false, "Gelände-Patch abgelehnt") end
      -- Hilfskonstruktion wieder entfernen, das Gelände bleibt verändert
      local id = res and res.resultEntities and res.resultEntities[1]
      if id then
        local rm = api.type.SimpleProposal.new()
        rm.constructionsToRemove[1] = id
        api.cmd.sendCommand(api.cmd.make.buildProposal(rm, api.type.Context:new(), true), function()
          cb(true)
        end)
      else
        cb(true)
      end
    end)
  end)
  note("applyTerrain", ok, err)
  if not ok then cb(false, tostring(err)) end
end

-- Markierungen im Gelände (Position/Baubereich der Mitspieler) ---------------------------

function A.setMarker(id, pos, r, colorRGB, filled)
  try("setMarker", function()
    local poly = {}
    local n = 24
    for k = 0, n - 1 do
      local a = k / n * 2 * math.pi
      poly[#poly + 1] = { pos.x + math.cos(a) * r, pos.y + math.sin(a) * r }
    end
    local c = colorRGB or { 1, 0.5, 0 }
    game.interface.setZone(id, { polygon = poly, draw = true,
      drawColor = { c[1] or c.r or 1, c[2] or c.g or 0.5, c[3] or c.b or 0, filled and 0.25 or 0.8 } })
  end)
end

function A.clearMarker(id)
  try("clearMarker", function() game.interface.setZone(id, nil) end)
end

-- Persistenz / Spielstand ------------------------------------------------------------

function A.persist(tbl)
  if try("persist", function() game.interface.sendScriptEvent("__lanmp__", "persist", tbl); return true end) then
    return
  end
  try("persist(cmd)", function()
    api.cmd.sendCommand(api.cmd.make.sendScriptEvent("lan_multiplayer.lua", "__lanmp__", "persist", tbl))
  end)
end

-- Ein direkter "Speichern"-Befehl ist nicht dokumentiert; falls das Spiel
-- einen anbietet, wird er benutzt, sonst speichert der Gastgeber von Hand.
function A.saveGame(name)
  return try("saveGame", function()
    if game.gui and game.gui.saveGame then game.gui.saveGame(name); return true end
    if game.interface and game.interface.saveGame then game.interface.saveGame(name); return true end
    return false
  end) or false
end

function A.getModDir()
  local src = debug and debug.getinfo and debug.getinfo(1, "S").source or ""
  src = src:gsub("^@", ""):gsub("\\", "/")
  local dir = src:match("^(.*)/res/scripts/lanmp/game_api%.lua$")
  return dir
end

function A.log(msg) print(msg) end

function A.diagnose()
  local res = {}
  for _, d in pairs(diag) do res[#res + 1] = d end
  table.sort(res, function(a, b) return a.name < b.name end)
  return res
end

return A
