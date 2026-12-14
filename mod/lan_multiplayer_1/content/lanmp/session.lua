-- Sitzungssteuerung: verbindet Spiel (über den Adapter), Bridge (über Dateien)
-- und die Logik-Module. Wird jeden Frame aus guiUpdate aufgerufen.
--
-- Ablauf wie bei OpenTTD / Age of Empires:
--   * Jede Spieleraktion wird als Befehl (Operation) mit Spielzeit verschickt.
--   * Der Gastgeber bringt alle Befehle in eine feste Reihenfolge.
--   * Jeder Rechner führt fremde Befehle zur selben Spielzeit aus.
--   * Lockstep-Takt: niemand läuft dem anderen davon.
--   * Regelmäßige Prüfsummen erkennen Abweichungen (Desync) -> automatische
--     Neusynchronisation.

local json = require "/lanmp/json.lua"
local util = require "/lanmp/util.lua"
local Exchange = require "/lanmp/exchange.lua"
local Infra = require "/lanmp/infra.lua"
local Fleet = require "/lanmp/fleet.lua"
local Ledger = require "/lanmp/ledger.lua"
local TimeSync = require "/lanmp/timesync.lua"
local Presence = require "/lanmp/presence.lua"

local Session = {}
Session.__index = Session

Session.VERSION = "0.3.0"
Session.MAX_OUT_QUEUE = 5000

local BUILD_EVENT_DELAY = 0.3     -- s nach "builder.proposalApply", bis neu eingelesen wird
local APPLY_TIMEOUT = 8           -- s für eine Fremd-Operation
local HOLD_MAX = 3                -- s: so lange wird höchstens auf die Ausführungszeit gewartet
local MARKER_TTL = 8              -- s: Baubereich eines Mitspielers bleibt markiert

-- opts: api (Adapter), backend (Userdata-Zugriff für den Austausch, siehe
--       exchange.lua), store (persistente Tabelle aus dem Spielstand), config
function Session.new(opts)
  local self = setmetatable({}, Session)
  self.api = opts.api
  self.config = opts.config or {}
  self.syncPeriod = self.config.syncPeriod or 20
  self.store = opts.store or {}
  self.store.version = 2
  self.store.fleet = self.store.fleet or {}
  self.store.ledger = self.store.ledger or {}
  -- Was steckt in diesem Spielstand? (eigene Aktionen bis lseq, fremde bis gseq)
  self.store.sync = self.store.sync or {}
  self.savedSync = { inst = self.store.sync.inst, lseq = self.store.sync.lseq, gseq = self.store.sync.gseq }
  self.instance = string.format("%x%04x", math.floor(self.api.wallClock() or 0), math.random(0, 65535))
  self.logLines = {}
  local log = function(m) self:log(m) end
  self.ex = Exchange.new(opts.backend, self.instance)
  self.infra = Infra.new(self.api, log)
  self.fleet = Fleet.new(self.api, log, self.store.fleet)
  self.ledger = Ledger.new(self.store.ledger, self.config.startCapital)
  self.timesync = TimeSync.new(self.config.timesync)
  self.pacer = TimeSync.Pacer.new(self.config.lockstep)
  self.presence = Presence.new()

  self.started = false
  self.lseq = 0
  self.applyQueue = {}
  self.current = nil              -- gerade angewendete Fremd-Operation
  self.dirtyAreas = {}            -- { area, at, cost } nach lokalen Bauaktionen
  self.timers = {}
  self.lastFrameMoney = nil
  self.remoteLedger = nil
  self.chat = {}
  self.stats = { sent = 0, applied = 0, failed = 0, rejected = 0, resyncs = 0 }
  self.followPid = nil
  self.notice = nil
  self.recentDrops = {}           -- ungeklärte Geldabgänge (für Fahrzeugkäufe)
  self.markers = {}               -- aktive Markierungs-IDs
  self.buildMarks = {}            -- pid -> { area, until }
  self.lastSyncSlot = nil
  self.pendingCheck = nil
  self.syncInfo = nil
  return self
