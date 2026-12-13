-- Unit-Tests der Mod-Logik. Aufruf aus dem Repo-Wurzelverzeichnis:
--   lua5.1 tests/lua/test_units.lua
package.path = "mod/lan_multiplayer_1/res/scripts/?.lua;tests/lua/?.lua;" .. package.path

local json = require "lanmp/json"
local Infra = require "lanmp/infra"
local Fleet = require "lanmp/fleet"
local Ledger = require "lanmp/ledger"
local TimeSync = require "lanmp/timesync"
local Exchange = require "lanmp/exchange"
local W = require "fake_world"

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
  local area = a:api().eventArea("trackBuilder", "builder.apply", param)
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

print("Fuhrpark und Linien")
local function setupNetwork(w)
  local s1 = w:buildConstruction("station/rail/station.con", { x = 0, y = 0 })
  local s2 = w:buildConstruction("station/rail/station.con", { x = 1000, y = 0 })
  local d = w:buildConstruction("depot/train_depot.con", { x = 50, y = 50 })
  return s1, s2, d
end

test("Linie + Fahrzeug werden übertragen und gehören dem Käufer", function()
  local a, b = twoWorlds()
  local s1, s2, d = setupNetwork(a); setupNetwork(b)
  local fa = Fleet.new(a:api(), nil, {}); fa:setPlayer("p2"); fa:baseline()
  local fb = Fleet.new(b:api(), nil, {}); fb:setPlayer("p1"); fb:baseline()
  local line = a:createLineLocal("RE 1", { s1, s2 })
  local v = a:buyVehicleLocal(d, { { model = "br218.mdl", reversed = false } })
  a.vehicles[v].line = line
  local ops = fa:scan()
  eq({ ops[1].op, ops[2].op }, { "line.add", "vehicle.add" })
  truthy(ops[1].nid:match("^p2:"), "NID muss Besitzer p2 tragen")
  eq(ops[2].lineNid, ops[1].nid)
  for _, op in ipairs(ops) do
    local res
    fb:apply(op, function(ok, err) res = { ok, err } end)
    flush(b)
    truthy(res and res[1], "Anwenden fehlgeschlagen: " .. tostring(res and res[2]))
  end
  eq(b:summary().vehicles, a:summary().vehicles)
  eq(b:summary().lines, a:summary().lines)
  eq(fb:countByOwner(), { p2 = 1 })
  eq(#fb:scan(), 0, "kein Echo erwartet")
end)

test("Fremdes Fahrzeug: Linienänderung wird rückgängig gemacht", function()
  local a = W.new()
  local s1, s2, d = setupNetwork(a)
  local l1 = a:createLineLocal("L1", { s1, s2 })
  local l2 = a:createLineLocal("L2", { s2, s1 })
  local v = a:buyVehicleLocal(d, { { model = "bus.mdl" } })
  a.vehicles[v].line = l1
  local store = {}
  local f = Fleet.new(a:api(), nil, store); f:setPlayer("p2"); f:baseline()  -- alles gehört p1 (Bestand)
  a.vehicles[v].line = l2
  local ops = f:scan()
  eq(#ops, 0)
  flush(a)
  truthy(a.vehicles[v].line == l1, "Linie muss zurückgesetzt sein")
  truthy(#f.warnings == 1)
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

print("Firmenkassen")
test("Baukosten und laufendes Ergebnis werden aufgeteilt", function()
  local l = Ledger.new({}, 1000)
  l:ensure("p1"); l:ensure("p2")
  l:settle(10000, {})
  l:charge("p2", 300)                 -- p2 baut für 300
  l:settle(10000 - 300 + 100, { p1 = 1, p2 = 3 })   -- +100 Betriebsergebnis
  local s = l:snapshot()
  eq(s.p1.balance, 1025)
  eq(s.p2.balance, 775)
end)

print("Zeit-Synchronisation")
test("voraus -> Pause, zurück -> schneller, sonst Gastgeber-Tempo", function()
  local t = TimeSync.new()
  t:onHostTime({ gt = 100, speed = 2 }, 0)
  eq(t:desiredSpeed(105, 2, 0), 0)
  eq(t:desiredSpeed(95, 2, 0), 4)
  eq(t:desiredSpeed(100.5, 4, 0), 2)
  t:onHostTime({ gt = 102, speed = 2 }, 1)  -- Rate 2 Spiel-s pro s
  eq(t:desiredSpeed(103, 2, 1.5), nil, "hochgerechnet synchron")
end)

print("Austausch")
test("Teilzeilen werden erst nach Zeilenende gelesen", function()
  local dir = os.getenv("TMPDIR_LANMP") or "/tmp"
  local ex = Exchange.new(dir, io)
  local f = io.open(dir .. "/status.json", "wb"); f:write('{"epoch":"t1","role":"host","playerId":"p1"}'); f:close()
  ex:refreshStatus(0)
  local inbox = dir .. "/inbox_t1.jsonl"
  f = io.open(inbox, "wb"); f:write('{"t":"a"}\n{"t":"b'); f:close()
  local m = ex:receive()
  eq(#m, 1)
  f = io.open(inbox, "ab"); f:write('"}\n'); f:close()
  m = ex:receive()
  eq(m[1].t, "b")
  os.remove(inbox); os.remove(dir .. "/status.json")
end)

print(string.format("\n%d bestanden, %d fehlgeschlagen", passed, failed))
os.exit(failed == 0 and 0 or 1)
