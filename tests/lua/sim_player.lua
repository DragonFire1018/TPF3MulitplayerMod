-- Simulierter Spieler: echte Mod-Logik (Session) + simulierte Welt.
-- Wird vom End-to-End-Test (tests/python/test_e2e.py) zusammen mit zwei
-- echten Bridges gestartet.
--
--   lua5.1 tests/lua/sim_player.lua <host|client> <austauschordner> <spielstandordner> <ausgabe.json> <dauer_s>
package.path = "mod/lan_multiplayer_1/res/scripts/?.lua;tests/lua/?.lua;" .. package.path

local json = require "lanmp/json"
local Session = require "lanmp/session"
local W = require "fake_world"

local role, exDir, saveDir, outFile, duration = arg[1], arg[2], arg[3], arg[4], tonumber(arg[5] or "25")
local DT = 0.05

local world, session
local function newSession(store)
  session = Session.new({ api = world:api(), fs = io, dir = exDir, store = store or {},
    config = { startCapital = 1000000 } })
end

if role == "host" then
  world = W.new({ nextId = 1, saveDir = saveDir })
  -- Bestand vor Sitzungsbeginn ("Spielstand des Gastgebers")
  world:buildConstruction("station/rail/station.con", { x = 0, y = 0 })
  world:buildConstruction("station/rail/station.con", { x = 1000, y = 0 })
  world:buildConstruction("depot/train_depot.con", { x = 50, y = 50 })
  world:buildTrack({ x = 0, y = 0 }, { x = 1000, y = 0 })
else
  world = W.new({ nextId = 90000, saveDir = saveDir })
end
newSession()

local done = {}
local activeAt = nil
local function once(name, cond, fn)
  if not done[name] and cond then done[name] = true; fn() end
end

local function localEvent(id, param)
  session:onGuiEvent(id, "builder.apply", param, world.clockValue)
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
  local ok, err = pcall(session.tick, session, t, os.time())
  if not ok then io.stderr:write("tick-Fehler: " .. tostring(err) .. "\n") end

  -- Laden eines empfangenen Spielstands simulieren (wie im Spiel: alles neu)
  if world.reloadRequested then
    local name = world.reloadRequested
    world = W.load(saveDir .. "/" .. name .. ".sav", { saveDir = saveDir, idShift = 1000 })
    newSession(world.persisted)
  end

  if session:isActive() and session.started and not activeAt then activeAt = t end
  local others = 0
  for _, p in ipairs((session:status() or {}).players or {}) do
    if p.id ~= session:playerId() and p.active then others = others + 1 end
  end

  if role == "host" then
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
      -- Regelverstoß: Fahrzeug des Mitspielers auf eigene Linie setzen
      once("steal", t > done.clientInAt + 6.0 and vehicleOfOwner("p2") ~= nil, function()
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
  ledger = session:isHost() and session.ledger:snapshot() or session.remoteLedger,
  presence = presence, warnings = session.fleet.warnings, sync = vm.sync, gt = world.gt,
  timediff = session.timesync.lastDiff,
  logs = session.logLines, owners = session.fleet:countByOwner(),
}))
f:close()
