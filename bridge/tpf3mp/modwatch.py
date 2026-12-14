"""Rückmeldung im Konsolenfenster: Ist das Spiel (die Mod) mit dieser Bridge verbunden?

* Beim Start: "Warte auf das Spiel …".
* Sobald die Mod sich meldet: "Spiel verbunden …" (beim Gastgeber schreibt das
  HostCore als "Mod von <Name> verbunden", dann hier nicht noch einmal).
* Schweigt sie MOD_TIMEOUT Sekunden: "Spiel antwortet nicht mehr" (ebenso).
* Kommt nach FIRST_WARN Sekunden keine Verbindung zustande (bzw. nach einer
  Unterbrechung nicht wieder), folgt ein Hinweis, woran es liegen kann –
  danach alle REPEAT Sekunden erneut, bis die Mod sich meldet.

Woran es liegt, liest ModWatch an der probe-Datei der Mod ab: Gibt es keine,
läuft die Mod nicht (oder kann nirgends schreiben); ist sie frisch, läuft die
Mod, liest aber die Dateien der Bridge nicht; ist sie alt, ist keine Partie
mit der Mod geladen.

Beim Mitspieler sendet die Mod erst, wenn seine Bridge einem Spiel
beigetreten ist (vorher gibt es keine Spieler-ID). Bis dahin zählt die
frische probe als Lebenszeichen: "Spiel gefunden".
"""

import os
import time

from . import __version__, paths
from .core import MOD_TIMEOUT

FIRST_WARN = 30.0    # s ohne Verbindung bis zum ersten Hinweis
REPEAT = 120.0       # s zwischen weiteren Hinweisen
PROBE_FRESH = 45.0   # s: so alt darf die probe sein (die Mod erneuert sie alle 30 s)


def _ago(seconds):
    seconds = max(0, int(seconds))
    if seconds < 90:
        return f"{seconds} s"
    if seconds < 90 * 60:
        return f"{round(seconds / 60)} min"
    return f"{seconds / 3600:.1f} h"


class ModWatch:
    def __init__(self, exchange, out, clock=time.time, announce=True, can_talk=None):
        """announce=False: Verbinden/Trennen meldet schon jemand anderes
        (HostCore beim Gastgeber); hier kommen dann nur die Hinweise.
        can_talk(): darf die Mod schon senden? (Mitspieler: erst nach dem
        Beitritt; bis dahin genügt eine frische probe.)"""
        self.ex = exchange
        self.out = out
        self.clock = clock
        self.announce = announce
        self.start = clock()
        self.last_msg = None
        self.lost = False
        self.lost_at = None
        self.version = None
        self.can_talk = can_talk or (lambda: True)
        self.found = False           # "Spiel gefunden" (nur probe) schon gemeldet
        self.next_warn = self.start + FIRST_WARN
        self.warnings = 0
        self._probe_cache = (None, None)
        out("Warte auf das Spiel – Partie mit aktivierter Mod „LAN Multiplayer“ laden "
            "(im Hauptmenü läuft sie nicht). Sobald es verbunden ist, steht es hier.")

    @property
    def connected(self):
        return self.last_msg is not None and not self.lost

    def seen(self, msgs):
        """Nachrichten der Mod sind angekommen (Liste aus Exchange.receive)."""
        if not msgs:
            return
        now = self.clock()
        first, back = self.last_msg is None, self.lost
        self.last_msg = now
        self.lost = False
        self.next_warn = None
        for m in msgs:
            if isinstance(m, dict) and m.get("t") == "hello" and m.get("modVersion"):
                self.version = str(m["modVersion"])
        if not (first or back) or not self.announce:
            return
        version = self.version or (self.ex.probe or {}).get("modVersion")
        where = self.ex.dir + (f" (Dateien {self.ex.fprefix}…)" if self.ex.fprefix else "")
        self.out(f"Spiel {'wieder ' if back else ''}verbunden"
                 + (f" (Mod {version})" if version else "")
                 + f" – Spiel und Bridge sprechen miteinander. Austauschordner: {where}")
        if version and version != __version__:
            self.out(f"Achtung: Mod {version} und Bridge {__version__} haben verschiedene Versionen – "
                     "bitte beide aus demselben Release nehmen")

    def check(self):
        """Regelmäßig aufrufen: meldet Trennung und fehlende Verbindung."""
        now = self.clock()
        if not self.connected and not self.can_talk():
            newest = self.newest_probe(now)
            if newest and now - newest[0] <= PROBE_FRESH:
                if not self.found:
                    self.found = True
                    self.out(f"Spiel gefunden – die Mod läuft (Lebenszeichen in {newest[1]}). "
                             "Sie meldet sich, sobald diese Bridge einem Spiel beigetreten ist.")
                self.next_warn = now + FIRST_WARN
                return
            self.found = False
        if self.connected and now - self.last_msg > MOD_TIMEOUT:
            self.lost = True
            self.lost_at = now
            self.next_warn = now + REPEAT
            if self.announce:
                self.out("Spiel antwortet nicht mehr (beendet, im Hauptmenü oder hängt?)")
        if self.next_warn is not None and now >= self.next_warn:
            self.warnings += 1
            self.next_warn = now + REPEAT
            if self.lost:
                head = f"Weiterhin keine Verbindung zum Spiel (seit {_ago(now - self.last_msg)})."
            else:
                head = (f"{'Noch' if self.warnings == 1 else 'Weiterhin'} keine Verbindung zum Spiel "
                        f"(seit {_ago(now - self.start)}).")
            self.out(head + " " + self.diagnose(now))

    def diagnose(self, now=None):
        """Hinweis, woran es liegen kann (aus der probe-Datei der Mod)."""
        now = time.time() if now is None else now
        newest = self.newest_probe(now, cached=False)
        if newest is None:
            dirs = ", ".join(d + (f" ({p}…)" if p else "") for d, p in self.ex.slots)
            return ("Von der Mod ist noch keine Datei angekommen (geschaut in: " + dirs + "). "
                    "Ist eine Partie mit aktivierter Mod geladen? Steht in der Spielleiste "
                    "„kein Austauschordner beschreibbar“, bitte die Zeile [LAN-MP] aus dem Spiel-Log melden. "
                    "Sonst prüfen, ob die Tafel „LAN Multiplayer“ denselben Userdata-Ordner nennt wie diese Bridge.")
        t, where = newest
        age = now - t
        if age <= PROBE_FRESH:
            return (f"Die Mod läuft (Lebenszeichen {where} vor {_ago(age)}), meldet sich aber nicht. "
                    "Spielleiste und Spiel-Log (Zeilen mit [LAN-MP]) prüfen – liest die Mod die Dateien der Bridge?")
        return (f"Letztes Lebenszeichen der Mod vor {_ago(age)} ({where}). "
                "Partie mit aktivierter Mod laden; läuft sie schon, das Spiel-Log nach [LAN-MP] durchsuchen.")

    def newest_probe(self, now=None, cached=True):
        """(Zeitpunkt, Pfad) der frischesten probe-Datei der Mod oder None
        (höchstens einmal pro Sekunde neu gesucht)."""
        now = self.clock() if now is None else now
        at, value = self._probe_cache
        if cached and at is not None and 0 <= now - at < 1.0:
            return value
        value = None
        for d, prefix in self.ex.slots:
            t = paths.probe_mtime(d, prefix)
            if t is not None and (value is None or t > value[0]):
                value = (t, os.path.join(d, prefix + "probe"))
        self._probe_cache = (now, value)
        return value
