"""Tests der Gastgeber-Logik (ohne Netzwerk)."""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp.core import (DETTEST_PLAN, HOST_PID, MISMATCH_LIMIT, REPAIR_DELAY, SAVE_NAME, STEP_STALL_RESEND,  # noqa: E402
                         STEP_STALL_SYNC, HostCore, compare_fingerprints, format_step_trace)


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


def to(deliveries, pid):
    return [m for p, m in deliveries if p == pid]


def types(deliveries, pid):
    return [m["t"] for m in to(deliveries, pid)]


class HostCoreTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock)

    def join_and_sync(self, name="Ben"):
        pid, out, err = self.core.join(name)
        self.assertIsNone(err)
        token = to(out, HOST_PID)[-1]["token"]
        self.clock.t += 5
        self.assertEqual(self.core.on_save_ready(self.clock.t), [pid])
        ready = to(self.core.sync_files_sent(pid), pid)[0]
        self.assertEqual(ready["token"], token)
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": token})
        return pid, out

    def test_join_pauses_host_and_requests_save(self):
        pid, out, _ = self.core.join("Ben")
        self.assertEqual(pid, "p2")
        host_types = types(out, HOST_PID)
        self.assertEqual(host_types[-2:], ["pause", "save_request"])
        self.assertEqual(to(out, HOST_PID)[-1]["name"], SAVE_NAME)
        self.assertIn("welcome", types(out, pid))

    def test_activation_unpauses_and_delivers_backlog(self):
        pid, out, _ = self.core.join("Ben")
        token = to(out, HOST_PID)[-1]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        # Gastgeber baut nach dem Speichern weiter (Spiel pausiert, Bauen geht trotzdem)
        self.clock.t += 1
        out = self.core.handle(HOST_PID, {"t": "op", "lseq": 1, "kind": "build", "data": {"edgesAdd": []}})
        self.assertEqual(out, [], "inaktive Spieler bekommen noch nichts")
        self.core.sync_files_sent(pid)
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": token})
        self.assertEqual(types(out, pid)[0], "op", "Rückstand wird nachgeliefert")
        self.assertIn({"t": "pause", "on": False}, to(out, HOST_PID))
        self.assertTrue(self.core.players[pid].active)

    def test_resync_delivers_own_ops_missing_from_save(self):
        pid, _ = self.join_and_sync()
        # Mitspieler baut; der Gastgeber führt es erst NACH dem Speichern aus
        out = self.core.handle(pid, {"t": "op", "lseq": 1, "inst": "c1", "kind": "build", "data": {"n": 1}})
        own_gseq = out[0][1]["gseq"]
        out = self.core.handle(HOST_PID, {"t": "resync_request", "reason": "Gelände"})
        token = to(out, HOST_PID)[-1]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(pid)
        saved = {"inst": "h1", "lseq": 0, "gseq": own_gseq - 1}     # Spielstand enthält die Aktion nicht
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": token, "saved": saved})
        ops = [m for m in to(out, pid) if m["t"] == "op"]
        self.assertEqual([m["gseq"] for m in ops], [own_gseq], "eigene Aktion wird nachgeliefert")
        # steckt sie im Spielstand, kommt sie nicht doppelt
        out = self.core.handle(HOST_PID, {"t": "resync_request"})
        token = to(out, HOST_PID)[-1]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(pid)
        saved = {"inst": "h1", "lseq": 0, "gseq": own_gseq}
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": token, "saved": saved})
        self.assertEqual([m for m in to(out, pid) if m["t"] == "op"], [])

    def test_ops_are_sequenced_and_relayed(self):
        pid, _ = self.join_and_sync()
        out = self.core.handle(pid, {"t": "op", "lseq": 1, "kind": "build", "data": {}})
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0][0], HOST_PID)
        self.assertEqual(out[0][1]["gseq"], 1)
        self.assertEqual(out[0][1]["from"], pid)
        out = self.core.handle(HOST_PID, {"t": "op", "lseq": 1, "kind": "build", "data": {}})
        self.assertEqual(out[0][0], pid)
        self.assertEqual(out[0][1]["gseq"], 2)

    def test_shared_company_everyone_may_change_everything(self):
        pid, _ = self.join_and_sync()
        for lseq, op in enumerate(("vehicle.setLine", "vehicle.config", "vehicle.rename", "vehicle.remove",
                                   "line.update", "line.remove"), start=1):
            out = self.core.handle(pid, {"t": "op", "lseq": lseq, "kind": "fleet",
                                         "data": {"op": op, "nid": "p1:v3"}})
            self.assertEqual(types(out, HOST_PID), ["op"], op)
            self.assertEqual(types(out, pid), [], op)

    def test_world_sync_all_players_periodically(self):
        core = HostCore("Anna", clock=self.clock, world_sync_minutes=30)
        self.core = core
        pid, _ = self.join_and_sync()
        self.assertEqual(core.tick(), [])
        self.clock.t += 29 * 60
        core.handle(pid, {"t": "presence"})       # die Mod meldet sich laufend (alle 0,2 s)
        self.assertEqual(core.tick(), [])
        self.clock.t += 2 * 60
        core.handle(pid, {"t": "presence"})
        out = core.tick()
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(core.players[pid].active)
        self.assertEqual(core.tick(), [], "kein zweiter Abgleich, solange einer läuft")

    def test_world_sync_off(self):
        core = HostCore("Anna", clock=self.clock, world_sync_minutes=0)
        self.core = core
        pid, _ = self.join_and_sync()
        self.clock.t += 10 * 3600
        core.handle(pid, {"t": "presence"})       # die Mod meldet sich laufend (alle 0,2 s)
        self.assertEqual(core.tick(), [])

    def test_resync_request_with_reason(self):
        pid, _ = self.join_and_sync()
        # Gastgeber hat Gelände geformt: alle Mitspieler bekommen die Karte
        out = self.core.handle(HOST_PID, {"t": "resync_request", "reason": "Gelände"})
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertTrue(any("Gelände" in m.get("text", "") for m in to(out, pid) if m["t"] == "info"))
        self.assertFalse(self.core.players[pid].active)

    def test_inactive_player_cannot_send_ops(self):
        pid, _, _ = self.core.join("Ben")
        out = self.core.handle(pid, {"t": "op", "lseq": 1, "kind": "build", "data": {}})
        self.assertEqual(types(out, pid), ["reject"])

    def test_host_only_messages(self):
        pid, _ = self.join_and_sync()
        self.assertEqual(self.core.handle(pid, {"t": "time", "gt": 5}), [])
        out = self.core.handle(HOST_PID, {"t": "time", "gt": 5, "speed": 1})
        self.assertEqual(types(out, pid), ["time"])

    def test_player_ids_are_stable_per_name(self):
        pid, _ = self.join_and_sync("Ben")
        self.core.leave(pid)
        core2 = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock)
        self.assertEqual(core2.join("Carla")[0], "p3")
        self.assertEqual(core2.join("Ben")[0], "p2")

    def test_duplicate_name_refused(self):
        self.core.join("Ben")
        pid, _, err = self.core.join("Ben")
        self.assertIsNone(pid)
        self.assertTrue(err)

    def test_reconnect_requires_new_sync(self):
        pid, _ = self.join_and_sync()
        self.core.leave(pid)
        _, out, _ = self.core.join("Ben")
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(self.core.players[pid].active)

    def test_host_reload_resyncs_clients(self):
        self.core.handle(HOST_PID, {"t": "hello"})
        pid, _ = self.join_and_sync()
        out = self.core.handle(HOST_PID, {"t": "hello"})
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(self.core.players[pid].active)

    def test_host_resends_save_request_after_menu(self):
        self.core.join("Ben")
        out = self.core.handle(HOST_PID, {"t": "hello"})
        self.assertIn("save_request", types(out, HOST_PID))

    def test_presence_and_chat_tagged_with_sender(self):
        pid, _ = self.join_and_sync()
        out = self.core.handle(pid, {"t": "presence", "cam": {"x": 1, "y": 2}})
        self.assertEqual(to(out, HOST_PID)[0]["from"], pid)
        out = self.core.handle(HOST_PID, {"t": "chat", "text": "Hallo"})
        self.assertEqual(to(out, pid)[0]["fromName"], "Anna")

    # Determinismus-Test ----------------------------------------------------------
    def start_dettest(self):
        """Bis zum Startsignal: Karte verteilen, Gastgeber lädt sie ebenfalls."""
        pid, _ = self.join_and_sync()
        out = self.core.handle(HOST_PID, {"t": "dettest_request"})
        req = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][-1]
        self.assertEqual(req["dettest"]["plan"], DETTEST_PLAN, "Auftrag kommt in den Spielstand")
        self.assertFalse(self.core.players[pid].active)
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(pid)
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": req["token"]})
        load = [m for m in to(out, HOST_PID) if m["t"] == "dettest_load"]
        self.assertEqual(len(load), 1, "Gastgeber lädt denselben Spielstand")
        self.assertEqual(load[0]["name"], SAVE_NAME)
        # Mod des Gastgebers startet nach dem Laden neu: kein Karten-Abgleich, sondern Start
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True})
        self.assertNotIn("save_request", types(out, HOST_PID))
        self.assertEqual(sorted(p for p, m in out if m["t"] == "dettest_run"), [HOST_PID, pid])
        return pid, [m for p, m in out if m["t"] == "dettest_run"][0]["id"]

    def report(self, test_id, pid, rnd, fp):
        return self.core.handle(pid, {"t": "dettest_result", "id": test_id, "round": rnd,
                                      "steps": sum(DETTEST_PLAN[:rnd]), "fp": fp})

    def test_dettest_passes_without_resync(self):
        pid, tid = self.start_dettest()
        out = []
        for rnd in range(len(DETTEST_PLAN) + 1):
            fp = {"gt": str(1000 + rnd), "persons": f"p{rnd}", "buildings": "?: nicht lesbar"}
            self.assertEqual(self.report(tid, HOST_PID, rnd, fp), [])
            out = self.report(tid, pid, rnd, dict(fp))
        done = [m for p, m in out if m["t"] == "dettest_done"]
        self.assertEqual(len(done), 2, "Ergebnis an alle")
        self.assertTrue(done[0]["ok"], done[0]["text"])
        self.assertIn("BESTANDEN", done[0]["text"])
        self.assertIn("Nicht messbar: Stadtgebäude", done[0]["text"])
        self.assertEqual([r["steps"] for r in done[0]["rows"]], [0, 10, 110, 1110])
        self.assertNotIn("save_request", types(out, HOST_PID), "gleiche Welten: kein neuer Abgleich")
        self.assertIsNone(self.core.dettest)
        self.assertTrue(self.core.dettest_last["ok"])

    def test_dettest_detects_divergence_and_resyncs(self):
        pid, tid = self.start_dettest()
        out = []
        for rnd in range(len(DETTEST_PLAN) + 1):
            self.report(tid, HOST_PID, rnd, {"gt": str(rnd), "persons": "a", "vehicles": "v"})
            out = self.report(tid, pid, rnd, {"gt": str(rnd), "persons": "a" if rnd < 2 else "b", "vehicles": "v"})
        done = [m for p, m in out if m["t"] == "dettest_done"][0]
        self.assertFalse(done["ok"])
        self.assertIn("nach 110 Schritten", done["text"])
        self.assertIn("Einwohner (Sims)", done["text"])
        self.assertIn("save_request", types(out, HOST_PID), "verschiedene Welten: Karte neu verteilen")
        self.assertTrue(any("nach dem Determinismus-Test" in e for e in self.core.events))

    def test_dettest_command_without_effect(self):
        pid, tid = self.start_dettest()
        out = []
        for rnd in range(len(DETTEST_PLAN) + 1):
            self.report(tid, HOST_PID, rnd, {"gt": "5"})
            out = self.report(tid, pid, rnd, {"gt": "5"})
        done = [m for p, m in out if m["t"] == "dettest_done"][0]
        self.assertFalse(done["ok"])
        self.assertIn("nicht weitergerechnet", done["text"])

    def test_dettest_error_and_timeout(self):
        pid, tid = self.start_dettest()
        out = self.core.handle(pid, {"t": "dettest_result", "id": tid, "round": 1,
                                     "err": "Simulationsschritte: Befehl nicht verfügbar"})
        done = [m for p, m in out if m["t"] == "dettest_done"][0]
        self.assertIn("abgebrochen", done["text"])
        self.assertIn("nicht verfügbar", done["text"])
        # danach wird die Karte neu verteilt; ist der Mitspieler wieder da: Zeitüberschreitung beim Laden
        req = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][-1]
        self.assertNotIn("dettest", req)
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(pid)
        self.core.handle(pid, {"t": "hello", "active": True, "token": req["token"]})
        out = self.core.handle(HOST_PID, {"t": "dettest_request"})
        req = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][-1]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(pid)
        self.core.handle(pid, {"t": "hello", "active": True, "token": req["token"]})
        self.assertEqual(self.core.dettest["phase"], "hostload")
        self.assertEqual(self.core.tick(), [])
        self.clock.t += 10 * 60
        out = self.core.tick()
        done = [m for p, m in out if m["t"] == "dettest_done"][0]
        self.assertIn("Zeitüberschreitung", done["text"])

    def test_dettest_refused(self):
        out = self.core.handle(HOST_PID, {"t": "dettest_request"})
        self.assertIn("kein Mitspieler", to(out, HOST_PID)[0]["text"])
        pid, _ = self.join_and_sync()
        self.assertEqual(self.core.handle(pid, {"t": "dettest_request"}), [], "nur der Gastgeber startet den Test")
        self.core.handle(HOST_PID, {"t": "dettest_request"})
        out = self.core.handle(HOST_PID, {"t": "dettest_request"})
        self.assertIn("läuft bereits", to(out, HOST_PID)[0]["text"])
        # Mitspieler geht: Test wird abgebrochen
        self.core.leave(pid)
        self.assertIsNone(self.core.dettest)
        self.assertIn("verlassen", self.core.dettest_last["text"])




