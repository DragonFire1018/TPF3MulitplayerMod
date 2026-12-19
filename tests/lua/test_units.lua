-- Unit-Tests der Mod-Logik. Aufruf aus dem Repo-Wurzelverzeichnis:
--   lua5.1 tests/lua/test_units.lua
dofile("tests/lua/setup.lua")

local json = require "/lanmp/json.lua"
local Infra = require "/lanmp/infra.lua"
local Fleet = require "/lanmp/fleet.lua"
local TimeSync = require "/lanmp/timesync.lua"
local Exchange = require "/lanmp/exchange.lua"
local W = require "fake_world"
local EngineExec = require "/lanmp/engine_exec.lua"

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("  ok    " .. name)
  else
    failed = failed + 1
    print("  FEHLER " .. name .. ": " .. tostring(err))
  end
end

local function eq(a, b, msg)
  local sa, sb = json.encode(a), json.encode(b)
  if sa ~= sb then error((msg or "ungleich") .. "\n    erwartet: " .. sb .. "\n    erhalten: " .. sa, 2) end
end

local function truthy(v, msg) if not v then error(msg or "erwartet wahr", 2) end end

-- Hilfsfunktion: alle aufgeschobenen Callbacks einer Welt abarbeiten
local function flush(w) for _ = 1, 5 do w:step(0) end end

-- Zwei Welten mit identischem Anfangszustand, aber verschiedenen Entity-IDs
local function twoWorlds()
  local a = W.new({ nextId = 1 })
  local b = W.new({ nextId = 5001 })
  return a, b
end

print("JSON")
test("Rundreise verschachtelter Daten", function()
  local v = { a = 1, b = { 1, 2, 3 }, c = "äöü \"x\"\n", d = { e = true, f = false }, g = 1.25, h = -3 }
  eq(json.decode(json.encode(v)), v)
end)
test("Unicode-Escapes", function()
  eq(json.decode('"\\u00e4\\u20ac\\ud83d\\ude00"'), "ä€😀")
end)
test("leeres Array", function()
  eq(json.encode({ x = json.EMPTY_ARRAY }), "{\"x\":[]}")
end)
test("Fehlerhaftes JSON wird abgefangen", function()
  local v, err = json.tryDecode("{bad")
  truthy(v == nil and err)
end)

