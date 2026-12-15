#!/usr/bin/env python3
"""tf3_seedcheck – liest TransportFever3.exe (nur lesen, ändert nichts).

Wozu: Lua 5.2 würfelt beim Start jedes Spiels einen Startwert für die
Text-Streuwerte ("makeseed": Uhrzeit + Speicheradressen). Dadurch laufen
Tabellen mit Text-Schlüsseln auf jedem PC in anderer Reihenfolge durch, und die
Skripte des Spiels (Städte, Industrien) entscheiden verschieden. Die Forschung
von MPFever (github.com/dkdknight/MPFever, docs/RESEARCH.md) hat das als
Hauptursache für auseinanderlaufende Spiele gefunden.

Ein späterer, eigener Patch soll nur diese eine Funktion auf einen festen Wert
setzen. Dafür muss man wissen, wo sie in DEINER Spielversion liegt und welche
Bytes dort stehen. Dieses Werkzeug sucht das heraus und schreibt einen Bericht:

    python tf3_seedcheck.py "C:\\...\\Transport Fever 3\\TransportFever3.exe"

Ohne Pfad sucht es das Spiel selbst (Steam). Den Bericht
(tf3_seedcheck_bericht.txt) bitte an den Entwickler der Mod schicken.

Vorgehen (eigene Umsetzung):
  1. PE-Kopf lesen: Link-Zeitstempel, Abschnitte, Importe, .pdata.
  2. Den Import-Platz von _time64 (C-Laufzeit) suchen.
  3. Alle Aufrufe "call [rip+x]" darauf finden; die Funktion drum herum über
     .pdata bestimmen.
  4. Funktionen bewerten, die nach dem Lua-Streuwert aussehen
     (xor mit 32 = Länge des Puffers, Verschiebungen um 5 und 2).
  5. Zusätzlich die Bytes an der Stelle zeigen, die MPFever für seine
     Spielversion nennt (RVA 0x2fc8fe0).

Keine Abhängigkeiten außer Python 3.8+.
"""
import hashlib
import os
import re
import struct
import sys

KNOWN_RVA = 0x2FC8FE0          # makeseed laut MPFever (deren Spielversion)
TIME_FUNCS = ("_time64", "_time32", "time")
IMAGE_SCN_MEM_EXECUTE = 0x20000000


class PEError(Exception):
    pass


class Section:
    def __init__(self, name, va, vsize, raw, rawsize, flags):
        self.name, self.va, self.vsize, self.raw, self.rawsize, self.flags = name, va, vsize, raw, rawsize, flags

    @property
    def executable(self):
        return bool(self.flags & IMAGE_SCN_MEM_EXECUTE)

    def contains(self, rva):
        return self.va <= rva < self.va + max(self.vsize, self.rawsize)


class PE:
    def __init__(self, data):
        self.data = data
        if data[:2] != b"MZ":
            raise PEError("keine EXE-Datei (MZ fehlt)")
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if data[pe:pe + 4] != b"PE\0\0":
            raise PEError("kein PE-Kopf")
        self.machine, nsec, self.stamp, _, _, optsize, self.characteristics = struct.unpack_from("<HHIIIHH", data, pe + 4)
        opt = pe + 24
        self.magic = struct.unpack_from("<H", data, opt)[0]
        if self.magic != 0x20B:
            raise PEError("keine 64-Bit-EXE (PE32+ erwartet)")
        self.entry = struct.unpack_from("<I", data, opt + 16)[0]
        self.image_base = struct.unpack_from("<Q", data, opt + 24)[0]
        ndirs = struct.unpack_from("<I", data, opt + 108)[0]
        self.dirs = [struct.unpack_from("<II", data, opt + 112 + 8 * i) for i in range(min(ndirs, 16))]
        self.sections = []
        sec = opt + optsize
        for i in range(nsec):
            name, vsize, va, rawsize, raw = struct.unpack_from("<8sIIII", data, sec + 40 * i)
            flags = struct.unpack_from("<I", data, sec + 40 * i + 36)[0]
            self.sections.append(Section(name.rstrip(b"\0").decode("latin-1"), va, vsize, raw, rawsize, flags))

    def section_of(self, rva):
        for s in self.sections:
            if s.contains(rva):
                return s
        return None

    def off(self, rva):
        s = self.section_of(rva)
        if not s or rva - s.va >= s.rawsize:
            return None
        return s.raw + rva - s.va

    def read(self, rva, n):
        o = self.off(rva)
        return None if o is None else self.data[o:o + n]

    def cstr(self, rva, limit=256):
        o = self.off(rva)
        if o is None:
            return None
        end = self.data.find(b"\0", o, o + limit)
        return self.data[o:end if end >= 0 else o + limit].decode("latin-1")

    def imports(self):
        """{dll (klein): {funktion: RVA des IAT-Platzes}}"""
        res = {}
        if len(self.dirs) < 2 or not self.dirs[1][0]:
            return res
        rva = self.dirs[1][0]
        while True:
            d = self.read(rva, 20)
            if not d or len(d) < 20:
                break
            oft, _, _, name, ft = struct.unpack("<IIIII", d)
            if not (oft or name or ft):
                break
            dll = (self.cstr(name) or "?").lower()
            funcs = res.setdefault(dll, {})
            look = oft or ft
            i = 0
            while True:
                t = self.read(look + 8 * i, 8)
                if not t or len(t) < 8:
                    break
                v = struct.unpack("<Q", t)[0]
                if v == 0:
                    break
                if not v & (1 << 63):
                    fn = self.cstr((v & 0x7FFFFFFF) + 2)
                    if fn:
                        funcs[fn] = ft + 8 * i
                i += 1
            rva += 20
        return res

    def functions(self):
        """Sortierte (Anfang, Ende) aus .pdata (x64-Ausnahmetabelle)."""
        if len(self.dirs) < 4 or not self.dirs[3][0]:
            return []
        rva, size = self.dirs[3]
        raw = self.read(rva, size) or b""
        res = [struct.unpack_from("<II", raw, i) for i in range(0, len(raw) - 11, 12)]
        return sorted(f for f in res if f[0] and f[1] > f[0])


