"""Austausch mit der Mod über den Userdata-Ordner (Gegenstück zu lanmp/exchange.lua).

Die Mod schreibt und liest mit app.saveUserdata / app.loadUserdata /
app.removeUserdata in einem Unterordner des TF3-Userdata-Ordners – dem ersten
aus paths.EXCHANGE_SLOTS, den das Spiel annimmt (lanmp, mods/lan_multiplayer_1/
lanmp oder mod_presets mit Präfix "lanmp_" vor jedem Dateinamen). Die Bridge
schaut in alle und folgt dem Ordner mit der frischesten probe-Datei:

    probe.<ext>               Mod -> Bridge: Kennung; Vorlage für das Dateiformat
    status.<ext>              Bridge -> Mod: Rolle, Spieler, Epoche, Zeitstempel, inSeq
    in_<epoche>_<n>.<ext>     Bridge -> Mod (die Mod löscht gelesene Dateien)
    out_<instanz>_<n>.<ext>   Mod -> Bridge (die Bridge löscht gelesene Dateien)

Jede Datei enthält eine Lua-Tabelle; ihr Feld "json" trägt die Nachrichten.
Dateiendung und Umhüllung der Tabelle übernimmt die Bridge aus "probe", die
die Mod selbst geschrieben hat (siehe luatable.py).
"""

import json
import os
import re
import time
import uuid
import zlib

from . import luatable, paths

OUT_RE = re.compile(r"^out_([a-z0-9]+)_(\d+)(\.[^.]+)?$")
BAD_FILE_AGE = 5.0   # s: so lange darf eine Mod-Datei unlesbar (halb geschrieben) sein
FOLLOW_INTERVAL = 1.0  # s: so oft wird geprüft, in welchen Ordner die Mod schreibt
STATUS_CAP = 4096      # Zeichen: feste Länge des JSON-Teils der Statusdatei (wächst bei Bedarf)


