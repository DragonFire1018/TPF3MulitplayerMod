-- Game-Script der LAN-Multiplayer-Mod.
--
-- Engine-Zustand: speichert nur die persistenten Daten der Mod (NID-Zuordnung,
-- Firmenkassen, Sitzungs-Token) im Spielstand.
-- GUI-Zustand: hier läuft die eigentliche Mod (Session), weil dort Befehle
-- mit Rückmeldung (Callback) gesendet und Ereignisse der Bauwerkzeuge
-- empfangen werden können.

local persisted = nil
local session = nil
local firstGuiUpdate = nil
local disabled = false

-- TF3 bietet einen Zustand mit state:get()/state:set(); TF2 nutzt save/load.
local function stateApi()
  local ok, s = pcall(function() return state end)
  if ok and s ~= nil and (type(s) == "table" or type(s) == "userdata") then
    local hasGet = pcall(function() return s.get ~= nil and s.set ~= nil end)
    if hasGet and s.get and s.set then return s end
  end
  return nil
end

local function engineStore(data)
  persisted = data
  local st = stateApi()
  if st then pcall(function() st:set({ lanmp = data }) end) end
end

local function readPersisted()
  local st = stateApi()
  if st then
    local ok, v = pcall(function() return st:get() end)
    if ok and type(v) == "table" and v.lanmp then return v.lanmp end
  end
  return persisted
end

local function copy(t)
  if type(t) ~= "table" then return t end
  local r = {}
  for k, v in pairs(t) do r[k] = copy(v) end
  return r
end

local function createSession()
  local api_ = require "lanmp/game_api"
  local Session = require "lanmp/session"
  local UI = require "lanmp/ui"
  local dir = (api_.getModDir() or ".") .. "/exchange"
  session = Session.new({
    api = api_, fs = io, dir = dir,
    store = copy(readPersisted() or {}),
    config = { startCapital = 5000000 },
  })
  session.ui = UI.new(session)
  local ok, err = session.ex:selfTest()
  if not ok then session:log("Austauschordner-Problem: " .. tostring(err)) end
  session:log("Mod geladen, Austauschordner: " .. dir)
end

function data()
  return {
    -- TF2-Stil Persistenz (Engine-Zustand)
    save = function()
      return persisted
    end,
    load = function(loaded)
      if loaded ~= nil and session == nil then persisted = loaded end
    end,

    handleEvent = function(src, id, name, param)
      if id == "__lanmp__" and name == "persist" then
        engineStore(param)
      end
    end,

    guiUpdate = function()
      if disabled then return end
      local api_ = require "lanmp/game_api"
      local now = api_.clock()
      if session == nil then
        -- kurz warten, bis der Spielstand (load) im GUI-Zustand angekommen ist
        firstGuiUpdate = firstGuiUpdate or now
        if now - firstGuiUpdate < 2 then return end
        local ok, err = pcall(createSession)
        if not ok then
          print("[LAN-MP] Start fehlgeschlagen: " .. tostring(err))
          disabled = true
          return
        end
      end
      local ok, err = pcall(session.tick, session, now, api_.wallClock())
      if not ok then print("[LAN-MP] Fehler: " .. tostring(err)) end
    end,

    guiHandleEvent = function(id, name, param)
      if session then
        local api_ = require "lanmp/game_api"
        pcall(session.onGuiEvent, session, id, name, param, api_.clock())
      end
    end,
  }
end
