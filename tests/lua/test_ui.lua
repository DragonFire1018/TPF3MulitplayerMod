-- Rendert die React-Rezepte aus lanmp_ui.script.lua gegen einfache Attrappen
-- von react.lua / builtin.lua (Hook-Zustand bleibt über Renderdurchläufe erhalten).
local hookIndex, states, handlers, timers = 0, {}, {}, {}

local react = {
  RegisterPluginRecipe = function(_, _, fn) return fn end,
  useState = function(init)
    hookIndex = hookIndex + 1
    local s = states[hookIndex]
    if not s then
      s = { v = init }
      function s:old() return self.v end
      function s:set(v) self.v = v end
      states[hookIndex] = s
    end
    return s
  end,
  onStepTimer = function(fn) timers[hookIndex] = fn end,
  onEvent = function(name, fn) handlers[name] = fn end,
}
local function widget(kind) return function(t) t._kind = kind; return t end end
local builtin = {
  Window = widget "Window", Button = widget "Button", TextView = widget "TextView",
  BoxLayout = widget "BoxLayout", TextInputField = widget "TextInputField",
  Component = widget "Component", FloatingLayout = widget "FloatingLayout",
  FloatingLayoutChild = widget "FloatingLayoutChild",
  type = { Orientation = { Horizontal = 1, Vertical = 2 } },
}
ug_require = function(p)
  if p:find("react", 1, true) then return react end
  if p:find("builtin", 1, true) then return builtin end
  if p:find("mod_entry_point", 1, true) then error("mod_entry_point wird nicht mehr gebraucht") end
  return { GameBarInfoDisplayExtension = {} }
end

