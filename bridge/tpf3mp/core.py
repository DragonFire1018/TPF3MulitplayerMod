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
  * Schritt-Lockstep (experimentell, umschaltbar): alle Spiele stehen still
    (Tempo 0); der Gastgeber gibt Runden vor ("rechne k Simulationsschritte"),
    jeder Rechner rechnet sie mit dem offiziellen Befehl
    api.cmd.debug.makeGamePerformSimulationStepsCmd. Aktionen gelten an einer
    festen Rundengrenze, alle paar Runden wird exakt verglichen. Jeder
    Abgleich lädt bei ALLEN Rechnern (auch beim Gastgeber) denselben
    Spielstand – so starten alle aus genau derselben Datei.

Alle Methoden geben eine Liste von Zustellungen [(spieler_id, nachricht)]
zurück; die Netzwerkschicht stellt sie zu.
"""

import json
import math
import os
import time
import uuid
from collections import deque

from . import __version__, gameinfo

HOST_PID = "p1"
SAVE_NAME = "lanmp_sync"

# Nachrichten, die nur die Mod des Gastgebers senden darf
HOST_ONLY = {"time"}
# Nachrichten, die nur die Mod im Spiel schickt (nicht die Lobby im Browser):
# daran sieht die Bridge, dass die Mod eines Spielers läuft.
MOD_MESSAGES = {"hello", "presence", "sync_check", "op", "ack", "applyResult", "dettest_result", "saved",
                "turn_done", "step_check", "step_hold", "step_release", "step_wait", "step_unknown", "step_trace",
                "tpos", "tlate"}
MOD_TIMEOUT = 10.0           # so lange ohne Nachricht der Mod gilt sie als getrennt
MOD_LEFT_TIMEOUT = 20.0      # s: schweigt die Mod eines Mitspielers im laufenden Spiel so lange, hat er das Spiel verlassen
SYNC_LOAD_TIMEOUT = 300.0    # s: so lange darf ein Mitspieler nach der Übertragung schweigen (Karte laden)
KNOWN_OPS = {"build", "fleet"}

COLORS = [
    [0.90, 0.20, 0.20], [0.15, 0.45, 0.90], [0.20, 0.70, 0.30], [0.95, 0.70, 0.10],
    [0.60, 0.30, 0.80], [0.10, 0.75, 0.80], [0.95, 0.45, 0.10], [0.85, 0.35, 0.65],
]

# Desync-Toleranzen
POS_TOLERANCE = 0.5          # m je Objekt (Fließkomma beim Übertragen)
VEHICLE_DRIFT_LIMIT = 400.0  # m durchschnittliche Abweichung der Fahrzeugpositionen
MISMATCH_LIMIT = 2           # so oft hintereinander, bevor neu synchronisiert wird
# 0.5.25: Weichen nur Sims, Fahrzeugpositionen oder Stadtgebäude ab, wird erst
# nach so vielen Prüfungen hintereinander neu abgeglichen (je 15 s). Kleine
# Unterschiede (eine Aktion knapp zu spät) holten bis 0.5.24 nach 30 s die
# ganze Karte neu – das Spiel stockte ständig.
MISMATCH_LIMIT_SLOW = 6
SLOW_KEYS = {"vehicles", "persons", "buildings"}
# 0.5.27: Weichen NUR diese Simulationswerte ab, wird gar nicht mehr neu
# abgeglichen (Standard). Befund aus den Logs von 0.5.24/0.5.26: über 60 von
# 64 Neuabgleichen kamen allein von Sims, Fahrzeugpositionen und
# Stadtgebäuden. Exakt gleich bleiben sie nur mit Eingriffen ins Spiel selbst
# (MPFever: Lua-Hash-Startwert, Thread-Pool, Tick-Zähler …), und das Neuladen
# störte den Spielfluss mehr als die Abweichung. Gebautes (Gleise, Straßen,
# Bauwerke, Linien, Fahrzeuganzahl) löst weiterhin einen Abgleich aus.
DRIFT_RESYNC = False
HOST_RELOAD = None           # Gastgeber lädt beim Abgleich mit neu: None = nur im Runden-Lockstep (bis 0.5.29 immer)
REPAIR_DELAY = 8.0           # s: Abgleich nach einem Bau, den ein Mitspieler nicht anwenden konnte (None: aus)

# Determinismus-Test: Simulationsschritte je Runde; nach jeder Runde wird verglichen
DETTEST_PLAN = [10, 100, 1000]
DETTEST_TIMEOUTS = {"sync": 900.0, "hostload": 300.0, "run": 600.0}   # s ohne Fortschritt
# Schritt-Lockstep
STEP_INTERVAL = 0.2          # s Echtzeit je Runde
STEP_WINDOW = 2              # Standard: so viele Runden darf der Takt dem langsamsten Rechner voraus sein
STEP_WINDOW_MAX = 5
                             # (1: eine Aktion kommt höchstens eine Runde verspätet an)
STEP_HOLD_MAX = 2.0          # s: so lange hält ein "step_hold" (Spieler baut gerade) den Takt an
STEP_CHECK_EVERY = 25        # alle n Runden exakter Vergleich (bei 0,2 s: alle 5 s)
STEP_DEFAULT_MS = 200.0      # angenommene Spielzeit (ms) je Simulationsschritt, bis gemessen
STEP_MAX_STEPS = 60          # höchstens so viele Schritte je Runde
STEP_MIN_MEASURE = 5         # so viele Runden des Gastgebers, bevor die Schrittlänge gilt
STEP_SPEEDS = (0, 1, 2, 3, 4)
STEP_LOAD_RESEND = 60.0      # s: Lade-Auftrag an den Gastgeber erneut schicken
STEP_STALL_RESEND = 5.0      # s ohne Fortschritt eines Rechners: seine offenen Runden erneut schicken
STEP_STALL_SYNC = 30.0       # s ohne Fortschritt: Abgleich, statt für immer zu warten
STEP_REPORT_EVERY = 2.0      # s: Zustandszeile der Runden im Konsolenfenster

# Gleichtakt (Art "takt", Standard): die Spiele laufen selbst im normalen
# Tempo, der Gastgeber gibt nur eine Grenze vor ("grant": bis Spielzeit g ms).
# Aktionen gelten zu einer festen Spielzeit (at, ms) und werden im
# Simulationsteil der Mod genau dort ausgeführt; Prüfungen alle TAKT_CHECK_MS.
STEP_STYLES = ("takt", "runden")
STEP_STYLE_LABELS = {"takt": "Gleichtakt", "runden": "Runden"}
TAKT_CHECK_MS = 15000        # ms Spielzeit zwischen zwei exakten Prüfungen
TAKT_LEAD_PER_WINDOW = 0.75  # s Echtzeit Vorsprung je "vorlauf" (Standard 2 -> 1,5 s)
TAKT_GRANT_EVERY = 1.0       # s: Grenze spätestens so oft erneut schicken
TAKT_LEADER_TTL = 20.0       # s: so lange bleibt ein Spieler nach seiner letzten Aktion "Bauender"
TAKT_LEADER_IDLE = 0.3       # s nach seiner Meldung "baut" (die gilt 1 s), bevor ein anderer Bauender werden kann
TAKT_BUSY_REAL = 0.4         # s Echtzeit: so weit bleiben die anderen hinter dem Bauenden (+ 1 Schritt)
TAKT_STALL_MOVE = 200.0      # ms Spielzeit: weniger Fortschritt zählt als Stillstand
# Werte des exakten Vergleichs, die keine Neusynchronisation auslösen
STEP_SOFT_KEYS = {"money"}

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


STEP_LABELS = {"gt": "Spielzeit", "money": "Kasse", "vehicles": "Fahrzeugpositionen",
               "persons": "Einwohner (Sims)", "buildings": "Stadtgebäude", "industries": "Industrien"}


def compare_step(a, b):
    """Exakter Vergleich im Schritt-Lockstep. Gibt (harte, weiche) Abweichungen
    als Listen von Bezeichnungen zurück. Nicht lesbare Werte ("?…") zählen nicht."""
    hard, soft = [], []
    fa, fb = a.get("fp") or {}, b.get("fp") or {}
    for key in sorted(set(fa) | set(fb)):
        va, vb = fa.get(key), fb.get(key)
        if not isinstance(va, str) or not isinstance(vb, str) or va.startswith("?") or vb.startswith("?"):
            continue
        if va != vb:
            (soft if key in STEP_SOFT_KEYS else hard).append(STEP_LABELS.get(key, key))
    same, reason, _drift = compare_fingerprints({"infra": a.get("infra"), "fleet": a.get("fleet")},
                                                {"infra": b.get("infra"), "fleet": b.get("fleet")})
    if not same:
        hard.append(reason)
    return hard, soft


def format_takt_trace(name, m):
    """Zustand des Gleichtakts aus Sicht einer Mod (step_trace mit style "takt")."""
    t = m.get("takt") if isinstance(m.get("takt"), dict) else {}

    def sec(v):
        return f"{v / 1000.0:.1f} s" if isinstance(v, (int, float)) and not isinstance(v, bool) else "–"
    parts = [f"Spielzeit {sec(t.get('gtm'))}, Grenze {sec(t.get('grant')) if t.get('grant') else 'noch keine'}"]
    if t.get("held"):
        parts.append("WARTET" + (f" ({t.get('why')})" if t.get("why") else ""))
    if t.get("selfHold"):
        parts.append("hält für eigenen Bau an")
    if t.get("busy"):
        parts.append("baut gerade")
    parts.append(f"Simulationsteil {'bereit' if t.get('engineOk') else 'NICHT bereit'}"
                 + (" – NOTBETRIEB" if t.get("fallback") else ""))
    parts.append(f"Aktionen offen {t.get('sent')} (+{t.get('pending')} neu), ausgeführt {t.get('applied')}, "
                 f"zu spät {t.get('late')}, Prüfungen {t.get('checks')}")
    if t.get("stepMs"):
        parts.append(f"Schritt {t.get('stepMs')} ms" + (f" (größter Sprung {t.get('maxStep')} ms)"
                                                        if t.get("maxStep") and t.get("maxStep") != t.get("stepMs") else ""))
    parts.append(f"angehalten {t.get('holds')}×")
    parts.append(f"Spieltempo {m.get('speed')}, Takt-Tempo {m.get('stepSpeed')}")
    if m.get("dirty"):
        parts.append(f"eigene Bauten offen {m.get('dirty')}")
    if m.get("current"):
        parts.append(f"wendet an: {m.get('current')}")
    parts.append(f"Austausch: gelesen {m.get('inRead')}/{m.get('inSeq')}, geschrieben {m.get('outSeq')}")
    if m.get("exErrors"):
        parts.append(f"Austausch-Fehler {m.get('exErrors')} ({m.get('exError')})")
    if m.get("statusMisses"):
        parts.append(f"Status-Datei {m.get('statusMisses')}× nicht lesbar (überbrückt)")
    parts.extend(_watch_parts(m))
    return f"  Mod {name}: " + " · ".join(parts)


def _watch_parts(m):
    """0.5.28: Spiel-Ereignisse beim Game-Script, erfasste Bäume/Steine und Gelände."""
    out = []
    if m.get("guiEv") is not None:
        out.append(f"Spiel-Ereignisse {m.get('guiEv')}")
    if m.get("assets"):
        out.append(f"Bäume/Steine erfasst {m.get('assets')}")
    if m.get("terrain"):
        out.append(f"Gelände erfasst {m.get('terrain')}")
    return out


def idle_trace_key(m):
    """0.5.32: Vor dem Start des Gleichlaufs (Abgleich/Laden) kam alle 2 s
    dieselbe Zeile, nur mit anderen Zählern. Gezeigt wird sie nur noch, wenn
    sich daran etwas Aussagekräftiges ändert. None = Gleichlauf läuft (immer zeigen)."""
    if m.get("e"):
        return None
    return (m.get("style"), m.get("stepping") not in (False, None), m.get("current"),
            m.get("speed"), m.get("exErrors"), m.get("statusMisses"), m.get("lostBuilds"))


def format_step_trace(name, m, style=None):
    """Zustand der Runden aus Sicht einer Mod (Nachricht step_trace) als Zeile.
    style: Art des Gleichlaufs, falls bekannt (die Mod kennt sie erst mit der Epoche)."""
    if m.get("style") == "takt" and m.get("e"):
        return format_takt_trace(name, m)
    if not m.get("e"):
        style = m.get("style") or style
        if style == "takt":
            head = "Gleichtakt noch nicht gestartet (Abgleich/Laden)"
        elif style == "runden":
            head = "keine Runden gestartet (Abgleich/Laden)"
        else:
            head = "Gleichlauf noch nicht gestartet (Abgleich/Laden)"
    else:
        head = f"fertig {m.get('done')}, erhalten bis {m.get('issued')} ({m.get('turnsWaiting')} offen)"
    parts = [head]
    if m.get("stepping") is not False and m.get("stepping") is not None:
        parts.append(f"RECHNET seit {m.get('stepping')} s")
    if m.get("current"):
        parts.append(f"wendet an: {m.get('current')}")
    if m.get("queue"):
        parts.append(f"Warteschlange {m.get('queue')} (nächste an Grenze {m.get('nextAt')})")
    if m.get("dirty"):
        parts.append(f"eigene Bauten offen {m.get('dirty')}")
    if m.get("hold"):
        parts.append("Halt gesendet")
    parts.append(f"Spieltempo {m.get('speed')}, Takt-Tempo {m.get('stepSpeed')}, Spielzeit {m.get('gt')}")
    parts.append(f"Austausch: gelesen {m.get('inRead')}/{m.get('inSeq')}, geschrieben {m.get('outSeq')}")
    if m.get("exErrors"):
        parts.append(f"Austausch-Fehler {m.get('exErrors')} ({m.get('exError')})")
    if m.get("statusMisses"):
        parts.append(f"Status-Datei {m.get('statusMisses')}× nicht lesbar (überbrückt)")
    parts.extend(_watch_parts(m))
    for key, label in (("doneResent", "Meldung wiederholt"), ("oob", "Zeit außerhalb"),
                       ("lostBuilds", "Bauten im Abgleich")):
        if m.get(key):
            parts.append(f"{label} {m.get(key)}")
    return f"  Mod {name}: " + " · ".join(parts)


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
        self.files_sent_at = None
        self.sync_from_game = False  # war beim Start des Abgleichs im Spiel (0.5.33)
        self.mod_seen = False
        self.mod_last = None         # Zeitpunkt der letzten Nachricht der Mod
        self.mod_version = None
        self.mod_lost = False        # "antwortet nicht mehr" schon gemeldet
        self.left_game = False       # Spiel verlassen/abgestürzt, Bridge noch verbunden (0.5.30)
        self.mismatches = 0
        self.drift = None
        self.last_check = None
        self.base_gseq = 0           # alle Aktionen bis hier stecken im geladenen Stand bzw. im Rückstand
        self.game = None             # Spielversion/DLCs dieses PCs (gameinfo.public)
        self.game_warn = None        # Unterschiede zum Gastgeber (Text) oder None

    def state(self):
        if not self.connected:
            return "offline"
        if self.left_game and not self.active and not self.sync_token:
            return "Spiel verlassen (geschlossen/abgestürzt) – bekommt beim Zurückkommen die Karte"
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
                "mod": self.mod_state(now) if self.connected else "fehlt", "modVersion": self.mod_version,
                "gameWarn": self.game_warn}


class HostCore:
    def __init__(self, host_name="Gastgeber", players_file=None, clock=time.time, on_log=None, lobby=False,
                 world_sync_minutes=0, bridge_version=__version__, step_mode=False, det_random=True,
                 det_order=True, det_towns=True, drift_resync=None, host_game=None, step_window=STEP_WINDOW, step_style="takt",
                 host_reload=None):
        self.clock = clock
        # Abgleich (0.5.30): Der Gastgeber speichert nur und lädt nicht neu; nur
        # die Mitspieler laden die Karte. Fehlende Aktionen bekommt er nachgereicht.
        # Im exakten Runden-Lockstep lädt der Gastgeber weiter mit (gleicher
        # Simulationsstand bis aufs Bit); im Gleichtakt nicht.
        if host_reload is None:
            host_reload = HOST_RELOAD if HOST_RELOAD is not None else step_style != "takt"
        self.host_reload = bool(host_reload)
        self.bridge_version = bridge_version
        self.on_log = on_log
        self.on_trace = None         # Zustandszeilen (nur Konsole/Protokolldatei, nicht die Lobby)
        self._report_at = 0.0
        self._quiet = {}             # 0.5.32: letzte Statuszeile je Quelle (Abgleich/Laden)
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
        host.game = gameinfo.public(host_game) if host_game else None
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
        # Bau, der bei einem Mitspieler nicht angewendet werden konnte: Abgleich
        # nach kurzer Sammelpause (weitere Bauten gehen im selben Abgleich mit)
        self.repair_due = None
        self.repair_reason = ""
        self.desyncs = 0
        self.dettest = None                # laufender Determinismus-Test
        self.dettest_last = None           # Ergebnis des letzten Tests
        # Schritt-Lockstep
        self.step_mode = bool(step_mode)
        # Gleichlauf-Hilfen der Simulation im Schritt-Lockstep (determinism.lua):
        # stehen im Spielstand, gelten ab dem Laden auf allen PCs
        self.det_random = bool(det_random)
        self.det_order = bool(det_order)
        self.det_towns = bool(det_towns)
        self.drift_resync = DRIFT_RESYNC if drift_resync is None else bool(drift_resync)
        # Vorlauf: der Takt darf dem langsamsten Rechner so viele Runden voraus
        # sein. 1 = jede Runde erst nach allen Bestätigungen (exakter, aber jede
        # Runde kostet einen ganzen Hin- und Rückweg); 2+ = flüssiger, eine
        # Bauaktion kommt bei den anderen dafür öfter eine Runde später an.
        self.step_window = max(1, min(STEP_WINDOW_MAX, int(step_window or STEP_WINDOW)))
        # Art des Lockstep: "takt" (Spiele laufen flüssig, Aktionen zu fester
        # Spielzeit) oder "runden" (Spiele stehen, der Gastgeber gibt Runden vor)
        self.step_style = step_style if step_style in STEP_STYLES else "takt"
        self.step = None                   # Zustand der laufenden Epoche (siehe _step_begin)
        self.step_phase = None             # None | "sync" | "hostload" | "run"
        self.step_host = None              # Gastgeber lädt mit: {"at", "loaded", "saved"}
        self.step_phase_at = 0.0
        self.step_speed = 1
        self.step_ms = None                # gemessene Spielzeit (ms) je Schritt
        self.step_token = None             # Spielstand-Token des laufenden Abgleichs
        self.step_targets = []             # Mitspieler, die diesen Abgleich laden
        self.step_stats = {"turns": 0, "checks": 0, "checksOk": 0, "late": 0, "epochs": 0,
                           "lastCheck": None, "softDiff": None}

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
        msg = {"t": "players", "players": self.player_list(), "started": self.started, "company": self.company,
               "stepMode": self.step_mode}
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
        if self.step_mode:
            out += self._step_sync("Spielstart")
        else:
            for pid in self._others(HOST_PID):
                out += self.start_sync(pid)
        out += self._broadcast_players()
        return out

    # Beitreten / Verlassen ---------------------------------------------------
    def _check_game(self, p):
        """Spielversion/DLCs mit dem Gastgeber vergleichen; Text der Unterschiede oder None."""
        diffs = gameinfo.differences(self.players[HOST_PID].game, p.game)
        p.game_warn = ", ".join(diffs) if diffs else None
        if p.game_warn:
            self.log(f"Achtung: {p.name} hat {p.game_warn} – mit verschiedenem Spiel laufen die "
                     "Simulationen auseinander. Bitte überall dieselbe Spielversion und dieselben DLCs.")
        elif p.game:
            self.log(f"{p.name}: {gameinfo.describe(p.game)}")
        return p.game_warn

    def join(self, name, game=None):
        name = (name or "").strip()[:40] or "Spieler"
        if name == self.players[HOST_PID].name:
            # Gleicher Name wie der Gastgeber (z.B. derselbe Windows-Benutzername
            # auf beiden PCs): sonst weiß niemand, wer gemeint ist
            n = 2
            while (f"{name} ({n})" in self.names and self.names[f"{name} ({n})"] in self.players
                   and self.players[self.names[f"{name} ({n})"]].connected):
                n += 1
            name = f"{name} ({n})"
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
        p.left_game = False
        p.game = gameinfo.public(game) if isinstance(game, dict) else None
        self.players[pid] = p
        self._save_names()
        self.log(f"{name} ({pid}) ist beigetreten")
        warn = self._check_game(p)
        out = [(pid, {"t": "welcome", "playerId": pid, "players": self.player_list(),
                      "hostName": self.players[HOST_PID].name, "started": self.started,
                      "company": self.company, "stepMode": self.step_mode})]
        out += self._broadcast_players()
        out += self._info_all(f"{name} ist beigetreten.", exclude=pid)
        if warn:
            out += self._info_all(f"Achtung: {name} hat {warn}. Mit verschiedenem Spiel laufen die Spiele "
                                  "auseinander – bitte dieselbe Spielversion und dieselben DLCs verwenden.")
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
        if self.step_mode:
            if self.step:
                self.step["done"].pop(pid, None)
            out += self._step_after_sync()
            return out
        out += self._maybe_unpause()
        return out

    # Synchronisation über Spielstand -----------------------------------------
    def start_sync(self, pid):
        if self.step_mode and self.started:
            # Im Schritt-Lockstep laden immer alle denselben Spielstand
            return self._step_sync(f"{self.players[pid].name} bekommt die Karte")
        return self._start_sync_one(pid)

    def _start_sync_one(self, pid, token=None):
        p = self.players[pid]
        p.sync_from_game = p.active and p.mod_last is not None and not p.mod_lost
        p.active = False
        p.sync_token = token or uuid.uuid4().hex[:16]
        p.sync_requested_at = self.clock()
        p.save_mtime = None
        p.files_sent = False
        p.mismatches = 0
        self.log(f"Synchronisation für {p.name} gestartet – Gastgeber speichert '{SAVE_NAME}'")
        out = []
        if not self.paused_for_sync and not self.step_mode:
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
        if self.step_mode:
            # Wer diesen Spielstand lädt, hält das Spiel sofort an (Runden kommen vom Gastgeber)
            msg["stepMode"] = True
            msg["hostKeeps"] = not self.host_reload
            msg["det"] = {"random": self.det_random, "order": self.det_order, "towns": self.det_towns}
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
        p.files_sent_at = self.clock()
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
        if self.step_mode:
            # Rückstand und Weiterspielen erst, wenn auch der Gastgeber dieselbe Karte geladen hat
            return self._broadcast_players() + self._step_after_sync()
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
        """Mods, die seit MOD_TIMEOUT schweigen, einmal als getrennt melden.

        0.5.30: Schweigt die Mod eines Mitspielers im laufenden Spiel länger als
        MOD_LEFT_TIMEOUT (Spiel beendet, abgestürzt, ins Hauptmenü), gilt er als
        nicht mehr im Spiel – auch wenn seine Bridge noch verbunden ist. Vorher
        tat die Lobby so, als wäre er noch da; der Gleichtakt wartete auf ihn,
        und kam er zurück, bekam er keine Karte. Jetzt steht er in der Lobby als
        „Spiel verlassen“, und meldet sich seine Mod wieder, bekommt er die Karte."""
        now = self.clock()
        lost = [p for p in self.players.values()
                if p.connected and p.mod_last is not None and not p.mod_lost and now - p.mod_last > MOD_TIMEOUT]
        for p in lost:
            p.mod_lost = True
            self.log(f"Mod von {p.name} antwortet nicht mehr (Spiel beendet, im Menü oder hängt?)")
        out = []
        for p in self.players.values():
            if p.pid == HOST_PID or not p.connected or p.left_game or p.mod_last is None:
                continue
            silent = now - p.mod_last
            if p.active:
                # 0.5.33: der Merker sync_token bleibt nach dem Laden stehen – er
                # schaltete die Erkennung bisher ganz ab (abgestürzter Mitspieler
                # wurde nie als „Spiel verlassen“ erkannt)
                if silent <= MOD_LEFT_TIMEOUT:
                    continue
                if self.step_mode and self.step_phase not in (None, "run"):
                    continue
                out += self._left_game(p, silent)
            elif p.sync_token and self.started:
                # Wartet auf die Karte: Bis zur Übertragung läuft sein Spiel weiter
                # (die Mod meldet sich); danach lädt er und darf länger schweigen.
                if p.files_sent:
                    since = max(p.mod_last, p.files_sent_at or 0)
                    if now - since > SYNC_LOAD_TIMEOUT:
                        out += self._left_game(p, now - since)
                elif p.sync_from_game and silent > MOD_LEFT_TIMEOUT:
                    out += self._left_game(p, silent)
        return out

    def _left_game(self, p, silent=MOD_LEFT_TIMEOUT):
        """Das Spiel dieses Mitspielers ist zu (beendet, abgestürzt, Hauptmenü).
        0.5.33: Er fällt auch aus einem laufenden Abgleich heraus – die Karte
        wird nicht mehr an ihn geschickt, und der Gleichtakt wartet nicht auf ihn."""
        p.left_game = True
        p.active = False
        p.sync_token = None
        p.save_mtime = None
        p.files_sent = False
        self.log(f"{p.name} hat das Spiel verlassen (Mod antwortet seit {silent:.0f} s nicht – Spiel "
                 "geschlossen oder abgestürzt) – es geht ohne ihn weiter; kommt er zurück, bekommt er "
                 "die aktuelle Karte")
        out = self._broadcast_players()
        out += self._info_all(f"{p.name} hat das Spiel verlassen (geschlossen oder abgestürzt).", exclude=p.pid)
        if self.step_mode:
            if self.step:
                self.step["done"].pop(p.pid, None)
                for key in ("gt", "grant", "grant_at", "grant_speed", "busy", "moved"):
                    if isinstance(self.step.get(key), dict):
                        self.step[key].pop(p.pid, None)
                if (self.step.get("stall") or {}).get("pid") == p.pid:
                    self.step["stall"] = None
            if self.step_phase in ("sync", "hostload"):
                self.step_targets = [pid for pid in self.step_targets if pid != p.pid]
                out += self._step_after_sync()
        else:
            out += self._maybe_unpause()
        return out

    def _handle(self, p, sender, msg, t):
        if t == "op":
            reason = self._validate(p, msg)
            if reason:
                self.log(f"Abgelehnt ({p.name}): {reason}")
                return [(sender, {"t": "reject", "lseq": msg.get("lseq"), "reason": reason})]
            self.gseq += 1
            out_msg = {"t": "op", "gseq": self.gseq, "from": sender, "kind": msg.get("kind"),
                       "data": msg.get("data"), "gt": msg.get("gt")}
            if self.step_mode and self.step:
                out_msg.update(self._step_schedule(p, msg))
            self.oplog.append((self.gseq, self.clock(), sender, out_msg, msg.get("inst"), msg.get("lseq")))
            return [(pid, out_msg) for pid in self._others(sender, active_only=True)]

        if t in HOST_ONLY:
            if sender != HOST_PID:
                return []
            return [(pid, msg) for pid in self._others(sender)]

        if self.step_mode and t in ("speed_request", "turn_done", "step_check", "ack", "sync_check",
                                    "step_hold", "step_release", "step_wait", "step_unknown", "step_trace",
                                    "tpos", "tlate"):
            return self._step_handle(p, msg, t)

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
            # Fehlersuche (0.5.24): Ablauf des Nachbaus beim Mitspieler
            dbg = msg.get("dbg")
            if isinstance(dbg, list):
                for line in dbg[:100]:
                    self.log(f"  {p.name}: {str(line)[:400]}")
            if not msg.get("ok"):
                self.failures += 1
                self.log(f"Aktion #{msg.get('gseq')} konnte bei {p.name} nicht angewendet werden ({msg.get('err')})")
                if self.started and REPAIR_DELAY is not None and self.repair_due is None:
                    self.repair_due = self.clock() + REPAIR_DELAY
                    self.repair_reason = f"Aktion #{msg.get('gseq')} bei {p.name} nicht übernommen"
                    self.log(f"Damit beide Spiele gleich bleiben, wird die Karte in {REPAIR_DELAY:.0f} s abgeglichen "
                             "(weitere Bauten bis dahin gehen mit)")
            elif msg.get("err"):
                self.log(f"Aktion #{msg.get('gseq')} bei {p.name} angewendet: {msg.get('err')}")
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

        if t == "step_mode":
            return self.set_step_mode(msg.get("on")) if sender == HOST_PID else []

        if t == "dettest_result":
            return self._dettest_result(p, msg)

        if t == "saved":
            if not msg.get("ok"):
                return [(HOST_PID, {"t": "info", "text": f"Bitte jetzt speichern als '{SAVE_NAME}'."})]
            if (sender == HOST_PID and self.step_mode and not self.host_reload
                    and self.step_phase in ("sync", "hostload") and self.step_host is None
                    and isinstance(msg.get("sync"), dict)):
                # Gastgeber hat gespeichert und bleibt im Spiel: Sein Stand ist der
                # Spielstand plus seine eigenen Aktionen seither.
                self.step_host = {"at": self.clock(), "loaded": True, "saved": msg.get("sync"), "kept": True}
                self.log("Schritt-Lockstep: Gastgeber hat gespeichert und spielt weiter (kein Neuladen)")
                return self._step_after_sync()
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
            if self.step_mode and self.started:
                if (self.step_phase in ("sync", "hostload") and self.step_host
                        and msg.get("token") == self.step_token):
                    # Gastgeber hat dieselbe Karte geladen wie alle: Runden beginnen,
                    # sobald auch alle Mitspieler sie geladen haben
                    self.step_host.update(loaded=True, saved=msg.get("saved"))
                    if self.step_phase == "hostload":
                        return self._step_begin(msg.get("saved"))
                    self.log("Schritt-Lockstep: Gastgeber hat die Karte geladen – warte auf die Mitspieler")
                    return self._step_after_sync()
                if self.step_phase == "run" and restarted:
                    return self._step_sync("Gastgeber hat neu geladen")
                if self.step_phase is None and not self._others(HOST_PID):
                    return self._step_begin(None)
                # Sonst läuft gerade ein Abgleich: offene Speicher-Anfragen erneut schicken
                return [(HOST_PID, self._save_request(q)) for q in self.waiting_for_save()]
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
        if (p.active and self.step_mode and self.step_phase in ("sync", "hostload")
                and msg.get("token") == p.sync_token and msg.get("active")):
            return []      # hat die Karte dieses Abgleichs schon geladen
        if p.active:
            # Mitspieler hat neu geladen -> sein Stand ist veraltet
            self.log(f"{p.name} hat neu geladen – neue Synchronisation")
            return self.start_sync(p.pid)
        if p.sync_token and msg.get("token") == p.sync_token and msg.get("active"):
            return self._activate(p, msg.get("saved"))
        if self.started and not p.active and not p.sync_token:
            # 0.5.30: zurück im Spiel (nach Verlassen, Absturz, Hauptmenü): Karte holen
            was_left = p.left_game
            p.left_game = False
            self.log(f"{p.name} ist {'zurück' if was_left else ''} im Spiel – bekommt die aktuelle Karte")
            out += self._info_all(f"{p.name} ist zurück – die Karte wird übertragen.", exclude=p.pid)
            return out + self.start_sync(p.pid)
        return out

    def _validate(self, p, msg):
        if not p.active:
            return "Spieler ist (noch) nicht synchron"
        if self.step_mode and self.started and self.step_phase != "run" and p.pid != HOST_PID:
            # Der Spielstand dieses Abgleichs ist schon verteilt: die Aktion käme nicht mehr hinein
            return "Karten-Abgleich läuft – bitte warten, bis die Runden weitergehen"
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
        if self.step_mode:
            return out + self._step_sync(reason)
        for pid in targets:
            out += self.start_sync(pid)
        return out

    def tick(self):
        """Regelmäßig von der Netzwerkschicht aufgerufen."""
        out = self._check_mods()
        return out + self._tick()

    def _repair_tick(self):
        if self.repair_due is None or self.clock() < self.repair_due:
            return []
        if not self.started:
            self.repair_due = None
            return []
        if self.step_mode and self.step_phase != "run":
            return []     # gerade läuft schon ein Abgleich – danach ist alles gleich
        if not self.step_mode and (self.paused_for_sync or any(
                p.sync_token and not p.active and p.connected for p in self.players.values())):
            return []
        reason = self.repair_reason or "Bau nicht übernommen"
        self.repair_due = None
        return self.sync_all(reason)

    def _tick(self):
        if self.step_mode and self.started:
            if self.repair_due is not None and self.step_phase == "run":
                rep = self._repair_tick()
                if rep:
                    return rep
            out = self._step_tick()
            if self.step_phase != "run":
                return out
            return out + self._world_sync_tick()
        if self.dettest:
            d = self.dettest
            if self.clock() - d["at"] > DETTEST_TIMEOUTS.get(d["phase"], 600.0):
                return self._dettest_finish(error=f"Zeitüberschreitung (Schritt '{d['phase']}')")
            return []
        return self._repair_tick() or self._world_sync_tick()

    def _world_sync_tick(self):
        if not self.started or not self.world_sync_interval:
            return []
        if self.step_mode:
            # Im Schritt-Lockstep finden die exakten Prüfungen jede Abweichung;
            # ein Abgleich hieße, dass alle PCs neu laden (dauert lange)
            return []
        if self.clock() - self.last_world_sync < self.world_sync_interval:
            return []
        if self.paused_for_sync or any(p.sync_token and not p.active and p.connected
                                       for p in self.players.values()):
            return []   # gerade läuft schon ein Abgleich
        return self.sync_all("regelmäßiger Welt-Abgleich")

    # Schritt-Lockstep ------------------------------------------------------------
    #
    # Ablauf einer Epoche:
    #  1. sync:     alle Mitspieler bekommen die Karte des Gastgebers (ein
    #               gemeinsames Token). Wer sie lädt, hält sofort an.
    #  2. hostload: der Gastgeber lädt denselben Spielstand – sein Zustand im
    #               Speicher könnte sich vom gespeicherten unterscheiden. Er
    #               lädt schon, sobald der Spielstand fertig geschrieben ist
    #               (gleichzeitig mit den Mitspielern, step_host_load); diese
    #               Phase ist nur das Warten auf ihn.
    #  3. run:      Aktionen, die nicht im Spielstand stecken, gehen an ALLE
    #               (Grenze 0), dann gibt der Gastgeber Runden vor:
    #               {"t": "turn", "e", "n", "steps"}. Jeder Rechner wendet an
    #               jeder Grenze die fälligen Aktionen an, rechnet die
    #               Schritte und meldet "turn_done". Höchstens STEP_WINDOW
    #               Runden Vorsprung vor dem Langsamsten.
    #  Aktionen: der Bauende hat sie an Grenze "bnd" (in seinem Spiel schon
    #  passiert); alle anderen wenden sie an Grenze "at" an – der letzten
    #  vergebenen Runde, also bevor sie die nächste rechnen. Ist at > bnd,
    #  war die Aktion "verspätet": die Prüfungen dazwischen zählen nicht.
    #  Prüfung: alle STEP_CHECK_EVERY Runden melden alle ihre Messwerte direkt
    #  nach den Schritten (vor den Aktionen dieser Grenze); der Gastgeber
    #  vergleicht exakt. Zweimal hintereinander verschieden -> neuer Abgleich.
    #
    # Art "takt" (Gleichtakt, Standard) – Phasen 1 und 2 wie oben, dann:
    #  run: die Spiele laufen selbst im gewählten Tempo (flüssig wie allein).
    #       Jede Mod meldet laufend ihre Spielzeit ("tpos", ms). Der Gastgeber
    #       gibt jedem eine Grenze ("grant": g ms), bis zu der er laufen darf:
    #       Spielzeit des Langsamsten + Vorlauf. Wer an seiner Grenze ist, hält
    #       kurz an (Tempo 0) und läuft weiter, sobald sie wächst.
    #  Aktionen: der Bauende hat sie zur Spielzeit gtm schon (Bauwerk:
    #       timeBuilt, Fahrzeug: purchaseTime, sonst Zeit des Bauereignisses);
    #       alle anderen führen sie im Simulationsteil der Mod genau bei
    #       Spielzeit at = gtm aus. Damit niemand diese Zeit schon überschritten
    #       hat, bleiben alle anderen hinter dem, der gerade baut ("Bauender",
    #       busy in tpos), und beim Bauen selbst hält "step_hold" (gt) sie an.
    #       Kam eine Aktion trotzdem zu spät, meldet die Mod "tlate".
    #  Prüfung: alle TAKT_CHECK_MS Spielzeit misst der Simulationsteil jeder
    #       Mod im selben Schritt; Vergleich wie bei den Runden (n = Spielzeit).
    def set_step_style(self, style):
        """Art des Lockstep umschalten. Läuft er gerade, laden alle dieselbe
        Karte und beginnen in der neuen Art (die Epoche hängt an der Art)."""
        if style not in STEP_STYLES or style == self.step_style:
            return []
        self.step_style = style
        label = STEP_STYLE_LABELS[style]
        self.log(f"Lockstep-Art: {label}")
        out = []
        if self.step_mode and self.started:
            out += self._info_all(f"Lockstep-Art umgestellt auf {label} – alle laden dieselbe Karte.")
            out += self._step_sync(f"Art {label}")
        out += self._broadcast_players()
        return out

    def set_step_mode(self, on):
        on = bool(on)
        if on == self.step_mode:
            return []
        self.step_mode = on
        out = []
        if on:
            self.log(f"Lockstep eingeschaltet (Art: {STEP_STYLE_LABELS[self.step_style]})")
            self.paused_for_sync = False
            if self.started:
                out += self._info_all("Schritt-Lockstep eingeschaltet – alle laden dieselbe Karte, "
                                      "danach rechnen alle Rechner dieselben Simulationsschritte.")
                out += self._step_sync("Schritt-Lockstep eingeschaltet")
        else:
            self.log("Schritt-Lockstep ausgeschaltet – Spiele laufen wieder selbst (Takt über die Spielzeit)")
            self.step, self.step_phase, self.step_token, self.step_targets = None, None, None, []
            if self.started:
                out += self._info_all("Schritt-Lockstep ausgeschaltet – die Spiele laufen wieder selbst.")
                # Wer gerade lud, bekommt die Karte auf dem normalen Weg
                for p in self.players.values():
                    if p.connected and p.sync_token and not p.active and p.pid != HOST_PID:
                        out += self._start_sync_one(p.pid)
        note = {"t": "step_mode", "on": on, "speed": self.step_speed, "style": self.step_style}
        out += [(HOST_PID, note)]
        out += [(pid, note) for pid in self._others(HOST_PID)]
        out += self._broadcast_players()
        return out

    def _step_sync(self, reason):
        """Alle Mitspieler laden die Karte des Gastgebers, danach der Gastgeber selbst."""
        # 0.5.33: wer das Spiel geschlossen hat, bekommt keine Karte (erst wenn er zurückkommt)
        targets = [pid for pid in self._others(HOST_PID) if not self.players[pid].left_game]
        self.step = None
        self.last_world_sync = self.clock()
        if not targets:
            self.step_phase = None
            self.step_targets = []
            return self._step_begin(None)
        self.step_phase, self.step_phase_at = "sync", self.clock()
        self.step_token = uuid.uuid4().hex[:16]
        self.step_targets = targets
        self.step_host = None
        self.log(f"Schritt-Lockstep: Abgleich für alle ({reason}) – "
                 + ("auch der Gastgeber lädt die Karte neu" if self.host_reload
                    else "der Gastgeber speichert nur, die Mitspieler laden"))
        out = [(HOST_PID, {"t": "step_pause", "reason": reason})]
        out += [(pid, {"t": "step_pause", "reason": reason}) for pid in targets]
        for pid in targets:
            out += self._start_sync_one(pid, token=self.step_token)
        return out

    def step_host_load(self):
        """Der Spielstand dieses Abgleichs liegt fertig vor: der Gastgeber lädt
        ihn sofort – gleichzeitig mit den Mitspielern statt danach (sonst
        addieren sich die Ladezeiten)."""
        if not (self.step_mode and self.step_phase == "sync" and self.step_host is None):
            return []
        if not self.host_reload:
            return []           # der Gastgeber meldet "saved" und lädt nicht
        if not any(p.sync_token == self.step_token and p.save_mtime is not None
                   for p in self.players.values() if p.pid != HOST_PID):
            return []
        self.step_host = {"at": self.clock(), "loaded": False, "saved": None}
        self.log("Schritt-Lockstep: Gastgeber lädt die Karte gleichzeitig mit den Mitspielern")
        return [(HOST_PID, {"t": "step_load", "name": SAVE_NAME, "token": self.step_token})]

    def _step_after_sync(self):
        """Haben alle Mitspieler die Karte dieses Abgleichs? Hat auch der
        Gastgeber sie geladen, beginnen die Runden; sonst wird auf ihn gewartet."""
        if self.step_phase != "sync":
            return []
        targets = [pid for pid in self.step_targets
                   if pid in self.players and self.players[pid].connected
                   and not self.players[pid].left_game]
        self.step_targets = targets
        if any(not self.players[pid].active for pid in targets):
            return []
        if not targets:
            return self._step_begin(None)
        if self.step_host and self.step_host["loaded"]:
            return self._step_begin(self.step_host["saved"])
        self.step_phase, self.step_phase_at = "hostload", self.clock()
        if self.step_host:
            self.log("Schritt-Lockstep: alle Mitspieler haben die Karte – warte auf den Gastgeber")
            return []
        self.step_host = {"at": self.clock(), "loaded": False, "saved": None}
        self.log("Schritt-Lockstep: alle Mitspieler haben die Karte – Gastgeber lädt sie ebenfalls")
        return [(HOST_PID, {"t": "step_load", "name": SAVE_NAME, "token": self.step_token})]

    def _step_begin(self, saved):
        """Alle Rechner stehen auf demselben Spielstand: neue Epoche, Runden beginnen bei 1."""
        participants = [HOST_PID] + self._others(HOST_PID, active_only=True)
        epoch = uuid.uuid4().hex[:8]
        style = self.step_style
        self.step = {"epoch": epoch, "turn": 0, "at": self.clock(), "done": {pid: 0 for pid in participants},
                     "checks": {}, "late": [], "mismatch": {}, "host_gt": [], "waiting": None,
                     "holds": {}, "period": STEP_INTERVAL, "issued_at": None, "style": style,
                     # Gleichtakt: gemeldete Spielzeit (ms), vergebene Grenzen, Aktivität
                     "gt": {pid: None for pid in participants}, "grant": {}, "grant_at": {},
                     "grant_speed": {}, "busy": {}, "leader": None, "moved": {},
                     "check_keep": 10 * (TAKT_CHECK_MS if style == "takt" else STEP_CHECK_EVERY)}
        self.step_phase, self.step_phase_at = "run", self.clock()
        self.step_stats["epochs"] += 1
        for pid in participants:
            self.players[pid].base_gseq = self.gseq
        out = []
        # Was nicht im Spielstand steckt, wenden ALLE an der Grenze 0 an – auch der
        # Absender, denn auch er hat den Spielstand neu geladen.
        backlog = []
        if isinstance(saved, dict) and saved.get("inst"):
            for gseq, _ts, sender, msg, inst, lseq in self.oplog:
                if not self._in_save(saved, sender, inst, lseq, gseq):
                    backlog.append((sender, dict(msg, at=0, e=epoch, all=True)))
        host_kept = bool(self.step_host and self.step_host.get("kept"))
        if backlog:
            self.log(f"Schritt-Lockstep: {len(backlog)} Aktion(en) aus der Zeit des Abgleichs werden nachgeholt")
        start = {"t": "step_start", "e": epoch, "speed": self.step_speed, "steps": self._step_steps(),
                 "checkEvery": STEP_CHECK_EVERY, "style": style}
        if style == "takt":
            start.update(checkMs=TAKT_CHECK_MS, **self._takt_params())
        for pid in participants:
            # Hat der Gastgeber nicht neu geladen, hat er seine eigenen Aktionen schon
            out += [(pid, m) for sender, m in backlog
                    if not (host_kept and pid == HOST_PID and sender == HOST_PID)]
            out.append((pid, start))
        self.log(f"{'Gleichtakt' if style == 'takt' else 'Schritt-Lockstep'} läuft "
                 f"(Epoche {epoch}, {len(participants)} Rechner)")
        out += self._broadcast_players()
        return out

    def _step_participants(self):
        return [pid for pid in (self.step or {}).get("done", {})
                if pid in self.players and self.players[pid].connected]

    def _step_steps(self):
        """Schritte je Runde, so dass die Spielzeit im gewählten Tempo mit der
        Echtzeit läuft. Grundlage ist der tatsächliche Abstand der Runden (der
        Takt wartet auf den Langsamsten)."""
        ms = self.step_ms or STEP_DEFAULT_MS
        period = max(STEP_INTERVAL, (self.step or {}).get("period") or STEP_INTERVAL)
        return max(1, min(STEP_MAX_STEPS, int(round(max(1, self.step_speed) * period * 1000.0 / ms))))

    def trace(self, text):
        if self.on_trace:
            self.on_trace(text)

    def _step_report(self, now):
        """Alle STEP_REPORT_EVERY s eine Zeile: wo steht jeder Rechner?"""
        if now - self._report_at < STEP_REPORT_EVERY:
            return
        self._report_at = now
        st = self.step
        if self.step_phase != "run" or not st:
            waiting = [f"{p.name} ({p.state()})" for p in self.players.values()
                       if p.connected and p.pid != HOST_PID and not p.active]
            host = (self.step_host or {})
            rest = (f" · Gastgeber geladen: {'ja' if host.get('loaded') else 'nein'}"
                    + (f" · warte auf: {', '.join(waiting)}" if waiting else ""))
            # 0.5.32: nur bei einer Änderung (nicht alle 2 s dasselbe mit neuer Sekundenzahl)
            key = (self.step_phase, rest)
            if self._quiet.get("phase") != key:
                self._quiet["phase"] = key
                self.trace(f"Schritt-Lockstep: Phase {self.step_phase or 'keine'} seit "
                           f"{now - self.step_phase_at:.0f} s{rest}")
            return
        self._quiet.pop("phase", None)
        if st.get("style") == "takt":
            self.trace(self._takt_report_line(now))
            return
        done = " · ".join(f"{self.players[pid].name} ({pid}) {n}" for pid, n in sorted(st["done"].items()))
        stall = st.get("stall")
        extra = ""
        if stall:
            extra = f" · steht seit {now - stall['since']:.1f} s"
        if st["holds"]:
            extra += f" · Halt von {', '.join(st['holds'])}"
        self.trace(f"Runde {st['turn']} (Tempo {self.step_speed}x, {self._step_steps()} Schritte/Runde) · fertig: "
                   f"{done} · wartet auf: {st.get('waiting') or '–'}{extra}")

    def _step_tick(self):
        now = self.clock()
        if self.step_mode and self.started:
            self._step_report(now)
        if self.step_phase == "hostload" and now - self.step_phase_at > STEP_LOAD_RESEND:
            self.step_phase_at = now
            self.log("Schritt-Lockstep: Gastgeber hat die Karte noch nicht geladen – Auftrag erneut")
            return [(HOST_PID, {"t": "step_load", "name": SAVE_NAME, "token": self.step_token})]
        st = self.step
        if self.step_phase == "run" and st and st.get("style") == "takt":
            return self._takt_tick(now)
        if self.step_phase != "run" or not st or self.step_speed <= 0:
            if st:
                st["stall"] = None       # Pause ist kein Hängen
            return []
        parts = self._step_participants()
        if not parts:
            return []
        # Baut gerade jemand? Dann erst seine Aktion abwarten (sie gilt an seiner Grenze)
        for pid, (_bnd, since) in list(st["holds"].items()):
            if now - since > STEP_HOLD_MAX or pid not in parts:
                del st["holds"][pid]
        if st["holds"]:
            st["waiting"] = ", ".join(self.players[pid].name for pid in st["holds"]) + " (baut)"
            st["stall"] = None
            return []
        slowest = min(parts, key=lambda pid: st["done"].get(pid, 0))
        if st["turn"] - st["done"].get(slowest, 0) >= self.step_window:
            st["waiting"] = self.players[slowest].name
            return self._step_stalled(slowest, now)
        st["waiting"] = None
        st["stall"] = None
        if now - st["at"] < STEP_INTERVAL:
            return []
        if st["issued_at"] is not None:
            # tatsächlicher Rundenabstand (gleitend), für die Schritte je Runde
            gap = min(2.0, now - st["issued_at"])
            st["period"] = 0.8 * st["period"] + 0.2 * gap
        st["issued_at"] = now
        # gleichmäßiger Takt, aber kein Nachholen nach einer Wartezeit
        st["at"] = max(st["at"] + STEP_INTERVAL, now - STEP_INTERVAL)
        st["turn"] += 1
        self.step_stats["turns"] += 1
        msg = {"t": "turn", "e": st["epoch"], "n": st["turn"], "steps": self._step_steps(),
               "speed": self.step_speed}
        sent = st.setdefault("sent", {})
        sent[st["turn"]] = msg
        sent.pop(st["turn"] - 50, None)
        return [(pid, msg) for pid in parts]

    def _step_stalled(self, pid, now):
        """Ein Rechner meldet seine Runde nicht. Nach STEP_STALL_RESEND bekommt er
        die offenen Runden noch einmal (falls eine Nachricht verloren ging),
        nach STEP_STALL_SYNC laden alle die Karte neu, statt ewig zu warten."""
        st = self.step
        done = st["done"].get(pid, 0)
        stall = st.get("stall")
        if not stall or stall["pid"] != pid or stall["done"] != done:
            st["stall"] = {"pid": pid, "done": done, "since": now, "resent": False}
            return []
        waited = now - stall["since"]
        name = self.players[pid].name
        if self.players[pid].mod_lost:
            return []     # Mod schweigt: _check_mods nimmt ihn heraus, kein Abgleich für alle
        if waited > STEP_STALL_SYNC:
            self.step_stats["stalls"] = self.step_stats.get("stalls", 0) + 1
            self.log(f"Schritt-Lockstep: {name} hat Runde {done + 1} seit {waited:.0f} s nicht gemeldet")
            return self._step_sync(f"Runde {done + 1} hängt bei {name}")
        if waited > STEP_STALL_RESEND and not stall["resent"]:
            stall["resent"] = True
            self.log(f"Schritt-Lockstep: warte seit {waited:.0f} s auf {name} (Runde {done + 1}) – "
                     "schicke die offenen Runden erneut")
            sent = st.get("sent", {})
            return [(pid, sent[n]) for n in range(done + 1, st["turn"] + 1) if n in sent]
        return []

    def _step_schedule(self, p, msg):
        """Grenze, an der alle anderen diese Aktion anwenden."""
        st = self.step
        if st.get("style") == "takt":
            return self._takt_schedule(p, msg)
        at = st["turn"]
        bnd = msg.get("bnd") if msg.get("e") == st["epoch"] else None
        hold = st["holds"].get(p.pid)
        if hold and isinstance(bnd, int) and bnd >= hold[0]:
            del st["holds"][p.pid]
        if isinstance(bnd, int) and bnd < at:
            self.log(f"Schritt-Lockstep: Aktion von {p.name} kam {at - bnd} Runde(n) zu spät "
                     f"(gebaut an Grenze {bnd}, bei den anderen an {at})")
            st["late"].append((bnd, at))
            st["late"] = st["late"][-200:]
            self.step_stats["late"] += 1
        return {"at": at, "e": st["epoch"]}

    # Gleichtakt ---------------------------------------------------------------
    def _takt_params(self):
        """Abstände in ms Spielzeit. Die Wege zwischen den PCs kosten Echtzeit,
        darum wachsen sie mit dem Tempo.
          m:    so nah an ihrer Grenze hält eine Mod an (der Befehl "Tempo 0"
                wirkt erst im nächsten Schritt)
          r:    so viel Luft braucht sie, um wieder loszulaufen (> m, sonst
                stottert sie an der Grenze)
          busy: so weit bleiben alle hinter dem, der gerade baut
          lead: Vorsprung vor dem Langsamsten. Groß genug, dass der Bauende
                nicht selbst anhalten muss, wenn alle hinter ihm bleiben."""
        step = float(self.step_ms or STEP_DEFAULT_MS)
        sp = max(1, self.step_speed)
        m = 2 * step + 50 * sp
        r = m + step
        busy = step + TAKT_BUSY_REAL * 1000.0 * sp
        lead = max(busy + 2 * r + 2 * step, TAKT_LEAD_PER_WINDOW * self.step_window * 1000.0 * sp)
        return {"m": int(m), "r": int(r), "busy": int(busy), "lead": int(lead), "step": int(step)}

    def _takt_leader(self, now, parts):
        """Wer zuletzt gebaut/gekauft hat, ist der "Bauende": alle anderen bleiben
        hinter ihm, damit seine Aktionen bei ihnen noch rechtzeitig ankommen.
        Gewechselt wird, sobald er nicht mehr als "baut" gemeldet ist (+TAKT_LEADER_IDLE) –
        bauen zwei gleichzeitig, kann nur einer exakt sein."""
        st = self.step
        busy = st["busy"]
        cur = st.get("leader")
        cand = [pid for pid in parts if now - busy.get(pid, -1e12) < TAKT_LEADER_TTL]
        # 0.5.25: Der zuletzt Bauende bleibt vorn, auch wenn er gerade nichts tut.
        # Bis 0.5.24 lief danach jeder mit vollem Vorsprung – im Spiel lag der
        # Mitspieler 1,2 s vor dem Gastgeber, dessen nächster Fahrzeugkauf kam
        # bei ihm zu spät an, und Sims/Fahrzeuge/Stadtwachstum liefen auseinander.
        if cur not in parts:
            cur = None
        if cand:
            newest = max(cand, key=lambda pid: busy[pid])
            if newest != cur and (cur is None or now - busy[cur] >= TAKT_LEADER_IDLE):
                cur = newest
        if cur != st.get("leader"):
            self.trace(f"Gleichtakt: {'bauend ist jetzt ' + self.players[cur].name if cur else 'niemand baut mehr'}"
                       " – die anderen bleiben dahinter")
        st["leader"] = cur
        return cur

    def _takt_grants(self, now, parts):
        """Grenze (ms Spielzeit) und Grund für jeden Rechner."""
        st = self.step
        prm = self._takt_params()
        gts = st["gt"]
        low = min(gts[pid] for pid in parts)
        leader = self._takt_leader(now, parts)
        res = {}
        for pid in parts:
            g, why = low + prm["lead"], None
            for q, (s_ms, _since) in st["holds"].items():
                if q != pid and s_ms - prm["step"] < g:
                    g, why = s_ms - prm["step"], f"{self.players[q].name} baut gerade"
            if leader and leader != pid and gts[leader] - prm["busy"] < g:
                g, why = gts[leader] - prm["busy"], f"bleibt hinter {self.players[leader].name}"
            res[pid] = (int(g), why)
        return res, prm

    def _takt_tick(self, now):
        st = self.step
        parts = self._step_participants()
        if not parts:
            return []
        for pid, (_s, since) in list(st["holds"].items()):
            if now - since > STEP_HOLD_MAX or pid not in parts:
                del st["holds"][pid]
        missing = [pid for pid in parts if st["gt"].get(pid) is None]
        if missing:
            # noch nicht jeder hat seine Spielzeit gemeldet: niemand läuft los
            st["waiting"] = ", ".join(self.players[pid].name for pid in missing) + " (meldet sich nicht)"
            return self._takt_stalled(missing[0], now, None)
        grants, prm = self._takt_grants(now, parts)
        out = []
        for pid in parts:
            g, why = grants[pid]
            last = st["grant"].get(pid)
            if (last is None or g < last or g - last >= max(prm["step"], prm["r"] // 2)
                    or st["grant_speed"].get(pid) != self.step_speed
                    or now - st["grant_at"].get(pid, -1e12) >= TAKT_GRANT_EVERY):
                st["grant"][pid] = g
                st["grant_at"][pid] = now
                st["grant_speed"][pid] = self.step_speed
                msg = {"t": "grant", "e": st["epoch"], "g": g, "speed": self.step_speed,
                       "m": prm["m"], "r": prm["r"]}
                if why:
                    msg["why"] = why
                out.append((pid, msg))
        # Wer bremst? Der Langsamste, wenn jemand anderes an seiner Grenze steht
        slowest = min(parts, key=lambda pid: st["gt"][pid])
        waiting = [pid for pid in parts if pid != slowest
                   and st["gt"][pid] >= grants[pid][0] - prm["m"] and not grants[pid][1]]
        st["waiting"] = self.players[slowest].name if waiting else None
        if self.step_speed <= 0:
            st["stall"] = None          # Pause ist kein Hängen
            return out
        # Hängen: der Langsamste dürfte laufen, kommt aber nicht voran
        if grants[slowest][0] - st["gt"][slowest] > prm["r"]:
            out += self._takt_stalled(slowest, now, st["gt"][slowest])
        else:
            st["stall"] = None
        return out

    def _takt_stalled(self, pid, now, gt):
        """Ein Rechner kommt nicht voran, obwohl er dürfte (oder meldet sich
        nicht). Nach STEP_STALL_RESEND bekommt er Start und Grenze noch einmal,
        nach STEP_STALL_SYNC laden alle die Karte neu."""
        st = self.step
        stall = st.get("stall")
        moved = gt is not None and stall and stall.get("gt") is not None and gt - stall["gt"] >= TAKT_STALL_MOVE
        if not stall or stall["pid"] != pid or moved or (gt is not None and stall.get("gt") is None):
            st["stall"] = {"pid": pid, "gt": gt, "since": now, "resent": False}
            return []
        waited = now - stall["since"]
        name = self.players[pid].name
        what = "meldet keine Spielzeit" if gt is None else f"steht bei Spielzeit {gt / 1000.0:.1f} s"
        if self.players[pid].mod_lost:
            return []     # Mod schweigt (Spiel zu?): _check_mods nimmt ihn heraus, kein Abgleich
        if waited > STEP_STALL_SYNC:
            self.step_stats["stalls"] = self.step_stats.get("stalls", 0) + 1
            self.log(f"Gleichtakt: {name} {what} – seit {waited:.0f} s")
            return self._step_sync(f"Gleichtakt hängt bei {name}")
        if waited > STEP_STALL_RESEND and not stall["resent"]:
            stall["resent"] = True
            self.log(f"Gleichtakt: {name} {what} seit {waited:.0f} s – schicke Start und Grenze erneut")
            st["grant"].pop(pid, None)
            prm = self._takt_params()
            return [(pid, {"t": "step_start", "e": st["epoch"], "speed": self.step_speed, "style": "takt",
                           "steps": self._step_steps(), "checkEvery": STEP_CHECK_EVERY,
                           "checkMs": TAKT_CHECK_MS, "again": True, **prm})]
        return []

    def _takt_pos(self, p, msg):
        st = self.step
        gt = msg.get("gt")
        if isinstance(gt, (int, float)) and not isinstance(gt, bool):
            st["gt"][p.pid] = float(gt)
        if msg.get("busy"):
            st["busy"][p.pid] = self.clock()
        ms = msg.get("stepMs")
        if (p.pid == HOST_PID and isinstance(ms, (int, float)) and not isinstance(ms, bool)
                and 20 <= ms <= 5000):
            if self.step_ms is None or abs(ms - self.step_ms) > 0.05 * self.step_ms:
                self.log(f"Gleichtakt: ein Simulationsschritt = {ms:.0f} ms Spielzeit")
            self.step_ms = float(ms)
        return []

    def _takt_hold(self, p, msg):
        """Ein Spieler hat gerade gebaut (Spielzeit gt): niemand sonst darf
        diese Zeit erreichen, bevor seine Aktion da ist. Der Baubereich wird
        bei allen anderen sofort als Bauverbotszone markiert."""
        st = self.step
        gt = msg.get("gt")
        if isinstance(gt, (int, float)) and not isinstance(gt, bool):
            st["holds"][p.pid] = (float(gt), self.clock())
            st["busy"][p.pid] = self.clock()
        area = msg.get("area")
        if isinstance(area, dict):
            zone = {"t": "zone", "from": p.pid, "area": area}
            return [(pid, zone) for pid in self._step_participants() if pid != p.pid]
        return []

    def _takt_late(self, p, msg):
        """Eine Aktion kam bei einem Rechner erst nach ihrer Spielzeit an: bis
        dahin weicht er ab, die Prüfungen dazwischen zählen nicht."""
        st = self.step
        at, gt = msg.get("at"), msg.get("gt")
        if not (isinstance(at, (int, float)) and isinstance(gt, (int, float)) and gt > at):
            return []
        st["late"].append((at, gt))
        st["late"] = st["late"][-200:]
        if msg.get("quiet"):
            # Seit 0.5.18 führt der GUI-Teil fremde Aktionen aus, kurz nach
            # ihrem Zeitpunkt; lag eine Prüfung dazwischen, zählt sie nicht
            self.step_stats["lateQuiet"] = self.step_stats.get("lateQuiet", 0) + 1
            return []
        self.step_stats["late"] += 1
        self.log(f"Gleichtakt: Aktion #{msg.get('gseq')} kam bei {p.name} {(gt - at) / 1000.0:.1f} s "
                 "Spielzeit zu spät an – bis dahin kann sein Spiel abweichen")
        return []

    def _takt_schedule(self, p, msg):
        """Spielzeit, zu der alle anderen diese Aktion ausführen: dieselbe wie
        beim Bauenden."""
        st = self.step
        gtm = msg.get("gtm") if msg.get("e") == st["epoch"] else None
        others = {pid: g for pid, g in st["gt"].items() if pid != p.pid and g is not None}
        if isinstance(gtm, (int, float)) and not isinstance(gtm, bool):
            at = int(gtm)
        else:
            # ohne Zeitpunkt (alte Mod, Rückstand): kurz nach dem Schnellsten
            prm = self._takt_params()
            at = int(max(others.values()) + prm["step"]) if others else 0
        hold = st["holds"].get(p.pid)
        if hold and at >= hold[0]:
            del st["holds"][p.pid]
        ahead = [(pid, g) for pid, g in others.items() if g >= at]
        if ahead:
            # sicher zu spät: dort fehlt sie mindestens, bis die Nachricht ankommt
            names = ", ".join(f"{self.players[pid].name} ({(g - at) / 1000.0:.1f} s)" for pid, g in ahead)
            self.trace(f"Gleichtakt: Aktion von {p.name} (Spielzeit {at / 1000.0:.1f} s) – schon weiter: {names}")
        return {"at": at, "e": st["epoch"]}

    def _takt_report_line(self, now):
        st = self.step
        parts = self._step_participants()
        prm = self._takt_params()
        cells = []
        for pid in parts:
            g, last = st["gt"].get(pid), st["grant"].get(pid)
            if g is None:
                cells.append(f"{self.players[pid].name} ({pid}) –")
                continue
            held = last is not None and g >= last - prm["m"]
            cells.append(f"{self.players[pid].name} ({pid}) {g / 1000.0:.1f} s"
                         + (f" (Grenze {last / 1000.0:.1f}{', hält' if held else ''})" if last is not None else ""))
        extra = ""
        if st.get("leader"):
            extra += f" · bauend: {self.players[st['leader']].name}"
        if st["holds"]:
            extra += f" · Halt von {', '.join(self.players[q].name for q in st['holds'])}"
        stall = st.get("stall")
        if stall:
            extra += f" · {self.players[stall['pid']].name} steht seit {now - stall['since']:.1f} s"
        s = self.step_stats
        return (f"Gleichtakt (Tempo {self.step_speed}x, Vorlauf {prm['lead'] / 1000.0:.1f} s): " + " · ".join(cells)
                + f" · wartet auf: {st.get('waiting') or '–'}{extra} · Prüfungen {s['checksOk']}/{s['checks']} gleich"
                + (f" · {s['late']} zu spät" if s["late"] else ""))

    def _step_handle(self, p, msg, t):
        st = self.step
        if t == "step_trace":
            key = idle_trace_key(msg)
            if key is None or self._quiet.get(p.pid) != key:
                self._quiet[p.pid] = key
                self.trace(format_step_trace(f"{p.name} ({p.pid})", msg, self.step_style))
            return []
        if t == "speed_request":
            if not p.active:
                return []
            try:
                speed = int(msg.get("speed"))
            except (TypeError, ValueError):
                return []
            speed = max(min(STEP_SPEEDS), min(max(STEP_SPEEDS), speed))
            if speed == self.step_speed:
                return []
            self.step_speed = speed
            self.log(f"{p.name} setzt das Tempo auf {'Pause' if speed == 0 else f'{speed}x'}")
            note = {"t": "step_speed", "speed": speed, "by": p.name}
            return [(pid, note) for pid in self._step_participants() or [HOST_PID]]
        if not st or msg.get("e") != st["epoch"] or p.pid not in st["done"]:
            return []
        if t == "step_hold":
            if st.get("style") == "takt":
                return self._takt_hold(p, msg)
            if isinstance(msg.get("bnd"), int):
                st["holds"][p.pid] = (msg["bnd"], self.clock())
            return []
        if t == "tpos":
            return self._takt_pos(p, msg)
        if t == "tlate":
            return self._takt_late(p, msg)
        if t == "step_release":
            st["holds"].pop(p.pid, None)
            return []
        if t == "step_wait":
            # Die Mod wartet selbst auf etwas (Diagnose fürs Protokoll)
            self.log(f"Schritt-Lockstep: {p.name} wartet seit {msg.get('secs')} s – {str(msg.get('what'))[:120]} "
                     f"(Runde {msg.get('n')})")
            return []
        if t == "step_unknown":
            # Die Mod bekommt Runden, kennt die Epoche aber nicht (z.B. neu gestartet)
            self.log(f"Schritt-Lockstep: {p.name} kennt die laufenden Runden nicht ({msg.get('have')})")
            return self._step_sync(f"{p.name} hat die Runden verloren")
        if t == "turn_done":
            n = msg.get("n")
            if not isinstance(n, int):
                return []
            if msg.get("err"):
                self.log(f"Schritt-Lockstep: {p.name} konnte Runde {n} nicht rechnen ({msg.get('err')})")
                return self._step_sync(f"Runde {n} bei {p.name} fehlgeschlagen")
            before = st["done"].get(p.pid, 0)
            st["done"][p.pid] = max(before, n)
            if msg.get("again"):
                if n > before:
                    # die erste Meldung ist unterwegs verloren gegangen
                    self.step_stats["lostDone"] = self.step_stats.get("lostDone", 0) + 1
                    self.log(f"Schritt-Lockstep: Meldung 'Runde {n} fertig' von {p.name} kam erst beim "
                             "zweiten Mal an")
                return []
            if p.pid == HOST_PID and st.get("style") != "takt":
                self._step_measure(n, msg)
            return []
        if t == "step_check":
            return self._step_check(p, msg)
        return []

    def _step_measure(self, n, msg):
        """Spielzeit je Schritt aus den Meldungen des Gastgebers."""
        gt, steps = msg.get("gt"), msg.get("total")
        if not isinstance(gt, (int, float)) or not isinstance(steps, int):
            return
        hist = self.step["host_gt"]
        hist.append((steps, float(gt)))
        del hist[:-50]
        if len(hist) < STEP_MIN_MEASURE:
            return
        (s0, g0), (s1, g1) = hist[0], hist[-1]
        if s1 > s0 and g1 > g0:
            ms = (g1 - g0) * 1000.0 / (s1 - s0)
            if self.step_ms is None or abs(ms - self.step_ms) > 0.05 * self.step_ms:
                self.log(f"Schritt-Lockstep: ein Simulationsschritt = {ms:.0f} ms Spielzeit "
                         f"-> {max(1, int(round(STEP_INTERVAL * 1000.0 / ms)))} Schritte je Runde bei 1x")
            self.step_ms = ms

    def _step_check(self, p, msg):
        st = self.step
        n = msg.get("n")
        if not isinstance(n, int):
            return []
        entry = st["checks"].setdefault(n, {})
        entry[p.pid] = msg
        for old in [k for k in st["checks"] if k < n - st.get("check_keep", 10 * STEP_CHECK_EVERY)]:
            del st["checks"][old]
        parts = self._step_participants()
        if any(pid not in entry for pid in parts):
            return []
        del st["checks"][n]
        if any(bnd < n <= at for bnd, at in st["late"]):
            return []          # eine verspätete Aktion steckt nur beim Absender schon drin
        host = entry.get(HOST_PID)
        if host is None:
            return []
        self.step_stats["checks"] += 1
        out, bad, fixes = [], [], []
        takt = st.get("style") == "takt"
        mode = "Gleichtakt" if takt else "Schritt-Lockstep"
        where = f"Prüfung bei Spielzeit {n / 1000.0:.0f} s" if takt else f"Runde {n}"
        for pid in parts:
            if pid == HOST_PID:
                continue
            q = self.players[pid]
            hard, soft = compare_step(host, entry[pid])
            if soft and self.step_stats.get("softDiff") != soft:
                hf, of = host.get("fp") or {}, entry[pid].get("fp") or {}
                vals = "; ".join(f"{STEP_LABELS.get(k, k)} {of.get(k)} statt {hf.get(k)}"
                                 for k in sorted(STEP_SOFT_KEYS) if hf.get(k) != of.get(k))
                self.log(f"{mode}: bei {q.name} weicht ab ({where}, ohne Neuabgleich): {vals}")
            self.step_stats["softDiff"] = soft or None
            fix = self._money_fix(host, entry[pid], n)
            if fix:
                fixes.append((pid, fix))
            if not hard:
                st["mismatch"][pid] = 0
                out.append((pid, {"t": "sync_status", "ok": True, "turn": n, "exact": True}))
                continue
            st["mismatch"][pid] = st["mismatch"].get(pid, 0) + 1
            reason = ", ".join(hard)
            self.log(f"{mode}: {where} bei {q.name} anders als beim Gastgeber: {reason}")
            out.append((pid, {"t": "sync_status", "ok": False, "turn": n, "reason": reason}))
            slow_labels = {STEP_LABELS[k] for k in SLOW_KEYS}
            only_drift = all(h in slow_labels for h in hard)
            if only_drift and not self.drift_resync:
                # nur Simulation weicht ab: kein Neuladen (DRIFT_RESYNC)
                self.step_stats["drift"] = self.step_stats.get("drift", 0) + 1
                if st["mismatch"][pid] == 1:
                    self.log(f"{mode}: nur Simulation weicht ab ({reason}) – kein Neuabgleich, "
                             "Gebautes ist gleich")
                continue
            limit = MISMATCH_LIMIT_SLOW if only_drift else MISMATCH_LIMIT
            if st["mismatch"][pid] >= limit:
                bad.append((q, reason))
            elif limit > MISMATCH_LIMIT:
                self.log(f"{mode}: nur Simulation weicht ab – Neuabgleich erst, wenn es "
                         f"{limit - st['mismatch'][pid]} weitere Prüfung(en) so bleibt")
        all_same = all(m.get("ok") for _pid, m in out)
        out += fixes
        self.step_stats["lastCheck"] = {"turn": n, "ok": all_same}
        if all_same:
            self.step_stats["checksOk"] += 1
        if bad:
            self.desyncs += 1
            q, reason = bad[0]
            self.log(f"Desync bei {q.name}: {reason} – alle laden die Karte neu")
            out += [(pid, {"t": "sync_status", "ok": False, "desync": True, "reason": reason})
                    for pid, _r in [(x.pid, r) for x, r in bad]]
            out += self._info_all(f"Desync bei {q.name} ({reason}) – Karte wird neu verteilt.")
            out += self._step_sync(f"Desync bei {q.name}")
        return out

    def _money_fix(self, host, other, n):
        """Der Gastgeber gibt die Kasse vor: Unterschied an derselben Runde,
        abzüglich dessen, was beim Mitspieler schon gebucht, aber noch nicht
        angekommen ist."""
        def num(v):
            try:
                return float(v)
            except (TypeError, ValueError):
                return None
        hm = num((host.get("fp") or {}).get("money"))
        om = num((other.get("fp") or {}).get("money"))
        if hm is None or om is None:
            return None
        if (hm == 0) != (om == 0):
            # Im Spiel gesehen (0.5.16): eine Seite meldete einmal Kasse 0,
            # die andere 19,5 Mio. – ein Lesefehler, keine echte Abweichung;
            # eine Buchung über den ganzen Betrag würde die Kasse verdoppeln.
            self.step_stats["moneyUnread"] = self.step_stats.get("moneyUnread", 0) + 1
            return None
        delta = int(round(hm - om - (num(other.get("moneyPending")) or 0)))
        if delta == 0:
            return None
        self.step_stats["moneyFixes"] = self.step_stats.get("moneyFixes", 0) + 1
        return {"t": "money_fix", "e": self.step["epoch"], "n": n, "amount": delta}

    def step_state(self):
        st = self.step or {}
        takt = None
        if st.get("style") == "takt":
            takt = {"gt": {pid: g for pid, g in st["gt"].items()}, "grant": dict(st["grant"]),
                    "leader": st.get("leader"), "lead": self._takt_params()["lead"]}
        return {"on": self.step_mode, "phase": self.step_phase, "turn": st.get("turn"),
                "style": self.step_style, "takt": takt,
                "speed": self.step_speed, "steps": self._step_steps(), "msPerStep": self.step_ms,
                "waiting": st.get("waiting"), "interval": STEP_INTERVAL, "stats": dict(self.step_stats),
                "window": self.step_window,
                "det": {"random": self.det_random, "order": self.det_order, "towns": self.det_towns}}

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
        if self.step_mode:
            return refuse("im Schritt-Lockstep wird ohnehin laufend exakt verglichen")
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