end

function Session:log(msg)
  local line = os.date and (os.date("%H:%M:%S") .. " " .. msg) or msg
  self.logLines[#self.logLines + 1] = line
  if #self.logLines > 200 then table.remove(self.logLines, 1) end
  if self.api.log then self.api.log("[LAN-MP] " .. msg) end
end

function Session:every(name, interval, now)
  local last = self.timers[name]
  if last == nil or now - last >= interval then
    self.timers[name] = now
    return true
  end
  return false
end

-- Status -----------------------------------------------------------------

function Session:status() return self.ex.status end
function Session:role() return self.ex.status and self.ex.status.role end
function Session:isHost() return self:role() == "host" end
function Session:playerId() return self.ex.status and self.ex.status.playerId end

function Session:playerInfo(pid)
  for _, p in ipairs((self.ex.status or {}).players or {}) do
    if p.id == pid then return p end
  end
  return nil
end

-- Ein Mitspieler ist "aktiv", sobald er den Sitzungs-Spielstand geladen hat.
-- Der Gastgeber schreibt ein Token in den Spielstand; nur wer diesen
-- Spielstand geladen hat, trägt das gleiche Token.
function Session:isActive()
  local st = self.ex.status
  if not st or not st.playerId then return false end
  if st.role == "host" then return true end
  return st.sessionToken ~= nil and st.sessionToken == self.store.sessionToken
end

-- Senden ------------------------------------------------------------------

function Session:sendOp(kind, data)
  self.lseq = self.lseq + 1
  self.ex:send({ t = "op", lseq = self.lseq, inst = self.instance, kind = kind, data = data,
    gt = self.api.getGameTime() })
  self.store.sync.inst, self.store.sync.lseq = self.instance, self.lseq
  self.persistDirty = true
  self.stats.sent = self.stats.sent + 1
  if #self.ex.outQueue > Session.MAX_OUT_QUEUE then
    table.remove(self.ex.outQueue, 1)
    self:log("Ausgangspuffer voll – älteste Nachricht verworfen. Resync empfohlen.")
  end
end

-- Start -------------------------------------------------------------------

function Session:start(now)
  local st = self.ex.status
  self.fleet:setPlayer(st.playerId)
  self.infra:fullScan()
  self.fleet:baseline()
  self.lastFrameMoney = self.api.getMoney()
  if self:isHost() then
    for _, p in ipairs(st.players or {}) do self.ledger:ensure(p.id, p.company or p.name) end
  end
  self.lastSyncSlot = math.floor(self.api.getGameTime() / self.syncPeriod)
  self.started = true
  self:log(string.format("Sitzung aktiv als %s (%s)", st.playerId, st.role))
  self:sendHello()
end

function Session:sendHello()
  self.ex:send({ t = "hello", modVersion = Session.VERSION, gt = self.api.getGameTime(),
    active = self:isActive(), token = self.store.sessionToken, saved = self.savedSync })
end

-- Eingang -----------------------------------------------------------------

function Session:handle(msg, now)
  local t = msg.t
  if t == "op" then
    if self:isActive() and self.started then
      msg.recvAt = now
      self.applyQueue[#self.applyQueue + 1] = msg
    end
  elseif t == "presence" then
    self.presence:onRemote(msg, now)
  elseif t == "time" then
    self.timesync:onHostTime(msg, now)
  elseif t == "ack" then
    if self:isHost() and msg.from then self.pacer:onAck(msg.from, msg.gt, now) end
  elseif t == "speed_request" then
    if self:isHost() then
      self.pacer:setUserSpeed(msg.speed)
      self:log(string.format("%s setzt das Tempo auf %s", tostring(msg.fromName or msg.from),
        msg.speed == 0 and "Pause" or (tostring(msg.speed) .. "x")))
    end
  elseif t == "ledger" then
    self.remoteLedger = msg.accounts
  elseif t == "reject" then
    self.stats.rejected = self.stats.rejected + 1
    self:log("Gastgeber hat Aktion #" .. tostring(msg.lseq) .. " abgelehnt: " .. tostring(msg.reason))
  elseif t == "chat" then
    self.chat[#self.chat + 1] = { from = msg.fromName or msg.from, text = msg.text }
    if #self.chat > 50 then table.remove(self.chat, 1) end
  elseif t == "save_request" then
    self:onSaveRequest(msg)
  elseif t == "load_notice" then
    self.notice = "Karte empfangen – bitte jetzt '" .. tostring(msg.name) .. "' laden (Hauptmenü > Spiel laden)."
    self:log(self.notice)
    if self.api.loadGame and not self.api.loadGame(msg.name) then
      self:log("Automatisches Laden nicht möglich – bitte von Hand laden.")
    end
  elseif t == "pause" then
    if self:isHost() then
      self.pacer.holdJoin = msg.on and true or false
      self.notice = msg.on and (msg.reason or "Pausiert: Mitspieler tritt bei") or nil
    end
  elseif t == "sync_status" then
    self.syncInfo = msg
    if msg.desync then
      self.stats.resyncs = self.stats.resyncs + 1
      self.notice = "Desync erkannt (" .. tostring(msg.reason) .. ") – automatische Neusynchronisation."
      self:log(self.notice)
    end
  elseif t == "info" then
    self.notice = msg.text
    self:log(tostring(msg.text))
  end
end

function Session:onSaveRequest(msg)
  if not self:isHost() then return end
  self.store.sessionToken = msg.token
  -- Ablauf: kurz warten (laufende Bauaktion abschließen), dann alle noch nicht
  -- gesendeten lokalen Änderungen erfassen und den Mod-Zustand sichern, dann
  -- – sobald der Engine-Zustand ihn übernommen hat – speichern.
  self.pendingSave = { name = msg.name, stage = "capture", at = self.api.clock() + 0.5 }
end

function Session:doPendingSave(now)
  local ps = self.pendingSave
  if not ps or now < ps.at then return end
  for _, d in ipairs(self.dirtyAreas) do d.at = -math.huge end
  local before = self.lseq
  self:captureLocal(now, true)
  if ps.stage == "capture" or self.lseq ~= before then
    self:persist(true)
    ps.stage, ps.at = "save", now + 0.5
    return
  end
  self.pendingSave = nil
  self.api.saveGame(ps.name, function(ok)
    if ok then
      self:log("Karte '" .. ps.name .. "' für Mitspieler gespeichert.")
      self.ex:send({ t = "saved", name = ps.name, ok = true })
      self:writeProbe()          -- Spielstandnamen aktualisieren
    else
      self.notice = "Bitte jetzt speichern (Menü > Speichern) unter dem Namen: " .. ps.name
      self:log(self.notice)
      self.ex:send({ t = "saved", name = ps.name, ok = false, manual = true })
    end
  end)
end

-- Fremd-Operationen anwenden ------------------------------------------------

function Session:processApplyQueue(now)
  if self.current then
    if now - self.current.startedAt > APPLY_TIMEOUT then
      self:finishApply(false, "Zeitüberschreitung")
    end
    return
  end
  local msg = self.applyQueue[1]
  if not msg then return end
  -- Lockstep: fremde Befehle erst zur selben Spielzeit ausführen wie beim Absender
  if msg.gt and self.api.getGameTime() < msg.gt - 0.05 and now - (msg.recvAt or now) < HOLD_MAX then
    return
  end
  -- Eigene Bauaktionen, die noch nicht erfasst sind, zuerst senden: nach dem
  -- Anwenden wird der Bereich still eingelesen und würde sie sonst schlucken.
  if msg.kind == "build" and #self.dirtyAreas > 0 then return end
  table.remove(self.applyQueue, 1)
  local cur = { msg = msg, startedAt = now, moneyBefore = self.api.getMoney() }
  self.current = cur
  local done = function(ok, err)
    if self.current == cur then self:finishApply(ok, err) end
  end
  local ok, err = pcall(function()
    if msg.kind == "build" then
      local area = Infra.opArea(msg.data)
      if area and msg.from then self.buildMarks[msg.from] = { area = area, ["until"] = now + MARKER_TTL } end
      self.api.applyBuild(msg.data, function(success, e)
        if area then self.infra:scanArea(area, true) end
        done(success, e)
      end)
    else
      self.fleet:apply(msg.data, done)
    end
  end)
  if not ok then self:finishApply(false, tostring(err)) end
end

function Session:finishApply(ok, err)
  local cur = self.current
  self.current = nil
  local msg = cur.msg
  if ok then
    self.stats.applied = self.stats.applied + 1
  else
    self.stats.failed = self.stats.failed + 1
    self:log(string.format("Aktion von %s (%s) fehlgeschlagen: %s", tostring(msg.from),
      tostring(msg.kind), tostring(err)))
  end
  if self:isHost() then
    local cost = cur.moneyBefore - self.api.getMoney()
    if cost > 0 and msg.from then self.ledger:charge(msg.from, cost) end
    -- Damit die Geld-Differenz nicht dem nächsten lokalen Bau angerechnet wird
    self.lastFrameMoney = self.api.getMoney()
  end
  if msg.gseq then
    self.appliedGseq = msg.gseq
    self.store.sync.gseq = msg.gseq
    self.persistDirty = true
  end
  self.ex:send({ t = "applyResult", gseq = msg.gseq, ok = ok, err = err })
end

function Session:busy()
  return self.current ~= nil or #self.applyQueue > 0
end

-- Lokale Änderungen erfassen --------------------------------------------------

function Session:onGuiEvent(id, name, param, now)
  if not self.started then return end
  local isBuild = self.api.isBuildEvent and self.api.isBuildEvent(id, name) or name == "builder.proposalApply"
  if name == "builder.proposalCreate" or isBuild then
    self.presence:setLocalTool(id, now)
  end
  if isBuild then
    local area = self.api.eventArea(id, name, param)
    if not area then
      local c = self.api.getCursorPos() or self.api.getCamera()
      if c then area = { x = c.x, y = c.y, r = 600 } end
    end
    if area then
      local cost = 0
      local money = self.api.getMoney()
      if self.lastFrameMoney then cost = self.lastFrameMoney - money end
      self.lastFrameMoney = money   -- dieser Abgang ist damit erklärt
      -- Genauer: die Kosten aus dem Bauvorschlag (ProposalData.costs)
      local exact = self.api.eventCost and self.api.eventCost(param)
      if exact then cost = exact end
      self.dirtyAreas[#self.dirtyAreas + 1] = { area = area, at = now, cost = cost }
    end
    -- Gelände kann nur über den Kartenabgleich übertragen werden (die
    -- TF3-Referenz dokumentiert keinen Befehl, der Geländehöhen setzt).
    if self.api.isTerrainChange and self.api.isTerrainChange(param) then
      self.stats.terrain = (self.stats.terrain or 0) + 1
      self.notice = self:isHost()
        and "Gelände geändert – Mitspieler erhalten es mit \"Karte neu abgleichen\"."
        or "Geländeänderungen von Mitspielern werden nicht übertragen (nur der Gastgeber, per Kartenabgleich)."
      self:log(self.notice)
    end
  end
end

function Session:chargeLocal(cost)
  if self:isHost() and cost and cost > 0 then self.ledger:charge(self:playerId(), cost) end
end

function Session:captureLocal(now, force)
  if not self:isActive() then return end
  -- 1) Bereiche nach Bauaktionen
  local keep = {}
  for _, d in ipairs(self.dirtyAreas) do
    -- nur nicht, während gerade eine Fremd-Aktion ausgeführt wird (wartende
    -- Fremd-Aktionen ändern die Welt noch nicht)
    if now - d.at >= BUILD_EVENT_DELAY and (force or not self.current) then
      local op = self.infra:scanArea(d.area, false)
      if op then self:sendOp("build", op) end
      -- Baukosten gehören dem Spieler, der gebaut hat – auch wenn nichts
      -- Übertragbares entstand (z.B. Gelände)
      self:chargeLocal(d.cost)
    else
      keep[#keep + 1] = d
    end
  end
  self.dirtyAreas = keep

  -- 2) Fahrzeuge/Linien (1x pro Sekunde, nicht während Fremd-Operationen)
  if (force or not self:busy()) and (force or self:every("fleet", 1.0, now)) then
    for _, op in ipairs(self.fleet:scan()) do
      self:sendOp("fleet", op)
      if op.op == "vehicle.add" or op.op == "vehicle.config" then
        self:chargeLocal(self:takeRecentDrops(now))
      end
    end
  end

  -- 3) Sicherheitsnetz: Bereich um die Kamera regelmäßig prüfen
  if not self:busy() and #self.dirtyAreas == 0 and self:every("camscan", 5.0, now) then
    local cam = self.api.getCamera()
    if cam then
      local r = math.min(math.max((cam.dist or 500) * 1.5, 400), 3000)
      local op = self.infra:scanArea({ x = cam.x, y = cam.y, r = r }, false)
      if op then self:sendOp("build", op) end
    end
  end
end

-- Geldabgänge der letzten Sekunden, die keiner Bauaktion/Fremd-Operation
-- zugeordnet sind (z.B. ein Fahrzeugkauf), einsammeln.
function Session:takeRecentDrops(now)
  local sum = 0
  for _, d in ipairs(self.recentDrops) do
    if now - d.at <= 2.0 then sum = sum + d.amount end
  end
  self.recentDrops = {}
  return sum
end

function Session:trackMoney(now)
  local money = self.api.getMoney()
  if self.lastFrameMoney and not self.current then
    local drop = self.lastFrameMoney - money
    if drop > 0 then self.recentDrops[#self.recentDrops + 1] = { amount = drop, at = now } end
  end
  while self.recentDrops[1] and now - self.recentDrops[1].at > 5 do table.remove(self.recentDrops, 1) end
end

-- Lockstep ------------------------------------------------------------------------

function Session:lockstep(now)
  local gt, speed = self.api.getGameTime(), self.api.getGameSpeed()
  if self:isHost() then
    local active, names = {}, {}
    for _, p in ipairs(self.ex.status.players or {}) do
      if p.id ~= self:playerId() and p.active and p.connected then active[#active + 1] = p.id end
      names[p.id] = p.name
    end
    local want = self.pacer:update(gt, speed, now, active, names)
    if want then self.api.setGameSpeed(want) end
    if self:every("time", 0.2, now) then
      self.ex:send({ t = "time", gt = self.api.getGameTime(), speed = self.pacer.effective,
        userSpeed = self.pacer.userSpeed, waiting = self.pacer.waitingFor })
    end
  elseif self:isActive() then
    if self:every("timesync", 0.1, now) then
      local req = self.timesync:userRequest(speed)
      if req then
        self.ex:send({ t = "speed_request", speed = req })
        self:log("Tempo-Wunsch an den Gastgeber: " .. (req == 0 and "Pause" or (req .. "x")))
      end
      local want = self.timesync:desiredSpeed(gt, speed, now)
      if want then self.api.setGameSpeed(want) end
    end
    if self:every("ack", 0.25, now) then
      self.ex:send({ t = "ack", gt = self.api.getGameTime() })
    end
  end
end

-- Desync-Prüfung (wie OpenTTD) --------------------------------------------------------

function Session:syncCheck(now)
  if not self:isActive() then return end
  local slot = math.floor(self.api.getGameTime() / self.syncPeriod)
  if slot ~= self.lastSyncSlot then
    self.lastSyncSlot = slot
    self.pendingCheck = slot
  end
  -- erst prüfen, wenn alle empfangenen Befehle ausgeführt sind
  if self.pendingCheck and not self:busy() and #self.dirtyAreas == 0 then
    self.ex:send({ t = "sync_check", slot = self.pendingCheck, gt = self.api.getGameTime(),
      applied = self.appliedGseq or 0,
      infra = self.infra:fingerprint(), fleet = self.fleet:fingerprint(),
      vpos = self.fleet:positionSample(40) })
    self.pendingCheck = nil
  end
end

-- Markierungen im Gelände: wo sind / bauen die Mitspieler? ------------------------------

function Session:updateMarkers(now)
  if not self.api.setMarker then return end
  local live = {}
  for pid, p in pairs(self.presence.remote) do
    local info = self:playerInfo(pid)
    local f = Presence.focus(p)
    if f and info and info.connected and now - (p.at or 0) < 10 then
      local id = "lanmp_cursor_" .. pid
      local r = math.max(15, math.min(((p.cam and p.cam.dist) or 500) * 0.04, 120))
      self.api.setMarker(id, f, r, info.color or { 1, 0.5, 0 })
      live[id] = true
    end
  end
  for pid, m in pairs(self.buildMarks) do
    local info = self:playerInfo(pid)
    if now < m["until"] then
      local id = "lanmp_build_" .. pid
      self.api.setMarker(id, m.area, m.area.r, info and info.color or { 1, 0.5, 0 }, true)
      live[id] = true
    else
      self.buildMarks[pid] = nil
    end
  end
  for id in pairs(self.markers) do
    if not live[id] then self.api.clearMarker(id) end
  end
  self.markers = live
end

-- Hauptschleife -------------------------------------------------------------

function Session:writeProbe()
  self.userDataFolder = self.api.userDataFolder and self.api.userDataFolder() or nil
  self.ex:writeProbe({
    modVersion = Session.VERSION,
    userDataFolder = self.userDataFolder,
    saveGames = self.api.saveGameNames and self.api.saveGameNames() or {},
  })
end

function Session:tick(now, wallClock)
  if self:every("probe", 30.0, now) then self:writeProbe() end
  if self.started and self:isHost() then self:trackMoney(now) end
  local newEpoch = self.ex:refreshStatus(now)
  if newEpoch and self.started then self:sendHello() end
  -- Spieler-ID kann sich ändern (z.B. Bridge neu gestartet): neu beginnen
  if self.started and self.ex.status and self.ex.status.playerId
      and self.ex.status.playerId ~= self.fleet.playerId then
    self.started = false
  end

  if not self.started and self.ex.status and self.ex.status.playerId then
    self:start(now)
  end

  for _, msg in ipairs(self.ex:receive()) do
    local ok, err = pcall(self.handle, self, msg, now)
    if not ok then self:log("Fehler bei Nachricht " .. tostring(msg.t) .. ": " .. tostring(err)) end
  end

  if self.started then
    if self:isActive() then self:processApplyQueue(now) end
    self:captureLocal(now)
    self:lockstep(now)
    self:syncCheck(now)

    -- Anwesenheit
    if self:every("presence", 0.2, now) then
      local m = self.presence:makeMessage(self.api.getCamera(), self.api.getCursorPos(), now)
      if m then self.ex:send(m) end
    end
    if self:every("markers", 0.3, now) then self:updateMarkers(now) end
    -- Kamera folgen
    if self.followPid and self:every("follow", 0.2, now) then
      local p = self.presence.remote[self.followPid]
      if p and p.cam then self.api.setCamera(p.cam) end
    end

    if self:isHost() and self:every("ledger", 2.0, now) then
      local st = self.ex.status
      for _, p in ipairs(st.players or {}) do self.ledger:ensure(p.id, p.company or p.name) end
      self.ledger:settle(self.api.getMoney(), self:operatingShares())
      self.ex:send({ t = "ledger", accounts = self.ledger:snapshot() })
    end

    if self:every("persist", 10.0, now) or (self.persistDirty and self:every("persistDirty", 0.5, now)) then
      self.persistDirty = false
      self:persist(false)
    end
    self:doPendingSave(now)
  end

  self.lastFrameMoney = self.api.getMoney()
  self.ex:flush(now)

end

-- Gewichte für die Aufteilung des laufenden Ergebnisses
function Session:operatingShares()
  if self.api.lineProfits then
    local profits = self.api.lineProfits()
    if profits and next(profits) then
      local shares = {}
      for lineId, profit in pairs(profits) do
        local owner = self.fleet:lineOwner(lineId)
        if owner then shares[owner] = (shares[owner] or 0) + math.max(profit, 0) end
      end
      if next(shares) then return shares end
    end
  end
  return self.fleet:countByOwner()
end

function Session:persist(force)
  local ok, s = pcall(json.encode, self.store)
  if not ok then return end
  if force or s ~= self.lastPersisted then
    self.lastPersisted = s
    self.api.persist(self.store)
  end
end

-- Aktionen aus der Oberfläche ---------------------------------------------------

function Session:requestResync()
  self.ex:send({ t = "resync_request" })
  self.notice = "Resync angefordert – der Gastgeber speichert, danach Karte laden."
end

-- Lobby: Gastgeber startet das Spiel, Spieler melden sich bereit
function Session:requestStart()
  if self:isHost() then self.ex:send({ t = "start_game" }) end
end

function Session:toggleReady()
  local me = self:playerInfo(self:playerId())
  self.ex:send({ t = "lobby", ready = not (me and me.ready) })
end

function Session:sendChat(text)
  if text and text:match("%S") then
    self.ex:send({ t = "chat", text = text })
    self.chat[#self.chat + 1] = { from = "Ich", text = text }
  end
end

function Session:jumpTo(pid)
  local p = self.presence.remote[pid]
  local f = Presence.focus(p)
  if f then
    local cam = util.copy(p.cam or {})
    cam.x, cam.y = f.x, f.y
    self.api.setCamera(cam)
  end
end

function Session:toggleFollow(pid)
  if self.followPid == pid then self.followPid = nil else self.followPid = pid end
end

-- Daten für die Oberfläche ----------------------------------------------------

function Session:viewModel(now)
  local st = self.ex.status or {}
  local me = self:playerId()
  local accounts = self:isHost() and self.ledger:snapshot() or (self.remoteLedger or {})
  local counts = self.fleet:countByOwner()
  local myCam = self.api.getCamera()
  local players = {}
  for _, p in ipairs(st.players or {}) do
    local pres = self.presence.remote[p.id]
    local focus = Presence.focus(pres)
    players[#players + 1] = {
      id = p.id, name = p.name, company = p.company, color = p.color, state = p.state,
      connected = p.connected, isMe = p.id == me,
      tool = pres and Presence.describeTool(pres.tool) or (p.id == me and "du" or "–"),
      focus = focus,
      distance = (focus and myCam) and util.dist2d(focus, myCam) or nil,
      account = accounts[p.id],
      vehicles = counts[p.id] or 0, ready = p.ready, drift = p.drift,
      following = self.followPid == p.id,
    }
  end
  local sync
  if self:isHost() then
    sync = self.pacer.waitingFor and ("warte auf " .. self.pacer.waitingFor) or "Taktgeber (Lockstep)"
  else
    sync = self.timesync.state
  end
  return {
    bridge = self.ex.status ~= nil,
    exchangeErrors = self.ex.errors, exchangeError = self.ex.lastError,
    userDataFolder = self.userDataFolder,
    role = st.role, me = me, active = self:isActive(), started = self.started,
    connected = st.connected, host = st.hostAddress, players = players,
    sync = sync, speed = self:isHost() and self.pacer.userSpeed or self.timesync.hostSpeed,
    queue = #self.applyQueue, stats = self.stats, notice = self.notice,
    warnings = self.fleet.warnings, chat = self.chat, log = self.logLines,
    syncInfo = self.syncInfo, lobbyStarted = st.lobbyStarted ~= false,
  }
end

return Session
