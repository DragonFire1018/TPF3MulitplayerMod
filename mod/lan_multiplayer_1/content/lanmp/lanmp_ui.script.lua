-- Oberfläche der LAN-Multiplayer-Mod im React-Stil der TF3-GUI.
--
--   LanmpGameBarPlugin  Plugin für "::GameBarInfoDisplayExtension" (Spielleiste):
--                       Kurzstatus als Knopf; ein Klick klappt darunter die
--                       Tafel mit Mitspielern, Status, Lobby-Knöpfen und Chat
--                       auf, ein weiterer Klick schließt sie.
--
-- Kein Plugin am "::ModEntryPointExtension" mehr: v0.5.1 scheiterte dort an
-- "Recipe child must be a layout", v0.5.2 (leeres FloatingLayout) ließ das
-- Spiel beim ersten Zeichnen abstürzen. Die Spielleiste verwendet nur
-- Bausteine, die auch die Plugins des Spiels dort benutzen (BoxLayout,
-- Component, TextView, Button).
--
-- Die Daten kommen vom Game-Script (lan_multiplayer.script) auf zwei Wegen:
--   * Abfrage mit api.gui.fireGuiScriptEvent("lanmp_ui", "view") – laut
--     Referenz kann ein guiHandleEvent darauf einen Wert zurückgeben;
--   * das Game-Script schickt sie alle 0,5 s selbst mit
--     api.gui.fireReactEvent("lanmpView", …), hier empfangen mit react.onEvent.
-- Im Spiel kam über die Abfrage allein nichts an ("LAN-MP: lädt"). Kommt auf
-- keinem Weg etwas, meldet die Leiste das nach NO_DATA_AFTER Sekunden.
-- Knöpfe schicken "lanmp_ui"-Ereignisse (ready, start, resync, chat, jump,
-- follow, diagnose, dettest, speed).

local react = ug_require "::/gui/main/react.lua"
local builtin = ug_require "::/gui/main/builtin.lua"
local game_bar_widgets = ug_require "::/gui/game_bar/game_bar_widgets.tl"

local function ask(name, param)
	local ok, res = pcall(api.gui.fireGuiScriptEvent, "lanmp_ui", name, param)
	if ok then return res end
	return nil
end

local VIEW_EVENT = "lanmpView"
local DIAG_EVENT = "lanmpDiag"
local NO_DATA_AFTER = 5           -- s ohne Daten, bis die Leiste das meldet

-- Liefert die Daten und ob seit NO_DATA_AFTER Sekunden nichts gekommen ist.
local function useView()
	local view = react.useState(ask("view"))
	local waited = react.useState(0)
	local function got(v)
		if type(v) ~= "table" then return false end
		view:set(v)
		if waited:old() ~= 0 then waited:set(0) end
		return true
	end
	react.onEvent(VIEW_EVENT, function(_, param) got(param) end)
	react.onStepTimer(function()
		if not got(ask("view")) and view:old() == nil and waited:old() < NO_DATA_AFTER then
			waited:set(waited:old() + 0.5)
		end
	end, 0.5)
	return view:old(), waited:old() >= NO_DATA_AFTER
end

local function text(s, key)
	return builtin.TextView{ meta = key and { localKey = key } or nil, text = s or "" }
end

local function button(label, onClick, key, enabled)
	return builtin.Button{
		meta = { localKey = key, enabled = enabled ~= false },
		onClick = onClick,
		content = builtin.TextView{ text = label },
	}
end

local function row(children, key)
	return builtin.BoxLayout{
		meta = key and { localKey = key } or nil,
		orientation = builtin.type.Orientation.Horizontal,
		children = children,
	}
end

local function money(v)
	if type(v) ~= "number" then return "–" end
	local ok, s = pcall(api.util.formatMoney, math.floor(v))
	return ok and s or tostring(math.floor(v))
end

