"""Technische Regeln für TF3-Mods (laut offizieller Modding-Dokumentation):
mod.json + _metadata/modinfo.json + content/, Dateinamen nur a-z 0-9 _ - .,
UTF-8 ohne BOM, keine Batch-/Shell-Dateien im Mod-Ordner, keine globalen
Variablen in Lua (außer der vorgeschriebenen Funktion data() in Ressourcen)."""

import json
import os
import re
import shutil
import subprocess
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
MOD = os.path.join(ROOT, "mod", "lan_multiplayer_1")
LUAC = shutil.which("luac5.1") or shutil.which("luac")


def mod_files():
    for root, _, files in os.walk(MOD):
        for f in files:
            yield os.path.join(root, f)


class ModRulesTest(unittest.TestCase):
    def test_metadata(self):
        with open(os.path.join(MOD, "mod.json"), encoding="utf-8") as f:
            mod = json.load(f)
        self.assertEqual(mod["modId"], os.path.basename(MOD))
        self.assertRegex(mod["modId"], r"^[a-z0-9_]+$")
        self.assertIn(mod["severityRemove"], ("None", "Warning", "Critical"))
        # Aufbau wie die mitgelieferte mods/release/urbangames_no_costs/mod.json.
        # Im Spiel bestätigt: ohne die Skript-Felder (v0.5.2) und mit "" als
        # Skript-Feld (v0.5.0) meldet es "Failed to parse mod.json: Value is
        # not an object" – die drei Felder müssen Objekte mit fileName sein.
        self.assertEqual(sorted(mod), sorted([
            "dependencies", "incompatibilities", "modId", "options", "params",
            "postRunScript", "preRunScript", "revision", "runScript",
            "severityAdd", "severityRemove", "cosmetic", "visible"]))
        for hook in ("preRunScript", "runScript", "postRunScript"):
            self.assertIsInstance(mod[hook], dict, hook)
            self.assertEqual(sorted(mod[hook]), ["fileName"], hook)
        for key in ("dependencies", "incompatibilities", "options", "params"):
            self.assertIsNone(mod[key], key)
        self.assertIsInstance(mod["revision"], int)
        with open(os.path.join(MOD, "_metadata", "modinfo.json"), encoding="utf-8") as f:
            info = json.load(f)
        for loc in [info] + list(info.get("localization", {}).values()):
            self.assertLessEqual(len(loc["name"]), 32)
            self.assertLessEqual(len(loc["summary"]), 100)
            self.assertNotIn("\n", loc["summary"])
        self.assertIn("Script Mod", info["tags"])
        self.assertTrue(info["authors"] and info["authors"][0]["role"] == "CREATOR")

    def test_file_names_and_encoding(self):
        for path in mod_files():
            rel = os.path.relpath(path, MOD)
            for part in rel.split(os.sep):
                self.assertRegex(part, r"^[a-z0-9_.\-]+$", rel)
            self.assertNotRegex(rel, r"\.(bat|cmd|sh|exe|ps1)$", rel)
            with open(path, "rb") as f:
                data = f.read()
            self.assertFalse(data.startswith(b"\xef\xbb\xbf"), f"BOM in {rel}")
            data.decode("utf-8")

    @unittest.skipUnless(LUAC, "luac nicht installiert")
    def test_lua_syntax_and_no_globals(self):
        for path in mod_files():
            if not path.endswith(".lua"):
                continue
            rel = os.path.relpath(path, MOD)
            res = subprocess.run([LUAC, "-p", "-l", path], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, rel + res.stderr)
            globals_set = set(re.findall(r"SETGLOBAL\s+\S+\s+\S+\s*;\s*(\S+)", res.stdout))
            allowed = {"data"} if rel.endswith((".gs.lua", ".res.lua", ".script.lua", ".con.lua")) else set()
            self.assertEqual(globals_set - allowed, set(), rel)
            if rel.endswith(".script.lua"):
                # Verweise "datei.script@funktion" rufen data() der Lua-Datei auf
                self.assertIn("data", globals_set, rel + ": data() fehlt")


if __name__ == "__main__":
    unittest.main()
