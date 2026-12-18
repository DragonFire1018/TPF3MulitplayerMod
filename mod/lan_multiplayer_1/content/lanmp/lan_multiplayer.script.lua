-- Game-Script der LAN-Multiplayer-Mod (GameScriptWithGui).
--
-- Engine-Zustand (update/handleEvent): speichert die persistenten Daten
-- der Mod (NID-Zuordnung, Firmenkassen, Sitzungs-Token) mit state:set() im
-- Spielstand. Die GUI-Seite schickt sie als Script-Event "lanmpPersist".
-- Im Gleichtakt führt er außerdem die Aktionen der Mitspieler genau zu ihrer
-- Spielzeit aus und misst die Prüfungen (engine_exec.lua, Ereignis
-- "lanmpExec"); die Ergebnisse stehen in state.exec.
--
-- GUI-Zustand (guiUpdate/guiHandleEvent): hier läuft die eigentliche Mod
-- (Session), weil dort Befehle mit Rückmeldung gesendet, Bauwerkzeug-
-- Ereignisse ("builder.proposalApply") empfangen und Kamera/Maus gelesen
-- werden. Die Oberfläche (lanmp_ui.script) bekommt ihre Daten auf zwei Wegen:
-- sie fragt per api.gui.fireGuiScriptEvent("lanmp_ui", "view") hier nach, und
-- dieses Skript schickt sie ihr zusätzlich alle 0,5 s per
-- api.gui.fireReactEvent("lanmpView", …). Im Spiel (v0.5.4) kam über den
-- ersten Weg nichts an ("LAN-MP: lädt"); welcher Weg trägt, zeigt die Tafel.

local Session = require "/lanmp/session.lua"
local GameApi = require "/lanmp/game_api.lua"
local Exchange = require "/lanmp/exchange.lua"
local Determinism = require "/lanmp/determinism.lua"
local EngineExec = require "/lanmp/engine_exec.lua"

local session = nil
local disabled = false
local firstGuiUpdate = nil
local VIEW_EVENT = "lanmpView"     -- Daten für die Spielleiste (react.onEvent)
local DIAG_EVENT = "lanmpDiag"     -- Ergebnis des Diagnose-Knopfs
local PUSH_INTERVAL = 0.5
local lastPush = nil
local uiEvents = 0                 -- angekommene "lanmp_ui"-Ereignisse der Oberfläche

local function copy(t)
	if type(t) ~= "table" then return t end
	local r = {}
	for k, v in pairs(t) do r[k] = copy(v) end
	return r
end

-- Lese-Zugriff auf den Zustand des Skripts. Das Spiel gibt ihn nur für den
-- laufenden Aufruf von guiUpdate/guiHandleEvent; danach ist er ungültig.
-- 0.5.14 hat ihn aus dem ersten Bild aufbewahrt und im Gleichtakt später
-- benutzt – das Spiel stürzte eine Sekunde nach "Gleichtakt beginnt" ab.
local curRO = nil

