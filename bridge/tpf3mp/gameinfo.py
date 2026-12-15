"""Welche Spielversion und welche DLCs hat dieser PC?

Lockstep geht nur, wenn alle PCs dasselbe Spielprogramm und dieselben DLCs
haben – sonst rechnen die Simulationen von Anfang an verschieden. Die Bridge
ermittelt deshalb beim Start:

  * build  – Kennung des Spielprogramms: der Link-Zeitstempel von
             TransportFever3.exe (steht im PE-Kopf, gilt auch für GOG/Epic)
  * steam  – die Steam-Build-ID aus appmanifest_3493540.acf (nur Steam)
  * dlcs   – die Ordner unter <Spielordner>/dlcs, in denen eine mod.json liegt

und schickt das beim Beitritt mit. Der Gastgeber vergleicht und warnt in der
Lobby. Fehlt etwas (Spielordner nicht gefunden), gilt es als "unbekannt" und
wird nicht verglichen.

OFFEN: dass DLCs als Ordner unter "dlcs" liegen, ist aus der Forschung von
MPFever übernommen (github.com/dkdknight/MPFever), hier nicht selbst geprüft.
"""
import glob
import os
import struct

from . import paths

GAME_FOLDER = "Transport Fever 3"
GAME_EXE = "TransportFever3.exe"


# Valve-KeyValues (libraryfolders.vdf, appmanifest_*.acf) -----------------------
def _tokens(text):
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
        elif c == "/" and text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j + 1
        elif c in "{}":
            yield c
            i += 1
        elif c == '"':
            i += 1
            buf = []
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    i += 1
                    buf.append({"n": "\n", "t": "\t"}.get(text[i], text[i]))
                else:
                    buf.append(text[i])
                i += 1
            i += 1
            yield ("s", "".join(buf))
        else:
            j = i
            while j < n and not text[j].isspace() and text[j] not in '{}"':
                j += 1
            yield ("s", text[i:j])
            i = j


def parse_vdf(text):
    """Valve-KeyValues-Text -> verschachtelte dicts (Schlüssel klein geschrieben)."""
    root = {}
    stack = [root]
    key = None
    for tok in _tokens(text):
        if tok == "{":
            child = {}
            if key is not None:
                stack[-1][key.lower()] = child
            stack.append(child)
            key = None
        elif tok == "}":
            if len(stack) > 1:
                stack.pop()
            key = None
        elif key is None:
            key = tok[1]
        else:
            stack[-1][key.lower()] = tok[1]
            key = None
    return root


def _read_vdf(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return parse_vdf(f.read())
    except OSError:
        return {}


# Spielordner ------------------------------------------------------------------
def steam_libraries(roots=None):
    """Alle Steam-Bibliotheken (Steam-Ordner selbst und die aus libraryfolders.vdf)."""
    libs = []
    for root in (paths.steam_roots() if roots is None else roots):
        libs.append(root)
        data = _read_vdf(os.path.join(root, "steamapps", "libraryfolders.vdf"))
        folders = data.get("libraryfolders", {})
        for entry in folders.values():
            if isinstance(entry, dict) and entry.get("path"):
                libs.append(entry["path"])
            elif isinstance(entry, str) and os.path.isabs(entry):   # altes Format: "1" "D:\\Spiele"
                libs.append(entry)
    seen, res = set(), []
    for lib in libs:
        key = os.path.normcase(os.path.normpath(lib))
        if key not in seen:
            seen.add(key)
            res.append(lib)
    return res


def find_game(roots=None, override=None):
    """(Spielordner, appmanifest-Pfad oder None). Spielordner None = nicht gefunden."""
    if override:
        d = override
        if os.path.isfile(d):          # jemand hat die exe eingetragen
            d = os.path.dirname(d)
        if os.path.isdir(d):
            lib = os.path.dirname(os.path.dirname(os.path.dirname(os.path.normpath(d))))
            acf = os.path.join(lib, "steamapps", f"appmanifest_{paths.APP_ID}.acf")
            return d, (acf if os.path.isfile(acf) else None)
        return None, None
    for lib in steam_libraries(roots):
        acf = os.path.join(lib, "steamapps", f"appmanifest_{paths.APP_ID}.acf")
        installdir = _read_vdf(acf).get("appstate", {}).get("installdir") if os.path.isfile(acf) else None
        for name in ([installdir] if installdir else []) + [GAME_FOLDER]:
            d = os.path.join(lib, "steamapps", "common", name)
            if os.path.isdir(d):
                return d, (acf if os.path.isfile(acf) else None)
    return None, None


# Kennungen ------------------------------------------------------------------
def exe_link_stamp(exe):
    """TimeDateStamp aus dem PE-Kopf (int) oder None."""
    try:
        with open(exe, "rb") as f:
            head = f.read(0x40)
            if len(head) < 0x40 or head[:2] != b"MZ":
                return None
            pe = struct.unpack_from("<I", head, 0x3C)[0]
            f.seek(pe)
            sig = f.read(12)
    except OSError:
        return None
    if len(sig) < 12 or sig[:4] != b"PE\0\0":
        return None
    return struct.unpack_from("<I", sig, 8)[0]


def installed_dlcs(game_dir):
    if not game_dir:
        return None
    return sorted(os.path.basename(os.path.dirname(p))
                  for p in glob.glob(os.path.join(glob.escape(game_dir), "dlcs", "*", "mod.json")))


def detect(roots=None, override=None):
    """{"build", "steam", "dlcs", "dir"} – fehlende Angaben sind None."""
    game_dir, acf = find_game(roots, override)
    info = {"build": None, "steam": None, "dlcs": None, "dir": game_dir}
    if not game_dir:
        return info
    stamp = exe_link_stamp(os.path.join(game_dir, GAME_EXE))
    if stamp is not None:
        info["build"] = f"{stamp:08x}"
    if acf:
        info["steam"] = _read_vdf(acf).get("appstate", {}).get("buildid")
    info["dlcs"] = installed_dlcs(game_dir)
    return info


def public(info):
    """Was über das Netz geht (ohne lokalen Pfad)."""
    info = info or {}
    return {k: info.get(k) for k in ("build", "steam", "dlcs")}


def describe(info):
    info = info or {}
    parts = []
    if info.get("steam"):
        parts.append(f"Steam-Build {info['steam']}")
    if info.get("build"):
        parts.append(f"Programm {info['build']}")
    dlcs = info.get("dlcs")
    if dlcs is not None:
        parts.append("DLCs: " + (", ".join(dlcs) if dlcs else "keine"))
    return "; ".join(parts) or "unbekannt"


def differences(host, other):
    """Liste lesbarer Unterschiede zwischen zwei Angaben (nur was beide kennen)."""
    host, other = host or {}, other or {}
    res = []
    for key, label in (("steam", "Steam-Build"), ("build", "Spielprogramm")):
        a, b = host.get(key), other.get(key)
        if a and b and a != b:
            res.append(f"anderer {label} ({b} statt {a})")
    a, b = host.get("dlcs"), other.get("dlcs")
    if a is not None and b is not None and list(a) != list(b):
        extra = [d for d in b if d not in a]
        missing = [d for d in a if d not in b]
        txt = []
        if missing:
            txt.append("fehlt: " + ", ".join(missing))
        if extra:
            txt.append("zusätzlich: " + ", ".join(extra))
        res.append("andere DLCs (" + "; ".join(txt) + ")")
    return res
