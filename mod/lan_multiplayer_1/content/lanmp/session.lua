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
--   * Schritt-Lockstep (umschaltbar, experimentell): das Spiel steht still,
--     der Gastgeber gibt Runden vor, jede Runde rechnet hier eine feste Anzahl
--     Simulationsschritte (stepTick). Aktionen wirken an Rundengrenzen.

local json = require "/lanmp/json.lua"
local util = require "/lanmp/util.lua"
local Exchange = require "/lanmp/exchange.lua"
local Infra = require "/lanmp/infra.lua"
local Fleet = require "/lanmp/fleet.lua"
local TimeSync = require "/lanmp/timesync.lua"
local Presence = require "/lanmp/presence.lua"

local Session = {}
Session.__index = Session

Session.VERSION = "0.5.13"
Session.MAX_OUT_QUEUE = 5000

local BUILD_EVENT_DELAY = 0.3     -- s nach "builder.proposalApply", bis neu eingelesen wird
local APPLY_TIMEOUT = 8           -- s für eine Fremd-Operation
local HOLD_MAX = 3                -- s: so lange wird höchstens auf die Ausführungszeit gewartet
local MARKER_TTL = 8              -- s: Baubereich eines Mitspielers bleibt markiert
local TERRAIN_SYNC_DELAY = 10     -- s nach der letzten Geländeformung bis zum Karten-Abgleich
local DETTEST_SETTLE = 0.5        -- s nach den Simulationsschritten, bis gemessen wird
local DETTEST_STEP_TIMEOUT = 300  -- s für einen Debug-Befehl "Simulationsschritte"
local DETTEST_WAIT_TIMEOUT = 1800 -- s ohne Startsignal: Test vergessen, normal weiterspielen
local STEP_TIMEOUT = 60           -- s für die Schritte einer Runde
local SAVE_PERSIST_TIMEOUT = 5    -- s: so lange auf die Bestätigung des gesicherten Mod-Zustands warten
local SAVE_APPLY_WAIT = 10        -- s: so lange wartet das Speichern auf eine gerade laufende Fremd-Aktion
local STEP_SPEED_REPEAT = 1.0     -- s: Tempo-Wunsch höchstens so oft wiederholen
local STEP_EXCHANGE = 0.02        -- s: Austausch im Schritt-Lockstep (sonst 0,25 / 0,1)
local STEP_WAIT_REPORT = 5        -- s ohne Fortschritt: melden, worauf die Mod wartet
local STEP_DONE_RESEND = 2        -- s ohne neue Runde: eigenes "turn_done" wiederholen (falls verloren)
local STEP_TRACE_EVERY = 2        -- s: Zustand der Runden an die Bridge (Konsolenfenster)