def fingerprint(slot, edges=10, vpos=None, oh=5):
    return {"t": "sync_check", "slot": slot, "gt": slot * 20.0,
            "infra": {"edges": edges, "ex": 100.0, "ey": 50.0, "ez": 0.0, "eh": 1, "cons": 2, "cx": 0, "cy": 0,
                      "ch": 2, "objs": 3, "oh": oh},
            "fleet": {"vehicles": 4, "vh": 9, "lines": 1, "lh": 7},
            "vpos": vpos or {"p1:v1": [0, 0]}}



class ModLivenessTest(unittest.TestCase):
    """Bridge und Lobby zeigen, ob die Mod im Spiel wirklich verbunden ist –
    das lässt sich auch allein, ohne Mitspieler, prüfen."""

    def setUp(self):
        self.clock = Clock()
        self.lines = []
        self.core = HostCore("Anna", clock=self.clock, on_log=self.lines.append, bridge_version="0.5.5")

    def host(self):
        return next(p for p in self.core.player_list() if p["id"] == HOST_PID)

    def test_missing_until_hello(self):
        self.assertEqual(self.host()["mod"], "fehlt")
        self.core.handle(HOST_PID, {"t": "hello", "modVersion": "0.5.5", "active": True})
        self.assertEqual(self.host()["mod"], "verbunden")
        self.assertEqual(self.host()["modVersion"], "0.5.5")
        self.assertTrue(any("Mod von Anna verbunden (Mod 0.5.5)" in line for line in self.lines))
        self.assertFalse(any("Achtung" in line for line in self.lines))

    def test_silence_and_return(self):
        self.core.handle(HOST_PID, {"t": "hello", "modVersion": "0.5.5"})
        for _ in range(5):
            self.clock.t += 2
            self.core.handle(HOST_PID, {"t": "presence"})
            self.core.tick()
        self.assertEqual(self.host()["mod"], "verbunden")
        self.clock.t += 11
        self.core.tick()
        self.core.tick()
        self.assertEqual(self.host()["mod"], "getrennt")
        self.assertEqual(sum("antwortet nicht mehr" in line for line in self.lines), 1)
        self.core.handle(HOST_PID, {"t": "presence"})
        self.assertEqual(self.host()["mod"], "verbunden")
        self.assertTrue(any("wieder verbunden" in line for line in self.lines))

    def test_version_mismatch_is_reported(self):
        self.core.handle(HOST_PID, {"t": "hello", "modVersion": "0.5.3"})
        self.assertTrue(any("Achtung: Mod 0.5.3 und Bridge 0.5.5" in line for line in self.lines))

    def test_lobby_messages_do_not_count(self):
        pid, _, _ = self.core.join("Ben")
        self.core.handle(pid, {"t": "chat", "text": "hallo"})
        ben = next(p for p in self.core.player_list() if p["id"] == pid)
        self.assertEqual(ben["mod"], "fehlt")
        self.core.handle(pid, {"t": "hello", "modVersion": "0.5.5"})
        ben = next(p for p in self.core.player_list() if p["id"] == pid)
        self.assertEqual(ben["mod"], "verbunden")


class LobbyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock,
                             lobby=True)

    def test_join_in_lobby_does_not_sync(self):
        pid, out, _ = self.core.join("Ben")
        self.assertNotIn("save_request", types(out, HOST_PID))
        welcome = to(out, pid)[0]
        self.assertEqual(welcome["t"], "welcome")
        self.assertFalse(welcome["started"])
        self.assertEqual(self.core.players[pid].state(), "Lobby")

    def test_settings_ready_and_start(self):
        pid, _, _ = self.core.join("Ben")
        self.assertFalse(self.core.all_ready())
        out = self.core.handle(pid, {"t": "lobby", "company": "Ben Bahn AG", "color": [0, 0, 1], "ready": True})
        plist = to(out, pid)[0]["players"]
        ben = [p for p in plist if p["id"] == pid][0]
        self.assertNotIn("company", ben, "keine eigene Firma je Spieler")
        self.assertEqual(self.core.company, "Anna & Co.", "Mitspieler können den Unternehmensnamen nicht ändern")
        self.assertEqual(ben["color"], [0.0, 0.0, 1.0])
        out = self.core.set_company("Anna & Ben Logistik")
        self.assertEqual(to(out, pid)[0]["company"], "Anna & Ben Logistik")
        self.assertTrue(ben["ready"])
        self.assertTrue(self.core.all_ready())
        # Nur der Gastgeber darf starten
        self.assertEqual(self.core.handle(pid, {"t": "start_game"}), [])
        out = self.core.handle(HOST_PID, {"t": "start_game"})
        self.assertTrue(self.core.started)
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertIn("pause", types(out, HOST_PID))
        # Einstellungen bleiben dauerhaft
        core2 = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock, lobby=True)
        pid2, out2, _ = core2.join("Ben")
        self.assertEqual(core2.players[pid2].color, [0.0, 0.0, 1.0])
        self.assertEqual(core2.company, "Anna & Ben Logistik")
        self.assertEqual(to(out2, pid2)[0]["company"], "Anna & Ben Logistik")

    def test_drop_in_after_start(self):
        self.core.start_game()
        pid, out, _ = self.core.join("Carla")
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertTrue(to(out, pid)[0]["started"])

    def test_different_default_colors(self):
        p2, _, _ = self.core.join("Ben")
        p3, _, _ = self.core.join("Carla")
        colors = [p.color for p in self.core.players.values()]
        self.assertEqual(len({tuple(c) for c in colors}), 3)


class DesyncTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock)
        self.pid, _ = HostCoreTest.join_and_sync(self)

    # join_and_sync braucht assert-Methoden – DesyncTest ist ein TestCase
    def test_matching_fingerprints(self):
        self.core.handle(HOST_PID, fingerprint(3))
        out = self.core.handle(self.pid, fingerprint(3, vpos={"p1:v1": [30, 40]}))
        st = to(out, self.pid)[0]
        self.assertEqual(st["t"], "sync_status")
        self.assertTrue(st["ok"])
        self.assertAlmostEqual(st["drift"], 50)

    def test_order_independent(self):
        out = self.core.handle(self.pid, fingerprint(4))
        self.assertEqual(out, [])
        out = self.core.handle(HOST_PID, fingerprint(4))
        self.assertTrue(to(out, self.pid)[0]["ok"])

    def test_desync_triggers_resync(self):
        for i in range(MISMATCH_LIMIT):
            self.core.handle(HOST_PID, fingerprint(10 + i))
            out = self.core.handle(self.pid, fingerprint(10 + i, edges=9))
        st = [m for m in to(out, self.pid) if m["t"] == "sync_status"][0]
        self.assertTrue(st["desync"])
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(self.core.players[self.pid].active)
        self.assertEqual(self.core.desyncs, 1)

    def test_single_mismatch_tolerated(self):
        self.core.handle(HOST_PID, fingerprint(1))
        out = self.core.handle(self.pid, fingerprint(1, oh=6))
        self.assertFalse(to(out, self.pid)[0]["ok"])
        self.core.handle(HOST_PID, fingerprint(2))
        out = self.core.handle(self.pid, fingerprint(2))
        self.assertTrue(to(out, self.pid)[0]["ok"])
        self.assertTrue(self.core.players[self.pid].active)

    def test_ops_in_flight_are_not_a_desync(self):
        out = self.core.handle(HOST_PID, {"t": "op", "lseq": 1, "kind": "build", "data": {}})
        g = out[0][1]["gseq"]
        self.core.handle(HOST_PID, fingerprint(7, edges=11))
        # Mitspieler hat den Bau noch nicht ausgeführt -> kein Vergleich
        out = self.core.handle(self.pid, fingerprint(7, edges=10) | {"applied": g - 1})
        self.assertEqual(out, [])
        # Beim nächsten Takt ist er ausgeführt -> Vergleich
        self.core.handle(HOST_PID, fingerprint(8, edges=11))
        out = self.core.handle(self.pid, fingerprint(8, edges=11) | {"applied": g})
        self.assertTrue(to(out, self.pid)[0]["ok"])
        # Eigener Bau des Mitspielers, den der Gastgeber noch nicht hat
        out = self.core.handle(self.pid, {"t": "op", "lseq": 1, "kind": "build", "data": {}})
        g2 = out[0][1]["gseq"]
        self.core.handle(HOST_PID, fingerprint(9, edges=11) | {"applied": g2 - 1})
        out = self.core.handle(self.pid, fingerprint(9, edges=12) | {"applied": g})
        self.assertEqual(out, [])

    def test_vehicle_drift(self):
        same, reason, drift = compare_fingerprints(fingerprint(1), fingerprint(1, vpos={"p1:v1": [1000, 0]}))
        self.assertFalse(same)
        self.assertIn("Fahrzeuge", reason)

    def test_ack_and_speed_relayed_to_host(self):
        out = self.core.handle(self.pid, {"t": "ack", "gt": 12.5})
        m = to(out, HOST_PID)[0]
        self.assertEqual((m["t"], m["from"], m["gt"]), ("ack", self.pid, 12.5))
        out = self.core.handle(self.pid, {"t": "speed_request", "speed": 2})
        self.assertEqual(to(out, HOST_PID)[0]["fromName"], "Ben")
        self.assertEqual(self.core.handle(HOST_PID, {"t": "ack", "gt": 1}), [])

    def test_unknown_op(self):
        # Gelände ist keine Operation: es kommt per Karten-Abgleich (kein Befehl für einzelne Höhen)
        out = self.core.handle(self.pid, {"t": "op", "lseq": 1, "kind": "terrain", "data": {}})
        self.assertEqual(types(out, self.pid), ["reject"])


