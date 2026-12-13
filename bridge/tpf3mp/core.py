"""Spiellogik des Gastgebers – ohne Netzwerk, damit sie testbar ist.

Der Gastgeber ist die Autorität:
  * Er vergibt Spieler-IDs (p1 = Gastgeber, p2, p3 …) – pro Name dauerhaft,
    weil die IDs als Besitzer-Präfix im Spielstand stehen.
  * Er bringt alle Weltänderungen in eine feste Reihenfolge (gseq) und
    verteilt sie an alle synchronen Spieler.
  * Er prüft Eigentumsregeln (niemand ändert fremde Fahrzeuge/Linien).
  * Er steuert das Beitreten: Spiel pausieren, Spielstand speichern,
    an den neuen Spieler übertragen, Rückstand nachliefern, weiterspielen.

Alle Methoden geben eine Liste von Zustellungen [(spieler_id, nachricht)]
zurück; die Netzwerkschicht stellt sie zu.
"""

import json
import os
import time
import uuid
from collections import deque

HOST_PID = "p1"
SAVE_NAME = "lanmp_sync"

# Fuhrpark-Operationen, die nur der Besitzer ausführen darf
OWNER_ONLY = {"vehicle.add", "vehicle.setLine", "vehicle.rename", "line.add", "line.update"}
# Nachrichten, die nur die Mod des Gastgebers senden darf
HOST_ONLY = {"time", "ledger", "checksum"}


def owner_of(nid):
    if isinstance(nid, str) and ":" in nid:
        return nid.split(":", 1)[0]
    return None


class Player:
    def __init__(self, pid, name):
        self.pid = pid
        self.name = name
        self.connected = False
        self.active = False          # hat den aktuellen Sitzungs-Spielstand geladen
        self.sync_token = None
        self.sync_requested_at = None
        self.save_mtime = None       # Zeitpunkt des übertragenen Spielstands
        self.mod_seen = False

    def to_dict(self):
        return {"id": self.pid, "name": self.name, "connected": self.connected, "active": self.active}


