"""End-to-End: zwei echte Bridges (Gastgeber + Mitspieler, TCP über localhost)
und zwei simulierte Spieler (echte Mod-Logik in Lua mit simulierter Welt).

Geprüft wird der komplette Ablauf: Beitreten (Pause, Speichern, Übertragung,
Laden), gemeinsames Bauen, eigene Fahrzeuge/Linien je Firma, Eigentumsschutz,
Firmenkassen, Anwesenheit und Zeit-Synchronisation.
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

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "bridge"))

from tpf3mp.net import ClientRuntime, HostRuntime  # noqa: E402

LUA = shutil.which("lua5.1") or shutil.which("luajit") or shutil.which("lua")
DURATION = 22


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


@unittest.skipUnless(LUA, "Lua-Interpreter nicht installiert")
class EndToEndTest(unittest.TestCase):
    def test_two_players(self):
        tmp = tempfile.mkdtemp(prefix="lanmp_e2e_")
        dirs = {k: os.path.join(tmp, k) for k in ("host_ex", "host_save", "client_ex", "client_save")}
        for d in dirs.values():
            os.makedirs(d)
        out_host, out_client = os.path.join(tmp, "host.json"), os.path.join(tmp, "client.json")
        port = free_port()

        async def scenario():
            host = HostRuntime("Anna", dirs["host_ex"], dirs["host_save"], port=port, bind="127.0.0.1",
                               discovery_port=False, quiet=True)
            await host.start()
            client = ClientRuntime("Ben", dirs["client_ex"], dirs["client_save"], host="127.0.0.1",
                                   port=port, quiet=True)
            client_task = asyncio.ensure_future(client.run())
            procs = []
            for role, ex, save, out in (("host", "host_ex", "host_save", out_host),
                                        ("client", "client_ex", "client_save", out_client)):
                procs.append(await asyncio.create_subprocess_exec(
                    LUA, "tests/lua/sim_player.lua", role, dirs[ex], dirs[save], out, str(DURATION),
                    cwd=ROOT, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE))
            results = [await p.communicate() for p in procs]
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
            return json.dumps({"host": h, "client": c}, indent=1, ensure_ascii=False)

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
        # Eigene Firmen: je ein Fahrzeug auf der eigenen Linie
        self.assertEqual(sorted(h["summary"]["vehicles"]),
                         ["client_bus.mdl/Client-Linie", "host_lok.mdl/Host-Linie"], dump())
        self.assertEqual(h["owners"], {"p1": 1, "p2": 1})
        self.assertEqual(c["owners"], {"p1": 1, "p2": 1})
        # Eigentumsschutz hat gegriffen
        self.assertTrue(any("gehört p2" in w for w in h["warnings"]), dump())
        # Firmenkassen: Mitspieler hat für seinen Bau bezahlt, Anzeige beim Mitspieler
        self.assertGreater(h["ledger"]["p2"]["built"], 0, dump())
        # Gastgeber: Gleis (20.000) + Lok (200.000); Mitspieler: Bahnhof+Gleis+Bus beim Gastgeber angewendet
        self.assertEqual(h["ledger"]["p1"]["built"], 220000, dump())
        self.assertEqual(h["ledger"]["p2"]["built"], 160000, dump())
        self.assertEqual(sorted(c["ledger"].keys()), ["p1", "p2"])
        # Anwesenheit: Gastgeber sieht den Mauszeiger des Mitspielers
        self.assertEqual(h["presence"]["p2"]["cursor"]["x"], 1200)
        # Zeit: Mitspieler läuft synchron zum Gastgeber
        self.assertEqual(c["sync"], "synchron", dump())
        self.assertLess(abs(c["timediff"]), 2.0, dump())
        self.assertEqual(h["stats"]["failed"] + c["stats"]["failed"], 0, dump())


if __name__ == "__main__":
    unittest.main()
