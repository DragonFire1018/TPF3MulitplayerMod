-- Game-Script der LAN-Multiplayer-Mod (GameScriptWithGui).
--
-- Engine-Zustand (update/handleEvent): speichert nur die persistenten Daten
-- der Mod (NID-Zuordnung, Firmenkassen, Sitzungs-Token) mit state:set() im
-- Spielstand. Die GUI-Seite schickt sie als Script-Event "lanmpPersist".
--
-- GUI-Zustand (guiUpdate/guiHandleEvent): hier läuft die eigentliche Mod
-- (Session), weil dort Befehle mit Rückmeldung gesendet, Bauwerkzeug-
-- Ereignisse ("builder.proposalApply") empfangen und Kamera/Maus gelesen
-- werden. Die Oberfläche (lanmp_ui.script) fragt ihre Daten per
-- api.gui.fireGuiScriptEvent("lanmp_ui", …) hier ab.

local Session = require "/lanmp/session.lua"
local GameApi = require "/lanmp/game_api.lua"
local Exchange = require "/lanmp/exchange.lua"

local session = nil
local disabled = false
local firstGuiUpdate = nil

local function copy(t)
	if type(t) ~= "table" then return t end
	local r = {}
	for k, v in pairs(t) do r[k] = copy(v) end
	return r
end

local function createSession(stateRO)
	local persisted = nil
	local ok, st = pcall(function() return stateRO:get() end)
	if ok and type(st) == "table" then persisted = st.lanmp end
	session = Session.new({
		api = GameApi,
		backend = Exchange.appBackend(),
		store = copy(persisted or {}),
		config = { startCapital = 5000000 },
	})
	local okTest, err = session.ex:selfTest()
	if not okTest then session:log("Austausch über app.saveUserdata gestört: " .. tostring(err)) end
	session:writeProbe()
	session:log("Mod geladen, Austausch im Userdata-Ordner: " .. tostring(session.userDataFolder) .. "/lanmp")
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
}

local script = {}

function script.update(userParams, state, dt)
	if not state:hasEventSubscriptions() then
		state:subscribeToEvent("lanmpPersist")
	end
end

function script.handleEvent(userParams, state, src, id, name, param)
	if id == "lanmp" and name == "lanmpPersist" and type(param) == "table" then
		state:set({ version = 1, lanmp = param })
	end
end

function script.guiUpdate(userParams, stateRO, guiState)
	if disabled then return end
	local now = GameApi.clock()
	if session == nil then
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

function script.guiHandleEvent(userParams, stateRO, guiState, src, id, name, param)
	if id == "lanmp_ui" then
		local action = uiActions[name]
		if not action then return nil end
		if session == nil then return name == "view" and { bridge = false, starting = not disabled } or nil end
		local ok, res = pcall(action, param)
		if ok then return res end
		GameApi.log("[LAN-MP] UI-Fehler: " .. tostring(res))
		return nil
	end
	if session then
		pcall(session.onGuiEvent, session, id, name, param, GameApi.clock())
	end
end

return script
