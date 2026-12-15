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
-- Ergebnisse stehen im Zustand des Skripts (state.exec), den die GUI-Seite
-- lesen kann: res (ausgeführte Aktionen), checks (Messwerte), stepMs.

local Fleet = require "/lanmp/fleet.lua"

local Exec = {}
Exec.__index = Exec

local MAX_KEEP = 2000        -- so viele ungelesene Einträge höchstens (falls die GUI nicht mehr liest)

-- opts: api (GameApi), log(msg)
function Exec.new(opts)
  local self = setmetatable({}, Exec)
  self.api = opts.api
  self.log = opts.log or function() end
  self.epoch = nil
  self.queue = {}
  self.checkMs = nil
  self.nextCheck = nil
  self.lastGt = nil
  self.out = { seq = 0, res = {}, checks = {} }
  self.dirty = false
  self.fleet = nil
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
  if p.k == "epoch" then
    if p.e == self.epoch then return end      -- erneut angesagt: Warteschlange behalten
    self.epoch = p.e
    self.queue = {}
    self.checkMs = tonumber(p.checkMs)
    self.nextCheck = nil
    self.fleet = Fleet.new(self.api, self.log, { map = { v = {}, l = {} }, counter = {} })
    self.out = { e = p.e, seq = 0, res = {}, checks = {}, ready = gt, stepMs = self.out.stepMs,
      maxStep = nil }
    self.dirty = true
    self.log(string.format("Gleichtakt (Simulation): Epoche %s ab Spielzeit %s ms", tostring(p.e), tostring(gt)))
  elseif p.k == "ops" then
    if p.e ~= self.epoch then return end
    for _, op in ipairs(p.ops or {}) do
      op.at = tonumber(op.at) or 0
      -- schon vorbei? Dann kommt sie zu spät (bei den anderen ist sie früher passiert)
      if self.lastGt and self.lastGt >= op.at and not op.all then
        op.lateArrival = self.lastGt
      end
      self.queue[#self.queue + 1] = op
    end
    table.sort(self.queue, before)
  elseif p.k == "ack" then
    local function drop(list, upTo)
      local keep = {}
      for _, x in ipairs(self.out[list]) do
        if x.id > (tonumber(upTo) or 0) then keep[#keep + 1] = x end
      end
      if #keep ~= #self.out[list] then self.out[list] = keep; self.dirty = true end
    end
    drop("res", p.res)
    drop("checks", p.chk)
  elseif p.k == "stop" then
    -- Ergebnisse bleiben stehen, bis die GUI-Seite sie gelesen hat
    if self.epoch then
      self.log(string.format("Gleichtakt (Simulation): Ende bei Spielzeit %s ms, %d Aktion(en) nicht mehr ausgeführt",
        tostring(gt), #self.queue))
    end
    self.epoch = nil
    self.queue = {}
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
  local pushed = false
  local function done(ok, err)
    if pushed then return end
    pushed = true
    res.ok = ok and true or false
    res.err = err and tostring(err) or nil
    if op.kind == "fleet" and type(op.data) == "table" then res.mapped = fleetMapped(self.fleet, op.data) end
    self:push("res", res)
  end
  local ok, err = pcall(function()
    if op.kind == "build" then
      self.api.applyBuild(op.data, done)
    elseif op.kind == "fleet" then
      -- Zuordnung NID -> lokale ID, wie die GUI-Seite sie kennt
      for kind, m in pairs(type(op.ids) == "table" and op.ids or {}) do
        for nid, id in pairs(m) do self.fleet:mapNid(kind, nid, id) end
      end
      self.fleet:apply(op.data, done)
    else
      done(false, "unbekannte Aktion " .. tostring(op.kind))
    end
  end)
  if not ok then done(false, err) end
  -- OFFEN: Laut Referenz kommt der Rückruf im Engine-Zustand sofort. Kommt er
  -- später, wird das Ergebnis eben dann gemeldet (done prüft "pushed").
end

-- In jedem Simulationsschritt. gt: Spielzeit (ms). Gibt true zurück, wenn
-- sich die Ergebnisse geändert haben (dann muss der Zustand gesetzt werden).
function Exec:update(gt)
  gt = tonumber(gt) or 0
  if self.lastGt and gt > self.lastGt then
    local d = gt - self.lastGt
    -- kleinster Abstand = ein Simulationsschritt; ein größerer heißt, dass
    -- update() Schritte ausgelassen hat (dann wäre der Gleichtakt ungenau)
    if not self.out.stepMs or d < self.out.stepMs then self.out.stepMs = d; self.dirty = true end
    if self.epoch and (not self.out.maxStep or d > self.out.maxStep) then self.out.maxStep = d; self.dirty = true end
  end
  if self.epoch then
    while self.queue[1] and self.queue[1].at <= gt do
      local op = table.remove(self.queue, 1)
      self:apply(op, gt)
    end
    if self.checkMs and self.checkMs > 0 then
      if not self.nextCheck then self.nextCheck = (math.floor(gt / self.checkMs) + 1) * self.checkMs end
      if gt >= self.nextCheck then
        local okFp, fp = pcall(self.api.simFingerprint, { noIds = true })
        if not okFp then fp = { err = "?: " .. tostring(fp) } end
        self:push("checks", { n = self.nextCheck, gt = gt, fp = fp })
        self.nextCheck = (math.floor(gt / self.checkMs) + 1) * self.checkMs
      end
    end
  end
  self.lastGt = gt
  local d = self.dirty
  self.dirty = false
  return d
end

function Exec:pending() return #self.queue end

return Exec
