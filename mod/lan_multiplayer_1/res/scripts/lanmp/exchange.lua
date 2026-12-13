-- Datei-Austausch zwischen Mod (Lua, im Spiel) und Bridge (Python, außerhalb).
--
-- Die Lua-Umgebung des Spiels hat keine Netzwerk-Sockets. Deshalb schreibt die
-- Mod ihre Nachrichten zeilenweise (JSON Lines) in eine Datei, die die Bridge
-- liest und über das LAN verschickt – und umgekehrt.
--
--   <dir>/status.json              von der Bridge geschrieben (Rolle, Spieler, Epoche)
--   <dir>/inbox_<epoche>.jsonl     Bridge -> Mod (nur anhängen)
--   <dir>/outbox_<epoche>.jsonl    Mod -> Bridge (nur anhängen)
--
-- Jede Bridge-Sitzung hat eine neue "Epoche"; dadurch gibt es nie zwei
-- Schreiber auf dieselbe Datei und kein Abschneiden während des Lesens.

local json = require "lanmp/json"

local Exchange = {}
Exchange.__index = Exchange

function Exchange.new(dir, fs)
  local self = setmetatable({}, Exchange)
  self.dir = dir
  self.fs = fs or io
  self.epoch = nil
  self.status = nil
  self.inOffset = 0
  self.partial = ""
  self.outQueue = {}
  self.lastStatusRead = -1
  self.statusInterval = 0.5
  self.errors = 0
  self.lastError = nil
  return self
end

function Exchange:path(name)
  return self.dir .. "/" .. name
end

function Exchange:readFile(path)
  local f = self.fs.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

-- Liest status.json (höchstens alle statusInterval Sekunden).
-- Gibt true zurück, wenn eine NEUE Epoche begonnen hat.
function Exchange:refreshStatus(now)
  if self.lastStatusRead >= 0 and now - self.lastStatusRead < self.statusInterval then
    return false
  end
  self.lastStatusRead = now
  local data = self:readFile(self:path("status.json"))
  if not data or data == "" then
    self.status = nil
    return false
  end
  local st = json.tryDecode(data)
  if type(st) ~= "table" or not st.epoch then return false end
  self.status = st
  if st.epoch ~= self.epoch then
    local first = self.epoch == nil
    self.epoch = tostring(st.epoch)
    self.inOffset = 0
    self.partial = ""
    -- Wurde die Mod (neu) gestartet, während die Bridge schon lief (z.B. nach
    -- dem Laden eines Spielstands), sind ältere Nachrichten veraltet: am Ende
    -- der Inbox beginnen. Die Bridge schickt nach unserem "hello" alles
    -- Nötige erneut.
    if first then
      local f = self.fs.open(self:path("inbox_" .. self.epoch .. ".jsonl"), "rb")
      if f then
        self.inOffset = f:seek("end") or 0
        f:close()
      end
    end
    return true
  end
  return false
end

-- Ist die Bridge aktiv? (Sie schreibt ihren Status regelmäßig mit Zeitstempel.)
function Exchange:bridgeAlive(wallClock)
  if not self.status then return false end
  if wallClock and self.status.ts then
    return math.abs(wallClock - self.status.ts) < 10
  end
  return true
end

-- Neue Nachrichten aus der Inbox lesen (nur vollständige Zeilen).
function Exchange:receive()
  if not self.epoch then return {} end
  local f = self.fs.open(self:path("inbox_" .. self.epoch .. ".jsonl"), "rb")
  if not f then return {} end
  f:seek("set", self.inOffset)
  local chunk = f:read("*a") or ""
  f:close()
  if chunk == "" then return {} end
  self.inOffset = self.inOffset + #chunk
  local data = self.partial .. chunk
  local msgs = {}
  local start = 1
  while true do
    local nl = data:find("\n", start, true)
    if not nl then break end
    local line = data:sub(start, nl - 1)
    start = nl + 1
    if line:match("%S") then
      local msg, err = json.tryDecode(line)
      if type(msg) == "table" then
        msgs[#msgs + 1] = msg
      else
        self.errors = self.errors + 1
        self.lastError = err
      end
    end
  end
  self.partial = data:sub(start)
  return msgs
end

function Exchange:send(msg)
  self.outQueue[#self.outQueue + 1] = msg
end

-- Puffer in die Outbox schreiben. Ohne Epoche (Bridge läuft nicht) wird
-- nur Echtzeit-Kram verworfen; Weltänderungen bleiben gepuffert.
function Exchange:flush()
  if #self.outQueue == 0 then return true end
  if not self.epoch then
    local keep = {}
    for _, m in ipairs(self.outQueue) do
      if m.t == "op" or m.t == "applyResult" then keep[#keep + 1] = m end
    end
    self.outQueue = keep
    return false
  end
  local lines = {}
  for i, m in ipairs(self.outQueue) do
    local ok, s = pcall(json.encode, m)
    if ok then lines[#lines + 1] = s end
  end
  local f = self.fs.open(self:path("outbox_" .. self.epoch .. ".jsonl"), "ab")
  if not f then
    self.errors = self.errors + 1
    self.lastError = "Outbox nicht beschreibbar: " .. self:path("outbox_" .. self.epoch .. ".jsonl")
    return false
  end
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
  self.outQueue = {}
  return true
end

-- Prüft, ob das Austauschverzeichnis beschreibbar ist (für die Diagnose).
function Exchange:selfTest()
  local p = self:path("mod_selftest.txt")
  local f = self.fs.open(p, "wb")
  if not f then return false, "Kann nicht schreiben: " .. p end
  f:write("ok")
  f:close()
  local data = self:readFile(p)
  if data ~= "ok" then return false, "Kann nicht lesen: " .. p end
  return true
end

return Exchange
