"""Austausch mit der Mod über den Userdata-Ordner (Gegenstück zu lanmp/exchange.lua).

Die Mod schreibt und liest mit app.saveUserdata / app.loadUserdata /
app.removeUserdata im Unterordner "lanmp" des TF3-Userdata-Ordners:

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

from . import luatable

OUT_RE = re.compile(r"^out_([a-z0-9]+)_(\d+)(\.[^.]+)?$")
BAD_FILE_AGE = 5.0   # s: so lange darf eine Mod-Datei unlesbar (halb geschrieben) sein


class Exchange:
    def __init__(self, directory: str):
        self.dir = directory
        os.makedirs(self.dir, exist_ok=True)
        self.epoch = uuid.uuid4().hex[:12]
        self.in_seq = 0
        self.status = {}
        self.pending = []          # Nachrichten, solange die Vorlage fehlt
        self.prefix = None
        self.suffix = None
        self.ext = ".lua"
        self.probe = None          # Inhalt der probe-Datei (json-Feld)
        self.errors = 0
        self.inst_order = {}       # Instanz -> erste Sichtung (Reihenfolge)
        self._cleanup()

    # Dateien -------------------------------------------------------------------

    def _cleanup(self):
        for name in os.listdir(self.dir):
            base = name.split(".", 1)[0]
            if base == "status" or base.startswith("in_") or base.startswith("out_") or name.endswith(".tmp"):
                try:
                    os.remove(os.path.join(self.dir, name))
                except OSError:
                    pass

    def _read(self, path):
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()

    def _find(self, base):
        for name in os.listdir(self.dir):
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
        final = os.path.join(self.dir, base + self.ext)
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

    # Bridge -> Mod -------------------------------------------------------------

    def write_status(self, **fields):
        self.status.update(fields)
        self.status["epoch"] = self.epoch
        self.status["ts"] = int(time.time())
        self.status["inSeq"] = self.in_seq
        if not self.ready():
            return False
        self._flush_pending()
        return self._write("status", {"epoch": self.epoch, "json": json.dumps(self.status, ensure_ascii=False)})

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
        files = {}
        for name in os.listdir(self.dir):
            if name.endswith(".tmp"):
                continue
            m = OUT_RE.match(name)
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
