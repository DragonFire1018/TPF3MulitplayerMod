"""Lua-Tabellen lesen und schreiben (für die Dateien von app.saveUserdata).

Die TF3-Referenz sagt über app.saveUserdata nur: "Saves a custom table as lua
file". Wie die Datei um die Tabelle herum aussieht (z.B. "return {...}" oder
"data = {...}"), ist nicht dokumentiert. Deshalb:

  * Lesen: die erste Tabelle der Datei wird gesucht und geparst – egal, was
    davor oder danach steht.
  * Schreiben: die Bridge übernimmt die Umhüllung (Text vor und nach der
    Tabelle) unverändert aus einer Datei, die die Mod selbst mit
    app.saveUserdata geschrieben hat ("probe"). So entspricht jede
    Bridge-Datei genau dem Format, das app.loadUserdata erwartet.
"""

import re


class LuaParseError(ValueError):
    pass


_NUM = re.compile(r"0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?")
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v",
            "\\": "\\", '"': '"', "'": "'", "\n": "\n"}


class _Parser:
    def __init__(self, text):
        self.s = text
        self.i = 0

    def error(self, msg):
        raise LuaParseError(f"{msg} (Position {self.i})")

    def skip(self):
        s = self.s
        while self.i < len(s):
            c = s[self.i]
            if c in " \t\r\n":
                self.i += 1
            elif s.startswith("--", self.i):
                self.i += 2
                level = self._long_open()
                if level is not None:
                    self._long_body(level)
                else:
                    nl = s.find("\n", self.i)
                    self.i = len(s) if nl < 0 else nl + 1
            else:
                break

    def _long_open(self):
        """Prüft auf '[' '='* '[' an der aktuellen Stelle; liefert die Ebene."""
        m = re.compile(r"\[(=*)\[").match(self.s, self.i)
        if not m:
            return None
        self.i = m.end()
        return len(m.group(1))

    def _long_body(self, level):
        close = "]" + "=" * level + "]"
        end = self.s.find(close, self.i)
        if end < 0:
            self.error("lange Zeichenkette nicht beendet")
        body = self.s[self.i:end]
        self.i = end + len(close)
        if body.startswith("\r\n"):
            body = body[2:]
        elif body.startswith("\n"):
            body = body[1:]
        return body

    def value(self):
        self.skip()
        if self.i >= len(self.s):
            self.error("unerwartetes Ende")
        c = self.s[self.i]
        if c == "{":
            return self.table()
        if c in "\"'":
            return self.string()
        if c == "[":
            level = self._long_open()
            if level is None:
                self.error("unerwartetes '['")
            return self._long_body(level)
        if c == "-" or c == "." or c.isdigit():
            return self.number()
        m = _NAME.match(self.s, self.i)
        if m:
            word = m.group(0)
            self.i = m.end()
            if word == "true":
                return True
            if word == "false":
                return False
            if word == "nil":
                return None
            if word in ("math",) and self.s.startswith(".huge", self.i):
                self.i += 5
                return float("inf")
            self.error(f"unbekannter Bezeichner {word}")
        self.error(f"unerwartetes Zeichen {c!r}")

    def number(self):
        neg = False
        if self.s[self.i] == "-":
            neg = True
            self.i += 1
            self.skip()
        if self.s.startswith("math.huge", self.i):
            self.i += 9
            return float("-inf") if neg else float("inf")
        m = _NUM.match(self.s, self.i)
        if not m:
            self.error("Zahl erwartet")
        self.i = m.end()
        t = m.group(0)
        if t[:2] in ("0x", "0X"):
            v = int(t, 16)
        elif any(ch in t for ch in ".eE"):
            v = float(t)
            if v.is_integer() and abs(v) < 2 ** 53 and "e" not in t.lower():
                v = int(v)
        else:
            v = int(t)
        return -v if neg else v

    def string(self):
        q = self.s[self.i]
        self.i += 1
        out = bytearray()
        s = self.s
        while True:
            if self.i >= len(s):
                self.error("Zeichenkette nicht beendet")
            c = s[self.i]
            if c == q:
                self.i += 1
                break
            if c == "\n":
                self.error("Zeilenumbruch in Zeichenkette")
            if c != "\\":
                out += c.encode("utf-8")
                self.i += 1
                continue
            self.i += 1
            e = s[self.i]
            if e in _ESCAPES:
                out += _ESCAPES[e].encode("utf-8")
                self.i += 1
                if e == "\n" and s.startswith("\r", self.i):
                    self.i += 1
            elif e == "\r":
                out += b"\n"
                self.i += 1
                if s.startswith("\n", self.i):
                    self.i += 1
            elif e.isdigit():
                m = re.compile(r"\d{1,3}").match(s, self.i)
                out.append(int(m.group(0)) & 0xFF)
                self.i = m.end()
            elif e == "x":
                out.append(int(s[self.i + 1:self.i + 3], 16))
                self.i += 3
            elif e == "z":
                self.i += 1
                while self.i < len(s) and s[self.i] in " \t\r\n":
                    self.i += 1
            elif e == "u":
                m = re.compile(r"u\{([0-9a-fA-F]+)\}").match(s, self.i)
                if not m:
                    self.error("ungültiges \\u")
                out += chr(int(m.group(1), 16)).encode("utf-8")
                self.i = m.end()
            else:
                self.error(f"unbekannte Escape-Sequenz \\{e}")
        return out.decode("utf-8", errors="replace")

    def table(self):
        self.i += 1  # "{"
        arr, d = [], {}
        while True:
            self.skip()
            if self.i >= len(self.s):
                self.error("Tabelle nicht beendet")
            c = self.s[self.i]
            if c == "}":
                self.i += 1
                break
            if c == "[" and self._long_open_peek() is None:
                self.i += 1
                key = self.value()
                self.skip()
                if not self.s.startswith("]", self.i):
                    self.error("']' erwartet")
                self.i += 1
                self._expect("=")
                d[key] = self.value()
            else:
                m = _NAME.match(self.s, self.i)
                j = m.end() if m else None
                if m and m.group(0) not in ("true", "false", "nil") and self._next_is_assign(j):
                    self.i = j
                    self._expect("=")
                    d[m.group(0)] = self.value()
                else:
                    arr.append(self.value())
            self.skip()
            if self.i < len(self.s) and self.s[self.i] in ",;":
                self.i += 1
        if d:
            for n, v in enumerate(arr, 1):
                d[n] = v
            if all(isinstance(k, int) for k in d) and sorted(d) == list(range(1, len(d) + 1)):
                return [d[k] for k in range(1, len(d) + 1)]
            return d
        return arr

    def _long_open_peek(self):
        save = self.i
        level = self._long_open()
        self.i = save
        return level

    def _next_is_assign(self, j):
        k = j
        while k < len(self.s) and self.s[k] in " \t\r\n":
            k += 1
        return k < len(self.s) and self.s[k] == "=" and not self.s.startswith("==", k)

    def _expect(self, ch):
        self.skip()
        if not self.s.startswith(ch, self.i):
            self.error(f"'{ch}' erwartet")
        self.i += len(ch)


