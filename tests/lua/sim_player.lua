-- Simulierter Spieler: echte Mod-Logik (Session) + simulierte Welt.
-- Wird vom End-to-End-Test (tests/python/test_e2e.py) zusammen mit zwei
-- echten Bridges gestartet.
--
-- Ablauf: Lobby -> Start -> Karte übertragen -> gemeinsames Bauen (Gleise,
-- Bahnhof, Asset, Oberleitung, Signale, Wegpunkt) -> Linien und Fahrzeuge des
-- gemeinsamen Unternehmens (der Gastgeber stellt den Bus des Mitspielers um)
-- -> Gelände des Gastgebers -> automatischer Karten-Abgleich -> Tempo-Wunsch
-- des Mitspielers -> künstlicher Desync beim Mitspieler -> automatische
-- Neusynchronisation.
--
-- Der Austauschordner entspricht "<Userdata>/lanmp"; userdata_fs.lua ersetzt
-- app.saveUserdata/loadUserdata/removeUserdata.
--
-- Szenario "steps": Schritt-Lockstep (die Bridge des Gastgebers läuft mit
-- step_mode). Beide bauen, der Mitspieler drückt die Tempo-Taste des Spiels
-- (wird zum Wunsch an den Gastgeber), am Ende rechnen beide exakt gleich.
-- "steps_noise": die Simulation des Mitspielers würfelt – die exakte
-- Prüfung muss das erkennen und alle laden die Karte neu.
--
-- Szenario "dettest": nach dem Start fordert der Gastgeber den
-- Determinismus-Test an; danach wird normal weitergebaut. "dettest_noise":
-- ebenso, aber die Simulation des Mitspielers würfelt anders (nicht
-- deterministisch) – der Test muss das erkennen.
--
--   lua5.1 tests/lua/sim_player.lua <host|client> <austauschordner> <spielstandordner> <ausgabe.json> <dauer_s> [full|dettest]
dofile("tests/lua/setup.lua")

local json = require "/lanmp/json.lua"
local Session = require "/lanmp/session.lua"
local W = require "fake_world"
local UD = require "userdata_fs"

local role, exDir, saveDir, outFile, duration = arg[1], arg[2], arg[3], arg[4], tonumber(arg[5] or "25")
local scenario = arg[6] or "full"
local noise = (scenario == "dettest_noise" or scenario == "steps_noise" or scenario == "takt_noise")
  and role == "client"
local takt = scenario == "takt" or scenario == "takt_noise"
local DT = 0.05

local world, session
local function newSession(store)
  session = Session.new({ api = world:api(), backend = UD.new(exDir), store = store or {},
    config = { syncPeriod = 3, terrainSyncDelay = 1.5 } })
  -- Gleichtakt: Zustand des Game-Scripts (wie stateRO:get() im Spiel)
  if takt then session.readEngine = function() return world:engineState() end end
  session:writeProbe()
end

if role == "host" then
  world = W.new({ nextId = 1, saveDir = saveDir, discrete = takt })
  -- Bestand vor Sitzungsbeginn ("Spielstand des Gastgebers")
  world:buildConstruction("station/rail/station.con", { x = 0, y = 0 })
  world:buildConstruction("station/rail/station.con", { x = 1000, y = 0 })
  world:buildConstruction("depot/train_depot.con", { x = 50, y = 50 })
  world:buildTrack({ x = 0, y = 0 }, { x = 1000, y = 0 })
else
  world = W.new({ nextId = 90000, saveDir = saveDir, discrete = takt })
end
newSession()

local done = {}
local activeAt = nil
local resyncs, desyncInjected, reloads = 0, nil, 0
local prevLogs = {}
local syncFrames, activeFrames = 0, 0
local function once(name, cond, fn)
  if not done[name] and cond then done[name] = true; fn() end
end

local function localEvent(id, param)
  session:onGuiEvent(id, "builder.proposalApply", param, world.clockValue)
end

local function findCon(pattern, x, y)
  for id, c in pairs(world.cons) do
    if c.fileName:find(pattern) and math.abs(c.pos.x - x) < 1 and math.abs(c.pos.y - y) < 1 then return id end
  end
end

local function findLine(name)
  for id, l in pairs(world.lines) do if l.name == name then return id end end