if __name__ == "__main__":
    unittest.main()


class TaktTest(unittest.TestCase):
    """Gleichtakt (Standard): die Spiele laufen frei, der Gastgeber vergibt
    Grenzen in Spielzeit; Aktionen tragen ihren Spielzeitpunkt."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock,
                             lobby=True, step_mode=True, host_reload=True)

    def start(self):
        ben = self.core.join("Ben")[0]
        out = self.core.start_game()
        token = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][0]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.step_host_load()
        self.core.sync_files_sent(ben)
        self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token,
                                          "saved": {"inst": "h0", "lseq": 0, "gseq": 0}})
        starts = [m for p, m in out if m["t"] == "step_start"]
        self.assertEqual(len(starts), 2)
        self.start_msg = starts[0]
        return ben, starts[0]["e"]

    def pos(self, pid, e, gt, **kw):
        return self.core.handle(pid, dict({"t": "tpos", "e": e, "gt": gt}, **kw))

    def grants(self, dt=0.05):
        self.clock.t += dt
        return {p: m for p, m in self.core.tick() if m["t"] == "grant"}

    def test_start_says_takt_with_parameters(self):
        _ben, e = self.start()
        m = self.start_msg
        self.assertEqual(m["style"], "takt")
        self.assertEqual(m["checkMs"], 15000)
        # 1x, Schritt 200 ms: anhalten 450 ms vor der Grenze, weiter ab 650 ms
        self.assertEqual((m["m"], m["r"], m["busy"], m["lead"], m["step"]), (450, 650, 600, 2300, 200))
        self.assertEqual(self.core.step_state()["style"], "takt")

    def test_no_grant_until_everyone_reports_then_slowest_plus_lead(self):
        ben, e = self.start()
        self.pos(HOST_PID, e, 10000)
        self.assertEqual(self.grants(), {})
        self.assertIn("Ben", self.core.step_state()["waiting"])
        self.pos(ben, e, 9600)
        g = self.grants()
        self.assertEqual((g[HOST_PID]["g"], g[ben]["g"]), (11900, 11900))
        self.assertEqual((g[ben]["m"], g[ben]["r"], g[ben]["e"]), (450, 650, e))
        # unverändert: erst nach einer Sekunde wieder
        self.assertEqual(self.grants(), {})
        # Ben holt auf: Grenze steigt (ab r/2)
        self.pos(ben, e, 10000)
        self.assertEqual(self.grants()[HOST_PID]["g"], 12300)
        self.assertEqual(set(self.grants(1.0)), {HOST_PID, ben})

    def test_others_stay_behind_the_one_who_builds(self):
        ben, e = self.start()
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 9000, busy=True)
        g = self.grants()
        self.assertEqual(g[HOST_PID]["g"], 9000 - 600)
        self.assertEqual(g[HOST_PID]["why"], "bleibt hinter Ben")
        self.assertEqual(g[ben]["g"], 9000 + 2300)
        self.assertEqual(self.core.step_state()["takt"]["leader"], ben)
        # Anna baut jetzt auch: Ben bleibt bauend, solange er als "baut" gemeldet ist
        self.pos(HOST_PID, e, 10000, busy=True)
        self.grants()
        self.assertEqual(self.core.step_state()["takt"]["leader"], ben)
        # Ben meldet sich nicht mehr als "baut": jetzt ist Anna dran
        self.clock.t += 0.5
        self.pos(HOST_PID, e, 10000, busy=True)
        self.pos(ben, e, 9200)
        g = self.grants()
        self.assertEqual(self.core.step_state()["takt"]["leader"], HOST_PID)
        self.assertEqual(g[ben]["g"], 10000 - 600)
        self.assertEqual(g[ben]["why"], "bleibt hinter Anna")

    def test_hold_marks_the_area_and_the_op_runs_at_its_time(self):
        ben, e = self.start()
        self.pos(HOST_PID, e, 9000)
        self.pos(ben, e, 10100)
        self.grants()
        area = {"x": 1, "y": 2, "r": 300}
        # Bauzeitpunkt aus dem Spiel (timeBuilt) etwas früher als Bens Spielzeit jetzt
        out = self.core.handle(ben, {"t": "step_hold", "e": e, "gt": 9400, "area": area})
        self.assertEqual(to(out, HOST_PID), [{"t": "zone", "from": ben, "area": area}])
        g = self.grants()
        self.assertEqual(g[HOST_PID]["g"], 9200)           # 9400 - 1 Schritt
        self.assertEqual(g[HOST_PID]["why"], "Ben baut gerade")
        self.assertEqual(self.core.step_state()["takt"]["leader"], ben)
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "e": e, "gtm": 9400})
        op = to(out, HOST_PID)[0]
        self.assertEqual((op["at"], op["e"]), (9400, e))
        self.assertEqual(self.core.step["holds"], {})
        # ohne Zeitpunkt (alte Mod): kurz nach dem Schnellsten
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "e": e})
        self.assertEqual(to(out, HOST_PID)[0]["at"], 9000 + 200)

    def test_failed_apply_resyncs_the_map_after_a_short_delay(self):
        # 0.5.24: kann ein Mitspieler einen Bau nicht übernehmen, wird die Karte
        # kurz danach abgeglichen (der Fingerabdruck sieht fehlende Kanten nicht)
        ben, e = self.start()
        self.core.handle(ben, {"t": "applyResult", "gseq": 7, "ok": False, "err": "Unknown exception"})
        self.clock.t += REPAIR_DELAY - 1
        self.assertNotIn("step_pause", [m["t"] for _p, m in self.core.tick()])
        # ein zweiter Fehlschlag verschiebt nichts und löst keinen zweiten Abgleich aus
        self.core.handle(ben, {"t": "applyResult", "gseq": 8, "ok": False, "err": "Unknown exception"})
        self.clock.t += 1.5
        out = self.core.tick()
        pauses = [m for _p, m in out if m["t"] == "step_pause"]
        self.assertEqual(len(pauses), 2)
        self.assertIn("#7", pauses[0]["reason"])
        self.assertIsNone(self.core.repair_due)
        self.clock.t += 30
        self.assertNotIn("step_pause", [m["t"] for _p, m in self.core.tick()])

    def test_apply_result_debug_lines_are_logged(self):
        ben, _e = self.start()
        lines = []
        self.core.on_log = lines.append
        self.core.handle(ben, {"t": "applyResult", "gseq": 3, "ok": False, "err": "x",
                               "dbg": ["[lanmp-bau] Variante 1/9", "[lanmp-bau]   Erstellen scheitert: Unknown exception"]})
        joined = "\n".join(lines)
        self.assertIn("Ben: [lanmp-bau] Variante 1/9", joined)
        self.assertIn("Erstellen scheitert", joined)

    def test_late_op_skips_the_checks_in_between(self):
        ben, e = self.start()
        fp = {"gt": "15.000", "money": "5", "persons": "7"}

        def check(n, persons):
            self.core.handle(HOST_PID, {"t": "step_check", "e": e, "n": n, "fp": fp})
            return self.core.handle(ben, {"t": "step_check", "e": e, "n": n, "fp": dict(fp, persons=persons)})

        self.core.handle(HOST_PID, {"t": "tlate", "e": e, "gseq": 4, "at": 14000, "gt": 15400})
        self.assertEqual(self.core.step_stats["late"], 1)
        self.assertEqual(check(15000, "8"), [])                # liegt im Fenster: zählt nicht
        self.assertEqual(self.core.step_stats["checks"], 0)
        out = check(30000, "7")
        self.assertTrue(to(out, ben)[0]["ok"])
        self.assertEqual(self.core.step_stats["checksOk"], 1)
        out = check(45000, "8")
        self.assertFalse(to(out, ben)[0]["ok"])
        self.assertTrue(any("Prüfung bei Spielzeit 45 s bei Ben anders" in ev for ev in self.core.events))

    def test_quiet_late_skips_check_without_counting_or_money_fix(self):
        """0.5.18: der GUI-Teil führt eine fremde Aktion kurz nach ihrem
        Zeitpunkt aus; lag eine Prüfung dazwischen, zählt sie still nicht (auch
        keine Kassen-Angleichung, die Aktion bucht ja gleich noch)."""
        ben, e = self.start()
        fp = {"gt": "15.000", "money": "5000", "persons": "7"}
        self.core.handle(ben, {"t": "tlate", "e": e, "gseq": 4, "at": 14900, "gt": 15100, "quiet": True})
        self.assertEqual(self.core.step_stats["late"], 0)
        self.assertEqual(self.core.step_stats["lateQuiet"], 1)
        self.core.handle(HOST_PID, {"t": "step_check", "e": e, "n": 15000, "fp": fp})
        out = self.core.handle(ben, {"t": "step_check", "e": e, "n": 15000, "fp": dict(fp, money="9000")})
        self.assertEqual(out, [])
        self.assertEqual(self.core.step_stats["checks"], 0)
        self.assertFalse(any("weicht ab" in ev for ev in self.core.events))

    def test_stalled_player_gets_start_again_then_sync(self):
        ben, e = self.start()
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 5000)               # dürfte bis 7300 laufen, kommt aber nicht voran
        self.grants()
        self.clock.t += STEP_STALL_RESEND + 0.5
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 5000)
        out = self.core.tick()
        again = [m for p, m in out if p == ben and m["t"] == "step_start"]
        self.assertEqual(len(again), 1)
        self.assertTrue(again[0].get("again"))
        self.assertEqual(again[0]["e"], e)
        self.clock.t += STEP_STALL_SYNC
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 5000)
        self.core.tick()
        self.assertEqual(self.core.step_phase, "sync")

    def test_pause_is_not_a_stall(self):
        ben, e = self.start()
        self.core.handle(ben, {"t": "speed_request", "speed": 0})
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 5000)
        for _ in range(5):
            self.clock.t += STEP_STALL_SYNC / 4
            self.core.tick()
        self.assertEqual(self.core.step_phase, "run")

    def test_trace_and_report_lines(self):
        ben, e = self.start()
        self.pos(HOST_PID, e, 10000)
        self.pos(ben, e, 9000, busy=True)
        self.grants()
        line = self.core._takt_report_line(self.clock())
        self.assertIn("Gleichtakt (Tempo 1x", line)
        self.assertIn("Ben (p2) 9.0 s", line)
        self.assertIn("bauend: Ben", line)
        txt = format_step_trace("Ben (p2)", {"style": "takt", "e": e, "speed": 1, "stepSpeed": 1, "takt": {
            "gtm": 9000, "grant": 11300, "held": True, "why": "bleibt hinter Anna", "engineOk": True,
            "sent": 1, "pending": 0, "applied": 3, "late": 0, "checks": 2, "stepMs": 200, "holds": 4}})
        self.assertIn("Spielzeit 9.0 s, Grenze 11.3 s", txt)
        self.assertIn("WARTET (bleibt hinter Anna)", txt)
        self.assertIn("Simulationsteil bereit", txt)

    def test_style_can_be_switched_to_rounds(self):
        _ben, e = self.start()
        out = self.core.set_step_style("runden")
        self.assertEqual(self.core.step_style, "runden")
        self.assertEqual(self.core.step_phase, "sync")      # neuer Anfang mit derselben Karte
        self.assertTrue(out)


class HostKeepsTest(unittest.TestCase):
    """0.5.30: Beim Abgleich speichert der Gastgeber nur, nur Mitspieler laden."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock,
                             lobby=True, step_mode=True)

    def test_host_saves_only_and_gets_no_own_backlog(self):
        ben = self.core.join("Ben")[0]
        out = self.core.start_game()
        req = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][0]
        self.assertTrue(req.get("hostKeeps"))
        token = req["token"]
        # Gastgeber baut nach dem Speichern noch etwas (steckt nicht im Spielstand)
        self.core.handle(HOST_PID, {"t": "op", "kind": "build", "data": {}, "inst": "h1", "lseq": 4})
        self.clock.t += 5
        self.assertEqual(self.core.on_save_ready(self.clock.t), [ben])
        self.assertEqual(self.core.step_host_load(), [], "Gastgeber lädt nicht")
        out = self.core.handle(HOST_PID, {"t": "saved", "ok": True, "name": SAVE_NAME,
                                          "sync": {"inst": "h1", "lseq": 3, "gseq": 0}})
        self.assertNotIn("step_load", types(out, HOST_PID))
        self.core.sync_files_sent(ben)
        out = self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        self.assertEqual(self.core.step_phase, "run")
        self.assertNotIn("step_load", types(out, HOST_PID))
        self.assertEqual(types(out, HOST_PID), ["step_start"] + [t for t in types(out, HOST_PID)[1:]])
        self.assertNotIn("op", types(out, HOST_PID), "eigene Aktion hat der Gastgeber schon")
        self.assertIn("op", types(out, ben), "Ben holt die Aktion nach")

    def test_player_who_left_the_game_is_shown_and_gets_the_map_back(self):
        ben = self.core.join("Ben")[0]
        p = self.core.players[ben]
        p.active, p.sync_token = True, None
        self.core.started, self.core.step_phase = True, "run"
        self.core.handle(ben, {"t": "presence"})
        self.clock.t += 25
        out = self.core.tick()
        self.assertFalse(p.active)
        self.assertIn("Spiel verlassen", p.state())
        self.assertTrue(any("verlassen" in m.get("text", "") for m in to(out, HOST_PID) if m["t"] == "info"))
        out = self.core.handle(ben, {"t": "hello", "active": False})
        self.assertIn("save_request", types(out, HOST_PID), "zurück: Karte wird übertragen")
        self.assertFalse(p.left_game)

    def joined_and_running(self):
        """Ben hat per Abgleich die Karte geladen (sync_token bleibt stehen) – Gleichtakt läuft."""
        ben = self.core.join("Ben")[0]
        out = self.core.start_game()
        token = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][0]["token"]
        self.core.handle(ben, {"t": "presence"})
        self.clock.t += 2
        self.core.on_save_ready(self.clock.t)
        self.core.handle(HOST_PID, {"t": "saved", "ok": True, "name": SAVE_NAME,
                                    "sync": {"inst": "h1", "lseq": 3, "gseq": 0}})
        self.core.sync_files_sent(ben)
        self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        self.assertEqual(self.core.step_phase, "run")
        return ben

    def test_crashed_player_after_sync_is_detected_and_gets_no_map(self):
        """0.5.33 (Protokoll 0.5.32): Absturz des Beitretenden – vorher blieb er
        „im Spiel“, nach 30 s kam ein Abgleich und die Karte ging an ihn."""
        ben = self.joined_and_running()
        p = self.core.players[ben]
        self.assertIsNotNone(p.sync_token)          # bleibt nach dem Laden stehen
        out = []
        for _ in range(40):                          # 40 s: nur der Gastgeber meldet sich
            self.clock.t += 1
            self.core.handle(HOST_PID, {"t": "presence"})
            out += self.core.tick()
        self.assertTrue(p.left_game)
        self.assertFalse(p.active)
        self.assertIn("Spiel verlassen", p.state())
        self.assertEqual(self.core.step_phase, "run", "kein Abgleich für alle")
        self.assertNotIn("save_request", types(out, HOST_PID))
        self.assertEqual(self.core.waiting_for_save(), [])
        self.assertNotIn(ben, self.core._step_participants())
        # Zurück im Spiel: Karte wird geholt
        out = self.core.handle(ben, {"t": "hello", "active": False})
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(p.left_game)

    def test_crash_while_waiting_for_map_drops_player_from_sync(self):
        ben = self.joined_and_running()
        p = self.core.players[ben]
        self.core.handle(ben, {"t": "presence"})
        self.core.sync_all("Test")
        self.assertEqual(self.core.step_phase, "sync")
        out = []
        for _ in range(25):                          # Ben schweigt, bevor die Karte da ist
            self.clock.t += 1
            self.core.handle(HOST_PID, {"t": "presence"})
            out += self.core.tick()
        self.assertTrue(p.left_game)
        self.assertEqual(self.core.waiting_for_save(), [], "Karte wird nicht mehr an ihn geschickt")
        self.assertNotEqual(self.core.step_phase, "sync")

    def test_loading_player_may_stay_silent_longer(self):
        ben = self.joined_and_running()
        p = self.core.players[ben]
        self.core.handle(ben, {"t": "presence"})
        self.core.sync_all("Test")
        self.clock.t += 2
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(ben)
        for _ in range(120):                         # lädt 2 min – das ist normal
            self.clock.t += 1
            self.core.tick()
        self.assertFalse(p.left_game)
        self.clock.t += 300
        self.core.tick()
        self.assertTrue(p.left_game)


