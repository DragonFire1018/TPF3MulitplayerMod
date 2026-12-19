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
--   * Lockstep (umschaltbar), zwei Arten:
--     - Gleichtakt (Standard): das Spiel läuft flüssig im normalen Tempo, der
--       Gastgeber gibt nur eine Grenze vor, bis zu der es laufen darf.
--       Fremde Aktionen führt der Simulationsteil (engine_exec.lua) genau zu
--       ihrer Spielzeit aus – auf jedem PC im selben Simulationsschritt
--       (taktTick).
--     - Runden: das Spiel steht still, der Gastgeber gibt Runden vor, jede
--       Runde rechnet hier eine feste Anzahl Simulationsschritte (stepTick).

local json = require "/lanmp/json.lua"
local util = require "/lanmp/util.lua"
local Exchange = require "/lanmp/exchange.lua"
local Infra = require "/lanmp/infra.lua"
local Watch = require "/lanmp/watch.lua"
local Fleet = require "/lanmp/fleet.lua"
local TimeSync = require "/lanmp/timesync.lua"
local Presence = require "/lanmp/presence.lua"

local Session = {}
Session.__index = Session

Session.VERSION = "0.5.33"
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
local TAKT_POS_EVERY = 0.1        -- s: eigene Spielzeit an den Gastgeber
local CAMSCAN_TAKT = 1.0          -- s: Kamera-Scan im Gleichtakt (0.5.26)
local TAKT_ACTIVE = 1.0           -- s nach einer Eingabe gilt man als "baut gerade"
local TAKT_READ_EVERY = 0.1       -- s: Ergebnisse des Simulationsteils lesen (state:get() kopiert den ganzen Zustand)
local TAKT_ACK_EVERY = 0.25       -- s: gelesene Ergebnisse dem Simulationsteil bestätigen
local TAKT_ENGINE_WAIT = 3000     -- ms Spielzeit ohne Antwort des Simulationsteils -> Notbetrieb
local TAKT_EPOCH_RESEND = 2       -- s: Epoche erneut ansagen, solange der Simulationsteil schweigt
local TAKT_TIME_SLACK = 10000     -- ms: so weit darf timeBuilt/purchaseTime von der Spielzeit abweichen
local TAKT_BUILD_DELAY = 0.15     -- s nach "builder.proposalApply", bis eingelesen wird (Gleichtakt)
local TAKT_MARK_WAIT = 30         -- s: Bauverbotszone einer noch nicht ausgeführten Aktion

-- opts: api (Adapter), backend (Userdata-Zugriff für den Austausch, siehe
--       exchange.lua), store (persistente Tabelle aus dem Spielstand), config
function Session.new(opts)
  local self = setmetatable({}, Session)
  self.api = opts.api
  self.config = opts.config or {}
  self.syncPeriod = self.config.syncPeriod or 20
  self.terrainSyncDelay = self.config.terrainSyncDelay or TERRAIN_SYNC_DELAY
  -- Gleichtakt: fremde Aktionen führt der GUI-Teil aus (mit Rückruf), der
  -- Simulationsteil misst nur. Im Spiel gesehen (0.5.17): im Simulationsschritt
  -- sind Rückrufe gesperrt; ohne Rückruf erschienen dort Gleise, Straßen,
  -- Signale und Haltestellen nicht, neue Linien/Fahrzeuge waren nicht
  -- zuzuordnen. Nur Bahnhöfe/Depots kamen an.
  self.taktGuiApply = self.config.taktGuiApply ~= false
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
  -- 0.5.28: Bäume/Steine und Gelände durch Nachsehen (die Spiel-Ereignisse kommen nicht an)
  self.assetWatch = Watch.Assets.new(self.api, log)
  self.terrainWatch = Watch.Terrain.new(self.api, log)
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

