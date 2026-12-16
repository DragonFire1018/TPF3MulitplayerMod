-- Simulationsteil des Gleichtakts: läuft im Engine-Zustand des Game-Scripts
-- (update/handleEvent in lan_multiplayer.script.lua), nicht in der GUI.
--
-- Warum hier? Die TF3-Referenz (cmd.d.tl): "On the engine states, commands are
-- executed immediately and the effects are immediately noticeable. Moreover,
-- the callback function will be called immediately. On the gui and console
-- states, commands are executed in the next simulation step." Und update()
-- läuft in jedem Simulationsschritt (Missionen: "onUpdate runs every
-- simulation step"). Eine Aktion, die hier bei Spielzeit >= at ausgeführt
-- wird, passiert also auf jedem PC im selben Simulationsschritt – ohne dass
-- das Spiel dafür anhalten muss.
--
-- Die GUI-Seite (session.lua) schickt per Skript-Ereignis "lanmpExec":
--   { k = "epoch", e, checkMs }     neue Epoche (alle haben dieselbe Karte)
--   { k = "ops", e, ops = {…} }     Aktionen mit Zeitpunkt at (ms Spielzeit)
--   { k = "ack", res, chk }         bis dahin gelesene Ergebnisse (dürfen weg)
--   { k = "stop" }                  Gleichtakt aus
--
-- WICHTIG (0.5.15, im Spiel gesehen): Die Simulation hat MEHRERE Lua-Zustände
-- (das Spiel-Log zeigt dieselbe Meldung aus "Sim Pool 1" … "Sim Pool 10").
-- update() und handleEvent() eines Skripts laufen mal in diesem, mal in jenem.
-- Lua-Variablen sind also nicht verlässlich; alles, was von einem Aufruf zum
-- nächsten bleiben muss (Warteschlange, Messstand), steht im Zustand des
-- Skripts (state:get()/state:set(), wie bei den Skripten des Spiels selbst).
-- Exec ist deshalb nur eine Hülle um die Tabelle state.exec:
--   e, active          Epoche, läuft sie?
--   checkMs, nextCheck Prüfungen
--   lastGt             Spielzeit beim letzten update()
--   queue              Aktionen, noch nicht fällig
--   seq, res, checks   Ergebnisse für die GUI-Seite (mit fortlaufender id)
--   ready, stepMs, maxStep
--   fmap               NID -> lokale ID der hier angewandten Fahrzeug-/Linienaktionen
--                      (eine Linie und ihr Zug kommen oft im selben Paket)

local Fleet = require "/lanmp/fleet.lua"

local Exec = {}
Exec.__index = Exec

local MAX_KEEP = 2000        -- so viele ungelesene Einträge höchstens (falls die GUI nicht mehr liest)

-- opts: api (GameApi), log(msg); data: state.exec aus dem Spielstand (oder nil)
function Exec.new(opts, data)
  local self = setmetatable({}, Exec)
  self.api = opts.api
  self.log = opts.log or function() end
  self.out = type(data) == "table" and data or { seq = 0, res = {}, checks = {} }
  local o = self.out
  o.seq = tonumber(o.seq) or 0
  o.res = type(o.res) == "table" and o.res or {}
  o.checks = type(o.checks) == "table" and o.checks or {}
  o.queue = type(o.queue) == "table" and o.queue or {}
  o.fmap = type(o.fmap) == "table" and o.fmap or {}
  o.fmap.v = type(o.fmap.v) == "table" and o.fmap.v or {}
  o.fmap.l = type(o.fmap.l) == "table" and o.fmap.l or {}
  self.dirty = false
  return self
end

local function before(a, b)
  if a.at ~= b.at then return a.at < b.at end
  return (a.gseq or 0) < (b.gseq or 0)
end

function Exec:push(list, entry)
  local o = self.out
  o.seq = o.seq + 1
  entry.id = o.seq
  local l = o[list]
  l[#l + 1] = entry
  while #l > MAX_KEEP do table.remove(l, 1) end
  self.dirty = true
end

-- Ereignis der GUI-Seite. gt: aktuelle Spielzeit (ms)
function Exec:onEvent(p, gt)
  if type(p) ~= "table" then return end
  local o = self.out
  if p.k == "epoch" then
    if p.e == o.e and o.active then return end      -- erneut angesagt: Warteschlange behalten
    self.out = { e = p.e, active = true, checkMs = tonumber(p.checkMs), nextCheck = nil, lastGt = nil,
      queue = {}, seq = 0, res = {}, checks = {}, ready = gt, stepMs = o.stepMs, maxStep = nil,
      fmap = { v = {}, l = {} } }
    self.dirty = true
    self.log(string.format("Gleichtakt (Simulation): Epoche %s ab Spielzeit %s ms", tostring(p.e), tostring(gt)))
  elseif p.k == "ops" then
    if not o.active or p.e ~= o.e then return end
    for _, op in ipairs(p.ops or {}) do
      op.at = tonumber(op.at) or 0
      -- schon vorbei? Dann kommt sie zu spät (bei den anderen ist sie früher passiert)
      if o.lastGt and o.lastGt >= op.at and not op.all then
        op.lateArrival = o.lastGt
      end
      o.queue[#o.queue + 1] = op
    end
    table.sort(o.queue, before)
    self.dirty = true
  elseif p.k == "ack" then
    local function drop(list, upTo)
      local keep = {}
      for _, x in ipairs(o[list]) do
        if (tonumber(x.id) or 0) > (tonumber(upTo) or 0) then keep[#keep + 1] = x end
      end
      if #keep ~= #o[list] then o[list] = keep; self.dirty = true end
    end
    drop("res", p.res)
    drop("checks", p.chk)
  elseif p.k == "stop" then
    -- Ergebnisse bleiben stehen, bis die GUI-Seite sie gelesen hat
    if o.active then
      self.log(string.format("Gleichtakt (Simulation): Ende bei Spielzeit %s ms, %d Aktion(en) nicht mehr ausgeführt",
        tostring(gt), #o.queue))
    end
    o.active = false
    o.queue = {}
    self.dirty = true
  end
end

-- Lokale IDs nach dem Anwenden (für die Zuordnung der GUI-Seite)
local function fleetMapped(fleet, data)
  local m = { v = {}, l = {} }
  local kind = tostring(data.op or "")
  if data.nid then
    local k = kind:sub(1, 4) == "line" and "l" or "v"
    m[k][data.nid] = fleet:localId(k, data.nid) or false
  end
  if data.lineNid then m.l[data.lineNid] = fleet:localId("l", data.lineNid) or false end
  return m
end

function Exec:apply(op, gt)
  local res = { gseq = op.gseq, at = op.at, gt = gt, kind = op.kind }
  if op.lateArrival then res.late = op.lateArrival end
  -- Zuordnung NID -> lokale ID: was die GUI-Seite mitschickt (ids) plus was
  -- hier schon angewandt wurde (fmap im Zustand, nicht in Lua-Variablen: der
  -- nächste Aufruf läuft womöglich in einem anderen Lua-Zustand)
  local fleet = nil
  local pushed = false
  local function done(ok, err)
    if pushed then return end
    pushed = true
    res.ok = ok and true or false
    res.err = err and tostring(err) or nil
    -- Fehlersuche (0.5.24): Ablauf des Nachbaus mitschicken
    if op.kind == "build" and self.api.takeBuildLog then
      local okL, lines = pcall(self.api.takeBuildLog)
      -- gelungen: nur die letzten Zeilen (welche Variante); sonst alles (höchstens 80)
      if okL and lines and res.ok then
        local tail = {}
        for i = math.max(1, #lines - 2), #lines do tail[#tail + 1] = lines[i] end
        lines = tail
      end
      if okL then res.dbg = lines end
    end
    if fleet and type(op.data) == "table" then
      res.mapped = fleetMapped(fleet, op.data)
      for k, m in pairs(res.mapped) do
        for nid, id in pairs(m) do
          self.out.fmap[k][tostring(nid)] = id or nil    -- false: entfernt
        end
      end
    end
    self:push("res", res)
  end
  local ok, err = pcall(function()
    if op.kind == "build" then
      self.api.applyBuild(op.data, done)
    elseif op.kind == "fleet" then
      fleet = Fleet.new(self.api, self.log, { map = { v = {}, l = {} }, counter = {} })
      local fm = self.out.fmap
      for _, kind in ipairs({ "v", "l" }) do
        for nid, id in pairs(fm[kind]) do fleet:mapNid(kind, nid, id) end
      end
      for kind, m in pairs(type(op.ids) == "table" and op.ids or {}) do
        if kind == "v" or kind == "l" then
          for nid, id in pairs(m) do fleet:mapNid(kind, nid, id) end
        end
      end
      fleet:apply(op.data, done)
    else
      done(false, "unbekannte Aktion " .. tostring(op.kind))
    end
  end)
  if not ok then done(false, err) end
  -- OFFEN: Laut Referenz kommt der Rückruf im Engine-Zustand sofort. Kommt er
  -- später (in einem anderen Aufruf), fehlt das Ergebnis; die GUI-Seite gibt
  -- die Aktion nach einiger Zeit auf und meldet das.
  if not pushed then
    res.ok, res.pending = true, true
    pushed = true
    self:push("res", res)
  end
end

-- In jedem Simulationsschritt. gt: Spielzeit (ms). Gibt true zurück, wenn
-- sich etwas geändert hat (dann muss der Zustand gesetzt werden).
function Exec:update(gt)
  gt = tonumber(gt) or 0
  local o = self.out
  if not o.active then return false end
  if o.lastGt and gt > o.lastGt then
    local d = gt - o.lastGt
    -- kleinster Abstand = ein Simulationsschritt; ein größerer heißt, dass
    -- update() Schritte ausgelassen hat (dann wäre der Gleichtakt ungenau)
    if not o.stepMs or d < o.stepMs then o.stepMs = d end
    if not o.maxStep or d > o.maxStep then o.maxStep = d end
  end
  while o.queue[1] and (tonumber(o.queue[1].at) or 0) <= gt do
    local op = table.remove(o.queue, 1)
    self:apply(op, gt)
  end
  local checkMs = tonumber(o.checkMs)
  if checkMs and checkMs > 0 then
    if not o.nextCheck then o.nextCheck = (math.floor(gt / checkMs) + 1) * checkMs end
    if gt >= o.nextCheck then
      local okFp, fp = pcall(self.api.simFingerprint, { noIds = true })
      if not okFp then fp = { err = "?: " .. tostring(fp) } end
      self:push("checks", { n = o.nextCheck, gt = gt, fp = fp })
      o.nextCheck = (math.floor(gt / checkMs) + 1) * checkMs
    end
  end
  if o.lastGt ~= gt then o.lastGt = gt; self.dirty = true end
  local d = self.dirty
  self.dirty = false
  return d
end

function Exec:pending() return #self.out.queue end

-- Ein Aufruf mit dem Zustand des Skripts: lesen, ändern, nur bei einer
-- Änderung zurückschreiben. get() -> Tabelle oder nil; set(tbl). fn(exec).
-- Der übrige Inhalt des Zustands (lanmp, die Daten der Mod) bleibt erhalten.
function Exec.withState(opts, get, set, fn)
  local ok, st = pcall(get)
  st = (ok and type(st) == "table") and st or { version = 1 }
  local ex = Exec.new(opts, st.exec)
  local changed = fn(ex)
  if changed or ex.dirty then
    ex.dirty = false
    st.version = st.version or 1
    st.exec = ex.out
    set(st)
    return true
  end
  return false
end

-- update(): erst den Zustand lesen, wenn überhaupt ein Gleichtakt läuft.
-- active steht im Zustand; ohne laufende Epoche wird nichts geschrieben.
function Exec.updateState(opts, get, set, gt)
  return Exec.withState(opts, get, set, function(ex) return ex:update(gt) end)
end

function Exec.eventState(opts, get, set, p, gt)
  return Exec.withState(opts, get, set, function(ex) ex:onEvent(p, gt) end)
end

return Exec
