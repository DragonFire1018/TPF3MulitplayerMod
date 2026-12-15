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
api.type.SegmentAndEntity = { new = function() return { comp = {}, playerOwned = {} } end }
api.type.NodeAndEntity = { new = function() return { comp = {} } end }
api.type.Context = { new = function() return {} end }
api.type.enum.BaseEdgeType = { NORMAL = 0, BRIDGE = 1, TUNNEL = 2 }
api.res = strict("api.res", {
  streetTemplateRep = {
    find = function(n) return n == "street/standard.lua" and 7 or -1 end,
    get = function(i) assert(i == 7); return { roadType = 0, laneConfigs = { "L1", "L2" }, streetStyle = "style/std" } end,
  },
})
local wanted, built, attempts = "perList", nil, 0
local lastPlayerInitiated = nil
api.cmd.makeWorldBuildProposalCmd = function(proposal, ctx, ignoreErrors, playerInitiated)
  attempts = attempts + 1
  lastPlayerInitiated = playerInitiated
  local sp = proposal.streetProposal
  local nodes = {}
  for i, n in ipairs(sp.nodesToAdd) do
    local expect = wanted == "perList" and -i or nil
    if expect and n.entity ~= expect then error("Unknown exception") end
    nodes[n.entity] = true
  end
  for i, e in ipairs(sp.edgesToAdd) do
    if wanted == "perList" and e.entity ~= -i then error("Unknown exception") end
    if wanted == "shared" and nodes[e.entity] then error("Unknown exception") end
    if not (nodes[e.comp.node0] and nodes[e.comp.node1]) then error("Unknown exception") end
    if type(e.comp.laneConfigs) ~= "table" or #e.comp.laneConfigs == 0 or e.comp.roadType == nil
        or e.comp.type ~= 0 or e.comp.typeIndex ~= -1 or e.comp.roadStyle ~= "style/std" then
      error("Unknown exception")
    end
  end
  built = proposal
  return { kind = "build", proposal = proposal }
end
local function street(x0, x1)
  return { p0 = { x = x0, y = 0, z = 0 }, p1 = { x = x1, y = 0, z = 0 }, t0 = { x = x1 - x0, y = 0, z = 0 },
    t1 = { x = x1 - x0, y = 0, z = 0 }, kind = "STREET", data = { template = "street/standard.lua" } }
end
local res, resErr
GameApi.applyBuild({ edgesAdd = { street(0, 100), street(100, 200) } }, function(ok, e) res, resErr = ok, e end)
check(res == true and built and #built.streetProposal.edgesToAdd == 2 and #built.streetProposal.nodesToAdd == 3
  and attempts == 1, "Straße: Vorschlag mit Fahrspuren der Vorlage, Nummerierung je Liste" .. (resErr and (" – " .. resErr) or ""))
check(lastPlayerInitiated == true, "nachgebaut als vom Spieler ausgelöster Bau (Städte rechnen wie beim Bauenden)")
wanted, attempts, res = "shared", 0, nil
GameApi.applyBuild({ edgesAdd = { street(300, 400) } }, function(ok, e) res, resErr = ok, e end)
check(res == true and attempts == 2, "lehnt das Spiel die Nummerierung ab, klappt es mit der anderen")
attempts, res = 0, nil
GameApi.applyBuild({ edgesAdd = { street(500, 600) } }, function(ok, e) res, resErr = ok, e end)
check(res == true and attempts == 1, "die angenommene Nummerierung wird danach zuerst genommen")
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

pushes = {}
script.guiHandleEvent({}, stateRO, {}, "", "lanmp_ui", "diagnose", nil)
check(pushes[1] and pushes[1].name == "lanmpDiag" and type(pushes[1].param) == "table",
  "Diagnose-Ergebnis geht auch per fireReactEvent an die Leiste")

local errs = {}
for _, l in ipairs(logs) do
  if l:find("Fehler") or l:find("fehlgeschlagen") or l:find("gestört") then errs[#errs + 1] = l end
end
check(#errs == 0, "keine Fehler im Protokoll" .. (#errs > 0 and (": " .. table.concat(errs, " | ")) or ""))

print(failed == 0 and "\nGame-Script: alles in Ordnung" or ("\nGame-Script: " .. failed .. " Fehler"))
os.exit(failed == 0 and 0 or 1)
