"""Ordner von Mod und Spielständen finden (Steam), mit manueller Überschreibung.

Transport Fever 3 (Steam-App 3493540) legt – wie TF2 – Benutzerdaten unter
Steam/userdata/<id>/<app>/local/ ab (mods/, save/). Wird nichts gefunden,
gibt man die Ordner per --mod-dir / --save-dir an; sie werden gespeichert.
"""

import glob
import json
import os
import re
import sys

APP_ID = "3493540"
MOD_FOLDER = "lan_multiplayer_1"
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


def steam_libraries(root):
    libs = [root]
    vdf = os.path.join(root, "steamapps", "libraryfolders.vdf")
    try:
        with open(vdf, encoding="utf-8", errors="ignore") as f:
            for m in re.finditer(r'"path"\s+"([^"]+)"', f.read()):
                libs.append(m.group(1).replace("\\\\", "\\"))
    except OSError:
        pass
    return libs


def candidate_local_dirs():
    res = []
    for root in steam_roots():
        res += glob.glob(os.path.join(root, "userdata", "*", APP_ID, "local"))
    return res


def find_mod_dir():
    cands = []
    for local in candidate_local_dirs():
        cands.append(os.path.join(local, "mods", MOD_FOLDER))
    for root in steam_roots():
        for lib in steam_libraries(root):
            cands.append(os.path.join(lib, "steamapps", "common", "Transport Fever 3", "mods", MOD_FOLDER))
            cands += glob.glob(os.path.join(lib, "steamapps", "workshop", "content", APP_ID, "*"))
    for c in cands:
        if os.path.isfile(os.path.join(c, "mod.lua")) and os.path.isdir(os.path.join(c, "res", "scripts", "lanmp")):
            return os.path.normpath(c)
    return None


def find_save_dir():
    for local in candidate_local_dirs():
        d = os.path.join(local, "save")
        if os.path.isdir(d):
            return d
    return None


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