def find_table(text):
    """Position (Anfang, Ende) der ersten Tabelle auf oberster Ebene."""
    p = _Parser(text)
    while p.i < len(text):
        p.skip()
        if p.i >= len(text):
            break
        c = text[p.i]
        if c == "{":
            start = p.i
            p.table()
            return start, p.i
        if c in "\"'":
            p.string()
        elif c == "[" and p._long_open_peek() is not None:
            p._long_body(p._long_open())
        else:
            p.i += 1
    raise LuaParseError("keine Tabelle gefunden")


def parse(text):
    """Erste Tabelle der Datei als dict/list."""
    start, _ = find_table(text)
    p = _Parser(text)
    p.i = start
    return p.table()


def wrapper(text):
    """Text vor und nach der ersten Tabelle (die Umhüllung von saveUserdata)."""
    start, end = find_table(text)
    return text[:start], text[end:]


def _quote(s):
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 32 or o == 127:
            out.append("\\%03d" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def dumps(v):
    """Python-Wert als Lua-Ausdruck."""
    if v is None:
        return "nil"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        if v != v:
            return "0"
        if v in (float("inf"), float("-inf")):
            return "math.huge" if v > 0 else "-math.huge"
        return repr(v)
    if isinstance(v, str):
        return _quote(v)
    if isinstance(v, (list, tuple)):
        return "{ " + ", ".join(dumps(x) for x in v) + " }"
    if isinstance(v, dict):
        parts = []
        for k, x in v.items():
            if isinstance(k, str) and _NAME.fullmatch(k):
                parts.append(f"{k} = {dumps(x)}")
            else:
                parts.append(f"[{dumps(k)}] = {dumps(x)}")
        return "{ " + ", ".join(parts) + " }"
    raise TypeError(f"nicht darstellbar: {type(v)}")