class Exchange:
    def __init__(self, directory: str, slots=None):
        """directory: eigener Austauschordner (<Userdata>/lanmp, wird angelegt).
        slots: alle möglichen Ordner [(Ordner, Präfix)]; Standard: heißt
        directory "lanmp", die aus paths.EXCHANGE_SLOTS, sonst nur directory."""
        os.makedirs(directory, exist_ok=True)
        self.base = os.path.dirname(os.path.normpath(directory))   # Userdata-Ordner
        if slots is None:
            if os.path.basename(os.path.normpath(directory)) == paths.EXCHANGE_SUBDIR:
                slots = paths.exchange_slots(self.base)
                slots[0] = (directory, "")
            else:
                slots = [(directory, "")]
        self.slots = list(slots)
        self.dir, self.fprefix = self.slots[0]
        self.on_switch = None      # Rückruf(ordner, präfix), wenn die Bridge der Mod folgt
        self._last_follow = None
        best = self._freshest_slot()
        if best:
            self.dir, self.fprefix = best
        self.epoch = uuid.uuid4().hex[:12]
        self.in_seq = 0
        self.status = {}
        self.pending = []          # Nachrichten, solange die Vorlage fehlt
        self.prefix = None
        self.suffix = None
        self.ext = ".lua"
        self.probe = None          # Inhalt der probe-Datei (json-Feld)
        self.errors = 0
        self.status_cap = STATUS_CAP
        self.inst_order = {}       # Instanz -> erste Sichtung (Reihenfolge)
        self._cleanup()

    # Ordner der Mod ----------------------------------------------------------------

    def _freshest_slot(self):
        best, best_t = None, None
        for d, prefix in self.slots:
            t = paths.probe_mtime(d, prefix)
            if t is not None and (best_t is None or t > best_t):
                best, best_t = (d, prefix), t
        return best

    def follow(self, force=False):
        """Schreibt die Mod (frischere probe) in einen anderen Ordner, dorthin
        wechseln. Gibt True zurück, wenn gewechselt wurde."""
        now = time.monotonic()
        if not force and self._last_follow is not None and now - self._last_follow < FOLLOW_INTERVAL:
            return False
        self._last_follow = now
        best = self._freshest_slot()
        if not best or best == (self.dir, self.fprefix):
            return False
        if paths.probe_mtime(self.dir, self.fprefix) is not None and \
                paths.probe_mtime(*best) <= paths.probe_mtime(self.dir, self.fprefix):
            return False
        self.clear_status()
        self.dir, self.fprefix = best
        # neuer Ordner: neue Epoche, Vorlage aus der dortigen probe
        self.epoch = uuid.uuid4().hex[:12]
        self.in_seq = 0
        self.prefix = self.suffix = None
        self.probe = None
        self._cleanup(keep_out=True)     # out_-Dateien sind frische Nachrichten der Mod
        if self.on_switch:
            self.on_switch(self.dir, self.fprefix)
        if self.status:
            self.write_status()
        return True

    # Dateien -------------------------------------------------------------------

    def _own(self, name):
        """Dateiname ohne Präfix, oder None, wenn die Datei nicht zum Austausch gehört."""
        if not name.startswith(self.fprefix):
            return None
        return name[len(self.fprefix):]

    def _cleanup(self, keep_out=False):
        try:
            names = os.listdir(self.dir)
        except OSError:
            return
        for name in names:
            own = self._own(name)
            if own is None:
                continue
            base = own.split(".", 1)[0]
            if base == "status" or base.startswith("in_") or own.endswith(".tmp") or \
                    (base.startswith("out_") and not keep_out):
                try:
                    os.remove(os.path.join(self.dir, name))
                except OSError:
                    pass

    def _read(self, path):
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()

    def _find(self, base):
        base = self.fprefix + base
        try:
            names = os.listdir(self.dir)
        except OSError:
            return None
        for name in names:
            if name == base or (name.startswith(base + ".") and not name.endswith(".tmp")):
                return os.path.join(self.dir, name)
        return None

    def load_template(self):
        """Umhüllung und Endung aus der probe-Datei der Mod übernehmen."""
        path = self._find("probe")
        if not path:
            return False
        try:
            text = self._read(path)
            prefix, suffix = luatable.wrapper(text)
            table = luatable.parse(text)
        except (OSError, luatable.LuaParseError):
            return False
        self.prefix, self.suffix = prefix, suffix
        self.ext = os.path.splitext(path)[1] or ""
        if isinstance(table, dict) and isinstance(table.get("json"), str):
            try:
                self.probe = json.loads(table["json"])
            except ValueError:
                pass
        return True

    def ready(self):
        return self.prefix is not None or self.load_template()

    def _write(self, base, table):
        text = self.prefix + luatable.dumps(table) + self.suffix
        return self._write_raw(os.path.join(self.dir, self.fprefix + base + self.ext), text)

    def _write_raw(self, final, text):
        tmp = final + ".tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        # Unter Windows schlägt das Ersetzen fehl, solange das Spiel die Datei
        # gerade liest – dann kurz warten bzw. beim nächsten Mal erneut.
        for _ in range(10):
            try:
                os.replace(tmp, final)
                return True
            except PermissionError:
                time.sleep(0.02)
        return False

    def _write_status_file(self, payload):
        """Statusdatei schreiben, ohne sie zu ersetzen (0.5.30).

        Das Spiel liest den Status im Gleichtakt bis zu 50-mal je Sekunde, die
        Bridge schrieb ihn mehrmals je Sekunde neu (tmp + os.replace). Unter
        Windows ist die Datei während des Ersetzens gesperrt: Das Spiel meldete
        dann „cannot open …lanmp_status.lua: Permission denied“ – im Log
        hundertfach und als rotes Fenster. Deshalb hat die Datei jetzt eine
        feste Länge und wird an Ort und Stelle überschrieben (gemeinsamer
        Zugriff, keine Sperre). Liest das Spiel genau während des Schreibens,
        bleibt der Text gültiges Lua (der JSON-Teil steht in einer langen
        Klammer fester Länge); die Prüfsumme ck verrät der Mod den Mischstand,
        sie behält dann den letzten Status."""
        payload = payload.replace("]==]", "]= =]")
        cap = self.status_cap
        while len(payload) > cap:
            cap *= 2
        self.status_cap = cap
        body = payload + " " * (cap - len(payload))
        ck = zlib.adler32(body.encode("ascii"))
        text = self.prefix + "{ck=%010d,json=[==[%s]==]}" % (ck, body) + self.suffix
        data = text.encode("utf-8")
        final = os.path.join(self.dir, self.fprefix + "status" + self.ext)
        try:
            if os.path.getsize(final) == len(data):
                with open(final, "r+b", buffering=0) as f:
                    f.write(data)
                return True
        except OSError:
            pass
        # erste Datei oder neue Länge: einmal auf dem alten Weg
        return self._write_raw(final, text)

    # Bridge -> Mod -------------------------------------------------------------

    def write_status(self, **fields):
        self.status.update(fields)
        self.status["epoch"] = self.epoch
        self.status["ts"] = int(time.time())
        self.status["inSeq"] = self.in_seq
        if not self.ready():
            return False
        self._flush_pending()
        return self._write_status_file(json.dumps(self.status, ensure_ascii=True, separators=(",", ":")))

    def clear_status(self):
        path = self._find("status")
        if path:
            try:
                os.remove(path)
            except OSError:
                pass

    def deliver(self, msgs):
        """Nachrichten an die Mod vormerken. Geschrieben wird gebündelt beim
        nächsten receive() (eine in_-Datei, danach der Status mit inSeq)."""
        if msgs:
            self.pending.extend(msgs)

    def _flush_pending(self):
        if not self.pending:
            return
        seq = self.in_seq + 1
        data = json.dumps(self.pending, separators=(",", ":"), ensure_ascii=False)
        if self._write(f"in_{self.epoch}_{seq}", {"n": seq, "json": data}):
            self.in_seq = seq
            self.status["inSeq"] = seq
            self.pending = []

    # Mod -> Bridge -------------------------------------------------------------

    def receive(self):
        """Neue out_-Dateien der Mod lesen (in Schreibreihenfolge) und löschen."""
        self.follow()
        files = {}
        try:
            names = os.listdir(self.dir)
        except OSError:
            names = []
        for name in names:
            own = self._own(name)
            if own is None or own.endswith(".tmp"):
                continue
            m = OUT_RE.match(own)
            if m:
                inst, seq = m.group(1), int(m.group(2))
                files.setdefault(inst, []).append((seq, name))
                self.inst_order.setdefault(inst, len(self.inst_order))
        msgs = []
        now = time.time()
        for inst in sorted(files, key=lambda k: self.inst_order[k]):
            for seq, name in sorted(files[inst]):
                path = os.path.join(self.dir, name)
                try:
                    table = luatable.parse(self._read(path))
                    batch = json.loads(table["json"])
                except (OSError, KeyError, TypeError, ValueError, luatable.LuaParseError):
                    try:
                        age = now - os.path.getmtime(path)
                    except OSError:
                        age = 0
                    if age < BAD_FILE_AGE:
                        break          # vermutlich noch nicht fertig geschrieben
                    self.errors += 1
                    batch = []
                for m in batch if isinstance(batch, list) else []:
                    if isinstance(m, dict):
                        msgs.append(m)
                try:
                    os.remove(path)
                except OSError:
                    pass
        if self.pending and self.ready():
            self._flush_pending()
            self.write_status()
        return msgs
