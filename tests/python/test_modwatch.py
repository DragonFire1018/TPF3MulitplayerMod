"""Rückmeldung im Konsolenfenster: Spiel verbunden / keine Verbindung (modwatch.py)."""

import os
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp import __version__  # noqa: E402
from tpf3mp.core import MOD_TIMEOUT  # noqa: E402
from tpf3mp.exchange import Exchange  # noqa: E402
from tpf3mp.modwatch import FIRST_WARN, REPEAT, ModWatch  # noqa: E402


class Clock:
    def __init__(self):
        self.t = time.time()

    def __call__(self):
        return self.t


class ModWatchTest(unittest.TestCase):
    def setUp(self):
        self.userdata = tempfile.mkdtemp(prefix="lanmp_mw_")
        self.ex = Exchange(os.path.join(self.userdata, "lanmp"))
        self.clock = Clock()
        self.lines = []

    def watch(self, **kw):
        return ModWatch(self.ex, self.lines.append, clock=self.clock, **kw)

    def advance(self, w, seconds, step=1.0):
        end = self.clock.t + seconds
        while self.clock.t < end:
            self.clock.t = min(end, self.clock.t + step)
            w.check()

    def probe(self, age=0.0, directory=None, prefix=""):
        directory = directory or os.path.join(self.userdata, "lanmp")
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, prefix + "probe.lua")
        with open(path, "w", encoding="utf-8") as f:
            f.write("return {}\n")
        t = self.clock.t - age
        os.utime(path, (t, t))

    def new_lines(self, since):
        return self.lines[since:]

    def test_start_line_and_connect(self):
        w = self.watch()
        self.assertIn("Warte auf das Spiel", self.lines[0])
        w.seen([{"t": "hello", "modVersion": __version__}])
        self.assertTrue(w.connected)
        self.assertIn("Spiel verbunden (Mod " + __version__ + ")", self.lines[-1])
        self.assertIn(os.path.join(self.userdata, "lanmp"), self.lines[-1])
        n = len(self.lines)
        w.seen([{"t": "presence"}])
        self.advance(w, 5)
        self.assertEqual(len(self.lines), n, "keine weiteren Meldungen, solange alles läuft")

    def test_version_mismatch(self):
        w = self.watch()
        w.seen([{"t": "hello", "modVersion": "0.0.1"}])
        self.assertIn("verschiedene Versionen", self.lines[-1])

    def test_no_game_warns_after_first_warn_then_repeats(self):
        w = self.watch()
        self.advance(w, FIRST_WARN - 2)
        self.assertEqual(len(self.lines), 1, "vor FIRST_WARN noch kein Hinweis")
        self.advance(w, 3)
        self.assertEqual(len(self.lines), 2)
        self.assertIn("Noch keine Verbindung zum Spiel (seit 30 s)", self.lines[-1])
        self.assertIn("noch keine Datei angekommen", self.lines[-1])
        self.assertIn("mod_presets", self.lines[-1])
        self.advance(w, REPEAT - 2)
        self.assertEqual(len(self.lines), 2)
        self.advance(w, 3)
        self.assertIn("Weiterhin keine Verbindung zum Spiel", self.lines[-1])
        # dann meldet sich das Spiel: keine Hinweise mehr
        w.seen([{"t": "hello"}])
        n = len(self.lines)
        w.seen([{"t": "presence"}])
        self.advance(w, MOD_TIMEOUT - 1)
        self.assertEqual(len(self.lines), n)

    def test_diagnosis_fresh_and_stale_probe(self):
        presets = os.path.join(self.userdata, "mod_presets")
        self.probe(age=5, directory=presets, prefix="lanmp_")
        w = self.watch()
        self.assertIn("Die Mod läuft", w.diagnose(self.clock.t))
        self.assertIn(os.path.join(presets, "lanmp_probe"), w.diagnose(self.clock.t))
        self.probe(age=600, directory=presets, prefix="lanmp_")
        self.assertIn("Letztes Lebenszeichen der Mod vor 10 min", w.diagnose(self.clock.t))

    def test_lost_and_back(self):
        w = self.watch()
        w.seen([{"t": "hello"}])
        self.advance(w, MOD_TIMEOUT + 1)
        self.assertIn("Spiel antwortet nicht mehr", self.lines[-1])
        self.advance(w, REPEAT + 1)
        self.assertIn("Weiterhin keine Verbindung zum Spiel", self.lines[-1])
        w.seen([{"t": "presence"}])
        self.assertIn("Spiel wieder verbunden", self.lines[-1])

    def test_host_leaves_connect_lines_to_hostcore(self):
        w = self.watch(announce=False)
        w.seen([{"t": "hello"}])
        self.advance(w, MOD_TIMEOUT + 1)
        self.assertEqual(len(self.lines), 1, "nur die Startzeile")
        self.advance(w, REPEAT + 1)
        self.assertIn("Weiterhin keine Verbindung zum Spiel", self.lines[-1])

    def test_joiner_before_joining_counts_fresh_probe(self):
        joined = []
        w = self.watch(can_talk=lambda: bool(joined))
        self.probe(age=1)
        self.advance(w, 2)
        self.assertIn("Spiel gefunden", self.lines[-1])
        n = len(self.lines)
        self.advance(w, FIRST_WARN + 5, step=5)    # die probe ist noch frisch genug
        self.probe(age=1)                            # die Mod erneuert sie
        self.advance(w, 5)
        self.assertFalse(any("keine Verbindung" in line for line in self.new_lines(n)),
                         "kein falscher Hinweis, solange die Mod lebt")
        joined.append(True)
        w.seen([{"t": "hello"}])
        self.assertIn("Spiel verbunden", self.lines[-1])


if __name__ == "__main__":
    unittest.main()
