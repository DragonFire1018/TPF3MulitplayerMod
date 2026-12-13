-- Zeit-Synchronisation: der Gastgeber gibt Spielzeit und Geschwindigkeit vor.
-- Mitspieler pausieren kurz, wenn sie voraus sind, und laufen eine Stufe
-- schneller, wenn sie zurückliegen. So fahren Züge auf beiden Rechnern
-- (nahezu) gleichzeitig.

local TimeSync = {}
TimeSync.__index = TimeSync

TimeSync.SPEEDS = { 0, 1, 2, 4 }

function TimeSync.new(cfg)
  local self = setmetatable({}, TimeSync)
  self.aheadTolerance = (cfg and cfg.aheadTolerance) or 1.5   -- Spielsekunden
  self.behindTolerance = (cfg and cfg.behindTolerance) or 1.5
  self.hostTime = nil
  self.hostSpeed = 1
  self.state = "frei"
  self.lastDiff = 0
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
  self.recvAt = now
  if self.hostSpeed == 0 then self.rate = 0 end
end

-- Hochgerechnete aktuelle Spielzeit des Gastgebers
function TimeSync:estimatedHostTime(now)
  if not self.hostTime then return nil end
  if not (now and self.recvAt and self.rate) then return self.hostTime end
  local dt = math.min(now - self.recvAt, 3)
  return self.hostTime + self.rate * dt
end

local function faster(speed)
  for _, s in ipairs(TimeSync.SPEEDS) do
    if s > speed then return s end
  end
  return speed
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
  if self.hostSpeed == 0 then
    want = 0; self.state = "Gastgeber pausiert"
  elseif diff > self.aheadTolerance then
    want = 0; self.state = string.format("voraus (+%.1fs) – warte", diff)
  elseif diff < -self.behindTolerance then
    want = faster(math.max(self.hostSpeed, 1)); self.state = string.format("zurück (%.1fs) – hole auf", diff)
  else
    want = self.hostSpeed; self.state = "synchron"
  end
  if want ~= localSpeed then return want end
  return nil
end

return TimeSync
