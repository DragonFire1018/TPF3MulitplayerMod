-- Lockstep-Takt (wie OpenTTD / Age of Empires):
--
--  * Der Gastgeber ist der Taktgeber. Er sendet laufend seine Spielzeit.
--  * Mitspieler laufen hinterher: sind sie voraus, pausieren sie; liegen sie
--    zurück, laufen sie schneller ("frame allowance" wie bei OpenTTD).
--  * Mitspieler melden ihre Spielzeit zurück ("ack"). Liegt einer zu weit
--    zurück, wartet der Gastgeber auf ihn ("der Langsamste bestimmt das Tempo"
--    wie bei Age of Empires).
--  * Jeder Spieler darf pausieren oder das Tempo ändern; die Änderung geht an
--    den Gastgeber und gilt dann für alle.

local TimeSync = {}
TimeSync.__index = TimeSync

TimeSync.SPEEDS = { 0, 1, 2, 4 }
local CATCHUP_EPS = 0.05   -- Spielsekunden: so weit hinter dem stehenden Gastgeber gilt als eingeholt

local function faster(speed)
  for _, s in ipairs(TimeSync.SPEEDS) do
    if s > speed then return s end
  end
  return speed
end

-- Mitspieler-Seite ------------------------------------------------------------

function TimeSync.new(cfg)
  local self = setmetatable({}, TimeSync)
  cfg = cfg or {}
  self.aheadTolerance = cfg.aheadTolerance or 0.3    -- Spielsekunden
  self.behindTolerance = cfg.behindTolerance or 0.6
  self.hostTime = nil
  self.hostSpeed = 1
  self.state = "warte auf Gastgeber"
  self.lastDiff = 0
  self.lastSet = nil                                  -- zuletzt von uns gesetzte Geschwindigkeit
  return self
end

-- msg = { gt = Spielzeit, speed = Geschwindigkeit }, now = lokale Echtzeit (s)
function TimeSync:onHostTime(msg, now)
  if self.hostTime and self.recvAt and now and now > self.recvAt then
    local r = (msg.gt - self.hostTime) / (now - self.recvAt)
    if r >= 0 and r < 1000 then self.rate = r end
  end
  self.hostTime = msg.gt
  self.hostSpeed = msg.speed or 1
  self.hostWaiting = msg.waiting
  self.recvAt = now
  if self.hostSpeed == 0 then self.rate = 0 end
end

-- Hochgerechnete aktuelle Spielzeit des Gastgebers
function TimeSync:estimatedHostTime(now)
  if not self.hostTime then return nil end
  if not (now and self.recvAt and self.rate) then return self.hostTime end
  local dt = math.min(now - self.recvAt, 1.0)
  return self.hostTime + self.rate * dt
end

-- Hat der Spieler selbst die Geschwindigkeit verstellt? Dann Wunsch zurückgeben.
function TimeSync:userRequest(localSpeed)
  if self.lastSet ~= nil and localSpeed ~= self.lastSet then
    self.lastSet = localSpeed
    return localSpeed
  end
  return nil
end

-- Gibt die gewünschte lokale Geschwindigkeit zurück (oder nil = nichts ändern).
function TimeSync:desiredSpeed(localTime, localSpeed, now)
  if not self.hostTime then
    self.state = "warte auf Gastgeber"
    return nil
  end
  local diff = localTime - self:estimatedHostTime(now)
  self.lastDiff = diff
  local want
  if diff > self.aheadTolerance then
    want = 0; self.state = string.format("voraus (+%.1fs) – warte", diff)
  elseif self.hostSpeed == 0 then
    -- Gastgeber steht (Pause oder er wartet auf jemanden): bis zu seiner
    -- Spielzeit aufholen, erst dann anhalten. Bis 0.5.5 hielt der Mitspieler
    -- hier sofort an – wartete der Gastgeber gerade auf IHN, warteten beide
    -- für immer aufeinander (Spiel dauerhaft pausiert, keine Einwohner).
    if diff < -CATCHUP_EPS then
      want = diff < -2 and 2 or 1
      self.state = string.format("Gastgeber wartet – hole auf (%.1fs)", diff)
    else
      want = 0
      self.state = self.hostWaiting and ("Gastgeber wartet auf " .. tostring(self.hostWaiting)) or "pausiert"
    end
  elseif diff < -self.behindTolerance then
    want = faster(math.max(self.hostSpeed, 1)); self.state = string.format("zurück (%.1fs) – hole auf", diff)
  else
    want = self.hostSpeed; self.state = "synchron (Lockstep)"
  end
  if want ~= localSpeed then
    self.lastSet = want
    return want
  end
  self.lastSet = localSpeed
  return nil
end

-- Gastgeber-Seite ---------------------------------------------------------------

local Pacer = {}
Pacer.__index = Pacer
TimeSync.Pacer = Pacer

function Pacer.new(cfg)
  local self = setmetatable({}, Pacer)
  cfg = cfg or {}
  self.maxLag = cfg.maxLag or 1.5          -- Spielsekunden, die ein Mitspieler zurückliegen darf
  self.ackTimeout = cfg.ackTimeout or 10   -- s ohne Meldung: Spieler wird nicht abgewartet
  self.userSpeed = nil                     -- vom Spieler gewünschtes Tempo
  self.lastSet = nil
  self.acks = {}                           -- pid -> { gt, at }
  self.waitingFor = nil
  self.holdJoin = false
  return self
end

function Pacer:onAck(pid, gt, now)
  self.acks[pid] = { gt = gt, at = now }
end

function Pacer:setUserSpeed(s)
  self.userSpeed = s
end

-- activePids: Liste der synchronen Mitspieler; names: pid -> Name
-- Gibt die Geschwindigkeit zurück, die gesetzt werden soll (oder nil).
function Pacer:update(localTime, localSpeed, now, activePids, names)
  -- Hat der Gastgeber selbst am Tempo gedreht?
  if self.userSpeed == nil then
    self.userSpeed = localSpeed > 0 and localSpeed or 1
  elseif self.lastSet ~= nil and localSpeed ~= self.lastSet then
    self.userSpeed = localSpeed
  end
  -- Langsamsten Mitspieler suchen
  local worstLag, worst = 0, nil
  for _, pid in ipairs(activePids or {}) do
    local a = self.acks[pid]
    if a and now - a.at < self.ackTimeout then
      local lag = localTime - a.gt
      if lag > worstLag then worstLag, worst = lag, pid end
    end
  end
  -- Der Rückstand eines Mitspielers enthält immer die Laufzeit seiner Meldung
  -- (Dateien + Netz, rund 0,5 s Echtzeit) mal Tempo. Die Grenze wächst deshalb
  -- mit dem Tempo, sonst hielte der Gastgeber bei 2x/4x ständig kurz an.
  local maxLag = self.maxLag * math.max(1, self.userSpeed or 1)
  self.lagLimit = maxLag
  if self.waitingFor then
    if worstLag < maxLag / 3 then self.waitingFor = nil end
  elseif worstLag > maxLag then
    self.waitingFor = (names and names[worst]) or worst
  end
  local want = self.userSpeed
  if self.holdJoin or self.waitingFor then want = 0 end
  self.effective = want
  if want ~= localSpeed then
    self.lastSet = want
    return want
  end
  self.lastSet = localSpeed
  return nil
end

return TimeSync
