"""Ordner finden: Userdata-Ordner von TF3, Austauschordner, Spielstand-Ordner.

* Austauschordner: "<Userdata>/lanmp", "<Userdata>/mods/lan_multiplayer_1/lanmp"
  oder "<Userdata>/mod_presets" (Dateien mit Präfix "lanmp_") – der erste,
  in den app.saveUserdata schreiben kann (siehe EXCHANGE_SLOTS). Die Mod
  schreibt dort die Datei "probe" (darin auch app.getUserDataFolder()).
  Gesucht wird unter Steam/userdata/<id>/3493540/local/ (Steam-App 3493540);
  sonst gibt man den Userdata-Ordner mit --userdata an (oder wählt ihn beim
  Start aus) – die Mod zeigt ihn in der Tafel "LAN Multiplayer" an.
* Spielstand-Ordner: die Mod meldet in "probe" die Namen der vorhandenen
  Spielstände (app.findAllSavegames). Die Bridge sucht im Userdata-Ordner den
  Ordner, der Dateien mit diesen Namen enthält. Alternativ --save-dir.
"""

import glob
import json
import os
import sys

APP_ID = "3493540"
EXCHANGE_SUBDIR = "lanmp"
# Wie Exchange.DIRS in der Mod (lanmp/exchange.lua): (Ordner, Datei-Präfix).
# Welche Ordner app.saveUserdata annimmt, sagt die Referenz nicht; "lanmp"
# lehnte das Spiel (0.5.5) ab, obwohl er existierte.
EXCHANGE_SLOTS = (
    (EXCHANGE_SUBDIR, ""),
    (os.path.join("mods", "lan_multiplayer_1", EXCHANGE_SUBDIR), ""),
    ("mod_presets", "lanmp_"),
)
CONFIG_FILE = os.path.join(os.path.expanduser("~"), ".tpf3mp_bridge.json")

# Einstellungsdatei zum Selbst-Ausfüllen, neben den Startdateien (.bat/.sh)
SETTINGS_NAME = "LAN-MP Einstellungen.txt"
SETTINGS_KEYS = ("userdata", "spielstaende", "name", "host", "lockstep", "zufall", "reihenfolge", "spielordner", "vorlauf", "ausfuehrlich", "takt")


def package_dir():
    """Ordner des entpackten Pakets (dort liegen die Startdateien)."""
    return os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def steam_roots():
    roots = []
    if sys.platform.startswith("win"):
        for env in ("ProgramFiles(x86)", "ProgramFiles"):
            base = os.environ.get(env)
            if base:
                roots.append(os.path.join(base, "Steam"))
        try:
            import winreg  # noqa: PLC0415
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as k:
                roots.insert(0, winreg.QueryValueEx(k, "SteamPath")[0])
        except OSError:
            pass
    elif sys.platform == "darwin":
        roots.append(os.path.expanduser("~/Library/Application Support/Steam"))
    else:
        roots += [os.path.expanduser("~/.steam/steam"), os.path.expanduser("~/.local/share/Steam")]
    return _unique_dirs(roots)


def _same_key(path):
    # Windows: Groß-/Kleinschreibung und / vs \ sind egal. Die Registry nennt
    # Steam meist "c:/program files (x86)/steam", die Umgebungsvariable
    # "C:\Program Files (x86)\Steam" – das ist derselbe Ordner.
    return os.path.normcase(os.path.realpath(os.path.normpath(path)))


def _unique_dirs(paths):
    seen, res = set(), []
    for p in paths:
        p = os.path.normpath(p)
        key = _same_key(p)
        if key not in seen and os.path.isdir(p):
            seen.add(key)
            res.append(p)
    return res


def candidate_userdata_dirs(roots=None):
    found = []
    for root in (steam_roots() if roots is None else roots):
        found += glob.glob(os.path.join(root, "userdata", "*", APP_ID, "local"))
    return _unique_dirs(found)


def _has_mod(userdata):
    return os.path.isdir(os.path.join(userdata, "mods", "lan_multiplayer_1"))


def _mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return 0


def exchange_slots(userdata):
    """Alle möglichen Austauschordner: [(Ordner, Datei-Präfix), ...]"""
    return [(os.path.join(userdata, d), prefix) for d, prefix in EXCHANGE_SLOTS]


def probe_mtime(directory, prefix=""):
    """Zeitpunkt der probe-Datei der Mod in diesem Ordner (oder None)."""
    best = None
    for p in glob.glob(os.path.join(glob.escape(directory), glob.escape(prefix) + "probe*")):
        if p.endswith(".tmp"):
            continue
        try:
            t = os.path.getmtime(p)
        except OSError:
            continue
        best = t if best is None else max(best, t)
    return best