end

local function vehicleOfOwner(owner)
  for id in pairs(world.vehicles) do
    local nid = session.fleet:nidOf("v", id)
    if nid and nid:match("^" .. owner .. ":") then return id end
  end
end

while world.clockValue < duration do
  world:step(DT)
  local t = world.clockValue
  -- Tempo-Taste des Spiels im Schritt-Lockstep: im selben Bild bemerkt die
  -- Mod das und hält wieder an (bester Fall; siehe README "OFFEN")
  if done.speedPress == true then world.speed = 2; done.speedPress = "gedrückt" end
  local ok, err = pcall(session.tick, session, t, os.time())
  if not ok then io.stderr:write("tick-Fehler: " .. tostring(err) .. "\n") end

  -- Laden eines empfangenen Spielstands simulieren (wie im Spiel: alles neu)
  if world.reloadRequested then
    local name = world.reloadRequested
    resyncs = resyncs + session.stats.resyncs
    for _, l in ipairs(session.logLines or {}) do prevLogs[#prevLogs + 1] = l end
    local clockValue = world.clockValue
    world = W.load(saveDir .. "/" .. name .. ".sav", { saveDir = saveDir, idShift = 1000 * (reloads + 1),
      noise = noise, discrete = takt })
    world.clockValue = clockValue
    reloads = reloads + 1
    newSession(world.persisted)
  end

  if session:isActive() and session.started and not activeAt then activeAt = t end
  -- Anteil "synchron", solange das Spiel läuft. Gewollte Pausen (Gastgeber
  -- pausiert für einen Karten-Abgleich oder wartet auf den Langsamsten)
  -- zählen nicht mit – dort steht der Mitspieler zu Recht still.
  local tsState = session.timesync.state or ""
  local hostPaused = tsState:find("^pausiert") or tsState:find("^Gastgeber wartet")
  if role == "client" and session:isActive() and session.started and activeAt and t > activeAt + 2
      and not hostPaused then
    activeFrames = activeFrames + 1
    if tsState:find("^synchron") then syncFrames = syncFrames + 1 end
  end
  local others = 0
  for _, p in ipairs((session:status() or {}).players or {}) do
    if p.id ~= session:playerId() and p.active then others = others + 1 end
  end

  local stepDone = session.step and session.step.done or 0
  if scenario == "steps" or scenario == "steps_noise" then
    done.maxTurn = math.max(done.maxTurn or 0, stepDone)
    if session.stepOn and world.speed ~= 0 then done.ranFree = (done.ranFree or 0) + 1 end
    if role == "host" then
      -- zeitlich mitten in eine Runde gelegt (nicht genau auf das Rundenende)
      if stepDone > 10 and others > 0 and not done.hostTrackTime then done.hostTrackTime = t + 0.37 end
      once("hostTrack", done.hostTrackTime ~= nil and t >= done.hostTrackTime, function()
        local _, param = world:buildTrack({ x = 1000, y = 0 }, { x = 1000, y = 800 }, 20000)
        localEvent("trackBuilder", param)
        done.hostTrackAt = t
      end)
    else
      if stepDone > 15 and not done.clientStationTime then done.clientStationTime = t + 0.53 end
      once("clientStation", done.clientStationTime ~= nil and t >= done.clientStationTime, function()
        local _, p1 = world:buildConstruction("station/rail/station.con", { x = 1000, y = 800 }, 150000)
        localEvent("constructionBuilder", p1)
      end)
      -- Tempo-Taste des Spiels: wird zum Wunsch an den Gastgeber, das Spiel bleibt angehalten
      once("clientSpeed", stepDone > 25, function() done.speedPress = true end)
    end
  elseif takt then
    local inTakt = session.step ~= nil and session.step.style == "takt" and session.step.takt ~= nil
    if inTakt and others > 0 then
      done.taktFrames = (done.taktFrames or 0) + 1
      if world.speed ~= 0 then done.ranFree = (done.ranFree or 0) + 1 end
      done.taktSince = done.taktSince or t
      done.maxGt = math.max(done.maxGt or 0, world.gtMs or 0)
      done.taktStats = { holds = session.step.takt.holds, late = session.step.takt.late,
        applied = session.step.takt.applied, checks = session.step.takt.checks,
        engineOk = session.step.takt.engineOk, fallback = session.step.takt.fallback,
        gui = session.step.takt.gui,
        stepMs = session.step.takt.stepMs }
    end
    local since = done.taktSince
    -- Wie im Spiel: vor dem Bauen/Kaufen wird gezielt (Werkzeug, Fenster) –
    -- das sind Eingaben, die den Spieler als "baut gerade" melden
    local function aiming(from, to, id)
      if since and t > since + from and t < since + to and (done.aimAt or 0) + 0.2 <= t then
        done.aimAt = t
        session:onGuiEvent(id, "builder.proposalCreate", {}, world.clockValue)
      end
    end
    if role == "host" then
      aiming(1.2, 2.37, "trackBuilder")
      once("hostTrack", since ~= nil and t > since + 2.37, function()
        local _, param = world:buildTrack({ x = 1000, y = 0 }, { x = 1000, y = 800 }, 20000)
        localEvent("trackBuilder", param)
      end)
    else
      aiming(4.3, 6.03, "constructionBuilder")
      once("clientStation", since ~= nil and t > since + 6.03, function()
        local _, p1 = world:buildConstruction("station/rail/station.con", { x = 1000, y = 800 }, 150000)
        localEvent("constructionBuilder", p1)
      end)
      aiming(6.5, 8.1, "depotWindow")
      once("clientFleet", since ~= nil and t > since + 8.1, function()
        local line = world:createLineLocal("Client-Linie",
          { findCon("station", 0, 0), findCon("station", 1000, 0) })
        local v = world:buyVehicleLocal(findCon("depot", 50, 50), { { model = "client_bus.mdl" } }, 100000)
        world.vehicles[v].line = line
      end)
      -- Tempo-Taste des Spiels: wird zum Wunsch an den Gastgeber
      once("clientSpeed", since ~= nil and t > since + 11.0, function() done.speedPress = true end)
    end
  elseif scenario == "dettest" or scenario == "dettest_noise" then
    if role == "host" then
      once("clientIn", others > 0, function() done.clientInAt = t end)
      if done.clientInAt then
        once("dettest", t > done.clientInAt + 1.0, function() session:requestDettest() end)
      end
      once("result", session.dettestResult ~= nil, function() done.resultAt = t end)
      if done.resultAt then
        -- danach geht das gemeinsame Spiel normal weiter
        once("trackAfter", t > done.resultAt + 1.0 and session:isActive(), function()
          local _, param = world:buildTrack({ x = 1000, y = 0 }, { x = 1000, y = 800 }, 20000)
          localEvent("trackBuilder", param)
        end)
      end
    end
  elseif role == "host" then
    once("track", t > 1.0, function()
      local _, param = world:buildTrack({ x = 1000, y = 0 }, { x = 1000, y = 800 }, 20000)
      localEvent("trackBuilder", param)
    end)
    once("clientIn", others > 0, function() done.clientInAt = t end)
    if done.clientInAt then
      once("hostFleet", t > done.clientInAt + 1.0, function()
        local line = world:createLineLocal("Host-Linie", { findCon("station", 0, 0), findCon("station", 1000, 0) })
        local v = world:buyVehicleLocal(findCon("depot", 50, 50), { { model = "host_lok.mdl" } }, 200000)
        world.vehicles[v].line = line
      end)
      once("asset", t > done.clientInAt + 2.0, function()
        local _, param = world:buildConstruction("asset/tree_group_large.con", { x = 300, y = 300 }, 500,
          { density = 3 })
        localEvent("constructionBuilder", param)
      end)
      -- Gelände: wird nicht als Befehl übertragen; die Mod verteilt danach
      -- automatisch die Karte an alle
      once("terrain", t > done.clientInAt + 4.0, function()
        localEvent("bulldozer", world:terraform({ x = 600, y = 600 }, 25, 5))
      end)
      once("catenary", t > done.clientInAt + 3.0, function()
        local e = world:findEdgeBetween({ x = 0, y = 0 }, { x = 1000, y = 0 })
        local _, param = world:upgradeEdge(e, { catenary = true })
        localEvent("trackBuilder", param)
      end)
      -- Gemeinsames Unternehmen: der Gastgeber setzt den Bus, den der
      -- Mitspieler gekauft hat, auf seine Linie – das ist erlaubt
      once("shared", t > done.clientInAt + 9.0 and vehicleOfOwner("p2") ~= nil and session:isActive()
          and not session:busy(), function()
        world.vehicles[vehicleOfOwner("p2")].line = findLine("Host-Linie")
      end)
    end
  else
    if activeAt then
      once("clientBuild", t > activeAt + 1.0, function()
        local _, p1 = world:buildConstruction("station/rail/station.con", { x = 1000, y = 800 }, 150000)
        localEvent("constructionBuilder", p1)
        local _, p2 = world:buildTrack({ x = 1000, y = 800 }, { x = 1500, y = 800 }, 30000)
        localEvent("trackBuilder", p2)
      end)
      once("clientFleet", t > activeAt + 3.0, function()
        local line = world:createLineLocal("Client-Linie",
          { findCon("station", 1000, 0), findCon("station", 1000, 800) })
        local v = world:buyVehicleLocal(findCon("depot", 50, 50), { { model = "client_bus.mdl" } }, 100000)
        world.vehicles[v].line = line
      end)
      once("signals", t > activeAt + 4.0, function()
        -- Signale und Wegpunkt auf das Gleis des Gastgebers
        local e = world:findEdgeBetween({ x = 1000, y = 0 }, { x = 1000, y = 800 })
        localEvent("trackBuilder", world:placeObject(e, 0.3, "railroad/signal_new_block.mdl", true, "SIGNAL"))
        localEvent("trackBuilder", world:placeObject(e, 0.7, "railroad/signal_path_new.mdl", false, "SIGNAL", true))
        localEvent("trackBuilder", world:placeObject(e, 0.5, "railroad/waypoint.mdl", true, "WAYPOINT"))
      end)
      -- erst, wenn der Mitspieler synchron spielt (nicht während er eine Karte lädt –
      -- ein Tempo-Wunsch beim Laden geht mit dem alten Spiel verloren)
      once("speed", t > activeAt + 6.0 and session:isActive() and not session:busy()
          and tsState:find("^synchron") ~= nil, function()
        world.speed = 2        -- Spieler klickt auf "schneller" -> Wunsch an den Gastgeber
      end)
      -- Künstlicher Desync: ein Gleis verschwindet nur hier, ohne Meldung
      once("desync", t > activeAt + 10.0, function()
        local e = world:findEdgeBetween({ x = 1000, y = 800 }, { x = 1500, y = 800 })
        world:removeEdge(e)
        session.infra:scanArea({ x = 1250, y = 800, r = 300 }, true)
        desyncInjected = t
      end)
    end
    world.cursor = { x = 1200, y = 700, z = 0 }
  end
  os.execute("sleep " .. DT)
end

local vm = session:viewModel(world.clockValue)
local presence = {}
for pid, p in pairs(session.presence.remote) do presence[pid] = p end
local f = io.open(outFile, "wb")
f:write(json.encode({
  role = role, active = session:isActive(), summary = world:summary(), stats = session.stats,
  company = vm.company, vehicles = vm.vehicles,
  presence = presence, sync = vm.sync, gt = world.gt,
  timediff = session.timesync.lastDiff,
  logs = session.logLines, prevLogs = prevLogs,
  resyncs = resyncs + session.stats.resyncs, reloads = reloads, desyncInjected = desyncInjected,
  syncRatio = activeFrames > 0 and syncFrames / activeFrames or 0,
  userSpeed = session:isHost() and session.pacer.userSpeed or session.timesync.hostSpeed,
  terrainEvents = session.stats.terrain or 0,
  dettestResult = session.dettestResult, speed = world.speed,
  stepOn = session.stepOn, stepDone = session.step and session.step.done or nil, maxTurn = done.maxTurn,
  ranFree = done.ranFree, taktFrames = done.taktFrames, maxGt = done.maxGt, taktStats = done.taktStats,
  gtMs = world.gtMs, stepsRun = world.stepsRun, engineEvents = world.engineEvents,
  noBuildZones = world.noBuildZones, stepSpeed = session.stepSpeed, sims = world.sims, money = world.money,
}))
f:close()
