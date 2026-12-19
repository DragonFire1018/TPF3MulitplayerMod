-- Prüft das Game-Script (lan_multiplayer.script.lua) mit einer nachgebauten
-- api/app-Oberfläche. Nachgebaut sind genau die dokumentierten Funktionen,
-- die die Mod benutzt; jeder Aufruf einer anderen Funktion schlägt fehl.
--   lua5.1 tests/lua/test_gamescript.lua
dofile("tests/lua/setup.lua")
local json = require "/lanmp/json.lua"

local t = 0
local files, cmds, pushes = {}, {}, {}
-- Ordner, die app.saveUserdata annimmt. Im Spiel (0.5.5) lehnte es "lanmp"
-- ab, obwohl der Ordner existierte – angenommen wird hier zunächst keiner.
local validDirs = {}
local function strict(name, tbl)
  return setmetatable(tbl, { __index = function(_, k) error("nicht nachgebaut: " .. name .. "." .. tostring(k), 2) end })
end

api = strict("api", {
  type = strict("api.type", {
    ComponentType = setmetatable({}, { __index = function(_, k) return k end }),
    enum = strict("enum", { RoadType = { STREET = 0, TRACK = 1 } }),
    Vec2f = { new = function(x, y) return { x = x, y = y } end },
    Vec3f = { new = function(x, y, z) return { x = x, y = y, z = z } end },
  }),
  util = strict("api.util", {
    getApplicationTime = function() return t end,
    getLocalTime = function() return 1700000000 + math.floor(t) end,
  }),
  engine = strict("api.engine", {
    getComponent = function(id, typ)
      if typ == "GAME_TIME" then return { gameTime = math.floor(t * 1000) } end
      if typ == "GAME_SPEED" then return { speedup = 1 } end
      return nil
    end,
    getEntitiesWithComponent = function() return {} end,
    entityExists = function() return false end,
    util = strict("api.engine.util", {
      getWorld = function() return 1 end,
      getPlayer = function() return 7 end,
      finance = { getPlayersBalance = function() return 5000000 end },
    }),
    system = strict("api.engine.system", {
      lineSystem = { getLinesForPlayer = function() return {} end },
    }),
  }),
  gui = strict("api.gui", {
    camera = { getCenter = function() return { x = 10, y = 20, z = 0 } end,
      getHeightAboveTerrain = function() return 500 end },
    mouse = { hasTerrainPosition = function() return false end },
    mission = { setZoneCircle = function() end, removeZone = function() end },
    fireReactEvent = function(name, param) pushes[#pushes + 1] = { name = name, param = param } end,
  }),
  cmd = strict("api.cmd", {
    makeScriptingSendEventCmd = function(src, id, name, param)
      return { kind = "event", src = src, id = id, name = name, param = param }
    end,
    makeGameSetSpeedCmd = function(s) return { kind = "speed", s = s } end,
    sendCommand = function(c, cb) cmds[#cmds + 1] = c; if cb then cb({}, true) end end,
  }),
})

app = strict("app", {
  saveUserdata = function(dir, name, tbl)
    -- so meldet sich das Spiel bei einem Ordner, den es nicht annimmt
    if not validDirs[dir] then error("The directory you trying to access is not available or invalid") end
    files[dir .. "/" .. name] = json.decode(json.encode(tbl))
  end,
  loadUserdata = function(dir, name) return files[dir .. "/" .. name] end,
  removeUserdata = function(dir, name) files[dir .. "/" .. name] = nil end,
  getUserDataFolder = function() return "C:/Steam/userdata/1/3493540/local" end,
  findAllSavegames = function(ns) assert(ns == "savegame"); return { { saveName = "meine_karte" } } end,
  SaveGameNamespace = { getSavegame = function() return "savegame" end },
})
local logs = {}
debugPrint = function(m) logs[#logs + 1] = tostring(m) end

-- wie das Spiel "datei.script@funktion" auflöst: Datei ausführen, data() aufrufen
local function loadScript(path)
  data = nil
  dofile(path)
  assert(type(data) == "function", path .. ": function data() not defined")
  local t = data()
  data = nil
  return t
end
local script = loadScript("mod/lan_multiplayer_1/content/lanmp/lan_multiplayer.script.lua")
local gs = dofile("mod/lan_multiplayer_1/content/lanmp/lan_multiplayer.gs.lua")

local failed = 0
local function check(cond, msg)
  if cond then print("  ok    " .. msg) else failed = failed + 1; print("  FEHLER " .. msg) end
end

-- .gs.lua verweist auf die vier Funktionen
data = nil
local desc = (function() gs = nil; dofile("mod/lan_multiplayer_1/content/lanmp/lan_multiplayer.gs.lua"); return data() end)()
check(desc.guiUpdateScript.fileName == "lan_multiplayer.script@guiUpdate"
  and desc.handleEventScript.fileName == "lan_multiplayer.script@handleEvent", ".gs.lua nennt die Script-Funktionen")

-- Engine-Zustand
local stored = nil
local subs = {}
local state = {
  hasEventSubscriptions = function() return next(subs) ~= nil end,
  subscribeToEvent = function(_, n) subs[n] = true end,
  set = function(_, v) stored = v end,
  get = function() return stored end,
}
script.update({}, state, 0.1)
check(subs.lanmpPersist, "update abonniert das Persistenz-Ereignis")

local stateRO = { get = function() return stored end }
local v = script.guiHandleEvent({}, stateRO, {}, "", "lanmp_ui", "view", nil)
check(type(v) == "table" and v.bridge == false, "Ansicht vor dem Start")

-- kein Austauschordner wird angenommen
for _ = 1, 30 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
local function logged(s)
  for _, l in ipairs(logs) do if l:find(s, 1, true) then return true end end
  return false
end
check(next(files) == nil and logged("Kann in keinen Austauschordner schreiben")
  and logged("(lanmp: ") and logged(" | mod_presets: ") and logged("not available or invalid"),
  "abgelehnte Ordner werden alle gemeldet")
local last = pushes[#pushes]
check(last and last.name == "lanmpView" and type(last.param) == "table" and last.param.exchangeOk == false,
  "Spielleiste bekommt die Daten per fireReactEvent (mit Hinweis auf den Ordner)")
local n = #pushes
for _ = 1, 10 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
check(#pushes - n == 2, "Daten gehen alle 0,5 s an die Spielleiste")

-- mod_presets wird angenommen: die Mod schreibt dort (mit Präfix)
validDirs.mod_presets = true
for _ = 1, 35 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
local probe = files["mod_presets/lanmp_probe"]
check(probe ~= nil and logged("Austausch funktioniert jetzt – Ordner mod_presets"),
  "probe landet im ersten Ordner, den das Spiel annimmt")
local info = probe and json.decode(probe.json) or {}
check(info.exchangeDir == "mod_presets", "probe nennt den Austauschordner")
-- später angenommene Ordner ändern nichts mehr
validDirs.lanmp = true
for _ = 1, 35 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
check(files["lanmp/probe"] == nil, "die Mod bleibt beim gewählten Ordner")
check(info.saveGames and info.saveGames[1] == "meine_karte", "probe enthält die Spielstandnamen")
check(info.userDataFolder == "C:/Steam/userdata/1/3493540/local", "probe enthält den Userdata-Ordner")

-- Bridge meldet sich als Gastgeber
files["mod_presets/lanmp_status"] = { json = json.encode({ epoch = "e1", ts = 1700000003, role = "host", playerId = "p1",
  players = { { id = "p1", name = "Anna", connected = true, active = true } }, inSeq = 0, lobbyStarted = true }) }
for _ = 1, 10 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
local hello = false
for name, f in pairs(files) do
  if name:match("^mod_presets/lanmp_out_") then
    for _, m in ipairs(json.decode(f.json)) do if m.t == "hello" then hello = true end end
  end
end
check(hello, "hello geht als out_-Datei an die Bridge")
v = script.guiHandleEvent({}, stateRO, {}, "", "lanmp_ui", "view", nil)
check(v.bridge == true and v.role == "host" and v.started == true, "Ansicht nach dem Start")

-- Persistenz: GUI -> Script-Event -> Engine-Zustand
for _ = 1, 120 do t = t + 0.1; script.guiUpdate({}, stateRO, {}) end
local ev
for _, c in ipairs(cmds) do if c.kind == "event" and c.name == "lanmpPersist" then ev = c end end
check(ev ~= nil and ev.id == "lanmp", "Mod-Daten gehen als Script-Event an den Engine-Teil")
if ev then script.handleEvent({}, state, ev.src, ev.id, ev.name, ev.param) end
check(stored and stored.lanmp and stored.lanmp.version == 2, "Engine-Teil speichert sie mit state:set")

-- Bau-Ereignis ohne Session-Absturz
script.guiHandleEvent({}, stateRO, {}, "", "trackBuilder", "builder.proposalApply", { proposal = {}, data = { costs = 100 } })
check(true, "builder.proposalApply wird verarbeitet")

-- Geländeerkennung des echten Adapters: nur reine Geländeformung zählt
local GameApi = require "/lanmp/game_api.lua"
local grid = { width = 12, height = 9 }
local terraform = { proposal = { terrain = { baseHeightMod = grid }, toAdd = {}, toRemove = {},
  proposal = { addedSegments = {}, removedSegments = {}, edgeObjectsToAdd = {} } } }
local trackWithEmbankment = { proposal = { terrain = { baseHeightMod = grid }, toAdd = {}, toRemove = {},
  proposal = { addedSegments = { {} }, removedSegments = {}, edgeObjectsToAdd = {} } } }
local stationWithTerrain = { proposal = { terrain = { baseHeightMod = grid }, toAdd = { {} }, toRemove = {},
  proposal = { addedSegments = {}, removedSegments = {}, edgeObjectsToAdd = {} } } }
local noTerrain = { proposal = { terrain = { baseHeightMod = { width = 0, height = 0 } } } }
check(GameApi.isTerrainChange(terraform) == true, "reine Geländeformung wird erkannt")
check(GameApi.isTerrainChange(trackWithEmbankment) == false, "Damm unter einem neuen Gleis ist keine Geländeformung")
check(GameApi.isTerrainChange(stationWithTerrain) == false, "Gelände unter einem Bahnhof ist keine Geländeformung")
check(GameApi.isTerrainChange(noTerrain) == false, "ohne Höhenänderung keine Geländeformung")
check(GameApi.isTerrainChange({}) == false, "unvollständiges Ereignis führt nicht zum Absturz")

-- Geländeformung direkt übertragen: Raster lesen und als api.type.Proposal
-- (terrain.baseHeightMod) nachbauen. writable: at() verweist auf die Zelle.
local function mockGrid(writable)
  return { new = function(x0, y0, w, h, v)
    local g = { x0 = x0 or 0, y0 = y0 or 0, width = w or 0, height = h or 0, cells = {} }
    function g:at(pos)
      local i = pos.y * self.width + pos.x
      self.cells[i] = self.cells[i] or { x = v or 0, y = v or 0 }
      if writable then return self.cells[i] end
      return { x = self.cells[i].x, y = self.cells[i].y }
    end
    return g
  end }
end
api.type.Vec2i = { new = function(x, y) return { x = x, y = y } end }
api.type.Proposal = { new = function() return { terrain = {} } end }
local src = mockGrid(true).new(100, 200, 4, 3, 0)
src:at({ x = 1, y = 2 }).x = 2.5
src:at({ x = 3, y = 0 }).y = -1
local rec = GameApi.readTerrainMod({ proposal = { terrain = { baseHeightMod = src } } })
check(rec and rec.w == 4 and rec.h == 3 and rec.x0 == 100 and #rec.cells == 2, "Geländeraster wird gelesen (nur geänderte Zellen)")
local function freshApi()
  package.loaded["/lanmp/game_api.lua"] = nil
  local m = require "/lanmp/game_api.lua"
  package.loaded["/lanmp/game_api.lua"] = GameApi
  return m
end
local origBuildCmd = rawget(api.cmd, "makeWorldBuildProposalCmd")
local builtTerrain
api.cmd.makeWorldBuildProposalCmd = function(p, ctx, ignore, player)
  builtTerrain = p.terrain.baseHeightMod
  return { kind = "terrain" }
end
api.type.GridVec2f = mockGrid(true)
local ga = freshApi()
res, resErr = nil, nil
ga.applyBuild({ terrain = json.decode(json.encode(rec)) }, function(ok, e) res, resErr = ok, e end)
check(res == true and builtTerrain and builtTerrain.x0 == 100 and builtTerrain:at({ x = 1, y = 2 }).x == 2.5
  and builtTerrain:at({ x = 3, y = 0 }).y == -1 and builtTerrain:at({ x = 0, y = 0 }).x == 0,
  "Geländeformung wird als Proposal mit gleichem Raster nachgebaut" .. (resErr and (" – " .. resErr) or ""))
api.type.GridVec2f = mockGrid(false)
builtTerrain = nil
ga = freshApi()
res, resErr = nil, nil
ga.applyBuild({ terrain = json.decode(json.encode(rec)) }, function(ok, e) res, resErr = ok, e end)
check(res == false and builtTerrain == nil and tostring(resErr):find("nicht beschreibbar", 1, true),
  "Raster nicht beschreibbar: wird erkannt und gemeldet (dann Karten-Abgleich)")
api.cmd.makeWorldBuildProposalCmd = origBuildCmd

-- Determinismus-Test im echten Adapter: Debug-Befehl und Messwerte
api.cmd.debug = strict("api.cmd.debug", {
  makeGamePerformSimulationStepsCmd = function(n) return { kind = "steps", n = n } end,
})
local stepped
GameApi.performSimulationSteps(25, function(ok) stepped = ok end)
check(stepped == true and cmds[#cmds].kind == "steps" and cmds[#cmds].n == 25,
  "Simulationsschritte über api.cmd.debug.makeGamePerformSimulationStepsCmd")
local ents = { TRANSPORT_VEHICLE = { 31, 30 }, SIM_PERSON = { 52, 50, 51 }, TOWN_BUILDING = { 70 }, INDUSTRY = { 80 } }
local comps = {
  [50] = { SIM_PERSON = { targetOrAtEntity = 70, happiness = 0.5 } },
  [51] = { SIM_PERSON = { targetOrAtEntity = 80, happiness = 0.25 } },
  [52] = { SIM_PERSON = { targetOrAtEntity = 70, happiness = 1 } },
  [70] = { TOWN_BUILDING = { level = 2, timeBuilt = 1234 } },
  [80] = { INDUSTRY = { level = 1, upgradeProgress = 0.3, closureTimeStamp = -1, stockList = 81 } },
  [81] = { STOCK_LIST = { thrownAwayCargo = 4 } },
}
local origGet, origEnts = api.engine.getComponent, api.engine.getEntitiesWithComponent
api.engine.getComponent = function(id, typ)
  if comps[id] and comps[id][typ] then return comps[id][typ] end
  return origGet(id, typ)
end
api.engine.getEntitiesWithComponent = function(typ, filter)
  if filter then return origEnts(typ, filter) end
  local r = {}
  for i, id in ipairs(ents[typ] or {}) do r[i] = id end
  return r
end
api.engine.util.vehicle = { getPosition = function(id) return { x = id * 10, y = 5, z = 1 } end }
local fp1 = GameApi.simFingerprint()
local readable = true
for _, k in ipairs({ "gt", "money", "vehicles", "persons", "buildings", "industries" }) do
  if type(fp1[k]) ~= "string" or fp1[k]:sub(1, 1) == "?" then readable = false; print("    " .. k .. " = " .. tostring(fp1[k])) end
end
check(readable, "alle Messwerte lesbar")
check(fp1.persons:match("^3#") ~= nil, "Einwohner werden gezählt")
ents.SIM_PERSON = { 51, 52, 50 }
check(GameApi.simFingerprint().persons == fp1.persons, "Reihenfolge der Entities spielt keine Rolle")
comps[51].SIM_PERSON.happiness = 0.26
check(GameApi.simFingerprint().persons ~= fp1.persons, "Änderung eines Einwohners wird erkannt")
api.engine.util.vehicle.getPosition = function(id) return { x = id * 10 + 0.01, y = 5, z = 1 } end
check(GameApi.simFingerprint().vehicles ~= fp1.vehicles, "1 cm Fahrzeugbewegung wird erkannt")
api.engine.getComponent, api.engine.getEntitiesWithComponent = origGet, origEnts
-- 0.5.26: alle Kanten über das Straßennetz (die Schleife über BASE_EDGE lehnt das Spiel ab)
do
  local sys = api.engine.system
  local had = rawget(sys, "streetSystem")
  rawset(sys, "streetSystem", { getNode2SegmentMap = function() return { [5] = { 12, 10 }, [6] = { 10, 11 }, [7] = {} } end })
  local ids = GameApi.allEdgeIds()
  check(#ids == 3 and ids[1] == 10 and ids[2] == 11 and ids[3] == 12,
    "alle Kanten aus streetSystem.getNode2SegmentMap (jede einmal, sortiert)")
  rawset(sys, "streetSystem", had)
end
api.cmd.debug = nil
local errText
GameApi.performSimulationSteps(5, function(ok, err) stepped, errText = ok, err end)
check(stepped == false and errText ~= nil, "fehlender Debug-Befehl wird als Fehler gemeldet")

-- Spielstand mit Test-Auftrag: das Game-Script hält sofort beim ersten Bild an
local script2 = loadScript("mod/lan_multiplayer_1/content/lanmp/lan_multiplayer.script.lua")
local before = #cmds
script2.guiUpdate({}, { get = function() return { lanmp = { dettest = { id = "x" } } } end }, {})
local paused = false
for i = before + 1, #cmds do if cmds[i].kind == "speed" and cmds[i].s == 0 then paused = true end end
check(paused, "Spielstand mit Test-Auftrag: Pause schon beim ersten guiUpdate")

-- Bauen im echten Adapter: neue Kanten tragen Fahrspuren und Straßentyp der
-- Vorlage; Knoten und Kanten werden je Liste ab -1 nummeriert, und lehnt das
-- Spiel das ab, wird die gemeinsame Nummerierung versucht (und gemerkt).
api.type.SimpleProposal = { new = function() return { streetProposal = {} } end }
api.type.SegmentAndEntity = { new = function() return { comp = {}, playerOwned = {}, streetEdge = {} } end }
api.type.NodeAndEntity = { new = function() return { comp = {} } end }
api.type.Context = { new = function() return {} end }
api.type.enum.BaseEdgeType = { NORMAL = 0, BRIDGE = 1, TUNNEL = 2 }
api.type.enum.EdgeObjectType = { STOP_LEFT = 0, STOP_RIGHT = 1, SIGNAL = 2 }
api.res = strict("api.res", {
  streetTemplateRep = {
    find = function(n) return n == "street/standard.lua" and 7 or -1 end,
    get = function(i) assert(i == 7); return { roadType = 0, laneConfigs = { "L1", "L2" }, streetStyle = "style/std" } end,
  },
})
-- Wie im Spiel: der Befehl lässt sich immer erstellen; ob die Nummerierung
-- stimmt, zeigt erst das Ausführen (Rückruf mit success = false)
local wanted, built, attempts = "perList", nil, 0
local lastPlayerInitiated = nil
local function numberingOk(sp)
  local E = #sp.edgesToAdd
  local seen = {}
  for i, e in ipairs(sp.edgesToAdd) do
    if wanted == "edgesFirst" and e.entity ~= -i then return false end
    if wanted == "perList" and e.entity ~= -i then return false end
    if wanted ~= "perList" then if seen[e.entity] then return false end; seen[e.entity] = true end
  end
  for i, n in ipairs(sp.nodesToAdd) do
    if wanted == "edgesFirst" and n.entity ~= -(E + i) then return false end
    if wanted == "perList" and n.entity ~= -i then return false end
    if wanted == "shared" and seen[n.entity] then return false end
    seen[n.entity] = true
  end
  if wanted == "shared" then
    -- gemeinsamer Zähler in Vergabe-Reihenfolge (Kante, dann ihre Knoten)
    local ids = {}
    for id in pairs(seen) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) return a > b end)
    for i, id in ipairs(ids) do if id ~= -i then return false end end
    if sp.edgesToAdd[1] and sp.edgesToAdd[2] and sp.edgesToAdd[2].entity == -2 then return false end
  end
  return true
end
api.cmd.makeWorldBuildProposalCmd = function(proposal, ctx, ignoreErrors, playerInitiated)
  attempts = attempts + 1
  lastPlayerInitiated = playerInitiated
  local sp = proposal.streetProposal
  local nodes = {}
  for _, n in ipairs(sp.nodesToAdd) do nodes[n.entity] = true end
  for _, e in ipairs(sp.edgesToAdd) do
    if not (nodes[e.comp.node0] and nodes[e.comp.node1]) then error("Unknown exception") end
    if type(e.comp.laneConfigs) ~= "table" or #e.comp.laneConfigs == 0 or e.comp.roadType == nil
        or e.comp.type ~= 0 or e.comp.typeIndex ~= -1 or e.comp.roadStyle ~= "style/std"
        or not e.comp.position0 or not e.comp.position1 then
      error("Unknown exception")
    end
  end
  built = proposal
  if wanted == "nilctx" then return { kind = "build", proposal = proposal, valid = ctx == nil } end
  return { kind = "build", proposal = proposal, valid = numberingOk(sp) }
end
local origSendB = api.cmd.sendCommand
api.cmd.sendCommand = function(c, cb)
  cmds[#cmds + 1] = c
  if cb then cb({}, c.kind ~= "build" or c.valid ~= false) end
end
local function street(x0, x1)
  return { p0 = { x = x0, y = 0, z = 0 }, p1 = { x = x1, y = 0, z = 0 }, t0 = { x = x1 - x0, y = 0, z = 0 },
    t1 = { x = x1 - x0, y = 0, z = 0 }, kind = "STREET", data = { template = "street/standard.lua" } }
end
local res, resErr
GameApi.applyBuild({ edgesAdd = { street(0, 100), street(100, 200) } }, function(ok, e) res, resErr = ok, e end)
local sp1 = built and built.streetProposal
check(res == true and sp1 and #sp1.edgesToAdd == 2 and #sp1.nodesToAdd == 3 and attempts == 1
  and sp1.edgesToAdd[1].entity == -1 and sp1.edgesToAdd[2].entity == -2 and sp1.nodesToAdd[1].entity == -1
  and sp1.nodesToAdd[3].entity == -3 and sp1.edgesToAdd[1].comp.node0 == -1 and sp1.edgesToAdd[1].comp.position1.x == 100,
  "Straße: Kanten und Knoten je ab -1 (wie MPFevers Nachbau per Skript), Positionen gesetzt" ..
  (resErr and (" – " .. resErr) or ""))
check(lastPlayerInitiated == true, "nachgebaut als vom Spieler ausgelöster Bau (Städte rechnen wie beim Bauenden)")
-- verlangt das Spiel eine andere Nummerierung, lehnt es beim Ausführen ab:
-- dann die nächste versuchen (bis 0.5.18 nur, wenn das Erstellen scheiterte)
local GA2 = freshApi()
-- (0.5.32: edgesFirst/shared gestrichen; das Spiel nimmt hier nur Befehle ohne Kontext an)
wanted, attempts, res = "nilctx", 0, nil
GA2.applyBuild({ edgesAdd = { street(300, 400), street(400, 500) } }, function(ok, e) res, resErr = ok, e end)
local shIdx
for i, v in ipairs(GA2.BUILD_VARIANTS) do if v.ctx == "nil" and not shIdx then shIdx = i end end
check(GA2.BUILD_VARIANTS[shIdx] ~= nil, "Variante ohne Kontext vorhanden")
for _, v in ipairs(GA2.BUILD_VARIANTS) do
  check(v.ids ~= "edgesFirst" and v.ids ~= "shared", "keine Nummerierung edgesFirst/shared (Absturz 0.5.31): " .. v.name)
end
-- (0.5.25: nach jeder Ablehnung ohne ignoreErrors zuerst dieselbe Variante mit)
check(res == true and attempts >= shIdx and attempts <= shIdx + 3, "abgelehnt beim Ausführen: nächste Variante wird versucht (" .. attempts .. ")" ..
  (resErr and (" – " .. resErr) or ""))
attempts, res = 0, nil
GA2.applyBuild({ edgesAdd = { street(500, 600) } }, function(ok, e) res, resErr = ok, e end)
check(res == true and attempts == 1, "die bestätigte Nummerierung wird danach zuerst genommen")
attempts, res = 0, nil
wanted = "perList"
GA2.applyBuild({ edgesAdd = { street(700, 800) } }, function(ok, e) res, resErr = ok, e end)
-- 0.5.25: eine abgelehnte gemerkte Variante bricht nicht mehr ab (im Spiel: Anschluss an
-- Stadtstraße → Kollision → Abgleich); die übrigen werden begrenzt weiter versucht
check(res == true and attempts > 1 and attempts <= 2 * #GA2.BUILD_VARIANTS,
  "gemerkte Variante abgelehnt: weitere Varianten (begrenzt) statt Abbruch (" .. attempts .. ")")
wanted = "perList"
-- 0.5.24: Im Spiel scheiterte bis 0.5.23 jeder Nachbau schon beim Erstellen
-- ("Unknown exception"). Dann kommt die Bauart von MPFever an die Reihe:
-- Kanten ab -1001, Knoten ab -1, Kontext wie das Straßenwerkzeug,
-- ignoreErrors = false, Spuren der Vorlage direkt – und wird gemerkt.
do
  local GA3 = freshApi()
  local tries, args, lastSp, lastCtx = 0, {}, nil, nil
  api.cmd.makeWorldBuildProposalCmd = function(proposal, ctx, ie, pi, fifth)
    tries = tries + 1
    local sp = proposal.streetProposal
    for _, e in ipairs(sp.edgesToAdd) do
      if e.entity > -1000 or ie ~= false then error("Unknown exception") end
    end
    args = { ie = ie, pi = pi, fifth = fifth }
    lastSp, lastCtx = sp, ctx
    return { kind = "build", proposal = proposal, valid = true }
  end
  local before = #logs
  res = nil
  GA3.applyBuild({ edgesAdd = { street(900, 1000) } }, function(ok, e) res, resErr = ok, e end)
  local e1 = lastSp and lastSp.edgesToAdd[1]
  check(res == true and tries == 2 and e1 and e1.entity == -1001 and lastSp.nodesToAdd[1].entity == -1
    and e1.comp.node0 == -1 and e1.comp.laneConfigs[1] == "L1" and e1.comp.roadType == 0
    and lastCtx and lastCtx.gatherBuildings == true and args.ie == false and args.pi == true and args.fifth == true,
    "Erstellen scheitert: Bauart wie MPFever wird versucht und geht (" .. tries .. ", " .. tostring(resErr) .. ")")
  local seen = {}
  for i = before + 1, #logs do
    if logs[i]:find("Variante 2/", 1, true) then seen.v = true end
    if logs[i]:find("Kante neu -1001", 1, true) and logs[i]:find("n0=-1", 1, true) then seen.k = true end
    if logs[i]:find("Erstellen scheitert", 1, true) and logs[i]:find("Unknown exception", 1, true) then seen.e = true end
    if logs[i]:find("Probelauf", 1, true) then seen.p = true end
  end
  check(seen.v and seen.k and seen.e and seen.p, "Fehlersuche: Varianten, Kanten-Felder, Fehler und Probelauf im Spiel-Log")
  tries, res = 0, nil
  GA3.applyBuild({ edgesAdd = { street(1000, 1100) } }, function(ok, e) res, resErr = ok, e end)
  check(res == true and tries == 1, "gelungene Variante wird gemerkt und zuerst versucht (" .. tries .. ")")
end
api.cmd.sendCommand = origSendB
res = nil
GameApi.applyBuild({ edgesAdd = { { p0 = { x = 0, y = 9, z = 0 }, p1 = { x = 9, y = 9, z = 0 }, t0 = { x = 9, y = 0, z = 0 },
  t1 = { x = 9, y = 0, z = 0 }, kind = "STREET", data = { template = "mod_strasse.lua" } } } },
  function(ok, e) res, resErr = ok, e end)
check(res == false and tostring(resErr):find("Straßenvorlage auf diesem PC nicht vorhanden: mod_strasse.lua", 1, true),
  "fehlende Straßenvorlage wird mit Namen gemeldet")

-- Bauwerk (z.B. Bahnhof mit Modulen): Parameter kamen über JSON mit
-- Text-Schlüsseln an; ein Spiel, das einen Kontext ablehnt, bekommt nil
api.type.SimpleProposal.ConstructionEntity = { new = function() return {} end }
api.type.Vec4f = { new = function(a, b, c, d) return { a, b, c, d } end }
api.type.Mat4f = { new = function(a, b, c, d) return { a, b, c, d } end }
local gotCon, gotCtx
api.cmd.makeWorldBuildProposalCmd = function(proposal, ctx)
  if ctx ~= nil then error("Unknown exception") end
  gotCon, gotCtx = proposal.constructionsToAdd[1], ctx
  return { kind = "build", proposal = proposal }
end
local tf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 50, 60, 0, 1 }
res, resErr = nil, nil
GameApi.applyBuild({ consAdd = { { fileName = "station/rail/modular_station.con", transf = tf, pos = { x = 50, y = 60, z = 0 },
  params = { length = 2, modules = { ["1004001"] = { name = "platform.module" } } } } } },
  function(ok, e) res, resErr = ok, e end)
check(res == true and gotCon and gotCon.params.modules[1004001] ~= nil and gotCon.params.modules["1004001"] == nil
  and gotCon.params.length == 2 and gotCon.fileName == "station/rail/modular_station.con",
  "Bauwerk: Zahlenschlüssel wiederhergestellt, ohne Kontext versucht" .. (resErr and (" – " .. resErr) or ""))
-- Im Simulationsschritt (update des Game-Scripts) lehnt das Spiel Rückrufe ab
-- und führt den Befehl dann nicht aus (0.5.16 im Spiel gesehen): ohne Rückruf
-- nochmal schicken, wirkt im Engine-Zustand sofort
local origSend = api.cmd.sendCommand
local sentPlain = {}
local lineIds = { 3 }
api.cmd.sendCommand = function(c, cb)
  if cb then error("[string \"lan_multiplayer_1::/lanmp/game_api.lua\"]:728: Callbacks are currently disallowed") end
  sentPlain[#sentPlain + 1] = c
  if c.kind == "lineCreate" then lineIds[#lineIds + 1] = 42 end
end
res, resErr = nil, nil
GameApi.applyBuild({ consAdd = { { fileName = "station/rail/modular_station.con", transf = tf, pos = { x = 50, y = 60, z = 0 },
  params = { length = 2 } } } }, function(ok, e) res, resErr = ok, e end)
check(res == true and #sentPlain == 1 and sentPlain[1].kind == "build" and GameApi.callbacksBlocked(),
  "Rückruf verboten: Bau ohne Rückruf geschickt und als ausgeführt gemeldet" .. (resErr and (" – " .. resErr) or ""))
local origLines = api.engine.system.lineSystem.getLinesForPlayer
api.engine.system.lineSystem.getLinesForPlayer = function() return lineIds end
api.type.Line = { new = function() return {} end }
api.type.Vec3f = { new = function(x, y, z) return { x, y, z } end }
api.cmd.makeLineCreateCmd = function() return { kind = "lineCreate" } end
local gotLine
GameApi.createLine({ name = "L1", stops = {} }, function(ok, id) res, gotLine = ok, id end)
check(res == true and gotLine == 42, "Rückruf verboten: neue Linie an der neuen ID erkannt (" .. tostring(gotLine) .. ")")
api.engine.system.lineSystem.getLinesForPlayer = origLines
api.cmd.sendCommand = origSend
api.cmd.makeWorldBuildProposalCmd = function() error("Unknown exception\nstack traceback: …") end
res, resErr = nil, nil
GameApi.applyBuild({ consAdd = { { fileName = "depot/x.con", transf = tf, pos = { x = 1, y = 2, z = 0 }, params = { a = 1 } } } },
  function(ok, e) res, resErr = ok, e end)
check(res == false and tostring(resErr):find("depot/x.con(a)", 1, true) ~= nil
  and not tostring(resErr):find("stack traceback", 1, true),
  "Fehlermeldung nennt Bauwerk und Parameter, ohne Stacktrace: " .. tostring(resErr))

-- 0.5.19: Bauwerk + angeschlossene Gleise in einer Aktion. Das Spiel lehnt den
-- gemeinsamen Vorschlag ab (Anschlussknoten doppelt); dann erst Bauwerke,
-- danach Kanten – und die Ablehnung nennt den Grund aus resultProposalData.
-- frischer Adapter: oben wurde "Rückruf verboten" erkannt und gemerkt
local G19 = freshApi()
local sentBuilds = {}
api.cmd.makeWorldBuildProposalCmd = function(proposal, ctx)
  return { kind = "build", proposal = proposal }
end
api.cmd.sendCommand = function(c, cb)
  if c.kind ~= "build" then if cb then cb({}, true) end; return end
  local p = c.proposal
  local nCons = #(p.constructionsToAdd or {})
  local nEdges = #(p.streetProposal.edgesToAdd or {})
  sentBuilds[#sentBuilds + 1] = { cons = nCons, edges = nEdges }
  if nCons > 0 and nEdges > 0 then
    return cb({ resultProposalData = { errorState = { critical = true, messages = { "Knoten doppelt" }, warnings = {} },
      collisionInfo = { collisionEntities = { { entity = 99 } } } } }, false)
  end
  cb({}, true)
end
res, resErr = nil, nil
G19.applyBuild({ consAdd = { { fileName = "station/rail/modular_station.con", transf = tf, pos = { x = 50, y = 60, z = 0 },
  params = { length = 2 } } }, edgesAdd = { street(0, 100) } }, function(ok, e) res, resErr = ok, e end)
-- (der gemeinsame Vorschlag wird mit allen Varianten versucht)
local nb = #sentBuilds
check(res == true and nb >= #G19.BUILD_VARIANTS + 2 and nb <= 2 * #G19.BUILD_VARIANTS + 2 and sentBuilds[nb - 1].cons == 1 and sentBuilds[nb - 1].edges == 0
  and sentBuilds[nb].cons == 0 and sentBuilds[nb].edges == 1 and tostring(resErr):find("zwei Schritten", 1, true),
  "abgelehnter Bau mit Bauwerk und Kanten: in zwei Schritten nachgebaut (" .. tostring(resErr) .. ")")
api.cmd.sendCommand = function(c, cb)
  if c.kind ~= "build" then if cb then cb({}, true) end; return end
  cb({ resultProposalData = { errorState = { critical = true, messages = { "Zu steil" }, warnings = {} },
    collisionInfo = { collisionEntities = { { entity = 99 } } } } }, false)
end
res, resErr = nil, nil
G19.applyBuild({ edgesAdd = { street(0, 100) } }, function(ok, e) res, resErr = ok, e end)
check(res == false and tostring(resErr):find("Zu steil", 1, true) and tostring(resErr):find("1 Kollision", 1, true)
  and tostring(resErr):find("kritisch", 1, true),
  "Ablehnung nennt Meldung und Kollision des Spiels: " .. tostring(resErr))
api.cmd.sendCommand = origSend

-- Spuren, Gleisabstand, Bauschutz und Stadtstraße (ohne Besitzer)
-- (eigene Vorlage: die von oben liegt schon im Zwischenspeicher des Adapters)
api.res.streetTemplateRep.find = function(n)
  return ({ ["street/standard.lua"] = 7, ["street/lanes.lua"] = 8 })[n] or -1
end
api.res.streetTemplateRep.get = function(i)
  assert(i == 8)
  return { roadType = 0, laneConfigs = { { speed = 10, width = 3, forward = true }, { speed = 10, width = 3, forward = true } },
    streetStyle = "style/std" }
end
-- LaneConfig wie im Spiel: transportModes ab Index 0, Kopie beim Lesen
api.type.LaneConfig = { new = function()
  local store = { tm = {} }
  for j = 0, 15 do store.tm[j] = false end
  return setmetatable({}, {
    __index = function(_, k)
      if k == "transportModes" then local c = {}; for j = 0, 15 do c[j] = store.tm[j] end; return c end
      return store[k]
    end,
    __newindex = function(_, k, v)
      if k == "transportModes" then for j = 0, 15 do store.tm[j] = v[j] == true end else store[k] = v end
    end,
  })
end }
api.type.PlayerOwned = { new = function() return {} end }
local gotSeg
api.cmd.makeWorldBuildProposalCmd = function(proposal)
  gotSeg = proposal.streetProposal.edgesToAdd[1]
  return { kind = "build", proposal = proposal }
end
local e1 = street(0, 100)
e1.data.template = "street/lanes.lua"
e1.lanes = { { speed = 20, width = 3, forward = true, offset = -2, modes = { 2 } },
  { speed = 20, width = 3, forward = false, offset = 2, modes = { 2 } } }
e1.dist, e1.locked, e1.town = 5, true, true
res, resErr = nil, nil
G19.applyBuild({ edgesAdd = { e1 } }, function(ok, e) res, resErr = ok, e end)
local lanes = gotSeg and gotSeg.comp.laneConfigs
check(res == true and lanes and #lanes == 2 and lanes[1].speed == 20 and lanes[2].forward == false
  and lanes[1].offset == -2 and lanes[2].transportModes[2] == true and lanes[2].transportModes[1] == false
  and gotSeg.streetEdge.precedenceNode0 == 2
  and gotSeg.comp.distance == 5 and gotSeg.comp.roadDevelopmentLocked == true and gotSeg.playerOwned.player == nil,
  "Kante mit neu gebauten Spuren des Absenders (Verkehrsarten ab Index 0), Vorfahrt 2, Gleisabstand und Bauschutz; Stadtstraße ohne Besitzer" .. (resErr and (" – " .. resErr) or ""))
e1.lanes = nil
G19.applyBuild({ edgesAdd = { e1 } }, function(ok, e) res, resErr = ok, e end)
lanes = gotSeg and gotSeg.comp.laneConfigs
check(res == true and lanes and #lanes == 2 and lanes[1].speed == 10 and lanes[1].transportModes ~= nil,
  "ohne Spuren des Absenders: Spuren der Vorlage als neue LaneConfig-Objekte")
res = nil
G19.applyBuild({ edgesAdd = { street(0, 100) } }, function(ok, e) res, resErr = ok, e end)
check(res == true and gotSeg.playerOwned.player == 7, "eigene Kante gehört dem Spieler")

-- Fahrzeugkauf: vollständige Konfiguration, Depot über den Verweis des Absenders
-- bzw. das nächste Depot der passenden Verkehrsart
local ents2 = {
  [500] = { CONSTRUCTION = { fileName = "depot/train.con", transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 100, 100, 0, 1 }, depots = { 501 } } },
  [501] = { VEHICLE_DEPOT = { carrier = 1 } },
  [600] = { CONSTRUCTION = { fileName = "depot/road.con", transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 105, 100, 0, 1 }, depots = { 601 } } },
  [601] = { VEHICLE_DEPOT = { carrier = 0 } },
}
local origGet2 = api.engine.getComponent
api.engine.getComponent = function(id, typ)
  if ents2[id] and ents2[id][typ] then return ents2[id][typ] end
  return origGet2(id, typ)
end
api.engine.util.octree = { findEntitiesInCircle = function(c, r, typ)
  if typ == "CONSTRUCTION" then return { 600, 500 } end
  return {}
end }
api.type.TransportVehicleConfig = { new = function() return {} end }
-- part.part kommt (wie womöglich im Spiel) beim Lesen als Kopie
api.type.TransportVehiclePart = { new = function()
  local store = { part = {} }
  return setmetatable({}, {
    __index = function(_, k)
      local v = store[k]
      if k ~= "part" then return v end
      local r = {}
      for kk, vv in pairs(v) do r[kk] = vv end
      return r
    end,
    __newindex = function(_, k, v) store[k] = v end,
  })
end }
api.type.LoadConfig = { new = function() return {} end }
api.res.modelRep = { find = function(n) return ({ ["loco.mdl"] = 11, ["wagon.mdl"] = 12 })[n] or -1 end,
  get = function(id) return { metadata = { transportVehicle = { compartments = { {}, {} } } } } end }
local boughtAt, boughtCfg
api.cmd.makeVehicleBuyCmd = function(pl, depot, cfg) boughtAt, boughtCfg = depot, cfg; return { kind = "buy" } end
api.cmd.makeEntitySetNameCmd = function() return { kind = "name" } end
api.cmd.sendCommand = function(c, cb) if cb then cb(c.kind == "buy" and { resultVehicleEntity = 77 } or {}, true) end end
local vok, vid, vwhy
G19.buyVehicle({ pos = { x = 104, y = 100 }, carrier = 1, config = {
  models = { { model = "loco.mdl", reversed = false, load = { { 0, -1 } }, auto = { true }, bought = 5000, color = { 1, 0, 0 } },
    { model = "wagon.mdl", reversed = true } },
  groups = { 3 } } }, function(ok, id, why) vok, vid, vwhy = ok, id, why end)
local parts = boughtCfg and boughtCfg.vehicles
check(vok == true and vid == 77 and boughtAt == 501 and parts and #parts == 2
  and #parts[1].part.compartment2loadConfig == 1 and parts[1].purchaseTime == 5000 and parts[1].part.color[1] == 1
  and #parts[2].part.compartment2loadConfig == 2 and parts[2].part.reversed == true and parts[2].autoLoadConfig[2] == true
  and parts[2].maintenanceState == 1 and #boughtCfg.vehicleGroups == 2,
  "Zug: Depot der Bahn (nicht das nähere Straßendepot), Ladung, Farbe, Kaufzeit, Gruppen ergeben die Teile" ..
  (vwhy and (" – " .. vwhy) or ""))
boughtAt = nil
G19.buyVehicle({ pos = { x = 0, y = 0 }, carrier = 0, depot = { fileName = "depot/road.con", pos = { x = 105, y = 100 }, index = 1 },
  config = { models = { { model = "loco.mdl" } } } }, function(ok, id, why) vok, vid, vwhy = ok, id, why end)
check(vok == true and boughtAt == 601, "Depot über den Verweis des Absenders (Bauwerk und Position)")
api.engine.util.octree = { findEntitiesInCircle = function() return {} end }
G19.buyVehicle({ pos = { x = 900, y = 900 }, carrier = 2, config = { models = { { model = "loco.mdl" } } } },
  function(ok, id, why) vok, vid, vwhy = ok, id, why end)
check(vok == false and tostring(vwhy):find("kein passendes Depot bei 900/900", 1, true), "fehlendes Depot wird mit Ort gemeldet: " .. tostring(vwhy))
api.engine.util.octree = { findEntitiesInCircle = function(c, r, typ)
  if typ == "CONSTRUCTION" then return { 600, 500 } end
  return {}
end }
api.cmd.sendCommand = function(c, cb) if cb then cb({}, false) end end
G19.buyVehicle({ pos = { x = 104, y = 100 }, carrier = 1, config = { models = { { model = "loco.mdl" } } } },
  function(ok, id, why) vok, vid, vwhy = ok, id, why end)
check(vok == false and tostring(vwhy):find("vom Spiel abgelehnt", 1, true) and tostring(vwhy):find("Kasse", 1, true),
  "abgelehnter Kauf nennt Depot und Kasse: " .. tostring(vwhy))
-- Absender: volle Konfiguration und Depot-Verweis eines frisch gekauften Zugs
ents2[700] = { TRANSPORT_VEHICLE = { carrier = 1, depot = 501, transportVehicleConfig = {
  vehicles = { { part = { modelId = 11, reversed = false, compartment2loadConfig = { { loadConfigIndex = 1, cargoTypeId = 4 } },
    color = { x = -1, y = 0, z = 0 } }, purchaseTime = 7000, maintenanceState = 1, autoLoadConfig = { false } } },
  vehicleGroups = { 1 }, muFileNames = {} } } }
api.engine.system.streetConnectorSystem = { getConstructionEntityForDepot = function(d) return d == 501 and 500 or -1 end }
api.res.modelRep.getName = function(id) return id == 11 and "loco.mdl" or "?" end
local det = G19.vehicleDetails(700)
check(det and det.carrier == 1 and det.depot and det.depot.fileName == "depot/train.con" and det.depot.pos.x == 100
  and det.config.models[1].model == "loco.mdl" and det.config.models[1].load[1][1] == 1 and det.config.models[1].load[1][2] == 4
  and det.config.models[1].auto[1] == false and det.config.models[1].color == nil and det.config.models[1].bought == 7000
  and det.config.groups[1] == 1,
  "Absender liest volle Konfiguration, Verkehrsart und Depot des neuen Fahrzeugs")
api.engine.system.streetConnectorSystem = nil
api.cmd.sendCommand = origSend
api.engine.getComponent = origGet2
api.engine.util.octree = nil

-- Wie das Spiel womöglich: Unter-Objekte (streetProposal, comp, playerOwned,
-- streetEdge) kommen beim Lesen als Kopie; nur Zurückschreiben wirkt.
local function copyOnRead(fields)
  local store = {}
  for k, v in pairs(fields) do store[k] = v end
  local function shallow(t)
    if type(t) ~= "table" then return t end
    local r = {}
    for k, v in pairs(t) do r[k] = v end
    return r
  end
  return setmetatable({}, {
    __index = function(_, k) return shallow(store[k]) end,
    __newindex = function(_, k, v) store[k] = v end,
  })
end
local origSP, origSeg, origNode = api.type.SimpleProposal, api.type.SegmentAndEntity, api.type.NodeAndEntity
api.type.SimpleProposal = { new = function() return copyOnRead({ streetProposal = {} }) end,
  ConstructionEntity = origSP.ConstructionEntity }
api.type.SegmentAndEntity = { new = function() return copyOnRead({ comp = {}, playerOwned = {}, streetEdge = {} }) end }
api.type.NodeAndEntity = { new = function() return copyOnRead({ comp = {} }) end }
api.type.SimpleStreetProposal = { EdgeObject = { new = function() return {} end } }
local copyBuilt
api.cmd.makeWorldBuildProposalCmd = function(proposal) copyBuilt = proposal; return { kind = "build" } end
api.cmd.sendCommand = function(c, cb) if cb then cb({}, true) end end
local G20 = freshApi()
local sig = street(0, 100)
sig.data.template = "street/lanes.lua"
res, resErr = nil, nil
G20.applyBuild({ edgesAdd = { sig }, objectsAdd = { { p0 = sig.p0, p1 = sig.p1, param = 0.5, left = false,
  model = "signal.mdl", kind = "SIGNAL" } } }, function(ok, e) res, resErr = ok, e end)
local csp = copyBuilt and copyBuilt.streetProposal
local cseg = csp and csp.edgesToAdd and csp.edgesToAdd[1]
local ccomp = cseg and cseg.comp
check(res == true and csp and #csp.edgesToAdd == 1 and #csp.nodesToAdd == 2 and ccomp.node0 == -1 and ccomp.node1 == -2
  and ccomp.roadTemplate == "street/lanes.lua" and (csp.nodesToAdd[1].comp.position.x or csp.nodesToAdd[1].comp.position[1]) == 0
  and cseg.playerOwned.player == 7 and #csp.edgeObjectsToAdd == 1
  and ccomp.objects and ccomp.objects[1][1] == -400000000 and ccomp.objects[1][2] == 2,
  "Kopie beim Lesen: Straßenteil, Kante, Knoten und Besitzer werden zurückgeschrieben; Signal steht in der Objektliste" ..
  (resErr and (" – " .. resErr) or ""))
-- 0.5.32: Kanten-Objekte verweisen auf die STELLE der neuen Kante (-1 .. -N),
-- auch bei Kanten-Nummern ab -1001 (Spiel-Log 0.5.31, proposal_util.cpp:206)
do
  local G32 = freshApi()
  local seenEo, seenIds, splitTries = {}, {}, 0
  api.cmd.makeWorldBuildProposalCmd = function(proposal)
    local sp = proposal.streetProposal
    -- 0.5.32-Absturz: Kanten-Objekt in einem "split"-Vorschlag (Kanten ab -1001)
    if sp.edgesToAdd[1] and sp.edgesToAdd[1].entity <= -1000 then
      splitTries = splitTries + 1
      error("Unknown exception")
    end
    for _, eo in ipairs(sp.edgeObjectsToAdd or {}) do seenEo[#seenEo + 1] = eo.edgeEntity end
    seenIds[#seenIds + 1] = sp.edgesToAdd[1] and sp.edgesToAdd[1].entity
    return { kind = "build" }
  end
  api.cmd.sendCommand = function(c, cb) if cb then cb({}, true) end end
  res, resErr = nil, nil
  local s2 = street(0, 100)
  s2.data.template = "street/lanes.lua"
  G32.applyBuild({ edgesAdd = { s2 }, objectsAdd = { { p0 = s2.p0, p1 = s2.p1, param = 0.5, left = false,
    model = "signal.mdl", kind = "SIGNAL" } } }, function(ok, e) res, resErr = ok, e end)
  check(res == true and splitTries == 0 and seenIds[#seenIds] == -1 and seenEo[#seenEo] == -1,
    "Kanten-Objekt auf neuer Kante: nie \"split\", Signal verweist auf Kante -1 (" ..
    tostring(splitTries) .. "/" .. tostring(seenIds[#seenIds]) .. "/" .. tostring(seenEo[#seenEo]) .. ")" ..
    (resErr and (" – " .. resErr) or ""))
end
api.type.SimpleProposal, api.type.SegmentAndEntity, api.type.NodeAndEntity = origSP, origSeg, origNode
api.cmd.sendCommand = origSend

-- 0.5.31: Abriss lässt keinen Knoten ohne Kanten zurück (nodesToRemove).
-- Netz: Knoten 1 (0/0) – Kante 10 – Knoten 2 (100/0) – Kante 11 – Knoten 3 (200/0)
do
  local net = {
    [1] = { BASE_NODE = { position = { x = 0, y = 0, z = 0 } } },
    [2] = { BASE_NODE = { position = { x = 100, y = 0, z = 0 } }, BASE_NODE_CONFIG = {} },
    [3] = { BASE_NODE = { position = { x = 200, y = 0, z = 0 } }, BASE_NODE_CONFIG = {} },
    [10] = { BASE_EDGE = { node0 = 1, node1 = 2, position0 = { x = 0, y = 0, z = 0 }, position1 = { x = 100, y = 0, z = 0 },
      objects = {} } },
    [11] = { BASE_EDGE = { node0 = 2, node1 = 3, position0 = { x = 100, y = 0, z = 0 }, position1 = { x = 200, y = 0, z = 0 },
      objects = {} } },
  }
  local seg2node = { [1] = { 10 }, [2] = { 10, 11 }, [3] = { 11 } }
  local origGet3 = api.engine.getComponent
  api.engine.getComponent = function(id, typ)
    local e = net[id]
    if e then
      for k, v in pairs(e) do if api.type.ComponentType[k] == typ or k == typ then return v end end
      return nil
    end
    return origGet3(id, typ)
  end
  api.engine.util.octree = { findEntitiesInCircle = function(c, r, typ)
    local out = {}
    for id, e in pairs(net) do
      if (typ == "BASE_NODE" or typ == api.type.ComponentType.BASE_NODE) and e.BASE_NODE then out[#out + 1] = id end
      if (typ == "BASE_EDGE" or typ == api.type.ComponentType.BASE_EDGE) and e.BASE_EDGE then out[#out + 1] = id end
    end
    table.sort(out)
    return out
  end }
  local sys = api.engine.system
  local hadSS = rawget(sys, "streetSystem")
  rawset(sys, "streetSystem", { getNode2SegmentMap = function() return seg2node end })
  local origSP3, origSeg3, origNode3 = api.type.SimpleProposal, api.type.SegmentAndEntity, api.type.NodeAndEntity
  api.type.SimpleProposal = { new = function() return { streetProposal = {} } end }
  api.type.SegmentAndEntity = { new = function() return { comp = {}, playerOwned = {}, streetEdge = {} } end }
  api.type.NodeAndEntity = { new = function() return { comp = {} } end }
  local got
  api.cmd.makeWorldBuildProposalCmd = function(proposal) got = proposal; return { kind = "build" } end
  api.cmd.sendCommand = function(c, cb) if cb then cb({}, true) end end
  local G21 = freshApi()
  local function rm(x0, x1) return { p0 = { x = x0, y = 0, z = 0 }, p1 = { x = x1, y = 0, z = 0 } } end
  local function ids(t) local r = {}; for i, v in ipairs(t or {}) do r[i] = tostring(v) end; return table.concat(r, ",") end
  -- Kante 11 weg: Knoten 3 hängt danach an nichts mehr, Knoten 2 noch an Kante 10
  res, resErr, got = nil, nil, nil
  G21.applyBuild({ edgesRemove = { rm(100, 200) } }, function(ok, e) res, resErr = ok, e end)
  local gsp = got and got.streetProposal
  check(res == true and gsp and ids(gsp.edgesToRemove) == "11" and ids(gsp.nodesToRemove) == "3"
    and ids(gsp.nodeConfigsToRemove) == "2",
    "Abriss: Knoten ohne Kanten in nodesToRemove (nicht zusätzlich in nodeConfigsToRemove), " ..
    "Knoten mit verbleibender Kante bleibt – weg: " .. ids(gsp and gsp.nodesToRemove) ..
    ", Konfig: " .. ids(gsp and gsp.nodeConfigsToRemove) .. (resErr and (" – " .. resErr) or ""))
  -- Kante 11 durch eine neue Kante 100–200 ersetzen (Übergang/Ausbau): Knoten 3 wird weiter genutzt
  res, resErr, got = nil, nil, nil
  local repl = street(100, 200)
  repl.data.template = "street/lanes.lua"
  G21.applyBuild({ edgesRemove = { rm(100, 200) }, edgesAdd = { repl } }, function(ok, e) res, resErr = ok, e end)
  gsp = got and got.streetProposal
  check(res == true and gsp and #(gsp.nodesToRemove or {}) == 0 and #gsp.edgesToAdd == 1,
    "Ersatzkante: weiter genutzter Knoten wird nicht entfernt – weg: " .. ids(gsp and gsp.nodesToRemove) ..
    (resErr and (" – " .. resErr) or ""))
  -- Netz nicht lesbar: nichts entfernen (lieber wie bisher)
  rawset(sys, "streetSystem", { getNode2SegmentMap = function() error("nicht erlaubt") end })
  res, resErr, got = nil, nil, nil
  G21.applyBuild({ edgesRemove = { rm(100, 200) } }, function(ok, e) res, resErr = ok, e end)
  gsp = got and got.streetProposal
  check(gsp and gsp.nodesToRemove == nil, "unlesbares Netz: keine Knoten entfernt")
  rawset(sys, "streetSystem", hadSS)
  api.engine.getComponent = origGet3
  api.engine.util.octree = nil
  api.type.SimpleProposal, api.type.SegmentAndEntity, api.type.NodeAndEntity = origSP3, origSeg3, origNode3
  api.cmd.sendCommand = origSend
end

pushes = {}
script.guiHandleEvent({}, stateRO, {}, "", "lanmp_ui", "diagnose", nil)
check(pushes[1] and pushes[1].name == "lanmpDiag" and type(pushes[1].param) == "table",
  "Diagnose-Ergebnis geht auch per fireReactEvent an die Leiste")

local errs = {}
for _, l in ipairs(logs) do
  -- Fehlersuch-Zeilen des Nachbaus geben Meldungen des Spiels wieder (gewollt)
  if l:find("[lanmp-bau]", 1, true) then
  elseif l:find("Fehler") or l:find("fehlgeschlagen") or l:find("gestört") then errs[#errs + 1] = l end
end
check(#errs == 0, "keine Fehler im Protokoll" .. (#errs > 0 and (": " .. table.concat(errs, " | ")) or ""))

print(failed == 0 and "\nGame-Script: alles in Ordnung" or ("\nGame-Script: " .. failed .. " Fehler"))
os.exit(failed == 0 and 0 or 1)