def _probe_mtime(userdata):
    times = [t for d, prefix in exchange_slots(userdata) if (t := probe_mtime(d, prefix)) is not None]
    return max(times) if times else None


def find_userdata_by_probe(cands=None):
    """Userdata-Ordner, in dem die Mod zuletzt ihre probe-Datei geschrieben hat."""
    cands = candidate_userdata_dirs() if cands is None else cands
    with_probe = [(t, d) for d in cands if (t := _probe_mtime(d)) is not None]
    return max(with_probe)[1] if with_probe else None


def find_userdata_dir(cands=None):
    """Userdata-Ordner von TF3 (Steam/userdata/<id>/3493540/local).

    Reihenfolge bei mehreren Steam-Konten: der Ordner, in dem die Mod zuletzt
    ihre probe-Datei geschrieben hat; sonst der mit der Mod unter
    mods/lan_multiplayer_1; sonst der zuletzt geänderte."""
    cands = candidate_userdata_dirs() if cands is None else cands
    if not cands:
        return None
    by_probe = find_userdata_by_probe(cands)
    if by_probe:
        return by_probe
    with_mod = [d for d in cands if _has_mod(d)]
    pool = with_mod or cands
    return max(pool, key=lambda d: (_mtime(os.path.join(d, "mods")), _mtime(d)))


def exchange_dir(userdata):
    return os.path.join(userdata, EXCHANGE_SUBDIR)


def find_save_dir(userdata, save_names, max_depth=4):
    """Ordner unterhalb von userdata mit den meisten Dateien namens <Spielstand>.*"""
    names = [n for n in (save_names or []) if isinstance(n, str) and n]
    if not names or not userdata or not os.path.isdir(userdata):
        return None
    best, best_hits = None, 0
    base_depth = userdata.rstrip(os.sep).count(os.sep)
    for root, dirs, files in os.walk(userdata):
        if root.count(os.sep) - base_depth >= max_depth:
            dirs[:] = []
        if os.path.basename(root) == EXCHANGE_SUBDIR:
            continue
        hits = sum(1 for n in names if any(f == n or f.startswith(n + ".") for f in files))
        if hits > best_hits:
            best, best_hits = root, hits
    return best


def load_config():
    try:
        with open(CONFIG_FILE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_config(cfg):
    try:
        with open(CONFIG_FILE, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=1, ensure_ascii=False)
    except OSError:
        pass


# Einstellungsdatei ---------------------------------------------------------------
#
# Einfaches "schluessel = wert" pro Zeile, # leitet Kommentare ein. Kein JSON,
# damit Windows-Pfade mit \ so eingetragen werden können, wie sie im
# Explorer stehen.

def settings_path():
    """LAN-MP Einstellungen.txt im Paketordner (über bridge/)."""
    here = os.path.dirname(os.path.abspath(__file__))           # .../bridge/tpf3mp
    return os.path.join(os.path.dirname(os.path.dirname(here)), SETTINGS_NAME)


def _read_text(path):
    with open(path, "rb") as f:
        raw = f.read()
    for enc in ("utf-8-sig", "cp1252", "latin-1"):              # Editor: UTF-8 mit/ohne BOM oder ANSI
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", "replace")


def load_settings(path=None):
    """Eingetragene Werte (leere Einträge fehlen). Unbekannte Schlüssel werden ignoriert."""
    path = path or settings_path()
    try:
        text = _read_text(path)
    except OSError:
        return {}
    res = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip().lower()
        value = value.strip().strip('"').strip("'").strip()
        if key in SETTINGS_KEYS and value and key not in res:
            res[key] = value
    return res


def save_setting(key, value, path=None):
    """Trägt einen Wert ein (ersetzt die erste Zeile "key =" oder hängt sie an)."""
    path = path or settings_path()
    try:
        lines = _read_text(path).splitlines()
    except OSError:
        lines = []
    newline = f"{key} = {value}"
    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped.startswith("#") and "=" in stripped and stripped.split("=", 1)[0].strip().lower() == key:
            lines[i] = newline
            break
    else:
        lines.append(newline)
    try:
        with open(path, "w", encoding="utf-8", newline="\r\n" if sys.platform.startswith("win") else None) as f:
            f.write("\n".join(lines) + "\n")
        return True
    except OSError:
        return False