local function createSession(stateRO)
	local persisted = nil
	local ok, st = pcall(function() return stateRO:get() end)
	if ok and type(st) == "table" then persisted = st.lanmp end
	session = Session.new({
		api = GameApi,
		backend = Exchange.appBackend(),
		store = copy(persisted or {}),
		config = {},
	})
	session.readEngine = function()
		if curRO == nil then return nil end
		return curRO:get()
	end
	-- Klappt das Schreiben in keinen Austauschordner (siehe Exchange.DIRS),
	-- meldet writeProbe das und versucht es in Session:tick alle paar Sekunden erneut.
	if session:writeProbe() then
		local okTest, err = session.ex:selfTest()
		if not okTest then session:log("Austausch über app.saveUserdata gestört: " .. tostring(err)) end
	end
	local folder = tostring(session.userDataFolder or "?"):gsub("[/\\]+$", "")
	local names = {}
	for _, d in ipairs(Exchange.DIRS) do names[#names + 1] = d.dir end
	session:log("Mod " .. Session.VERSION .. " geladen, Austauschordner: " .. folder .. "/"
		.. (session.ex:dir() or ("(noch keiner: " .. table.concat(names, ", ") .. ")")))
end

-- Befehle der Oberfläche
local uiActions = {
	view = function(param) return session:viewModel(GameApi.clock()) end,
	ready = function() session:toggleReady() end,
	start = function() session:requestStart() end,
	resync = function() session:requestResync() end,
	chat = function(param) session:sendChat(param and param.text) end,
	jump = function(param) session:jumpTo(param and param.pid) end,
	follow = function(param) session:toggleFollow(param and param.pid) end,
	diagnose = function() return GameApi.diagnose() end,
	dettest = function() session:requestDettest() end,
	speed = function(param) session:requestSpeed(param and param.speed, GameApi.clock()) end,
}

local function currentView(now)
	local v
	if session == nil then
		v = { bridge = false, starting = not disabled, failed = disabled }
	else
		v = session:viewModel(now)
	end
	v.uiEvents = uiEvents
	return v
end

-- Daten an die Spielleiste schicken (unabhängig davon, ob deren Abfrage
-- über fireGuiScriptEvent eine Antwort bekommt)
local function pushView(now)
	if lastPush ~= nil and now - lastPush < PUSH_INTERVAL then return end
	lastPush = now
	local ok, v = pcall(currentView, now)
	if ok then GameApi.pushUi(VIEW_EVENT, v) end
end

local script = {}

-- Gleichlauf-Hilfen (determinism.lua): einmal je Lua-Zustand der Simulation,
-- beim ersten update() nach dem Laden, nach den Flags im Spielstand. So gelten
-- sie auf allen PCs ab demselben Schritt (alle laden denselben Spielstand).
local detChecked = false
local function simGameTime()
	return api.engine.getComponent(api.engine.util.getWorld(), api.type.ComponentType.GAME_TIME).gameTime
end
local function installDeterminism(state)
	detChecked = true
	local ok, st = pcall(function() return state:get() end)
	local lan = ok and type(st) == "table" and type(st.lanmp) == "table" and st.lanmp or nil
	if not (lan and lan.stepMode) then return end
	local okI, err = pcall(Determinism.install, _G, {
		random = lan.detRandom ~= false,
		-- 0.5.27: sortiert und Stadtbewertung standardmäßig an (Städte)
		order = lan.detOrder ~= false,
		towns = lan.detTowns ~= false,
		gameTime = simGameTime,
		log = function(msg) GameApi.log("[LAN-MP] " .. msg) end,
	})
	if not okI then GameApi.log("[LAN-MP] Gleichlauf-Hilfen nicht möglich: " .. tostring(err)) end
end

-- Simulationsteil des Gleichtakts (engine_exec.lua). Die Simulation hat
-- mehrere Lua-Zustände; was bleiben muss, steht deshalb im Zustand des
-- Skripts (state.exec), nicht in Lua-Variablen.
local subscribed = false
local function engineLog(msg) GameApi.log("[LAN-MP] " .. msg) end
local EXEC_OPTS = { api = GameApi, log = engineLog }

local function stateIO(state)
	return function() return state:get() end, function(t) state:set(t) end
end

function script.update(userParams, state, dt)
	if not detChecked then installDeterminism(state) end
	if Determinism.randomInstalled then
		-- eingebauten Generator je Schritt aus der Spielzeit neu starten
		local okT, t = pcall(simGameTime)
		if okT then Determinism.stepReseed(t) end
	end
	if not subscribed then
		-- mehrfaches Abonnieren ist erlaubt (das Spiel selbst abonniert
		-- Ereignisse in jedem update, siehe guides/scripting)
		subscribed = true
		state:subscribeToEvent("lanmpPersist")
		state:subscribeToEvent("lanmpExec")
	end
	local get, set = stateIO(state)
	local okGt, gt = pcall(simGameTime)
	if not okGt then return end
	local ok, err = pcall(EngineExec.updateState, EXEC_OPTS, get, set, gt)
	if not ok then engineLog("Gleichtakt (Simulation): Fehler " .. tostring(err)) end
end

function script.handleEvent(userParams, state, src, id, name, param)
	if id ~= "lanmp" then return end
	if name == "lanmpPersist" and type(param) == "table" then
		-- state:set() ersetzt den ganzen Zustand: lesen, Mod-Daten tauschen, schreiben
		local ok, st = pcall(function() return state:get() end)
		st = (ok and type(st) == "table") and st or {}
		st.version = st.version or 1
		st.lanmp = param
		state:set(st)
	elseif name == "lanmpExec" and type(param) == "table" then
		local get, set = stateIO(state)
		local okGt, gt = pcall(simGameTime)
		local ok, err = pcall(EngineExec.eventState, EXEC_OPTS, get, set, param, okGt and gt or 0)
		if not ok then engineLog("Gleichtakt (Simulation): Ereignis fehlgeschlagen: " .. tostring(err)) end
	end
end

local function guiUpdate(userParams, stateRO, guiState)
	local now = GameApi.clock()
	pushView(now)
	if disabled then return end
	if session == nil then
		if firstGuiUpdate == nil then
			-- Determinismus-Test oder Schritt-Lockstep im Spielstand: sofort
			-- anhalten, nicht erst nach dem Start der Sitzung (siehe Session.new)
			pcall(function()
				local st = stateRO:get()
				if type(st) == "table" and type(st.lanmp) == "table" and (st.lanmp.dettest or st.lanmp.stepMode) then
					GameApi.setGameSpeed(0)
				end
			end)
		end
		-- kurz warten, bis das Spiel nach dem Laden bereit ist
		firstGuiUpdate = firstGuiUpdate or now
		if now - firstGuiUpdate < 2 then return end
		local ok, err = pcall(createSession, stateRO)
		if not ok then
			GameApi.log("[LAN-MP] Start fehlgeschlagen: " .. tostring(err))
			disabled = true
			return
		end
	end
	local ok, err = pcall(session.tick, session, now, GameApi.wallClock())
	if not ok then GameApi.log("[LAN-MP] Fehler: " .. tostring(err)) end
end

function script.guiUpdate(userParams, stateRO, guiState)
	curRO = stateRO
	local ok, err = pcall(guiUpdate, userParams, stateRO, guiState)
	curRO = nil
	if not ok then GameApi.log("[LAN-MP] Fehler: " .. tostring(err)) end
end

-- 0.5.26: Im Spiel (0.5.24) kam hier kein einziges Ereignis bei der Sitzung
-- an (kein "Gleichtakt: Eingabe …" im Log, Bauten nur über den Kamera-Scan).
-- Darum stehen die ersten Ereignisse jeder Art im Spiel-Log, und Fehler der
-- Sitzung beim Verarbeiten werden nicht mehr verschluckt.
local evSeen, evCount, evErrors = {}, 0, 0
local function noteEvent(id, name)
	local key = tostring(id) .. "/" .. tostring(name)
	if evSeen[key] or evCount >= 60 then return end
	evSeen[key] = true
	evCount = evCount + 1
	GameApi.log("[LAN-MP] Ereignis " .. key .. (session and "" or " (noch keine Sitzung)"))
end

-- 0.5.28: Zahl der Aufrufe (geht mit step_trace an die Bridge): Im Spiel-Log
-- von 0.5.26 stand keine einzige "Ereignis"-Zeile – hier ist belegt, ob das
-- Spiel diese Funktion überhaupt aufruft.
local guiEventCalls = 0
local function guiHandleEvent(userParams, stateRO, guiState, src, id, name, param)
	guiEventCalls = guiEventCalls + 1
	if session then session.guiEventCalls = guiEventCalls end
	pcall(noteEvent, id, name)
	if id == "lanmp_ui" then
		local action = uiActions[name]
		if not action then return nil end
		uiEvents = uiEvents + 1
		if uiEvents == 1 then GameApi.log("[LAN-MP] Oberfläche erreicht das Game-Script (erstes lanmp_ui-Ereignis: " .. tostring(name) .. ")") end
		if name == "view" then
			local ok, v = pcall(currentView, GameApi.clock())
			return ok and v or nil
		end
		if name == "diagnose" then
			local ok, res = pcall(action, param)
			if ok then GameApi.pushUi(DIAG_EVENT, res); return res end
			return nil
		end
		if session == nil then return nil end
		local ok, res = pcall(action, param)
		if ok then return res end
		GameApi.log("[LAN-MP] UI-Fehler: " .. tostring(res))
		return nil
	end
	if session then
		local ok, err = pcall(session.onGuiEvent, session, id, name, param, GameApi.clock())
		if not ok and evErrors < 20 then
			evErrors = evErrors + 1
			GameApi.log("[LAN-MP] Fehler bei Ereignis " .. tostring(id) .. "/" .. tostring(name) .. ": " .. tostring(err))
		end
	end
end

function script.guiHandleEvent(userParams, stateRO, guiState, src, id, name, param)
	curRO = stateRO
	local ok, res = pcall(guiHandleEvent, userParams, stateRO, guiState, src, id, name, param)
	curRO = nil
	if ok then return res end
	GameApi.log("[LAN-MP] Fehler: " .. tostring(res))
	return nil
end

-- Verweis aus der .gs.lua: "lan_multiplayer.script@guiUpdate" usw. Eine
-- Lua-Datei muss dafür data() definieren und die Tabelle daraus zurückgeben.
function data()
	return script
end