class StepLockstepTest(unittest.TestCase):
    """Schritt-Lockstep: Abgleich mit Neuladen beim Gastgeber, Runden, Aktionen
    an Rundengrenzen, exakte Prüfung, Tempo."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.clock = Clock()
        # Vorlauf 1: jede Runde erst nach allen Bestätigungen (genau prüfbar)
        self.core = HostCore("Anna", players_file=os.path.join(self.tmp, "players.json"), clock=self.clock,
                             lobby=True, step_mode=True, host_reload=True, step_window=1, step_style="runden")

    def start_with(self, *names):
        """Lobby -> Start -> alle laden die Karte -> Gastgeber lädt sie auch -> Runden."""
        pids = [self.core.join(n)[0] for n in names]
        out = self.core.start_game()
        reqs = [m for m in to(out, HOST_PID) if m["t"] == "save_request"]
        self.assertEqual(len(reqs), len(pids))
        self.assertTrue(all(r.get("stepMode") for r in reqs))
        token = reqs[0]["token"]
        self.assertTrue(all(r["token"] == token for r in reqs), "ein Token für alle")
        self.assertNotIn("pause", types(out, HOST_PID))     # im Schritt-Lockstep steht das Spiel ohnehin
        self.clock.t += 5
        self.assertEqual(sorted(self.core.on_save_ready(self.clock.t)), sorted(pids))
        # Gastgeber lädt sofort mit – nicht erst, wenn alle fertig sind
        self.assertEqual(self.core.step_host_load(), [(HOST_PID, {"t": "step_load", "name": SAVE_NAME,
                                                                  "token": token})])
        self.assertEqual(self.core.step_host_load(), [], "nur einmal")
        out = []
        for pid in pids:
            self.core.sync_files_sent(pid)
            out = self.core.handle(pid, {"t": "hello", "active": True, "token": token})
        self.assertNotIn("step_load", types(out, HOST_PID))
        self.assertEqual(self.core.step_phase, "hostload")
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token,
                                          "saved": {"inst": "h0", "lseq": 0, "gseq": 0}})
        self.assertEqual(self.core.step_phase, "run")
        starts = [m for p, m in out if m["t"] == "step_start"]
        self.assertEqual(len(starts), 1 + len(pids))
        return pids, starts[0]["e"]

    def turn(self):
        self.clock.t += 0.25
        out = self.core.tick()
        return [m for _p, m in out if m["t"] == "turn"]

    def done(self, pid, epoch, n, **kw):
        return self.core.handle(pid, dict({"t": "turn_done", "e": epoch, "n": n}, **kw))

    def test_start_reloads_everyone_and_begins_turns(self):
        (ben,), e = self.start_with("Ben")
        turns = self.turn()
        self.assertEqual(len(turns), 2)          # Gastgeber und Ben
        self.assertEqual((turns[0]["n"], turns[0]["e"]), (1, e))
        # Fenster 1: keine neue Runde, solange nicht alle Runde 1 gerechnet haben
        self.assertEqual(self.turn(), [])
        self.done(HOST_PID, e, 1)
        self.assertEqual(self.turn(), [])
        self.assertEqual(self.core.step_state()["waiting"], "Ben")
        self.done(ben, e, 1)
        self.assertEqual(self.turn()[0]["n"], 2)

    def test_stalled_player_gets_turns_again_then_sync(self):
        # Im Spiel (0.5.11): Runden blieben bei 19 stehen, "wartet auf drago", für immer
        (ben,), e = self.start_with("Ben")
        self.turn()
        self.done(HOST_PID, e, 1)
        resent = []
        for _ in range(28):                       # 7 s: einmal erneut schicken
            self.clock.t += 0.25
            self.core.handle(ben, {"t": "presence"})   # Spiel läuft noch, nur die Runde hängt
            resent += [m for p, m in self.core.tick() if p == ben and m["t"] == "turn"]
        self.assertEqual([m["n"] for m in resent], [1])
        self.assertEqual(self.core.step_phase, "run")
        out = []
        for _ in range(110):                      # gut 30 s: Abgleich statt ewig warten
            self.clock.t += 0.25
            self.core.handle(ben, {"t": "presence"})
            out += self.core.tick()
        self.assertIn("step_pause", types(out, ben))
        self.assertEqual(self.core.step_phase, "sync")
        self.assertEqual(self.core.step_stats["stalls"], 1)

    def test_same_name_as_host_gets_a_number(self):
        # beide PCs mit demselben Windows-Benutzernamen: "wartet auf drago" – welcher?
        pid = self.core.join("Anna")[0]
        self.assertEqual(self.core.players[pid].name, "Anna (2)")
        self.assertNotEqual(pid, HOST_PID)
        self.assertEqual(self.core.players[HOST_PID].name, "Anna")

    def test_repeated_turn_done_heals_a_lost_one(self):
        (ben,), e = self.start_with("Ben")
        self.turn()
        self.done(HOST_PID, e, 1)
        self.done(ben, e, 1, again=True)          # erste Meldung verloren, Wiederholung kommt an
        self.assertEqual(self.turn()[0]["n"], 2)
        self.assertEqual(self.core.step_stats["lostDone"], 1)
        self.done(ben, e, 1, again=True)          # doppelt: nichts passiert
        self.assertEqual(self.core.step_stats["lostDone"], 1)

    def test_window_two_runs_ahead(self):
        self.core.step_window = 2
        (ben,), e = self.start_with("Ben")
        self.assertEqual(self.turn()[0]["n"], 1)
        self.assertEqual(self.turn()[0]["n"], 2, "zweite Runde, ohne auf die erste zu warten")
        self.assertEqual(self.turn(), [], "nicht mehr als 2 voraus")
        self.done(HOST_PID, e, 1)
        self.done(ben, e, 1)
        self.assertEqual(self.turn()[0]["n"], 3)
        self.assertEqual(self.core.step_state()["window"], 2)

    def test_console_shows_where_everyone_stands(self):
        lines = []
        self.core.on_trace = lines.append
        (ben,), e = self.start_with("Ben")
        self.turn()
        self.done(HOST_PID, e, 1)
        for _ in range(12):
            self.turn()
        self.assertTrue(any("Runde 1" in l and "wartet auf: Ben" in l for l in lines), lines)
        self.core.handle(ben, {"t": "step_trace", "e": e, "done": 0, "issued": 1, "turnsWaiting": 1,
                               "stepping": 7.5, "current": False, "queue": 0, "dirty": 0, "speed": 0,
                               "stepSpeed": 1, "gt": 12.0, "inRead": 4, "inSeq": 4, "outSeq": 9})
        self.assertIn("RECHNET seit 7.5 s", lines[-1])
        self.assertIn("Ben (p2)", lines[-1])
        self.assertEqual(self.core.events and [ev for ev in self.core.events if "RECHNET" in str(ev)], [],
                         "nicht im Lobby-Protokoll")

    def test_pause_is_not_a_stall(self):
        (ben,), e = self.start_with("Ben")
        self.turn()
        self.done(HOST_PID, e, 1)
        self.done(ben, e, 1)
        self.core.handle(ben, {"t": "speed_request", "speed": 0})
        for _ in range(200):                      # 50 s Pause
            self.clock.t += 0.25
            self.core.handle(ben, {"t": "presence"})   # auch pausiert meldet sich die Mod
            self.core.handle(HOST_PID, {"t": "presence"})
            self.assertEqual(self.core.tick(), [])
        self.core.handle(ben, {"t": "speed_request", "speed": 1})
        self.assertEqual(self.turn()[0]["n"], 2)
        self.assertEqual(self.core.step_phase, "run")

    def test_player_without_turns_triggers_sync(self):
        (ben,), e = self.start_with("Ben")
        out = self.core.handle(ben, {"t": "step_unknown", "e": e, "n": 3, "have": "keine"})
        self.assertIn("step_pause", types(out, ben))
        # Diagnose der Mod landet im Protokoll
        logs = []
        self.core.on_log = logs.append
        (ben,), e = self.start_with_again(ben)
        self.core.handle(ben, {"t": "step_wait", "e": e, "n": 4, "secs": 5, "what": "Befehl ohne Rückmeldung"})
        self.assertTrue(any("Befehl ohne Rückmeldung" in line for line in logs))

    def start_with_again(self, ben):
        """Laufender Abgleich -> alle laden -> neue Runden."""
        token = self.core.step_token
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.step_host_load()
        self.core.sync_files_sent(ben)
        self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token,
                                          "saved": {"inst": "h0", "lseq": 0, "gseq": 0}})
        self.assertEqual(self.core.step_phase, "run")
        return (ben,), [m for p, m in out if m["t"] == "step_start"][0]["e"]

    def test_host_loading_first_waits_for_the_others(self):
        ben = self.core.join("Ben")[0]
        out = self.core.start_game()
        token = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][0]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.step_host_load()
        # Gastgeber ist schneller fertig: wartet, keine Runden
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token,
                                          "saved": {"inst": "h0", "lseq": 0, "gseq": 0}})
        self.assertEqual(self.core.step_phase, "sync")
        self.assertNotIn("step_start", types(out, HOST_PID))
        self.assertNotIn("save_request", types(out, HOST_PID), "kein neues Speichern")
        self.core.sync_files_sent(ben)
        out = self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        self.assertEqual(self.core.step_phase, "run")
        self.assertIn("step_start", types(out, ben))
        self.assertNotIn("step_load", types(out, HOST_PID))

    def test_without_save_signal_host_loads_after_the_others(self):
        ben = self.core.join("Ben")[0]
        out = self.core.start_game()
        token = [m for m in to(out, HOST_PID) if m["t"] == "save_request"][0]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(ben)
        out = self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        self.assertIn("step_load", types(out, HOST_PID))
        self.assertEqual(self.core.step_phase, "hostload")
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token, "saved": None})
        self.assertEqual(self.core.step_phase, "run")

    def test_no_periodic_world_sync_in_step_mode(self):
        core = HostCore("Anna", players_file=os.path.join(self.tmp, "p2.json"), clock=self.clock,
                        lobby=True, step_mode=True, host_reload=True, world_sync_minutes=1, step_style="runden")
        self.core = core
        (ben,), _e = self.start_with("Ben")
        self.clock.t += 3600
        out = core.tick()
        self.assertNotIn("save_request", types(out, HOST_PID))
        self.assertEqual(core.step_phase, "run")

    def test_host_alone_starts_without_reload(self):
        out = self.core.start_game()
        self.assertEqual(self.core.step_phase, "run")
        self.assertIn("step_start", types(out, HOST_PID))
        self.assertNotIn("step_load", types(out, HOST_PID))

    def test_ops_get_a_boundary_and_late_ones_are_counted(self):
        (ben,), e = self.start_with("Ben")
        self.turn()
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "bnd": 1, "e": e})
        op = to(out, HOST_PID)[0]
        self.assertEqual((op["at"], op["e"]), (1, e))
        self.assertEqual(self.core.step_stats["late"], 0)
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "bnd": 0, "e": e})
        self.assertEqual(to(out, HOST_PID)[0]["at"], 1)
        self.assertEqual(self.core.step_stats["late"], 1)

    def test_hold_stops_turns_until_the_op_arrives(self):
        (ben,), e = self.start_with("Ben")
        self.turn()
        self.done(HOST_PID, e, 1)
        self.done(ben, e, 1)
        self.core.handle(ben, {"t": "step_hold", "e": e, "bnd": 1})
        self.assertEqual(self.turn(), [])
        self.assertIn("Ben", self.core.step_state()["waiting"])
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "bnd": 1, "e": e})
        self.assertEqual(to(out, HOST_PID)[0]["at"], 1)     # exakt an Bens Grenze
        self.assertEqual(self.turn()[0]["n"], 2)
        # Freigabe ohne Aktion und Zeitüberschreitung
        self.done(HOST_PID, e, 2)
        self.done(ben, e, 2)
        self.core.handle(ben, {"t": "step_hold", "e": e, "bnd": 2})
        self.core.handle(ben, {"t": "step_release", "e": e})
        self.assertEqual(self.turn()[0]["n"], 3)
        self.done(HOST_PID, e, 3)
        self.done(ben, e, 3)
        self.core.handle(ben, {"t": "step_hold", "e": e, "bnd": 3})
        self.clock.t += 3
        self.assertEqual(self.turn()[0]["n"], 4)

    def test_exact_check_and_resync_of_everyone(self):
        (ben,), e = self.start_with("Ben")
        fp = {"gt": "1000", "money": "5", "vehicles": "1/2", "persons": "3#1/7"}
        infra = {"edges": 3, "cons": 1}

        def check(n, fp_ben, money="5"):
            self.core.handle(HOST_PID, {"t": "step_check", "e": e, "n": n, "fp": fp, "infra": infra})
            return self.core.handle(ben, {"t": "step_check", "e": e, "n": n, "fp": dict(fp_ben, money=money),
                                          "infra": infra})

        out = check(25, fp, money="7")               # nur die Kasse: kein Neuabgleich
        self.assertTrue(to(out, ben)[0]["ok"])
        self.assertEqual(self.core.step_stats["softDiff"], ["Kasse"])
        out = check(50, dict(fp, persons="3#1/8"))
        self.assertFalse(to(out, ben)[0]["ok"])
        self.assertEqual(self.core.step_phase, "run")
        # 0.5.27: Standard – reine Simulations-Abweichung lädt nie neu
        n = 75
        for i in range(10):
            out = check(n, dict(fp, persons="3#1/%d" % (20 + i), buildings="x%d" % i))
            self.assertFalse(to(out, ben)[0]["ok"])
            n += 25
        self.assertEqual(self.core.desyncs, 0)
        self.assertEqual(self.core.step_phase, "run")
        self.assertGreaterEqual(self.core.step_stats["drift"], 10)
        # mit abweichung_neuladen = an: wie 0.5.25
        self.core.drift_resync = True
        self.core.step["mismatch"][ben] = 1
        # 0.5.25: nur Sims weichen ab – Neuabgleich erst nach MISMATCH_LIMIT_SLOW Prüfungen
        from tpf3mp.core import MISMATCH_LIMIT_SLOW
        for i in range(MISMATCH_LIMIT_SLOW - 2):
            out = check(n, dict(fp, persons="3#1/%d" % (9 + i)))
            self.assertEqual(self.core.desyncs, 0)
            self.assertEqual(self.core.step_phase, "run")
            n += 25
        out = check(n, dict(fp, persons="3#1/99"))
        self.assertEqual(self.core.desyncs, 1)
        self.assertEqual(self.core.step_phase, "sync")
        self.assertIn("step_pause", types(out, HOST_PID))
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertTrue(any("Desync bei Ben" in ev for ev in self.core.events))

    def test_host_corrects_the_money(self):
        (ben,), e = self.start_with("Ben")
        fp = {"gt": "1000", "money": "5000.0"}

        def check(n, money, pending=None):
            self.core.handle(HOST_PID, {"t": "step_check", "e": e, "n": n, "fp": fp})
            msg = {"t": "step_check", "e": e, "n": n, "fp": dict(fp, money=money)}
            if pending is not None:
                msg["moneyPending"] = pending
            return [m for m in to(self.core.handle(ben, msg), ben) if m["t"] == "money_fix"]

        self.assertEqual(check(25, "4700.0"), [{"t": "money_fix", "e": e, "n": 25, "amount": 300}])
        # Buchung noch unterwegs: nicht doppelt
        self.assertEqual(check(50, "4700.0", pending=300), [])
        self.assertEqual(check(75, "5000.0"), [])
        self.assertEqual(check(100, "5200.0")[0]["amount"], -200)
        self.assertEqual(self.core.step_stats["moneyFixes"], 2)
        self.assertEqual(self.core.desyncs, 0)
        # Nicht lesbare Kasse: keine Buchung
        self.assertEqual(check(125, "?: Fehler"), [])
        # eine Seite meldet Kasse 0 (Lesefehler im Spiel gesehen): nicht den
        # ganzen Betrag buchen
        self.assertEqual(check(150, "0"), [])
        self.assertEqual(self.core.step_stats["moneyUnread"], 1)

    def test_det_flags_go_into_the_save(self):
        core = HostCore("Anna", players_file=os.path.join(self.tmp, "p3.json"), clock=self.clock,
                        lobby=True, step_mode=True, host_reload=True, det_order=True, step_style="runden")
        core.join("Ben")
        req = [m for m in to(core.start_game(), HOST_PID) if m["t"] == "save_request"][0]
        self.assertEqual(req["det"], {"random": True, "order": True, "towns": True})

    def test_check_skipped_while_a_late_op_is_only_at_the_builder(self):
        (ben,), e = self.start_with("Ben")
        for _ in range(3):
            self.turn()
            n = self.core.step["turn"]
            self.done(HOST_PID, e, n)
            self.done(ben, e, n)
        self.core.handle(ben, {"t": "op", "kind": "build", "data": {}, "bnd": 1, "e": e})   # at = 3
        self.core.handle(HOST_PID, {"t": "step_check", "e": e, "n": 2, "fp": {"gt": "1"}})
        self.core.handle(ben, {"t": "step_check", "e": e, "n": 2, "fp": {"gt": "1"}, "infra": {"edges": 9}})
        self.assertEqual(self.core.step_stats["checks"], 0)

    def test_speed_request_from_anyone(self):
        (ben,), e = self.start_with("Ben")
        out = self.core.handle(ben, {"t": "speed_request", "speed": 2})
        self.assertEqual(self.core.step_speed, 2)
        self.assertEqual(to(out, HOST_PID)[0], {"t": "step_speed", "speed": 2, "by": "Ben"})
        self.assertEqual(self.turn()[0]["speed"], 2)
        self.core.handle(HOST_PID, {"t": "speed_request", "speed": 0})
        self.assertEqual(self.turn(), [])            # Pause: keine Runden

    def test_join_during_play_resyncs_everyone_and_host_reloads(self):
        (ben,), e = self.start_with("Ben")
        pid, out, _ = self.core.join("Cara")
        self.assertEqual(self.core.step_phase, "sync")
        self.assertFalse(self.core.players[ben].active)
        reqs = [m for m in to(out, HOST_PID) if m["t"] == "save_request"]
        self.assertEqual(len(reqs), 2)
        # während des Abgleichs: Aktionen von Mitspielern werden abgelehnt
        token = reqs[0]["token"]
        self.clock.t += 5
        self.core.on_save_ready(self.clock.t)
        self.core.sync_files_sent(ben)
        self.core.handle(ben, {"t": "hello", "active": True, "token": token})
        out = self.core.handle(ben, {"t": "op", "kind": "build", "data": {}})
        self.assertEqual(types(out, ben), ["reject"])
        self.core.sync_files_sent(pid)
        out = self.core.handle(pid, {"t": "hello", "active": True, "token": token})
        self.assertIn("step_load", types(out, HOST_PID))
        # Gastgeber baute nach dem Speichern: geht nach dem Laden an ALLE (auch an ihn)
        self.core.handle(HOST_PID, {"t": "op", "kind": "build", "data": {"x": 1}, "inst": "h1", "lseq": 5})
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": token,
                                          "saved": {"inst": "h1", "lseq": 4, "gseq": 0}})
        for who in (HOST_PID, ben, pid):
            got = to(out, who)
            ops = [m for m in got if m["t"] == "op"]
            self.assertEqual(len(ops), 1, who)
            self.assertEqual((ops[0]["at"], ops[0]["all"]), (0, True))
            self.assertLess(got.index(ops[0]), [m["t"] for m in got].index("step_start"))

    def test_host_reload_during_play_resyncs_everyone(self):
        (ben,), e = self.start_with("Ben")
        out = self.core.handle(HOST_PID, {"t": "hello", "active": True, "token": "anders"})
        self.assertEqual(self.core.step_phase, "sync")
        self.assertIn("save_request", types(out, HOST_PID))

    def test_toggle_during_play(self):
        core = HostCore("Anna", players_file=os.path.join(self.tmp, "p2.json"), clock=self.clock, lobby=True,
                        step_style="runden")
        ben = core.join("Ben")[0]
        out = core.start_game()
        token = to(out, HOST_PID)[-1]["token"]
        self.clock.t += 5
        core.on_save_ready(self.clock.t)
        core.sync_files_sent(ben)
        core.handle(ben, {"t": "hello", "active": True, "token": token})
        self.assertTrue(core.players[ben].active)
        out = core.set_step_mode(True)
        self.assertEqual(core.step_phase, "sync")
        self.assertIn({"t": "step_mode", "on": True, "speed": 1, "style": "runden"}, to(out, ben))
        self.assertTrue(to(out, ben)[-1].get("stepMode"))       # Spielerliste trägt den Modus
        out = core.set_step_mode(False)
        self.assertIsNone(core.step_phase)
        self.assertIn("save_request", types(out, HOST_PID))     # Ben lud gerade: normaler Abgleich
        self.assertIn("pause", types(out, HOST_PID))

    def test_dettest_refused_in_step_mode(self):
        self.start_with("Ben")
        out = self.core.handle(HOST_PID, {"t": "dettest_request"})
        self.assertIn("Schritt-Lockstep", to(out, HOST_PID)[0]["text"])

    def test_measures_step_length_from_host(self):
        (ben,), e = self.start_with("Ben")
        for i in range(1, 8):
            self.done(HOST_PID, e, i, gt=100.0 + i * 0.5, total=i * 2)
        self.assertAlmostEqual(self.core.step_ms, 250.0)