def find_function(funcs, rva):
    lo, hi = 0, len(funcs) - 1
    while lo <= hi:
        mid = (lo + hi) // 2
        b, e = funcs[mid]
        if rva < b:
            hi = mid - 1
        elif rva >= e:
            lo = mid + 1
        else:
            return funcs[mid]
    return None


def calls_to(pe, slots):
    """[(RVA des Aufrufs, Ziel-Slot)] für call/jmp [rip+x] auf die gegebenen IAT-Plätze."""
    want = set(slots)
    res = []
    pat = re.compile(rb"\xff[\x15\x25]", re.DOTALL)
    for s in pe.sections:
        if not s.executable:
            continue
        body = pe.data[s.raw:s.raw + s.rawsize]
        for m in pat.finditer(body):
            j = m.start()
            if j + 6 > len(body):
                continue
            rel = struct.unpack_from("<i", body, j + 2)[0]
            target = s.va + j + 6 + rel
            if target in want:
                res.append((s.va + j, target))
    return res


PATTERNS = {
    "xor 32": re.compile(rb"(?:\x83[\xf0-\xf7]\x20|\x41\x83[\xf0-\xf7]\x20|\x35\x20\x00\x00\x00)", re.DOTALL),
    "shl 5": re.compile(rb"\xc1[\xe0-\xe7]\x05", re.DOTALL),
    "shr 2": re.compile(rb"\xc1[\xe8-\xef]\x02", re.DOTALL),
    "lea rip": re.compile(rb"[\x48\x4c]\x8d[\x05\x0d\x15\x1d\x25\x2d\x35\x3d]", re.DOTALL),
}


def score_function(pe, begin, end):
    body = pe.read(begin, min(end - begin, 0x600)) or b""
    counts = {k: len(p.findall(body)) for k, p in PATTERNS.items()}
    score = 0
    score += 3 if counts["xor 32"] else 0
    score += min(counts["shl 5"], 8)
    score += min(counts["shr 2"], 8)
    score += 1 if counts["lea rip"] >= 2 else 0
    score += 2 if end - begin < 0x300 else 0
    return score, counts


def hexbytes(b):
    return " ".join(f"{x:02x}" for x in (b or b""))


