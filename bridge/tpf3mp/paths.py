"""Ordner finden: Userdata-Ordner von TF3, Austauschordner, Spielstand-Ordner.

* Austauschordner: "<Userdata>/lanmp". Die Mod schreibt dort mit
  app.saveUserdata die Datei "probe" (darin auch app.getUserDataFolder()).
  Gesucht wird unter Steam/userdata/<id>/3493540/local/ (Steam-App 3493540);
  sonst gibt man den Userdata-Ordner mit --userdata an – die Mod zeigt ihn im
  Fenster "LAN Multiplayer" an.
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
CONFIG_FILE = os.path.join(os.path.expanduser("~"), ".tpf3mp_bridge.json")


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
    seen, res = set(), []
    for r in roots:
        r = os.path.normpath(r)
        if r not in seen and os.path.isdir(r):
            seen.add(r)
            res.append(r)
    return res


def candidate_userdata_dirs():
    res = []
    for root in steam_roots():
        res += glob.glob(os.path.join(root, "userdata", "*", APP_ID, "local"))
    return res


def _probe_mtime(userdata):
    best = None
    for p in glob.glob(os.path.join(userdata, EXCHANGE_SUBDIR, "probe*")):
        try:
            t = os.path.getmtime(p)
        except OSError:
            continue
        best = t if best is None else max(best, t)
    return best


def find_userdata_dir():
    """Userdata-Ordner, in dem die Mod zuletzt ihre probe-Datei geschrieben hat."""
    cands = candidate_userdata_dirs()
    with_probe = [(t, d) for d in cands if (t := _probe_mtime(d)) is not None]
    if with_probe:
        return max(with_probe)[1]
    return cands[0] if len(cands) == 1 else None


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