local view = {
  bridge = true, started = true, lobbyStarted = true, active = true, role = "host", sync = 3, speed = 1,
  players = { { id = "p1", name = "Anna", isMe = true }, { id = "p2", name = "Ben", account = { balance = 5 } } },
  chat = { { from = "Ben", text = "hallo" } },
}
local asked = {}
api = {
  util = { formatMoney = function(v) return v .. " $" end },
  gui = {
    fireReactEvent = function(name) handlers[name]() end,
    fireGuiScriptEvent = function(id, name, param)
      assert(id == "lanmp_ui")
      asked[#asked + 1] = name
      if name == "view" then return view end
      if name == "diagnose" then
        return { { name = "getMoney", ok = true }, { name = "loadGame", ok = false, info = "nope" } }
      end
    end,
  },
}

local function render(fn) hookIndex = 0; return fn() end
local function find(node, pred, acc)
  acc = acc or {}
  if type(node) ~= "table" then return acc end
  if pred(node) then acc[#acc + 1] = node end
  for k, v in pairs(node) do
    if k ~= "_kind" and type(v) == "table" then find(v, pred, acc) end
  end
  return acc
end
local function buttons(root, label)
  return find(root, function(n) return n._kind == "Button" and n.content.text == label end)
end
local function texts(root)
  local r = {}
  for _, t in ipairs(find(root, function(n) return n._kind == "TextView" end)) do r[#r + 1] = t.text end
  return table.concat(r, "\n")
end

-- wie das Spiel "lanmp_ui.script@LanmpGameBarPlugin" auflöst: Datei ausführen, data() aufrufen
data = nil
dofile("mod/lan_multiplayer_1/content/lanmp/lanmp_ui.script.lua")
assert(type(data) == "function", "lanmp_ui.script.lua: function data() not defined")
local ui = data()
local passed = 0
local function ok(cond, msg) assert(cond, msg); passed = passed + 1 end

ok(ui.LanmpWindowPlugin == nil, "kein Plugin am ModEntryPointExtension mehr (Absturz in v0.5.2)")

-- Spielleiste: immer ein BoxLayout, nur Bausteine, die die Spielleisten-Plugins
-- des Spiels auch benutzen (kein Window, kein FloatingLayout)
local ALLOWED = { BoxLayout = true, Component = true, TextView = true, Button = true, TextInputField = true }
local function entry()
  local root = render(ui.LanmpGameBarPlugin)
  assert(root and root._kind == "BoxLayout", "Spielleiste liefert ein BoxLayout")
  local bad = find(root, function(n) return n._kind and not ALLOWED[n._kind] end)
  assert(#bad == 0, "unerwarteter Baustein: " .. tostring(bad[1] and bad[1]._kind))
  return root
end
local function toggle(root) return root.children[1] end

states = {}
local closed = entry()
ok(#closed.children == 1 and toggle(closed).content.text == "LAN-MP: 2 Spieler", "zu: nur Kurzstatus")
toggle(closed).onClick()
local win = entry()
ok(#win.children == 2 and win.children[2]._kind == "Component"
  and win.children[2].layout._kind == "BoxLayout", "Klick auf den Kurzstatus klappt die Tafel auf")
ok(#buttons(win, "Hinspringen") == 1 and #buttons(win, "Folgen") == 1, "Knöpfe nur beim Mitspieler")
ok(texts(win):find("Ben: hallo", 1, true), "Chat wird angezeigt")

buttons(win, "Diagnose")[1].onClick()
win = entry()
local t = texts(win)
ok(t:find("Diagnose: 2 Spiel-Aufrufe, 1 mit Fehler", 1, true), "Diagnose-Zusammenfassung")
ok(t:find("FEHL loadGame: nope", 1, true), "fehlgeschlagener Aufruf wird genannt")

buttons(win, "Karte neu abgleichen")[1].onClick()
ok(asked[#asked] == "resync", "Abgleich-Knopf schickt resync")

-- Determinismus-Test: Knopf nur beim Gastgeber, Fortschritt und Ergebnis
buttons(win, "Determinismus-Test")[1].onClick()
ok(asked[#asked] == "dettest", "Testknopf schickt dettest")
view.dettest = "Runde 2 von 4"
for _, fn in pairs(timers) do fn() end
win = entry()
ok(buttons(win, "Determinismus-Test")[1].meta.enabled == false and
  texts(win):find("Determinismus-Test läuft: Runde 2 von 4", 1, true), "Test läuft: Knopf gesperrt")
view.dettest = nil
view.dettestResult = { ok = false, text = "Determinismus-Test: NICHT gleich",
  rows = { { round = 0, steps = 0, same = true }, { round = 1, steps = 10, same = false, diff = { "Einwohner (Sims)" } } } }
for _, fn in pairs(timers) do fn() end
win = entry()
t = texts(win)
ok(t:find("NICHT gleich", 1, true) and t:find("nach 10 Schritten: verschieden – Einwohner (Sims)", 1, true),
  "Ergebnis mit Runden")
view.role = "client"
for _, fn in pairs(timers) do fn() end
ok(#buttons(entry(), "Determinismus-Test") == 0, "kein Testknopf beim Mitspieler")

view = { bridge = false, userDataFolder = "C:/ud", exchangeDir = "mod_presets" }
for _, fn in pairs(timers) do fn() end -- Zeitgeber holt die neue Ansicht
win = entry()
t = texts(win)
ok(t:find("Bridge nicht verbunden", 1, true) and t:find("C:/ud/mod_presets", 1, true), "ohne Bridge: Austauschordner")
ok(#buttons(win, "Diagnose") == 1, "Diagnose auch ohne Bridge")

toggle(win).onClick()
ok(#entry().children == 1, "zweiter Klick klappt die Tafel zu")

-- Abfrage per fireGuiScriptEvent liefert nichts (so im Spiel mit v0.5.4):
-- Daten kommen über den zweiten Weg (fireReactEvent -> react.onEvent)
view = nil
states, timers, handlers = {}, {}, {}
ok(toggle(entry()).content.text == "LAN-MP: lädt …", "ohne Daten zuerst: lädt")
for _ = 1, 10 do for _, fn in pairs(timers) do fn() end end
ok(toggle(entry()).content.text == "LAN-MP: keine Daten vom Game-Script", "nach 5 s ohne Daten: Hinweis statt 'lädt'")
handlers.lanmpView("lanmpView", { bridge = true, started = true, lobbyStarted = true, active = true,
  players = { { id = "p1", name = "Anna", isMe = true } } })
ok(toggle(entry()).content.text == "LAN-MP: 1 Spieler", "Daten per fireReactEvent kommen an")
handlers.lanmpView("lanmpView", { bridge = false, exchangeOk = false, probeError = "not available", uiEvents = 0 })
win = entry()
ok(toggle(win).content.text == "LAN-MP: kein Austauschordner beschreibbar (siehe Tafel)", "kein Austauschordner")
toggle(win).onClick()
t = texts(entry())
ok(t:find("Schreiben dort: not available", 1, true) and t:find("Ereignisse der Leiste beim Game-Script: 0", 1, true),
  "Tafel nennt Schreibfehler und angekommene Ereignisse")
handlers.lanmpDiag("lanmpDiag", { { name = "x", ok = false, info = "kaputt" } })
ok(texts(entry()):find("FEHL x: kaputt", 1, true), "Diagnose per fireReactEvent")
handlers.lanmpView("lanmpView", { bridge = false, starting = true })
ok(toggle(entry()).content.text == "LAN-MP: startet …", "vor dem Start der Sitzung: startet")

print(("test_ui: %d Prüfungen OK"):format(passed))
