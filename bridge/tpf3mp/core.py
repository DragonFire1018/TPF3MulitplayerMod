"""Spiellogik des Gastgebers – ohne Netzwerk, damit sie testbar ist.

Der Gastgeber ist die Autorität (wie der Server bei OpenTTD):
  * Lobby wie bei Age of Empires: Spieler treten bei, wählen Farbe (für ihre
    Markierung auf der Karte), melden sich bereit; der Gastgeber benennt das
    gemeinsame Unternehmen und startet das Spiel. Nach dem Start kann man
    jederzeit dazukommen (Drop-in wie OpenTTD).
  * Alle Spieler steuern EIN gemeinsames Unternehmen: jeder darf alles bauen,
    kaufen, ändern und verkaufen.
  * Spieler-IDs (p1 = Gastgeber, p2, p3 …) sind pro Name dauerhaft, weil sie
    als Präfix der Netzwerk-IDs im Spielstand stehen.
  * Alle Weltänderungen bekommen eine feste Reihenfolge (gseq) und gehen an
    alle synchronen Spieler.
  * Beitreten/Neusynchronisieren: Spiel pausieren, speichern, Karte
    übertragen, Rückstand nachliefern, weiterspielen.
  * Welt-Abgleich: Gelände und alles, was jedes Spiel selbst simuliert
    (Einwohner, Städte, Industrie, Fracht), kommt regelmäßig per Karte vom
    Gastgeber zu allen.
  * Desync-Erkennung: alle Rechner melden regelmäßig Prüfsummen; weichen sie
    zweimal hintereinander ab, wird der Spieler automatisch neu synchronisiert.
  * Determinismus-Test (experimentell): Rechnen beide Spiele aus demselben
    Spielstand mit derselben Anzahl Simulationsschritten exakt dasselbe?
    Nur dann wäre ein echter Lockstep wie bei OpenTTD möglich.

Alle Methoden geben eine Liste von Zustellungen [(spieler_id, nachricht)]
zurück; die Netzwerkschicht stellt sie zu.
"""

import json
import math
import os
import time
import uuid
from collections import deque

from . import __version__

HOST_PID = "p1"
SAVE_NAME = "lanmp_sync"

# Nachrichten, die nur die Mod des Gastgebers senden darf
HOST_ONLY = {"time"}
# Nachrichten, die nur die Mod im Spiel schickt (nicht die Lobby im Browser):
# daran sieht die Bridge, dass die Mod eines Spielers läuft.
MOD_MESSAGES = {"hello", "presence", "sync_check", "op", "ack", "applyResult", "dettest_result", "saved"}
MOD_TIMEOUT = 10.0           # so lange ohne Nachricht der Mod gilt sie als getrennt
KNOWN_OPS = {"build", "fleet"}

COLORS = [
    [0.90, 0.20, 0.20], [0.15, 0.45, 0.90], [0.20, 0.70, 0.30], [0.95, 0.70, 0.10],
    [0.60, 0.30, 0.80], [0.10, 0.75, 0.80], [0.95, 0.45, 0.10], [0.85, 0.35, 0.65],
]

# Desync-Toleranzen
POS_TOLERANCE = 0.5          # m je Objekt (Fließkomma beim Übertragen)
VEHICLE_DRIFT_LIMIT = 400.0  # m durchschnittliche Abweichung der Fahrzeugpositionen
MISMATCH_LIMIT = 2           # so oft hintereinander, bevor neu synchronisiert wird

# Determinismus-Test: Simulationsschritte je Runde; nach jeder Runde wird verglichen
DETTEST_PLAN = [10, 100, 1000]
DETTEST_TIMEOUTS = {"sync": 900.0, "hostload": 300.0, "run": 600.0}   # s ohne Fortschritt
DETTEST_LABELS = {
    "gt": "Spielzeit", "money": "Kasse", "vehicles": "Fahrzeugpositionen",
    "persons": "Einwohner (Sims)", "buildings": "Stadtgebäude", "industries": "Industrien",
}


