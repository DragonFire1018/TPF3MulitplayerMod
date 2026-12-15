"""Spielversion und DLCs je PC erkennen und in der Lobby vergleichen."""

import os
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp import gameinfo  # noqa: E402
from tpf3mp.core import HostCore  # noqa: E402


def fake_exe(path, stamp):
    """Kleinste Datei mit MZ-/PE-Kopf und Link-Zeitstempel."""
    data = bytearray(0x80 + 24)
    data[0:2] = b"MZ"
    struct.pack_into("<I", data, 0x3C, 0x80)
    data[0x80:0x84] = b"PE\0\0"
    struct.pack_into("<HHI", data, 0x84, 0x8664, 1, stamp)
    with open(path, "wb") as f:
        f.write(data)


class GameInfoTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.steam = os.path.join(self.tmp.name, "Steam")
        self.lib2 = os.path.join(self.tmp.name, "Spiele D")
        os.makedirs(os.path.join(self.steam, "steamapps"))
        lib2_apps = os.path.join(self.lib2, "steamapps")
        self.game = os.path.join(lib2_apps, "common", "Transport Fever 3")
        os.makedirs(os.path.join(self.game, "dlcs", "zwei"))
        os.makedirs(os.path.join(self.game, "dlcs", "eins"))
        os.makedirs(os.path.join(self.game, "dlcs", "leer"))       # ohne mod.json: kein DLC
        for d in ("eins", "zwei"):
            open(os.path.join(self.game, "dlcs", d, "mod.json"), "w").close()
        fake_exe(os.path.join(self.game, "TransportFever3.exe"), 0x6789ABCD)
        lib_path = self.lib2.replace("\\", "\\\\")
        with open(os.path.join(self.steam, "steamapps", "libraryfolders.vdf"), "w") as f:
            f.write('"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t\t"apps"\n\t\t{\n'
                    '\t\t\t"3493540"\t\t"123"\n\t\t}\n\t}\n}\n' % lib_path)
        with open(os.path.join(lib2_apps, "appmanifest_3493540.acf"), "w") as f:
            f.write('"AppState"\n{\n\t"appid"\t\t"3493540"\n\t"installdir"\t\t"Transport Fever 3"\n'
                    '\t"buildid"\t\t"20871234"\n\t// Kommentar\n}\n')

    def tearDown(self):
        self.tmp.cleanup()

    def test_vdf_parser(self):
        d = gameinfo.parse_vdf('"A"\n{\n "Pfad" "C:\\\\Steam" // x\n "b" { "c" "1" }\n}')
        self.assertEqual(d, {"a": {"pfad": "C:\\Steam", "b": {"c": "1"}}})

    def test_finds_game_in_second_library(self):
        info = gameinfo.detect(roots=[self.steam])
        self.assertEqual(info["dir"], self.game)
        self.assertEqual(info["build"], "6789abcd")
        self.assertEqual(info["steam"], "20871234")
        self.assertEqual(info["dlcs"], ["eins", "zwei"])

    def test_override_with_exe_path(self):
        info = gameinfo.detect(roots=[], override=os.path.join(self.game, "TransportFever3.exe"))
        self.assertEqual(info["dir"], self.game)
        self.assertEqual(info["steam"], "20871234")

    def test_not_found_is_unknown(self):
        info = gameinfo.detect(roots=[os.path.join(self.tmp.name, "nichts")])
        self.assertEqual(gameinfo.public(info), {"build": None, "steam": None, "dlcs": None})
        self.assertEqual(gameinfo.describe(info), "unbekannt")

    def test_differences(self):
        host = {"build": "a", "steam": "1", "dlcs": ["x", "y"]}
        self.assertEqual(gameinfo.differences(host, dict(host)), [])
        self.assertEqual(gameinfo.differences(host, {"build": None, "steam": None, "dlcs": None}), [])
        diff = gameinfo.differences(host, {"build": "b", "steam": "1", "dlcs": ["y", "z"]})
        self.assertEqual(len(diff), 2)
        self.assertIn("Spielprogramm", diff[0])
        self.assertIn("fehlt: x", diff[1])
        self.assertIn("zusätzlich: z", diff[1])


class LobbyWarnsTest(unittest.TestCase):
    def test_join_with_other_dlcs_warns(self):
        logs = []
        core = HostCore("Host", lobby=True, on_log=logs.append,
                        host_game={"build": "a", "steam": "1", "dlcs": ["x"], "dir": "C:/geheim"})
        pid, out, err = core.join("Gast", {"build": "a", "steam": "1", "dlcs": []})
        self.assertIsNone(err)
        me = [p for p in core.player_list() if p["id"] == pid][0]
        self.assertIn("andere DLCs", me["gameWarn"])
        self.assertTrue(any(m.get("t") == "info" and "DLCs" in m.get("text", "") for _, m in out))
        self.assertTrue(any("andere DLCs" in line for line in logs))
        host = [p for p in core.player_list() if p["id"] == "p1"][0]
        self.assertIsNone(host["gameWarn"])
        self.assertNotIn("geheim", repr(core.players["p1"].game))   # kein lokaler Pfad

    def test_same_or_unknown_game_is_quiet(self):
        core = HostCore("Host", lobby=True, host_game={"build": "a", "steam": "1", "dlcs": ["x"]})
        pid, _, _ = core.join("Gleich", {"build": "a", "steam": "1", "dlcs": ["x"]})
        pid2, _, _ = core.join("Alt")                  # ältere Bridge ohne Angabe
        for p in core.player_list():
            self.assertIsNone(p["gameWarn"])


if __name__ == "__main__":
    unittest.main()
