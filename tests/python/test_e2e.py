"""End-to-End: zwei echte Bridges (Gastgeber + Mitspieler, TCP über localhost)
und zwei simulierte Spieler (echte Mod-Logik in Lua mit simulierter Welt).

Geprüft wird der komplette Ablauf: Lobby im Browser (Unternehmensname, Farbe,
Bereit, Start), Beitreten (Pause, Speichern, Übertragung, Laden), gemeinsames
Bauen (Gleise, Bahnhof, Asset, Oberleitung, Signale, Wegpunkt), ein
gemeinsames Unternehmen (jeder ändert alle Fahrzeuge/Linien), Gelände mit
automatischem Karten-Abgleich, Anwesenheit, Lockstep-Takt, Tempo-Wunsch und
Desync-Erkennung mit Neusynchronisation.
"""

import asyncio
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
import urllib.request

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "bridge"))

from tpf3mp.net import ClientRuntime, HostRuntime  # noqa: E402

LUA = shutil.which("lua5.1") or shutil.which("luajit") or shutil.which("lua")
DURATION = 40


def http(port, path, data=None):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/api/{path}",
                                 data=None if data is None else json.dumps(data).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read().decode())


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


@unittest.skipUnless(LUA, "Lua-Interpreter nicht installiert")
class EndToEndTest(unittest.TestCase):
    def test_two_players(self):
        h, c, lobby, dump = self.run_session("full", DURATION)
        self.check_full(h, c, lobby, dump)

    def test_determinism_test(self):
        """Determinismus-Test: Karte verteilen, Gastgeber lädt sie auch, alle rechnen
        dieselben Simulationsschritte, Vergleich – danach normal weiterspielen."""
        h, c, lobby, dump = self.run_session("dettest", 22)
        self.assertIsNotNone(h["dettestResult"], dump())
        self.assertTrue(h["dettestResult"]["ok"], dump())
        self.assertIn("BESTANDEN", h["dettestResult"]["text"])
        self.assertEqual(c["dettestResult"], h["dettestResult"], dump())
        rows = h["dettestResult"]["rows"]
        self.assertEqual([r["steps"] for r in rows], [0, 10, 110, 1110], dump())
        self.assertTrue(all(r["same"] and r["advanced"] for r in rows), dump())
        self.assertEqual(lobby["client_state"]["dettest"]["last"]["text"], h["dettestResult"]["text"], dump())
        # beide haben genau einmal geladen (Mitspieler: Karte, Gastgeber: dieselbe Karte)
        self.assertEqual((h["reloads"], c["reloads"]), (1, 2), dump())
        # danach geht das Spiel weiter: Tempo wieder frei, Bau kommt beim Mitspieler an
        self.assertEqual((h["speed"], c["speed"]), (1, 1), dump())
        self.assertIn("TRACK:1000,0-1000,800", c["summary"]["edges"], dump())
        self.assertEqual(h["summary"]["edges"], c["summary"]["edges"], dump())
        self.assertTrue(c["active"], dump())
        self.assertEqual(lobby["host_core"]["desyncs"], 0, dump())

    def test_determinism_test_detects_divergence(self):
        """Simulation des Mitspielers würfelt anders: Test schlägt fehl, danach
        bekommen alle wieder die Karte des Gastgebers."""
        h, c, lobby, dump = self.run_session("dettest_noise", 24)
        res = h["dettestResult"]
        self.assertIsNotNone(res, dump())
        self.assertFalse(res["ok"], dump())
        self.assertIn("NICHT gleich", res["text"])
        self.assertIn("Einwohner (Sims)", res["text"])
        self.assertTrue(res["rows"][0]["same"], "Startzustand ist gleich\n" + dump())
        self.assertTrue(any("Karten-Abgleich für alle (nach dem Determinismus-Test)" in e
                            for e in lobby["host_core"]["events"]), dump())
        self.assertEqual(c["reloads"], 3, dump())
        self.assertTrue(c["active"], dump())
        self.assertIn("TRACK:1000,0-1000,800", c["summary"]["edges"], dump())

    def test_step_lockstep(self):
        """Schritt-Lockstep: beide laden dieselbe Karte (auch der Gastgeber), dann
        rechnen beide im Takt des Gastgebers dieselben Simulationsschritte. Bauen
        geht weiter, die Tempo-Taste wird zum Wunsch an den Gastgeber, die
        exakten Prüfungen sind alle gleich."""
        h, c, lobby, dump = self.run_session("steps", 30)
        step = lobby["host_core"]["step"]
        self.assertTrue(h["stepOn"] and c["stepOn"], dump())
        self.assertEqual(step["phase"], "run", dump())
        self.assertGreater(min(h["maxTurn"], c["maxTurn"]), 30, dump())
        # beide haben genau einmal geladen: Mitspieler die Karte, Gastgeber dieselbe Karte
        self.assertEqual((h["reloads"], c["reloads"]), (1, 1), dump())
        # Bauen kommt an
        self.assertIn("TRACK:1000,0-1000,800", c["summary"]["edges"], dump())
        self.assertIn("station/rail/station.con@1000,800", h["summary"]["cons"], dump())
        self.assertEqual(h["summary"]["edges"], c["summary"]["edges"], dump())
        self.assertEqual(h["summary"]["cons"], c["summary"]["cons"], dump())
        # exakte Prüfungen: alle gleich, kein Desync
        self.assertGreaterEqual(step["stats"]["checks"], 2, dump())
        self.assertEqual(step["stats"]["checksOk"], step["stats"]["checks"], dump())
        self.assertEqual(lobby["host_core"]["desyncs"], 0, dump())
        # Tempo-Taste des Mitspielers -> Tempo 2 für alle, die Spiele stehen trotzdem still
        self.assertEqual(step["speed"], 2, dump())
        self.assertEqual((h["stepSpeed"], c["stepSpeed"]), (2, 2), dump())
        self.assertEqual((h["speed"], c["speed"]), (0, 0), dump())
        self.assertFalse(h.get("ranFree") or c.get("ranFree"), dump())
        self.assertIsNotNone(step["msPerStep"], dump())
        self.assertAlmostEqual(step["msPerStep"], 200.0, delta=1.0)
        # Kasse: Nachbauen kostet in der Testwelt anders – der Gastgeber gleicht sie an
        self.assertGreaterEqual(step["stats"].get("moneyFixes", 0), 1, dump())
        self.assertGreaterEqual(c["stats"].get("moneyFixes", 0), 1, dump())

    def test_step_lockstep_detects_divergence(self):
        """Schritt-Lockstep, aber die Simulation des Mitspielers würfelt: die
        exakte Prüfung erkennt das, alle laden die Karte neu (auch der Gastgeber)."""
        h, c, lobby, dump = self.run_session("steps_noise", 30)
        self.assertGreaterEqual(lobby["host_core"]["desyncs"], 1, dump())
        self.assertTrue(any("Desync bei Ben" in e for e in lobby["host_core"]["events"]), dump())
        self.assertGreaterEqual(h["reloads"], 2, dump())
        self.assertGreaterEqual(c["reloads"], 2, dump())

    def test_takt_lockstep(self):
        """Gleichtakt (wie OpenTTD): beide laden dieselbe Karte, dann laufen die
        Spiele frei im Tempo des Gastgebers. Bauen und Fahrzeuge kommen mit
        ihrem Spielzeitpunkt an und werden dann im GUI-Teil ausgeführt (mit
        Rückruf); der Simulationsteil misst, die exakten Prüfungen sind alle gleich."""
        h, c, lobby, dump = self.run_session("takt", 32)
        step = lobby["host_core"]["step"]
        self.assertEqual(step["style"], "takt", dump())
        self.assertTrue(h["stepOn"] and c["stepOn"], dump())
        # 0.5.30: der Gastgeber speichert nur, nur der Mitspieler lädt
        self.assertEqual((h["reloads"], c["reloads"]), (0, 1), dump())
        # flüssig: die Spiele laufen fast immer (nicht nur einzelne Schritte)
        for r in (h, c):
            self.assertGreater(r["taktFrames"], 100, dump())
            self.assertGreater(r["ranFree"] / r["taktFrames"], 0.6, dump())
            self.assertGreater(r["maxGt"], 10000, dump())
            self.assertTrue(r["taktStats"]["engineOk"], dump())
            self.assertFalse(r["taktStats"]["fallback"], dump())
            self.assertTrue(r["taktStats"]["gui"], dump())
        # Bauen und Fahrzeuge kommen an
        self.assertIn("TRACK:1000,0-1000,800", c["summary"]["edges"], dump())
        self.assertIn("station/rail/station.con@1000,800", h["summary"]["cons"], dump())
        self.assertEqual(h["summary"]["edges"], c["summary"]["edges"], dump())
        self.assertEqual(h["summary"]["cons"], c["summary"]["cons"], dump())
        self.assertEqual(len(h["summary"]["vehicles"]), len(c["summary"]["vehicles"]), dump())
        self.assertEqual(h["summary"]["lines"], c["summary"]["lines"], dump())
        self.assertGreaterEqual(h["noBuildZones"] or 0, 1, dump())
        self.assertGreaterEqual(c["noBuildZones"] or 0, 1, dump())
        # exakte Prüfungen: alle gleich, kein Desync, nichts zu spät
        self.assertGreaterEqual(step["stats"]["checks"], 1, dump())
        self.assertEqual(step["stats"]["checksOk"], step["stats"]["checks"], dump())
        self.assertEqual(lobby["host_core"]["desyncs"], 0, dump())
        self.assertEqual(h["taktStats"]["late"] + c["taktStats"]["late"], 0, dump())
        # Tempo-Taste des Mitspielers -> Tempo 2 für alle
        self.assertEqual(step["speed"], 2, dump())
        self.assertEqual((h["stepSpeed"], c["stepSpeed"]), (2, 2), dump())

    def test_takt_lockstep_detects_divergence(self):
        """Gleichtakt, aber die Simulation des Mitspielers würfelt: die exakte
        Prüfung erkennt das, der Mitspieler lädt die Karte neu."""
        h, c, lobby, dump = self.run_session("takt_noise", 32)
        self.assertGreaterEqual(lobby["host_core"]["desyncs"], 1, dump())
        self.assertTrue(any("Desync bei Ben" in e for e in lobby["host_core"]["events"]), dump())
        self.assertEqual(h["reloads"], 0, dump())          # 0.5.30: Gastgeber lädt nie neu
        self.assertGreaterEqual(c["reloads"], 2, dump())

    def run_session(self, mode, duration):
        # 0.5.25: Weichen nur Sims ab, gleicht die Bridge erst nach
        # MISMATCH_LIMIT_SLOW Prüfungen ab; die kurzen Läufe hier prüfen das
        # Erkennen, nicht die Geduld.
        import tpf3mp.core as core_mod
        # 0.5.27: ohne Neuladen bei reiner Simulations-Abweichung (DRIFT_RESYNC)
        old_slow, old_drift = core_mod.MISMATCH_LIMIT_SLOW, core_mod.DRIFT_RESYNC
        core_mod.MISMATCH_LIMIT_SLOW = core_mod.MISMATCH_LIMIT
        core_mod.DRIFT_RESYNC = True
        try:
            return self._run_session(mode, duration)
        finally:
            core_mod.MISMATCH_LIMIT_SLOW, core_mod.DRIFT_RESYNC = old_slow, old_drift

    def _run_session(self, mode, duration):
        tmp = tempfile.mkdtemp(prefix="lanmp_e2e_")
        dirs = {k: os.path.join(tmp, k) for k in ("host_ex", "host_save", "client_ex", "client_save")}
        for d in dirs.values():
            os.makedirs(d)
        out_host, out_client = os.path.join(tmp, "host.json"), os.path.join(tmp, "client.json")
        port, hweb, cweb = free_port(), free_port(), free_port()
        lobby = {}

        async def scenario():
            host = HostRuntime("Anna", dirs["host_ex"], dirs["host_save"], port=port, bind="127.0.0.1",
                               discovery_port=False, quiet=True, lobby=True, web_port=hweb,
                               step_mode=mode.startswith(("steps", "takt")),
                               step_style="takt" if mode.startswith("takt") else "runden")
            await host.start()
            client = ClientRuntime("Ben", dirs["client_ex"], dirs["client_save"], port=port, quiet=True,
                                   discovery_port=free_port(), web_port=cweb, auto_connect=False)
            client_task = asyncio.ensure_future(client.run())
            # Lobby über die Browser-Schnittstelle
            for _ in range(50):
                await asyncio.sleep(0.1)
                if client.web and client.web.server:
                    break
            st = await asyncio.to_thread(http, client.web.port, "connect", {"host": f"127.0.0.1:{port}"})
            for _ in range(50):
                await asyncio.sleep(0.1)
                if client.pid:
                    break
            # Mitspieler kann den Unternehmensnamen nicht ändern, der Gastgeber schon
            await asyncio.to_thread(http, client.web.port, "settings",
                                    {"company": "Ben Bus GmbH", "color": [0.2, 0.7, 0.3], "ready": True})
            await asyncio.to_thread(http, host.web.port, "settings", {"company": "Anna & Ben Logistik"})
            await asyncio.to_thread(http, client.web.port, "chat", {"text": "Bereit!"})
            await asyncio.sleep(0.5)
            lobby["before"] = await asyncio.to_thread(http, host.web.port, "state")
            lobby["html"] = await asyncio.to_thread(
                lambda: urllib.request.urlopen(f"http://127.0.0.1:{host.web.port}/", timeout=5).read())
            procs = []
            for role, ex, save, out in (("host", "host_ex", "host_save", out_host),
                                        ("client", "client_ex", "client_save", out_client)):
                procs.append(await asyncio.create_subprocess_exec(
                    LUA, "tests/lua/sim_player.lua", role, dirs[ex], dirs[save], out, str(duration), mode,
                    cwd=ROOT, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE))
            await asyncio.sleep(3)
            lobby["started"] = await asyncio.to_thread(http, host.web.port, "start", {})
            results = [await p.communicate() for p in procs]
            lobby["host_core"] = {"desyncs": host.core.desyncs, "events": list(host.core.events),
                                  "step": host.core.step_state()}
            lobby["client_state"] = client.web_state()
            client.stop_requested = True
            client_task.cancel()
            await host.stop()
            return results

        results = asyncio.run(scenario())
        for so, se in results:
            if se:
                print(se.decode(errors="replace"))
        with open(out_host) as f:
            h = json.load(f)
        with open(out_client) as f:
            c = json.load(f)

        def dump():
            extra = {k: v for k, v in lobby.items() if k != "html"}
            return json.dumps({"host": h, "client": c, "bridge": extra}, indent=1, ensure_ascii=False,
                              default=str)

        return h, c, lobby, dump

    def check_full(self, h, c, lobby, dump):
        # Lobby
        before = lobby["before"]
        self.assertFalse(before["started"])
        ben = [p for p in before["players"] if p["id"] == "p2"][0]
        self.assertEqual((ben["color"], ben["ready"], ben["state"]), ([0.2, 0.7, 0.3], True, "Lobby – bereit"))
        self.assertEqual(before["company"], "Anna & Ben Logistik")
        self.assertEqual(lobby["client_state"]["company"], "Anna & Ben Logistik")
        self.assertTrue(before["allReady"])
        self.assertEqual(before["chat"][-1]["text"], "Bereit!")
        self.assertIn(b"Spiel starten", lobby["html"])
        self.assertTrue(lobby["started"]["started"])

        # Beide Welten sind gleich
        self.assertTrue(c["active"], "Mitspieler wurde nicht synchron\n" + dump())
        self.assertEqual(h["summary"]["edges"], c["summary"]["edges"], dump())
        self.assertEqual(h["summary"]["cons"], c["summary"]["cons"], dump())
        self.assertEqual(h["summary"]["lines"], c["summary"]["lines"], dump())
        self.assertEqual(h["summary"]["vehicles"], c["summary"]["vehicles"], dump())

        # Inhalt: Bestand + Bau des Gastgebers + Bau des Mitspielers
        self.assertIn("TRACK:1000,0-1000,800", h["summary"]["edges"])
        self.assertIn("TRACK:1000,800-1500,800", h["summary"]["edges"])
        self.assertIn("station/rail/station.con@1000,800", h["summary"]["cons"])
        # Asset, Oberleitung, Signale/Wegpunkt, Gelände
        self.assertIn("asset/tree_group_large.con@300,300", c["summary"]["cons"], dump())
        self.assertIn("TRACK:0,0-1000,0+Oberleitung", c["summary"]["edges"], dump())
        self.assertEqual(len(h["summary"]["objects"]), 3, dump())
        self.assertEqual(h["summary"]["objects"], c["summary"]["objects"], dump())
        # Gelände des Gastgebers kam automatisch per Karten-Abgleich zum Mitspieler
        self.assertGreater(h["summary"]["terrainCells"], 0, dump())
        self.assertEqual(h["summary"]["terrainHash"], c["summary"]["terrainHash"], dump())
        self.assertEqual(h["terrainEvents"], 1, dump())
        self.assertTrue(any("Karten-Abgleich für alle (Gelände)" in e for e in lobby["host_core"]["events"]),
                        dump())
        # Gemeinsames Unternehmen: der Gastgeber hat den Bus des Mitspielers auf
        # seine Linie gesetzt – erlaubt, bei beiden gleich, nichts abgelehnt
        self.assertEqual(sorted(h["summary"]["vehicles"]),
                         ["client_bus.mdl/Host-Linie", "host_lok.mdl/Host-Linie"], dump())
        self.assertEqual(h["stats"]["rejected"] + c["stats"]["rejected"], 0, dump())
        self.assertEqual((h["vehicles"], c["vehicles"]), (2, 2), dump())
        self.assertEqual((h["company"], c["company"]), ("Anna & Ben Logistik", "Anna & Ben Logistik"), dump())
        # Anwesenheit: Gastgeber sieht den Mauszeiger des Mitspielers
        self.assertEqual(h["presence"]["p2"]["cursor"]["x"], 1200)
        # Zeit: Mitspieler läuft synchron zum Gastgeber
        self.assertGreater(c["syncRatio"], 0.7, dump())
        self.assertLess(abs(c["timediff"]), 2.0, dump())
        # Tempo-Wunsch des Mitspielers gilt für alle
        self.assertEqual(h["userSpeed"], 2, dump())
        # Desync wurde erkannt und automatisch behoben (genau einmal, kein Fehlalarm)
        self.assertIsNotNone(c["desyncInjected"], dump())
        self.assertEqual(lobby["host_core"]["desyncs"], 1, dump())
        self.assertEqual(c["resyncs"], 1, dump())
        # Laden: Spielstart, Gelände-Abgleich, Desync-Abgleich
        self.assertEqual(c["reloads"], 3, dump())
        self.assertEqual(h["stats"]["failed"] + c["stats"]["failed"], 0, dump())


if __name__ == "__main__":
    unittest.main()