def compare_fingerprints(a, b):
    """Vergleicht zwei Prüfsummen-Meldungen. Gibt (gleich, grund, drift) zurück."""
    ia, ib = a.get("infra") or {}, b.get("infra") or {}
    for key, label in (("edges", "Gleise/Straßen"), ("cons", "Gebäude/Bahnhöfe"), ("objs", "Signale/Wegpunkte")):
        if ia.get(key) != ib.get(key):
            return False, f"{label}: {ib.get(key)} statt {ia.get(key)}", None
    for key, label in (("eh", "Gleis-/Straßentypen"), ("ch", "Gebäude"), ("oh", "Signale/Wegpunkte")):
        if ia.get(key) != ib.get(key):
            return False, f"{label} unterschiedlich", None
    n_e, n_c = max(1, ia.get("edges") or 0), max(1, ia.get("cons") or 0)
    for key, n in (("ex", n_e), ("ey", n_e), ("ez", n_e), ("cx", n_c), ("cy", n_c)):
        if abs((ia.get(key) or 0) - (ib.get(key) or 0)) > POS_TOLERANCE * 2 * n + 1:
            return False, "Positionen der Infrastruktur weichen ab", None
    fa, fb = a.get("fleet") or {}, b.get("fleet") or {}
    if fa.get("vehicles") != fb.get("vehicles") or fa.get("vh") != fb.get("vh"):
        return False, "Fahrzeuge unterschiedlich", None
    if fa.get("lines") != fb.get("lines") or fa.get("lh") != fb.get("lh"):
        return False, "Linien unterschiedlich", None
    # Fahrzeugpositionen
    va, vb = a.get("vpos") or {}, b.get("vpos") or {}
    if isinstance(va, list) or isinstance(vb, list):   # leere Lua-Tabelle kommt als [] an
        va, vb = (va if isinstance(va, dict) else {}), (vb if isinstance(vb, dict) else {})
    common = [k for k in va if k in vb]
    drift = None
    if common:
        drift = sum(math.hypot(va[k][0] - vb[k][0], va[k][1] - vb[k][1]) for k in common) / len(common)
        if drift > VEHICLE_DRIFT_LIMIT:
            return False, f"Fahrzeuge im Schnitt {drift:.0f} m auseinander", drift
    return True, None, drift


class Player:
    def __init__(self, pid, name, color):
        self.pid = pid
        self.name = name
        self.color = color
        self.ready = False
        self.connected = False
        self.active = False          # hat den aktuellen Sitzungs-Spielstand geladen
        self.sync_token = None
        self.sync_requested_at = None
        self.save_mtime = None       # Zeitpunkt des übertragenen Spielstands
        self.files_sent = False
        self.mod_seen = False
        self.mod_last = None         # Zeitpunkt der letzten Nachricht der Mod
        self.mod_version = None
        self.mod_lost = False        # "antwortet nicht mehr" schon gemeldet
        self.mismatches = 0
        self.drift = None
        self.last_check = None
        self.base_gseq = 0           # alle Aktionen bis hier stecken im geladenen Stand bzw. im Rückstand

    def state(self):
        if not self.connected:
            return "offline"
        if self.active:
            return "im Spiel"
        if self.sync_token:
            if self.files_sent:
                return "lädt Karte"
            if self.save_mtime:
                return "Karte wird übertragen"
            return "wartet auf Karte"
        return "Lobby – bereit" if self.ready else "Lobby"

    def mod_state(self, now):
        """'verbunden', 'getrennt' (war da, schweigt seit MOD_TIMEOUT) oder 'fehlt' (nie gesehen)."""
        if self.mod_last is None:
            return "fehlt"
        return "verbunden" if now - self.mod_last <= MOD_TIMEOUT else "getrennt"

    def to_dict(self, now=None):
        now = time.time() if now is None else now
        return {"id": self.pid, "name": self.name, "connected": self.connected, "active": self.active,
                "color": self.color, "ready": self.ready,
                "state": self.state(), "drift": self.drift,
                "mod": self.mod_state(now) if self.connected else "fehlt", "modVersion": self.mod_version}