-- gtm (Gleichtakt): Spielzeit in ms, zu der die Aktion in diesem Spiel
-- geschah – dann führen alle anderen sie aus.
function Session:sendOp(kind, data, gtm)
  self.lseq = self.lseq + 1
  local s = self.step
  if s and s.style == "takt" and gtm == nil then gtm = self.api.getGameTimeMs() end
  self.ex:send({ t = "op", lseq = self.lseq, inst = self.instance, kind = kind, data = data,
    gt = self.api.getGameTime(), bnd = s and s.done or nil, e = s and s.epoch or nil,
    gtm = s and s.style == "takt" and gtm or nil })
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
    local s = self.step
    if s and s.style == "takt" and msg.e == s.epoch then
      self:taktReceive(s, msg, now)
    elseif self:isActive() and self.started then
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
  elseif t == "grant" then
    local s = self.step
    if s and s.style == "takt" and msg.e == s.epoch then
      s.takt.grant = { g = tonumber(msg.g) or 0, m = tonumber(msg.m) or 450, r = tonumber(msg.r) or 650,
        why = msg.why, at = now }
      if msg.speed ~= nil then self.stepSpeed = msg.speed end
    elseif msg.e ~= nil and self.unknownEpoch ~= msg.e then
      self.unknownEpoch = msg.e
      self:log("Gleichtakt: Grenze einer unbekannten Epoche empfangen ("
        .. (s and ("eigene " .. tostring(s.epoch)) or "kein Gleichtakt gestartet") .. ")")
      self.ex:send({ t = "step_unknown", e = msg.e, have = s and s.epoch or "keine" })
    end
  elseif t == "zone" then
    -- Ein Mitspieler hat gerade gebaut: dort bis zur Ausführung nicht bauen
    if type(msg.area) == "table" and msg.from then
      self.buildMarks[msg.from] = { area = msg.area, ["until"] = now + TAKT_MARK_WAIT, noBuild = true }
    end
  elseif t == "step_start" then
    self:onStepStart(msg, now)
  elseif t == "step_pause" then
    if self.step then self:log("Lockstep: Abgleich (" .. tostring(msg.reason) .. ") – Runden/Takt ruhen") end
    self:taktStop()
    self.step = nil
    -- Mitspieler laden gleich die Karte des Gastgebers: eigene Bauten bis
    -- dahin gehen verloren (der Gastgeber nimmt im Abgleich keine an)
    if not self:isHost() then self.syncLosesBuilds = true end
    -- 0.5.25: Der Gastgeber ist nach dem Abgleich meist zuerst wieder im Spiel.
    -- Bis alle denselben Stand geladen haben, warnt die Spielleiste: nicht bauen.
    self.syncWait = true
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
  self.store.detOrder = (msg.stepMode and det.order == false) and false or nil
  self.store.detTowns = (msg.stepMode and det.towns == false) and false or nil
  -- Ablauf: kurz warten (laufende Bauaktion abschließen), dann alle noch nicht
  -- gesendeten lokalen Änderungen erfassen und den Mod-Zustand sichern, dann
  -- – sobald der Engine-Zustand ihn übernommen hat – speichern.
  self.pendingSave = { name = msg.name, stage = "capture", at = self.api.clock() + 0.5,
    hostKeeps = msg.hostKeeps and true or nil }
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
    -- 0.5.30: Stand der Aktionen, der mit in den Spielstand geht. Lädt der
    -- Gastgeber nicht neu, sagt er der Bridge damit, was die Mitspieler nach
    -- dem Laden noch nachholen müssen.
    local sy = self.store.sync
    ps.sync = { inst = sy.inst or self.instance, lseq = sy.lseq or 0, gseq = sy.gseq or self.appliedGseq or 0 }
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
      if self.stepOn and not self.step and not ps.hostKeeps then self.syncLosesBuilds = true end
      self.ex:send({ t = "saved", name = ps.name, ok = true, sync = ps.sync })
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
      if area and msg.from then
        -- war dort eine Bauverbotszone, bleibt sie noch kurz (bis der Bau sichtbar ist)
        local prev = self.buildMarks[msg.from]
        self.buildMarks[msg.from] = { area = area, ["until"] = now + MARKER_TTL,
          noBuildUntil = (prev and prev.noBuild) and now + 1.5 or nil }
      end
      self.api.applyBuild(msg.data, function(success, e)
        if area then self.infra:scanArea(area, true) end
        self:afterForeignBuild(area, msg.data, self.api.clock and self.api.clock() or now)
        if not success and type(msg.data) == "table" and msg.data.terrain then self:onTerrainApplyFailed(e, now) end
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
  local s = self.step
  if s and s.style == "takt" and s.takt then
    -- Gleichtakt: ausgeführt wird nach Zeit, nicht nach gseq
    self:taktSyncGseq(s.takt)
  elseif msg.gseq then
    self.appliedGseq = msg.gseq
    self.store.sync.gseq = msg.gseq
    self.persistDirty = true
  end
  local dbg = nil
  if msg.kind == "build" and self.api and self.api.takeBuildLog then
    local okL, lines = pcall(self.api.takeBuildLog)
    if okL then dbg = lines end
  end
  self.ex:send({ t = "applyResult", gseq = msg.gseq, ok = ok, err = err, dbg = dbg })
end

function Session:busy()
  return self.current ~= nil or #self.applyQueue > 0
end

-- Lokale Änderungen erfassen --------------------------------------------------

function Session:onGuiEvent(id, name, param, now)
  if not self.started then return end
  local isBuild = self.api.isBuildEvent and self.api.isBuildEvent(id, name) or name == "builder.proposalApply"
  local s = self.step
  if s and s.style == "takt" then self:taktActivity(s, id, name, now) end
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
    if area and s and s.style == "takt" then
      -- Gleichtakt: Zeitpunkt der Aktion in diesem Spiel. Für Bauwerke nennt das
      -- Spiel ihn exakt (timeBuilt), sonst gilt die Spielzeit jetzt.
      local gtNow = self.api.getGameTimeMs()
      local at = self:taktPlausible(self.api.eventTime and self.api.eventTime(param), gtNow, "timeBuilt")
      self.dirtyAreas[#self.dirtyAreas + 1] = { area = area, at = now, gtm = at or gtNow }
      -- niemand sonst darf diese Spielzeit erreichen, bevor die Aktion bei ihm ist
      self.ex:send({ t = "step_hold", e = s.epoch, gt = at or gtNow, area = area })
      self.stepHold = true
      if self:tracing() then
        self:log(string.format("Gleichtakt: eigene Bauaktion bei Spielzeit %.1f s (%s)", (at or gtNow) / 1000,
          at and "timeBuilt" or "Ereignis"))
      end
    elseif area then
      self.dirtyAreas[#self.dirtyAreas + 1] = { area = area, at = now }
      -- Schritt-Lockstep: der Gastgeber soll keine neue Runde vergeben, bevor
      -- diese Aktion bei ihm ist – dann wenden alle sie an derselben Grenze an
      if s and self.stepOn then
        self.ex:send({ t = "step_hold", e = s.epoch, bnd = s.done })
        self.stepHold = true
      end
    end
    -- Geländeformung: das Raster des Vorschlags direkt übertragen
    -- (game_api.readTerrainMod/applyTerrain). Geht das nicht, bleibt nur der
    -- Karten-Abgleich.
    if self.api.isTerrainChange and self.api.isTerrainChange(param) then
      local rec = self.terrainDirect ~= false and self.api.readTerrainMod and self.api.readTerrainMod(param) or nil
      if rec and #rec.cells > 0 then
        self.stats.terrain = (self.stats.terrain or 0) + 1
        rec.area = area
        local takt = s and s.style == "takt"
        self:sendOp("build", { terrain = rec }, takt and self.api.getGameTimeMs() or nil)
        if self:tracing() then
          self:log(string.format("Geländeformung übertragen (%dx%d Raster, %d Zellen)", rec.w, rec.h, #rec.cells))
        end
      else
        self:onTerrainChange(now)
      end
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

-- Fremde Geländeformung ließ sich hier nicht nachbauen: dann eben über den
-- Karten-Abgleich (der Gastgeber verteilt seine Karte), und künftig gleich so.
function Session:onTerrainApplyFailed(err, now)
  if self.terrainDirect ~= false then
    self.terrainDirect = false
    self:log("Geländeformung lässt sich nicht direkt übertragen (" .. tostring(err)
      .. ") – Gelände kommt ab jetzt über den Karten-Abgleich")
  end
  self.terrainSyncAt = now + self.terrainSyncDelay
end

function Session:checkTerrainSync(now)
  if not self.terrainSyncAt or now < self.terrainSyncAt then return end
  if self:busy() or #self.dirtyAreas > 0 or self.pendingSave then return end
  self.terrainSyncAt = nil
  self:requestResync("Gelände")
end

function Session:captureLocal(now, force, buildsOnly)
  if not self:isActive() then return end
  -- 1) Bereiche nach Bauaktionen
  local keep = {}
  local delay = (self.step and self.step.style == "takt") and TAKT_BUILD_DELAY or BUILD_EVENT_DELAY
  for _, d in ipairs(self.dirtyAreas) do
    -- nur nicht, während gerade eine Fremd-Aktion ausgeführt wird (wartende
    -- Fremd-Aktionen ändern die Welt noch nicht)
    if now - d.at >= delay and (force or not self.current) then
      local op = self.infra:scanArea(d.area, false, true)
      if op then self:sendOp("build", op, d.gtm) end
    else
      keep[#keep + 1] = d
    end
  end
  self.dirtyAreas = keep

  if buildsOnly then return end

  -- 2) Fahrzeuge/Linien (1x pro Sekunde, nicht während Fremd-Operationen)
  if (force or not self:busy()) and (force or self:every("fleet", self.stepOn and 0.25 or 1.0, now)) then
    local takt = self.step and self.step.style == "takt"
    local gtNow = takt and self.api.getGameTimeMs() or nil
    for _, op in ipairs(self.fleet:scan()) do
      -- Gleichtakt: ein Kauf hat einen exakten Zeitpunkt (purchaseTime)
      local at = takt and op.bought and self:taktPlausible(op.bought, gtNow, "purchaseTime") or nil
      self:sendOp("fleet", op, at or gtNow)
    end
  end

  -- 3) Sicherheitsnetz: Bereich um die Kamera regelmäßig prüfen
  -- 0.5.26: Im Spiel (0.5.24) war das der einzige Weg, auf dem Bauten erfasst
  -- wurden (die Bau-Ereignisse kamen nicht an, siehe onGuiEvent). Im Gleichtakt
  -- darum öfter (der Zeitstempel ist der Zeitpunkt des Scans) und mit den
  -- Stadtstraßen, die der Bau geteilt hat.
  local takt = self.step and self.step.style == "takt"
  if not self:busy() and #self.dirtyAreas == 0 and self:every("camscan", takt and CAMSCAN_TAKT or 5.0, now) then
    local cam = self.api.getCamera()
    if cam then
      local r = math.min(math.max((cam.dist or 500) * 1.5, 400), 3000)
      local op = self.infra:scanArea({ x = cam.x, y = cam.y, r = r }, false, "auto")
      if op then
        self.stats.camCaptures = (self.stats.camCaptures or 0) + 1
        if self:tracing() then self:log("Bau über den Kamera-Scan erfasst (kein Bau-Ereignis)") end
        self:noteOwnBuild(op, now)
        self:sendOp("build", op)
      end
    end
    self:watchLocal(now)
  end
end

-- Ein eigener Bau formt das Gelände mit; das macht derselbe Bau beim Mitspieler
-- selbst. Diese Höhen gehen darum nicht als Geländeformung hinaus.
function Session:noteOwnBuild(op, now)
  local area = Infra.opArea(op)
  if area and self.terrainWatch then
    self.terrainWatch:suppressArea({ x = area.x, y = area.y, r = area.r + 40 }, now + 6)
  end
  -- 0.5.29: Bäume, die der eigene Bau abräumt, räumt derselbe Bau beim
  -- Mitspieler selbst ab – nicht noch einmal als Baumänderung schicken
  -- (Log 0.5.28: genau diese Änderung scheiterte und lud die Karte neu).
  if area and self.assetWatch then
    pcall(self.assetWatch.scan, self.assetWatch, { x = area.x, y = area.y, r = area.r + 40 }, true)
  end
end

-- Nach einem Fremd-Bau: was er hier verändert hat, ist keine eigene Änderung.
function Session:afterForeignBuild(area, data, now)
  if type(data) == "table" and type(data.terrain) == "table" and data.terrain.area then
    area = data.terrain.area
    -- die Hilfs-Konstruktion des Geländes wieder abräumen (siehe cleanupHelpers)
    self.helperCleanupUntil = now + 60
  end
  if not area then return end
  local big = { x = area.x, y = area.y, r = area.r + 40 }
  if self.terrainWatch then
    self.terrainWatch:suppressArea(big, now + 8)
    pcall(self.terrainWatch.rebase, self.terrainWatch, big)
  end
  if self.assetWatch then pcall(self.assetWatch.scan, self.assetWatch, big, true) end
end

-- Die Hilfs-Konstruktion, die fremdes Gelände formt, soll nicht stehen bleiben.
-- Im Simulationsteil (Gleichtakt) kommt keine Rückmeldung auf Befehle an, dort
-- kann sie nicht gleich nach dem Bauen entfernt werden: Das macht hier die
-- Oberfläche, nach jedem fremden Gelände und einmal nach dem Laden.
function Session:cleanupHelpers(now)
  if self.helperCleanupUntil == nil then self.helperCleanupUntil = now + 30 end
  if now > self.helperCleanupUntil or not self.api.removeTerrainHelpers then return end
  if self:busy() or not self:every("helperCleanup", 5.0, now) then return end
  local ok, n = pcall(self.api.removeTerrainHelpers)
  if ok and type(n) == "number" and n > 0 then
    self:log(string.format("Gelände: %d Hilfs-Konstruktion(en) abgeräumt", n))
  end
end

-- 0.5.28: Bäume/Steine und Geländeformung um den Mauszeiger (einmal je Sekunde).
-- Im Spiel kam kein einziges Ereignis der Werkzeuge an (Log 0.5.26), darum
-- wird nachgesehen statt auf Ereignisse gewartet.
function Session:watchLocal(now)
  if not (self.assetWatch and self.terrainWatch) then return end
  self:cleanupHelpers(now)
  if not self:every("watch", 1.0, now) then return end
  local cursor = self.api.getCursorPos and self.api.getCursorPos() or nil
  self.assetWatch:noteCursor(cursor, now)
  if self.infra and self.infra.noteCursor then self.infra:noteCursor(cursor, now) end
  if cursor and self.api.getAssetGroupsInArea then
    local ok, a = pcall(self.assetWatch.scan, self.assetWatch,
      { x = cursor.x, y = cursor.y, r = Watch.Assets.SCAN_R }, false)
    if not ok then
      self:log("Bäume/Steine: Fehler beim Nachsehen: " .. tostring(a))
    elseif a then
      self.stats.assets = (self.stats.assets or 0) + 1
      self:log(string.format("Bäume/Steine erfasst: %d Gruppe(n) neu, %d weg", #a.add, #a.remove))
      self:sendOp("build", { assets = a })
    end
  end
  if self.api.terrainHeight then
    local ok, list = pcall(self.terrainWatch.tick, self.terrainWatch, cursor, now)
    if not ok then
      self:log("Gelände: Fehler beim Nachsehen: " .. tostring(list))
    else
      for _, rec in ipairs(list) do
        self.stats.terrain = (self.stats.terrain or 0) + 1
        if self.terrainDirect == false then
          -- direkte Übertragung ging schon einmal nicht: Karten-Abgleich
          self:onTerrainChange(now)
        else
          self:log(string.format("Geländeformung erfasst: %dx%d Punkte bei %.0f/%.0f – geht an die Mitspieler",
            rec.w, rec.h, rec.area.x, rec.area.y))
          self:sendOp("build", { terrain = rec })
        end
      end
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
        if self.lastLoggedReq ~= req then
          self.lastLoggedReq = req
          self:log("Tempo-Wunsch an den Gastgeber: " .. (req == 0 and "Pause" or (req .. "x")))
        end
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
      local noBuild = m.noBuild or (m.noBuildUntil ~= nil and now < m.noBuildUntil) or nil
      self.api.setMarker(id, m.area, m.area.r, info and info.color or { 1, 0.5, 0 }, true, noBuild)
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
    self:log("Lockstep an: das Spiel wartet, bis alle dieselbe Karte geladen haben")
    return
  end
  self:taktStop()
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
  self:log("Lockstep aus: die Spiele laufen wieder selbst")
end

function Session:onStepStart(msg, now)
  local style = msg.style == "takt" and "takt" or "runden"
  if style == "takt" and self.step and self.step.epoch == msg.e and self.step.style == "takt" then
    -- Start kam noch einmal (der Gastgeber sah keinen Fortschritt): weiterlaufen
    local t = self.step.takt
    t.checkMs = tonumber(msg.checkMs) or t.checkMs
    if not t.engineOk then t.epochSentAt = nil end
    if msg.speed ~= nil then self.stepSpeed = msg.speed end
    self:log("Gleichtakt: Start der laufenden Epoche erneut erhalten – Grenze " ..
      (t.grant and string.format("%.1f s", t.grant.g / 1000) or "noch keine") ..
      ", Spielzeit " .. string.format("%.1f s", self.api.getGameTimeMs() / 1000))
    return
  end
  if not (self.step and self.step.epoch == msg.e) then
    -- Alle Rechner stehen jetzt auf demselben Spielstand: Infrastruktur und
    -- Fuhrpark neu einlesen. Der Stand vom Sitzungsstart kann leer oder veraltet
    -- sein (im Spiel: Mitspieler meldete "Gleise/Straßen: 0 statt 15"); ein
    -- Vergleich mit so einem Stand würde die ganze Umgebung als "neu gebaut"
    -- melden. Was seit dem Laden gebaut wurde, gilt damit als Teil der Karte
    -- (während des Abgleichs werden Aktionen ohnehin abgewiesen).
    self.dirtyAreas = {}
    self.syncLosesBuilds, self.syncBuildWarned = nil, nil
    if self.syncWait then
      self.syncWait = nil
      self.notice = "Alle Mitspieler sind synchron – es kann wieder gebaut werden."
      self:log(self.notice)
    end
    self.infra:fullScan()
    self.fleet:baseline()
  end
  self:taktStop()
  self.taktPrev = nil
  self.step = { epoch = msg.e, done = 0, issued = 0, turns = {}, total = 0, stepping = false,
    measure = true, gt = nil, oob = 0, checkEvery = math.max(1, tonumber(msg.checkEvery) or 25),
    stepsPerTurn = tonumber(msg.steps), style = style }
  if style == "takt" then self.step.takt = self:taktNew(msg, now) end
  if msg.speed ~= nil then self.stepSpeed = msg.speed end
  -- Fremd-Aktionen einer früheren Epoche stecken im geladenen Spielstand oder
  -- kommen als Rückstand dieser Epoche neu
  local keep = {}
  local had = 0
  for _, m in ipairs(self.applyQueue) do
    -- 0.5.30: Hat der Gastgeber nicht neu geladen, kann er eine nachgeholte
    -- Fremd-Aktion schon nach dem Speichern ausgeführt haben: nicht doppelt
    if m.e == msg.e and m.all and m.gseq and m.from ~= self:playerId()
        and m.gseq <= (self.appliedGseq or 0) and self:isHost() then
      had = had + 1
    elseif m.e == msg.e then keep[#keep + 1] = m end
  end
  if had > 0 then
    self:log(string.format("Gleichtakt: %d nachgeholte Aktion(en) sind hier schon ausgeführt", had))
  end
  if #keep + had < #self.applyQueue then
    self:log(string.format("Schritt-Lockstep: %d Aktion(en) aus der Zeit vor dem Abgleich verworfen",
      #self.applyQueue - #keep - had))
  end
  self.applyQueue = keep
  self.api.setGameSpeed(0)
  if style == "takt" then
    -- Rückstand an den Simulationsteil (wird beim nächsten Tick weitergegeben)
    for _, m in ipairs(keep) do self:taktReceive(self.step, m, now) end
    self.applyQueue = {}
    self.notice = "Gleichtakt läuft – alle Spiele laufen flüssig und rechnen dasselbe."
    self:log("Gleichtakt beginnt (Epoche " .. tostring(msg.e) .. ", Spielzeit "
      .. string.format("%.1f s", self.api.getGameTimeMs() / 1000) .. ")")
    return
  end
  self.notice = "Schritt-Lockstep läuft – alle Rechner rechnen dieselben Simulationsschritte."
  self:log("Schritt-Lockstep: Runden beginnen (Epoche " .. tostring(msg.e) .. ")")
end

-- Tempo im Schritt-Lockstep: nur der Gastgeber setzt es (für alle)
function Session:requestSpeed(speed, now)
  speed = tonumber(speed)
  if not speed then return end
  now = now or self.api.clock()
  if self.lastSpeedReq == speed and now - (self.lastSpeedReqAt or -math.huge) < STEP_SPEED_REPEAT then return end
  local changed = self.lastSpeedReq ~= speed
  self.lastSpeedReq, self.lastSpeedReqAt = speed, now
  self.ex:send({ t = "speed_request", speed = speed })
  -- 0.5.32: Wiederholungen (jede Sekunde, z. B. während des Abgleichs) nicht mehr ins Log
  if changed then self:log("Tempo-Wunsch an den Gastgeber: " .. (speed == 0 and "Pause" or (speed .. "x"))) end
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
    exError = self.ex.lastError, statusMisses = self.ex.statusMisses, doneResent = self.stats.doneResent, oob = self.stats.oob,
    lostBuilds = self.stats.lostBuilds, style = s and s.style or nil, guiEv = self.guiEventCalls or 0,
    assets = self.stats.assets, terrain = self.stats.terrain, takt = s and s.takt and (function()
      local t = s.takt
      return { gtm = self.api.getGameTimeMs(), grant = t.grant and t.grant.g or false,
        why = t.grant and t.grant.why or nil, held = t.held, selfHold = t.selfHold or nil,
        sent = t.sentCount, pending = #t.pending, engineOk = t.engineOk, fallback = t.fallback or nil, gui = t.gui or nil,
        stepMs = t.stepMs, maxStep = t.maxStep, applied = t.applied, checks = t.checks, late = t.late,
        holds = t.holds, busy = (t.activeAt ~= nil and now - t.activeAt < TAKT_ACTIVE) or nil }
    end)() or nil })
end

function Session:stepTick(now)
  if self.step and self.step.style == "takt" then return self:taktTick(now, self.step) end
  -- Ergebnisse des Simulationsteils aus dem eben beendeten Gleichtakt noch lesen
  if self.taktPrev then self:taktReadEngine(self.taktPrev, now) end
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
    -- Abgleich läuft oder die Runden haben noch nicht begonnen. Nur echte
    -- Bauaktionen erfassen: Sicherheits-Scan und Fuhrpark-Vergleich liefen
    -- hier gegen den Stand vom Sitzungsstart, der direkt nach dem Laden noch
    -- unvollständig sein kann – im Spiel (0.5.18) schickten beide Rechner
    -- nach jedem Neuabgleich einen schon vorhandenen Bahnhof erneut. Beim
    -- Rundenstart wird ohnehin neu eingelesen.
    self:captureLocal(now, false, true)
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

-- Gleichtakt --------------------------------------------------------------------
--
-- Das Spiel läuft selbst im Tempo des Gastgebers. Er gibt eine Grenze vor
-- ("grant": bis Spielzeit g ms); ist das Spiel kurz davor (m), hält es an und
-- läuft weiter, sobald wieder genug Luft ist (r). Fremde Aktionen gehen mit
-- ihrem Zeitpunkt an den Simulationsteil (engine_exec.lua), der sie genau
-- dann ausführt; seine Ergebnisse und Messwerte stehen im Zustand des
-- Game-Scripts (self.readEngine). Eigene Aktionen gehen mit ihrem Zeitpunkt
-- an den Gastgeber (sendOp gtm). Antwortet der Simulationsteil nicht, führt
-- der GUI-Teil die Aktionen aus (Notbetrieb, nicht ganz im selben Schritt).

function Session:taktNew(msg, now)
  return {
    checkMs = tonumber(msg.checkMs) or 15000,
    grant = nil, held = true, selfHold = false, why = nil,
    pending = {},                 -- empfangen, noch nicht an den Simulationsteil gegeben
    sent = {}, sentCount = 0,     -- dort, Ergebnis offen: gseq -> { at, kind, data, from }
    unexec = {}, maxRecv = 0,     -- für die Spielstand-Angabe "fremde Aktionen bis gseq"
    resSeen = 0, chkSeen = 0, ackAt = nil, ackRes = 0, ackChk = 0,
    engineOk = false, epochSentAt = nil, startGt = self.api.getGameTimeMs(), fallback = false,
    gui = self.taktGuiApply,      -- fremde Aktionen im GUI-Teil ausführen (Simulationsteil nur Prüfungen)
    posAt = nil, activeAt = nil, speedSet = nil, speedSetAt = nil, lastSeen = nil,
    holds = 0, late = 0, applied = 0, checks = 0, events = {}, eventNames = 0,
  }
end

-- Zeitpunkt aus dem Spiel (timeBuilt/purchaseTime) nur nehmen, wenn er zur
-- Spielzeit passt (gleiche Einheit, gerade eben)
function Session:taktPlausible(v, gtNow, what)
  v = tonumber(v)
  if not v then return nil end
  if v <= gtNow and gtNow - v <= TAKT_TIME_SLACK then return math.floor(v) end
  self.timeWarned = self.timeWarned or {}
  if not self.timeWarned[what] then
    self.timeWarned[what] = true
    self:log(string.format("Gleichtakt: %s (%s) passt nicht zur Spielzeit (%s ms) – nehme die Spielzeit",
      what, tostring(v), tostring(gtNow)))
  end
  return nil
end

-- Eingabe im Spiel: wer etwas tut, ist "Bauender" – die anderen bleiben dann
-- hinter ihm, damit seine Aktionen bei ihnen rechtzeitig ankommen
function Session:taktActivity(s, id, name, now)
  local t = s.takt
  t.activeAt = now
  if self:tracing() and t.eventNames < 40 then
    local key = tostring(id) .. "/" .. tostring(name)
    if not t.events[key] then
      t.events[key] = true
      t.eventNames = t.eventNames + 1
      self:log("Gleichtakt: Eingabe " .. key .. " – gilt als 'baut gerade'")
    end
  end
  if not t.posAt or now - t.posAt > 0.05 then self:taktReport(s, now, self.api.getGameTimeMs(), true) end
end

function Session:taktReceive(s, msg, now)
  local t = s.takt
  t.pending[#t.pending + 1] = msg
  if msg.kind == "build" and msg.from then
    local area = Infra.opArea(msg.data)
    if area then
      self.buildMarks[msg.from] = { area = area, ["until"] = now + TAKT_MARK_WAIT, noBuild = true }
    end
  end
end

local function byTime(a, b)
  local x, y = tonumber(a.at) or 0, tonumber(b.at) or 0
  if x ~= y then return x < y end
  return (a.gseq or 0) < (b.gseq or 0)
end

function Session:taktForward(s, now)
  local t = s.takt
  if #t.pending == 0 then return end
  local list = {}
  for _, msg in ipairs(t.pending) do
    local op = { gseq = msg.gseq, at = math.floor(tonumber(msg.at) or 0), kind = msg.kind, data = msg.data,
      all = msg.all and true or nil }
    if msg.kind == "fleet" then op.ids = self.fleet:idsFor(msg.data) end
    if msg.gseq then
      if not t.sent[msg.gseq] then t.sentCount = t.sentCount + 1 end
      t.sent[msg.gseq] = { at = op.at, kind = msg.kind, data = msg.data, from = msg.from, all = msg.all }
      t.unexec[msg.gseq] = true
      if msg.gseq > t.maxRecv then t.maxRecv = msg.gseq end
    end
    list[#list + 1] = op
  end
  t.pending = {}
  if t.fallback or t.gui then
    local gtNow = self.api.getGameTimeMs()
    for _, op in ipairs(list) do
      local sent = op.gseq and t.sent[op.gseq]
      self.applyQueue[#self.applyQueue + 1] = { gseq = op.gseq, at = op.at, kind = op.kind, data = op.data,
        from = sent and sent.from, all = op.all, recvGt = gtNow }
    end
    table.sort(self.applyQueue, byTime)
    if t.gui and self:tracing() then
      self:log(string.format("Gleichtakt: %d Aktion(en) empfangen (erste bei Spielzeit %.1f s, jetzt %.1f s) – "
        .. "der GUI-Teil führt sie zu ihrem Zeitpunkt aus", #list, list[1].at / 1000, gtNow / 1000))
    end
    return
  end
  self.api.sendEngine({ k = "ops", e = s.epoch, ops = list })
  if self:tracing() then
    self:log(string.format("Gleichtakt: %d Aktion(en) an den Simulationsteil (erste bei Spielzeit %.1f s, jetzt %.1f s)",
      #list, list[1].at / 1000, self.api.getGameTimeMs() / 1000))
  end
end

-- Fremde Aktionen bis gseq stecken im Spielstand: alle empfangenen bis dahin
-- sind ausgeführt (der Simulationsteil führt nach Zeit aus, nicht nach gseq)
function Session:taktSyncGseq(t)
  local low
  for g in pairs(t.unexec) do
    if not low or g < low then low = g end
  end
  local done = low and (low - 1) or t.maxRecv
  if done > (self.appliedGseq or 0) then
    self.appliedGseq = done
    self.store.sync.gseq = done
    self.persistDirty = true
  end
end

function Session:taktReadEngine(s, now)
  local t = s.takt
  if not self.readEngine or t.fallback then return end
  if t.readAt and now - t.readAt < TAKT_READ_EVERY then return end
  t.readAt = now
  local ok, st = pcall(self.readEngine)
  local ex = ok and type(st) == "table" and st.exec or nil
  if type(ex) ~= "table" or ex.e ~= s.epoch or not ex.active then return end
  if not t.engineOk then
    t.engineOk = true
    self:log(string.format("Gleichtakt: Simulationsteil bereit (ab Spielzeit %.1f s)", (tonumber(ex.ready) or 0) / 1000))
  end
  t.stepMs, t.maxStep = tonumber(ex.stepMs), tonumber(ex.maxStep)
  if t.maxStep and t.stepMs and t.maxStep > t.stepMs * 1.5 and not t.skipWarned then
    t.skipWarned = true
    self:log(string.format("Gleichtakt: der Simulationsteil kam einmal erst nach %d ms Spielzeit dran (ein Schritt = %d ms)"
      .. " – Aktionen könnten dann um diese Zeit abweichen", t.maxStep, t.stepMs))
  end
  for _, r in ipairs(type(ex.res) == "table" and ex.res or {}) do
    if (tonumber(r.id) or 0) > t.resSeen then
      t.resSeen = r.id
      self:taktResult(s, r, now)
    end
  end
  for _, c in ipairs(type(ex.checks) == "table" and ex.checks or {}) do
    if (tonumber(c.id) or 0) > t.chkSeen then
      t.chkSeen = c.id
      self:taktCheck(s, c)
    end
  end
  if (t.resSeen > t.ackRes or t.chkSeen > t.ackChk) and (not t.ackAt or now - t.ackAt >= TAKT_ACK_EVERY) then
    t.ackAt, t.ackRes, t.ackChk = now, t.resSeen, t.chkSeen
    self.api.sendEngine({ k = "ack", res = t.resSeen, chk = t.chkSeen })
  end
end

function Session:taktResult(s, r, now)
  local t = s.takt
  local op = r.gseq and t.sent[r.gseq] or nil
  if op then
    t.sent[r.gseq] = nil
    t.sentCount = t.sentCount - 1
  end
  if r.gseq then t.unexec[r.gseq] = nil end
  self:taktSyncGseq(t)
  t.applied = t.applied + 1
  if r.ok then
    self.stats.applied = self.stats.applied + 1
  else
    self.stats.failed = self.stats.failed + 1
    self:log(string.format("Aktion #%s von %s (%s) fehlgeschlagen: %s", tostring(r.gseq),
      tostring(op and op.from), tostring(r.kind), tostring(r.err)))
  end
  if op and op.kind == "build" then
    -- still einlesen: der Bau ist nicht unser eigener
    local area = Infra.opArea(op.data)
    if area then self.infra:scanArea(area, true) end
    self:afterForeignBuild(area, op.data, now)
    local m = op.from and self.buildMarks[op.from]
    if m and m.noBuild then
      m["until"], m.noBuild = now + MARKER_TTL, nil
    end
  elseif op and op.kind == "fleet" then
    self.fleet:noteApplied(op.data, r.mapped)
  end
  self.ex:send({ t = "applyResult", gseq = r.gseq, ok = r.ok and true or false, err = r.err,
    dbg = type(r.dbg) == "table" and r.dbg or nil })
  if r.late and not (op and op.all) then
    t.late = t.late + 1
    self.stats.lateApply = (self.stats.lateApply or 0) + 1
    self.ex:send({ t = "tlate", e = s.epoch, gseq = r.gseq, at = r.at, gt = r.gt })
    self:log(string.format("Gleichtakt: Aktion #%s kam zu spät an (geplant %.1f s, ausgeführt %.1f s Spielzeit)",
      tostring(r.gseq), (tonumber(r.at) or 0) / 1000, (tonumber(r.gt) or 0) / 1000))
  elseif self:tracing() then
    self:log(string.format("Gleichtakt: Aktion #%s (%s) von %s bei Spielzeit %.1f s ausgeführt (%s)", tostring(r.gseq),
      tostring(r.kind), tostring(op and op.from), (tonumber(r.gt) or 0) / 1000, r.ok and "ok" or "Fehler"))
  end
end

function Session:taktCheck(s, c)
  local t = s.takt
  t.checks = t.checks + 1
  self.ex:send({ t = "step_check", e = s.epoch, n = c.n, gt = c.gt, fp = c.fp,
    moneyPending = self.moneyPending ~= 0 and self.moneyPending or nil })
end

-- Ist eine fremde Aktion fällig, deren Ergebnis hier noch nicht gelesen ist?
-- Dann nicht einlesen – sie sähe wie eine eigene aus. Bleibt ein Ergebnis aus,
-- wird die Aktion nach 5 s aufgegeben (sonst würde nie mehr eingelesen).
function Session:taktDue(t, gt, now)
  local horizon = gt + (t.stepMs or 200)
  local due = false
  for g, op in pairs(t.sent) do
    if op.at <= horizon then
      op.dueAt = op.dueAt or now
      if now - op.dueAt > 5 and not t.fallback and not t.gui then
        t.sent[g] = nil
        t.sentCount = t.sentCount - 1
        t.unexec[g] = nil
        self:log("Gleichtakt: keine Rückmeldung des Simulationsteils zu Aktion #" .. tostring(g) .. " – aufgegeben")
      else
        due = true
      end
    end
  end
  return due
end

-- Eine fremde Bauaktion wird bis horizon fällig?
function Session:taktBuildDue(t, horizon)
  for _, op in pairs(t.sent) do
    if op.kind == "build" and op.at <= horizon then return true end
  end
  for _, m in ipairs(t.pending) do
    if m.kind == "build" and (tonumber(m.at) or 0) <= horizon then return true end
  end
  return false
end

function Session:taktFallback(s, now, reason)
  local t = s.takt
  if t.fallback then return end
  t.fallback = true
  self:log("Gleichtakt: " .. reason .. " – Notbetrieb: fremde Aktionen führt der GUI-Teil aus "
    .. "(nicht ganz im selben Schritt, ohne exakte Prüfungen)")
  self.notice = "Gleichtakt im Notbetrieb (Simulationsteil antwortet nicht) – Aktionen der anderen können leicht abweichen."
  self.api.sendEngine({ k = "stop" })
  if not t.gui then       -- im GUI-Betrieb stehen sie schon in der Warteschlange
    for g, op in pairs(t.sent) do
      self.applyQueue[#self.applyQueue + 1] = { gseq = g, at = op.at, kind = op.kind, data = op.data, from = op.from }
    end
    table.sort(self.applyQueue, byTime)
  end
  self.ex:send({ t = "step_wait", e = s.epoch, n = 0, secs = 0, what = "Simulationsteil antwortet nicht – Notbetrieb" })
end

-- Fremde Aktionen im GUI-Teil ausführen, sobald ihre Spielzeit erreicht ist
-- (Standard, und im Notbetrieb). Die Bridge hält jeden hinter dem, der baut;
-- kommt eine Aktion trotzdem erst nach ihrem Zeitpunkt an, zählt sie als spät.
function Session:taktFallbackApply(s, now, gt)
  if self.current then
    if now - self.current.startedAt > APPLY_TIMEOUT then self:finishApply(false, "Zeitüberschreitung") end
    return
  end
  local msg = self.applyQueue[1]
  if not msg or (tonumber(msg.at) or 0) > gt then return end
  -- eigene Bauaktionen, die noch nicht erfasst sind, zuerst senden: nach dem
  -- Anwenden wird der Bereich still eingelesen und würde sie sonst schlucken
  if msg.kind == "build" and #self.dirtyAreas > 0 then self:stepCapture(now, true) end
  table.remove(self.applyQueue, 1)
  local t = s.takt
  if msg.gseq and t.sent[msg.gseq] then
    t.sent[msg.gseq] = nil
    t.sentCount = t.sentCount - 1
  end
  if msg.gseq then t.unexec[msg.gseq] = nil end
  t.applied = t.applied + 1
  local at = tonumber(msg.at) or 0
  if msg.recvGt and msg.recvGt > at and not msg.all then
    t.late = t.late + 1
    self.stats.lateApply = (self.stats.lateApply or 0) + 1
    self.ex:send({ t = "tlate", e = s.epoch, gseq = msg.gseq, at = at, gt = msg.recvGt })
    self:log(string.format("Gleichtakt: Aktion #%s kam zu spät an (geplant %.1f s, empfangen %.1f s Spielzeit)",
      tostring(msg.gseq), at / 1000, msg.recvGt / 1000))
  else
    -- Liegt zwischen Zeitpunkt und Ausführung eine Prüfung, fehlt die Aktion
    -- dort nur hier: diese Prüfung soll nicht zählen (sonst Abweichung und
    -- eine falsche Kassen-Angleichung). Vor dem Lesen des Simulationsteils
    -- geschickt, kommt das bei der Bridge vor der Prüfung an.
    local cm = tonumber(t.checkMs) or 0
    if cm > 0 and gt > at and not msg.all and math.floor(gt / cm) > math.floor(at / cm) then
      self.ex:send({ t = "tlate", e = s.epoch, gseq = msg.gseq, at = at, gt = gt, quiet = true })
    end
    if self:tracing() then
      self:log(string.format("Gleichtakt: wende Aktion #%s (%s) von %s bei Spielzeit %.1f s an (geplant %.1f s)",
        tostring(msg.gseq), tostring(msg.kind), tostring(msg.from), gt / 1000, at / 1000))
    end
  end
  self:applyNow(msg, now)
end

-- Tempo: laufen bis kurz vor die Grenze, dann anhalten, bis wieder Luft ist.
-- Eine Tempo-Taste des Spiels wird zum Wunsch an den Gastgeber.
function Session:taktSpeed(s, now, gt)
  local t = s.takt
  local g = t.grant
  local speed = tonumber(self.stepSpeed) or 1
  local wasHeld = t.held
  if not g then
    t.held = true
  elseif speed > 0 then
    local dist = g.g - gt
    if t.held then
      if dist >= g.r then t.held = false end
    elseif dist <= g.m then
      t.held = true
      t.holds = t.holds + 1
    end
  end
  -- eigene Bauaktion noch nicht eingelesen, aber eine fremde wird gleich fällig:
  -- kurz anhalten (sonst läse das Einlesen die fremde mit ein)
  t.selfHold = #self.dirtyAreas > 0 and g ~= nil and self:taktBuildDue(t, gt + g.m + (t.stepMs or 200))
  local want = (speed <= 0 or t.held or t.selfHold) and 0 or speed
  if wasHeld ~= t.held and self:tracing() and g then
    self:log(string.format(t.held and "Gleichtakt: halte an bei Spielzeit %.1f s (Grenze %.1f s%s)"
      or "Gleichtakt: laufe weiter ab Spielzeit %.1f s (Grenze %.1f s%s)", gt / 1000, g.g / 1000,
      g.why and (", " .. g.why) or ""))
  end
  local cur = self.api.getGameSpeed()
  if t.lastSeen ~= nil and cur ~= t.lastSeen and cur ~= t.speedSet
      and now - (t.speedSetAt or -math.huge) > 0.5 then
    -- jemand hat im Spiel das Tempo geändert
    if cur ~= speed then self:requestSpeed(cur, now) end
    t.speedSet = nil
  end
  t.lastSeen = cur
  if want ~= t.speedSet or (cur ~= want and now - (t.speedSetAt or -math.huge) > 1.0) then
    self.api.setGameSpeed(want)
    t.speedSet, t.speedSetAt = want, now
  end
end

function Session:taktReport(s, now, gt, force)
  local t = s.takt
  if not force and t.posAt and now - t.posAt < TAKT_POS_EVERY then return end
  t.posAt = now
  self.ex:send({ t = "tpos", e = s.epoch, gt = gt,
    busy = (t.activeAt ~= nil and now - t.activeAt < TAKT_ACTIVE) or nil,
    held = t.held or nil, stepMs = t.stepMs })
end

-- Gleichtakt endet (Abgleich, aus, neue Epoche): der Simulationsteil hört auf.
-- Seine letzten Ergebnisse werden noch gelesen (taktPrev), damit der
-- Spielstand richtig sagt, welche fremden Aktionen er enthält.
function Session:taktStop()
  local s = self.step
  if not (s and s.style == "takt") then return end
  if not s.takt.fallback then self.api.sendEngine({ k = "stop" }) end
  self.taktPrev = s
end

function Session:taktTick(now, s)
  local t = s.takt
  local gt = self.api.getGameTimeMs()
  self:sendStepTrace(now)
  if not t.fallback and not t.engineOk and (not t.epochSentAt or now - t.epochSentAt >= TAKT_EPOCH_RESEND) then
    t.epochSentAt = now
    self.api.sendEngine({ k = "epoch", e = s.epoch, checkMs = t.checkMs })
  end
  -- erst fremde Aktionen ausführen, dann die Prüfungen des Simulationsteils
  -- lesen und weitergeben (siehe taktFallbackApply: "tlate" vor der Prüfung)
  self:taktForward(s, now)
  if t.fallback or t.gui then self:taktFallbackApply(s, now, gt) end
  self:taktReadEngine(s, now)
  if not t.engineOk and not t.fallback and gt - t.startGt > TAKT_ENGINE_WAIT then
    self:taktFallback(s, now, string.format("der Simulationsteil hat nach %.1f s Spielzeit nicht geantwortet",
      (gt - t.startGt) / 1000))
  end
  -- eigene Änderungen einlesen – nicht, solange eine fällige fremde Aktion
  -- hier noch nicht als ausgeführt gelesen ist
  if not self:taktDue(t, gt, now) then self:stepCapture(now) end
  self:taktReport(s, now, gt)
  self:taktSpeed(s, now, gt)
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
  if self.stepOn and s and s.style == "takt" then
    local t = s.takt
    sync = string.format("Gleichtakt · Spielzeit %.1f s", self.api.getGameTimeMs() / 1000)
      .. (t.held and t.grant and (" · wartet kurz" .. (t.grant.why and (" (" .. t.grant.why .. ")") or "")) or "")
      .. (not t.grant and " · wartet auf den Start" or "")
      .. (t.fallback and " · Notbetrieb" or "")
    speed = self.stepSpeed
  elseif self.stepOn then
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
    warn = self.syncWait and "NICHT BAUEN – warte, bis alle Mitspieler die Karte geladen haben" or nil,
    chat = self.chat, log = self.logLines,
    syncInfo = self.syncInfo, lobbyStarted = st.lobbyStarted ~= false,
    dettest = self.dettest and (self.dettest.phase == "run"
      and string.format("Runde %d von %d", (self.dettest.round or 0) + 1, #(self.dettest.plan or {}) + 1)
      or "wartet") or nil,
    dettestResult = self.dettestResult,
  }
end

return Session