print("Infrastruktur")
test("Gleisbau wird erkannt und auf anderem Rechner nachgebaut", function()
  local a, b = twoWorlds()
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  local _, param = a:buildTrack({ x = 0, y = 0, z = 0 }, { x = 100, y = 0, z = 0 })
  local area = a:api().eventArea("trackBuilder", "builder.proposalApply", param)
  local op = ia:scanArea(area)
  truthy(op and #op.edgesAdd == 1, "eine neue Kante erwartet")
  local done
  b:api().applyBuild(op, function(ok) done = ok end)
  flush(b)
  truthy(done)
  ib:scanArea(Infra.opArea(op), true)
  eq(b:summary().edges, a:summary().edges)
  -- kein Echo: erneutes Einlesen bei B ergibt keine Änderung
  truthy(ib:scanArea(Infra.opArea(op)) == nil, "B darf die Fremd-Kante nicht erneut senden")
end)

test("Einmündung in eine Stadtstraße: die geteilte Stadtstraße geht mit", function()
  local a, b = twoWorlds()
  for _, w in ipairs({ a, b }) do
    local id = w:addEdge({ x = 0, y = 0, z = 0 }, { x = 200, y = 0, z = 0 }, "STREET", { template = "town.lua" })
    w.edges[id].owned = false
  end
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  -- der Spieler baut bei A eine Straße, die die Stadtstraße bei x=100 teilt
  for id, e in pairs(a.edges) do if e.owned == false then a.edges[id] = nil end end
  for _, seg in ipairs({ { 0, 100 }, { 100, 200 } }) do
    local id = a:addEdge({ x = seg[1], y = 0, z = 0 }, { x = seg[2], y = 0, z = 0 }, "STREET", { template = "town.lua" })
    a.edges[id].owned = false
  end
  a:addEdge({ x = 100, y = 0, z = 0 }, { x = 100, y = 100, z = 0 }, "STREET", { template = "town.lua" })
  local area = { x = 100, y = 50, r = 300 }
  local op = ia:scanArea(area, false, true)
  truthy(op and #op.edgesAdd == 3 and #op.edgesRemove == 1,
    "erwartet: 3 neue Kanten (1 eigene, 2 Stadt), 1 entfernte Stadtkante; ist: " ..
    (op and (#op.edgesAdd .. "/" .. #op.edgesRemove) or "nil"))
  local town = 0
  for _, e in ipairs(op.edgesAdd) do if e.town then town = town + 1 end end
  truthy(town == 2, "zwei Stadtkanten als town markiert")
  b:api().applyBuild(op, function() end); flush(b)
  ib:scanArea(Infra.opArea(op), true)
  eq(b:summary().edges, a:summary().edges)
  local unowned = 0
  for _, e in pairs(b.edges) do if e.owned == false then unowned = unowned + 1 end end
  truthy(unowned == 2, "Stadtstraße bleibt beim Mitspieler ohne Besitzer")
  truthy(ib:scanArea(area, false, true) == nil, "kein Echo beim Mitspieler")
end)

test("langer Abriss über den eingelesenen Bereich hinaus geht ganz mit (0.5.27)", function()
  local a, b = twoWorlds()
  local ids = {}
  for _, w in ipairs({ a, b }) do
    for i = 0, 5 do
      local id = w:addEdge({ x = i * 400, y = 0, z = 0 }, { x = (i + 1) * 400, y = 0, z = 0 }, "TRACK")
      if w == a then ids[#ids + 1] = id end
    end
  end
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  -- bei A die ganze Strecke abreißen; eingelesen wird nur ein Kreis am Anfang
  for _, id in ipairs(ids) do a:removeEdge(id) end
  local op = ia:scanArea({ x = 200, y = 0, r = 300 }, false, "auto")
  truthy(op and #op.edgesRemove == 6, "alle 6 Kanten entfernt erwartet, ist: " .. (op and #op.edgesRemove or "nil"))
  b:api().applyBuild(op, function() end); flush(b)
  ib:scanArea(Infra.opArea(op), true)
  eq(b:summary().edges, a:summary().edges)
  truthy(ib:scanArea({ x = 1200, y = 0, r = 2000 }) == nil, "kein Echo beim Mitspieler")
end)

test("Ausbau einer Stadtstraße am Mauszeiger geht mit (0.5.29)", function()
  local a, b = twoWorlds()
  local ids = {}
  for _, w in ipairs({ a, b }) do
    local id = w:addEdge({ x = 0, y = 0, z = 0 }, { x = 100, y = 0, z = 0 }, "STREET", { template = "town.lua", streetType = "small" })
    w.edges[id].owned = false
    ids[w] = id
  end
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  a.edges[ids[a]].data = { template = "town.lua", streetType = "large" }
  -- ohne Mauszeiger in der Nähe: Stadtwachstum, wird nicht gesendet
  truthy(ia:scanArea({ x = 50, y = 0, r = 300 }, false, "auto") == nil, "ohne Zeiger nichts senden")
  ia:fullScan()
  a.edges[ids[a]].data = { template = "town.lua", streetType = "xlarge" }
  ia:noteCursor({ x = 40, y = 5 }, 100)
  local op = ia:scanArea({ x = 50, y = 0, r = 300 }, false, "auto")
  truthy(op and #op.edgesAdd == 1 and #op.edgesRemove == 1,
    "Ausbau erwartet: 1 neu, 1 entfernt; ist: " .. (op and (#op.edgesAdd .. "/" .. #op.edgesRemove) or "nil"))
  b:api().applyBuild(op, function() end); flush(b)
  eq(b.edges[next(b.edges)].data.streetType, "xlarge")
end)

test("wiederverwendete Kanten-ID: entfernte Kante wird trotzdem gesendet (0.5.29)", function()
  local a = twoWorlds()
  local old = a:addEdge({ x = 0, y = 0, z = 0 }, { x = 100, y = 0, z = 0 }, "TRACK")
  local ia = Infra.new(a:api()); ia:fullScan()
  a:removeEdge(old)
  -- das Spiel vergibt die ID sofort neu, für eine Kante an anderer Stelle
  local n0, n1 = a:nodeAt({ x = 0, y = 50, z = 0 }), a:nodeAt({ x = 100, y = 50, z = 0 })
  a.edges[old] = { n0 = n0, n1 = n1, t0 = { x = 100, y = 0, z = 0 }, t1 = { x = 100, y = 0, z = 0 },
    kind = "TRACK", data = { trackType = "standard.lua", catenary = false }, owned = true }
  local op = ia:scanArea({ x = 50, y = 0, r = 30 }, false, "auto")
  truthy(op and #op.edgesRemove == 1, "alte Kante als entfernt erwartet")
end)

test("Stadtwachstum ohne eigene Bauaktion wird nicht gesendet", function()
  local a = twoWorlds()
  local ia = Infra.new(a:api()); ia:fullScan()
  local id = a:addEdge({ x = 0, y = 500, z = 0 }, { x = 100, y = 500, z = 0 }, "STREET", { template = "town.lua" })
  a.edges[id].owned = false
  truthy(ia:scanArea({ x = 50, y = 500, r = 300 }, false) == nil, "Sicherheits-Scan sendet Stadtstraßen nicht")
end)

test("Anschluss an bestehenden Knoten (Snapping) und Abriss", function()
  local a, b = twoWorlds()
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  local e1 = a:buildTrack({ x = 0, y = 0 }, { x = 100, y = 0 })
  b:buildTrack({ x = 0, y = 0 }, { x = 100, y = 0 })
  ia:fullScan(); ib:fullScan()
  local _, p2 = a:buildTrack({ x = 100, y = 0 }, { x = 200, y = 50 })
  local op = ia:scanArea(a:api().eventArea("", "", p2))
  b:api().applyBuild(op, function() end); flush(b)
  eq(b:summary().edges, a:summary().edges)
  local nodeCount = 0
  for _ in pairs(b.nodes) do nodeCount = nodeCount + 1 end
  truthy(nodeCount == 3, "gemeinsamer Knoten erwartet, gefunden: " .. nodeCount)
  -- Abriss
  a:removeEdge(e1)
  local op2 = ia:scanArea({ x = 50, y = 0, r = 200 })
  truthy(op2 and #op2.edgesRemove == 1 and #op2.edgesAdd == 0, "Abriss erwartet")
  b:api().applyBuild(op2, function() end); flush(b)
  eq(b:summary().edges, a:summary().edges)
end)

test("Bahnhof bauen und ausbauen (Update statt Abriss)", function()
  local a, b = twoWorlds()
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  local sid = a:buildConstruction("station/rail/modular_station.con", { x = 500, y = 500 }, 100000, { length = 2 })
  local op = ia:scanArea({ x = 500, y = 500, r = 100 })
  truthy(op and #op.consAdd == 1)
  b:api().applyBuild(op, function() end); flush(b)
  ib:scanArea(Infra.opArea(op), true)
  a.cons[sid].params = { length = 4 }
  local op2 = ia:scanArea({ x = 500, y = 500, r = 100 })
  truthy(op2 and #op2.consUpdate == 1 and #op2.consRemove == 0, "Update erwartet")
  b:api().applyBuild(op2, function() end); flush(b)
  for _, c in pairs(b.cons) do eq(c.params, { length = 4 }) end
end)

test("Fremde (Stadt-)Straßen werden ignoriert", function()
  local a = W.new()
  local ia = Infra.new(a:api()); ia:fullScan()
  local id = a:addEdge({ x = 0, y = 0 }, { x = 50, y = 0 }, "STREET", { streetType = "town.lua" })
  a.edges[id].owned = false
  truthy(ia:scanArea({ x = 0, y = 0, r = 500 }) == nil)
end)

test("Signale und Wegpunkte werden übertragen (auch bei umgekehrter Kantenrichtung)", function()
  local a, b = twoWorlds()
  local ea = a:buildTrack({ x = 0, y = 0 }, { x = 400, y = 0 })
  b:buildTrack({ x = 400, y = 0 }, { x = 0, y = 0 })       -- andersherum gebaut
  local ia, ib = Infra.new(a:api()), Infra.new(b:api())
  ia:fullScan(); ib:fullScan()
  a:placeObject(ea, 0.25, "railroad/signal_new_block.mdl", true, "SIGNAL")
  a:placeObject(ea, 0.75, "railroad/signal_path_new.mdl", false, "SIGNAL", true)
  a:placeObject(ea, 0.5, "railroad/waypoint.mdl", true, "WAYPOINT")
  local op = ia:scanArea({ x = 200, y = 0, r = 300 })
  truthy(op and #op.objectsAdd == 3 and #op.edgesAdd == 0, "drei Objekte, keine Kante erwartet")
  b:api().applyBuild(op, function() end); flush(b)
  ib:scanArea(Infra.opArea(op), true)
  eq(b:summary().objects, a:summary().objects)
  truthy(ib:scanArea({ x = 200, y = 0, r = 300 }) == nil, "kein Echo")
  -- ein Signal entfernen
  table.remove(a.edges[ea].objects, 1)
  local op2 = ia:scanArea({ x = 200, y = 0, r = 300 })
  truthy(op2 and #op2.objectsRemove == 1, "Entfernen erwartet")
  b:api().applyBuild(op2, function() end); flush(b)
  eq(b:summary().objects, a:summary().objects)
end)

test("Ausbau mit Oberleitung behält die Signale", function()
  local a, b = twoWorlds()
  local ea = a:buildTrack({ x = 0, y = 0 }, { x = 400, y = 0 })
  local eb = b:buildTrack({ x = 0, y = 0 }, { x = 400, y = 0 })
  a:placeObject(ea, 0.5, "railroad/signal_new_block.mdl", true)
  b:placeObject(eb, 0.5, "railroad/signal_new_block.mdl", true)
  local ia = Infra.new(a:api()); ia:fullScan()
  local _, param = a:upgradeEdge(ea, { catenary = true })
  local op = ia:scanArea(a:api().eventArea("", "", param))
  truthy(op and #op.edgesRemove == 1 and #op.edgesAdd == 1 and #op.objectsAdd == 1, "Ersetzen inkl. Signal")
  b:api().applyBuild(op, function() end); flush(b)
  eq(b:summary().edges, { "TRACK:0,0-400,0+Oberleitung" })
  eq(b:summary().objects, a:summary().objects)
end)

test("Assets (Deko-Konstruktionen) werden übertragen", function()
  local a, b = twoWorlds()
  local ia = Infra.new(a:api()); ia:fullScan()
  a:buildConstruction("asset/tree_group_large.con", { x = 70, y = 90 }, 500, { density = 3 })
  local op = ia:scanArea({ x = 70, y = 90, r = 100 })
  b:api().applyBuild(op, function() end); flush(b)
  eq(b:summary().cons, a:summary().cons)
end)

print("Fuhrpark und Linien")
local function setupNetwork(w)
  local s1 = w:buildConstruction("station/rail/station.con", { x = 0, y = 0 })
  local s2 = w:buildConstruction("station/rail/station.con", { x = 1000, y = 0 })
  local d = w:buildConstruction("depot/train_depot.con", { x = 50, y = 50 })
  return s1, s2, d
end

test("Linie + Fahrzeug werden übertragen", function()
  local a, b = twoWorlds()
  local s1, s2, d = setupNetwork(a); setupNetwork(b)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p2"); fa:baseline()
  local fb = Fleet.new(b:api(), nil, {}); fb:setPlayer("p1"); fb:baseline()
  local line = a:createLineLocal("RE 1", { s1, s2 })
  local v = a:buyVehicleLocal(d, { { model = "br218.mdl", reversed = false } })
  a.vehicles[v].line = line
  local ops = fa:scan()
  eq({ ops[1].op, ops[2].op }, { "line.add", "vehicle.add" })
  truthy(ops[1].nid:match("^p2:"), "NID trägt das Präfix des Anlegenden (eindeutig je Rechner)")
  eq(ops[2].lineNid, ops[1].nid)
  for _, op in ipairs(ops) do
    local res
    fb:apply(op, function(ok, err) res = { ok, err } end)
    flush(b)
    truthy(res and res[1], "Anwenden fehlgeschlagen: " .. tostring(res and res[2]))
  end
  eq(b:summary().vehicles, a:summary().vehicles)
  eq(b:summary().lines, a:summary().lines)
  eq(fb:count(), 1)
  eq(#fb:scan(), 0, "kein Echo erwartet")
end)

test("Fremde Linie/Fahrzeug ohne Zuordnung: später auftauchend kein Echo (0.5.17: endlos neue Linien)", function()
  local a, b = twoWorlds()
  local s1, s2, d = setupNetwork(a)
  local b1, b2 = setupNetwork(b)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p1"); fa:baseline()
  local apiB = b:api()
  -- wie 0.5.17 im Simulationsschritt: angelegt, aber ohne Rückmeldung der ID
  local blind = setmetatable({
    createLine = function(rec, cb) apiB.createLine(rec, function(ok) cb(ok, nil) end) end,
    buyVehicle = function(rec, cb) apiB.buyVehicle(rec, function(ok) cb(ok, nil) end) end,
  }, { __index = apiB })
  local fb = Fleet.new(blind, nil, {}); fb:setPlayer("p2"); fb:baseline()
  local line = a:createLineLocal("RE 1", { s1, s2 })
  a:buyVehicleLocal(d, { { model = "br218.mdl", reversed = false } })
  local ops = fa:scan()
  eq(#ops, 2)
  for _, op in ipairs(ops) do
    fb:apply(json.decode(json.encode(op)), function() end)
    flush(b)
  end
  eq(b:summary().lines, a:summary().lines, "Linie ist beim Mitspieler angelegt")
  eq(#fb:scan(), 0, "kein Echo: die neuen Objekte gehören zu den NIDs des Absenders")
  truthy(fb:localId("l", ops[1].nid) and fb:localId("v", ops[2].nid), "NIDs zugeordnet")
  -- eine wirklich eigene Linie geht weiterhin raus
  b:createLineLocal("Eigene", { b2, b1 })
  local mine = fb:scan()
  eq(#mine, 1)
  eq(mine[1].op, "line.add")
  truthy(mine[1].nid:match("^p2:"))
  local _ = line
end)

test("Gemeinsames Unternehmen: jeder darf alle Fahrzeuge und Linien ändern", function()
  -- beide Rechner starten vom selben Spielstand (gleiche IDs im Bestand)
  local a, b = W.new({ nextId = 1 }), W.new({ nextId = 1 })
  local function stock(w)
    local s1, s2, d = setupNetwork(w)
    local l1 = w:createLineLocal("L1", { s1, s2 })
    local l2 = w:createLineLocal("L2", { s2, s1 })
    local v = w:buyVehicleLocal(d, { { model = "bus.mdl" } })
    w.vehicles[v].line = l1
    return l1, l2, v
  end
  local _, l2, v = stock(a)
  stock(b)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p2"); fa:baseline()
  local fb = Fleet.new(b:api(), nil, {}); fb:setPlayer("p1"); fb:baseline()
  -- Mitspieler p2 stellt das Fahrzeug des Gastgebers um und benennt es um
  a.vehicles[v].line = l2
  a.vehicles[v].name = "Schulbus"
  local ops = fa:scan()
  eq({ ops[1].op, ops[2].op }, { "vehicle.setLine", "vehicle.rename" })
  flush(a)
  truthy(a.vehicles[v].line == l2, "Änderung bleibt bestehen (kein Rücksetzen)")
  for _, op in ipairs(ops) do fb:apply(op, function() end); flush(b) end
  eq(b:summary().vehicles, a:summary().vehicles)
  eq(#fb:scan(), 0, "kein Echo")
end)

test("NID-Zuordnung bleibt über den Spielstand erhalten", function()
  local a = W.new()
  local store = {}
  local f = Fleet.new(a:api(), nil, store); f:setPlayer("p2"); f:baseline()
  local _, _, d = setupNetwork(a)
  a:buyVehicleLocal(d, { { model = "x" } })
  local ops = f:scan()
  local copy = json.decode(json.encode(store))
  local f2 = Fleet.new(a:api(), nil, copy); f2:setPlayer("p2"); f2:baseline()
  -- JSON macht Zahlenschlüssel zu Strings: Zuordnung muss trotzdem greifen
  truthy(f2:localId("v", ops[1].nid), "Zuordnung nach Laden fehlt")
end)

test("Neue NIDs kollidieren nicht mit vergebenen (Zähler nach Laden der Gastgeber-Karte)", function()
  local a = W.new()
  local _, _, d = setupNetwork(a)
  -- Spielstand des Gastgebers kennt das Fahrzeug p2:v1 des Mitspielers, aber nicht dessen Zähler
  local v1 = a:buyVehicleLocal(d, { { model = "x" } })
  local store = { map = { v = { ["p2:v1"] = v1 }, l = {} }, counter = {} }
  local f = Fleet.new(a:api(), nil, store); f:setPlayer("p2"); f:baseline()
  a:buyVehicleLocal(d, { { model = "y" } })
  local ops = f:scan()
  eq(#ops, 1)
  eq(ops[1].nid, "p2:v2")
end)

test("Umrüstung eines Fahrzeugs wird übertragen", function()
  local a, b = twoWorlds()
  local _, _, d = setupNetwork(a); setupNetwork(b)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p2"); fa:baseline()
  local fb = Fleet.new(b:api(), nil, {}); fb:setPlayer("p1"); fb:baseline()
  local v = a:buyVehicleLocal(d, { { model = "old.mdl" } })
  for _, op in ipairs(fa:scan()) do fb:apply(op, function() end); flush(b) end
  a.vehicles[v].config = { models = { { model = "new.mdl" }, { model = "wagon.mdl" } } }
  local ops = fa:scan()
  eq(ops[1].op, "vehicle.config")
  fb:apply(ops[1], function() end); flush(b)
  eq(b:summary().vehicles, a:summary().vehicles)
  eq(#fb:scan(), 0)
end)

print("Zeit-Synchronisation")
test("voraus -> Pause, zurück -> schneller, sonst Gastgeber-Tempo", function()
  local t = TimeSync.new()
  t:onHostTime({ gt = 100, speed = 2 }, 0)
  eq(t:desiredSpeed(105, 2, 0), 0)
  eq(t:desiredSpeed(95, 2, 0), 4)
  eq(t:desiredSpeed(100.2, 4, 0), 2)
  t:onHostTime({ gt = 102, speed = 2 }, 1)  -- Rate 2 Spiel-s pro s
  eq(t:desiredSpeed(103, 2, 1.5), nil, "hochgerechnet synchron")
end)

test("Lockstep: Gastgeber wartet auf den Langsamsten", function()
  local p = TimeSync.Pacer.new({ maxLag = 1.5 })
  eq(p:update(10, 2, 0, {}, {}), nil)                 -- Spieler-Tempo 2 übernommen
  p:onAck("p2", 9.5, 0)
  eq(p:update(10, 2, 0.1, { "p2" }, { p2 = "Ben" }), nil)
  eq(p:update(11.2, 2, 0.15, { "p2" }, { p2 = "Ben" }), nil, "1,7 s Rückstand bei Tempo 2: noch kein Warten")
  eq(p:update(13.2, 2, 0.2, { "p2" }, { p2 = "Ben" }), 0, "muss warten")
  eq(p.waitingFor, "Ben")
  p:onAck("p2", 12.9, 0.3)
  eq(p:update(13.2, 0, 0.4, { "p2" }, { p2 = "Ben" }), 2, "weiter mit Tempo 2")
  -- Gastgeber stellt selbst auf 4
  eq(p:update(13.3, 4, 0.5, { "p2" }, {}), nil)
  eq(p.userSpeed, 4)
  -- Spieler ohne Meldung seit langem wird nicht abgewartet
  eq(p:update(30, 4, 20, { "p2" }, {}), nil)
end)

test("Lockstep: wartet der Gastgeber, holt der Mitspieler auf (keine Verklemmung)", function()
  local host = TimeSync.Pacer.new({ maxLag = 1.5 })
  local client = TimeSync.new()
  local hostT, clientT, hostSpeed, clientSpeed = 50, 47, 1, 1
  host:update(hostT, hostSpeed, 0, {}, {})
  host:onAck("p2", clientT, 0)
  local s = host:update(hostT, hostSpeed, 0.1, { "p2" }, { p2 = "Ben" })
  eq(s, 0, "Gastgeber wartet auf Ben"); hostSpeed = 0
  -- Echtzeit läuft weiter: der Mitspieler muss aufholen, nicht anhalten
  local now = 0.1
  for _ = 1, 100 do
    now = now + 0.1
    client:onHostTime({ gt = hostT, speed = host.effective, waiting = host.waitingFor }, now)
    clientSpeed = client:desiredSpeed(clientT, clientSpeed, now) or clientSpeed
    clientT = clientT + 0.1 * clientSpeed
    host:onAck("p2", clientT, now)
    hostSpeed = host:update(hostT, hostSpeed, now, { "p2" }, { p2 = "Ben" }) or hostSpeed
    hostT = hostT + 0.1 * hostSpeed
  end
  assert(hostSpeed == 1, "Gastgeber läuft wieder (Tempo " .. tostring(hostSpeed) .. ")")
  assert(hostT > 55 and math.abs(hostT - clientT) < 1.5, "beide laufen gemeinsam weiter: " .. hostT .. " / " .. clientT)
end)

test("Mitspieler: eigener Tempo-Wunsch wird erkannt", function()
  local t = TimeSync.new()
  t:onHostTime({ gt = 10, speed = 1 }, 0)
  eq(t:desiredSpeed(10, 1, 0), nil)
  eq(t:userRequest(1), nil)
  eq(t:userRequest(4), 4, "Spieler hat auf 4 gestellt")
end)

print("Austausch")
-- Speicher-Backend wie app.saveUserdata/loadUserdata/removeUserdata
local function memBackend()
  local files = {}
  return {
    files = files,
    save = function(name, t) files[name] = json.decode(json.encode(t)) end,
    load = function(name) return files[name] end,
    remove = function(name) files[name] = nil end,
  }
end

test("Status mit Prüfsumme: Mischstand beim Lesen behält den alten Status (0.5.30)", function()
  local b = memBackend()
  local ex = Exchange.new(b, "abc")
  eq(Exchange.adler32("Wikipedia"), 300286872)     -- Wert von zlib.adler32
  local j1 = '{"epoch":"e1","role":"host","playerId":"p1","inSeq":0}   '
  b.files.status = { ck = Exchange.adler32(j1), json = j1 }
  eq(ex:refreshStatus(0), true)
  local j2 = '{"epoch":"e1","role":"host","playerId":"p1","inSeq":7}   '
  b.files.status = { ck = Exchange.adler32(j1), json = j2 }   -- Mischstand
  ex:refreshStatus(1)
  eq(ex.status.inSeq, 0)
  eq(ex.statusTorn, 1)
  b.files.status = { ck = Exchange.adler32(j2), json = j2 }
  ex:refreshStatus(2)
  eq(ex.status.inSeq, 7)
end)

test("Nachrichten der Bridge werden in Reihenfolge gelesen und gelöscht", function()
  local b = memBackend()
  local ex = Exchange.new(b, "abc")
  b.files.status = { json = '{"epoch":"e1","role":"host","playerId":"p1","inSeq":0}' }
  eq(ex:refreshStatus(0), true)
  b.files.in_e1_1 = { json = '[{"t":"a"}]' }
  b.files.status = { json = '{"epoch":"e1","inSeq":2}' }
  ex:refreshStatus(1)
  local m = ex:receive()                 -- in_e1_2 fehlt noch: nur die erste
  eq(#m, 1); eq(m[1].t, "a"); eq(b.files.in_e1_1, nil)
  b.files.in_e1_2 = { json = '[{"t":"b"},{"t":"c"}]' }
  m = ex:receive()
  eq(#m, 2); eq(m[2].t, "c")
end)

test("Status kurz nicht lesbar (Bridge ersetzt die Datei): der alte gilt weiter", function()
  local b = memBackend()
  local ex = Exchange.new(b, "abc")
  ex.statusInterval = 0
  b.files.status = { json = '{"epoch":"e1","inSeq":0,"stepMode":true}' }
  ex:refreshStatus(0)
  b.files.status = nil                      -- gerade ersetzt: nichts da
  ex:refreshStatus(1)
  truthy(ex.status and ex.status.stepMode, "Status nach einem Fehlversuch weg")
  b.files.status = { json = '{"epoch":"e1","inSe' }   -- halb geschrieben
  ex:refreshStatus(2)
  truthy(ex.status and ex.status.stepMode, "Status nach halber Datei weg")
  eq(ex.statusMisses, 2)
  ex:refreshStatus(10)                      -- zu lange nichts: Bridge weg
  eq(ex.status, nil)
  b.files.status = { json = '{"epoch":"e1","inSeq":0,"stepMode":false}' }
  ex:refreshStatus(11)
  eq(ex.status.stepMode, false)
end)

test("Neustart der Mod: alte Nachrichten werden übersprungen", function()
  local b = memBackend()
  b.files.status = { json = '{"epoch":"e2","inSeq":3}' }
  b.files.in_e2_3 = { json = '[{"t":"alt"}]' }
  local ex = Exchange.new(b, "abc")
  ex:refreshStatus(0)
  eq(#ex:receive(), 0)
  eq(b.files.in_e2_3, nil)
  -- neue Epoche (Bridge neu gestartet): von vorn
  b.files.status = { json = '{"epoch":"e3","inSeq":1}' }
  b.files.in_e3_1 = { json = '[{"t":"neu"}]' }
  ex:refreshStatus(1)
  eq(ex:receive()[1].t, "neu")
end)

test("Ausgang: eine Datei pro Flush, ohne Bridge nur Weltänderungen behalten", function()
  local b = memBackend()
  local ex = Exchange.new(b, "abc")
  ex:send({ t = "presence" }); ex:send({ t = "op", lseq = 1 })
  eq(ex:flush(0), false)                  -- noch keine Bridge
  eq(#ex.outQueue, 1)
  b.files.status = { json = '{"epoch":"e1","inSeq":0}' }
  ex:refreshStatus(0)
  ex:send({ t = "ack" })
  eq(ex:flush(1), true)
  local out = json.decode(b.files.out_abc_1.json)
  eq(out[1].t, "op"); eq(out[2].t, "ack")
  ex:send({ t = "x" }); ex:flush(1.05)    -- zu früh: gepuffert
  eq(b.files.out_abc_2, nil)
  ex:flush(1.2)
  eq(json.decode(b.files.out_abc_2.json)[1].t, "x")
end)

print("Sitzung")
test("Eigene Änderung geht nicht verloren, wenn kurz danach eine Fremd-Aktion im selben Bereich ankommt", function()
  local Session = require "/lanmp/session.lua"
  -- Gastgeber-Welt a und Mitspieler-Welt b mit derselben Strecke
  local a, b = twoWorlds()
  local ea = a:buildTrack({ x = 0, y = 0 }, { x = 400, y = 0 })
  local eb = b:buildTrack({ x = 0, y = 0 }, { x = 400, y = 0 })
  local ib = Infra.new(b:api()); ib:fullScan()
  -- Mitspieler rüstet die Strecke mit Oberleitung aus
  local _, upParam = b:upgradeEdge(eb, { catenary = true })
  local foreignOp = ib:scanArea(b:api().eventArea("", "", upParam))
  truthy(foreignOp, "Fremd-Aktion erwartet")

  local backend = memBackend()
  backend.files.status = { json = '{"epoch":"e1","role":"host","playerId":"p1","inSeq":0,"players":[]}' }
  local s = Session.new({ api = a:api(), backend = backend, store = {}, config = {} })
  local sent = {}
  local origSend = s.sendOp
  s.sendOp = function(self, kind, data) sent[#sent + 1] = data; return origSend(self, kind, data) end
  local function run(untilT)
    while a.clockValue < untilT do a:step(0.05); s:tick(a.clockValue, 0) end
  end
  run(1.0)
  truthy(s.started and s:isActive(), "Sitzung aktiv")

  -- Gastgeber setzt ein Signal ...
  s:onGuiEvent("trackBuilder", "builder.proposalApply",
    a:placeObject(ea, 0.5, "railroad/signal_new_block.mdl", true, "SIGNAL"), a.clockValue)
  -- ... und bevor es erfasst ist, kommt die Oberleitung des Mitspielers an
  s:handle({ t = "op", kind = "build", data = foreignOp, from = "p2", gseq = 1, gt = 0 }, a.clockValue)
  run(3.0)

  local objs = 0
  for _, op in ipairs(sent) do objs = objs + #(op.objectsAdd or {}) end
  truthy(objs == 1, "das eigene Signal muss gesendet werden (gesendet: " .. objs .. ")")
  eq(a:summary().edges, { "TRACK:0,0-400,0+Oberleitung" })
  eq(#a:summary().objects, 1, "Signal bleibt in der eigenen Welt")
  -- beim Mitspieler kommt das Signal nach seiner Oberleitung an: beide Welten gleich
  for _, op in ipairs(sent) do b:api().applyBuild(op, function() end); flush(b) end
  eq(b:summary().edges, a:summary().edges)
  eq(b:summary().objects, a:summary().objects)
end)

test("Geländeformung löst gebündelt einen Karten-Abgleich aus (Gastgeber und Mitspieler)", function()
  local Session = require "/lanmp/session.lua"
  for _, role in ipairs({ "host", "client" }) do
    local w = W.new()
    local backend = memBackend()
    local st = { epoch = "e1", role = role, playerId = role == "host" and "p1" or "p2", inSeq = 0, players = {},
      sessionToken = "tok" }
    backend.files.status = { json = json.encode(st) }
    local s = Session.new({ api = w:api(), backend = backend, store = { sessionToken = "tok" },
      config = { terrainSyncDelay = 2 } })
    local sent = {}
    local origSend = s.ex.send
    s.ex.send = function(ex, msg) sent[#sent + 1] = msg; return origSend(ex, msg) end
    local function run(untilT)
      while w.clockValue < untilT do w:step(0.05); s:tick(w.clockValue, 0) end
    end
    local function resyncs()
      local r = {}
      for _, m in ipairs(sent) do if m.t == "resync_request" then r[#r + 1] = m end end
      return r
    end
    run(1.0)
    truthy(s:isActive(), role .. ": aktiv")
    -- zwei Pinselstriche kurz hintereinander
    s:onGuiEvent("bulldozer", "builder.proposalApply", w:terraform({ x = 100, y = 100 }, 10, 2), w.clockValue)
    run(2.0)
    s:onGuiEvent("bulldozer", "builder.proposalApply", w:terraform({ x = 120, y = 100 }, 10, 2), w.clockValue)
    run(3.5)
    eq(#resyncs(), 0, role .. ": noch kein Abgleich während geformt wird")
    run(6.0)
    local r = resyncs()
    eq(#r, 1, role .. ": genau ein Abgleich")
    eq(r[1].reason, "Gelände")
    truthy(s.notice and s.notice:find(role == "host" and "verteilt" or "Gastgeber", 1, true), s.notice)
  end
end)

print("Determinismus-Test")
-- Sitzung mit Status (Rolle) über den Speicher-Austausch; ex.send wird mitgeschrieben
local function dettestSession(w, role, store)
  local Session = require "/lanmp/session.lua"
  local backend = memBackend()
  backend.files.status = { json = json.encode({ epoch = "e1", role = role,
    playerId = role == "host" and "p1" or "p2", inSeq = 0, players = {}, sessionToken = "tok" }) }
  local s = Session.new({ api = w:api(), backend = backend, store = store, config = {} })
  local sent = {}
  local origSend = s.ex.send
  s.ex.send = function(ex, msg) sent[#sent + 1] = msg; return origSend(ex, msg) end
  local function run(untilT)
    while w.clockValue < untilT do w:step(0.05); s:tick(w.clockValue, 0) end
  end
  local function of(t)
    local r = {}
    for _, m in ipairs(sent) do if m.t == t then r[#r + 1] = m end end
    return r
  end
  return s, run, of
end

test("bei stehendem Spiel kommt der aktuelle Mod-Zustand in den Spielstand", function()
  -- Befehle wirken erst im nächsten Simulationsschritt: ohne Schritt bliebe der
  -- gesicherte Zustand alt und schon enthaltene Aktionen würden nachgeholt.
  local dir = os.tmpname(); os.remove(dir); os.execute("mkdir -p " .. dir)
  local w = W.new({ saveDir = dir })
  local s, run, of = dettestSession(w, "host", { sessionToken = "tok" })
  run(1.0)
  w.speed = 0
  s.store.sync.gseq = 42
  s:handle({ t = "save_request", name = "lanmp_sync", token = "tok", stepMode = true }, w.clockValue)
  run(4.0)
  eq(#of("saved"), 1, "gespeichert")
  local w2 = W.load(dir .. "/lanmp_sync.sav", { saveDir = dir })
  eq(w2.persisted and w2.persisted.sync.gseq, 42, "aktueller Stand im Spielstand")
  eq(w2.persisted.stepMode, true)
  os.execute("rm -rf " .. dir)
end)

test("Auftrag steht im Spielstand, wer ihn lädt hält sofort an; Runden werden gemessen", function()
  local dir = os.tmpname(); os.remove(dir); os.execute("mkdir -p " .. dir)
  local w = W.new({ saveDir = dir })
  local depot = w:buildConstruction("depot/bus_depot.con", { x = 0, y = 0 })
  w:buyVehicleLocal(depot, { { model = "bus.mdl" } }, 1000)
  local s, run = dettestSession(w, "host", { sessionToken = "tok" })
  run(1.0)
  eq(w.speed, 1)
  s:handle({ t = "save_request", name = "lanmp_sync", token = "tok", dettest = { id = "d1", plan = { 2, 3 } } },
    w.clockValue)
  run(4.0)
  eq(w.speed, 0, "Gastgeber hält an, sobald der Test angekündigt ist")
  -- "Laden" des gespeicherten Spielstands: neue Welt, neue Sitzung
  local w2 = W.load(dir .. "/lanmp_sync.sav", { saveDir = dir })
  w2.speed = 1
  local s2, run2, of2 = dettestSession(w2, "host", w2.persisted)
  eq(w2.speed, 0, "nach dem Laden sofort angehalten")
  eq(w2.persisted.dettest.id, "d1")
  local gt0 = w2.gt
  run2(2.0)
  eq(w2.gt, gt0, "keine Spielzeit vergeht vor dem Startsignal")
  eq(#of2("dettest_result"), 0)
  s2:handle({ t = "dettest_run", id = "d1", plan = { 2, 3 } }, w2.clockValue)
  run2(5.0)
  local res = of2("dettest_result")
  eq(#res, 3, "Start + 2 Runden")
  eq({ res[1].round, res[2].round, res[3].round }, { 0, 1, 2 })
  eq({ res[1].steps, res[2].steps, res[3].steps }, { 0, 2, 5 })
  eq(tonumber(res[3].fp.gt) - tonumber(res[1].fp.gt), 5 * W.STEP, "genau 5 Schritte gerechnet")
  eq(tonumber(res[3].fp.vehicles:match(":(%d+)")) - tonumber(res[1].fp.vehicles:match(":(%d+)")), 5,
    "Fahrzeug ist 5 Schritte gefahren")
  eq(w2.speed, 0, "zwischen den Runden bleibt das Spiel angehalten")
  truthy(s2:viewModel(w2.clockValue).dettest, "Oberfläche zeigt den laufenden Test")
  -- Ergebnis: normal weiterspielen, Auftrag verschwindet aus dem Spielstand
  s2:handle({ t = "dettest_done", id = "d1", ok = true, text = "BESTANDEN", rows = {} }, w2.clockValue)
  run2(7.0)
  eq(w2.speed, 1, "Spiel läuft wieder")
  eq(w2.persisted.dettest, nil, "Auftrag aus dem Spielstand entfernt")
  eq(s2:viewModel(w2.clockValue).dettestResult.text, "BESTANDEN")
  eq(#of2("speed_request"), 0, "Anhalten für den Test ist kein Tempo-Wunsch")
  os.execute("rm -rf " .. dir)
end)

test("Mitspieler: Debug-Befehl nicht verfügbar -> Fehler wird gemeldet, ohne Startsignal kein Stillstand", function()
  local w = W.new({ stepCmd = false })
  local s, run, of = dettestSession(w, "client", { sessionToken = "tok", dettest = { id = "d2", plan = { 10 } } })
  eq(w.speed, 0)
  run(1.0)
  s:handle({ t = "dettest_run", id = "d2", plan = { 10 } }, w.clockValue)
  run(2.0)
  local res = of("dettest_result")
  eq(#res, 2)
  eq(res[1].round, 0)
  truthy(res[2].err and res[2].err:find("Simulationsschritte", 1, true), tostring(res[2].err))
  eq(w.speed, 0, "bis zum Ergebnis des Gastgebers angehalten")
  -- verwaister Auftrag (z.B. Spielstand später von Hand geladen): nach Ablauf normal weiter
  local w3 = W.new()
  local s3, run3 = dettestSession(w3, "client", { sessionToken = "tok", dettest = { id = "alt" } })
  run3(1.0)
  eq(w3.speed, 0)
  s3.dettest.since = -1e9
  run3(2.0)
  eq(s3.dettest, nil, "verwaister Auftrag wird verworfen")
end)

-- Schritt-Lockstep ------------------------------------------------------------------
print("Schritt-Lockstep")

local function stepSession(w, role)
  local Session = require "/lanmp/session.lua"
  local backend = memBackend()
  backend.files.status = { json = json.encode({ epoch = "e1", role = role, stepMode = true,
    playerId = role == "host" and "p1" or "p2", inSeq = 0, players = {}, sessionToken = "tok" }) }
  local s = Session.new({ api = w:api(), backend = backend, store = { sessionToken = "tok" }, config = {} })
  local sent = {}
  local origSend = s.ex.send
  s.ex.send = function(ex, msg) sent[#sent + 1] = msg; return origSend(ex, msg) end
  local function run(untilT)
    while w.clockValue < untilT do w:step(0.05); s:tick(w.clockValue, 0) end
  end
  local function of(t)
    local r = {}
    for _, m in ipairs(sent) do if m.t == t then r[#r + 1] = m end end
    return r
  end
  return s, run, of
end

test("Schritt-Lockstep: Spiel steht, Runden rechnen genau die vorgegebenen Schritte", function()
  local w = W.new()
  local s, run, of = stepSession(w, "client")
  run(0.5)
  eq(w.speed, 0, "im Schritt-Lockstep steht das Spiel")
  truthy(s.stepOn)
  eq(s.ex.statusInterval, 0.02)
  local gt0 = w.gt
  s:handle({ t = "step_start", e = "E", speed = 1, steps = 2, checkEvery = 2 }, w.clockValue)
  run(1.0)
  eq(of("turn_done")[1].n, 0)
  eq(#of("step_check"), 1, "Prüfung an Grenze 0 (Startzustand)")
  s:handle({ t = "turn", e = "E", n = 1, steps = 3, speed = 1 }, w.clockValue)
  s:handle({ t = "turn", e = "alt", n = 2, steps = 9 }, w.clockValue)     -- andere Epoche: ignoriert
  run(1.5)
  eq(s.step.done, 1)
  truthy(math.abs(w.gt - gt0 - 3 * W.STEP) < 1e-9, "genau 3 Schritte: " .. tostring(w.gt - gt0))
  local d = of("turn_done")
  eq(d[#d].n, 1)
  eq(d[#d].total, 3)
  s:handle({ t = "turn", e = "E", n = 2, steps = 1 }, w.clockValue)
  run(2.0)
  eq(s.step.done, 2)
  eq(#of("step_check"), 2, "Prüfung an Grenze 2")
  truthy(of("step_check")[2].fp.persons ~= nil)
  eq(w.speed, 0)
end)

test("Schritt-Lockstep: Tempo-Taste wird zum Wunsch, Spiel bleibt angehalten", function()
  local w = W.new()
  local s, run, of = stepSession(w, "client")
  s:handle({ t = "step_start", e = "E", speed = 1, steps = 1 }, 0)
  run(0.5)
  w.speed = 4
  s:tick(w.clockValue, 0)
  eq(w.speed, 0)
  eq(of("speed_request")[1].speed, 4)
  w.speed = 4
  s:tick(w.clockValue, 0)
  eq(#of("speed_request"), 1, "nicht bei jedem Bild erneut")
  -- lief die Spielzeit trotzdem weiter, wird das bemerkt
  w.gt = w.gt + 0.1
  run(1.0)
  eq(s.stats.oob, 1)
end)

test("Schritt-Lockstep: fremde Aktion an ihrer Grenze, eigene mit Grenze und Halt-Signal", function()
  local w = W.new()
  local s, run, of = stepSession(w, "client")
  s:handle({ t = "step_start", e = "E", speed = 1, steps = 1 }, 0)
  run(0.3)
  -- fremde Aktion für Grenze 1: erst nach Runde 1 anwenden
  local other = W.new({ nextId = 5000 })
  local ex = Infra.new(other:api(), function() end)
  ex:fullScan()
  other:buildTrack({ x = 0, y = 0 }, { x = 500, y = 0 }, 1000)
  local op = ex:scanArea({ x = 250, y = 0, r = 400 }, false)
  s:handle({ t = "op", gseq = 1, from = "p1", kind = "build", data = op, at = 1, e = "E" }, w.clockValue)
  run(0.8)
  eq(next(w.edges), nil, "Grenze 1 noch nicht erreicht")
  s:handle({ t = "turn", e = "E", n = 1, steps = 1 }, w.clockValue)
  run(1.3)
  truthy(next(w.edges) ~= nil, "nach Runde 1 angewendet")
  eq(of("applyResult")[1].ok, true)
  -- eigener Bau an Grenze 1: sofort Halt, dann Aktion mit bnd = 1, dann Freigabe
  local _, param = w:buildTrack({ x = 500, y = 0 }, { x = 900, y = 0 }, 1000)
  s:onGuiEvent("trackBuilder", "builder.proposalApply", param, w.clockValue)
  eq(of("step_hold")[1].bnd, 1)
  s:handle({ t = "turn", e = "E", n = 2, steps = 1 }, w.clockValue)
  s:tick(w.clockValue, 0)
  eq(s.step.done, 1, "nicht weiterrechnen, solange der eigene Bau nicht erfasst ist")
  run(2.0)
  local mine = of("op")
  eq(#mine, 1)
  eq(mine[1].bnd, 1)
  eq(mine[1].e, "E")
  eq(#of("step_release"), 1)
  eq(s.step.done, 2)
end)

test("Schritt-Lockstep: Abgleich pausiert die Runden, Aktionen alter Epochen verfallen", function()
  local w = W.new()
  local s, run = stepSession(w, "client")
  s:handle({ t = "step_start", e = "E1", speed = 1, steps = 1 }, 0)
  s:handle({ t = "step_pause", reason = "Desync" }, 0)
  eq(s.step, nil)
  s.applyQueue = { { t = "op", e = "E1", kind = "build", data = {} }, { t = "op", e = "E2", at = 0, kind = "fleet", data = {} } }
  s:handle({ t = "step_start", e = "E2", speed = 2, steps = 1 }, 0)
  eq(#s.applyQueue, 1)
  eq(s.applyQueue[1].e, "E2")
  eq(s.stepSpeed, 2)
  -- Schritt-Lockstep aus: Gastgeber-Tempo wieder frei
  local wh = W.new()
  local h, runh = stepSession(wh, "host")
  runh(0.3)
  eq(wh.speed, 0)
  h.stepSpeed = 2
  h.ex.backend.files.status = { json = json.encode({ epoch = "e1", role = "host", stepMode = false,
    playerId = "p1", inSeq = 0, players = {} }) }
  runh(1.0)
  eq(h.stepOn, false)
  eq(wh.speed, 2)
end)

test("Schritt-Lockstep: Bauen im Abgleich wird als verloren gemeldet", function()
  local w = W.new()
  local s, run = stepSession(w, "client")
  run(0.5)
  s.started = true
  s:handle({ t = "step_start", e = "E1", speed = 1, steps = 1 }, w.clockValue)
  s:onGuiEvent("trackBuilder", "builder.proposalApply", nil, w.clockValue)
  eq(s.stats.lostBuilds, nil, "in den Runden geht nichts verloren")
  s:handle({ t = "step_pause", reason = "Desync" }, w.clockValue)
  s:onGuiEvent("trackBuilder", "builder.proposalApply", nil, w.clockValue)
  s:onGuiEvent("trackBuilder", "builder.proposalApply", nil, w.clockValue)
  eq(s.stats.lostBuilds, 2)
  truthy(s.notice and s.notice:find("verloren"), "Hinweis: " .. tostring(s.notice))
  s:handle({ t = "step_start", e = "E2", speed = 1, steps = 1 }, w.clockValue)
  s:onGuiEvent("trackBuilder", "builder.proposalApply", nil, w.clockValue)
  eq(s.stats.lostBuilds, 2, "nach dem Laden zählt wieder alles")
end)

test("Schritt-Lockstep: Mod meldet, worauf sie wartet, und unbekannte Runden", function()
  local w = W.new()
  local s, run = stepSession(w, "client")
  local sent = {}
  local orig = s.ex.send
  s.ex.send = function(ex, m) sent[#sent + 1] = m; return orig(ex, m) end
  run(0.5)
  s:handle({ t = "turn", e = "FREMD", n = 19, steps = 1 }, w.clockValue)
  s:handle({ t = "turn", e = "FREMD", n = 20, steps = 1 }, w.clockValue)
  local unk = {}
  for _, m in ipairs(sent) do if m.t == "step_unknown" then unk[#unk + 1] = m end end
  eq(#unk, 1, "einmal je Epoche")
  eq(unk[1].e, "FREMD")
  s:handle({ t = "step_start", e = "E1", speed = 1, steps = 1 }, w.clockValue)
  local t0 = w.clockValue
  run(t0 + 6)
  local waits = {}
  for _, m in ipairs(sent) do if m.t == "step_wait" then waits[#waits + 1] = m end end
  eq(#waits, 1, "nach 5 s ohne Runde gemeldet")
  truthy(waits[1].what:find("nicht angekommen"), waits[1].what)
  local again = 0
  for _, m in ipairs(sent) do if m.t == "turn_done" and m.again then again = again + 1 end end
  truthy(again >= 2, "Runde fertig wird wiederholt (" .. again .. ")")
  -- Pause: keine Runden mit Absicht, keine Meldung
  s:handle({ t = "step_speed", speed = 0, by = "x" }, w.clockValue)
  local before = #waits
  run(w.clockValue + 12)
  local n = 0
  for _, m in ipairs(sent) do if m.t == "step_wait" then n = n + 1 end end
  eq(n, before, "in der Pause still")
end)

test("Speichern wartet auf eine gerade laufende Fremd-Aktion", function()
  local dir = os.tmpname(); os.remove(dir); os.execute("mkdir -p " .. dir)
  local w = W.new({ saveDir = dir })
  local s, run, of = dettestSession(w, "host", { sessionToken = "tok" })
  run(1.0)
  s.current = { startedAt = w.clockValue, msg = { kind = "build" } }
  s:handle({ t = "save_request", name = "lanmp_sync", token = "tok" }, w.clockValue)
  run(4.0)
  eq(#of("saved"), 0, "wartet auf die Rückmeldung der Aktion")
  s.current = nil
  run(7.0)
  eq(#of("saved"), 1, "danach gespeichert")
  os.execute("rm -rf " .. dir)
end)

print("Gleichlauf-Hilfen der Simulation")
local Det = require "/lanmp/determinism.lua"

test("Zufall hängt nur von Spielzeit, Stelle und Anzahl ab", function()
  local t = 1000
  local site = 1
  local function getinfo() return { source = "@C:/Spiel/res/town.lua", currentline = site } end
  local function seq(rnd)
    local r = {}
    t, site = 1000, 1
    r[#r + 1] = rnd(); r[#r + 1] = rnd(); site = 2; r[#r + 1] = rnd(10)
    t = 1200; site = 1; r[#r + 1] = rnd(5, 7)
    return r
  end
  local a = Det.makeRandom({ gameTime = function() return t end, getinfo = getinfo })
  local b = Det.makeRandom({ gameTime = function() return t end, getinfo = getinfo })
  local ra = seq(a)
  -- anderer PC: vorher wurde an einer anderen Stelle gezogen, das ändert nichts
  site = 99; b(); b()
  local rb = seq(b)
  eq(ra, rb, "gleiche Zahlen auf beiden PCs")
  truthy(ra[1] ~= ra[2], "zweiter Zug derselben Stelle ist anders")
  truthy(ra[1] >= 0 and ra[1] < 1)
  truthy(ra[3] >= 1 and ra[3] <= 10 and ra[3] == math.floor(ra[3]))
  truthy(ra[4] >= 5 and ra[4] <= 7)
  -- andere Ordner (anderer PC) ergeben dieselbe Stelle
  local c = Det.makeRandom({ gameTime = function() return t end,
    getinfo = function() return { source = "@/home/x/mods/town.lua", currentline = site } end })
  eq(seq(c), ra, "nur der Dateiname zählt")
end)

test("randomseed startet eine eigene Folge je Datei", function()
  local t = 5
  local function getinfo() return { source = "@con.lua", currentline = 3 } end
  local r1, s1 = Det.makeRandom({ gameTime = function() return t end, getinfo = getinfo })
  local r2, s2 = Det.makeRandom({ gameTime = function() return t end, getinfo = getinfo })
  s1(42); local a = { r1(100), r1(100) }
  r2(); r2(); s2(42); local b = { r2(100), r2(100) }
  eq(a, b, "nach demselben Seed dieselbe Folge")
  s2(43)
  truthy(r2(1000000) ~= nil)
end)

test("sortiertes pairs: Text-Schlüssel unabhängig von der Einfügereihenfolge", function()
  local sp = Det.makeSortedPairs(pairs, next)
  local a, b = {}, {}
  local keys = { "zeta", "alpha", "mitte", "beta", 3, 1, true }
  for i = 1, #keys do a[keys[i]] = i end
  for i = #keys, 1, -1 do b[keys[i]] = i end
  local function order(t)
    local r = {}
    for k in sp(t) do r[#r + 1] = tostring(k) end
    return r
  end
  eq(order(a), { "1", "3", "alpha", "beta", "mitte", "zeta", "true" })
  eq(order(a), order(b))
  -- reine Zahlentabellen: alle Einträge, ohne Sortieren
  local n, sum = 0, 0
  for k, v in sp({ 10, 20, 30, [100] = 5 }) do n = n + 1; sum = sum + v end
  eq({ n, sum }, { 4, 65 })
  -- unterwegs gelöschte Einträge werden ausgelassen
  local t = { a = 1, b = 2, c = 3 }
  local seen = {}
  for k in sp(t) do seen[#seen + 1] = k; if k == "a" then t.b = nil end end
  eq(seen, { "a", "c" })
  -- __pairs und Nicht-Tabellen bleiben beim Original
  local called = false
  local mt = setmetatable({}, { __pairs = function(x) called = true; return next, {}, nil end })
  for _ in sp(mt) do end
  -- (Lua 5.1 kennt __pairs nicht; entscheidend: sortedPairs gibt an pairs ab)
  local tabKeys = {}
  local k1, k2 = {}, {}
  tabKeys[k1] = 1; tabKeys[k2] = 2; tabKeys.x = 3
  local cnt = 0
  for _ in sp(tabKeys) do cnt = cnt + 1 end
  eq(cnt, 3, "Tabellen als Schlüssel bleiben dabei")
end)

test("einsetzen: nur einmal je Lua-Zustand, nur was gewünscht ist", function()
  local env = { math = { random = function() return 0.5 end, randomseed = function() end },
    pairs = pairs, next = next, debug = debug }
  local logs = {}
  local D2 = dofile("mod/lan_multiplayer_1/content/lanmp/determinism.lua")
  local res = D2.install(env, { random = true, order = false, gameTime = function() return 7 end,
    log = function(m) logs[#logs + 1] = m end })
  eq(res, { "Zufall" })
  truthy(env.math.random ~= nil and env.pairs == pairs)
  local r = env.math.random(1, 6)
  truthy(r >= 1 and r <= 6)
  eq(D2.install(env, { random = true, order = true, gameTime = function() return 7 end }), { "Reihenfolge" })
  truthy(env.pairs ~= pairs)
  eq(#logs, 1)
end)

test("einsetzen ohne rawget/rawset (wie in den Lua-Zuständen des Spiels)", function()
  local D2 = dofile("mod/lan_multiplayer_1/content/lanmp/determinism.lua")
  local env = { math = { random = function() return 0.5 end, randomseed = function() end },
    pairs = pairs, next = next, debug = debug }
  local oldGet, oldSet = rawget, rawset
  rawget, rawset = nil, nil
  local ok, res = pcall(D2.install, env, { random = true, order = true, gameTime = function() return 3 end })
  local okIter, keys = pcall(function()
    local ks = {}
    for k in env.pairs({ b = 1, a = 2, c = 3 }) do ks[#ks + 1] = k end
    return ks
  end)
  rawget, rawset = oldGet, oldSet
  truthy(ok, "einsetzen: " .. tostring(res))
  eq(res, { "Zufall", "Reihenfolge" })
  truthy(okIter, "pairs: " .. tostring(keys))
  eq(keys, { "a", "b", "c" })
end)

test("Stadtbewertung: auf 1/64 gerundet, Liste mit ersetzt, nur einmal", function()
  local D2 = dofile("mod/lan_multiplayer_1/content/lanmp/determinism.lua")
  local tu = {
    getRatingPollution = function() return 0.7808833144 end,
    getRatingNoise = function() return 0.6701461792 end,
    getRatingTraffic = function() return 0.9849569798 end,
  }
  local list = { pollution = { getRating = tu.getRatingPollution } }
  tu.GetRating = function(key) return list[key] end
  local asked = {}
  local function loader(path)
    asked[#asked + 1] = path
    if path == "::/game_mechanics/towns/town_util.tl" then return tu end
    error("not found")
  end
  local txt = D2.installTownRatings(loader)
  truthy(txt:find("1/64", 1, true), txt)
  eq(tu.getRatingPollution(), 50 / 64)
  eq(tu.getRatingNoise(), 43 / 64)
  eq(tu.getRatingTraffic(), 63 / 64)
  eq(list.pollution.getRating(), 50 / 64, "Bewertungsliste nutzt die gerundete Funktion")
  -- dieselben Werte mit den letzten Stellen des anderen PCs
  eq(D2.quantize(0.7808838594, 64), D2.quantize(0.7808833144, 64))
  -- zweimal einsetzen rundet nicht doppelt und behält das Original
  D2.installTownRatings(loader)
  eq(tu.getRatingPollution(), 50 / 64)
  eq(tu.__lanmpOrig_getRatingPollution(), 0.7808833144)
  truthy(D2.installTownRatings(nil):find("kein ug_require", 1, true))
  truthy(D2.installTownRatings(function() error("x") end):find("nicht gefunden", 1, true))
end)

test("einsetzen mit towns und Zufall je Schritt neu gestartet", function()
  local D2 = dofile("mod/lan_multiplayer_1/content/lanmp/determinism.lua")
  local seeds = {}
  local tu = { getRatingPollution = function() return 0.1 end }
  local env = { math = { random = function() return 0.5 end, randomseed = function(s) seeds[#seeds + 1] = s end },
    pairs = pairs, next = next, debug = debug, ug_require = function() return tu end }
  local res = D2.install(env, { random = true, order = true, towns = true, gameTime = function() return 1 end })
  eq(#res, 3)
  truthy(res[3]:find("Stadtbewertung gerundet", 1, true), res[3])
  eq(D2.install(env, { towns = true }), {})
  D2.stepReseed(1000); D2.stepReseed(1000); D2.stepReseed(1200)
  eq(seeds, { 1000, 1200 }, "einmal je Spielzeit")
end)

print("Gleichtakt: Simulationsteil")
-- Welt mit festen 200-ms-Schritten; der Simulationsteil steckt in ihr (w.exec)
local function taktWorld(nextId)
  local w = W.new({ nextId = nextId or 1, discrete = true })
  w.exec:onEvent({ k = "epoch", e = "E1", checkMs = 1000 }, w.gtMs)
  return w
end

local function trackOp(nextId)
  local a = W.new({ nextId = nextId or 7000 })
  local ia = Infra.new(a:api()); ia:fullScan()
  local _, param = a:buildTrack({ x = 0, y = 0, z = 0 }, { x = 100, y = 0, z = 0 })
  return ia:scanArea(a:api().eventArea("trackBuilder", "builder.proposalApply", param))
end

test("Aktion wird genau im Schritt ihrer Spielzeit ausgeführt", function()
  local w = taktWorld()
  w:simulate(3)                                -- Spielzeit jetzt 600 ms
  w.exec:onEvent({ k = "ops", e = "E1", ops = { { gseq = 1, at = 1000, kind = "build", data = trackOp() } } }, w.gtMs)
  w:simulate(2)                                -- 600, 800: noch nicht
  eq(#w:summary().edges, 0)
  w:simulate(1)                                -- 1000: jetzt, vor dem Rechnen dieses Schritts
  eq(#w:summary().edges, 1)
  local r = w.exec.out.res[1]
  eq({ r.gseq, r.at, r.gt, r.ok, r.late }, { 1, 1000, 1000, true, nil })
  eq(w.exec.out.stepMs, 200)
end)

test("zu spät angekommene Aktion wird sofort ausgeführt und gemeldet", function()
  local w = taktWorld()
  w:simulate(6)                                -- letzter Schritt bei 1000 ms
  w.exec:onEvent({ k = "ops", e = "E1", ops = { { gseq = 2, at = 400, kind = "build", data = trackOp() } } }, w.gtMs)
  w:simulate(1)
  local r = w.exec.out.res[1]
  eq({ r.at, r.gt, r.late }, { 400, 1200, 1000 })
  -- Rückstand beim Beginn (all) ist nicht "zu spät"
  w.exec:onEvent({ k = "ops", e = "E1", ops = { { gseq = 3, at = 0, all = true, kind = "build", data = trackOp(8000) } } },
    w.gtMs)
  w:simulate(1)
  eq(w.exec.out.res[2].late, nil)
end)

test("Reihenfolge nach Zeit, dann gseq; fremde Epoche wird ignoriert", function()
  local w = taktWorld()
  w.exec:onEvent({ k = "ops", e = "E1", ops = {
    { gseq = 5, at = 400, kind = "x" }, { gseq = 4, at = 400, kind = "x" }, { gseq = 3, at = 600, kind = "x" } } }, 0)
  w.exec:onEvent({ k = "ops", e = "ALT", ops = { { gseq = 9, at = 0, kind = "x" } } }, 0)
  w:simulate(4)
  local order = {}
  for _, r in ipairs(w.exec.out.res) do order[#order + 1] = r.gseq end
  eq(order, { 4, 5, 3 })
  eq(w.exec.out.res[1].ok, false)              -- unbekannte Aktion: Fehler statt Absturz
end)

test("Prüfungen bei vollen Vielfachen; ack räumt, stop behält Ergebnisse", function()
  local w = taktWorld()
  w:simulate(12)                               -- 0 .. 2200 ms
  local ns = {}
  for _, c in ipairs(w.exec.out.checks) do ns[#ns + 1] = c.n end
  eq(ns, { 1000, 2000 })
  truthy(w.exec.out.checks[1].fp.persons, "Messwerte der Simulation")
  w.exec:onEvent({ k = "ops", e = "E1", ops = { { gseq = 1, at = 2400, kind = "x" } } }, w.gtMs)
  w:simulate(1)
  local last = w.exec.out.res[1].id
  w.exec:onEvent({ k = "ack", res = last, chk = w.exec.out.checks[1].id }, w.gtMs)
  eq({ #w.exec.out.res, #w.exec.out.checks }, { 0, 1 })
  -- erneut angesagte Epoche: Warteschlange bleibt
  w.exec:onEvent({ k = "ops", e = "E1", ops = { { gseq = 2, at = 5000, kind = "x" } } }, w.gtMs)
  w.exec:onEvent({ k = "epoch", e = "E1", checkMs = 1000 }, w.gtMs)
  eq(w.exec:pending(), 1)
  w.exec:onEvent({ k = "stop" }, w.gtMs)
  eq({ w.exec:pending(), #w.exec.out.checks }, { 0, 1 })
  local st = w:engineState()
  eq(st.exec.e, "E1")
end)

test("jeder Aufruf mit frischem Exec: alles Nötige steht im Zustand des Skripts", function()
  -- Im Spiel laufen update() und handleEvent() in verschiedenen Lua-Zuständen
  -- ("Sim Pool 1…10"); die Welt baut deshalb für jeden Aufruf ein neues Exec
  -- aus einer Kopie des Zustands. Ohne Gleichtakt wird nichts geschrieben.
  local w = W.new({ nextId = 1, discrete = true })
  w:simulate(3)
  eq(w.stateSets, 0, "ohne Epoche kein state:set")
  w.exec:onEvent({ k = "epoch", e = "E1", checkMs = 0 }, w.gtMs)
  local op = { gseq = 1, at = w.gtMs + 400, kind = "build", data = trackOp() }
  w.exec:onEvent({ k = "ops", e = "E1", ops = { op } }, w.gtMs)
  eq(w.exec:pending(), 1)
  w:simulate(4)
  eq(w.exec:pending(), 0)
  eq(#w.exec.out.res, 1)
  truthy(w.exec.out.res[1].ok, tostring(w.exec.out.res[1].err))
  eq(w.exec.out.res[1].gt, op.at)
  eq(#w:summary().edges, 1)
  local st = w:engineState()
  eq({ st.exec.e, st.exec.active }, { "E1", true })
end)

test("Fahrzeugkauf: Simulationsteil kauft, GUI-Seite übernimmt die Zuordnung (kein Echo)", function()
  local a, b = W.new({ nextId = 1 }), W.new({ nextId = 5001, discrete = true })
  local s1, s2, d = setupNetwork(a); setupNetwork(b)
  b.exec:onEvent({ k = "epoch", e = "E1", checkMs = 0 }, b.gtMs)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p2"); fa:baseline()
  local fb = Fleet.new(b:api(), nil, {}); fb:setPlayer("p1"); fb:baseline()
  local line = a:createLineLocal("RE 1", { s1, s2 })
  local v = a:buyVehicleLocal(d, { { model = "br218.mdl", reversed = false } })
  a.vehicles[v].line = line
  local ops = fa:scan()
  local wire = {}
  for i, op in ipairs(ops) do
    wire[i] = { gseq = i, at = 400, kind = "fleet", data = op, ids = fb:idsFor(op) }
  end
  b.exec:onEvent({ k = "ops", e = "E1", ops = json.decode(json.encode(wire)) }, b.gtMs)
  b:simulate(3)
  eq(#b.exec.out.res, 2)
  for i, r in ipairs(b.exec.out.res) do
    truthy(r.ok, "Anwenden fehlgeschlagen: " .. tostring(r.err))
    fb:noteApplied(ops[i], r.mapped)
  end
  eq(b:summary().vehicles, a:summary().vehicles)
  eq(fb:count(), 1)
  eq(#fb:scan(), 0, "kein Echo erwartet")
end)


-- 0.5.28: Bäume/Steine und Gelände durch Nachsehen ------------------------------------
local Watch = require "/lanmp/watch.lua"

local function assetApi(groups)
  return {
    getAssetGroupsInArea = function(area)
      local r = {}
      for id, g in pairs(groups) do
        local dx, dy = g.pos.x - area.x, g.pos.y - area.y
        if dx * dx + dy * dy <= area.r * area.r then
          r[#r + 1] = { id = id, n = g.n, model = g.model, pos = g.pos }
        end
      end
      return r
    end,
    getAssetModels = function(id)
      local g = groups[id]
      local out = {}
      for i = 1, g.n do
        out[i] = { m = g.model, tf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, g.pos.x + i, g.pos.y, 0, 1 } }
      end
      return out
    end,
    entityExists = function(id) return groups[id] ~= nil end,
  }
end

test("Bäume: neue Gruppe am Mauszeiger geht hinaus, Wald drumherum nicht", function()
  local groups = { [1] = { n = 500, model = "::/tree/a.mdl", pos = { x = 30, y = 0, z = 0 } } }
  local w = Watch.Assets.new(assetApi(groups))
  w:noteCursor({ x = 0, y = 0 }, 0)
  eq(w:scan({ x = 0, y = 0, r = 250 }, false), nil, "erster Blick: nur merken")
  groups[2] = { n = 3, model = "::/tree/b.mdl", pos = { x = 10, y = 5, z = 0 } }
  w:noteCursor({ x = 0, y = 0 }, 1)
  local a = w:scan({ x = 0, y = 0, r = 250 }, false)
  truthy(a, "neue Gruppe erwartet")
  eq(#a.add, 1); eq(#a.remove, 0); eq(#a.add[1].models, 3)
  eq(w:scan({ x = 0, y = 0, r = 250 }, false), nil, "kein zweites Mal")
end)

test("Bäume: weit weg vom Mauszeiger (Wiederaufforstung) zählt nicht", function()
  local groups = {}
  local w = Watch.Assets.new(assetApi(groups))
  w:noteCursor({ x = 0, y = 0 }, 0)
  w:scan({ x = 0, y = 0, r = 250 }, false)
  groups[7] = { n = 4, model = "::/tree/c.mdl", pos = { x = 200, y = 0, z = 0 } }
  eq(w:scan({ x = 0, y = 0, r = 250 }, false), nil)
end)

test("Bäume: Abriss eines Teils = alte Gruppe weg, Rest neu; ganz weg = nur weg", function()
  local groups = { [3] = { n = 5, model = "::/tree/a.mdl", pos = { x = 0, y = 0, z = 0 } } }
  local w = Watch.Assets.new(assetApi(groups))
  w:noteCursor({ x = 0, y = 0 }, 0)
  w:scan({ x = 0, y = 0, r = 250 }, false)
  groups[3].n = 2
  local a = w:scan({ x = 0, y = 0, r = 250 }, false)
  eq(#a.remove, 1); eq(a.remove[1].n, 5); eq(#a.add, 1); eq(#a.add[1].models, 2)
  groups[3] = nil
  a = w:scan({ x = 0, y = 0, r = 250 }, false)
  eq(#a.remove, 1); eq(#a.add, 0)
end)

test("Bäume: Bauaktion hat einen Bereich (stilles Nach-Einlesen)", function()
  local area = Infra.opArea({ assets = { add = { { models = { { m = "x", tf = { 1,0,0,0, 0,1,0,0, 0,0,1,0, 100,50,0,1 } } } } }, remove = {} } })
  truthy(area and math.abs(area.x - 100) < 1 and math.abs(area.y - 50) < 1)
end)

local function terrainApi(hf) return { terrainHeight = function(x, y) return hf(x, y) end } end

test("Gelände: Formung am Mauszeiger geht gesammelt hinaus, wenn sie ruht", function()
  local bump = false
  local t = Watch.Terrain.new(terrainApi(function(x, y)
    if bump and x >= 8 and x <= 16 and y >= 0 and y <= 8 then return 12 end
    return 10
  end))
  eq(#t:tick({ x = 0, y = 0 }, 0), 0)
  bump = true
  eq(#t:tick({ x = 0, y = 0 }, 1), 0, "noch nicht ruhig")
  local out = t:tick({ x = 0, y = 0 }, 3)
  eq(#out, 1)
  local r = out[1]
  eq(r.step, 4); eq(r.w, 5); eq(r.h, 5)       -- 3x3 geänderte Punkte + Rand
  eq(#r.z, 25)
  eq(r.x0, 4); eq(r.y0, -4)
  eq(r.z[1], 10); eq(r.z[2 * 5 + 2], 12)
  eq(#t:tick({ x = 0, y = 0 }, 5), 0, "kein zweites Mal")
end)

test("Gelände: Höhen eines eigenen Baus (unterdrückt) gehen nicht hinaus", function()
  local bump = false
  local t = Watch.Terrain.new(terrainApi(function(x, y)
    if bump and math.abs(x) <= 8 and math.abs(y) <= 8 then return 3 end
    return 0
  end))
  t:tick({ x = 0, y = 0 }, 0)
  bump = true
  t:tick({ x = 0, y = 0 }, 1)
  t:suppressArea({ x = 0, y = 0, r = 30 }, 10)
  eq(#t:tick({ x = 0, y = 0 }, 4), 0)
  truthy(t.stats.dropped > 0)
end)

test("Gelände: große Formung wird in Kacheln geteilt, die sich am Rand überlappen", function()
  local bump = false
  local t = Watch.Terrain.new(terrainApi(function(x, y)
    if bump and x >= 0 and x <= 300 and y >= 0 and y <= 20 then return 5 end
    return 0
  end))
  t.RADIUS = 400
  t:tick({ x = 150, y = 0 }, 0)
  bump = true
  t:tick({ x = 150, y = 0 }, 1)
  local out = t:tick({ x = 150, y = 0 }, 3)
  truthy(#out >= 2, "mehrere Kacheln erwartet")
  for _, r in ipairs(out) do truthy(r.w <= Watch.Terrain.TILE and #r.z == r.w * r.h) end
  eq(out[2].x0, out[1].x0 + (out[1].w - 1) * 4)
end)

test("Gelände-Hilfskonstruktion: je Zelle zwei Dreiecke auf den gegebenen Höhen", function()
  local f = loadfile("mod/lan_multiplayer_1/content/lanmp/lanmp_terrain.script.lua")
  local env = setmetatable({}, { __index = _G })
  setfenv(f, env); f()
  local d = env.data()
  local faces = d.faces({ step = 4, w = 3, h = 2, z = { 1, 2, 3, 4, 5, 6 } })
  eq(#faces, 4)
  eq(faces[1][1][3], 1); eq(faces[1][2][1], 4); eq(faces[1][3][3], 5)
  local res = d.updateFn({}, { lanmpTerrain = { step = 4, w = 3, h = 2, z = { 1, 2, 3, 4, 5, 6 } } })
  eq(res.subconstructions[1].terrainAlignmentLists[1].type, "EQUAL")
  eq(#res.subconstructions[1].terrainAlignmentLists[1].faces, 4)
end)

test("Asset-Hilfskonstruktion: Modelle aus den Parametern", function()
  local f = loadfile("mod/lan_multiplayer_1/content/lanmp/lanmp_asset.script.lua")
  local env = setmetatable({}, { __index = _G })
  setfenv(f, env); f()
  local d = env.data()
  local res = d.updateFn({}, { lanmpModels = { { id = "::/tree/a.mdl", transf = { 1,0,0,0, 0,1,0,0, 0,0,1,0, 2,3,0,1 } } } })
  eq(#res.subconstructions[1].models, 1)
  eq(res.subconstructions[1].models[1].id, "::/tree/a.mdl")
end)

print(string.format("\n%d bestanden, %d fehlgeschlagen", passed, failed))
os.exit(failed == 0 and 0 or 1)
