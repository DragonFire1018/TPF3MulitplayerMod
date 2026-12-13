"""Datei-Austausch mit der Mod (Gegenstück zu lanmp/exchange.lua).

    status.json             Bridge -> Mod: Rolle, Spieler, Epoche, Zeitstempel
    inbox_<epoche>.jsonl    Bridge -> Mod (nur anhängen)
    outbox_<epoche>.jsonl   Mod -> Bridge (nur anhängen)
"""

import json
import os
import time
import uuid


class Exchange:
    def __init__(self, directory: str):
        self.dir = directory
        os.makedirs(self.dir, exist_ok=True)
        self.epoch = uuid.uuid4().hex[:12]
        self.out_offset = 0
        self.partial = b""
        self.status = {}
        self._cleanup()
        # Dateien der neuen Epoche anlegen
        open(self._path("inbox"), "ab").close()

    def _path(self, kind: str) -> str:
        return os.path.join(self.dir, f"{kind}_{self.epoch}.jsonl")

    def _cleanup(self):
        for name in os.listdir(self.dir):
            if (name.startswith("inbox_") or name.startswith("outbox_")) and name.endswith(".jsonl"):
                try:
                    os.remove(os.path.join(self.dir, name))
                except OSError:
                    pass

    def write_status(self, **fields):
        self.status.update(fields)
        self.status["epoch"] = self.epoch
        self.status["ts"] = int(time.time())
        tmp = os.path.join(self.dir, "status.json.tmp")
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.status, f, ensure_ascii=False)
        # Unter Windows schlägt das Ersetzen fehl, solange die Mod die Datei
        # gerade liest – dann kurz warten bzw. beim nächsten Mal erneut.
        for _ in range(5):
            try:
                os.replace(tmp, os.path.join(self.dir, "status.json"))
                return
            except PermissionError:
                time.sleep(0.02)

    def clear_status(self):
        try:
            os.remove(os.path.join(self.dir, "status.json"))
        except OSError:
            pass

    def deliver(self, msgs):
        """Nachrichten an die Mod (in die Inbox) schreiben."""
        if not msgs:
            return
        data = "".join(json.dumps(m, separators=(",", ":"), ensure_ascii=False) + "\n" for m in msgs)
        with open(self._path("inbox"), "ab") as f:
            f.write(data.encode("utf-8"))

    def receive(self):
        """Neue, vollständige Zeilen aus der Outbox der Mod lesen."""
        path = self._path("outbox")
        try:
            with open(path, "rb") as f:
                f.seek(self.out_offset)
                chunk = f.read()
        except FileNotFoundError:
            return []
        if not chunk:
            return []
        self.out_offset += len(chunk)
        data = self.partial + chunk
        lines = data.split(b"\n")
        self.partial = lines.pop()
        msgs = []
        for line in lines:
            if not line.strip():
                continue
            try:
                m = json.loads(line.decode("utf-8"))
                if isinstance(m, dict):
                    msgs.append(m)
            except ValueError:
                pass
        return msgs
