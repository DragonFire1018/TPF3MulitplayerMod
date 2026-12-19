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
    -- Unterobjekt: lesen, ändern, zurückschreiben (siehe makeSegment)
    local cat = e.category
    cat.type = api.type.JournalEntry.Type.OTHER
    e.category = cat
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

-- Liste von IDs aus einem Ergebnis, das auch eine Tabelle {id=true} oder
-- {[i]=id} mit Lücken sein kann (OFFEN: die Referenz nennt den genauen Typ
-- von getEntitiesWithComponent nicht).
local function idList(x)
  local r = list(x)
  if #r > 0 or type(x) ~= "table" then return r end
  for k, v in pairs(x) do
    if type(v) == "number" then r[#r + 1] = v
    elseif type(k) == "number" then r[#r + 1] = k end
  end
  table.sort(r)
  return r
end

local function circleIds(x, y, r, typ)
  return idList(try("findEntitiesInCircle(" .. typ .. ")", function()
    return api.engine.util.octree.findEntitiesInCircle(api.type.Vec2f.new(x, y), r, CT(typ))
  end))
end

-- Ganze Karte: getEntitiesWithComponent; liefert das nichts (im Spiel 0.5.24:
-- "Infrastruktur eingelesen: 0 Kanten" trotz Gleisen/Straßen – danach galt
-- nach jedem Laden alles als neu gebaut und Kantenteilungen fehlte die
-- entfernte Kante), wird die Karte in Kreisen abgesucht.
local GRID_R, GRID_MAX = 4000, 32000

-- 0.5.26: Alle Kanten über das Straßennetz. Die Schleife über alle Objekte mit
-- einer Komponente lehnt das Spiel für BASE_EDGE/BASE_NODE ab ("Cannot loop
-- over this component type" – im Spiel von MPFever festgestellt; bei uns im
-- Log 0.5.24 nach jedem Laden "0 Kanten"). streetSystem.getNode2SegmentMap()
-- liefert jeden Knoten mit seinen Kanten.
local function allEdgeIds()
  local m = try("getNode2SegmentMap", function()
    return api.engine.system.streetSystem.getNode2SegmentMap()
  end)
  if not m then return {} end
  local seen, out = {}, {}
  pcall(function()
    for _, segs in pairs(m) do
      local n = 0
      pcall(function() n = #segs end)
      for i = 1, n do
        local e = segs[i]
        if type(e) == "number" and not seen[e] then seen[e] = true; out[#out + 1] = e end
      end
    end
  end)
  table.sort(out)
  return out
end

A.allEdgeIds = allEdgeIds

-- 0.5.31: Kanten an bestimmten Knoten (Knoten-ID -> Liste der Kanten-IDs).
-- Nur die gefragten Knoten; nil, wenn das Netz nicht lesbar ist.
-- OFFEN: ob die Karte von getNode2SegmentMap() direkt mit der Knoten-ID
-- indiziert werden kann, ist nicht dokumentiert – erst direkt, sonst über pairs.
local function segmentsAtNodes(ids)
  local m = try("getNode2SegmentMap", function()
    return api.engine.system.streetSystem.getNode2SegmentMap()
  end)
  if not m then return nil end
  local want = {}
  for _, id in ipairs(ids) do want[id] = true end
  local out = {}
  local function list(segs)
    local r, n = {}, 0
    pcall(function() n = #segs end)
    for i = 1, n do
      local e = segs[i]
      if type(e) == "number" then r[#r + 1] = e end
    end
    return r
  end
  local direct = pcall(function()
    for _, id in ipairs(ids) do
      local segs = m[id]
      if segs ~= nil then out[id] = list(segs) end
    end
  end)
  if not direct then out = {} end
  local missing = false
  for _, id in ipairs(ids) do if not out[id] then missing = true end end
  if missing then
    local okP = pcall(function()
      for nid, segs in pairs(m) do
        if want[nid] and not out[nid] then out[nid] = list(segs) end
      end
    end)
    if not okP then return nil end
  end
  return out
end

A.segmentsAtNodes = segmentsAtNodes

local function entitiesInArea(area, typ)
  if area.r >= WORLD_R then
    if typ == "BASE_EDGE" then
      local ids = allEdgeIds()
      if #ids > 0 then return ids end
    end
    local ids = idList(try("getEntitiesWithComponent(" .. typ .. ")", function()
      return api.engine.getEntitiesWithComponent(CT(typ))
    end))
    if #ids > 0 then return ids end
    local seen, out = {}, {}
    local step = GRID_R * 1.4
    for x = -GRID_MAX, GRID_MAX, step do
      for y = -GRID_MAX, GRID_MAX, step do
        for _, id in ipairs(circleIds(x, y, GRID_R, typ)) do
          if not seen[id] then seen[id] = true; out[#out + 1] = id end
        end
      end
    end
    table.sort(out)
    if #out > 0 then
      print(string.format("[lanmp] Karte in Kreisen abgesucht: %d %s gefunden", #out, typ))
    end
    return out
  end
  return circleIds(area.x, area.y, area.r, typ)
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

-- LaneConfig (Referenz: speed, width, height, forward, transportModes, offset)
-- transportModes wird mit Index 0..15 gelesen (wie MPFever); bis 0.5.22 lief
-- pairs() darüber, was bei einem Spiel-Vektor nicht die Indizes liefert.
local function readLanes(e)
  local ok, res = pcall(function()
    local out = {}
    for _, l in ipairs(list(e.laneConfigs)) do
      local modes = {}
      for j = 0, 15 do
        local on = false
        pcall(function() on = l.transportModes[j] == true end)
        if on then modes[#modes + 1] = j end
      end
      out[#out + 1] = { speed = l.speed, width = l.width, height = l.height,
        forward = l.forward and true or false, offset = l.offset, modes = modes }
    end
    return out
  end)
  if ok and #res > 0 then return res end
  return nil
end

-- transportModes liest ab Index 0, Schreibzugriffe landen aber womöglich um
-- eins verschoben (Befund von MPFever: tm[j] = x landet bei j-1). Einmal
-- gemessen, damit eine neu gebaute Spur ihre Verkehrsarten behält – verschoben
-- meldete das Spiel bis 0.5.20 "Sidewalk in inner lane".
local tmShift = nil
local function transportModesShift()
  if tmShift ~= nil then return tmShift end
  tmShift = 0
  pcall(function()
    local lc = api.type.LaneConfig.new()
    local tm = lc.transportModes
    for j = 0, 15 do tm[j] = false end
    tm[3] = true
    lc.transportModes = tm
    local back = lc.transportModes
    if back[3] == true then tmShift = 0 elseif back[2] == true then tmShift = 1 end
  end)
  return tmShift
end

-- Spuren einer neuen Kante: jede Spur neu als api.type.LaneConfig, Felder
-- einzeln gesetzt (so baut MPFever die Spuren im Spiel). Eine neue Kante ohne
-- Spuren lässt makeWorldBuildProposalCmd mit "Unknown exception" scheitern;
-- die Liste der Vorlage direkt zuzuweisen (0.5.21/0.5.22) brachte genau das.
local function buildLanes(src)
  local shift = transportModesShift()
  local out = {}
  for i, m in ipairs(src) do
    local lc = api.type.LaneConfig.new()
    for _, k in ipairs({ "speed", "width", "height", "offset" }) do
      if tonumber(m[k]) then pcall(function() lc[k] = tonumber(m[k]) end) end
    end
    pcall(function() lc.forward = m.forward and true or false end)
    if type(m.modes) == "table" then
      pcall(function()
        local on = {}
        for _, j in ipairs(m.modes) do on[j] = true end
        local tm = lc.transportModes
        for j = 0, 15 do pcall(function() tm[j + shift] = on[j] == true end) end
        lc.transportModes = tm
      end)
    end
    out[i] = lc
  end
  return out
end

-- BaseEdge.edgeDecorations {{integer, boolean}}: die Zahl ist der Index in
-- api.res.edgeDecorationRep; übertragen wird der Name (Index je PC gleich?
-- OFFEN – der Name ist sicher).
local function readDecorations(e)
  local ok, res = pcall(function()
    local out = {}
    for _, d in ipairs(list(e.edgeDecorations)) do
      local idx, flag = d[1], d[2]
      local name = idx and api.res.edgeDecorationRep.getName(idx)
      if name then out[#out + 1] = { name, flag and true or false } end
    end
    return out
  end)
  if ok and #res > 0 then return res end
  return nil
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
  -- Straßentyp-Zahl der Kante (BaseEdge.roadType), für den Nachbau wie bei MPFever
  if tonumber(e.roadType) then rec.rt = tonumber(e.roadType) end
  -- Fahrspuren, Gleisabstand, Verzierungen und Bauschutz der Kante. Ohne sie
  -- baute der Mitspieler die Kante nur mit den Spuren der Vorlage nach; das
  -- Spiel lehnte Gleisbauten dann ab (0.5.18: "Bauvorschlag abgelehnt").
  -- Spuren und Abstand gehen außerhalb von data mit: data ist Teil der
  -- Signatur und des Fingerabdrucks, Fließkommazahlen dort würden über JSON
  -- winzig abweichen.
  rec.lanes = readLanes(e)
  local okD, dist = pcall(function() return e.distance end)
  if okD and tonumber(dist) then rec.dist = tonumber(dist) end
  local okL, locked = pcall(function() return e.roadDevelopmentLocked end)
  if okL and locked == true then rec.locked = true end
  local deco = readDecorations(e)
  if deco then rec.data.deco = deco end
  if not isTrack then
    local st = comp(id, "BASE_EDGE_STREET")
    if st then
      pcall(function()
        local a0, a1 = tonumber(st.precedenceNode0), tonumber(st.precedenceNode1)
        if a0 or a1 then rec.prec = { a0, a1 } end
      end)
    end
  end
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
      -- Hilfs-Konstruktionen der Mod (Bäume/Gelände) zählen nicht als Bauwerke
      if A.isHelperConstruction(c.fileName) then return nil end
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

-- Steht unter dieser Kennung noch dieselbe Kante (gleiche Endpunkte)?
-- 0.5.29: Das Spiel vergibt frei gewordene Kennungen sofort neu (Log 0.5.28,
-- Aktion #14: die geteilte Landstraße 101092-101093 war weg, ihre Kennung
-- gehörte schon etwas Neuem). entityExists allein hielt sie für "noch da",
-- darum fehlte ihr Abriss im Bau und der Mitspieler lehnte ihn ab.
function A.edgeStillThere(id, p0, p1)
  local e = comp(id, "BASE_EDGE")
  if not e or not p0 or not p1 then return false end
  local a, b = vec(e.position0), vec(e.position1)
  local function same(u, v) return math.abs(u.x - v.x) + math.abs(u.y - v.y) < 1.0 end
  return (same(a, p0) and same(b, p1)) or (same(a, p1) and same(b, p0))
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

-- Endpunkt einer Kante: Lage wie bisher, die Höhe darf mehr abweichen
-- (0.5.30). Ist das Gelände beim Mitspieler nur etwas anders geformt, lag
-- eine Kante 1 m höher oder tiefer und wurde nicht gefunden: Die alte Kante
-- blieb dann liegen, die neue kollidierte („Bau nicht möglich“) und die
-- Karte wurde neu abgeglichen – oft beim Anschluss an bestehende Straßen.
local function nearEnd(a, b)
  return math.abs(a.x - b.x) + math.abs(a.y - b.y) < 1.0 and math.abs((a.z or 0) - (b.z or 0)) < 4.0
end

local function findEdge(p0, p1)
  local mid = { x = (p0.x + p1.x) / 2, y = (p0.y + p1.y) / 2,
    r = 20 + math.sqrt((p0.x - p1.x) ^ 2 + (p0.y - p1.y) ^ 2) / 2 }
  local loose
  for _, id in ipairs(entitiesInArea(mid, "BASE_EDGE")) do
    local e = comp(id, "BASE_EDGE")
    if e then
      local a, b = vec(e.position0), vec(e.position1)
      if (near(a, p0) and near(b, p1)) or (near(a, p1) and near(b, p0)) then return id end
      if not loose and ((nearEnd(a, p0) and nearEnd(b, p1)) or (nearEnd(a, p1) and nearEnd(b, p0))) then
        loose = id
      end
    end
  end
  return loose
end

-- Punkte entlang einer Kante (kubische Hermite-Kurve wie im Spiel; ohne
-- Tangenten die gerade Strecke)
local function edgePoints(p0, p1, t0, t1, n)
  local pts = {}
  for i = 0, n do
    local s = i / n
    if t0 and t1 then
      local s2, s3 = s * s, s * s * s
      local h00, h10, h01, h11 = 2 * s3 - 3 * s2 + 1, s3 - 2 * s2 + s, -2 * s3 + 3 * s2, s3 - s2
      pts[#pts + 1] = { x = h00 * p0.x + h10 * t0.x + h01 * p1.x + h11 * t1.x,
                        y = h00 * p0.y + h10 * t0.y + h01 * p1.y + h11 * t1.y }
    else
      pts[#pts + 1] = { x = p0.x + (p1.x - p0.x) * s, y = p0.y + (p1.y - p0.y) * s }
    end
  end
  return pts
end

local function distToPolyline(p, pts)
  local best = math.huge
  for i = 1, #pts - 1 do
    local a, b = pts[i], pts[i + 1]
    local dx, dy = b.x - a.x, b.y - a.y
    local l2 = dx * dx + dy * dy
    local t = l2 > 0 and math.max(0, math.min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) or 0
    local ex, ey = a.x + dx * t - p.x, a.y + dy * t - p.y
    local d = math.sqrt(ex * ex + ey * ey)
    if d < best then best = d end
  end
  return best
end

-- Zu entfernende Kante, die es hier so nicht gibt: Hat das Spiel des
-- Mitspielers sie schon in Stücke geteilt (Stadtstraße, die hier an anderer
-- Stelle angeschlossen ist), liegen diese Stücke ganz auf ihr. Die werden
-- entfernt, statt die Kante stillschweigend stehen zu lassen (0.5.30).
local COVER_TOL = 2.0
local function findEdgePieces(r)
  local pts = edgePoints(r.p0, r.p1, r.t0, r.t1, 16)
  local len = math.sqrt((r.p0.x - r.p1.x) ^ 2 + (r.p0.y - r.p1.y) ^ 2)
  local area = { x = (r.p0.x + r.p1.x) / 2, y = (r.p0.y + r.p1.y) / 2, r = 20 + len / 2 }
  local res = {}
  for _, id in ipairs(entitiesInArea(area, "BASE_EDGE")) do
    local e = comp(id, "BASE_EDGE")
    if e then
      local isTrack = e.roadType == enum("RoadType").TRACK
      if not r.kind or (r.kind == "TRACK") == isTrack then
        local a, b = vec(e.position0), vec(e.position1)
        local mid = edgePoints(a, b, vec(e.tangent0), vec(e.tangent1), 2)[2]
        if distToPolyline(a, pts) <= COVER_TOL and distToPolyline(b, pts) <= COVER_TOL
            and distToPolyline(mid, pts) <= COVER_TOL
            and math.abs(a.x - b.x) + math.abs(a.y - b.y) > 0.5 then
          res[#res + 1] = id
        end
      end
    end
  end
  return res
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
-- Bauart "mp" (0.5.24): genau die Felder und die Reihenfolge, mit denen
-- MPFever Straßen und Gleise neu baut (sein Computer-Gegner baut so im Spiel
-- erprobt Straßen zu Industrien und Gleise): Spuren der Vorlage direkt, dann
-- Knoten, Lage, Tangenten, Kantentyp, Vorlage/Stil/Straßentyp; Vorfahrt 2/2;
-- Besitzer. Nichts sonst (keine Verzierungen, kein Gleisabstand).
local function makeSegmentMp(e, entityId, node0, node1)
  local tmpl = streetTemplate(e.data.template)
  local seg = api.type.SegmentAndEntity.new()
  seg.entity = entityId
  seg.type = e.kind == "TRACK" and 1 or 0
  local c = seg.comp
  c.laneConfigs = tmpl.laneConfigs
  c.node0, c.node1 = node0, node1
  c.tangent0, c.tangent1 = v3(e.t0), v3(e.t1)
  local BT = enum("BaseEdgeType")
  c.type, c.typeIndex = BT.NORMAL, -1
  if e.data.bridge then
    c.type, c.typeIndex = BT.BRIDGE, api.res.bridgeTypeRep.find(e.data.bridge)
  elseif e.data.tunnel then
    c.type, c.typeIndex = BT.TUNNEL, api.res.tunnelTypeRep.find(e.data.tunnel)
  end
  pcall(function()
    c.position0 = v3(e.p0)
    c.position1 = v3(e.p1)
  end)
  c.roadTemplate = e.data.template
  local style = e.data.style or tmpl.streetStyle
  if style then c.roadStyle = style end
  local rt = tonumber(e.rt)
  if rt == nil then pcall(function() rt = tonumber(tmpl.roadType) end) end
  c.roadType = rt or 0
  seg.comp = c
  pcall(function()
    local prec = type(e.prec) == "table" and e.prec or {}
    local se = seg.streetEdge
    se.precedenceNode0 = tonumber(prec[1]) or 2
    se.precedenceNode1 = tonumber(prec[2]) or 2
    seg.streetEdge = se
  end)
  if not e.town and e.owned ~= false then
    pcall(function()
      local po = seg.playerOwned
      if po == nil then po = api.type.PlayerOwned.new() end
      po.player = player()
      seg.playerOwned = po
    end)
  end
  return seg
end

local function makeSegment(e, entityId, node0, node1, style_)
  if style_ == "mp" then return makeSegmentMp(e, entityId, node0, node1) end
  local tmpl = streetTemplate(e.data.template)
  local seg = api.type.SegmentAndEntity.new()
  seg.entity = entityId
  seg.type = e.kind == "TRACK" and 1 or 0
  -- Unter-Objekte (comp, streetEdge, playerOwned) liest das Spiel womöglich
  -- als Kopie: lesen, ändern, ganz zurückschreiben (so macht es auch MPFever,
  -- und so steht es dort für comp, streetEdge und den streetProposal). Bis
  -- 0.5.19 wurden die Felder direkt gesetzt – blieben sie in einer Kopie,
  -- hatte die Kante keine Knoten.
  local c = seg.comp
  c.node0 = node0
  c.node1 = node1
  -- BaseEdge.position0/1: "World position of the start/end of the edge (at
  -- node0/node1)" – bis 0.5.18 blieben sie leer (0/0/0)
  pcall(function()
    c.position0 = v3(e.p0)
    c.position1 = v3(e.p1)
  end)
  c.tangent0 = v3(e.t0)
  c.tangent1 = v3(e.t1)
  c.roadTemplate = e.data.template
  c.roadType = tmpl.roadType
  -- Spuren: die der Kante des Absenders (wie MPFever), sonst die der Vorlage,
  -- jeweils als neue LaneConfig-Objekte. Bis 0.5.20 wurden die Verkehrsarten
  -- verschoben geschrieben ("Sidewalk in inner lane", danach Absturz
  -- "person0 == person1"); 0.5.21/0.5.22 wiesen die Liste der Vorlage direkt
  -- zu – das Spiel lehnte den Befehl dann mit "Unknown exception" ab.
  local src = (type(e.lanes) == "table" and #e.lanes > 0) and e.lanes or readLanes(tmpl)
  local okLanes, errLanes = pcall(function()
    if not (src and api.type.LaneConfig and api.type.LaneConfig.new) then error("keine LaneConfig") end
    c.laneConfigs = buildLanes(src)
  end)
  if not okLanes then
    note("edgeLanes", false, errLanes)
    local okT, errT = pcall(function() c.laneConfigs = tmpl.laneConfigs end)
    if not okT then error("Fahrspuren der Vorlage " .. e.data.template .. " nicht übernehmbar: " .. tostring(errT), 0) end
  end
  if tonumber(e.dist) then pcall(function() c.distance = tonumber(e.dist) end) end
  if e.locked then pcall(function() c.roadDevelopmentLocked = true end) end
  if type(e.data.deco) == "table" then
    local okD, errD = pcall(function()
      local deco = {}
      for _, d in ipairs(e.data.deco) do
        local idx = api.res.edgeDecorationRep.find(d[1])
        if idx and idx >= 0 then deco[#deco + 1] = { idx, d[2] and true or false } end
      end
      c.edgeDecorations = deco
    end)
    if not okD then note("edgeDecorations", false, errD) end
  end
  local style = e.data.style or tmpl.streetStyle
  if style then c.roadStyle = style end
  local BT = enum("BaseEdgeType")
  c.type = BT.NORMAL
  c.typeIndex = -1
  if e.data.bridge then
    c.type = BT.BRIDGE
    c.typeIndex = api.res.bridgeTypeRep.find(e.data.bridge)
  elseif e.data.tunnel then
    c.type = BT.TUNNEL
    c.typeIndex = api.res.tunnelTypeRep.find(e.data.tunnel)
  end
  seg.comp = c
  -- Vorfahrt an den Knoten (BaseEdgeStreet.precedenceNode0/1) wie beim Absender
  -- (ohne Angabe 2 wie bei MPFever; ein neues streetEdge ist sonst leer)
  do
    local prec = type(e.prec) == "table" and e.prec or {}
    pcall(function()
      local se = seg.streetEdge
      se.precedenceNode0 = tonumber(prec[1]) or 2
      se.precedenceNode1 = tonumber(prec[2]) or 2
      seg.streetEdge = se
    end)
  end
  -- Stadtstraßen (vom Absender als town markiert) gehören niemandem
  if not e.town and e.owned ~= false then
    -- wie MPFever: ein neues PlayerOwned (das der neuen Kante ist womöglich leer/nil)
    local okP = pcall(function()
      local po = api.type.PlayerOwned.new()
      po.player = player()
      seg.playerOwned = po
    end)
    if not okP then
      pcall(function()
        local po = seg.playerOwned
        po.player = player()
        seg.playerOwned = po
      end)
    end
  end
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

local function newContext(tool)
  local ctx = api.type.Context.new()
  if tool then
    -- wie das Straßenwerkzeug (MPFever, Straßenbau seines Computer-Gegners):
    -- Gebäude im Weg einsammeln, Gelände angleichen, Felder einsammeln
    pcall(function() ctx.gatherBuildings = true end)
    pcall(function() ctx.checkTerrainAlignment = true end)
    pcall(function() ctx.cleanupStreetGraph = false end)
    pcall(function() ctx.gatherFields = true end)
  end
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
-- Fahrspuren (siehe makeSegment), ist offen.
--
-- 0.5.19: Die Referenz (api.engine.Entity) sagt: "the base game's track
-- builder gives new nodes the ids -3 and -4 and refers to them from the new
-- edge's node0 / node1" – Kanten und Knoten teilen sich also einen Zähler,
-- die Kanten zuerst (EdgeObject.edgeEntity: "must be a new edge in
-- edgesToAdd, starting from -1"). Bis 0.5.18 kam zuerst "perList" (Knoten -1
-- und Kante -1 gleichzeitig); der Befehl ließ sich erstellen, das Spiel
-- lehnte ihn aber beim Ausführen ab – und eine andere Nummerierung wurde nie
-- versucht. Jetzt: zuerst "edgesFirst" (Kanten -1..-E, Knoten ab -(E+1)),
-- dann "shared", dann "perList"; versucht wird die nächste auch dann, wenn
-- das Spiel den Vorschlag beim Ausführen ablehnt. Gemerkt wird eine
-- Nummerierung erst, wenn ein Bau mit Kanten damit wirklich gelungen ist.
-- 0.5.22: Abgleich mit MPFever, dessen Nachbau per SimpleProposal im Spiel
-- erprobt ist: "A script proposal numbers new nodes and new segments
-- separately from -1" – die Zählung -3/-4 der Referenz gilt für die
-- Vorschläge des Bauwerkzeugs selbst. Deshalb wieder "perList" zuerst.
local ID_MODES = { "perList", "edgesFirst", "shared" }

-- Kontext des Bauvorschlags. Alle Beispiele des Spiels für Bauwerke
-- (SimpleProposal.constructionsToAdd) übergeben nil, bridge_and_tunnel.tl
-- einen api.type.Context. Im Spiel (v0.5.8) scheiterte ein Bauwerk mit
-- "Unknown exception" schon beim Erstellen des Befehls – mit Kontext.
-- Versucht werden beide; die angenommene Variante wird gemerkt.
-- OFFEN: welche das Spiel verlangt.
local CTX_MODES = { "context", "nil" }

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

local function buildProposal(op, mode, segStyle)
    local proposal = api.type.SimpleProposal.new()
    local sp = proposal.streetProposal
    local nodesToAdd, edgesToAdd, edgesToRemove, objToRemove, objToAdd = {}, {}, {}, {}, {}
    local removed = {}       -- Kanten-ID -> true
    local counters = { node = -1, edge = -1 }
    local function newId(kind)
      local key = mode == "shared" and "node" or kind
      local id = counters[key]
      counters[key] = id - 1
      -- split: Kanten in einem eigenen Bereich (-1001, -1002 …), wie MPFever
      if mode == "split" and kind == "edge" then return id - 1000 end
      return id
    end

    -- Bestehende Knoten, an denen sich Kanten ändern. Ihre Knoten-Konfiguration
    -- (BASE_NODE_CONFIG, z. B. Weichen/Kreuzungen) nennt die Kanten dort; wie bei
    -- MPFever wird sie mit entfernt (SimpleStreetProposal.nodeConfigsToRemove),
    -- das Spiel legt sie neu an. Nur vorhandene: eine fehlende zu entfernen
    -- ist laut MPFever ein Abbruch im Spiel.
    local touched, touchedList = {}, {}
    local function touch(id)
      if type(id) == "number" and id >= 0 and not touched[id] then
        touched[id] = true
        touchedList[#touchedList + 1] = id
      end
    end

    local newNodes = {}
    local function nodeFor(p)
      local key = string.format("%.1f/%.1f/%.1f", p.x, p.y, p.z or 0)
      if newNodes[key] then return newNodes[key] end
      local existing = findNode(p)
      if existing then newNodes[key] = existing; touch(existing); return existing end
      local n = api.type.NodeAndEntity.new()
      n.entity = newId("node")
      local nc = n.comp
      nc.position = v3(p)
      n.comp = nc
      nodesToAdd[#nodesToAdd + 1] = n
      newNodes[key] = n.entity
      return n.entity
    end

    local function removeEdge(id)
      if removed[id] then return end
      removed[id] = true
      edgesToRemove[#edgesToRemove + 1] = id
      pcall(function()
        local be = api.engine.getComponent(id, CT("BASE_EDGE"))
        if be then touch(be.node0); touch(be.node1) end
      end)
    end

    -- 1) zu entfernende Kanten
    for _, r in ipairs(op.edgesRemove or {}) do
      local id = findEdge(r.p0, r.p1)
      if id then
        removeEdge(id)
      else
        local pieces = findEdgePieces(r)
        local msg
        if #pieces > 0 then
          msg = string.format("Kante %.0f/%.0f–%.0f/%.0f hier in %d Stück(en): alle entfernt",
            r.p0.x, r.p0.y, r.p1.x, r.p1.y, #pieces)
          for _, pid in ipairs(pieces) do removeEdge(pid) end
        else
          msg = string.format("Kante %.0f/%.0f–%.0f/%.0f hier nicht vorhanden (schon weg)",
            r.p0.x, r.p0.y, r.p1.x, r.p1.y)
        end
        if A.buildLog then A.buildLog(msg) end
      end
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
        local seg = makeSegment(e, id, nodeFor(e.p0), nodeFor(e.p1), segStyle)
        edgesToAdd[#edgesToAdd + 1] = seg
        local t = { id = id, rec = e, objects = {}, seg = seg }
        -- Ersetzt die neue Kante eine entfernte (Ausbau), bleiben deren Objekte
        -- hier erhalten – auch solche, die der Absender noch nicht kannte
        -- (gleichzeitig gesetzte Signale). Doppelte filtert Schritt 3.
        local cur = existing and readEdge(existing)
        if cur then
          for _, x in ipairs(cur.objects) do
            objToRemove[#objToRemove + 1] = x.entity
            local param, left = objectOnEdge({ p0 = cur.p0, param = x.param, left = x.left }, e.p0)
            t.objects[#t.objects + 1] = { model = x.model, param = param, left = left, oneWay = x.oneWay,
              name = x.name, kind = x.kind }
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
      local seg = makeSegment(cur, nid, nodeFor(cur.p0), nodeFor(cur.p1), segStyle)
      edgesToAdd[#edgesToAdd + 1] = seg
      t = { id = nid, rec = cur, objects = {}, seg = seg }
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
            name = o.name, kind = o.kind }
        end
      end
    end
    -- Neue Objekte stehen auch in der Objektliste ihrer neuen Kante
    -- (BaseEdge.objects: Paare aus Entität und EdgeObjectType), mit einer
    -- vorläufigen Nummer je Objekt. OFFEN: die Referenz nennt diese Nummern
    -- nicht; -400000000 - (Index in edgeObjectsToAdd, ab 0) ist die Form, die
    -- MPFever im Spiel benutzt. Scheitert der Bau daran, baut applyBuild
    -- zuletzt ohne Signale/Objekte.
    local EOT = nil
    if #newEdgeList > 0 then
      local okE, en = pcall(enum, "EdgeObjectType")
      if okE then EOT = en end
    end
    for _, t in ipairs(newEdgeList) do
      local refs = {}
      for _, x in ipairs(t.objects) do
        local kindCode
        if x.kind == "SIGNAL" or x.kind == "WAYPOINT" then kindCode = EOT and EOT.SIGNAL
        else kindCode = EOT and (x.left and EOT.STOP_LEFT or EOT.STOP_RIGHT) end
        refs[#refs + 1] = { -400000000 - #objToAdd, kindCode }
        local eo = api.type.SimpleStreetProposal.EdgeObject.new()
        -- 0.5.33: wieder die Kanten-ID selbst. Die 0.5.32-Umrechnung (-1001 ->
        -- -1) bestand die Prüfung in proposal_util.cpp:206, ließ das Spiel
        -- beim Beitretenden aber im Probelauf abstürzen (Spiel-Log 0.5.32,
        -- Weiche mit Signal). Vorschläge mit Objekten auf neuen Kanten laufen
        -- darum nur noch mit fortlaufender Nummerierung (sendBuild, ohne "split").
        eo.edgeEntity = t.id
        eo.param = x.param
        eo.left = x.left and true or false
        eo.oneWay = x.oneWay and true or false
        eo.model = x.model
        eo.playerEntity = player()
        if x.name then eo.name = x.name end
        objToAdd[#objToAdd + 1] = eo
      end
      if #refs > 0 and t.seg then
        local okO, errO = pcall(function()
          local c = t.seg.comp
          c.objects = refs
          t.seg.comp = c
        end)
        if not okO then note("edgeObjectRefs", false, errO) end
      end
    end

    -- edgesFirst: Kanten wurden -1..-E vergeben, Knoten -1..-N; Knoten nach
    -- hinten schieben (-(E+1) ..)
    if mode == "edgesFirst" and #edgesToAdd > 0 then
      local shift = #edgesToAdd
      for _, n in ipairs(nodesToAdd) do n.entity = n.entity - shift end
      for _, seg in ipairs(edgesToAdd) do
        local c = seg.comp
        if c.node0 < 0 then c.node0 = c.node0 - shift end
        if c.node1 < 0 then c.node1 = c.node1 - shift end
        seg.comp = c
      end
    end
    -- 0.5.31: Bestehende Knoten, an denen danach keine Kante mehr hängt, mit
    -- entfernen (SimpleStreetProposal.nodesToRemove). Die Werkzeuge des Spiels
    -- tun das (bei MPFever in jedem übertragenen Vorschlag zu sehen); ohne
    -- lehnte das Spiel im Test 0.5.30 jeden Vorschlag mit "Unknown exception"
    -- ab, der einen Knoten ohne Kanten zurückließ (Straßenübergang: Knoten 8634;
    -- Abriss der Gleiskette 26476/26475), alle anderen gingen durch.
    -- Nur wenn die Kanten am Knoten sicher lesbar sind.
    local orphans, orphanSet = {}, {}
    if #edgesToRemove > 0 and #touchedList > 0 then
      local segsAt = segmentsAtNodes(touchedList)
      if segsAt then
        local usedByNew = {}
        for _, seg in ipairs(edgesToAdd) do
          pcall(function()
            local c = seg.comp
            usedByNew[c.node0] = true
            usedByNew[c.node1] = true
          end)
        end
        for _, id in ipairs(touchedList) do
          local segs = segsAt[id]
          if segs and not usedByNew[id] then
            local left = 0
            for _, e in ipairs(segs) do if not removed[e] then left = left + 1 end end
            if left == 0 then orphans[#orphans + 1] = id; orphanSet[id] = true end
          end
        end
      end
    end
    if #orphans > 0 then
      local okR, errR = pcall(function() sp.nodesToRemove = orphans end)
      note("nodesToRemove", okR, errR)
    end
    sp.nodesToAdd = nodesToAdd
    sp.edgesToAdd = edgesToAdd
    sp.edgesToRemove = edgesToRemove
    sp.edgeObjectsToRemove = objToRemove
    sp.edgeObjectsToAdd = objToAdd
    local configs = {}
    for _, id in ipairs(touchedList) do
      local okC, nc = pcall(api.engine.getComponent, id, CT("BASE_NODE_CONFIG"))
      -- wie bei MPFever: entfernte Knoten nicht zusätzlich in nodeConfigsToRemove
      if okC and nc and not orphanSet[id] then configs[#configs + 1] = id end
    end
    if #configs > 0 then
      local okN, errN = pcall(function() sp.nodeConfigsToRemove = configs end)
      note("nodeConfigsToRemove", okN, errN)
    end
    -- zurückschreiben (siehe makeSegment: womöglich war sp eine Kopie)
    proposal.streetProposal = sp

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
    -- Fehlersuche: jedes Feld des Vorschlags, wie er ans Spiel geht
    local dump = {}
    pcall(function()
      local function f3(v)
        local okv, r = pcall(function() return string.format("%.2f/%.2f/%.2f", v.x, v.y, v.z) end)
        return okv and r or tostring(v)
      end
      for _, n in ipairs(nodesToAdd) do
        dump[#dump + 1] = string.format("Knoten neu %s @%s", tostring(n.entity), f3(n.comp.position))
      end
      for _, seg in ipairs(edgesToAdd) do
        local line = "Kante neu " .. tostring(seg.entity)
        local okd, txt = pcall(function()
          local c = seg.comp
          local nl = 0
          pcall(function() nl = #list(c.laneConfigs) end)
          local function nodeInfo(id)
            if type(id) == "number" and id >= 0 then
              return tostring(id) .. (comp(id, "BASE_NODE") and "(vorhanden)" or "(FEHLT!)")
            end
            return tostring(id)
          end
          local prec = "?"
          pcall(function() prec = seg.streetEdge.precedenceNode0 .. "/" .. seg.streetEdge.precedenceNode1 end)
          local po = "nein"
          pcall(function() if seg.playerOwned then po = tostring(seg.playerOwned.player) end end)
          return string.format(" segTyp=%s n0=%s n1=%s p0=%s p1=%s t0=%s t1=%s typ=%s/%s roadType=%s " ..
            "vorlage=%s stil=%s spuren=%d vorfahrt=%s besitzer=%s",
            tostring(seg.type), nodeInfo(c.node0), nodeInfo(c.node1), f3(c.position0), f3(c.position1),
            f3(c.tangent0), f3(c.tangent1), tostring(c.type), tostring(c.typeIndex), tostring(c.roadType),
            tostring(c.roadTemplate), tostring(c.roadStyle), nl, prec, po)
        end)
        dump[#dump + 1] = line .. (okd and txt or (" (nicht lesbar: " .. tostring(txt) .. ")"))
      end
      for _, id in ipairs(edgesToRemove) do
        dump[#dump + 1] = "Kante weg " .. tostring(id) .. (comp(id, "BASE_EDGE") and "" or " (FEHLT!)")
      end
      if #objToAdd + #objToRemove > 0 then
        dump[#dump + 1] = string.format("Kanten-Objekte: %d neu, %d weg", #objToAdd, #objToRemove)
      end
      if #orphans > 0 then dump[#dump + 1] = "Knoten weg (ohne Kanten): " .. table.concat(orphans, ",") end
      if #configs > 0 then dump[#dump + 1] = "Knoten-Konfigurationen weg: " .. table.concat(configs, ",") end
      for _, c in ipairs(consAdd) do dump[#dump + 1] = "Bauwerk neu " .. tostring(c.fileName) end
      for _, id in ipairs(consRemove) do dump[#dump + 1] = "Bauwerk weg " .. tostring(id) end
    end)
    local cons = {}
    for _, c in ipairs(op.consAdd or {}) do cons[#cons + 1] = describeCon(c) end
    for _, u in ipairs(op.consUpdate or {}) do cons[#cons + 1] = "Ausbau " .. describeCon(u) end
    return proposal, string.format("%d Knoten%s, %d Kanten neu, %d weg, %d Objekte, %d Bauwerke%s; Vorlagen: %s",
      #nodesToAdd, #orphans > 0 and (" (" .. #orphans .. " weg)") or "", #edgesToAdd, #edgesToRemove, #objToAdd, #consAdd,
      #cons > 0 and (" [" .. table.concat(cons, "; ") .. "]") or "", table.concat(templates, ", ")), dump
end

-- Kurzbeschreibung einer Entität für Fehlermeldungen (Kollisionen)
local function describeEntity(id)
  local ok, txt = pcall(function()
    local e = comp(id, "BASE_EDGE")
    if e then
      local track = e.roadType == enum("RoadType").TRACK
      local p = vec(e.position0)
      return string.format("%s bei %.0f/%.0f%s", track and "Gleis" or "Straße", p.x, p.y,
        comp(id, "PLAYER_OWNED") and "" or " (Stadt)")
    end
    local c = comp(id, "CONSTRUCTION")
    if c then
      local tf = mat4ToList(c.transf)
      return string.format("%s bei %.0f/%.0f", tostring(c.fileName), tf[13] or 0, tf[14] or 0)
    end
    if comp(id, "BASE_NODE") then return "Knoten " .. tostring(id) end
    if comp(id, "EDGE_OBJECT") then return "Kanten-Objekt " .. tostring(id) end
    return "Entität " .. tostring(id)
  end)
  return ok and txt or ("Entität " .. tostring(id))
end

-- Warum das Spiel einen Bauvorschlag abgelehnt hat: ProposalData.errorState
-- ("the proposal cannot be built while this list is not empty") und
-- collisionInfo.collisionEntities aus WorldBuildProposalCommandData.resultProposalData.
local function proposalProblems(res)
  local ok, txt = pcall(function()
    local pd = res and res.resultProposalData
    if not pd then return nil end
    local parts = {}
    local es = pd.errorState
    if es then
      if es.critical then parts[#parts + 1] = "kritischer Fehler" end
      for _, m in ipairs(list(es.messages)) do parts[#parts + 1] = tostring(m) end
      local w = list(es.warnings)
      if #w > 0 then parts[#parts + 1] = "Warnungen: " .. table.concat(w, ", ", 1, math.min(#w, 3)) end
    end
    local ci = pd.collisionInfo
    if ci then
      local n, names = 0, {}
      for _, c in ipairs(list(ci.collisionEntities)) do
        n = n + 1
        if n <= 3 then names[#names + 1] = describeEntity(type(c) == "table" and c.entity or c) end
      end
      if n > 0 then parts[#parts + 1] = n .. " Kollision(en) mit " .. table.concat(names, ", ") end
    end
    return #parts > 0 and table.concat(parts, "; ") or nil
  end)
  return ok and txt or nil
end

-- Einen Bauvorschlag bauen und senden. cb(ok, fehlertext)
--
-- 0.5.24: Bis 0.5.23 scheiterte im Spiel jeder Nachbau einer Straße oder eines
-- Gleises schon beim Erstellen des Befehls ("Unknown exception"), auch ohne
-- Kreuzung – und nach so einem Fehler wurde nur noch der Kontext gewechselt,
-- nie die Bauart oder die Nummerierung. Jetzt wird eine feste Folge von
-- Varianten durchprobiert, bis eine geht; die gelungene wird gemerkt und
-- zuerst versucht. Varianten "mp*" bauen die Kanten genau so, wie MPFever sie
-- im Spiel erprobt neu baut (makeSegmentMp; Kanten-Nummern ab -1001; Kontext
-- wie das Straßenwerkzeug; ignoreErrors = false; fünftes Argument true).
-- Jeder Versuch steht ausführlich im Spiel-Log (Zeilen "[lanmp-bau]"), dazu
-- vor dem Befehl ein Probelauf (api.engine.util.proposal.makeProposalData),
-- dessen Fehlermeldungen des Spiels die Ursache nennen.
-- OFFEN: welche Variante das Spiel annimmt – das zeigt erst das Log.
local VARIANTS = {
  { name = "voll/kontext/perList", ctx = "context", ids = "perList", seg = "full", ie = true },
  { name = "mp/werkzeug/split", ctx = "tool", ids = "split", seg = "mp", ie = false, five = true },
  { name = "mp/werkzeug/perList", ctx = "tool", ids = "perList", seg = "mp", ie = false, five = true },
  { name = "mp/werkzeug/split/ie", ctx = "tool", ids = "split", seg = "mp", ie = true, five = true },
  { name = "mp/nil/split", ctx = "nil", ids = "split", seg = "mp", ie = true },
  { name = "voll/werkzeug/split", ctx = "tool", ids = "split", seg = "full", ie = false, five = true },
  { name = "voll/nil/perList", ctx = "nil", ids = "perList", seg = "full", ie = true },
}
-- 0.5.32: "voll/kontext/edgesFirst" und "voll/kontext/shared" sind gestrichen.
-- Im Test 0.5.31 (Straßenbahndepot an einer Stadtstraße, Spiel-Log des
-- Mitspielers 10:36:26) bestand edgesFirst als einzige Variante den
-- Probelauf ("Kollision", 8 Kollisionen), wurde gesendet – und das Spiel
-- stürzte sofort ab (Minidump). Angenommen hat das Spiel bisher nur Knoten je
-- Liste ab -1 (perList/split); edgesFirst gab den 2 neuen Knoten die Nummern
-- -4/-5, also Verweise hinter das Ende von nodesToAdd.
A.BUILD_VARIANTS = VARIANTS
local goodVariant = nil          -- Name der Variante, die zuletzt ging
local keepAlive = {}             -- Vorschläge/Kontexte bis nach dem Senden festhalten (Speicherbereinigung)

-- Die Zeilen gehen ins Spiel-Log und (gekürzt) mit dem Ergebnis an die
-- Bridge, damit sie auch im Bridge-Fenster des Gastgebers stehen.
local BUILD_LOG_MAX, BUILD_LINE_MAX = 80, 400
local buildLogBuf = {}
local function blog(msg)
  local line = "[lanmp-bau] " .. tostring(msg)
  if debugPrint then pcall(debugPrint, line) else print(line) end
  if #buildLogBuf < BUILD_LOG_MAX then
    buildLogBuf[#buildLogBuf + 1] = line:sub(1, BUILD_LINE_MAX)
  elseif #buildLogBuf == BUILD_LOG_MAX then
    buildLogBuf[#buildLogBuf + 1] = "[lanmp-bau] … (weitere Zeilen nur im Spiel-Log)"
  end
end
A.buildLog = blog
-- gesammelte Fehlersuch-Zeilen abholen (und leeren); nil, wenn keine
function A.takeBuildLog()
  if #buildLogBuf == 0 then return nil end
  local r = buildLogBuf
  buildLogBuf = {}
  return r
end

-- Probelauf: was das Spiel selbst zum Vorschlag sagt (ohne zu bauen)
local function dryRun(proposal, ctx)
  local hasFn = pcall(function()
    assert(type(api.engine.util.proposal.makeProposalData) == "function")
  end)
  local ok, res = pcall(function()
    local pd = api.engine.util.proposal.makeProposalData(proposal, ctx)
    keepAlive[#keepAlive + 1] = pd
    local parts = {}
    local es = pd.errorState
    if es then
      parts[#parts + 1] = "kritisch=" .. tostring(es.critical)
      for _, m in ipairs(list(es.messages)) do parts[#parts + 1] = "Meldung: " .. tostring(m) end
      for _, w in ipairs(list(es.warnings)) do parts[#parts + 1] = "Warnung: " .. tostring(w) end
    end
    pcall(function() parts[#parts + 1] = "Kosten=" .. tostring(pd.costs) end)
    pcall(function()
      local ci = pd.collisionInfo
      local n = #list(ci.collisionEntities)
      if n > 0 then parts[#parts + 1] = "Kollisionen=" .. n end
    end)
    return table.concat(parts, ", ")
  end)
  -- zweiter Wert: der Probelauf selbst warf eine Ausnahme (Vorschlag kaputt)
  return ok and ("Probelauf: " .. res) or ("Probelauf scheitert: " .. tostring(res):match("^[^\n]*")),
    (not ok) and hasFn
end

local idConfirmed = false
local function sendBuild(op, cb)
  local order = {}
  for _, v in ipairs(VARIANTS) do if v.name == goodVariant then order[1] = v end end
  for _, v in ipairs(VARIANTS) do if v.name ~= goodVariant then order[#order + 1] = v end end
  local errors, rejected = {}, {}
  local hasEdges = #(op.edgesAdd or {}) > 0 or #(op.objectsAdd or {}) > 0 or #(op.objectsRemove or {}) > 0
  -- 0.5.33: Objekte (Signale, Haltestellen) auf neuen Kanten verweisen per
  -- edgeEntity auf die Kante. Mit "split" (Kanten ab -1001) stürzte das Spiel
  -- im Probelauf ab (Spiel-Log 0.5.32), mit der Stelle der Kante ebenfalls –
  -- solche Vorschläge also nie mit "split".
  local edgeObjects = false
  for _, e in ipairs(op.edgesAdd or {}) do
    if e.objects and #e.objects > 0 then edgeObjects = true end
  end
  if #(op.objectsAdd or {}) > 0 then edgeObjects = true end
  if edgeObjects then
    local r = {}
    for _, v in ipairs(order) do if v.ids ~= "split" then r[#r + 1] = v end end
    order = r
  end
  -- ohne Kanten (nur Bauwerke) ändern Bauart und Nummerierung nichts: nur die Kontexte probieren
  if not hasEdges then
    local seen, r = {}, {}
    for _, v in ipairs(order) do
      if v.seg == "full" and not seen[v.ctx] then seen[v.ctx] = true; r[#r + 1] = v end
    end
    order = r
  end
  blog(string.format("Nachbau: %d Kanten neu, %d weg, %d Objekte, %d Bauwerke; %d Varianten, gemerkt: %s",
    #(op.edgesAdd or {}), #(op.edgesRemove or {}), #(op.objectsAdd or {}) + #(op.objectsRemove or {}),
    #(op.consAdd or {}) + #(op.consUpdate or {}), #order, tostring(goodVariant)))
  for i, e in ipairs(op.edgesAdd or {}) do
    blog(string.format("  empfangen %d: %s %s rt=%s %.1f/%.1f/%.1f -> %.1f/%.1f/%.1f", i, tostring(e.kind),
      tostring(e.data and e.data.template), tostring(e.rt), e.p0.x, e.p0.y, e.p0.z or 0, e.p1.x, e.p1.y, e.p1.z or 0))
  end
  local function attempt(k)
    local v = order[k]
    if not v then
      blog("keine Variante ging")
      if #rejected > 0 then return cb(false, table.concat(rejected, " | ")) end
      error("Bauvorschlag nicht annehmbar " .. table.concat(errors, " | "), 0)
    end
    local okB, proposal, info, dump = pcall(buildProposal, op, v.ids, v.seg)
    if not okB then
      blog("Variante " .. v.name .. ": Vorschlag nicht baubar: " .. tostring(proposal))
      errors[#errors + 1] = v.name .. ": Vorschlag: " .. tostring(proposal):match("^[^\n]*")
      return attempt(k + 1)
    end
    if proposal == nil then blog("nichts zu bauen (schon vorhanden)"); return cb(true) end
    blog(string.format("Variante %d/%d %s (%s)", k, #order, v.name, info))
    for _, l in ipairs(dump or {}) do blog("  " .. l) end
    local ctx = nil
    if v.ctx ~= "nil" then
      local okC, c = pcall(newContext, v.ctx == "tool")
      if okC then ctx = c else blog("  Kontext nicht erstellbar: " .. tostring(c)) end
    end
    keepAlive = { proposal, ctx }
    -- Probelauf immer mit Kontext (so ruft MPFever ihn auf)
    local dctx = ctx
    if dctx == nil then
      local okD, c = pcall(newContext, false)
      if okD then dctx = c; keepAlive[#keepAlive + 1] = c end
    end
    if dctx ~= nil then
      local txt, broken = dryRun(proposal, dctx)
      blog("  " .. txt)
      -- 0.5.32: Wirft schon der Probelauf (Spiel-Log 0.5.31: jedes Mal mit
      -- derselben Prüfung des Spiels wie danach das Erstellen des Befehls),
      -- gar nicht erst erstellen: jeder Versuch hält das Spiel kurz an.
      if broken then
        errors[#errors + 1] = v.name .. ": Probelauf: " .. txt:gsub("^Probelauf scheitert: ", "")
        if #errors == 1 then errors[1] = "(" .. info .. ") " .. errors[1] end
        return attempt(k + 1)
      end
    end
    -- makeWorldBuildProposalCmd(proposal, context, ignoreErrors, playerInitiated[, …])
    -- playerInitiated = true wie beim Werkzeug des Bauenden (Stadt-Skript, Befund von MPFever).
    local okCmd, cmd
    if v.five then
      okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, ctx, v.ie, true, true)
      if not okCmd then
        blog("  Erstellen (5 Argumente) scheitert: " .. tostring(cmd))
        okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, ctx, v.ie, true)
      end
    else
      okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, ctx, v.ie, true)
    end
    if not okCmd then
      blog("  Erstellen scheitert: " .. tostring(cmd))
      errors[#errors + 1] = v.name .. ": " .. tostring(cmd):match("^[^\n]*")
      if #errors == 1 then errors[1] = "(" .. info .. ") " .. errors[1] end
      return attempt(k + 1)
    end
    blog("  Befehl erstellt, wird gesendet")
    send(cmd, function(res, success, _, unconfirmed)
      if success then
        blog("  angenommen" .. (unconfirmed and " (ohne Rückmeldung)" or "") .. " – Variante " .. v.name)
        if hasEdges and not idConfirmed then idConfirmed = true end
        if goodVariant ~= v.name then note("buildVariant:" .. v.name, true) end
        goodVariant = v.name
        keepAlive = {}
        return cb(true)
      end
      local why = proposalProblems(res)
      blog("  vom Spiel abgelehnt: " .. tostring(why))
      rejected[#rejected + 1] = "Bauvorschlag abgelehnt (" .. info .. ", " .. v.name .. ")" ..
        (why and (": " .. why) or "")
      -- 0.5.25: Bis 0.5.24 gab der Empfänger hier auf, wenn die gemerkte
      -- Variante abgelehnt wurde – im Spiel bei jedem Anschluss an eine
      -- Stadtstraße ("Kollision", Warnung "1 Gebäude wird entfernt"). Das
      -- Werkzeug des Bauenden reißt solche Stadtgebäude ab; dieselbe Variante
      -- mit ignoreErrors = true tut das auch (im Log angenommen). Also erst
      -- diese, dann die übrigen Varianten.
      if not v.ie then
        local alt = {}
        for kk, vv in pairs(v) do alt[kk] = vv end
        alt.ie, alt.name = true, v.name .. "/ie"
        local dup = false
        for j = k + 1, #order do
          local o = order[j]
          if o.ctx == alt.ctx and o.ids == alt.ids and o.seg == alt.seg and o.ie then
            table.remove(order, j); table.insert(order, k + 1, o); dup = true; break
          end
        end
        if not dup then table.insert(order, k + 1, alt) end
      end
      attempt(k + 1)
    end)
  end
  attempt(1)
end

-- Eine Bauaktion in zwei Schritte teilen: erst Bauwerke (und Kanten, die
-- wegfallen, ohne ersetzt zu werden), dann neue Kanten und Signale. Baut der
-- Absender ein Bauwerk (Bahnhof, Depot) und schließt gleich Gleise daran an,
-- entstehen die Anschlussknoten erst mit dem Bauwerk – in einem Vorschlag
-- lägen dann zwei Knoten übereinander.
local function splitOp(op)
  local hasCons = #(op.consAdd or {}) + #(op.consRemove or {}) + #(op.consUpdate or {}) > 0
  local hasEdges = #(op.edgesAdd or {}) + #(op.objectsAdd or {}) + #(op.objectsRemove or {}) > 0
  if not (hasCons and hasEdges) then return nil end
  local addKeys = {}
  for _, e in ipairs(op.edgesAdd or {}) do addKeys[edgeKey(e.p0, e.p1)] = true end
  local first = { consAdd = op.consAdd, consRemove = op.consRemove, consUpdate = op.consUpdate, edgesRemove = {} }
  local second = { edgesAdd = op.edgesAdd, objectsAdd = op.objectsAdd, objectsRemove = op.objectsRemove,
    edgesRemove = {} }
  for _, r in ipairs(op.edgesRemove or {}) do
    if addKeys[edgeKey(r.p0, r.p1)] then second.edgesRemove[#second.edgesRemove + 1] = r
    else first.edgesRemove[#first.edgesRemove + 1] = r end
  end
  return first, second
end

-- Kanten ohne Signale/Wegpunkte (letzter Versuch: lieber Gleise ohne Signale
-- als gar nichts; die Signale fehlen dann bis zum nächsten Abgleich)
local function withoutObjects(op)
  if #(op.objectsAdd or {}) == 0 then return nil end
  local r = {}
  for k, v in pairs(op) do r[k] = v end
  r.objectsAdd, r.objectsRemove = {}, {}
  return r
end

function A.applyBuild(op, cb)
  if op.terrain and op.terrain.z then return A.applyTerrainHeights(op.terrain, cb) end
  if op.terrain then return A.applyTerrain(op.terrain, cb) end
  -- 0.5.28: Bäume/Steine kommen als eigene Bauaktion (op.assets)
  if op.assets then return A.applyAssets(op.assets, cb) end
  local done = false
  local function finish(ok, err, how)
    if done then return end
    done = true
    if ok and how then note("applyBuild:" .. how, true) end
    note("applyBuild", ok, err)
    -- bei Erfolg: Hinweis, wie gebaut wurde (geht als Notiz an die Bridge)
    cb(ok, ok and how or err)
  end
  local ok, err = pcall(function()
    sendBuild(op, function(ok1, err1)
      if ok1 then return finish(true) end
      local a, b = splitOp(op)
      local function lastTry(errPrev)
        local stripped = withoutObjects(b or op)
        if not stripped then return finish(false, errPrev) end
        local okS, errS = pcall(sendBuild, stripped, function(ok3, err3)
          if ok3 then return finish(true, nil, "ohne Signale/Objekte gebaut") end
          finish(false, errPrev .. " | ohne Signale: " .. tostring(err3))
        end)
        if not okS then finish(false, errPrev .. " | " .. tostring(errS)) end
      end
      if not a then return lastTry(err1) end
      local okA, errA = pcall(sendBuild, a, function(ok2, err2)
        if not ok2 then return finish(false, err1 .. " | Bauwerke allein: " .. tostring(err2)) end
        local okB, errB = pcall(sendBuild, b, function(ok4, err4)
          if ok4 then return finish(true, nil, "in zwei Schritten gebaut (erst Bauwerke, dann Gleise/Straßen)") end
          lastTry(err1 .. " | Kanten nach Bauwerken: " .. tostring(err4))
        end)
        if not okB then finish(false, err1 .. " | " .. tostring(errB)) end
      end)
      if not okA then finish(false, err1 .. " | " .. tostring(errA)) end
    end)
  end)
  if not ok then finish(false, tostring(err)) end
end

-- Bäume, Pflanzen, Steine (0.5.28) ---------------------------------------------------
-- Im Spiel (Test mit 0.5.26) kam kein platzierter Baum beim Mitspieler an: Der
-- Asset-Pinsel legt keine Konstruktion mit Datei an, sondern eine Gruppe von
-- Modellen (Komponente ASSET_GROUP mit MODEL_INSTANCE_LIST: "fette" Modelle
-- mit Matrix, "dünne" mit Position/Winkel/Größe – so liest es auch MPFever).
-- Ein Skript kann eine solche Gruppe nicht anlegen. Nachgebaut wird sie darum
-- mit der Hilfs-Konstruktion lanmp_asset.con (dieselben Modelle an denselben
-- Stellen), entfernt wird sie über constructionsToRemove mit ihrer ID.
-- Gruppen und Hilfs-Konstruktionen gelten für den Vergleich als dasselbe:
-- erstes Modell (Name, Ort) und Anzahl der Modelle.

local HELPER_PATTERN = "lanmp_asset"
local TERRAIN_PATTERN = "lanmp_terrain"
local ASSET_MAX_MODELS = 3000

function A.isHelperConstruction(fileName)
  return type(fileName) == "string" and (fileName:find(HELPER_PATTERN, 1, true) ~= nil
    or fileName:find(TERRAIN_PATTERN, 1, true) ~= nil)
end

-- Name, unter dem das Spiel eine Konstruktion der Mod kennt (einmal ermittelt)
local conNames = {}
local function modConName(base)
  if conNames[base] ~= nil then return conNames[base] or nil end
  conNames[base] = false
  for _, n in ipairs({ "lan_multiplayer_1::/lanmp/" .. base, "/lanmp/" .. base, "lanmp/" .. base,
      "lan_multiplayer_1::/" .. base, base }) do
    local ok, id = pcall(function() return api.res.constructionRep.find(n) end)
    if ok and type(id) == "number" and id >= 0 then conNames[base] = n; break end
  end
  note("conName:" .. base, conNames[base] ~= false, conNames[base] or "nicht gefunden")
  return conNames[base] or ("lan_multiplayer_1::/lanmp/" .. base)
end

-- Modellname so, wie ihn eine Konstruktion laden kann ("::/…")
local modelNames = {}
local function modelName(id)
  if type(id) == "string" then return id end
  if modelNames[id] then return modelNames[id] end
  local raw = ""
  pcall(function() raw = tostring(api.res.modelRep.getName(id) or "") end)
  local n
  if raw:find("::", 1, true) then n = raw
  elseif raw:sub(1, 1) == "/" then n = "::" .. raw
  else n = "::/" .. raw end
  modelNames[id] = n
  return n
end

-- Native Liste (size/at ab 1) oder Lua-Tabelle
local function seq(v)
  local okN, n = pcall(function() return v:size() end)
  if okN and type(n) == "number" then
    return n, function(i) return v:at(i) end
  end
  local t = list(v)
  return #t, function(i) return t[i] end
end

local function instanceLists(mil)
  local fat, thin
  pcall(function() local v = mil.fatInstances_native; if type(v:size()) == "number" then fat = v end end)
  if not fat then pcall(function() fat = mil.fatInstances end) end
  pcall(function() local v = mil.thinInstances_native; if type(v:size()) == "number" then thin = v end end)
  if not thin then pcall(function() thin = mil.thinInstances end) end
  return fat, thin
end

-- Alle Modelle einer Gruppe: fn(modelId, matrix16) bis fn true liefert.
-- Liefert die Anzahl der Modelle.
local function eachAssetModel(id, fn, limit)
  local mil = comp(id, "MODEL_INSTANCE_LIST")
  if not mil then return 0 end
  local fat, thin = instanceLists(mil)
  local nf, atF = 0, nil
  local nt, atT = 0, nil
  if fat then nf, atF = seq(fat) end
  if thin then nt, atT = seq(thin) end
  if fn then
    local count = 0
    for i = 1, nf do
      local okI, stop = pcall(function()
        local inst = atF(i)
        return fn(inst.modelId, mat4ToList(inst.transf))
      end)
      count = count + 1
      if (okI and stop) or (limit and count >= limit) then return nf + nt end
    end
    for i = 1, nt do
      local okI, stop = pcall(function()
        local inst = atT(i)
        local p = inst.pos
        local a, s = 0, 1
        pcall(function() a, s = inst.rot or 0, inst.scale or 1 end)
        local c, si = math.cos(a) * s, math.sin(a) * s
        return fn(inst.modelId, { c, si, 0, 0, -si, c, 0, 0, 0, 0, s, 0, p.x, p.y, p.z or 0, 1 })
      end)
      count = count + 1
      if (okI and stop) or (limit and count >= limit) then return nf + nt end
    end
  end
  return nf + nt
end

-- Modelle der Hilfs-Konstruktion (aus ihren Parametern; relativ zu ihrer Lage)
local function helperModels(c)
  local res = {}
  local base = mat4ToList(c.transf)
  local p = c.params and c.params.lanmpModels
  if type(p) ~= "table" then return res end
  for _, m in ipairs(p) do
    if type(m) == "table" and type(m.transf) == "table" then
      local t = {}
      for k = 1, 16 do t[k] = m.transf[k] end
      t[13], t[14], t[15] = (t[13] or 0) + base[13], (t[14] or 0) + base[14], (t[15] or 0) + base[15]
      res[#res + 1] = { m = m.id, tf = t }
    end
  end
  return res
end

local function assetRecord(id)
  local c = comp(id, "CONSTRUCTION")
  if c then
    if not (type(c.fileName) == "string" and c.fileName:find(HELPER_PATTERN, 1, true)) then return nil end
    local models = helperModels(c)
    if #models == 0 then return nil end
    local f = models[1]
    return { id = id, n = #models, model = f.m, pos = { x = f.tf[13], y = f.tf[14], z = f.tf[15] }, helper = true }
  end
  local first
  local n = eachAssetModel(id, function(mid, tf) first = { m = modelName(mid), tf = tf }; return true end, 1)
  if not first then return nil end
  return { id = id, n = n, model = first.m, pos = { x = first.tf[13], y = first.tf[14], z = first.tf[15] } }
end

-- Gruppen (und Hilfs-Konstruktionen) im Kreis: { id, n, model, pos }
function A.getAssetGroupsInArea(area)
  local res = {}
  for _, id in ipairs(circleIds(area.x, area.y, area.r, "ASSET_GROUP")) do
    local ok, rec = pcall(assetRecord, id)
    if ok and rec then res[#res + 1] = rec elseif not ok then note("readAssetGroup", false, rec) end
  end
  for _, id in ipairs(circleIds(area.x, area.y, area.r, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    if c and type(c.fileName) == "string" and c.fileName:find(HELPER_PATTERN, 1, true) then
      local ok, rec = pcall(assetRecord, id)
      if ok and rec then res[#res + 1] = rec end
    end
  end
  return res
end

-- Alle Modelle einer Gruppe in Weltkoordinaten: { { m = Name, tf = 16 Zahlen } }
function A.getAssetModels(id)
  local c = comp(id, "CONSTRUCTION")
  if c then return helperModels(c) end
  local res = {}
  eachAssetModel(id, function(mid, tf) res[#res + 1] = { m = modelName(mid), tf = tf } end, ASSET_MAX_MODELS)
  return res
end

-- Gruppe am Ort eines Eintrags: dasselbe erste Modell höchstens 0,5 m daneben
local function findAssetGroup(rec)
  local area = { x = rec.pos.x, y = rec.pos.y, r = 3 }
  local best, bestD
  for _, r in ipairs(A.getAssetGroupsInArea(area)) do
    local d = math.abs(r.pos.x - rec.pos.x) + math.abs(r.pos.y - rec.pos.y)
    if d < 0.5 and r.model == rec.model and (not bestD or d < bestD) then best, bestD = r.id, d end
  end
  return best
end
A.findAssetGroup = findAssetGroup

local function assetEntity(a)
  local b = a.models[1].tf
  local bx, by, bz = b[13], b[14], b[15]
  local models = {}
  for _, m in ipairs(a.models) do
    local t = {}
    for k = 1, 16 do t[k] = m.tf[k] end
    t[13], t[14], t[15] = t[13] - bx, t[14] - by, t[15] - bz
    models[#models + 1] = { id = m.m, transf = t }
  end
  local ce = api.type.SimpleProposal.ConstructionEntity.new()
  ce.fileName = modConName("lanmp_asset.con")
  ce.params = { lanmpModels = models, seed = 1 }
  ce.transf = listToMat4({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, bx, by, bz, 1 })
  ce.playerEntity = player()
  pcall(function() ce.name = "" end)
  return ce
end

local function sendProposal(proposal, cb)
  local okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, nil, true, true, true)
  if not okCmd then okCmd, cmd = pcall(api.cmd.makeWorldBuildProposalCmd, proposal, nil, true, true) end
  if not okCmd then return cb(false, tostring(cmd)) end
  send(cmd, function(res, success, _, unconfirmed)
    if success then return cb(true, nil, unconfirmed) end
    cb(false, "abgelehnt: " .. tostring(proposalProblems(res)))
  end)
end

-- Baumgruppen entfernen. 0.5.29: Ein SimpleProposal kann keine ASSET_GROUP
-- entfernen – das Spiel antwortet mit "Unknown exception" (Log 0.5.28, Aktion
-- #12/#16 -> Karten-Abgleich). Wie MPFever: ein nativer api.type.Proposal mit
-- toRemove (so forstet auch das Spiel selbst ab); gelingt das nicht für alle
-- zusammen, einzeln.
local function removeAssetGroups(ids, cb)
  if #ids == 0 then return cb(true) end
  local function native(list, done)
    local okP, err = pcall(function()
      local P = api.type.Proposal.new()
      P.toRemove = list
      keepAlive = { P }
      local cmd = api.cmd.makeWorldBuildProposalCmd(P, nil, true)
      send(cmd, function(res, success)
        done(success and true or false, success and nil or tostring(proposalProblems(res)))
      end)
    end)
    if not okP then done(false, tostring(err)) end
  end
  native(ids, function(okAll, why)
    if okAll then return cb(true) end
    blog("Bäume/Steine: gemeinsames Entfernen ging nicht (" .. tostring(why) .. "), einzeln")
    local i, failed = 0, 0
    local function nextOne()
      i = i + 1
      if i > #ids then return cb(failed == 0, failed > 0 and (failed .. " nicht entfernt") or nil) end
      native({ ids[i] }, function(ok1) if not ok1 then failed = failed + 1 end nextOne() end)
    end
    nextOne()
  end)
end

-- assets = { add = { { models = { {m, tf} } } }, remove = { {n, model, pos} } }
-- 0.5.29: Bäume/Steine sind Kulisse. Was hier nicht klappt, wird gemeldet,
-- zählt aber nie als gescheiterte Aktion (kein Karten-Abgleich deswegen).
function A.applyAssets(assets, cb)
  local ok, err = pcall(function()
    local rm, missing = {}, 0
    for _, r in ipairs(assets.remove or {}) do
      local id = findAssetGroup(r)
      if id then rm[#rm + 1] = id else missing = missing + 1 end
    end
    local add = {}
    for _, a in ipairs(assets.add or {}) do
      if type(a.models) == "table" and #a.models > 0 then add[#add + 1] = assetEntity(a) end
    end
    if #rm + #add == 0 then
      blog(string.format("Bäume/Steine: nichts zu tun (%d nicht gefunden)", missing))
      return cb(true)
    end
    blog(string.format("Bäume/Steine: %d Gruppe(n) weg, %d neu (%d zu entfernende nicht gefunden)", #rm, #add, missing))
    removeAssetGroups(rm, function(okR, whyR)
      if not okR then blog("Bäume/Steine: Entfernen unvollständig: " .. tostring(whyR)) end
      if #add == 0 then note("applyAssets", okR, whyR); return cb(true) end
      local sp = api.type.SimpleProposal.new()
      sp.constructionsToAdd = add
      keepAlive = { sp }
      sendProposal(sp, function(okS, why)
        note("applyAssets", okS, why)
        if not okS then blog("Bäume/Steine: Setzen nicht übernommen: " .. tostring(why)) end
        cb(true)
      end)
    end)
  end)
  if not ok then
    note("applyAssets", false, err)
    blog("Bäume/Steine: Fehler (ohne Abgleich): " .. tostring(err))
    cb(true)
  end
end

-- Gelände ohne Ereignis (0.5.28) ------------------------------------------------------
-- Alle Hilfs-Konstruktionen des Geländes entfernen. Gibt ihre Anzahl zurück.
function A.removeTerrainHelpers()
  local ids = {}
  for _, id in ipairs(entitiesInArea({ x = 0, y = 0, r = WORLD_R }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    if c and type(c.fileName) == "string" and c.fileName:find(TERRAIN_PATTERN, 1, true) then ids[#ids + 1] = id end
  end
  if #ids == 0 then return 0 end
  local sp = api.type.SimpleProposal.new()
  sp.constructionsToRemove = ids
  keepAlive = { sp }
  sendProposal(sp, function(ok, why)
    if not ok then blog("Gelände: Hilfs-Konstruktionen nicht entfernt: " .. tostring(why)) end
  end)
  return #ids
end

-- Höhe des Grundgeländes (ohne Bauwerke) an einem Punkt
function A.terrainHeight(x, y)
  local ok, z = pcall(function() return api.engine.terrain.getBaseHeightAt(api.type.Vec2f.new(x, y)) end)
  if ok and type(z) == "number" then return z end
  return nil
end

-- Geländehöhen übernehmen: rec = { x0, y0, step, w, h, z = { Höhen zeilenweise } }.
-- Ein Skript kann Höhen nicht direkt setzen. Die Hilfs-Konstruktion
-- lanmp_terrain.con formt das Gelände wie jede Konstruktion (Geländeanpassung
-- "EQUAL" auf genau diese Höhen) und wird danach wieder entfernt.
-- OFFEN: Die Referenz sagt nicht ausdrücklich, dass die Formung nach dem
-- Entfernen bleibt (so hält es das Spiel bei abgerissenen Bahnhöfen). Das
-- Ergebnis wird darum zurückgelesen und gemeldet.
function A.applyTerrainHeights(rec, cb)
  local ok, err = pcall(function()
    local ce = api.type.SimpleProposal.ConstructionEntity.new()
    local name = modConName("lanmp_terrain.con")
    ce.fileName = name
    ce.params = { lanmpTerrain = { step = rec.step, w = rec.w, h = rec.h, z = rec.z }, seed = 1 }
    ce.transf = listToMat4({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, rec.x0, rec.y0, 0, 1 })
    ce.playerEntity = player()
    local sp = api.type.SimpleProposal.new()
    sp.constructionsToAdd = { ce }
    keepAlive = { sp }
    sendProposal(sp, function(ok1, why1, unconfirmed)
      if not ok1 then note("applyTerrainHeights", false, why1); return cb(false, "Gelände: " .. tostring(why1)) end
      -- Ohne Rückmeldung (Simulationsteil): Der Befehl kommt erst noch; die
      -- Oberfläche räumt die Hilfs-Konstruktion danach ab (removeTerrainHelpers).
      if unconfirmed then
        blog(string.format("Gelände (%dx%d Punkte) gesendet, ohne Rückmeldung", rec.w, rec.h))
        return cb(true)
      end
      -- wieder entfernen (die Formung bleibt)
      local id
      -- 0.5.29: Die Position einer Konstruktion ist nicht ihr Ursprung; im
      -- Spiel lag sie nicht in 5 m um die Ecke ("nicht gefunden"). Im ganzen
      -- Bereich suchen.
      local cx0 = rec.x0 + (rec.w - 1) * rec.step / 2
      local cy0 = rec.y0 + (rec.h - 1) * rec.step / 2
      local rr = math.sqrt((rec.w * rec.step) ^ 2 + (rec.h * rec.step) ^ 2) / 2 + 10
      for _, cid in ipairs(circleIds(cx0, cy0, rr, "CONSTRUCTION")) do
        local c = comp(cid, "CONSTRUCTION")
        if c and c.fileName == name then id = cid end
      end
      local function check()
        local worst = 0
        local cx, cy = math.floor(rec.w / 2), math.floor(rec.h / 2)
        for _, p in ipairs({ { 0, 0 }, { cx, cy }, { rec.w - 1, rec.h - 1 } }) do
          local want = rec.z[p[2] * rec.w + p[1] + 1]
          local got = A.terrainHeight(rec.x0 + p[1] * rec.step, rec.y0 + p[2] * rec.step)
          if want and got then worst = math.max(worst, math.abs(want - got)) end
        end
        blog(string.format("Gelände übernommen (%dx%d Punkte), größte Abweichung danach %.2f m", rec.w, rec.h, worst))
        note("applyTerrainHeights", worst < 0.5, string.format("Abweichung %.2f m", worst))
        -- 0.5.29: Die Formung wird teils erst im nächsten Schritt sichtbar
        -- (Log 0.5.28: 8.35 m direkt danach). Gelände allein ist kein Grund
        -- für einen Karten-Abgleich – nur melden.
        cb(true)
      end
      if not id then blog("Gelände: Hilfs-Konstruktion nicht gefunden (bleibt stehen?)"); return check() end
      local sp2 = api.type.SimpleProposal.new()
      sp2.constructionsToRemove = { id }
      keepAlive = { sp2 }
      sendProposal(sp2, function(ok2, why2)
        if not ok2 then blog("Gelände: Hilfs-Konstruktion nicht entfernt: " .. tostring(why2)) end
        check()
      end)
    end)
  end)
  if not ok then note("applyTerrainHeights", false, err); cb(false, tostring(err)) end
end

-- Fahrzeuge -----------------------------------------------------------------------

-- Fahrzeug-Konfiguration vollständig lesen: je Teil Modell, Richtung,
-- Ladeeinstellung je Abteil (VehiclePart.compartment2loadConfig), automatische
-- Ladung (TransportVehiclePart.autoLoadConfig), Farbe, Kaufzeit und Zustand;
-- dazu Gruppen (vehicleGroups, Triebzüge) und muFileNames. Bis 0.5.18 gingen
-- nur Modell und Richtung mit – der Kauf beim Mitspieler scheiterte.
-- Einzelheiten eines Teils (nur für neue/geänderte Fahrzeuge gelesen – der
-- Fuhrpark wird jede Sekunde verglichen, das bliebe sonst teuer)
local function vehicleDetails(part, m)
  pcall(function()
    local load = {}
    for i, lc in ipairs(list(part.part.compartment2loadConfig)) do
      load[i] = { tonumber(lc.loadConfigIndex) or -1, tonumber(lc.cargoTypeId) or -1 }
    end
    m.load = load
  end)
  pcall(function()
    local auto = {}
    for i, a in ipairs(list(part.autoLoadConfig)) do auto[i] = a and true or false end
    m.auto = auto
  end)
  pcall(function()
    local c = part.part.color
    if c and tonumber(c.x) and c.x >= 0 then m.color = { c.x, c.y, c.z } end
  end)
  pcall(function() m.bought = tonumber(part.purchaseTime) end)
  pcall(function() m.state = tonumber(part.maintenanceState) end)
end

local function vehicleModels(tvc, full)
  local models = {}
  for _, part in ipairs(list(tvc.vehicles)) do
    local m = {
      model = api.res.modelRep.getName(part.part.modelId),
      reversed = part.part.reversed and true or false,
    }
    if full then vehicleDetails(part, m) end
    models[#models + 1] = m
  end
  return models
end

local function vehicleConfigRec(tvc)
  local cfg = { models = vehicleModels(tvc, true) }
  pcall(function()
    local g = {}
    for i, n in ipairs(list(tvc.vehicleGroups)) do g[i] = tonumber(n) end
    if #g > 0 then cfg.groups = g end
  end)
  pcall(function()
    local mu = {}
    for i, n in ipairs(list(tvc.muFileNames)) do mu[i] = tostring(n) end
    if #mu > 0 then cfg.mu = mu end
  end)
  return cfg
end

-- Depot eines Fahrzeugs als Verweis, der auf jedem PC gleich ist: Datei und
-- Position der Konstruktion, zu der das Depot gehört
local function depotRef(depot)
  if not depot or depot < 0 then return nil end
  local ok, ref = pcall(function()
    local con = api.engine.system.streetConnectorSystem.getConstructionEntityForDepot(depot)
    local c = comp(con, "CONSTRUCTION")
    if not c then return nil end
    local tf = mat4ToList(c.transf)
    local idx = 0
    for i, d in ipairs(list(c.depots)) do if d == depot then idx = i end end
    return { fileName = c.fileName, pos = { x = tf[13], y = tf[14], z = tf[15] }, index = idx }
  end)
  return ok and ref or nil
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
        -- nur Modelle und Richtung; die volle Konfiguration liefert
        -- A.vehicleDetails für neue oder umgerüstete Fahrzeuge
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

-- Alles, was der Mitspieler für einen genauen Nachkauf braucht: volle
-- Konfiguration, Verkehrsart und das Depot, in dem es steht
function A.vehicleDetails(id)
  local ok, res = pcall(function()
    local tv = comp(id, "TRANSPORT_VEHICLE")
    if not tv then return nil end
    return {
      config = vehicleConfigRec(tv.transportVehicleConfig),
      carrier = tonumber(tv.carrier),
      -- frisch gekauft steht das Fahrzeug im Depot (TransportVehicle.depot)
      depot = depotRef(tv.depot),
    }
  end)
  if not ok then note("vehicleDetails", false, res) end
  return ok and res or nil
end

-- Passt das Depot zur Verkehrsart des Fahrzeugs? (VehicleDepot.carrier)
local function depotFits(depot, carrier)
  if carrier == nil then return true end
  local d = comp(depot, "VEHICLE_DEPOT")
  if not d then return true end
  local ok, c = pcall(function() return tonumber(d.carrier) end)
  return not ok or c == nil or c == carrier
end

-- Nächstes passendes Depot (Konstruktion mit Depot) zur Position. Flughäfen
-- und Häfen sind groß und ihr Mittelpunkt liegt weit vom Hangar/Anleger:
-- erst nah suchen, dann weiter.
local function findDepotIn(pos, r, carrier)
  local best, bestD
  for _, id in ipairs(entitiesInArea({ x = pos.x, y = pos.y, r = r }, "CONSTRUCTION")) do
    local c = comp(id, "CONSTRUCTION")
    local depots = c and list(c.depots) or {}
    for _, depot in ipairs(depots) do
      if depotFits(depot, carrier) then
        local tf = mat4ToList(c.transf)
        local d = math.sqrt(((tf[13] or 0) - pos.x) ^ 2 + ((tf[14] or 0) - pos.y) ^ 2)
        if not bestD or d < bestD then best, bestD = depot, d end
        break
      end
    end
  end
  return best
end

-- Depot für einen Kauf: erst über den Verweis des Absenders (gleiches Bauwerk),
-- dann das nächste passende Depot zur Position
local function findDepot(rec)
  local ref = rec.depot
  if type(ref) == "table" and ref.pos then
    local con = findConstruction(ref.pos, ref.fileName)
    local c = con and comp(con, "CONSTRUCTION")
    if c then
      local depots = list(c.depots)
      local d = depots[tonumber(ref.index) or 1] or depots[1]
      if d then return d end
    end
  end
  local pos = (type(ref) == "table" and ref.pos) or rec.pos
  if not pos then return nil end
  return findDepotIn(pos, 300, rec.carrier) or findDepotIn(pos, 1500, rec.carrier)
end

local function cargoId(n)
  if n == nil or n < 0 then return nil end
  return n
end

-- Ladeeinstellung je Abteil: vom Absender; sonst eine je Abteil des Modells
-- (ModelMetadata.TransportVehicle.compartments) mit Index 0 wie
-- vehicle_util.makePart des Spiels
local function loadConfigs(modelId, m)
  local res = {}
  if type(m.load) == "table" and #m.load > 0 then
    for i, l in ipairs(m.load) do
      local lc = api.type.LoadConfig.new()
      lc.loadConfigIndex = tonumber(l[1]) or 0
      local cid = cargoId(tonumber(l[2]))
      if cid then lc.cargoTypeId = cid end
      res[i] = lc
    end
    return res
  end
  local ok, n = pcall(function()
    local md = api.res.modelRep.get(modelId).metadata.transportVehicle
    return #list(md.compartments)
  end)
  for i = 1, (ok and n or 0) do
    local lc = api.type.LoadConfig.new()
    lc.loadConfigIndex = 0
    res[i] = lc
  end
  return res
end

local function makeVehicleConfig(config, now)
  local cfg = api.type.TransportVehicleConfig.new()
  local parts = {}
  for i, m in ipairs(config.models or {}) do
    local part = api.type.TransportVehiclePart.new()
    local modelId = api.res.modelRep.find(m.model)
    if not modelId or modelId < 0 then error("Fahrzeugmodell fehlt: " .. tostring(m.model), 0) end
    -- part.part ist ein Unterobjekt (VehiclePart): wie alle Unterobjekte
    -- ausgelesen, geändert und als Ganzes zurückgeschrieben, sonst landen
    -- die Werte evtl. nur in einer Kopie (siehe makeSegment)
    local vp = part.part
    vp.modelId = modelId
    vp.reversed = m.reversed and true or false
    local loads = loadConfigs(modelId, m)
    local okL, errL = pcall(function() vp.compartment2loadConfig = loads end)
    if not okL then note("vehicleLoadConfig", false, errL) end
    if type(m.color) == "table" then
      pcall(function() vp.color = api.type.Vec3f.new(m.color[1], m.color[2], m.color[3]) end)
    end
    part.part = vp
    pcall(function()
      local auto = {}
      if type(m.auto) == "table" and #m.auto > 0 then
        for k, a in ipairs(m.auto) do auto[k] = a and true or false end
      else
        for k = 1, #loads do auto[k] = true end
      end
      part.autoLoadConfig = auto
    end)
    -- Kaufzeit des Absenders (so altert das Fahrzeug bei allen gleich);
    -- sonst jetzt, wie HandleVehicleChanges des Spiels ("purchaseTime <= 0
    -- get the current game time")
    local bought = tonumber(m.bought)
    if (not bought or bought <= 0) and now then bought = now end
    if bought and bought > 0 then pcall(function() part.purchaseTime = math.floor(bought) end) end
    pcall(function() part.maintenanceState = tonumber(m.state) or 1 end)
    parts[i] = part
  end
  cfg.vehicles = parts
  -- vehicleGroups: "The sum of all entries must be the total of vehicles"
  local groups, sum = {}, 0
  for k, n in ipairs(config.groups or {}) do groups[k] = math.floor(tonumber(n) or 0); sum = sum + groups[k] end
  if sum ~= #parts then
    groups = {}
    for k = 1, #parts do groups[k] = 1 end
  end
  local okG, errG = pcall(function() cfg.vehicleGroups = groups end)
  if not okG then note("vehicleGroups", false, errG) end
  if type(config.mu) == "table" and #config.mu > 0 then
    pcall(function() cfg.muFileNames = config.mu end)
  end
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
    local depot = findDepot(rec)
    if not depot then
      local p = (type(rec.depot) == "table" and rec.depot.pos) or rec.pos or { x = 0, y = 0 }
      return cb(false, nil, string.format("kein passendes Depot bei %.0f/%.0f%s", p.x or 0, p.y or 0,
        type(rec.depot) == "table" and (" (" .. tostring(rec.depot.fileName) .. ")") or ""))
    end
    local nowMs = A.getGameTimeMs and A.getGameTimeMs() or nil
    local cmd = api.cmd.makeVehicleBuyCmd(player(), depot, makeVehicleConfig(rec.config, nowMs))
    -- ohne Rückruf (Simulationsschritt) gibt es kein Ergebnis: das neue
    -- Fahrzeug ist dann das, das vorher noch nicht da war
    local before = idSet(myEntities("TRANSPORT_VEHICLE"))
    send(cmd, function(res, success, _, unconfirmed)
      local vid = success and res and res.resultVehicleEntity or nil
      if unconfirmed then vid = newEntity(before, myEntities("TRANSPORT_VEHICLE")) end
      if vid and vid < 0 then vid = nil end
      if vid and rec.name then
        pcall(function() api.cmd.sendCommand(api.cmd.makeEntitySetNameCmd(vid, rec.name)) end)
      end
      local why = nil
      if not success then
        local money = A.getMoney and A.getMoney() or nil
        why = "vom Spiel abgelehnt (Depot " .. tostring(depot) ..
          (money and string.format(", Kasse %.0f", money) or "") .. ")"
      elseif not vid then
        why = "kein neues Fahrzeug gefunden"
      end
      cb(success and vid ~= nil, vid, why)
    end)
  end)
  note("buyVehicle", ok, err)
  if not ok then cb(false, nil, tostring(err)) end
end

function A.replaceVehicle(id, config, cb)
  simpleCmd("replaceVehicle", function()
    return api.cmd.makeVehicleReplaceCmd(id, makeVehicleConfig(config, A.getGameTimeMs and A.getGameTimeMs() or nil))
  end, cb)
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
-- Haltestellen am Straßenrand sind Kanten-Objekte ohne eigene Konstruktion
-- (Proposal.EdgeObject.category 0 = stop): dann gilt die Lage des Objekts
-- (EdgeObject.transf, "Position of the object in world coordinates").
-- OFFEN: dass die Station dieselbe Entität wie das Kanten-Objekt ist, sagt die
-- Referenz nicht ausdrücklich.
local function stationPos(stationEntity)
  local okC, con = pcall(api.engine.system.streetConnectorSystem.getConstructionEntityForStation, stationEntity)
  local c = okC and type(con) == "number" and con >= 0 and comp(con, "CONSTRUCTION") or nil
  if c then
    local tf = mat4ToList(c.transf)
    return { x = tf[13], y = tf[14], z = tf[15] }
  end
  local eo = comp(stationEntity, "EDGE_OBJECT")
  if eo then
    local tf = mat4ToList(eo.transf)
    if tf[13] then return { x = tf[13], y = tf[14], z = tf[15] } end
  end
  return nil
end

-- 0.5.25: Halte-Einstellungen einer Linie (Ladeart, Mindest-/Höchstwartezeit,
-- Ausweichgleise). Bis 0.5.24 gingen nur Haltestellen, Name und Farbe mit –
-- im Spiel wurden Linien deshalb "nicht synchron konfiguriert".
-- OFFEN: Feldnamen von Line.Stop wie in TPF2 (loadMode, minWaitingTime,
-- maxWaitingTime, alternativeTerminals); jedes Feld einzeln abgesichert.
local STOP_FIELDS = { "loadMode", "minWaitingTime", "maxWaitingTime" }
local function readStopCfg(s)
  local cfg, any = {}, false
  for _, f in ipairs(STOP_FIELDS) do
    local ok, v = pcall(function() return s[f] end)
    if ok and (type(v) == "number" or type(v) == "boolean") then cfg[f] = v; any = true end
  end
  pcall(function()
    local alt = {}
    for _, a in ipairs(list(s.alternativeTerminals)) do
      alt[#alt + 1] = { tonumber(a.station) or 0, tonumber(a.terminal) or 0 }
    end
    if #alt > 0 then cfg.alt = alt; any = true end
  end)
  return any and cfg or nil
end

local function applyStopCfg(stop, cfg)
  if type(cfg) ~= "table" then return end
  for _, f in ipairs(STOP_FIELDS) do
    if cfg[f] ~= nil then
      local ok, err = pcall(function() stop[f] = cfg[f] end)
      if not ok then note("stopCfg:" .. f, false, err) end
    end
  end
  if cfg.alt then
    local ok, err = pcall(function()
      local alt = {}
      for i, a in ipairs(cfg.alt) do
        local t = api.type.LineStopTerminal.new()
        t.station, t.terminal = a[1], a[2]
        alt[i] = t
      end
      stop.alternativeTerminals = alt
    end)
    if not ok then note("stopCfg:alt", false, err) end
  end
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
        stops[#stops + 1] = { pos = (st and stationPos(st)) or { x = 0, y = 0, z = 0 }, terminal = s.terminal or 0,
          cfg = readStopCfg(s) }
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
  local candidates = entitiesInArea({ x = s.pos.x, y = s.pos.y, r = 60 }, "STATION")
  -- ob die Suche im Umkreis Haltestellen am Straßenrand findet, ist offen:
  -- notfalls alle Stationen durchgehen
  local all = false
  local function scan(list_)
    for _, st in ipairs(list_) do
      local p = stationPos(st)
      if p and math.abs(p.x - s.pos.x) + math.abs(p.y - s.pos.y) < 3 then return st end
    end
  end
  local found = scan(candidates)
  if not found then
    all = true
    found = scan(entitiesInArea({ x = 0, y = 0, r = WORLD_R }, "STATION"))
  end
  if not found then return nil end
  if all then note("stopForAll", true) end
  local group = api.engine.system.stationGroupSystem.getStationGroup(found)
  local sg = comp(group, "STATION_GROUP")
  for idx, member in ipairs(sg and list(sg.stations) or {}) do
    if member == found then
      local stop = api.type.Line.Stop.new()
      stop.stationGroup = group
      stop.station = idx - 1
      stop.terminal = s.terminal or 0
      return stop
    end
  end
  return nil
end

local function makeLine(rec)
  local line = api.type.Line.new()
  local stops = {}
  for i, s in ipairs(rec.stops or {}) do
    local stop = stopFor(s)
    if not stop then
      error(string.format("Haltestelle %d nicht gefunden bei %.0f/%.0f", i, s.pos.x or 0, s.pos.y or 0), 0)
    end
    applyStopCfg(stop, s.cfg)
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
      cb(success and (lid ~= nil or not unconfirmed), lid, (not success) and "vom Spiel abgelehnt" or nil)
    end)
  end)
  note("createLine", ok, err)
  if not ok then cb(false, nil, tostring(err)) end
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

-- 0.5.25: Abriss kam beim Mitspieler nicht an. Der Abrisswerkzeug meldet sich
-- womöglich nicht mit "builder.proposalApply" (OFFEN: Ereignisname in TF3 nicht
-- dokumentiert; in TPF2 hieß er "builder.apply"). Beide Namen zählen, dazu
-- jedes "…apply"-Ereignis des Abrisswerkzeugs.
function A.isBuildEvent(id, name)
  if name == "builder.proposalApply" or name == "builder.apply" then return true end
  if type(id) == "string" and type(name) == "string" and id:lower():find("bulldoz", 1, true)
      and name:lower():find("apply", 1, true) then
    return true
  end
  return false
end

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
    local ter = p.terrain
    ter.baseHeightMod = g
    p.terrain = ter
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