class HostCore:
    def __init__(self, host_name="Gastgeber", players_file=None, clock=time.time, on_log=None):
        self.clock = clock
        self.on_log = on_log
        self.players_file = players_file
        self.names = {}              # name -> pid (dauerhaft)
        self._load_names()
        self.players = {}
        host = Player(HOST_PID, host_name)
        host.connected = True
        host.active = True
        self.players[HOST_PID] = host
        self.names[host_name] = HOST_PID
        self.gseq = 0
        self.oplog = deque(maxlen=50000)   # (gseq, ts, from, msg, inst, lseq)
        self.events = deque(maxlen=500)    # Protokoll für die Konsole
        self.paused_for_sync = False
        self.failures = 0

    # Dauerhafte Spieler-IDs ------------------------------------------------
    def _load_names(self):
        if self.players_file and os.path.exists(self.players_file):
            try:
                with open(self.players_file, encoding="utf-8") as f:
                    self.names = dict(json.load(f))
            except (OSError, ValueError):
                self.names = {}

    def _save_names(self):
        if not self.players_file:
            return
        tmp = self.players_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.names, f, ensure_ascii=False, indent=1)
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

    def log(self, text):
        self.events.append(time.strftime("%H:%M:%S ") + text)
        if self.on_log:
            self.on_log(text)

    def player_list(self):
        return [p.to_dict() for p in sorted(self.players.values(), key=lambda p: p.pid)]

    def _broadcast_players(self):
        msg = {"t": "players", "players": self.player_list()}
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

    # Beitreten / Verlassen ---------------------------------------------------
    def join(self, name):
        name = (name or "").strip()[:40] or "Spieler"
        pid = self._pid_for(name)
        existing = self.players.get(pid)
        if existing and existing.connected:
            return None, [], "Ein Spieler mit diesem Namen ist bereits verbunden."
        p = existing or Player(pid, name)
        p.connected = True
        p.active = False
        self.players[pid] = p
        self.log(f"{name} ({pid}) ist beigetreten")
        out = [(pid, {"t": "welcome", "playerId": pid, "players": self.player_list(),
                      "hostName": self.players[HOST_PID].name})]
        out += self._broadcast_players()
        out += self.start_sync(pid)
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
        out += [(HOST_PID, {"t": "info", "text": f"{p.name} hat die Sitzung verlassen."})]
        out += self._maybe_unpause()
        return out

    # Synchronisation über Spielstand -----------------------------------------
    def start_sync(self, pid):
        p = self.players[pid]
        p.active = False
        p.sync_token = uuid.uuid4().hex[:16]
        p.sync_requested_at = self.clock()
        p.save_mtime = None
        self.log(f"Synchronisation für {p.name} gestartet – Gastgeber speichert '{SAVE_NAME}'")
        out = []
        if not self.paused_for_sync:
            self.paused_for_sync = True
            out.append((HOST_PID, {"t": "pause", "on": True,
                                   "reason": f"Pausiert: {p.name} tritt bei / synchronisiert"}))
        out.append((HOST_PID, {"t": "save_request", "name": SAVE_NAME, "token": p.sync_token}))
        out.append((pid, {"t": "info", "text": "Gastgeber speichert die Karte – bitte warten …"}))
        return out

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
        self.log(f"Spielstand an {p.name} übertragen")
        return [(pid, {"t": "sync_ready", "token": p.sync_token, "name": SAVE_NAME})]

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
        self.log(f"{p.name} ist synchron")
        out = []
        # Rückstand: alles, was nicht im Spielstand steckt
        since = p.save_mtime or p.sync_requested_at or 0
        for gseq, ts, sender, msg, inst, lseq in self.oplog:
            if sender == p.pid:
                continue
            if isinstance(saved, dict) and saved.get("inst"):
                missing = not self._in_save(saved, sender, inst, lseq, gseq)
            else:
                missing = ts > since
            if missing:
                out.append((p.pid, msg))
        out += self._broadcast_players()
        out += [(pid, {"t": "info", "text": f"{p.name} ist jetzt synchron."})
                for pid in self._others(p.pid)]
        out += self._maybe_unpause()
        return out

    # Nachrichten ------------------------------------------------------------
    def handle(self, sender, msg):
        p = self.players.get(sender)
        if p is None or not p.connected:
            return []
        t = msg.get("t")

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

        if t == "presence":
            out_msg = dict(msg, **{"from": sender, "fromName": p.name})
            return [(pid, out_msg) for pid in self._others(sender)]

        if t == "chat":
            text = str(msg.get("text", ""))[:500]
            out_msg = {"t": "chat", "from": sender, "fromName": p.name, "text": text}
            return [(pid, out_msg) for pid in self._others(sender)]

        if t == "hello":
            return self._on_hello(p, msg)

        if t == "applyResult":
            if not msg.get("ok"):
                self.failures += 1
                text = (f"Aktion #{msg.get('gseq')} konnte bei {p.name} nicht angewendet werden "
                        f"({msg.get('err')}). Resync empfohlen.")
                self.log(text)
                return [(pid, {"t": "info", "text": text}) for pid in self.players
                        if self.players[pid].connected]
            return []

        if t == "resync_request":
            if sender == HOST_PID:
                out = []
                for pid in self._others(HOST_PID):
                    out += self.start_sync(pid)
                return out
            return self.start_sync(sender)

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
            # Offene Speicher-Anfragen erneut schicken (Gastgeber war evtl. im Menü)
            for q in self.waiting_for_save():
                out.append((HOST_PID, {"t": "save_request", "name": SAVE_NAME, "token": q.sync_token}))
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
        data = msg.get("data") or {}
        if kind == "fleet":
            op = data.get("op")
            owner = owner_of(data.get("nid"))
            if op in OWNER_ONLY and owner != p.pid:
                return f"{op} auf fremdem Objekt {data.get('nid')}"
        elif kind != "build":
            return f"unbekannte Operation {kind}"
        return None