def analyse(path):
    with open(path, "rb") as f:
        data = f.read()
    lines = []
    add = lines.append
    add("tf3_seedcheck – Bericht")
    add(f"Datei:        {os.path.basename(path)}")
    add(f"Größe:        {len(data)} Bytes")
    add(f"SHA-256:      {hashlib.sha256(data).hexdigest()}")
    try:
        pe = PE(data)
    except (PEError, struct.error) as e:
        add(f"FEHLER: {e}")
        return "\n".join(lines), None
    add(f"Link-Zeit:    {pe.stamp:08x}")
    add(f"Image-Basis:  {pe.image_base:#x}   Einsprung: {pe.entry:#x}")
    add("Abschnitte:")
    for s in pe.sections:
        add(f"  {s.name:8s} RVA {s.va:#010x}  Größe {s.vsize:#010x}  {'ausführbar' if s.executable else ''}")
    stub = any(s.name == ".bind" for s in pe.sections)
    if stub:
        add("ACHTUNG: Abschnitt .bind gefunden – die EXE ist vermutlich mit SteamStub verpackt;"
            " der Code ist dann verschlüsselt und die Suche unten findet nichts Brauchbares.")
    imps = pe.imports()
    add("Importierte DLLs: " + ", ".join(sorted(imps)))
    add("  winhttp.dll importiert: " + ("ja" if "winhttp.dll" in imps else "nein"))
    slots = {}
    for dll, funcs in imps.items():
        for fn in TIME_FUNCS:
            if fn in funcs:
                slots[funcs[fn]] = f"{dll}!{fn}"
    if not slots:
        add("Kein Import von _time64/_time32/time gefunden.")
    for slot, name in slots.items():
        add(f"IAT-Platz {name}: RVA {slot:#x}")
    funcs = pe.functions()
    add(f"Funktionen in .pdata: {len(funcs)}")
    cands = {}
    for site, slot in calls_to(pe, slots):
        f = find_function(funcs, site)
        if not f:
            continue
        c = cands.setdefault(f, {"sites": []})
        c["sites"].append(site)
    ranked = []
    for (b, e), c in cands.items():
        score, counts = score_function(pe, b, e)
        ranked.append((score, b, e, counts, c["sites"]))
    ranked.sort(key=lambda r: (-r[0], r[1]))
    add(f"Funktionen, die die Uhrzeit lesen: {len(ranked)}")
    if not ranked:
        # Uhrzeit nicht über einen Import (z.B. fest eingebaute C-Laufzeit):
        # alle kleinen Funktionen nach dem Muster des Streuwerts durchsuchen
        add("Ersatzsuche: alle kleinen Funktionen mit dem Muster des Lua-Streuwerts")
        for b, e in funcs:
            if e - b > 0x300:
                continue
            score, counts = score_function(pe, b, e)
            if counts["xor 32"] and counts["shl 5"] and counts["shr 2"]:
                ranked.append((score, b, e, counts, []))
        ranked.sort(key=lambda r: (-r[0], r[1]))
    add("Beste Kandidaten für makeseed (höhere Punktzahl = wahrscheinlicher):")
    for score, b, e, counts, sites in ranked[:8]:
        cnt = ", ".join(f"{k} {v}" for k, v in counts.items())
        where = f"  Aufruf bei {', '.join(hex(s) for s in sites[:3])}" if sites else ""
        add(f"  RVA {b:#x}-{e:#x} ({e - b} Bytes)  Punkte {score}  [{cnt}]{where}")
        add(f"    Anfang: {hexbytes(pe.read(b, 24))}")
    best = ranked[0] if ranked else None
    known = find_function(funcs, KNOWN_RVA)
    add(f"Stelle laut MPFever (RVA {KNOWN_RVA:#x}, deren Spielversion):")
    add(f"  Bytes: {hexbytes(pe.read(KNOWN_RVA, 24)) or '(nicht in der Datei)'}")
    if known:
        add(f"  liegt in Funktion {known[0]:#x}-{known[1]:#x}"
            f"{' (Funktionsanfang)' if known[0] == KNOWN_RVA else ''}"
            f"{' – auch unser bester Kandidat' if best and best[1] == known[0] else ''}")
    result = {"stamp": pe.stamp, "steamstub": stub, "best": best[1] if best else None,
              "best_score": best[0] if best else None, "known_is_function": bool(known and known[0] == KNOWN_RVA),
              "candidates": [(r[1], r[0]) for r in ranked[:8]]}
    add("")
    add("Hinweis: Dieses Werkzeug ändert nichts. Ein Patch würde später nur die eine Funktion"
        " auf 'mov eax, <fester Wert>; ret' setzen – und nur, wenn die Bytes genau wie oben stehen.")
    return "\n".join(lines), result


def default_exe():
    here = os.path.dirname(os.path.abspath(__file__))
    sys.path.insert(0, os.path.join(here, "..", "bridge"))
    try:
        from tpf3mp import gameinfo  # noqa: PLC0415
    except ImportError:
        return None
    d, _ = gameinfo.find_game()
    return os.path.join(d, gameinfo.GAME_EXE) if d else None


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    path = argv[0] if argv else default_exe()
    if not path or not os.path.isfile(path):
        print("Bitte den Pfad zu TransportFever3.exe angeben:")
        print('  python tf3_seedcheck.py "C:\\...\\Transport Fever 3\\TransportFever3.exe"')
        return 2
    text, _ = analyse(path)
    print(text)
    out = os.path.join(os.getcwd(), "tf3_seedcheck_bericht.txt")
    try:
        with open(out, "w", encoding="utf-8") as f:
            f.write(text + "\n")
        print(f"\nBericht gespeichert: {out}")
    except OSError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