-- opts: api (Adapter), backend (Userdata-Zugriff für den Austausch, siehe
--       exchange.lua), store (persistente Tabelle aus dem Spielstand), config
function Session.new(opts)
  local self = setmetatable({}, Session)
  self.api = opts.api
  self.config = opts.config or {}
  self.syncPeriod = self.config.syncPeriod or 20
  self.terrainSyncDelay = self.config.terrainSyncDelay or TERRAIN_SYNC_DELAY
  self.store = opts.store or {}
  self.store.version = 2
  self.store.fleet = self.store.fleet or {}
  self.store.ledger = nil          -- (bis 0.3: getrennte Firmenkassen)
  -- Was steckt in diesem Spielstand? (eigene Aktionen bis lseq, fremde bis gseq)
  self.store.sync = self.store.sync or {}
  self.savedSync = { inst = self.store.sync.inst, lseq = self.store.sync.lseq, gseq = self.store.sync.gseq }
  self.loadedToken = self.store.sessionToken   -- Abgleich, aus dessen Spielstand dieser Zustand stammt
  self.instance = string.format("%x%04x", math.floor(self.api.wallClock() or 0), math.random(0, 65535))
  self.logLines = {}
  local log = function(m) self:log(m) end
  self.ex = Exchange.new(opts.backend, self.instance)
  self.infra = Infra.new(self.api, log)
  self.fleet = Fleet.new(self.api, log, self.store.fleet)
  self.timesync = TimeSync.new(self.config.timesync)
  self.pacer = TimeSync.Pacer.new(self.config.lockstep)
  self.presence = Presence.new()

  self.started = false
  self.lseq = 0
  self.applyQueue = {}
  self.current = nil              -- gerade angewendete Fremd-Operation
  self.dirtyAreas = {}            -- { area, at, cost } nach lokalen Bauaktionen
  self.timers = {}
  self.terrainSyncAt = nil         -- Zeitpunkt des Karten-Abgleichs nach Geländeformung
  self.chat = {}
  self.stats = { sent = 0, applied = 0, failed = 0, rejected = 0, resyncs = 0 }
  self.followPid = nil
  self.notice = nil
  self.markers = {}               -- aktive Markierungs-IDs
  self.buildMarks = {}            -- pid -> { area, until }
  self.lastSyncSlot = nil
  self.pendingCheck = nil
  self.syncInfo = nil
  -- Determinismus-Test: steht der Auftrag im geladenen Spielstand, sofort
  -- anhalten, damit alle Rechner vom selben Zeitpunkt aus rechnen.
  self.dettest = nil
  self.dettestResult = nil
  if type(self.store.dettest) == "table" and self.store.dettest.id then
    self.dettest = { id = self.store.dettest.id, plan = self.store.dettest.plan, phase = "wait" }
    self.api.setGameSpeed(0)
  end
  -- Schritt-Lockstep: Spielstand aus einem Abgleich -> sofort anhalten, die
  -- Runden kommen vom Gastgeber
  self.step = nil                 -- laufende Epoche (siehe onStepStart)
  self.stepOn = false             -- war der Schritt-Lockstep beim letzten tick an?
  self.stepSpeed = 1
  self.moneyPending = 0        -- gebuchte Kassen-Angleichungen ohne Rückmeldung
  if self.store.stepMode then self.api.setGameSpeed(0) end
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
  local s = self.step
  self.ex:send({ t = "op", lseq = self.lseq, inst = self.instance, kind = kind, data = data,
    gt = self.api.getGameTime(), bnd = s and s.done or nil, e = s and s.epoch or nil })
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
  elseif t == "turn" then
    local s = self.step
    if s and msg.e == s.epoch and type(msg.n) == "number" and msg.n > s.done then
      s.turns[msg.n] = tonumber(msg.steps) or 1
      s.issued = math.max(s.issued, msg.n)
      if msg.speed ~= nil then self.stepSpeed = msg.speed end
    elseif not (s and msg.e == s.epoch) and msg.e ~= nil and self.unknownEpoch ~= msg.e then
      -- Runden einer Epoche, die diese Mod nicht kennt (z.B. nach einem
      -- Neustart der Mod): ohne Meldung würde der Takt ewig auf uns warten
      self.unknownEpoch = msg.e
      self:log("Schritt-Lockstep: Runde " .. tostring(msg.n) .. " einer unbekannten Epoche empfangen ("
        .. (s and ("eigene " .. tostring(s.epoch)) or "keine Runden gestartet") .. ")")
      self.ex:send({ t = "step_unknown", e = msg.e, n = msg.n, have = s and s.epoch or "keine" })
    end
  elseif t == "step_start" then
    self:onStepStart(msg, now)
  elseif t == "step_pause" then
    if self.step then self:log("Schritt-Lockstep: Abgleich (" .. tostring(msg.reason) .. ") – Runden ruhen") end
    self.step = nil
    -- Mitspieler laden gleich die Karte des Gastgebers: eigene Bauten bis
    -- dahin gehen verloren (der Gastgeber nimmt im Abgleich keine an)
    if not self:isHost() then self.syncLosesBuilds = true end
    self.notice = "Karten-Abgleich (" .. tostring(msg.reason) .. ") – bitte nicht bauen, gleich geht es weiter."
  elseif t == "step_load" then
    if self:isHost() and msg.token ~= nil and msg.token == self.loadedToken then
      -- läuft schon auf genau diesem Spielstand (Auftrag kam doppelt)
      self:sendHello()
    elseif self:isHost() then
      self.notice = "Schritt-Lockstep: lade dieselbe Karte wie die Mitspieler ('" .. tostring(msg.name) .. "') …"
      self:log(self.notice)
      if not self.api.loadGame(msg.name) then
        self.notice = "Bitte jetzt '" .. tostring(msg.name) .. "' laden (Hauptmenü > Spiel laden) – alle warten darauf."
        self:log(self.notice)
      end
    end
  elseif t == "money_fix" then
    self:onMoneyFix(msg)
  elseif t == "step_speed" then
    self.stepSpeed = msg.speed
    self:log(string.format("%s setzt das Tempo auf %s", tostring(msg.by),
      msg.speed == 0 and "Pause" or (tostring(msg.speed) .. "x")))
  elseif t == "step_mode" then
    self.notice = msg.on and "Schritt-Lockstep eingeschaltet." or "Schritt-Lockstep ausgeschaltet."
    if msg.speed ~= nil then self.stepSpeed = msg.speed end
  elseif t == "dettest_load" then
    self:onDettestLoad(msg)
  elseif t == "dettest_run" then
    self:onDettestRun(msg)
  elseif t == "dettest_done" then
    self:onDettestDone(msg)
  end
end

function Session:onSaveRequest(msg)
  if not self:isHost() then return end
  self.store.sessionToken = msg.token
  if type(msg.dettest) == "table" and msg.dettest.id then
    -- Test-Auftrag in den Spielstand schreiben (siehe Session.new)
    self.store.dettest = { id = msg.dettest.id, plan = msg.dettest.plan }
    self.dettest = { id = msg.dettest.id, plan = msg.dettest.plan, phase = "wait" }
    self.notice = "Determinismus-Test: Karte wird verteilt …"
  end
  self.store.stepMode = msg.stepMode and true or nil
  -- Gleichlauf-Hilfen der Simulation (determinism.lua, eingesetzt beim Laden)
  local det = type(msg.det) == "table" and msg.det or {}
  self.store.detRandom = (msg.stepMode and det.random == false) and false or nil
  self.store.detOrder = (msg.stepMode and det.order == true) and true or nil
  -- Ablauf: kurz warten (laufende Bauaktion abschließen), dann alle noch nicht
  -- gesendeten lokalen Änderungen erfassen und den Mod-Zustand sichern, dann
  -- – sobald der Engine-Zustand ihn übernommen hat – speichern.
  self.pendingSave = { name = msg.name, stage = "capture", at = self.api.clock() + 0.5 }
end

