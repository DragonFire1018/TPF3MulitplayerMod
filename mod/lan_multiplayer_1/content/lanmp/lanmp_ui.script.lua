-- Oberfläche der LAN-Multiplayer-Mod im React-Stil der TF3-GUI.
--
--   LanmpGameBarPlugin  Plugin für "::GameBarInfoDisplayExtension" (Spielleiste):
--                       Kurzstatus und Knopf zum Öffnen des Fensters.
--   LanmpWindowPlugin   Plugin für "::ModEntryPointExtension" (Spielansicht):
--                       Fenster (fensterartige Tafel) mit Mitspielern, Status,
--                       Lobby-Knöpfen und Chat.
--
-- Die Daten kommen vom Game-Script (lan_multiplayer.script), abgefragt mit
-- api.gui.fireGuiScriptEvent("lanmp_ui", "view") – laut Referenz kann ein
-- guiHandleEvent darauf einen Wert zurückgeben. Knöpfe schicken ebenso
-- "lanmp_ui"-Ereignisse (ready, start, resync, chat, jump, follow, diagnose,
-- dettest).

local react = ug_require "::/gui/main/react.lua"
local builtin = ug_require "::/gui/main/builtin.lua"
local game_bar_widgets = ug_require "::/gui/game_bar/game_bar_widgets.tl"
local mod_entry_point = ug_require "::/gui/main/mod_entry_point.tl"

local TOGGLE_EVENT = "lanmpToggleWindow"

local function ask(name, param)
	local ok, res = pcall(api.gui.fireGuiScriptEvent, "lanmp_ui", name, param)
	if ok then return res end
	return nil
end

local function useView()
	local view = react.useState(ask("view"))
	react.onStepTimer(function() view:set(ask("view")) end, 0.5)
	return view:old()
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

local function statusLine(v)
	if not v then return "LAN-MP: lädt …" end
	if not v.bridge then return "LAN-MP: Bridge nicht verbunden" end
	if not v.started then return "LAN-MP: verbinde …" end
	if not v.lobbyStarted then return "LAN-MP: Lobby" end
	if not v.active then return "LAN-MP: Karte wird abgeglichen" end
	local ok = v.syncInfo and v.syncInfo.ok
	return "LAN-MP: " .. tostring(#(v.players or {})) .. " Spieler" .. (ok == false and " · Abweichung!" or "")
end

-- Spielleiste ---------------------------------------------------------------------

local LanmpGameBarPlugin = react.RegisterPluginRecipe(game_bar_widgets.GameBarInfoDisplayExtension,
	"LanmpGameBarPlugin", function()
		local v = useView()
		return builtin.BoxLayout{
			orientation = builtin.type.Orientation.Horizontal,
			children = {
				button(statusLine(v), function() api.gui.fireReactEvent(TOGGLE_EVENT, nil) end, "lanmpOpen"),
			},
		}
	end)

-- Fenster -------------------------------------------------------------------------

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

local function windowContent(v, diag, onDiag)
	local children = { text(statusLine(v), "status") }
	if v and v.bridge then
		children[#children + 1] = text((v.company or "Gemeinsames Unternehmen") .. "   Kasse: " .. money(v.money) ..
			"   Fahrzeuge: " .. tostring(v.vehicles or 0), "company")
		children[#children + 1] = text("Rolle: " .. (v.role == "host" and "Gastgeber" or "Mitspieler") ..
			"   Takt: " .. tostring(v.sync or "–") ..
			"   Tempo: " .. (v.speed == 0 and "Pause" or (tostring(v.speed or 1) .. "x")), "info")
		if v.syncInfo then
			children[#children + 1] = text(v.syncInfo.ok == false and "Prüfsumme: Abweichung erkannt"
				or "Prüfsumme: synchron", "sync")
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
		if v.role == "host" and v.lobbyStarted then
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
			children[#children + 1] = text("Austauschordner: " .. v.userDataFolder .. "/lanmp", "folder")
		end
		children[#children + 1] = button("Diagnose", onDiag, "diagnose")
	end
	if diag then
		for _, r in ipairs(diagRows(diag)) do children[#children + 1] = r end
	end
	if v and v.notice then children[#children + 1] = text(v.notice, "notice") end
	if v and v.exchangeError then children[#children + 1] = text("Austausch: " .. v.exchangeError, "exerr") end
	return builtin.BoxLayout{
		orientation = builtin.type.Orientation.Vertical,
		children = children,
	}
end

-- Ein Plugin am "::ModEntryPointExtension" wird als bildschirmfüllendes
-- FloatingLayoutChild in die Spieloberfläche gesetzt und muss deshalb immer
-- ein Layout liefern (nicht nil, kein Window: "Recipe child must be a
-- layout"). Echte Fenster öffnet das Spiel über den Fenster-Container
-- (gameCtx.windowContainer), den ein Plugin ohne Parameter nicht erreicht.
-- Das Fenster ist deshalb ein Component mit der Stilklasse
-- "fake-builtin-window" – so zeigt auch das Spiel selbst die Legende der
-- Kartenansichten fensterartig an (layer_react_util.LayerLegendFakeWindow).
local function panel(v, diag, onDiag, onClose)
	return builtin.Component{
		meta = { class = "fake-builtin-window" },
		layout = builtin.BoxLayout{
			orientation = builtin.type.Orientation.Vertical,
			children = {
				row({ text("LAN Multiplayer", "title"), button("Schließen", onClose, "close") }, "titlebar"),
				windowContent(v, diag, onDiag),
			},
		},
	}
end

local LanmpWindowPlugin = react.RegisterPluginRecipe(mod_entry_point.ModEntryPointExtension,
	"LanmpWindowPlugin", function()
		local open = react.useState(false)
		local diag = react.useState(nil)
		react.onEvent(TOGGLE_EVENT, function() open:set(not open:old()) end)
		local v = useView()
		local children = {}
		if open:old() then
			children[1] = builtin.FloatingLayoutChild{
				h = 1, v = 0.2, localKey = "lanmpPanel",
				item = panel(v, diag:old(), function() diag:set(ask("diagnose")) end,
					function() open:set(false) end),
			}
		end
		return builtin.FloatingLayout{ id = "lanmp.window", children = children }
	end)

-- Eine Lua-Datei, auf die mit "datei.script@funktion" verwiesen wird, muss
-- data() definieren und die Tabelle daraus zurückgeben (Teal-Dateien geben
-- sie direkt zurück).
function data()
	return {
		LanmpGameBarPlugin = LanmpGameBarPlugin,
		LanmpWindowPlugin = LanmpWindowPlugin,
	}
end
