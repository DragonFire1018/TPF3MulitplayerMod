"""Nachrichtenformat im LAN: eine JSON-Nachricht pro Zeile (UTF-8)."""

import json

MAX_LINE = 32 * 1024 * 1024


def encode(msg: dict) -> bytes:
    return (json.dumps(msg, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")


def decode(line: bytes):
    line = line.strip()
    if not line:
        return None
    msg = json.loads(line.decode("utf-8"))
    if not isinstance(msg, dict) or "t" not in msg:
        raise ValueError("Nachricht ohne Typ")
    return msg