local function statusLine(v, noData)
	if not v then
		return noData and "LAN-MP: keine Daten vom Game-Script" or "LAN-MP: lädt …"
	end
	if v.failed then return "LAN-MP: Start fehlgeschlagen (siehe Spiel-Log)" end
	if v.exchangeOk == false then return "LAN-MP: kein Austauschordner beschreibbar (siehe Tafel)" end
	if not v.bridge then return v.starting and "LAN-MP: startet …" or "LAN-MP: Bridge nicht verbunden" end
	if not v.started then return "LAN-MP: verbinde …" end
	if v.warn then return "LAN-MP: !! " .. v.warn .. " !!" end
	if not v.lobbyStarted then return "LAN-MP: Lobby" end
	if not v.active then return "LAN-MP: Karte wird abgeglichen" end
	local ok = v.syncInfo and v.syncInfo.ok
	local mode = ""
	if v.stepMode then
		mode = v.turn and (" · Runde " .. tostring(v.turn)) or " · Abgleich"
		if v.speed == 0 then mode = mode .. " · Pause" end
	end
	return "LAN-MP: " .. tostring(#(v.players or {})) .. " Spieler" .. mode .. (ok == false and " · Abweichung!" or "")
end

-- Tafel ---------------------------------------------------------------------------

local function playerRows(v)
	local rows = {}
	for _, p in ipairs(v.players or {}) do
		local parts = {
			p.name or p.id,
			p.connected == false and "getrennt" or (p.state or ""),
			p.ready and "bereit" or "",
			p.tool or "",
		}
		local children = { text(table.concat(parts, "  "), "t") }
		if not p.isMe then
			children[#children + 1] = button("Hinspringen", function() ask("jump", { pid = p.id }) end, "j")
			children[#children + 1] = button(p.following and "Nicht folgen" or "Folgen",
				function() ask("follow", { pid = p.id }) end, "f")
		end
		rows[#rows + 1] = row(children, "p_" .. tostring(p.id))
	end
	return rows
end

local function diagRows(list)
	local rows = {}
	local bad = 0
	for _, d in ipairs(type(list) == "table" and list or {}) do
		if d.ok == false then
			bad = bad + 1
			rows[#rows + 1] = text("FEHL " .. tostring(d.name) .. ": " .. tostring(d.info or ""), "d_" .. tostring(d.name))
		end
	end
	table.insert(rows, 1, text("Diagnose: " .. tostring(#(list or {})) .. " Spiel-Aufrufe, " ..
		tostring(bad) .. " mit Fehler", "diag"))
	return rows
end

local function windowContent(v, diag, onDiag, noData)
	local children = { text(statusLine(v, noData), "status") }
	if v and v.bridge then
		children[#children + 1] = text((v.company or "Gemeinsames Unternehmen") .. "   Kasse: " .. money(v.money) ..
			"   Fahrzeuge: " .. tostring(v.vehicles or 0), "company")
		children[#children + 1] = text("Rolle: " .. (v.role == "host" and "Gastgeber" or "Mitspieler") ..
			"   Takt: " .. tostring(v.sync or "–") ..
			"   Tempo: " .. (v.speed == 0 and "Pause" or (tostring(v.speed or 1) .. "x")), "info")
		if v.syncInfo then
			children[#children + 1] = text(v.syncInfo.ok == false and "Prüfsumme: Abweichung erkannt"
				or (v.syncInfo.exact and "Prüfsumme: exakt gleich" or "Prüfsumme: synchron"), "sync")
		end
		if v.stepMode then
			-- Im Schritt-Lockstep steht das Spiel still; das Tempo gilt für alle
			children[#children + 1] = row({
				text("Tempo für alle:", "speedLabel"),
				button("Pause", function() ask("speed", { speed = 0 }) end, "sp0"),
				button("1x", function() ask("speed", { speed = 1 }) end, "sp1"),
				button("2x", function() ask("speed", { speed = 2 }) end, "sp2"),
				button("4x", function() ask("speed", { speed = 4 }) end, "sp4"),
			}, "speedRow")
		end
		for _, r in ipairs(playerRows(v)) do children[#children + 1] = r end
		local actions = {}
		if not v.lobbyStarted then
			actions[#actions + 1] = button("Bereit", function() ask("ready") end, "ready")
			if v.role == "host" then
				actions[#actions + 1] = button("Spiel starten", function() ask("start") end, "start")
			end
		end
		actions[#actions + 1] = button("Karte neu abgleichen", function() ask("resync") end, "resync")
		if v.role == "host" and v.lobbyStarted and not v.stepMode then
			actions[#actions + 1] = button("Determinismus-Test", function() ask("dettest") end, "dettest",
				v.dettest == nil)
		end
		actions[#actions + 1] = button("Diagnose", onDiag, "diagnose")
		children[#children + 1] = row(actions, "actions")
		if v.dettest then
			children[#children + 1] = text("Determinismus-Test läuft: " .. tostring(v.dettest), "dettestRun")
		elseif type(v.dettestResult) == "table" then
			children[#children + 1] = text(tostring(v.dettestResult.text), "dettestResult")
			for i, r in ipairs(type(v.dettestResult.rows) == "table" and v.dettestResult.rows or {}) do
				children[#children + 1] = text("  " .. (r.round == 0 and "Start" or ("nach " .. tostring(r.steps) .. " Schritten"))
					.. ": " .. (r.same and "gleich" or ("verschieden – " .. table.concat(r.diff or {}, ", "))), "dt" .. i)
			end
		end
		local chat = v.chat or {}
		for i = math.max(1, #chat - 5), #chat do
			local c = chat[i]
			children[#children + 1] = text(tostring(c.from) .. ": " .. tostring(c.text), "c" .. i)
		end
		children[#children + 1] = builtin.TextInputField{
			meta = { localKey = "chatInput" },
			placeholderText = "Nachricht …",
			maxLength = 200,
			onValueChange = function(s) ask("chat", { text = s }) end,
		}
	else
		if v and v.userDataFolder then
			children[#children + 1] = text("Austauschordner: " .. v.userDataFolder .. "/"
				.. (v.exchangeDir or "(noch keiner)"), "folder")
		end
		if v and v.probeError then
			children[#children + 1] = text("Schreiben dort: " .. tostring(v.probeError), "probeErr")
		end
		if v then
			-- Zählt die "lanmp_ui"-Ereignisse, die beim Game-Script angekommen sind:
			-- bleibt das 0, erreichen auch die Knöpfe das Game-Script nicht.
			children[#children + 1] = text("Ereignisse der Leiste beim Game-Script: " .. tostring(v.uiEvents or "?"), "uiev")
		end
		children[#children + 1] = button("Diagnose", onDiag, "diagnose")
	end
	if diag then
		for _, r in ipairs(diagRows(diag)) do children[#children + 1] = r end
	end
	if v and v.warn then children[#children + 1] = text("!! " .. v.warn .. " !!", "warn") end
	if v and v.notice then children[#children + 1] = text(v.notice, "notice") end
	if v and v.exchangeError then children[#children + 1] = text("Austausch: " .. v.exchangeError, "exerr") end
	return builtin.BoxLayout{
		orientation = builtin.type.Orientation.Vertical,
		children = children,
	}
end

-- Spielleiste ---------------------------------------------------------------------

local LanmpGameBarPlugin = react.RegisterPluginRecipe(game_bar_widgets.GameBarInfoDisplayExtension,
	"LanmpGameBarPlugin", function()
		local open = react.useState(false)
		local diag = react.useState(nil)
		local v, noData = useView()
		react.onEvent(DIAG_EVENT, function(_, param) if type(param) == "table" then diag:set(param) end end)
		local toggle = button(statusLine(v, noData), function() open:set(not open:old()) end, "lanmpOpen")
		-- 0.5.25: Warnung nach einem Abgleich: die Tafel klappt von selbst auf
		if not open:old() and not (v and v.warn) then
			return builtin.BoxLayout{
				orientation = builtin.type.Orientation.Horizontal,
				children = { toggle },
			}
		end
		return builtin.BoxLayout{
			orientation = builtin.type.Orientation.Vertical,
			children = {
				toggle,
				builtin.Component{
					meta = { localKey = "lanmpPanel" },
					layout = windowContent(v, diag:old(), function()
						local d = ask("diagnose")
						if d ~= nil then diag:set(d) end
					end, noData),
				},
			},
		}
	end)

-- Eine Lua-Datei, auf die mit "datei.script@funktion" verwiesen wird, muss
-- data() definieren und die Tabelle daraus zurückgeben (Teal-Dateien geben
-- sie direkt zurück).
function data()
	return {
		LanmpGameBarPlugin = LanmpGameBarPlugin,
	}
end
