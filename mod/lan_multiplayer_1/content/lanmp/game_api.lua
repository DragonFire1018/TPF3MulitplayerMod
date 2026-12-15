-- ============================================================================
-- SPIEL-ADAPTER: die EINZIGE Datei der Mod, die die Spiel-API benutzt.
-- ============================================================================
--
-- Verwendet ausschließlich Funktionen, Felder und Befehle, die in der
-- offiziellen TF3-Modding-Referenz dokumentiert sind
-- (https://tf3-docs.transportfever.net/en/reference/index.html):
--
--   Lesen      api.engine.getComponent / getEntitiesWithComponent / entityExists
--              api.engine.util.octree.findEntitiesInCircle
--              api.engine.util.getWorld / getPlayer, api.engine.util.finance.getPlayersBalance
--              api.engine.util.vehicle.getPosition, api.engine.system.*
--   Schreiben  api.cmd.sendCommand(api.cmd.make…Cmd(…), callback)
--   Test       api.cmd.debug.makeGamePerformSimulationStepsCmd (Determinismus-Test)
--   GUI        api.gui.camera.*, api.gui.mouse.*, api.gui.mission.setZoneCircle/removeZone
--   Zeit       api.util.getApplicationTime / getLocalTime
--   Spielstand app.saveGame / app.loadGame / app.findAllSavegames
--
-- Jeder Aufruf ist mit pcall abgesichert und wird in der Diagnose
-- (diagnose()) mit Erfolg/Fehler vermerkt. Stellen, an denen die Referenz
-- eine Einzelheit offenlässt, sind mit "OFFEN:" markiert.
--
-- Schnittstelle (alle Positionen als { x=, y=, z= }):
--   clock() / wallClock()
--   getGameTime() / getGameTimeMs() / getGameSpeed() / setGameSpeed(s) / getMoney() / bookMoney(amount, cb(ok))
--   getCamera() / setCamera(cam) / getCursorPos()
--   getEdgesInArea(area) / getConstructionsInArea(area) / entityExists(id)
--   applyBuild(op, cb(ok, err))
--   listVehicles() / listLines()
--   buyVehicle(rec, cb(ok, id)) / sellVehicle(id, cb) / setVehicleLine(v, l, stop, cb)
--   renameEntity(id, name, cb) / createLine(rec, cb(ok, id)) / updateLine(id, rec, cb)
--   deleteLine(id, cb) / replaceVehicle(id, config, cb)
--   isBuildEvent(id, name) / eventArea(id, name, param) / eventCost(param) / eventTime(param)
--   isTerrainChange(param)
--   setMarker(id, pos, r, color, filled, noBuild) / clearMarker(id)
--   sendEngine(param, cb(ok))   (Gleichtakt: an den Simulationsteil, engine_exec.lua)
--   persist(tbl, cb(ok)) / saveGame(name, cb(ok)) / loadGame(name) / saveGameNames()
--   userDataFolder() / log(msg) / diagnose() / pushUi(name, param)
--   performSimulationSteps(n, cb(ok, err)) / simFingerprint(opts)   (Determinismus-Test,
--   Schritt-Lockstep)

local A = {}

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

-- pcall-Hülle: liefert Ergebnis oder nil, protokolliert Fehler.
local function try(name, fn, ...)
  local res = { pcall(fn, ...) }
  if res[1] then
    note(name, true)
    return res[2], res[3]
  end
  note(name, false, tostring(res[2]))
  return nil
end

local function CT(n) return api.type.ComponentType[n] end

local function comp(id, n)
  if type(id) ~= "number" or id < 0 then return nil end
  local ok, c = pcall(api.engine.getComponent, id, CT(n))
  if ok then return c end
  return nil
end

local function vec(p)
  if p == nil then return nil end
  return { x = p.x, y = p.y, z = p.z or 0 }
end

local function v3(p) return api.type.Vec3f.new(p.x, p.y, p.z or 0) end

-- Engine-Listen (Lua-Tabellen oder userdata) in Lua-Tabellen umwandeln
local function list(x)
  local r = {}
  if x == nil then return r end
  if type(x) == "table" then
    for _, v in ipairs(x) do r[#r + 1] = v end
    return r
  end
  pcall(function() for i = 1, #x do r[#r + 1] = x[i] end end)
  return r
end

-- Mat4f: "Subscript mat[i]: returns element i of the 16 matrix elements in
-- column-major order (1-based)".
local function mat4ToList(m)
  local r = {}
  for i = 1, 16 do r[i] = m[i] end
  return r
end

local function listToMat4(t)
  return api.type.Mat4f.new(
    api.type.Vec4f.new(t[1], t[2], t[3], t[4]), api.type.Vec4f.new(t[5], t[6], t[7], t[8]),
    api.type.Vec4f.new(t[9], t[10], t[11], t[12]), api.type.Vec4f.new(t[13], t[14], t[15], t[16]))
end

local function player() return api.engine.util.getPlayer() end

-- Befehl schicken. Im Spiel gesehen (0.5.16): Im update() des Game-Scripts
-- (Simulationsschritt) lehnt sendCommand einen Rückruf ab – "Callbacks are
-- currently disallowed" – und führt den Befehl dann NICHT aus (die Kasse des
-- Mitspielers blieb unverändert, das Gleis fehlte). Laut Referenz wirkt ein
-- Befehl im Engine-Zustand sofort; dann geht es auch ohne Rückruf.
-- cb(data, success, resultEntities, unbestätigt): ohne Rückruf ist der Erfolg
-- nicht gemeldet (unbestätigt = true); data ist dann nil.
-- OFFEN: dass sendCommand ohne Rückruf an dieser Stelle erlaubt ist, steht
-- nicht in der Referenz; die Meldung nennt nur Rückrufe.
local CB_BLOCKED = "Callbacks are currently disallowed"
local callbacksBlocked = false      -- je Lua-Zustand; wird bei Bedarf neu erkannt
local function send(cmd, cb)
  if cb and not callbacksBlocked then
    local ok, err = pcall(api.cmd.sendCommand, cmd, cb)
    if ok then return end
    if not tostring(err):find(CB_BLOCKED, 1, true) then error(err, 0) end
    callbacksBlocked = true
    note("sendOhneRueckruf", true)
  end
  api.cmd.sendCommand(cmd)
  if cb then cb(nil, true, nil, true) end
end
A.callbacksBlocked = function() return callbacksBlocked end

-- Zeit ----------------------------------------------------------------------------

-- "Get seconds since application start. Only available in GUI thread."
-- Die Mod läuft in guiUpdate (GUI-Zustand).
function A.clock()
  return try("clock", function() return api.util.getApplicationTime() end) or 0
end

-- "Get the local real time of the user machine"
function A.wallClock()
  return try("wallClock", function() return api.util.getLocalTime() end) or 0
end

-- GameTime.gameTime: "the current ingame time" (Ganzzahl).
-- OFFEN: Die Einheit nennt die Referenz nicht; wie in den Vorgängerspielen
-- wird Millisekunden angenommen. Die Mod vergleicht nur Spielzeiten
-- untereinander – eine andere Einheit verändert lediglich die Taktung.
function A.getGameTime()
  local t = try("getGameTime", function()
    return api.engine.getComponent(api.engine.util.getWorld(), CT("GAME_TIME")).gameTime / 1000
  end)
  return t or 0
end

-- Spielzeit als ganze Zahl (GameTime.gameTime, ms): der Gleichtakt rechnet
-- damit, Fließkomma-Sekunden könnten zwischen den PCs verschieden runden.
function A.getGameTimeMs()
  local t = try("getGameTimeMs", function()
    return api.engine.getComponent(api.engine.util.getWorld(), CT("GAME_TIME")).gameTime
  end)
  return t or 0
end

-- GameSpeed.speedup (0 = Pause)
function A.getGameSpeed()
  local s = try("getGameSpeed", function()
    return api.engine.getComponent(api.engine.util.getWorld(), CT("GAME_SPEED")).speedup
  end)
  return s or 1
end

function A.setGameSpeed(s)
  try("setGameSpeed", function()
    api.cmd.sendCommand(api.cmd.makeGameSetSpeedCmd(math.floor(s + 0.5)))
  end)
end

-- "Get balance of the player's bank account." (nil = unbegrenztes Geld)
-- Kasse angleichen: eine Buchung "Sonstiges" (api.type.JournalEntry,
-- api.cmd.makeJournalBookAssetCmd; time = -1 wie die Subventionen des Spiels).
-- Wirkt wie jeder Befehl im nächsten Simulationsschritt; cb(ok) danach.
function A.bookMoney(amount, cb)
  local ok = try("bookMoney", function()
    local e = api.type.JournalEntry.new()
    e.amount = math.floor(amount + 0.5)
    e.time = -1
    e.category.type = api.type.JournalEntry.Type.OTHER
    send(api.cmd.makeJournalBookAssetCmd(player(), e), function(_, success)
      if cb then cb(success and true or false) end
    end)
    return true
  end)
  if not ok and cb then cb(false) end
end

function A.getMoney()
  local m = try("getMoney", function()
    return api.engine.util.finance.getPlayersBalance(player())
  end)
  return m or 0
end

-- Kamera / Maus ---------------------------------------------------------------------

function A.getCamera()
  return try("getCamera", function()
    local c = api.gui.camera.getCenter()
    return { x = c.x, y = c.y, z = c.z, dist = api.gui.camera.getHeightAboveTerrain() }
  end)
end

function A.setCamera(cam)
  try("setCamera", function()
    api.gui.camera.focusPosition(api.type.Vec3f.new(cam.x, cam.y, cam.z or 0), cam.dist or 400)
  end)
end

function A.getCursorPos()
  return try("getCursorPos", function()
    if not api.gui.mouse.hasTerrainPosition() then return nil end
    return vec(api.gui.mouse.getTerrainPosition())
  end)
end

-- Infrastruktur lesen --------------------------------------------------------------

local WORLD_R = 1e8

local function entitiesInArea(area, typ)
  if area.r >= WORLD_R then
    return list(try("getEntitiesWithComponent(" .. typ .. ")", function()
      return api.engine.getEntitiesWithComponent(CT(typ))
    end))
  end
  return list(try("findEntitiesInCircle(" .. typ .. ")", function()
    return api.engine.util.octree.findEntitiesInCircle(api.type.Vec2f.new(area.x, area.y), area.r, CT(typ))
  end))
end

-- Kanten, die zu einer Konstruktion gehören (Bahnhofsgleise usw.), entstehen
-- mit der Konstruktion und werden nicht einzeln übertragen.
local function edgeConstruction(id)
  local ok, c = pcall(function()
    return api.engine.system.streetConnectorSystem.getConstructionEntityForEdge(id)
  end)
  if ok and type(c) == "number" and c >= 0 then return c end
  return nil
end

local function enum(name) return api.type.enum[name] end

local function readObject(oid, edgeObjectType)
  local eo = comp(oid, "EDGE_OBJECT")
  if not eo then return nil end
  local sl = comp(oid, "SIGNAL_LIST")
  local sig = sl and list(sl.signals)[1]
  local kind, oneWay = "OBJECT", false
  if sig then
    -- Signal.type: SIGNAL / ONE_WAY_SIGNAL / WAYPOINT (api.type.Signal.Type)
    local T = api.type.Signal.Type
    if sig.type == T.WAYPOINT then kind = "WAYPOINT"
    else kind = "SIGNAL"; oneWay = sig.type == T.ONE_WAY_SIGNAL end
  end
  local left = edgeObjectType == enum("EdgeObjectType").STOP_LEFT
  -- OFFEN: Für Signale nennt die Referenz die Fahrtrichtung nur über
  -- Signal.edgePr {EdgeId, boolean}. Der boolesche Wert wird als Richtung
  -- übernommen.
  if sig and sig.edgePr then
    local okDir, dir = pcall(function() return sig.edgePr[2] end)
    if okDir and type(dir) == "boolean" then left = not dir end
  end
  local nameC = comp(oid, "NAME")
  return {
    entity = oid, model = eo.edgeObjectConstruction, param = eo.param,
    left = left, kind = kind, oneWay = oneWay, name = nameC and nameC.name or nil,
  }
end

local function readEdge(id)
  local e = comp(id, "BASE_EDGE")
  if not e then return nil end
  local isTrack = e.roadType == enum("RoadType").TRACK
  local rec = {
    id = id, p0 = vec(e.position0), p1 = vec(e.position1),
    t0 = vec(e.tangent0), t1 = vec(e.tangent1),
    owned = comp(id, "PLAYER_OWNED") ~= nil,
    kind = isTrack and "TRACK" or "STREET",
    -- Gleistyp, Oberleitung, Straßentyp: alles steckt in der Vorlage
    -- (roadTemplate, z.B. "::/infrastructure/track/standard/standard.street_template")
    data = { template = e.roadTemplate, style = e.roadStyle },
    objects = {},
  }
  local BT = enum("BaseEdgeType")
  if e.type == BT.BRIDGE then
    rec.data.bridge = try("bridgeTypeRep.getName", function() return api.res.bridgeTypeRep.getName(e.typeIndex) end)
  elseif e.type == BT.TUNNEL then
    rec.data.tunnel = try("tunnelTypeRep.getName", function() return api.res.tunnelTypeRep.getName(e.typeIndex) end)
  end
  for _, o in ipairs(list(e.objects)) do
    local ok, obj = pcall(readObject, o[1], o[2])
    if ok and obj and obj.model then rec.objects[#rec.objects + 1] = obj
    elseif not ok then note("readEdgeObject", false, obj) end
  end
  return rec
end

function A.getEdgesInArea(area)
  local res = {}
  for _, id in ipairs(entitiesInArea(area, "BASE_EDGE")) do
    if not edgeConstruction(id) then
      local ok, rec = pcall(readEdge, id)
      if ok and rec then res[#res + 1] = rec elseif not ok then note("readEdge", false, rec) end
    end
  end
  return res
end

-- Konstruktionsparameter: nur einfache Werte (der "seed" wird beim Bauen neu gesetzt)
local function plainParams(p)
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
      -- Nur Konstruktionen mit Besitzer (Spieler-Bauwerke). Städte und
      -- Industrien haben keinen PLAYER_OWNED-Eintrag. Platzierte Assets
      -- (Datei unter "asset/") zählen auch ohne Besitzer: im Spiel (0.5.17)
      -- kamen sie beim Mitspieler nicht an.
      -- OFFEN: ob Assets einen Besitzer tragen, sagt die Referenz nicht; mit
      -- dem Asset-Pinsel gesetzte Bäume/Gruppen (ASSET_GROUP) sind womöglich
      -- gar keine Konstruktionen – dafür gibt es keinen dokumentierten Befehl.
      local c = comp(id, "CONSTRUCTION")
      if not c then return nil end
      local isAsset = type(c.fileName) == "string" and (c.fileName:find("^asset/") or c.fileName:find("/asset/", 1, true)) ~= nil
      if comp(id, "PLAYER_OWNED") == nil and not isAsset then return nil end
      local tf = mat4ToList(c.transf)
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
  local ok, r = pcall(api.engine.entityExists, id)
  return ok and r or false
end

-- Infrastruktur bauen ----------------------------------------------------------------

local SNAP = 0.5   -- m: Endpunkte so nah an einem bestehenden Knoten werden verbunden

local function near(a, b, tol)
  return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs((a.z or 0) - (b.z or 0)) < (tol or 1.0)
end

local function findNode(pos)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = 5 }, "BASE_NODE")) do
    local n = comp(id, "BASE_NODE")
    if n then
      local p = vec(n.position)
      local d = math.sqrt((p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2 + (p.z - (pos.z or 0)) ^ 2)
      if d <= SNAP and (not bestD or d < bestD) then best, bestD = id, d end
    end
  end
  return best
end

local function findEdge(p0, p1)
  local mid = { x = (p0.x + p1.x) / 2, y = (p0.y + p1.y) / 2,
    r = 20 + math.sqrt((p0.x - p1.x) ^ 2 + (p0.y - p1.y) ^ 2) / 2 }
  for _, id in ipairs(entitiesInArea(mid, "BASE_EDGE")) do
    local e = comp(id, "BASE_EDGE")
    if e then
      local a, b = vec(e.position0), vec(e.position1)
      if (near(a, p0) and near(b, p1)) or (near(a, p1) and near(b, p0)) then return id end
    end
  end
  return nil
end

local function findConstruction(pos, fileName)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = 10 }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    if c then
      local tf = mat4ToList(c.transf)
      local d = math.abs((tf[13] or 0) - pos.x) + math.abs((tf[14] or 0) - pos.y)
      if d < 2 and (not bestD or d < bestD) and (not fileName or c.fileName == fileName or d < 0.5) then
        best, bestD = id, d
      end
    end
  end
  return best
end

-- Straßen-/Gleisvorlage aus api.res.streetTemplateRep ("ResTypeRep<integer,
-- StreetTemplate>"). Fehlt sie auf diesem PC (z.B. andere Mods), lässt sich
-- die Kante nicht bauen – das wird klar gemeldet statt als "Unknown exception".
local templateCache = {}
local function streetTemplate(name)
  if type(name) ~= "string" or name == "" then error("Kante ohne Straßenvorlage (roadTemplate)", 0) end
  local t = templateCache[name]
  if t then return t end
  local idx = api.res.streetTemplateRep.find(name)
  if type(idx) ~= "number" or idx < 0 then error("Straßenvorlage auf diesem PC nicht vorhanden: " .. name, 0) end
  t = api.res.streetTemplateRep.get(idx)
  if not t then error("Straßenvorlage nicht lesbar: " .. name, 0) end
  templateCache[name] = t
  return t
end

-- Neue Kante als Proposal.SegmentAndEntity (type 0 = Straße, 1 = Gleis).
--
-- Ein neues BaseEdge ist leer. Im Spiel (bis v0.5.6) brach makeWorldBuildProposalCmd
-- mit "Unknown exception" ab, solange nur Knoten, Tangenten und roadTemplate
-- gesetzt waren. Deshalb wird alles gesetzt, was die Referenz an BaseEdge
-- beschreibt: Kantentyp (NORMAL, typeIndex -1 wie bei normalen Kanten),
-- roadType und Fahrspuren aus der Vorlage ("new edges take them from the
-- street template (streetTemplate.laneConfigs)") und der Stil.
local function makeSegment(e, entityId, node0, node1)
  local tmpl = streetTemplate(e.data.template)
  local seg = api.type.SegmentAndEntity.new()
  seg.entity = entityId
  seg.type = e.kind == "TRACK" and 1 or 0
  seg.comp.node0 = node0
  seg.comp.node1 = node1
  seg.comp.tangent0 = v3(e.t0)
  seg.comp.tangent1 = v3(e.t1)
  seg.comp.roadTemplate = e.data.template
  seg.comp.roadType = tmpl.roadType
  local okLanes, errLanes = pcall(function() seg.comp.laneConfigs = tmpl.laneConfigs end)
  if not okLanes then error("Fahrspuren der Vorlage " .. e.data.template .. " nicht übernehmbar: " .. tostring(errLanes), 0) end
  local style = e.data.style or tmpl.streetStyle
  if style then seg.comp.roadStyle = style end
  local BT = enum("BaseEdgeType")
  seg.comp.type = BT.NORMAL
  seg.comp.typeIndex = -1
  if e.data.bridge then
    seg.comp.type = BT.BRIDGE
    seg.comp.typeIndex = api.res.bridgeTypeRep.find(e.data.bridge)
  elseif e.data.tunnel then
    seg.comp.type = BT.TUNNEL
    seg.comp.typeIndex = api.res.tunnelTypeRep.find(e.data.tunnel)
  end
  pcall(function() seg.playerOwned.player = player() end)
  return seg
end

-- Objekt-Parameter (normalisiert auf o.p0 -> o.p1) auf die Kantenrichtung umrechnen
local function objectOnEdge(o, p0)
  if near(p0, o.p0) then return o.param, o.left end
  return 1 - o.param, not o.left
end

local function edgeKey(p0, p1)
  local a = string.format("%.0f,%.0f,%.0f", p0.x, p0.y, p0.z or 0)
  local b = string.format("%.0f,%.0f,%.0f", p1.x, p1.y, p1.z or 0)
  if b < a then a, b = b, a end
  return a .. "|" .. b
end

local function newContext()
  local ctx = api.type.Context.new()
  ctx.player = player()
  return ctx
end

-- Eine Operation (Infra-Differenz) als SimpleProposal bauen.
--
-- Kanten-Objekte (Signale, Wegpunkte) können laut Referenz nur auf NEUE
-- Kanten des Vorschlags gesetzt werden ("EdgeObject.edgeEntity: must be a new
-- edge in edgesToAdd"). Ändern sich die Objekte einer bestehenden Kante,
-- wird die Kante deshalb mit allen Objekten ersetzt ("To modify a street:
-- remove and re-add").
--
-- Nummerierung neuer Knoten und Kanten. Die Referenz sagt bei jeder Liste
-- "starting from -1" (nodesToAdd, edgesToAdd über EdgeObject.edgeEntity,
-- constructionsToAdd), aber nicht eindeutig, ob Knoten und Kanten einen
-- gemeinsamen Zähler haben. Im Spiel (bis v0.5.6) scheiterte makeWorldBuildProposalCmd
-- mit "Unknown exception" – ob am gemeinsamen Zähler oder an den damals leeren
-- Fahrspuren (siehe makeSegment), ist offen. Versucht werden beide Varianten; die
-- angenommene wird für die folgenden Bauten zuerst genommen.
-- OFFEN: welche Variante das Spiel verlangt.
local ID_MODES = { "perList", "shared" }
local idMode = nil

-- Kontext des Bauvorschlags. Alle Beispiele des Spiels für Bauwerke
-- (SimpleProposal.constructionsToAdd) übergeben nil, bridge_and_tunnel.tl
-- einen api.type.Context. Im Spiel (v0.5.8) scheiterte ein Bauwerk mit
-- "Unknown exception" schon beim Erstellen des Befehls – mit Kontext.
-- Versucht werden beide; die angenommene Variante wird gemerkt.
-- OFFEN: welche das Spiel verlangt.
local CTX_MODES = { "context", "nil" }
local ctxMode = nil

-- Die Parameter eines Bauwerks gehen als JSON über das Netz. Zahlen als
-- Tabellenschlüssel (z.B. Modul-Slots) kommen dabei als Text an ("1004001")
-- und werden hier wieder zu Zahlen.
local function restoreKeys(v, depth)
  if type(v) ~= "table" or (depth or 0) > 8 then return v end
  local r = {}
  for k, x in pairs(v) do
    local nk = k
    if type(k) == "string" and k:match("^%-?%d+$") then nk = tonumber(k) end
    r[nk] = restoreKeys(x, (depth or 0) + 1)
  end
  return r
end

-- Kurzbeschreibung eines Bauwerks für Fehlermeldungen: Datei und Parameter-Namen
local function describeCon(c)
  local keys = {}
  for k in pairs(c.params or {}) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  if #keys > 12 then keys = { table.concat(keys, ",", 1, 12) .. ",…" } end
  return tostring(c.fileName) .. "(" .. table.concat(keys, ",") .. ")"
end

local function buildProposal(op, mode)
    local proposal = api.type.SimpleProposal.new()
    local sp = proposal.streetProposal
    local nodesToAdd, edgesToAdd, edgesToRemove, objToRemove, objToAdd = {}, {}, {}, {}, {}
    local removed = {}       -- Kanten-ID -> true
    local counters = { node = -1, edge = -1 }
    local function newId(kind)
      local key = mode == "shared" and "node" or kind
      local id = counters[key]
      counters[key] = id - 1
      return id
    end

    local newNodes = {}
    local function nodeFor(p)
      local key = string.format("%.1f/%.1f/%.1f", p.x, p.y, p.z or 0)
      if newNodes[key] then return newNodes[key] end
      local existing = findNode(p)
      if existing then newNodes[key] = existing; return existing end
      local n = api.type.NodeAndEntity.new()
      n.entity = newId("node")
      n.comp.position = v3(p)
      nodesToAdd[#nodesToAdd + 1] = n
      newNodes[key] = n.entity
      return n.entity
    end

    local function removeEdge(id)
      if removed[id] then return end
      removed[id] = true
      edgesToRemove[#edgesToRemove + 1] = id
    end

    -- 1) zu entfernende Kanten
    for _, r in ipairs(op.edgesRemove or {}) do
      local id = findEdge(r.p0, r.p1)
      if id then removeEdge(id) end
    end

    -- 2) neue Kanten (gleiche Kante nicht doppelt bauen)
    local newEdges = {}      -- Endpunkt-Schlüssel -> { id, rec, objects }
    -- Dieselben Kanten in fester Reihenfolge: pairs() über Text-Schlüssel läuft
    -- auf jedem PC anders (Lua mischt Texte mit einem Zufallswert je Prozess),
    -- und die Reihenfolge der Objekte bestimmt die Entity-IDs.
    local newEdgeList = {}
    for _, e in ipairs(op.edgesAdd or {}) do
      local existing = findEdge(e.p0, e.p1)
      if not existing or removed[existing] then
        local id = newId("edge")
        edgesToAdd[#edgesToAdd + 1] = makeSegment(e, id, nodeFor(e.p0), nodeFor(e.p1))
        local t = { id = id, rec = e, objects = {} }
        -- Ersetzt die neue Kante eine entfernte (Ausbau), bleiben deren Objekte
        -- hier erhalten – auch solche, die der Absender noch nicht kannte
        -- (gleichzeitig gesetzte Signale). Doppelte filtert Schritt 3.
        local cur = existing and readEdge(existing)
        if cur then
          for _, x in ipairs(cur.objects) do
            objToRemove[#objToRemove + 1] = x.entity
            local param, left = objectOnEdge({ p0 = cur.p0, param = x.param, left = x.left }, e.p0)
            t.objects[#t.objects + 1] = { model = x.model, param = param, left = left, oneWay = x.oneWay,
              name = x.name }
          end
        end
        newEdges[edgeKey(e.p0, e.p1)] = t
        newEdgeList[#newEdgeList + 1] = t
      end
    end

    -- 3) Objekte: betroffene bestehende Kanten mit allen Objekten ersetzen
    local function targetFor(p0, p1)
      local k = edgeKey(p0, p1)
      local t = newEdges[k]
      if t then return t end
      local id = findEdge(p0, p1)
      if not id or removed[id] then return nil end
      local cur = readEdge(id)
      if not cur then return nil end
      removeEdge(id)
      local nid = newId("edge")
      edgesToAdd[#edgesToAdd + 1] = makeSegment(cur, nid, nodeFor(cur.p0), nodeFor(cur.p1))
      t = { id = nid, rec = cur, objects = {} }
      for _, x in ipairs(cur.objects) do
        objToRemove[#objToRemove + 1] = x.entity
        t.objects[#t.objects + 1] = x
      end
      newEdges[k] = t
      newEdgeList[#newEdgeList + 1] = t
      return t
    end
    for _, o in ipairs(op.objectsRemove or {}) do
      local t = targetFor(o.p0, o.p1)
      if t then
        local param, left = objectOnEdge(o, t.rec.p0)
        local keep = {}
        for _, x in ipairs(t.objects) do
          if not (x.model == o.model and math.abs(x.param - param) < 0.03 and x.left == left) then
            keep[#keep + 1] = x
          end
        end
        t.objects = keep
      end
    end
    for _, o in ipairs(op.objectsAdd or {}) do
      local t = targetFor(o.p0, o.p1)
      if t then
        local param, left = objectOnEdge(o, t.rec.p0)
        local dup = false
        for _, x in ipairs(t.objects) do
          if x.model == o.model and math.abs(x.param - param) < 0.03 and x.left == left then dup = true end
        end
        if not dup then
          t.objects[#t.objects + 1] = { model = o.model, param = param, left = left, oneWay = o.oneWay,
            name = o.name }
        end
      end
    end
    for _, t in ipairs(newEdgeList) do
      for _, x in ipairs(t.objects) do
        local eo = api.type.SimpleStreetProposal.EdgeObject.new()
        eo.edgeEntity = t.id
        eo.param = x.param
        eo.left = x.left and true or false
        eo.oneWay = x.oneWay and true or false
        eo.model = x.model
        eo.playerEntity = player()
        if x.name then eo.name = x.name end
        objToAdd[#objToAdd + 1] = eo
      end
    end

    sp.nodesToAdd = nodesToAdd
    sp.edgesToAdd = edgesToAdd
    sp.edgesToRemove = edgesToRemove
    sp.edgeObjectsToRemove = objToRemove
    sp.edgeObjectsToAdd = objToAdd

    -- 4) Konstruktionen
    local consAdd, consRemove = {}, {}
    local function conEntity(c)
      local ce = api.type.SimpleProposal.ConstructionEntity.new()
      ce.fileName = c.fileName
      local params = restoreKeys(c.params or {})
      -- Parameter "seed" verlangen manche Konstruktionen; aus der Position ableiten
      if params.seed == nil then params.seed = math.floor(math.abs(c.pos.x * 31 + c.pos.y * 17)) % 100000 end
      ce.params = params
      ce.transf = listToMat4(c.transf)
      ce.playerEntity = player()
      if c.name then ce.name = c.name end
      return ce
    end
    for _, c in ipairs(op.consRemove or {}) do
      local id = findConstruction(c.pos, c.fileName)
      if id then consRemove[#consRemove + 1] = id end
    end
    for _, c in ipairs(op.consAdd or {}) do consAdd[#consAdd + 1] = conEntity(c) end
    -- Ausbau einer Konstruktion: ersetzen, alte -> neue Konstruktion zuordnen
    -- (SimpleProposal.old2new: "must be an index in constructionsToAdd").
    -- OFFEN: ob der Index bei 0 oder 1 beginnt, sagt die Referenz nicht;
    -- angenommen wird 0 (Index eines C++-Vektors).
    local old2new = {}
    for _, u in ipairs(op.consUpdate or {}) do
      local id = findConstruction(u.match.pos, u.match.fileName)
      if id then
        consRemove[#consRemove + 1] = id
        consAdd[#consAdd + 1] = conEntity({ fileName = u.fileName, params = u.params, transf = u.transf,
          pos = u.match.pos, name = u.name })
        old2new[id] = #consAdd - 1
      end
    end
    proposal.constructionsToAdd = consAdd
    proposal.constructionsToRemove = consRemove
    if next(old2new) then proposal.old2new = old2new end

    if #nodesToAdd + #edgesToAdd + #edgesToRemove + #objToAdd + #objToRemove + #consAdd + #consRemove == 0 then
      return nil
    end
    local templates = {}
    for _, e in ipairs(op.edgesAdd or {}) do
      templates[#templates + 1] = tostring(e.data and e.data.template) .. (e.data and e.data.style and ("/" .. e.data.style) or "")
    end
    local cons = {}
    for _, c in ipairs(op.consAdd or {}) do cons[#cons + 1] = describeCon(c) end
    for _, u in ipairs(op.consUpdate or {}) do cons[#cons + 1] = "Ausbau " .. describeCon(u) end
    return proposal, string.format("%d Knoten, %d Kanten neu, %d weg, %d Objekte, %d Bauwerke%s; Vorlagen: %s",
      #nodesToAdd, #edgesToAdd, #edgesToRemove, #objToAdd, #consAdd,
      #cons > 0 and (" [" .. table.concat(cons, "; ") .. "]") or "", table.concat(templates, ", "))
end

function A.applyBuild(op, cb)
  if op.terrain then return A.applyTerrain(op.terrain, cb) end
  local ok, err = pcall(function()
    local function ordered(list, remembered)
      local r = {}
      if remembered then r[1] = remembered end
      for _, m in ipairs(list) do if m ~= remembered then r[#r + 1] = m end end
      return r
    end
    local errors = {}
    for _, cm in ipairs(ordered(CTX_MODES, ctxMode)) do
      for _, mode in ipairs(ordered(ID_MODES, idMode)) do
        local proposal, info = buildProposal(op, mode)
        if proposal == nil then return cb(true) end
        -- makeWorldBuildProposalCmd(proposal, context, ignoreErrors, playerInitiated)
        local ctx = nil
        if cm == "context" then ctx = newContext() end
        -- playerInitiated = true wie beim Werkzeug des Bauenden: Das Stadt-Skript
        -- des Spiels wertet nur vom Spieler ausgelöste Bauten aus (Ansehen,
        -- Statistik, town_util.getProposalStats); mit false rechneten die Städte
        -- beim Nachbauen anders als beim Bauenden (Befund von MPFever).
        local okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, ctx, true, true)
        if okCmd then
          if idMode ~= mode then note("buildIdMode:" .. mode, true) end
          if ctxMode ~= cm then note("buildContext:" .. cm, true) end
          idMode, ctxMode = mode, cm
          send(cmd, function(_, success)
            if success then cb(true) else cb(false, "Bauvorschlag abgelehnt") end
          end)
          return
        end
        -- nur die erste Zeile des Fehlers (ohne Stacktrace)
        errors[#errors + 1] = cm .. "/" .. mode .. ": " .. tostring(cmd):match("^[^\n]*")
        if #errors == 1 then errors[1] = "(" .. info .. ") " .. errors[1] end
      end
    end
    error("Bauvorschlag nicht annehmbar " .. table.concat(errors, " | "), 0)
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

local function idSet(ids)
  local r = {}
  for _, id in ipairs(ids or {}) do r[id] = true end
  return r
end

-- neueste (größte) ID aus ids, die in before (idSet) fehlt; ohne before: nil
local function newEntity(before, ids)
  if not before then return nil end
  local best = nil
  for _, id in ipairs(ids or {}) do
    if not before[id] and (best == nil or id > best) then best = id end
  end
  return best
end

local function myEntities(typ)
  return list(try("getEntitiesWithComponent(" .. typ .. ")", function()
    return api.engine.getEntitiesWithComponent(CT(typ), { requireOwnedByPlayer = player() })
  end))
end

function A.listVehicles()
  local res = {}
  for _, id in ipairs(myEntities("TRANSPORT_VEHICLE")) do
    local ok, rec = pcall(function()
      local tv = comp(id, "TRANSPORT_VEHICLE")
      if not tv then return nil end
      local nameC = comp(id, "NAME")
      return {
        pos = vec(api.engine.util.vehicle.getPosition(id)) or { x = 0, y = 0, z = 0 },
        line = (tv.line and tv.line >= 0) and tv.line or nil,
        stop = tv.stopIndex or 0,
        name = nameC and nameC.name or nil,
        config = { models = vehicleModels(tv.transportVehicleConfig) },
        -- TransportVehiclePart.purchaseTime: "Game time when this part was
        -- purchased" – der Kaufzeitpunkt (Gleichtakt: dann kaufen alle)
        bought = (function()
          local t
          for _, part in ipairs(list(tv.transportVehicleConfig.vehicles)) do
            local pt = tonumber(part.purchaseTime)
            if pt and (not t or pt > t) then t = pt end
          end
          return t
        end)(),
      }
    end)
    if ok and rec then res[id] = rec elseif not ok then note("readVehicle", false, rec) end
  end
  return res
end

-- Nächstes Depot (Konstruktion mit Depot) zur Position. Flughäfen und Häfen
-- sind groß und ihr Mittelpunkt liegt weit vom Hangar/Anleger: erst nah
-- suchen, dann weiter.
local function findDepotIn(pos, r)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = r }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    local depots = c and list(c.depots) or {}
    if #depots > 0 then
      local tf = mat4ToList(c.transf)
      local d = math.sqrt(((tf[13] or 0) - pos.x) ^ 2 + ((tf[14] or 0) - pos.y) ^ 2)
      if not bestD or d < bestD then best, bestD = depots[1], d end
    end
  end
  return best
end

local function findDepot(pos)
  return findDepotIn(pos, 300) or findDepotIn(pos, 1500)
end

local function makeVehicleConfig(config)
  local cfg = api.type.TransportVehicleConfig.new()
  local parts = {}
  for i, m in ipairs(config.models or {}) do
    local part = api.type.TransportVehiclePart.new()
    part.part.modelId = api.res.modelRep.find(m.model)
    part.part.reversed = m.reversed and true or false
    parts[i] = part
  end
  cfg.vehicles = parts
  return cfg
end

local function simpleCmd(name, makeFn, cb)
  local ok, err = pcall(function()
    send(makeFn(), function(_, success) cb(success and true or false) end)
  end)
  note(name, ok, err)
  if not ok then cb(false) end
end

function A.buyVehicle(rec, cb)
  local ok, err = pcall(function()
    local depot = findDepot(rec.pos)
    if not depot then return cb(false) end
    local cmd = api.cmd.makeVehicleBuyCmd(player(), depot, makeVehicleConfig(rec.config))
    -- ohne Rückruf (Simulationsschritt) gibt es kein Ergebnis: das neue
    -- Fahrzeug ist dann das, das vorher noch nicht da war
    local before = idSet(myEntities("TRANSPORT_VEHICLE"))
    send(cmd, function(res, success, _, unconfirmed)
      local vid = success and res and res.resultVehicleEntity or nil
      if unconfirmed then vid = newEntity(before, myEntities("TRANSPORT_VEHICLE")) end
      if vid and rec.name then
        pcall(function() api.cmd.sendCommand(api.cmd.makeEntitySetNameCmd(vid, rec.name)) end)
      end
      cb(success and vid ~= nil, vid)
    end)
  end)
  note("buyVehicle", ok, err)
  if not ok then cb(false) end
end

function A.replaceVehicle(id, config, cb)
  simpleCmd("replaceVehicle", function() return api.cmd.makeVehicleReplaceCmd(id, makeVehicleConfig(config)) end, cb)
end

function A.sellVehicle(id, cb)
  simpleCmd("sellVehicle", function() return api.cmd.makeVehicleSellCmd({ id }) end, cb)
end

function A.setVehicleLine(vid, lineId, stop, cb)
  if not lineId then
    return simpleCmd("sendToDepot", function() return api.cmd.makeVehicleSendToDepotCmd(vid, false) end, cb)
  end
  simpleCmd("setLine", function() return api.cmd.makeVehicleSetLineCmd(vid, lineId, stop or 0) end, cb)
end

function A.renameEntity(id, name, cb)
  simpleCmd("setName", function() return api.cmd.makeEntitySetNameCmd(id, name) end, cb)
end

-- Linien --------------------------------------------------------------------------

-- Position einer Station: Transformation der Konstruktion, zu der sie gehört
local function stationPos(stationEntity)
  local con = api.engine.system.streetConnectorSystem.getConstructionEntityForStation(stationEntity)
  local c = comp(con, "CONSTRUCTION")
  if not c then return nil end
  local tf = mat4ToList(c.transf)
  return { x = tf[13], y = tf[14], z = tf[15] }
end

function A.listLines()
  local res = {}
  local ids = list(try("getLinesForPlayer", function()
    return api.engine.system.lineSystem.getLinesForPlayer(player())
  end))
  for _, id in ipairs(ids) do
    local ok, rec = pcall(function()
      local l = comp(id, "LINE")
      if not l then return nil end
      local stops = {}
      for _, s in ipairs(list(l.stops)) do
        local sg = comp(s.stationGroup, "STATION_GROUP")
        local st = sg and list(sg.stations)[(s.station or 0) + 1]
        stops[#stops + 1] = { pos = (st and stationPos(st)) or { x = 0, y = 0, z = 0 }, terminal = s.terminal or 0 }
      end
      local nameC = comp(id, "NAME")
      local colorC = comp(id, "COLOR")
      return {
        name = nameC and nameC.name or ("Linie " .. id), stops = stops,
        color = colorC and { colorC.color.x, colorC.color.y, colorC.color.z } or nil,
      }
    end)
    if ok and rec then res[id] = rec elseif not ok then note("readLine", false, rec) end
  end
  return res
end

local function stopFor(s)
  for _, st in ipairs(entitiesInArea({ x = s.pos.x, y = s.pos.y, r = 60 }, "STATION")) do
    local p = stationPos(st)
    if p and math.abs(p.x - s.pos.x) + math.abs(p.y - s.pos.y) < 3 then
      local group = api.engine.system.stationGroupSystem.getStationGroup(st)
      local sg = comp(group, "STATION_GROUP")
      for idx, member in ipairs(sg and list(sg.stations) or {}) do
        if member == st then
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
  local stops = {}
  for i, s in ipairs(rec.stops or {}) do
    local stop = stopFor(s)
    if not stop then error("Haltestelle nicht gefunden bei " .. s.pos.x .. "/" .. s.pos.y) end
    stops[i] = stop
  end
  line.stops = stops
  return line
end

local function color(rec)
  local c = rec.color or { 0.5, 0.5, 0.5 }
  return api.type.Vec3f.new(c[1], c[2], c[3])
end

function A.createLine(rec, cb)
  local ok, err = pcall(function()
    local cmd = api.cmd.makeLineCreateCmd(rec.name or "Linie", color(rec), player(), makeLine(rec))
    local function lines()
      return list(try("getLinesForPlayer", function()
        return api.engine.system.lineSystem.getLinesForPlayer(player())
      end))
    end
    local before = idSet(lines())
    send(cmd, function(res, success, _, unconfirmed)
      local lid = success and res and res.resultEntity or nil
      if unconfirmed then lid = newEntity(before, lines()) end
      cb(success and (lid ~= nil or not unconfirmed), lid)
    end)
  end)
  note("createLine", ok, err)
  if not ok then cb(false) end
end

function A.updateLine(id, rec, cb)
  simpleCmd("updateLine", function() return api.cmd.makeLineUpdateCmd(id, makeLine(rec)) end, function(ok)
    if ok and rec.name then pcall(function() api.cmd.sendCommand(api.cmd.makeEntitySetNameCmd(id, rec.name)) end) end
    if ok and rec.color then
      try("setLineColor", function() api.cmd.sendCommand(api.cmd.makeEntitySetColorCmd(id, color(rec))) end)
    end
    cb(ok)
  end)
end

function A.deleteLine(id, cb)
  simpleCmd("deleteLine", function() return api.cmd.makeLineDestroyCmd(id) end, cb)
end

-- Ereignisse der Bauwerkzeuge ---------------------------------------------------------
--
-- guiHandleEvent bekommt nach jeder Bauaktion "builder.proposalApply" mit der
-- Werkzeug-ID (constructionBuilder, streetTerminalBuilder, bulldozer,
-- trackBuilder, streetBuilder …) und ProposalEventData { proposal, data, result }.

function A.isBuildEvent(id, name) return name == "builder.proposalApply" end

-- Bereich einer Bauaktion aus dem Vorschlag
function A.eventArea(id, name, param)
  local pts = {}
  local function add(p) if p and p.x and p.y then pts[#pts + 1] = { x = p.x, y = p.y } end end
  local function addTf(m) local t = mat4ToList(m); add({ x = t[13], y = t[14] }) end
  pcall(function()
    local prop = param.proposal
    local sp = prop.proposal
    for _, n in ipairs(list(sp.addedNodes)) do add(n.comp.position) end
    for _, s in ipairs(list(sp.addedSegments)) do add(s.comp.position0); add(s.comp.position1) end
    for _, s in ipairs(list(sp.removedSegments)) do add(s.comp.position0); add(s.comp.position1) end
    for _, n in ipairs(list(sp.removedNodes)) do add(n.comp.position) end
    for _, c in ipairs(list(prop.toAdd)) do addTf(c.transf) end
    for _, id2 in ipairs(list(prop.toRemove)) do
      local c = comp(id2, "CONSTRUCTION")
      if c then addTf(c.transf) end
    end
  end)
  pcall(function()
    for _, id2 in ipairs(list(param.result)) do
      local c = comp(id2, "CONSTRUCTION")
      if c then addTf(c.transf) end
      local e = comp(id2, "BASE_EDGE")
      if e then add(e.position0); add(e.position1) end
    end
  end)
  if #pts == 0 then return nil end
  local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
  for _, p in ipairs(pts) do
    minX, minY = math.min(minX, p.x), math.min(minY, p.y)
    maxX, maxY = math.max(maxX, p.x), math.max(maxY, p.y)
  end
  local cx, cy = (minX + maxX) / 2, (minY + maxY) / 2
  return { x = cx, y = cy, r = math.sqrt((maxX - cx) ^ 2 + (maxY - cy) ^ 2) + 150 }
end

-- Construction.timeBuilt: "the in-game time when the construction was first
-- placed" – genau der Simulationsschritt, in dem das Bauwerk entstand.
-- OFFEN: Für Gleise/Straßen ohne Bauwerk nennt die Referenz keinen Zeitpunkt;
-- dann gilt die Spielzeit beim Ereignis.
function A.eventTime(param)
  local t
  pcall(function()
    for _, id2 in ipairs(list(param.result)) do
      local c = comp(id2, "CONSTRUCTION")
      local tb = c and tonumber(c.timeBuilt)
      if tb and (not t or tb > t) then t = tb end
    end
  end)
  return t
end

-- ProposalData.costs: "Total cost of the proposal, in game currency."
function A.eventCost(param)
  local ok, c = pcall(function() return param.data.costs end)
  if ok and type(c) == "number" then return c end
  return nil
end

-- Geländeänderung im Vorschlag? (Proposal.terrain.baseHeightMod: GridVec2f)
-- Ein Befehl, um Höhen direkt zu setzen, ist nicht dokumentiert. Gelände
-- erreicht die Mitspieler deshalb über den Kartenabgleich.
-- Reine Geländeformung: Der Vorschlag (api.type.Proposal) ändert Höhen
-- (terrain.baseHeightMod, ein GridVec2f), baut aber nichts. Gleise, Straßen und
-- Bahnhöfe formen beim Bau ebenfalls Gelände – das entsteht beim Mitspieler
-- durch denselben Bau von selbst und zählt hier nicht.
local function count(list)
  if list == nil then return 0 end
  local ok, n = pcall(function() return #list end)
  if ok and type(n) == "number" then return n end
  local c = 0
  pcall(function() for _ in pairs(list) do c = c + 1 end end)
  return c
end

function A.isTerrainChange(param)
  local ok, r = pcall(function()
    local p = param.proposal
    local g = p.terrain.baseHeightMod
    if not (g.width > 0 and g.height > 0) then return false end
    local sp = p.proposal     -- StreetProposal
    local builds = count(p.toAdd) + count(p.toRemove)
    if sp then
      builds = builds + count(sp.addedSegments) + count(sp.removedSegments) + count(sp.edgeObjectsToAdd)
    end
    return builds == 0
  end)
  return ok and r or false
end

-- Geländeformung übertragen ---------------------------------------------------
-- Laut Referenz nimmt makeWorldBuildProposalCmd auch einen vollständigen
-- api.type.Proposal; dessen terrain.baseHeightMod (GridVec2f: "Grid of
-- terrain height modifications of the proposal") ist genau das, was das
-- Geländewerkzeug ändert. Der Absender liest das Raster (Felder width,
-- height, x0, y0; at(pos) -> Vec2f), der Empfänger baut es nach.
-- OFFEN: GridVec2f hat laut Referenz keinen Setter. Versucht wird, den von
-- at() gelieferten Vec2f zu ändern (falls er auf die Zelle verweist); ob das
-- greift, wird sofort zurückgelesen. Greift es nicht, gibt es keinen
-- dokumentierten Weg – dann bleibt der Karten-Abgleich.
local TERRAIN_MAX_CELLS = 250000

function A.readTerrainMod(param)
  local ok, r = pcall(function()
    local g = param.proposal.terrain.baseHeightMod
    local w, h = g.width, g.height
    if not (w > 0 and h > 0) or w * h > TERRAIN_MAX_CELLS then return nil end
    local cells = {}       -- nur Zellen ungleich 0: { Index, x, y }
    for y = 0, h - 1 do
      for x = 0, w - 1 do
        local v = g:at(api.type.Vec2i.new(x, y))
        if v.x ~= 0 or v.y ~= 0 then cells[#cells + 1] = { y * w + x, v.x, v.y } end
      end
    end
    return { x0 = g.x0, y0 = g.y0, w = w, h = h, cells = cells }
  end)
  if not ok then note("readTerrainMod", false, r) return nil end
  return r
end

local terrainWritable = nil     -- nil: unbekannt, false: Raster nicht beschreibbar

function A.applyTerrain(rec, cb)
  local ok, err = pcall(function()
    if terrainWritable == false then error("Geländeraster nicht beschreibbar", 0) end
    local g = api.type.GridVec2f.new(rec.x0, rec.y0, rec.w, rec.h, 0)
    for _, c in ipairs(rec.cells or {}) do
      local i = c[1]
      local pos = api.type.Vec2i.new(i % rec.w, math.floor(i / rec.w))
      local v = g:at(pos)
      v.x, v.y = c[2], c[3]
      if terrainWritable == nil then
        local back = g:at(pos)
        terrainWritable = math.abs(back.x - c[2]) < 1e-4 and math.abs(back.y - c[3]) < 1e-4
        note("terrainWritable", terrainWritable, (not terrainWritable) and "at() liefert eine Kopie" or nil)
        if not terrainWritable then error("Geländeraster nicht beschreibbar", 0) end
      end
    end
    local p = api.type.Proposal.new()
    p.terrain.baseHeightMod = g
    local cmd = api.cmd.makeWorldBuildProposalCmd(p, nil, true, true)
    send(cmd, function(_, success)
      if success then cb(true) else cb(false, "Geländeänderung abgelehnt") end
    end)
  end)
  note("applyTerrain", ok, err)
  if not ok then cb(false, tostring(err)) end
end

-- Markierungen im Gelände (Position/Baubereich der Mitspieler) ---------------------------
-- api.gui.mission.setZoneCircle(key, center, radius, draw, drawColor, prohibitBuilding)

-- prohibitBuilding (6. Argument): im Kreis kann man nicht bauen. Der
-- Gleichtakt sperrt so die Stelle, an der ein Mitspieler gerade gebaut hat,
-- bis seine Aktion hier angekommen ist. OFFEN: ob die Sperre auch außerhalb
-- von Missionen greift, sagt die Referenz nicht.
function A.setMarker(id, pos, r, colorRGB, filled, noBuild)
  try(noBuild and "setMarker(Bauverbot)" or "setMarker", function()
    local c = colorRGB or { 1, 0.5, 0 }
    api.gui.mission.setZoneCircle(id, api.type.Vec2f.new(pos.x, pos.y), r, true,
      api.type.Vec4f.new(c[1] or 1, c[2] or 0.5, c[3] or 0, filled and 0.25 or 0.8), noBuild and true or false, false)
  end)
end

function A.clearMarker(id)
  try("clearMarker", function() api.gui.mission.removeZone(id) end)
end

-- Persistenz / Spielstand ------------------------------------------------------------

-- An den Engine-Teil des eigenen Game-Scripts schicken, der es mit
-- state:set() im Spielstand ablegt. Laut Referenz wird ein Befehl im nächsten
-- Simulationsschritt ausgeführt, der Rückruf ein Bild danach: cb(ok) kommt also
-- erst, wenn der Zustand wirklich übernommen ist (bei stehendem Spiel nie).
function A.persist(tbl, cb)
  local ok = try("persist", function()
    api.cmd.sendCommand(api.cmd.makeScriptingSendEventCmd("lanmp", "lanmp", "lanmpPersist", tbl),
      function(_, success) if cb then cb(success and true or false) end end)
    return true
  end)
  if not ok and cb then cb(false) end
end

-- Gleichtakt: Ereignis an den Simulationsteil des eigenen Game-Scripts
-- (handleEvent -> engine_exec.lua). Wie persist ein Befehl, der im nächsten
-- Simulationsschritt ausgeführt wird.
function A.sendEngine(param, cb)
  local ok = try("sendEngine", function()
    api.cmd.sendCommand(api.cmd.makeScriptingSendEventCmd("lanmp", "lanmp", "lanmpExec", param),
      function(_, success) if cb then cb(success and true or false) end end)
    return true
  end)
  if not ok and cb then cb(false) end
  return ok == true
end

-- app.saveGame(name, callBack, isMapEditor)
function A.saveGame(name, cb)
  local ok = try("saveGame", function()
    app.saveGame(name, function() cb(true) end, false)
    return true
  end)
  if not ok then cb(false) end
end

-- app.loadGame(saveId, isMapEditor) mit SaveGameId { saveGameName, saveGameNamespace }
function A.loadGame(name)
  return try("loadGame", function()
    local id = api.type.SavegameId.new()
    id.saveGameName = name
    id.saveGameNamespace = app.SaveGameNamespace.getSavegame()
    app.loadGame(id, false)
    return true
  end) or false
end

-- Namen der vorhandenen Spielstände (die Bridge findet damit den Spielstand-Ordner)
function A.saveGameNames()
  local res = {}
  local all = try("findAllSavegames", function()
    return app.findAllSavegames(app.SaveGameNamespace.getSavegame())
  end)
  for _, info in ipairs(list(all)) do
    local ok, n = pcall(function() return info.saveName end)
    if ok and n then res[#res + 1] = n end
    if #res >= 50 then break end
  end
  return res
end

function A.userDataFolder()
  return try("getUserDataFolder", function() return app.getUserDataFolder() end)
end

-- Determinismus-Test ----------------------------------------------------------------

-- api.cmd.debug.makeGamePerformSimulationStepsCmd(amount): "Advances the
-- simulation by a given number of steps" (Befehl der DEBUG-Gruppe).
-- OFFEN: ob Debug-Befehle im normalen Spiel ausgeführt werden und ob sie bei
-- angehaltenem Spiel rechnen – genau das prüft der Test mit (die Spielzeit
-- muss danach weiter sein).
function A.performSimulationSteps(n, cb)
  local ok = try("performSimulationSteps", function()
    api.cmd.sendCommand(api.cmd.debug.makeGamePerformSimulationStepsCmd(math.floor(n)), function(_, success)
      cb(success and true or false, (not success) and "Befehl vom Spiel abgelehnt" or nil)
    end)
    return true
  end)
  if not ok then
    local d = diag["performSimulationSteps"]
    cb(false, d and d.info or "Befehl nicht verfügbar")
  end
end

local function hashText(parts)
  local s = table.concat(parts)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 2147483629 end
  return string.format("%d/%d", #parts, h)
end

local function allEntities(typ)
  local ids = list(api.engine.getEntitiesWithComponent(CT(typ)))
  table.sort(ids)
  return ids
end

local MAX_PERSONS = 20000   -- mehr Personen würden die Messung zu lange anhalten

-- Messwerte der Simulation, für den Vergleich zwischen den Rechnern. Alle
-- Rechner haben denselben Spielstand geladen, also dieselben Entity-IDs.
-- Jeder Wert ist ein Text; was sich nicht lesen lässt, beginnt mit "?" (der
-- Fehler steht in der Diagnose) und wird beim Vergleich nicht gewertet.
--
-- opts.noIds (Schritt-Lockstep): ohne Entity-IDs. Nachgebaute Aktionen
-- (Straßen, Fahrzeuge) bekommen bei den anderen Rechnern andere IDs als beim
-- Bauenden; verglichen wird dann, was die Simulation daraus macht
-- (sortierte Positionen, Ziele als Anzahl, Stufen).
function A.simFingerprint(opts)
  local noIds = type(opts) == "table" and opts.noIds
  local function finish(parts)
    if noIds then table.sort(parts) end
    return hashText(parts)
  end
  local fp = {}
  local function part(key, fn)
    local ok, v = pcall(fn)
    note("simFingerprint." .. key, ok, (not ok) and tostring(v) or nil)
    fp[key] = ok and tostring(v) or ("?: " .. tostring(v))
  end
  -- GameTime.gameTime
  part("gt", function()
    return api.engine.getComponent(api.engine.util.getWorld(), CT("GAME_TIME")).gameTime
  end)
  part("money", function() return api.engine.util.finance.getPlayersBalance(player()) end)
  -- alle Fahrzeuge: Position (api.engine.util.vehicle.getPosition)
  part("vehicles", function()
    local parts = {}
    for _, id in ipairs(allEntities("TRANSPORT_VEHICLE")) do
      local p = api.engine.util.vehicle.getPosition(id)
      parts[#parts + 1] = noIds and string.format("%.2f,%.2f,%.2f;", p.x, p.y, p.z or 0)
        or string.format("%d:%.2f,%.2f,%.2f;", id, p.x, p.y, p.z or 0)
    end
    return finish(parts)
  end)
  -- Einwohner: Engine.Component.SimPerson (Ziel, Zufriedenheit)
  part("persons", function()
    local ids = allEntities("SIM_PERSON")
    local parts = {}
    for i = 1, math.min(#ids, MAX_PERSONS) do
      local sp = api.engine.getComponent(ids[i], CT("SIM_PERSON"))
      if noIds then
        -- SimPerson: moveModes (je Ziel) und travelTimes – ohne Entity-IDs
        local modes, tt = {}, 0
        for k, m in pairs(sp.moveModes or {}) do modes[#modes + 1] = tostring(k) .. "=" .. tostring(m) end
        table.sort(modes)
        for _, v in pairs(sp.travelTimes or {}) do tt = tt + (tonumber(v) or 0) end
        parts[#parts + 1] = string.format("%s,%.1f;", table.concat(modes, "/"), tt)
      else
        parts[#parts + 1] = string.format("%d:%s,%.4f;", ids[i], tostring(sp.targetOrAtEntity),
          sp.happiness or 0)
      end
    end
    return #ids .. "#" .. finish(parts)
  end)
  -- Stadtwachstum: Engine.Component.TownBuilding (Stufe, Baujahr)
  part("buildings", function()
    local parts = {}
    for _, id in ipairs(allEntities("TOWN_BUILDING")) do
      local b = api.engine.getComponent(id, CT("TOWN_BUILDING"))
      parts[#parts + 1] = noIds and string.format("%d,%s;", b.level or 0, tostring(b.timeBuilt))
        or string.format("%d:%d,%s;", id, b.level or 0, tostring(b.timeBuilt))
    end
    return finish(parts)
  end)
  -- Industrien: Engine.Component.Industry + StockList.thrownAwayCargo
  part("industries", function()
    local parts = {}
    for _, id in ipairs(allEntities("INDUSTRY")) do
      local ind = api.engine.getComponent(id, CT("INDUSTRY"))
      local sl = ind.stockList and api.engine.getComponent(ind.stockList, CT("STOCK_LIST"))
      local rec = string.format("%d,%.5f,%s,%s;", ind.level or 0, ind.upgradeProgress or 0,
        tostring(ind.closureTimeStamp), tostring(sl and sl.thrownAwayCargo))
      parts[#parts + 1] = noIds and rec or (string.format("%d:", id) .. rec)
    end
    return finish(parts)
  end)
  return fp
end

-- Daten an die Oberfläche schicken: "Fire a react event (same as
-- react.fireEvent() but from outside of react)". Die Spielleiste empfängt sie
-- mit react.onEvent(name, …).
function A.pushUi(name, param)
  return try("fireReactEvent", function() api.gui.fireReactEvent(name, param); return true end) == true
end

function A.log(msg)
  if debugPrint then debugPrint(msg) else print(msg) end
end

function A.diagnose()
  local res = {}
  for _, d in pairs(diag) do res[#res + 1] = d end
  table.sort(res, function(a, b) return a.name < b.name end)
  return res
end

return A
