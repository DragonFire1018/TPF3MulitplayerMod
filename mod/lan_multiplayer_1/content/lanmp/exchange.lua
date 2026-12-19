-- Austausch zwischen Mod (im Spiel) und Bridge (Python, außerhalb).
--
-- Die Mod darf nur die offizielle Skript-API benutzen. Dateien schreibt und
-- liest sie deshalb ausschließlich mit den Userdata-Funktionen von "app":
--
--   app.saveUserdata(directory, fileName, table)   "Saves a custom table as lua file"
--   app.loadUserdata(directory, fileName) -> table
--   app.removeUserdata(directory, fileName)
--
-- Alle Dateien liegen in einem Unterordner des Userdata-Ordners
-- (app.getUserDataFolder()). Welche Ordner app.saveUserdata annimmt, sagt die
-- Referenz nicht ("a folder in the userdata directory"). Im Spiel (0.5.5)
-- meldete es für "lanmp" auch dann "The directory you trying to access is
-- not available or invalid", als der Ordner schon existierte. Die Mod
-- probiert deshalb der Reihe nach (Exchange.DIRS):
--
--   lanmp                          eigener Ordner (legt die Bridge an)
--   mods/lan_multiplayer_1/lanmp   bringt die Mod selbst mit
--   mod_presets                    Ordner des Spiels für Mod-Voreinstellungen
--                                  (dafür ist saveUserdata gedacht); Dateien
--                                  dort mit Präfix "lanmp_"
--
-- und bleibt beim ersten, in den sie schreiben kann. Welcher das ist, steht
-- in "probe"; die Bridge schaut in alle und folgt der frischesten probe.
-- Inhalt jeder Datei ist eine Tabelle, deren Feld "json" die eigentlichen
-- Nachrichten als JSON-Text enthält:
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
Exchange.DIRS = {
  { dir = "lanmp", prefix = "" },
  { dir = "mods/lan_multiplayer_1/lanmp", prefix = "" },
  { dir = "mod_presets", prefix = "lanmp_" },
}

-- Userdata-Zugriff über app. dirs: Liste wie Exchange.DIRS (Standard) oder
-- ein einzelner Ordnername. Bis das erste Schreiben klappt, ist kein Ordner
-- gewählt: save() probiert dann alle und meldet bei Misserfolg die Fehler
-- aller Ordner. backend.dir() nennt den gewählten Ordner (oder nil).
function Exchange.appBackend(dirs)
  if type(dirs) == "string" then dirs = { { dir = dirs, prefix = "" } } end
  dirs = dirs or Exchange.DIRS
  local chosen = #dirs == 1 and dirs[1] or nil
  local b = {}
  function b.dir() return chosen and chosen.dir or nil end
  function b.save(name, tbl)
    if chosen then return app.saveUserdata(chosen.dir, chosen.prefix .. name, tbl) end
    local errs = {}
    for _, d in ipairs(dirs) do
      local ok, err = pcall(app.saveUserdata, d.dir, d.prefix .. name, tbl)
      if ok then chosen = d; return end
      errs[#errs + 1] = d.dir .. ": " .. tostring(err)
    end
    error(table.concat(errs, " | "), 0)
  end
  function b.load(name)
    if not chosen then return nil end
    local ok, t = pcall(app.loadUserdata, chosen.dir, chosen.prefix .. name)
    if ok and type(t) == "table" then return t end
    return nil
  end
  function b.remove(name)
    if chosen then pcall(app.removeUserdata, chosen.dir, chosen.prefix .. name) end
  end
  return b
end

-- Gewählter Austauschordner (relativ zum Userdata-Ordner) oder nil
function Exchange:dir()
  return self.backend.dir and self.backend.dir() or nil
end

Exchange.STATUS_KEEP = 5      -- s: so lange gilt der letzte Status, wenn das Lesen fehlschlägt

function Exchange.new(backend, instance)
  local self = setmetatable({}, Exchange)
  self.backend = backend
  self.inst = instance or "0"
  self.epoch = nil
  self.status = nil
  self.statusAt = nil         -- Zeitpunkt (now) des letzten gelesenen Status
  self.statusMisses = 0       -- Lesefehler, bei denen der alte Status blieb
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

-- Adler-32 (wie zlib.adler32 der Bridge) ohne Bit-Operationen (Lua 5.1)
local function adler32(s)
  local a, b = 1, 0
  local n, i = #s, 1
  while i <= n do
    local j = math.min(i + 3999, n)   -- 4000 Zeichen: a, b bleiben weit unter 2^53
    local bytes = { s:byte(i, j) }
    for k = 1, #bytes do
      a = a + bytes[k]
      b = b + a
    end
    a, b = a % 65521, b % 65521
    i = j + 1
  end
  return b * 65536 + a
end
Exchange.adler32 = adler32

-- Statusdatei (0.5.30): Die Bridge überschreibt sie an Ort und Stelle, statt
-- sie zu ersetzen (das Ersetzen sperrte die Datei unter Windows: „Permission
-- denied“). Ein Lesen während des Schreibens kann einen Mischstand liefern;
-- die Prüfsumme ck erkennt ihn. Ohne ck (ältere Bridge, Tests): wie bisher.
local function decodeStatus(t)
  if type(t) ~= "table" or type(t.json) ~= "string" then return nil end
  if t.ck ~= nil and tonumber(t.ck) ~= adler32(t.json) then return nil, "ck" end
  return json.tryDecode(t.json)
end

-- Kennung für die Bridge: daran erkennt sie den Austauschordner und das
-- Dateiformat von app.saveUserdata.
function Exchange:writeProbe(info)
  info = info or {}
  local before = self:dir()
  info.exchangeDir = before
  local ok, err = pcall(self.backend.save, "probe",
    { lanmp = "probe", inst = self.inst, json = json.encode(info) })
  -- der Ordner steht erst nach dem ersten Schreiben fest: nachtragen
  if ok and not before and self:dir() then
    info.exchangeDir = self:dir()
    ok, err = pcall(self.backend.save, "probe",
      { lanmp = "probe", inst = self.inst, json = json.encode(info) })
  end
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
  local okLoad, raw = pcall(self.backend.load, "status")
  local st
  if okLoad and type(raw) == "table" and raw.ck ~= nil and raw.ck == self.statusCk
      and self.status and raw.json == self.statusRaw then
    st = self.status                    -- unverändert: nicht neu prüfen und entschlüsseln
  else
    local why
    st, why = decodeStatus(okLoad and raw or nil)
    if why == "ck" then self.statusTorn = (self.statusTorn or 0) + 1 end
    if type(st) == "table" and st.epoch and type(raw) == "table" then
      self.statusCk, self.statusRaw = raw.ck, raw.json
    end
  end
  if type(st) ~= "table" or not st.epoch then
    -- Die Bridge ersetzt die Datei jede Sekunde. Liest das Spiel genau in
    -- diesem Moment, kommt nichts oder nur ein Teil an. Im Lockstep wird bis
    -- zu 50-mal pro Sekunde gelesen: Ein einzelner Fehlversuch darf den
    -- Status nicht löschen (0.5.15: die Mod hielt den Lockstep dann für aus,
    -- verwarf ihre Epoche, und alle luden die Karte neu).
    if self.status and self.statusAt and now - self.statusAt < Exchange.STATUS_KEEP then
      self.statusMisses = self.statusMisses + 1
      return false
    end
    self.status = nil
    return false
  end
  self.status = st
  self.statusAt = now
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
