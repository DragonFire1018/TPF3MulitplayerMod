"""Userdata-Ordner von TF3 finden (Bridge-Start).

Im Spiel gemeldet: "TF3-Userdata-Ordner nicht gefunden", obwohl
Steam/userdata/<ID>/3493540/local mit mods/lan_multiplayer_1 existierte.
Ursache: Steam wurde zweimal gefunden (Registry "c:/program files (x86)/steam"
und Umgebungsvariable "C:\\Program Files (x86)\\Steam"), derselbe Ordner zählte
doppelt, und bei mehr als einem Kandidaten gab die Suche auf. Unter Linux
spielt ein Symlink mit anderer Schreibweise die zweite Schreibweise nach."""

import argparse
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp import paths  # noqa: E402
from tpf3mp.__main__ import normalize_userdata, resolve_dirs  # noqa: E402


class FindUserdataTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.steam = os.path.join(self.tmp.name, "Steam")
        os.makedirs(self.steam)
        self.alias = os.path.join(self.tmp.name, "steam_klein")
        os.symlink(self.steam, self.alias)

    def tearDown(self):
        self.tmp.cleanup()

    def account(self, uid, mod=False, probe=False):
        local = os.path.join(self.steam, "userdata", uid, paths.APP_ID, "local")
        os.makedirs(os.path.join(local, "mods"))
        if mod:
            os.makedirs(os.path.join(local, "mods", "lan_multiplayer_1"))
        if probe:
            os.makedirs(os.path.join(local, paths.EXCHANGE_SUBDIR))
            with open(os.path.join(local, paths.EXCHANGE_SUBDIR, "probe.lua"), "w") as f:
                f.write("return {}")
        return local

    def roots(self):
        return mock.patch.object(paths, "steam_roots", return_value=paths._unique_dirs([self.steam, self.alias]))

    def test_same_steam_folder_twice_counts_once(self):
        local = self.account("207")
        self.assertEqual(len(paths.candidate_userdata_dirs([self.steam, self.alias])), 1)
        with self.roots():
            self.assertEqual(os.path.realpath(paths.find_userdata_dir()), os.path.realpath(local))

    def test_several_accounts_prefers_the_one_with_the_mod(self):
        self.account("111")
        with_mod = self.account("222", mod=True)
        self.account("333")
        with self.roots():
            self.assertEqual(paths.find_userdata_dir(), with_mod)

    def test_probe_beats_mod_folder(self):
        self.account("111", mod=True)
        with_probe = self.account("222", probe=True)
        with self.roots():
            self.assertEqual(paths.find_userdata_dir(), with_probe)
            self.assertEqual(paths.find_userdata_by_probe(), with_probe)

    def test_probe_in_mod_presets_counts(self):
        self.account("111", mod=True)
        other = self.account("222")
        os.makedirs(os.path.join(other, "mod_presets"))
        with open(os.path.join(other, "mod_presets", "lanmp_probe.lua"), "w") as f:
            f.write("return {}")
        with self.roots():
            self.assertEqual(paths.find_userdata_by_probe(), other)

    def test_without_mod_takes_most_recently_changed(self):
        old = self.account("111")
        new = self.account("222")
        past = time.time() - 3600
        os.utime(os.path.join(old, "mods"), (past, past))
        os.utime(old, (past, past))
        with self.roots():
            self.assertEqual(paths.find_userdata_dir(), new)

    def test_nothing_found(self):
        with self.roots():
            self.assertIsNone(paths.find_userdata_dir())


class ResolveDirsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.local = os.path.join(self.tmp.name, "userdata", "207", paths.APP_ID, "local")
        os.makedirs(os.path.join(self.local, "mods", "lan_multiplayer_1"))

    def tearDown(self):
        self.tmp.cleanup()

    def args(self, userdata=None):
        return argparse.Namespace(userdata=userdata, save_dir=None)

    def resolve(self, args, cfg, **kw):
        kw.setdefault("settings", {})
        kw.setdefault("settings_file", os.path.join(self.tmp.name, paths.SETTINGS_NAME))
        with mock.patch.object(paths, "steam_roots", return_value=[]):
            return resolve_dirs(args, cfg, **kw)

    def test_normalize(self):
        self.assertEqual(normalize_userdata(' "' + os.path.join(self.local, "mods") + '" '), self.local)
        self.assertEqual(normalize_userdata(os.path.join(self.local, "lanmp")), self.local)
        self.assertEqual(normalize_userdata(self.local + os.sep), self.local)

    def test_given_mods_folder_is_accepted(self):
        userdata, _, problems = self.resolve(self.args(os.path.join(self.local, "mods")), {})
        self.assertEqual((userdata, problems), (self.local, []))

    def test_remembered_folder(self):
        userdata, _, problems = self.resolve(self.args(), {"userdata": self.local})
        self.assertEqual((userdata, problems), (self.local, []))

    def test_ask_when_not_found(self):
        out = []
        userdata, _, problems = self.resolve(self.args(), {}, interactive=True,
                                             ask=lambda _: '"' + self.local + '"', out=out.append)
        self.assertEqual((userdata, problems), (self.local, []))
        self.assertTrue(any("nicht eindeutig" in o for o in out))
        # die Antwort landet in der Einstellungsdatei und gilt beim nächsten Start
        saved = paths.load_settings(os.path.join(self.tmp.name, paths.SETTINGS_NAME))
        self.assertEqual(saved, {"userdata": self.local})

    def test_not_found_message_lists_hint(self):
        userdata, _, problems = self.resolve(self.args(), {})
        self.assertIsNone(userdata)
        self.assertEqual(len(problems), 1)
        self.assertIn('"local", in dem auch "mods" liegt', problems[0])
        self.assertIn(paths.SETTINGS_NAME, problems[0])

    def test_settings_file_wins_over_search(self):
        other = os.path.join(self.tmp.name, "anderer", "local")
        os.makedirs(other)
        userdata, save_dir, problems = self.resolve(
            self.args(), {"userdata": other}, settings={"userdata": self.local + os.sep, "spielstaende": other})
        self.assertEqual((userdata, save_dir, problems), (self.local, other, []))

    def test_command_line_wins_over_settings_file(self):
        userdata, _, _ = self.resolve(self.args(self.local), {}, settings={"userdata": "/gibt/es/nicht"})
        self.assertEqual(userdata, self.local)

    def test_wrong_path_in_settings_file_is_reported(self):
        userdata, _, problems = self.resolve(self.args(), {"userdata": self.local},
                                             settings={"userdata": "/gibt/es/nicht"})
        self.assertEqual(len(problems), 1)
        self.assertIn("existiert nicht", problems[0])
        self.assertIn(paths.SETTINGS_NAME, problems[0])


class SettingsFileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.file = os.path.join(self.tmp.name, paths.SETTINGS_NAME)

    def tearDown(self):
        self.tmp.cleanup()

    def test_shipped_template_is_empty_and_documented(self):
        template = os.path.join(os.path.dirname(__file__), "..", "..", paths.SETTINGS_NAME)
        self.assertEqual(paths.load_settings(template), {})
        with open(template, encoding="utf-8") as f:
            text = f.read()
        for key in paths.SETTINGS_KEYS:
            self.assertIn(f"\n{key} =", text)
        self.assertEqual(os.path.abspath(template), os.path.abspath(paths.settings_path()))

    def test_parse_windows_paths_bom_quotes_comments(self):
        text = ("\ufeff# Kommentar\r\n"
                "userdata = C:\\Program Files (x86)\\Steam\\userdata\\1\\3493540\\local\r\n"
                '  Name =  "Anna"  \r\n'
                "host =\r\n"
                "unbekannt = x\r\n"
                "# userdata = D:\\falsch\r\n")
        with open(self.file, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        self.assertEqual(paths.load_settings(self.file), {
            "userdata": r"C:\Program Files (x86)\Steam\userdata\1\3493540\local", "name": "Anna"})

    def test_ansi_encoded_file(self):
        with open(self.file, "wb") as f:
            f.write("name = Jörg\n".encode("cp1252"))
        self.assertEqual(paths.load_settings(self.file), {"name": "Jörg"})

    def test_save_replaces_empty_line_and_keeps_comments(self):
        with open(self.file, "w", encoding="utf-8") as f:
            f.write("# userdata = Beispiel\nuserdata =\nname = Anna\n")
        self.assertTrue(paths.save_setting("userdata", "/x/local", self.file))
        with open(self.file, encoding="utf-8") as f:
            self.assertEqual(f.read(), "# userdata = Beispiel\nuserdata = /x/local\nname = Anna\n")
        self.assertEqual(paths.load_settings(self.file), {"userdata": "/x/local", "name": "Anna"})


if __name__ == "__main__":
    unittest.main()
