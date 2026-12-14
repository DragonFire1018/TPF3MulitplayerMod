"""Tests der Gastgeber-Logik (ohne Netzwerk)."""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp.core import (DETTEST_PLAN, HOST_PID, MISMATCH_LIMIT, SAVE_NAME, HostCore,  # noqa: E402
                         compare_fingerprints)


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
        self.assertEqual(core.tick(), [])
        self.clock.t += 2 * 60
        out = core.tick()
        self.assertIn("save_request", types(out, HOST_PID))
        self.assertFalse(core.players[pid].active)
        self.assertEqual(core.tick(), [], "kein zweiter Abgleich, solange einer läuft")

    def test_world_sync_off(self):
        core = HostCore("Anna", clock=self.clock, world_sync_minutes=0)
        self.core = core
        self.join_and_sync()
        self.clock.t += 10 * 3600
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