function Session:doPendingSave(now)
  local ps = self.pendingSave
  if not ps or now < ps.at then return end
  -- Eine Fremd-Aktion wird gerade angewendet (Befehl unterwegs): erst ihre
  -- Rückmeldung abwarten, sonst steckt sie halb im Spielstand und der Server
  -- weiß nicht, ob sie dabei ist.
  if ps.stage == "capture" and self.current then
    ps.applyWait = ps.applyWait or now
    if now - ps.applyWait < SAVE_APPLY_WAIT then return end
    if not ps.applyWarned then
      ps.applyWarned = true
      self:log("Hinweis: eine Bauaktion eines Mitspielers läuft noch – speichere trotzdem.")
    end
  end
  for _, d in ipairs(self.dirtyAreas) do d.at = -math.huge end
  local before = self.lseq
  self:captureLocal(now, true)
  if ps.stage == "capture" or self.lseq ~= before then
    -- Befehle (auch der zum Sichern des Mod-Zustands und eben angewendete
    -- Bauaktionen) führt das Spiel erst im nächsten Simulationsschritt aus. Steht
    -- das Spiel (Schritt-Lockstep, Pause), käme sonst ein veralteter Mod-Zustand
    -- in den Spielstand und der Server hielte schon enthaltene Aktionen für
    -- fehlend (doppelt nachgeholt -> "Bauvorschlag abgelehnt"). Darum auf die
    -- Rückmeldung warten und bei stehendem Spiel einen Schritt rechnen lassen –
    -- alle laden danach ohnehin diesen Spielstand.
    ps.persisted = false
    self:persist(true, function()
      if self.pendingSave == ps then ps.persisted = true end
    end)
    ps.stage, ps.at, ps.deadline, ps.stepAsked = "save", now + 0.5, now + SAVE_PERSIST_TIMEOUT, false
    return
  end
  if not ps.persisted then
    if not ps.stepAsked and (self.api.getGameSpeed() or 0) == 0 then
      ps.stepAsked = true
      self.api.performSimulationSteps(1, function(ok, err)
        if not ok and self.pendingSave == ps then
          self:log("Hinweis: Schritt vor dem Speichern nicht möglich (" .. tostring(err) .. ")")
        end
      end)
    end
    if now < ps.deadline then return end
    self:log("Hinweis: Sichern des Mod-Zustands wurde nicht bestätigt – speichere trotzdem.")
  end
  self.pendingSave = nil
  self.api.saveGame(ps.name, function(ok)
    if ok then
      self:log("Karte '" .. ps.name .. "' für Mitspieler gespeichert.")
      -- Schritt-Lockstep: ab jetzt laden alle diesen Stand – was der Gastgeber
      -- bis zum Rundenbeginn noch baut, ist danach weg
      if self.stepOn and not self.step then self.syncLosesBuilds = true end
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
  self:applyNow(msg, now)
end

-- Eine Fremd-Operation sofort anwenden (Rückmeldung über finishApply)
function Session:applyNow(msg, now)
  local cur = { msg = msg, startedAt = now }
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
  if not ok and self.current == cur then self:finishApply(false, tostring(err)) end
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
  if isBuild and self.syncLosesBuilds then
    -- Im Abgleich gebaut: das wird gleich vom geladenen Spielstand überschrieben
    self.stats.lostBuilds = (self.stats.lostBuilds or 0) + 1
    if not self.syncBuildWarned then
      self.syncBuildWarned = true
      self.notice = "Während des Karten-Abgleichs gebaut – das geht beim Laden verloren. Bitte nach dem Laden noch einmal bauen."
      self:log(self.notice)
    end
  end
  if isBuild then
    local area = self.api.eventArea(id, name, param)
    if not area then
      local c = self.api.getCursorPos() or self.api.getCamera()
      if c then area = { x = c.x, y = c.y, r = 600 } end
    end
    if area then
      self.dirtyAreas[#self.dirtyAreas + 1] = { area = area, at = now }
      -- Schritt-Lockstep: der Gastgeber soll keine neue Runde vergeben, bevor
      -- diese Aktion bei ihm ist – dann wenden alle sie an derselben Grenze an
      local s = self.step
      if s and self.stepOn then
        self.ex:send({ t = "step_hold", e = s.epoch, bnd = s.done })
        self.stepHold = true
      end
    end
    -- Gelände lässt sich nur über den Karten-Abgleich übertragen (die
    -- TF3-Referenz hat keinen Befehl, der einzelne Geländehöhen setzt).
    if self.api.isTerrainChange and self.api.isTerrainChange(param) then
      self:onTerrainChange(now)
    end
  end
end

-- Geländeformung: Der Gastgeber verteilt danach automatisch seine Karte an
-- alle. Formt ein Mitspieler Gelände, holt er sich die Karte des Gastgebers
-- neu (seine Änderung wird zurückgesetzt) – so sehen alle dieselbe Landschaft.
-- Mehrere Pinselstriche hintereinander werden zu einem Abgleich gebündelt.
function Session:onTerrainChange(now)
  self.stats.terrain = (self.stats.terrain or 0) + 1
  self.terrainSyncAt = now + self.terrainSyncDelay
  if self:isHost() then
    self.notice = "Gelände geändert – die Karte wird gleich an alle Mitspieler verteilt."
  else
    self.notice = "Gelände formen kann nur der Gastgeber übertragen – deine Änderung wird mit dem nächsten Karten-Abgleich zurückgesetzt."
  end
  self:log(self.notice)
end

function Session:checkTerrainSync(now)
  if not self.terrainSyncAt or now < self.terrainSyncAt then return end
  if self:busy() or #self.dirtyAreas > 0 or self.pendingSave then return end
  self.terrainSyncAt = nil
  self:requestResync("Gelände")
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
    else
      keep[#keep + 1] = d
    end
  end
  self.dirtyAreas = keep

  -- 2) Fahrzeuge/Linien (1x pro Sekunde, nicht während Fremd-Operationen)
  if (force or not self:busy()) and (force or self:every("fleet", self.stepOn and 0.25 or 1.0, now)) then
    for _, op in ipairs(self.fleet:scan()) do self:sendOp("fleet", op) end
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

-- Schreibt die Kennung für die Bridge. Klappt das in keinem der Austausch-
-- ordner (Exchange.DIRS), wird es alle PROBE_RETRY Sekunden erneut versucht.
local PROBE_RETRY = 3.0
local PROBE_REFRESH = 30.0

function Session:writeProbe()
  self.userDataFolder = self.api.userDataFolder and self.api.userDataFolder() or nil
  local ok, err = self.ex:writeProbe({
    modVersion = Session.VERSION,
    userDataFolder = self.userDataFolder,
    saveGames = self.api.saveGameNames and self.api.saveGameNames() or {},
  })
  if ok then
    if self.probeOk == false then
      self:log("Austausch funktioniert jetzt – Ordner " .. tostring(self.ex:dir()) .. " ist beschreibbar")
    end
    self.probeOk = true
    self.probeError = nil
  else
    local msg = tostring(err)
    if self.probeOk ~= false or msg ~= self.probeError then
      self:log("Kann in keinen Austauschordner schreiben (" .. msg .. "). "
        .. "Bitte diese Zeile aus dem Spiel-Log melden – die Mod versucht es alle " .. PROBE_RETRY .. " s erneut.")
    end
    self.probeOk = false
    self.probeError = msg
  end
  return ok
end

function Session:tick(now, wallClock)
  if self:every("probe", self.probeOk == false and PROBE_RETRY or PROBE_REFRESH, now) then
    self:writeProbe()
  end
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
    local stepOn = self:stepMode()
    if stepOn ~= self.stepOn then self:onStepModeChange(stepOn, now) end
    if self.dettest then
      -- Determinismus-Test: kein normaler Betrieb, das Spiel steht still
      self:dettestTick(now)
    elseif stepOn then
      self:stepTick(now)
    else
      if self:isActive() then self:processApplyQueue(now) end
      self:captureLocal(now)
      self:lockstep(now)
      self:syncCheck(now)
    end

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

    if not self.dettest and not (self.stepOn and not self.step) then self:checkTerrainSync(now) end

    if self:every("persist", 10.0, now) or (self.persistDirty and self:every("persistDirty", 0.5, now)) then
      self.persistDirty = false
      self:persist(false)
    end
    self:doPendingSave(now)
  end

  self.ex:flush(now)

end

function Session:persist(force, cb)
  local ok, s = pcall(json.encode, self.store)
  if not ok then
    if cb then cb(false) end
    return
  end
  if force or s ~= self.lastPersisted then
    self.lastPersisted = s
    self.api.persist(self.store, cb)
  elseif cb then
    cb(true)
  end
end

-- Aktionen aus der Oberfläche ---------------------------------------------------

-- Karte neu abgleichen. Vom Gastgeber: alle Mitspieler bekommen seine Karte;
-- von einem Mitspieler: nur er selbst.
function Session:requestResync(reason)
  self.ex:send({ t = "resync_request", reason = reason })
  if self:isHost() then
    self.notice = "Karte wird an alle Mitspieler verteilt" .. (reason and (" (" .. reason .. ")") or "") .. "."
  else
    self.notice = "Karten-Abgleich angefordert – der Gastgeber speichert, danach wird die Karte geladen."
  end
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


-- Determinismus-Test (experimentell) ---------------------------------------------
--
-- Frage: Rechnet die Simulation von TF3 auf allen Rechnern exakt gleich, wenn
-- alle aus demselben Spielstand dieselbe Anzahl Simulationsschritte rechnen?
-- Nur dann wäre ein echter Lockstep wie bei OpenTTD / Age of Empires möglich.
-- Die Schritte rechnet der dokumentierte Debug-Befehl
-- api.cmd.debug.makeGamePerformSimulationStepsCmd (siehe game_api.lua).
-- Ablauf und Auswertung steuert der Gastgeber (bridge/tpf3mp/core.py).

function Session:requestDettest()
  if not self:isHost() then return end
  if self.dettest then
    self.notice = "Determinismus-Test läuft bereits."
    return
  end
  self.ex:send({ t = "dettest_request" })
  self.notice = "Determinismus-Test angefordert …"
end

-- Gastgeber: denselben Spielstand laden wie die Mitspieler
function Session:onDettestLoad(msg)
  if not self:isHost() then return end
  self.notice = "Determinismus-Test: lade die Karte '" .. tostring(msg.name) .. "' neu …"
  self:log(self.notice)
  if not self.api.loadGame(msg.name) then
    self.notice = "Determinismus-Test: bitte jetzt '" .. tostring(msg.name) .. "' von Hand laden (Hauptmenü > Spiel laden)."
    self:log(self.notice)
  end
end

function Session:onDettestRun(msg)
  local d = self.dettest
  if not d or d.id ~= msg.id then
    -- Auftrag stand nicht im Spielstand (z.B. von Hand geladen): trotzdem mitmachen
    d = { id = msg.id }
    self.dettest = d
  end
  d.plan = type(msg.plan) == "table" and msg.plan or d.plan or {}
  d.phase, d.round, d.stage, d.at = "run", 0, "measure", nil
  self.api.setGameSpeed(0)
  self.notice = "Determinismus-Test: alle Rechner rechnen …"
  self:log(self.notice)
end

function Session:onDettestDone(msg)
  self.dettest = nil
  self.store.dettest = nil
  self.persistDirty = true
  self.dettestResult = { ok = msg.ok, text = msg.text, rows = msg.rows }
  self.notice = tostring(msg.text)
  self:log(self.notice)
  for _, r in ipairs(type(msg.rows) == "table" and msg.rows or {}) do
    self:log(string.format("  %s: %s", r.round == 0 and "Start" or ("nach " .. tostring(r.steps) .. " Schritten"),
      r.same and "gleich" or ("verschieden – " .. table.concat(r.diff or {}, ", "))))
  end
  -- Takt wieder freigeben: das Anhalten für den Test ist kein Tempo-Wunsch
  self.pacer.userSpeed, self.pacer.lastSet = nil, nil
  self.timesync.lastSet = nil
end

function Session:dettestReport(fields)
  local d = self.dettest
  local msg = { t = "dettest_result", id = d.id, round = d.round }
  for k, v in pairs(fields) do msg[k] = v end
  self.ex:send(msg)
end

function Session:dettestTick(now)
  local d = self.dettest
  if self.api.getGameSpeed() ~= 0 then self.api.setGameSpeed(0) end
  if d.phase ~= "run" then
    -- warten auf das Startsignal des Gastgebers
    d.since = d.since or now
    if now - d.since > DETTEST_WAIT_TIMEOUT then
      self:log("Determinismus-Test: kein Startsignal – Test verworfen, normal weiter.")
      self.dettest, self.store.dettest, self.persistDirty = nil, nil, true
    end
    return
  end
  if d.stage == "measure" then
    local plan = d.plan or {}
    local steps = 0
    for i = 1, d.round do steps = steps + (tonumber(plan[i]) or 0) end
    local ok, fp = pcall(self.api.simFingerprint)
    if not ok then
      self:dettestReport({ err = "Messung fehlgeschlagen: " .. tostring(fp) })
      d.stage = "reported"
      return
    end
    self:dettestReport({ steps = steps, fp = fp })
    if d.round >= #plan then
      d.stage = "reported"
      self.notice = "Determinismus-Test: fertig gerechnet, Gastgeber vergleicht …"
      return
    end
    d.stage, d.at = "stepping", now
    local n = tonumber(plan[d.round + 1]) or 0
    local round = d.round
    self.api.performSimulationSteps(n, function(success, err)
      if self.dettest ~= d or d.round ~= round or d.stage ~= "stepping" then return end
      if success then
        d.stage, d.at = "settle", self.api.clock()
      else
        self:dettestReport({ err = "Simulationsschritte: " .. tostring(err or "Befehl fehlgeschlagen") })
        d.stage = "reported"
      end
    end)
  elseif d.stage == "stepping" then
    if now - d.at > DETTEST_STEP_TIMEOUT then
      self:dettestReport({ err = "keine Rückmeldung vom Befehl 'Simulationsschritte'" })
      d.stage = "reported"
    end
  elseif d.stage == "settle" then
    if now - d.at >= DETTEST_SETTLE then
      d.round = d.round + 1
      d.stage = "measure"
    end
  end
end

-- Schritt-Lockstep (experimentell) ------------------------------------------------
--
-- Der Determinismus-Test hat gezeigt: aus demselben Spielstand rechnen alle
-- Rechner mit derselben Anzahl Simulationsschritten exakt dasselbe. Darauf
-- baut dieser Modus: das Spiel steht still (Tempo 0), der Gastgeber
-- (bridge/tpf3mp/core.py) gibt Runden vor ("turn": rechne k Schritte), und
-- jede Runde rechnet hier der Befehl api.cmd.debug.makeGamePerformSimulationStepsCmd.
-- An jeder Rundengrenze werden erst die eigenen Änderungen erfasst (mit der
-- Grenze "bnd"), dann die fälligen Fremd-Aktionen (Grenze "at") angewendet,
-- dann die nächste Runde gerechnet. Alle checkEvery Runden gehen exakte
-- Messwerte an den Gastgeber.

function Session:stepMode()
  local st = self.ex.status
  return st ~= nil and st.stepMode == true and st.lobbyStarted ~= false
end

function Session:onStepModeChange(on, now)
  self.stepOn = on
  -- Runden brauchen kurze Wege: Status und Ausgang öfter lesen/schreiben
  self.ex.statusInterval = on and STEP_EXCHANGE or 0.25
  self.ex.flushInterval = on and STEP_EXCHANGE or 0.1
  if on then
    self.api.setGameSpeed(0)
    self:log("Schritt-Lockstep an: das Spiel steht still und rechnet nur die Runden des Gastgebers")
    return
  end
  self.step = nil
  self.syncLosesBuilds, self.syncBuildWarned = nil, nil
  if self.store.stepMode then self.store.stepMode = nil; self.persistDirty = true end
  -- Die Spiele laufen wieder selbst (Takt über die Spielzeit)
  self.pacer.userSpeed, self.pacer.lastSet = nil, nil
  self.timesync.lastSet = nil
  if self:isHost() then
    local speed = tonumber(self.stepSpeed) or 1
    self.pacer:setUserSpeed(speed)
    self.api.setGameSpeed(speed)
  end
  self:log("Schritt-Lockstep aus: die Spiele laufen wieder selbst")
end

function Session:onStepStart(msg, now)
  if not (self.step and self.step.epoch == msg.e) then
    -- Alle Rechner stehen jetzt auf demselben Spielstand: Infrastruktur und
    -- Fuhrpark neu einlesen. Der Stand vom Sitzungsstart kann leer oder veraltet
    -- sein (im Spiel: Mitspieler meldete "Gleise/Straßen: 0 statt 15"); ein
    -- Vergleich mit so einem Stand würde die ganze Umgebung als "neu gebaut"
    -- melden. Was seit dem Laden gebaut wurde, gilt damit als Teil der Karte
    -- (während des Abgleichs werden Aktionen ohnehin abgewiesen).
    self.dirtyAreas = {}
    self.syncLosesBuilds, self.syncBuildWarned = nil, nil
    self.infra:fullScan()
    self.fleet:baseline()
  end
  self.step = { epoch = msg.e, done = 0, issued = 0, turns = {}, total = 0, stepping = false,
    measure = true, gt = nil, oob = 0, checkEvery = math.max(1, tonumber(msg.checkEvery) or 25),
    stepsPerTurn = tonumber(msg.steps) }
  if msg.speed ~= nil then self.stepSpeed = msg.speed end
  -- Fremd-Aktionen einer früheren Epoche stecken im geladenen Spielstand oder
  -- kommen als Rückstand dieser Epoche neu
  local keep = {}
  for _, m in ipairs(self.applyQueue) do
    if m.e == msg.e then keep[#keep + 1] = m end
  end
  if #keep < #self.applyQueue then
    self:log(string.format("Schritt-Lockstep: %d Aktion(en) aus der Zeit vor dem Abgleich verworfen",
      #self.applyQueue - #keep))
  end
  self.applyQueue = keep
  self.api.setGameSpeed(0)
  self.notice = "Schritt-Lockstep läuft – alle Rechner rechnen dieselben Simulationsschritte."
  self:log("Schritt-Lockstep: Runden beginnen (Epoche " .. tostring(msg.e) .. ")")
end

-- Tempo im Schritt-Lockstep: nur der Gastgeber setzt es (für alle)
function Session:requestSpeed(speed, now)
  speed = tonumber(speed)
  if not speed then return end
  now = now or self.api.clock()
  if self.lastSpeedReq == speed and now - (self.lastSpeedReqAt or -math.huge) < STEP_SPEED_REPEAT then return end
  self.lastSpeedReq, self.lastSpeedReqAt = speed, now
  self.ex:send({ t = "speed_request", speed = speed })
  self:log("Tempo-Wunsch an den Gastgeber: " .. (speed == 0 and "Pause" or (speed .. "x")))
end

-- Sind alle eigenen Bauaktionen alt genug, um sie einzulesen?
function Session:dirtyReady(now)
  for _, d in ipairs(self.dirtyAreas) do
    if now - d.at < BUILD_EVENT_DELAY then return false end
  end
  return true
end

function Session:sendStepCheck(s)
  local ok, fp = pcall(self.api.simFingerprint, { noIds = true })
  if not ok then fp = { err = "?: " .. tostring(fp) } end
  self.ex:send({ t = "step_check", e = s.epoch, n = s.done, fp = fp,
    infra = self.infra:fingerprint(), fleet = self.fleet:fingerprint(),
    moneyPending = self.moneyPending ~= 0 and self.moneyPending or nil })
end

-- Der Gastgeber gibt die Kasse vor: die an einer Prüfung gemessene Differenz
-- wird gebucht (wirkt im nächsten Schritt). Bis zur Rückmeldung zählt sie als
-- "unterwegs", damit die nächste Prüfung sie nicht noch einmal korrigiert.
function Session:onMoneyFix(msg)
  local s = self.step
  local amount = tonumber(msg.amount)
  if not s or msg.e ~= s.epoch or not amount or amount == 0 then return end
  self.moneyPending = (self.moneyPending or 0) + amount
  self.stats.moneyFixes = (self.stats.moneyFixes or 0) + 1
  self:log(string.format("Kasse an den Gastgeber angeglichen (Runde %s): %+d", tostring(msg.n), amount))
  self.api.bookMoney(amount, function()
    self.moneyPending = (self.moneyPending or 0) - amount
  end)
end

-- Eigene Änderungen an dieser Grenze erfassen; ein "step_hold" danach freigeben
function Session:stepCapture(now, force)
  self:captureLocal(now, force)
  if self.stepHold and #self.dirtyAreas == 0 then
    local s = self.step
    self.stepHold = nil
    if s then self.ex:send({ t = "step_release", e = s.epoch }) end
  end
end

-- Worauf wartet die Mod in den Runden? Nach STEP_WAIT_REPORT ohne Fortschritt
-- ins Protokoll und an die Bridge (dort steht es im Konsolenfenster).
function Session:noteStepWait(s, now, what)
  if now - (s.progressAt or now) < STEP_WAIT_REPORT then return end
  if now - (s.waitReportAt or -math.huge) < STEP_WAIT_REPORT then return end
  s.waitReportAt = now
  local secs = math.floor(now - s.progressAt + 0.5)
  self:log(string.format("Schritt-Lockstep: warte seit %d s – %s (Runde %d)", secs, what, s.done + 1))
  self.ex:send({ t = "step_wait", e = s.epoch, n = s.done + 1, secs = secs, what = what })
end

-- Ausführliches Protokoll an? (Bridge-Einstellung "ausfuehrlich", Standard an)
function Session:tracing()
  local st = self.ex.status
  return st ~= nil and st.trace ~= false
end

-- Alle STEP_TRACE_EVERY s: kompletter Zustand der Runden an die Bridge. Damit
-- steht im Konsolenfenster, woran es hängt (auch wenn die Runden stehen).
function Session:sendStepTrace(now)
  if not self:every("stepTrace", STEP_TRACE_EVERY, now) then return end
  local s = self.step
  local q = self.applyQueue[1]
  local okSpeed, speed = pcall(self.api.getGameSpeed)
  local okGt, gt = pcall(self.api.getGameTime)
  local st = self.ex.status or {}
  self.ex:send({ t = "step_trace", e = s and s.epoch or false,
    done = s and s.done, issued = s and s.issued, turnsWaiting = s and (function()
      local c = 0
      for _ in pairs(s.turns) do c = c + 1 end
      return c
    end)(),
    stepping = (s and s.stepping) and math.floor((now - s.stepAt) * 10 + 0.5) / 10 or false,
    current = self.current and ((self.current.msg and self.current.msg.kind or "?") .. " #"
      .. tostring(self.current.msg and self.current.msg.gseq)) or false,
    queue = #self.applyQueue, nextAt = q and q.at, dirty = #self.dirtyAreas, hold = self.stepHold == true,
    speed = okSpeed and speed or "?", stepSpeed = self.stepSpeed, gt = okGt and gt or "?",
    inRead = self.ex.inRead, inSeq = st.inSeq, outSeq = self.ex.outSeq, exErrors = self.ex.errors,
    exError = self.ex.lastError, doneResent = self.stats.doneResent, oob = self.stats.oob,
    lostBuilds = self.stats.lostBuilds })
end

function Session:stepTick(now)
  -- Das Spiel steht still. Eine Tempo-Taste des Spiels wird zum Wunsch an
  -- den Gastgeber, das Spiel wird sofort wieder angehalten.
  local speed = self.api.getGameSpeed()
  if speed ~= 0 then
    self.api.setGameSpeed(0)
    self:requestSpeed(speed, now)
  end
  self:sendStepTrace(now)
  local s = self.step
  if not s then
    -- Abgleich läuft oder die Runden haben noch nicht begonnen
    self:captureLocal(now)
    return
  end
  if s.progressDone ~= s.done or not s.progressAt then
    s.progressDone, s.progressAt = s.done, now
  end
  if s.stepping then
    self:noteStepWait(s, now, "Befehl 'Simulationsschritte' (" .. tostring(s.stepsPerTurn) .. ") ohne Rückmeldung")
    if now - s.stepAt > STEP_TIMEOUT then
      s.stepping = false
      self:log("Schritt-Lockstep: keine Rückmeldung vom Befehl 'Simulationsschritte'")
      self.ex:send({ t = "turn_done", e = s.epoch, n = s.done + 1, err = "Zeitüberschreitung" })
      self.step = nil
    end
    return
  end
  -- Messen direkt nach den Schritten, vor den Aktionen dieser Grenze
  local gt = self.api.getGameTime()
  if s.measure then
    s.measure, s.gt = false, gt
    self.ex:send({ t = "turn_done", e = s.epoch, n = s.done, gt = gt, total = s.total })
    s.doneSentAt = now
    if s.done % s.checkEvery == 0 then self:sendStepCheck(s) end
  elseif s.gt and math.abs(gt - s.gt) > 1e-6 then
    -- Zwischen den Runden darf die Spielzeit nicht weiterlaufen
    s.oob, s.gt = s.oob + 1, gt
    self.stats.oob = (self.stats.oob or 0) + 1
    self:log("Schritt-Lockstep: die Spielzeit lief außerhalb der Runden weiter (Tempo-Taste?) – "
      .. "die nächste Prüfung zeigt, ob das Spiel abweicht")
  end
  if self.current then
    self:noteStepWait(s, now, "Aktion eines Mitspielers wird angewendet")
    if now - self.current.startedAt > APPLY_TIMEOUT then self:finishApply(false, "Zeitüberschreitung") end
    return
  end
  -- Fällige Fremd-Aktionen dieser Grenze (in der Reihenfolge des Gastgebers)
  local msg = self.applyQueue[1]
  if msg and (tonumber(msg.at) or 0) <= s.done then
    if msg.kind == "build" and #self.dirtyAreas > 0 then
      -- eigene Bauaktionen zuerst senden (danach wird der Bereich still eingelesen)
      if not self:dirtyReady(now) then
        self:noteStepWait(s, now, "eigene Bauaktion wird erfasst")
        return
      end
      self:stepCapture(now, true)
    end
    table.remove(self.applyQueue, 1)
    if (tonumber(msg.at) or 0) < s.done then self.stats.lateApply = (self.stats.lateApply or 0) + 1 end
    if self:tracing() then
      self:log(string.format("Runde %d: wende Aktion #%s (%s) von %s an (Grenze %s)", s.done, tostring(msg.gseq),
        tostring(msg.kind), tostring(msg.from), tostring(msg.at)))
    end
    self:applyNow(msg, now)
    return
  end
  local steps = s.turns[s.done + 1]
  if not steps then
    -- Warten auf die nächste Runde: eigene Änderungen gleich erfassen, damit
    -- sie den Gastgeber erreichen, bevor er die nächste Runde vergibt – dann
    -- wenden alle sie an derselben Grenze an
    if tonumber(self.stepSpeed) == 0 then
      s.progressAt = now          -- Pause: es kommen absichtlich keine Runden
    else
      -- Ging unser "Runde fertig" unterwegs verloren, wartet der Gastgeber auf
      -- uns und wir auf ihn: Meldung wiederholen (er nimmt nur das Höchste)
      if s.doneSentAt and now - s.doneSentAt > STEP_DONE_RESEND then
        s.doneSentAt = now
        self.stats.doneResent = (self.stats.doneResent or 0) + 1
        self.ex:send({ t = "turn_done", e = s.epoch, n = s.done, gt = s.gt, total = s.total, again = true })
      end
      self:noteStepWait(s, now, "Runde " .. (s.done + 1) .. " vom Gastgeber nicht angekommen (zuletzt erhalten: "
        .. tostring(s.issued) .. ")")
    end
    self:stepCapture(now)
    return
  end
  -- Eigene Änderungen gehören zu dieser Grenze: erst erfassen, dann rechnen
  if not self:dirtyReady(now) then
    self:noteStepWait(s, now, "eigene Bauaktion wird erfasst")
    return
  end
  self:stepCapture(now, true)
  local n = s.done + 1
  s.turns[n] = nil
  s.stepping, s.stepAt, s.stepsPerTurn = true, now, steps
  local trace = self:tracing()
  if trace then self:log(string.format("Runde %d: rechne %d Schritt(e) (Spielzeit %.3f)", n, steps, gt)) end
  self.api.performSimulationSteps(steps, function(ok, err)
    if self.step ~= s or not s.stepping then
      self:log(string.format("Runde %d: Rückmeldung kam zu spät (Runden inzwischen neu gestartet)", n))
      return
    end
    s.stepping = false
    if trace then
      self:log(string.format("Runde %d: gerechnet in %d ms (%s)", n,
        math.floor((self.api.clock() - s.stepAt) * 1000 + 0.5), ok and "ok" or tostring(err)))
    end
    if not ok then
      self:log("Schritt-Lockstep: Runde " .. n .. " nicht gerechnet: " .. tostring(err))
      self.ex:send({ t = "turn_done", e = s.epoch, n = n, err = tostring(err or "Befehl fehlgeschlagen") })
      self.step = nil
      return
    end
    s.done, s.total, s.measure = n, s.total + steps, true
  end)
end

-- Daten für die Oberfläche ----------------------------------------------------

function Session:viewModel(now)
  local st = self.ex.status or {}
  local me = self:playerId()
  local myCam = self.api.getCamera()
  local players = {}
  for _, p in ipairs(st.players or {}) do
    local pres = self.presence.remote[p.id]
    local focus = Presence.focus(pres)
    players[#players + 1] = {
      id = p.id, name = p.name, color = p.color, state = p.state,
      connected = p.connected, isMe = p.id == me,
      tool = pres and Presence.describeTool(pres.tool) or (p.id == me and "du" or "–"),
      focus = focus,
      distance = (focus and myCam) and util.dist2d(focus, myCam) or nil,
      ready = p.ready, drift = p.drift,
      following = self.followPid == p.id,
    }
  end
  local sync, speed
  local s = self.step
  if self.stepOn then
    if s then
      local behind = s.issued - s.done
      sync = string.format("Schritt-Lockstep · Runde %d · %s Schritte/Runde%s", s.done, tostring(s.stepsPerTurn or "?"),
        behind > 1 and (" · " .. behind .. " Runden im Rückstand") or "")
    else
      sync = "Schritt-Lockstep · Abgleich läuft"
    end
    speed = self.stepSpeed
  elseif self:isHost() then
    sync = self.pacer.waitingFor and ("warte auf " .. self.pacer.waitingFor) or "Taktgeber (Lockstep)"
    speed = self.pacer.userSpeed
  else
    sync = self.timesync.state
    speed = self.timesync.hostSpeed
  end
  return {
    bridge = self.ex.status ~= nil,
    exchangeErrors = self.ex.errors, exchangeError = self.ex.lastError,
    exchangeOk = self.probeOk, probeError = self.probeError, modVersion = Session.VERSION,
    userDataFolder = self.userDataFolder, exchangeDir = self.ex:dir(),
    role = st.role, me = me, active = self:isActive(), started = self.started,
    company = st.company, money = self.api.getMoney(), vehicles = self.fleet:count(),
    connected = st.connected, host = st.hostAddress, players = players,
    sync = sync, speed = speed, stepMode = self.stepOn, turn = s and s.done or nil,
    queue = #self.applyQueue, stats = self.stats, notice = self.notice,
    chat = self.chat, log = self.logLines,
    syncInfo = self.syncInfo, lobbyStarted = st.lobbyStarted ~= false,
    dettest = self.dettest and (self.dettest.phase == "run"
      and string.format("Runde %d von %d", (self.dettest.round or 0) + 1, #(self.dettest.plan or {}) + 1)
      or "wartet") or nil,
    dettestResult = self.dettestResult,
  }
end

return Session
