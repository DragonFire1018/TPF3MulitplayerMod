-- Austausch zwischen Mod (im Spiel) und Bridge (Python, außerhalb).
--
-- Die Mod darf nur die offizielle Skript-API benutzen. Dateien schreibt und
-- liest sie deshalb ausschließlich mit den Userdata-Funktionen von "app":
--
--   app.saveUserdata(directory, fileName, table)   "Saves a custom table as lua file"
--   app.loadUserdata(directory, fileName) -> table
--   app.removeUserdata(directory, fileName)
--
-- Alle Dateien liegen im Unterordner "lanmp" des Userdata-Ordners
-- (app.getUserDataFolder()). Inhalt jeder Datei ist eine Tabelle, deren Feld
-- "json" die eigentlichen Nachrichten als JSON-Text enthält:
--
--   probe                  Mod -> Bridge: Kennung, Userdata-Ordner, Spielstandnamen
--   status                 Bridge -> Mod: Rolle, Spieler, Epoche, Zeitstempel, inSeq
--   in_<epoche>_<n>        Bridge -> Mod, fortlaufend nummeriert (n <= status.inSeq)
--   out_<instanz>_<n>      Mod -> Bridge, fortlaufend nummeriert
--
-- Die Mod löscht gelesene in_-Dateien, die Bridge gelesene out_-Dateien.
-- Jede Bridge-Sitzung hat eine neue "Epoche", jeder Mod-Start eine neue
-- "Instanz": es gibt nie zwei Schreiber auf dieselbe Datei.
--
-- backend: { save(name, tbl), load(name) -> tbl|nil, remove(name) } –
-- im Spiel die app-Funktionen (siehe Exchange.appBackend), im Test Dateien.

local json = require "/lanmp/json.lua"

local Exchange = {}
Exchange.__index = Exchange
Exchange.DIR = "lanmp"

function Exchange.appBackend(dir)
  dir = dir or Exchange.DIR
  return {
    save = function(name, tbl) app.saveUserdata(dir, name, tbl) end,
    load = function(name)
      local ok, t = pcall(app.loadUserdata, dir, name)
      if ok and type(t) == "table" then return t end
      return nil
    end,
    remove = function(name) pcall(app.removeUserdata, dir, name) end,
  }
end

function Exchange.new(backend, instance)
  local self = setmetatable({}, Exchange)
  self.backend = backend
  self.inst = instance or "0"
  self.epoch = nil
  self.status = nil
  self.inRead = 0
  self.outSeq = 0
  self.outQueue = {}
  self.lastStatusRead = -1
  self.statusInterval = 0.25
  self.lastFlush = -1
  self.flushInterval = 0.1
  self.errors = 0
  self.lastError = nil
  return self
end

local function decodeJsonField(t)
  if type(t) ~= "table" or type(t.json) ~= "string" then return nil end
  return json.tryDecode(t.json)
end

-- Kennung für die Bridge: daran erkennt sie den Austauschordner und das
-- Dateiformat von app.saveUserdata.
function Exchange:writeProbe(info)
  local ok, err = pcall(self.backend.save, "probe",
    { lanmp = "probe", inst = self.inst, json = json.encode(info or {}) })
  if not ok then
    self.errors = self.errors + 1
    self.lastError = tostring(err)
  end
  return ok, err
end

-- Prüft, ob Schreiben und Lesen funktionieren (für die Diagnose).
function Exchange:selfTest()
  local ok, err = pcall(self.backend.save, "selftest", { lanmp = "selftest", inst = self.inst })
  if not ok then return false, "Schreiben fehlgeschlagen: " .. tostring(err) end
  local t = self.backend.load("selftest")
  if type(t) ~= "table" or t.inst ~= self.inst then return false, "Lesen fehlgeschlagen" end
  self.backend.remove("selftest")
  return true
end

-- Liest den Status (höchstens alle statusInterval Sekunden).
-- Gibt true zurück, wenn eine NEUE Epoche begonnen hat.
function Exchange:refreshStatus(now)
  if self.lastStatusRead >= 0 and now - self.lastStatusRead < self.statusInterval then
    return false
  end
  self.lastStatusRead = now
  local st = decodeJsonField(self.backend.load("status"))
  if type(st) ~= "table" or not st.epoch then
    self.status = nil
    return false
  end
  self.status = st
  if tostring(st.epoch) ~= self.epoch then
    local first = self.epoch == nil
    self.epoch = tostring(st.epoch)
    -- Wurde die Mod (neu) gestartet, während die Bridge schon lief (z.B.
    -- nach dem Laden eines Spielstands), sind ältere Nachrichten veraltet:
    -- hinten anfangen. Die Bridge schickt nach unserem "hello" alles Nötige.
    if first then
      for n = 1, tonumber(st.inSeq) or 0 do self.backend.remove("in_" .. self.epoch .. "_" .. n) end
      self.inRead = tonumber(st.inSeq) or 0
    else
      self.inRead = 0
    end
    return true
  end
  return false
end

-- Ist die Bridge aktiv? (Sie schreibt den Status regelmäßig mit Zeitstempel.)
function Exchange:bridgeAlive(wallClock)
  if not self.status then return false end
  if wallClock and self.status.ts then
    return math.abs(wallClock - self.status.ts) < 10
  end
  return true
end

-- Neue Nachrichten der Bridge lesen.
function Exchange:receive()
  if not self.epoch or not self.status then return {} end
  local msgs = {}
  local target = tonumber(self.status.inSeq) or 0
  while self.inRead < target do
    local name = "in_" .. self.epoch .. "_" .. (self.inRead + 1)
    local t = self.backend.load(name)
    if t == nil then break end           -- noch nicht vollständig: nächstes Mal
    local list = decodeJsonField(t)
    if type(list) == "table" then
      for _, m in ipairs(list) do
        if type(m) == "table" then msgs[#msgs + 1] = m end
      end
    else
      self.errors = self.errors + 1
      self.lastError = "Unlesbare Nachricht " .. name
    end
    self.backend.remove(name)
    self.inRead = self.inRead + 1
  end
  return msgs
end

function Exchange:send(msg)
  self.outQueue[#self.outQueue + 1] = msg
end

-- Puffer als neue out_-Datei schreiben (höchstens alle flushInterval
-- Sekunden). Ohne Bridge wird nur Echtzeit-Kram verworfen; Weltänderungen
-- bleiben gepuffert.
function Exchange:flush(now)
  if #self.outQueue == 0 then return true end
  if not self.epoch then
    local keep = {}
    for _, m in ipairs(self.outQueue) do
      if m.t == "op" or m.t == "applyResult" then keep[#keep + 1] = m end
    end
    self.outQueue = keep
    return false
  end
  if now and self.lastFlush >= 0 and now - self.lastFlush < self.flushInterval then return true end
  self.lastFlush = now or 0
  local okEnc, text = pcall(json.encode, self.outQueue)
  if not okEnc then
    self.errors = self.errors + 1
    self.lastError = "JSON: " .. tostring(text)
    self.outQueue = {}
    return false
  end
  local seq = self.outSeq + 1
  local ok, err = pcall(self.backend.save, "out_" .. self.inst .. "_" .. seq,
    { inst = self.inst, seq = seq, json = text })
  if not ok then
    self.errors = self.errors + 1
    self.lastError = "Schreiben fehlgeschlagen: " .. tostring(err)
    return false
  end
  self.outSeq = seq
  self.outQueue = {}
  return true
end

return Exchange