class HostCore:
    def __init__(self, host_name="Gastgeber", players_file=None, clock=time.time, on_log=None, lobby=False,
                 world_sync_minutes=0, bridge_version=__version__):
        self.clock = clock
        self.bridge_version = bridge_version
        self.on_log = on_log
        self.players_file = players_file
        self.names = {}              # name -> pid (dauerhaft)
        self.settings = {}           # pid -> {color}
        self.company = f"{host_name} & Co."
        self._load_names()
        # Regelmäßiger Welt-Abgleich (0 = aus)
        self.world_sync_interval = max(0.0, float(world_sync_minutes or 0)) * 60.0
        self.last_world_sync = self.clock()
        self.players = {}
        saved = self.settings.get(HOST_PID, {})
        host = Player(HOST_PID, host_name, saved.get("color") or COLORS[0])
        host.connected = True
        host.active = True
        host.ready = True
        self.players[HOST_PID] = host
        self.names[host_name] = HOST_PID
        self.started = not lobby     # ohne Lobby: sofort spielen, Beitritt jederzeit
        self.gseq = 0
        self.oplog = deque(maxlen=50000)   # (gseq, ts, from, msg, inst, lseq)
        self.events = deque(maxlen=500)
        self.chat = deque(maxlen=100)
        self.checks = {}                   # slot -> {pid: fingerprint}
        self.paused_for_sync = False
        self.failures = 0
        self.desyncs = 0
        self.dettest = None                # laufender Determinismus-Test
        self.dettest_last = None           # Ergebnis des letzten Tests

    # Dauerhafte Spieler-IDs und Einstellungen ------------------------------------
    def _load_names(self):
        if self.players_file and os.path.exists(self.players_file):
            try:
                with open(self.players_file, encoding="utf-8") as f:
                    data = json.load(f)
                if isinstance(data, dict) and "names" in data:
                    self.names = dict(data.get("names") or {})
                    self.settings = dict(data.get("settings") or {})
                    if isinstance(data.get("company"), str) and data["company"].strip():
                        self.company = data["company"]
                elif isinstance(data, dict):
                    self.names = dict(data)
            except (OSError, ValueError):
                self.names = {}

    def _save_names(self):
        if not self.players_file:
            return
        for p in self.players.values():
            self.settings[p.pid] = {"color": p.color}
        tmp = self.players_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"names": self.names, "settings": self.settings, "company": self.company},
                      f, ensure_ascii=False, indent=1)
        os.replace(tmp, self.players_file)

    def _pid_for(self, name):
        if name in self.names and self.names[name] != HOST_PID:
            return self.names[name]
        used = set(self.names.values()) | set(self.players)
        n = 2
        while f"p{n}" in used:
            n += 1
        pid = f"p{n}"
        self.names[name] = pid
        self._save_names()
        return pid

    def _free_color(self):
        used = [p.color for p in self.players.values()]
        for c in COLORS:
            if c not in used:
                return c
        return COLORS[len(self.players) % len(COLORS)]

    def log(self, text):
        self.events.append(time.strftime("%H:%M:%S ") + text)
        if self.on_log:
            self.on_log(text)

    def player_list(self):
        now = self.clock()
        res = [p.to_dict(now) for p in sorted(self.players.values(), key=lambda p: p.pid)]
        if not self.started:
            for d in res:
                if d["id"] == HOST_PID:
                    d["state"] = "Gastgeber – Lobby"
        return res

    def _broadcast_players(self):
        msg = {"t": "players", "players": self.player_list(), "started": self.started, "company": self.company}
        return [(pid, msg) for pid, p in self.players.items() if pid != HOST_PID and p.connected]

    def _others(self, sender, active_only=False):
        res = []
        for pid, p in self.players.items():
            if pid == sender or not p.connected:
                continue
            if active_only and not p.active:
                continue
            res.append(pid)
        return res

    def _info_all(self, text, exclude=None):
        return [(pid, {"t": "info", "text": text}) for pid, p in self.players.items()
                if p.connected and pid != exclude]

    # Lobby ----------------------------------------------------------------------
    def set_settings(self, pid, color=None, ready=None):
        p = self.players.get(pid)
        if not p:
            return []
        if isinstance(color, (list, tuple)) and len(color) == 3:
            try:
                p.color = [max(0.0, min(1.0, float(c))) for c in color]
            except (TypeError, ValueError):
                pass
        if ready is not None:
            p.ready = bool(ready)
        self._save_names()
        return self._broadcast_players()

    def set_company(self, name):
        """Name des gemeinsamen Unternehmens (legt der Gastgeber fest)."""
        if isinstance(name, str) and name.strip():
            self.company = name.strip()[:40]
            self._save_names()
        return self._broadcast_players()

    def all_ready(self):
        return all(p.ready for p in self.players.values() if p.connected)

    def start_game(self):
        """Gastgeber startet das Spiel: alle Spieler aus der Lobby bekommen die Karte."""
        if self.started:
            return []
        self.started = True
        self.log("Spiel gestartet")
        out = self._info_all("Das Spiel startet – die Karte wird verteilt …")
        for pid in self._others(HOST_PID):
            out += self.start_sync(pid)
        out += self._broadcast_players()
        return out

    # Beitreten / Verlassen ---------------------------------------------------
    def join(self, name):
        name = (name or "").strip()[:40] or "Spieler"
        pid = self._pid_for(name)
        existing = self.players.get(pid)
        if existing and existing.connected:
            return None, [], "Ein Spieler mit diesem Namen ist bereits verbunden."
        saved = self.settings.get(pid, {})
        p = existing or Player(pid, name, saved.get("color") or self._free_color())
        p.connected = True
        p.active = False
        p.ready = False
        p.mismatches = 0
        p.mod_last = None            # die Mod meldet sich gleich neu (hello)
        p.mod_lost = False
        self.players[pid] = p
        self._save_names()
        self.log(f"{name} ({pid}) ist beigetreten")
        out = [(pid, {"t": "welcome", "playerId": pid, "players": self.player_list(),
                      "hostName": self.players[HOST_PID].name, "started": self.started,
                      "company": self.company})]
        out += self._broadcast_players()
        out += self._info_all(f"{name} ist beigetreten.", exclude=pid)
        if self.started:
            out += self.start_sync(pid)       # Drop-in: sofort die Karte holen
        return pid, out, None

    def leave(self, pid):
        p = self.players.get(pid)
        if not p or pid == HOST_PID:
            return []
        p.connected = False
        p.active = False
        p.sync_token = None
        self.log(f"{p.name} ({pid}) hat die Sitzung verlassen")
        out = self._broadcast_players()
        out += self._info_all(f"{p.name} hat die Sitzung verlassen.")
        if self.dettest and pid in self.dettest["players"]:
            out += self._dettest_finish(error=f"{p.name} hat die Sitzung verlassen")
        out += self._maybe_unpause()
        return out

    # Synchronisation über Spielstand -----------------------------------------
    def start_sync(self, pid):
        p = self.players[pid]
        p.active = False
        p.sync_token = uuid.uuid4().hex[:16]
        p.sync_requested_at = self.clock()
        p.save_mtime = None
        p.files_sent = False
        p.mismatches = 0
        self.log(f"Synchronisation für {p.name} gestartet – Gastgeber speichert '{SAVE_NAME}'")
        out = []
        if not self.paused_for_sync:
            self.paused_for_sync = True
            out.append((HOST_PID, {"t": "pause", "on": True,
                                   "reason": f"Pausiert: {p.name} bekommt die Karte"}))
        out.append((HOST_PID, self._save_request(p)))
        out.append((pid, {"t": "info", "text": "Der Gastgeber speichert die Karte – bitte warten …"}))
        out += self._broadcast_players()
        return out

    def _save_request(self, p):
        msg = {"t": "save_request", "name": SAVE_NAME, "token": p.sync_token}
        if self.dettest and self.dettest["phase"] == "sync":
            # Die Mod schreibt das in den Spielstand: wer ihn lädt, hält das
            # Spiel sofort an, damit beide Rechner vom selben Zeitpunkt starten.
            msg["dettest"] = {"id": self.dettest["id"], "plan": self.dettest["plan"]}
        return msg

    def waiting_for_save(self):
        """Spieler, die noch auf den Spielstand warten."""
        return [p for p in self.players.values()
                if p.connected and p.sync_token and p.save_mtime is None and not p.active]

    def on_save_ready(self, mtime):
        """Ein (neuer) Spielstand liegt vor. Gibt die Spieler zurück, die ihn bekommen."""
        res = []
        for p in self.waiting_for_save():
            if mtime >= p.sync_requested_at - 2:
                p.save_mtime = mtime
                res.append(p.pid)
        return res

    def sync_files_sent(self, pid):
        p = self.players.get(pid)
        if not p or not p.connected:
            return []
        p.files_sent = True
        self.log(f"Karte an {p.name} übertragen")
        return [(pid, {"t": "sync_ready", "token": p.sync_token, "name": SAVE_NAME})] + self._broadcast_players()

    def _maybe_unpause(self):
        if not self.paused_for_sync:
            return []
        if any(p.connected and p.sync_token and not p.active for p in self.players.values()):
            return []
        self.paused_for_sync = False
        return [(HOST_PID, {"t": "pause", "on": False})]

    @staticmethod
    def _in_save(saved, sender, inst, lseq, gseq):
        """Steckt diese Aktion schon im geladenen Spielstand?"""
        if sender == HOST_PID:
            if inst != saved.get("inst"):
                return True   # stammt von einer älteren Mod-Instanz des Gastgebers
            return lseq is not None and saved.get("lseq") is not None and lseq <= saved["lseq"]
        return saved.get("gseq") is not None and gseq <= saved["gseq"]

    def _activate(self, p, saved=None):
        p.active = True
        p.base_gseq = self.gseq
        self.log(f"{p.name} ist synchron")
        out = []
        # Rückstand: alles, was nicht im Spielstand steckt – auch eigene Aktionen
        # des Spielers, die der Gastgeber erst nach dem Speichern ausgeführt hat
        # (seine Welt wurde durch den Spielstand ersetzt).
        since = p.save_mtime or p.sync_requested_at or 0
        for gseq, ts, sender, msg, inst, lseq in self.oplog:
            if isinstance(saved, dict) and saved.get("inst"):
                missing = not self._in_save(saved, sender, inst, lseq, gseq)
            else:
                missing = ts > since
            if missing:
                out.append((p.pid, msg))
        out += self._broadcast_players()
        out += [(pid, {"t": "info", "text": f"{p.name} ist jetzt im Spiel."})
                for pid in self._others(p.pid)]
        out += self._maybe_unpause()
        out += self._dettest_after_sync()
        return out

    # Desync-Erkennung -----------------------------------------------------------
    def _on_sync_check(self, p, msg):
        slot = msg.get("slot")
        if slot is None or not p.active:
            return []
        entry = self.checks.setdefault(slot, {})
        entry[p.pid] = msg
        msg["_gseq"] = self.gseq    # alle eigenen Aktionen vor der Prüfung haben eine kleinere gseq
        for old in [s for s in self.checks if s < slot - 5]:
            del self.checks[old]
        host_fp = entry.get(HOST_PID)
        if not host_fp:
            return []
        out = []
        targets = [pid for pid in entry if pid != HOST_PID] if p.pid == HOST_PID else [p.pid]
        for pid in targets:
            q = self.players.get(pid)
            if q is None or not q.active or q.last_check == slot:
                continue
            if not self._comparable(HOST_PID, host_fp, pid, entry[pid]):
                # Es sind noch Befehle unterwegs – diese Prüfung ist nicht aussagekräftig
                continue
            q.last_check = slot
            same, reason, drift = compare_fingerprints(host_fp, entry[pid])
            q.drift = drift
            if same:
                q.mismatches = 0
                out.append((pid, {"t": "sync_status", "ok": True, "slot": slot, "drift": drift}))
                continue
            q.mismatches += 1
            self.log(f"Prüfsumme von {q.name} weicht ab (Takt {slot}): {reason}")
            if q.mismatches >= MISMATCH_LIMIT:
                self.desyncs += 1
                self.log(f"Desync bei {q.name}: {reason} – automatische Neusynchronisation")
                out.append((pid, {"t": "sync_status", "ok": False, "desync": True, "reason": reason}))
                out.append((HOST_PID, {"t": "info",
                                       "text": f"Desync bei {q.name} ({reason}) – Karte wird neu verteilt."}))
                out += self.start_sync(pid)
            else:
                out.append((pid, {"t": "sync_status", "ok": False, "slot": slot, "reason": reason,
                                  "drift": drift}))
        return out

    def _reflects(self, pid, check, gseq, sender):
        """Ist die Aktion gseq im Prüfsummen-Stand von pid enthalten?"""
        if sender == pid:
            return gseq <= check["_gseq"]
        p = self.players[pid]
        return gseq <= max(int(check.get("applied") or 0), p.base_gseq)

    def _comparable(self, a, ca, b, cb):
        """Beide Stände enthalten genau dieselben Aktionen?"""
        for gseq, _ts, sender, _msg, _inst, _lseq in reversed(self.oplog):
            if gseq <= min(ca["_gseq"], cb["_gseq"]) and gseq <= min(
                    max(int(ca.get("applied") or 0), self.players[a].base_gseq),
                    max(int(cb.get("applied") or 0), self.players[b].base_gseq)):
                break
            if self._reflects(a, ca, gseq, sender) != self._reflects(b, cb, gseq, sender):
                return False
        return True

    # Nachrichten ------------------------------------------------------------
    def handle(self, sender, msg):
        p = self.players.get(sender)
        if p is None or not p.connected:
            return []
        t = msg.get("t")
        if t in MOD_MESSAGES:
            self._mod_alive(p, msg)
        return self._handle(p, sender, msg, t)

    def _mod_alive(self, p, msg):
        """Die Mod dieses Spielers hat sich gemeldet: Lebenszeichen merken und
        das erste Melden (bzw. das Wiederkommen) im Protokoll vermerken.
        Nur für Anzeige und Protokoll: es entstehen keine Nachrichten (die
        Lobby des Gastgebers liest den Zustand direkt, die der Mitspieler mit
        der nächsten Spielerliste)."""
        first = p.mod_last is None
        back = p.mod_lost
        p.mod_last = self.clock()
        p.mod_lost = False
        if msg.get("t") == "hello" and msg.get("modVersion"):
            p.mod_version = str(msg.get("modVersion"))
        if not (first or back):
            return
        version = f" (Mod {p.mod_version})" if p.mod_version else ""
        self.log(f"Mod von {p.name} {'wieder ' if back else ''}verbunden{version} – Spiel und Bridge sprechen miteinander")
        if p.mod_version and self.bridge_version and p.mod_version != self.bridge_version:
            self.log(f"Achtung: Mod {p.mod_version} und Bridge {self.bridge_version} von {p.name} "
                     "haben verschiedene Versionen – bitte beide aus demselben Release nehmen")

    def _check_mods(self):
        """Mods, die seit MOD_TIMEOUT schweigen, einmal als getrennt melden."""
        now = self.clock()
        lost = [p for p in self.players.values()
                if p.connected and p.mod_last is not None and not p.mod_lost and now - p.mod_last > MOD_TIMEOUT]
        for p in lost:
            p.mod_lost = True
            self.log(f"Mod von {p.name} antwortet nicht mehr (Spiel beendet, im Menü oder hängt?)")

    def _handle(self, p, sender, msg, t):
        if t == "op":
            reason = self._validate(p, msg)
            if reason:
                self.log(f"Abgelehnt ({p.name}): {reason}")
                return [(sender, {"t": "reject", "lseq": msg.get("lseq"), "reason": reason})]
            self.gseq += 1
            out_msg = {"t": "op", "gseq": self.gseq, "from": sender, "kind": msg.get("kind"),
                       "data": msg.get("data"), "gt": msg.get("gt")}
            self.oplog.append((self.gseq, self.clock(), sender, out_msg, msg.get("inst"), msg.get("lseq")))
            return [(pid, out_msg) for pid in self._others(sender, active_only=True)]

        if t in HOST_ONLY:
            if sender != HOST_PID:
                return []
            return [(pid, msg) for pid in self._others(sender)]

        if t in ("ack", "speed_request"):
            if sender == HOST_PID or not p.active:
                return []
            return [(HOST_PID, dict(msg, **{"from": sender, "fromName": p.name}))]

        if t == "sync_check":
            return self._on_sync_check(p, msg)

        if t == "presence":
            out_msg = dict(msg, **{"from": sender, "fromName": p.name})
            return [(pid, out_msg) for pid in self._others(sender)]

        if t == "chat":
            text = str(msg.get("text", ""))[:500]
            self.chat.append({"from": p.name, "text": text, "ts": self.clock()})
            out_msg = {"t": "chat", "from": sender, "fromName": p.name, "text": text}
            return [(pid, out_msg) for pid in self._others(sender)]

        if t == "lobby":
            return self.set_settings(sender, msg.get("color"), msg.get("ready"))

        if t == "start_game":
            return self.start_game() if sender == HOST_PID else []

        if t == "hello":
            return self._on_hello(p, msg)

        if t == "applyResult":
            if not msg.get("ok"):
                self.failures += 1
                self.log(f"Aktion #{msg.get('gseq')} konnte bei {p.name} nicht angewendet werden ({msg.get('err')})")
            return []

        if t == "resync_request":
            if not self.started:
                return []
            reason = str(msg.get("reason") or "")[:80]
            if sender == HOST_PID:
                return self.sync_all(reason or "auf Wunsch des Gastgebers")
            if reason:
                self.log(f"{p.name} fordert die Karte neu an ({reason})")
            return self.start_sync(sender)

        if t == "dettest_request":
            return self.request_dettest(msg) if sender == HOST_PID else []

        if t == "dettest_result":
            return self._dettest_result(p, msg)

        if t == "saved":
            if not msg.get("ok"):
                return [(HOST_PID, {"t": "info", "text": f"Bitte jetzt speichern als '{SAVE_NAME}'."})]
            return []

        return []

    def _on_hello(self, p, msg):
        """Die Mod eines Spielers hat (neu) gestartet."""
        restarted = p.mod_seen
        p.mod_seen = True
        out = []
        if p.pid == HOST_PID:
            p.base_gseq = self.gseq
            if self.dettest and self.dettest["phase"] == "hostload":
                # Gastgeber hat den Test-Spielstand geladen: jetzt rechnen alle
                return self._dettest_run()
            # Offene Speicher-Anfragen erneut schicken (Gastgeber war evtl. im Menü)
            for q in self.waiting_for_save():
                out.append((HOST_PID, self._save_request(q)))
                if self.paused_for_sync:
                    out.append((HOST_PID, {"t": "pause", "on": True, "reason": f"Pausiert: {q.name} tritt bei"}))
            # Gastgeber hat einen Spielstand (neu) geladen: alle Mitspieler neu synchronisieren
            if restarted:
                for pid in self._others(HOST_PID, active_only=True):
                    self.log("Gastgeber hat neu geladen – Mitspieler werden neu synchronisiert")
                    out += self.start_sync(pid)
            return out
        if p.active:
            # Mitspieler hat neu geladen -> sein Stand ist veraltet
            self.log(f"{p.name} hat neu geladen – neue Synchronisation")
            return self.start_sync(p.pid)
        if p.sync_token and msg.get("token") == p.sync_token and msg.get("active"):
            return self._activate(p, msg.get("saved"))
        return out

    def _validate(self, p, msg):
        if not p.active:
            return "Spieler ist (noch) nicht synchron"
        kind = msg.get("kind")
        if kind not in KNOWN_OPS:
            return f"unbekannte Operation {kind}"
        return None

    # Welt-Abgleich ------------------------------------------------------------
    def sync_all(self, reason):
        """Alle Mitspieler im Spiel bekommen die aktuelle Karte des Gastgebers."""
        targets = self._others(HOST_PID, active_only=True)
        self.last_world_sync = self.clock()
        if not targets:
            return []
        self.log(f"Karten-Abgleich für alle ({reason})")
        out = self._info_all(f"Karten-Abgleich ({reason}) – die Karte des Gastgebers wird verteilt …")
        for pid in targets:
            out += self.start_sync(pid)
        return out

    def tick(self):
        """Regelmäßig von der Netzwerkschicht aufgerufen."""
        self._check_mods()
        return self._tick()

    def _tick(self):
        if self.dettest:
            d = self.dettest
            if self.clock() - d["at"] > DETTEST_TIMEOUTS.get(d["phase"], 600.0):
                return self._dettest_finish(error=f"Zeitüberschreitung (Schritt '{d['phase']}')")
            return []
        if not self.started or not self.world_sync_interval:
            return []
        if self.clock() - self.last_world_sync < self.world_sync_interval:
            return []
        if self.paused_for_sync or any(p.sync_token and not p.active and p.connected
                                       for p in self.players.values()):
            return []   # gerade läuft schon ein Abgleich
        return self.sync_all("regelmäßiger Welt-Abgleich")

    # Determinismus-Test --------------------------------------------------------
    #
    # Ablauf:
    #  1. sync:     alle Mitspieler bekommen die Karte des Gastgebers; der
    #               Spielstand trägt den Test-Auftrag, so dass jedes Spiel nach
    #               dem Laden sofort pausiert.
    #  2. hostload: der Gastgeber lädt denselben Spielstand – damit starten
    #               alle aus genau derselben Datei.
    #  3. run:      alle messen den Startzustand, rechnen per Debug-Befehl
    #               plan[1] Schritte, messen, rechnen plan[2] Schritte, …
    #               und melden jede Messung. Der Gastgeber vergleicht.
    #  4. Ergebnis an alle; weichen die Welten ab, wird danach die Karte
    #     wieder verteilt.
    def request_dettest(self, msg=None):
        def refuse(text):
            return [(HOST_PID, {"t": "info", "text": f"Determinismus-Test nicht möglich: {text}"})]
        if not self.started:
            return refuse("erst nach dem Spielstart")
        if self.dettest:
            return refuse("es läuft bereits ein Test")
        if self.paused_for_sync or any(q.connected and q.sync_token and not q.active
                                       for q in self.players.values()):
            return refuse("gerade läuft ein Karten-Abgleich – bitte gleich noch einmal")
        targets = self._others(HOST_PID, active_only=True)
        if not targets:
            return refuse("kein Mitspieler im Spiel")
        plan = (msg or {}).get("plan")
        if not (isinstance(plan, list) and 0 < len(plan) <= 6
                and all(isinstance(n, int) and 0 < n <= 10000 for n in plan)):
            plan = list(DETTEST_PLAN)
        self.dettest = {"id": uuid.uuid4().hex[:8], "plan": plan, "phase": "sync", "at": self.clock(),
                        "players": [HOST_PID] + targets, "results": {}, "rows": []}
        self.log(f"Determinismus-Test gestartet ({', '.join(str(n) for n in plan)} Schritte)")
        out = self._info_all("Determinismus-Test: die Karte wird verteilt, danach rechnen alle Rechner "
                             "dieselben Simulationsschritte und vergleichen das Ergebnis.")
        for pid in targets:
            out += self.start_sync(pid)
        return out

    def _dettest_after_sync(self):
        d = self.dettest
        if not d or d["phase"] != "sync":
            return []
        for pid in d["players"]:
            q = self.players.get(pid)
            if pid != HOST_PID and (q is None or not q.active):
                return []
        d["phase"], d["at"] = "hostload", self.clock()
        self.log("Determinismus-Test: alle Mitspieler haben die Karte – Gastgeber lädt sie ebenfalls")
        return [(HOST_PID, {"t": "dettest_load", "id": d["id"], "name": SAVE_NAME})]

    def _dettest_run(self):
        d = self.dettest
        d["phase"], d["at"] = "run", self.clock()
        self.log("Determinismus-Test: alle Rechner rechnen jetzt")
        msg = {"t": "dettest_run", "id": d["id"], "plan": d["plan"]}
        return [(pid, msg) for pid in d["players"] if self.players[pid].connected]

    def _dettest_result(self, p, msg):
        d = self.dettest
        if not d or d["phase"] != "run" or msg.get("id") != d["id"] or p.pid not in d["players"]:
            return []
        d["at"] = self.clock()
        if msg.get("err"):
            return self._dettest_finish(error=f"bei {p.name}: {msg.get('err')}")
        rnd = msg.get("round")
        if not isinstance(rnd, int):
            return []
        got = d["results"].setdefault(rnd, {})
        got[p.pid] = msg
        if any(pid not in got for pid in d["players"]):
            return []
        host = got[HOST_PID].get("fp") or {}

        def unreadable(v):
            return not isinstance(v, str) or v.startswith("?")

        diff, blind = [], []
        for pid in d["players"]:
            other = got[pid].get("fp") or {}
            for key in sorted(set(host) | set(other)):
                label = DETTEST_LABELS.get(key, key)
                if unreadable(host.get(key)) or unreadable(other.get(key)):
                    if label not in blind:
                        blind.append(label)
                elif host.get(key) != other.get(key) and label not in diff:
                    diff.append(label)
        prev = d["rows"][-1] if d["rows"] else None
        gt = None if unreadable(host.get("gt")) else host.get("gt")
        row = {"round": rnd, "steps": sum(d["plan"][:rnd]), "same": not diff, "diff": diff,
               "unreadable": blind, "gt": gt,
               "advanced": prev is None or gt is None or gt != prev.get("gt")}
        d["rows"].append(row)
        text = "Start" if rnd == 0 else f"nach {row['steps']} Schritten"
        self.log(f"Determinismus-Test {text}: " + ("gleich" if not diff else "verschieden – " + ", ".join(diff)))
        if rnd >= len(d["plan"]):
            return self._dettest_finish()
        return []

    def _dettest_finish(self, error=None):
        d = self.dettest
        if not d:
            return []
        self.dettest = None
        rows = d["rows"]
        if error:
            ok, verdict = False, f"Determinismus-Test abgebrochen: {error}"
        elif rows and not rows[0]["same"]:
            ok, verdict = False, ("Determinismus-Test nicht aussagekräftig: schon der Startzustand ist "
                                  f"verschieden ({', '.join(rows[0]['diff'])}). Bitte wiederholen.")
        elif any(not r["advanced"] for r in rows[1:]):
            ok, verdict = False, ("Determinismus-Test: der Debug-Befehl hat die Simulation nicht "
                                  "weitergerechnet (Spielzeit unverändert) – so lässt sich kein Lockstep bauen.")
        elif rows and rows[-1]["gt"] is None:
            ok, verdict = False, ("Determinismus-Test nicht aussagekräftig: die Spielzeit ließ sich nicht "
                                  "lesen (siehe Diagnose).")
        elif all(r["same"] for r in rows):
            total = rows[-1]["steps"] if rows else 0
            ok, verdict = True, (f"Determinismus-Test BESTANDEN: nach {total} Simulationsschritten sind alle "
                                 "Rechner exakt gleich. Ein echter Lockstep wie bei OpenTTD ist vermutlich möglich.")
            blind = rows[-1]["unreadable"] if rows else []
            if blind:
                verdict += f" (Nicht messbar: {', '.join(blind)} – siehe Diagnose.)"
        else:
            first = next(r for r in rows if not r["same"])
            ok, verdict = False, (f"Determinismus-Test: NICHT gleich – nach {first['steps']} Schritten weichen "
                                  f"ab: {', '.join(first['diff'])}. Ein exakter Lockstep ist so nicht möglich.")
        self.log(verdict)
        self.dettest_last = {"ok": ok, "text": verdict, "rows": rows, "plan": d["plan"]}
        done = {"t": "dettest_done", "id": d["id"], "ok": ok, "text": verdict, "rows": rows}
        out = [(pid, done) for pid in d["players"] if pid in self.players and self.players[pid].connected]
        if not ok:
            # Die Welten können jetzt verschieden sein: Karte wieder verteilen
            out += self.sync_all("nach dem Determinismus-Test")
        return out
