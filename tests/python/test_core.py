"""Tests der Gastgeber-Logik (ohne Netzwerk)."""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp.core import HOST_PID, SAVE_NAME, HostCore  # noqa: E402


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
        self.assertEqual(types(out, HOST_PID), ["pause", "save_request"])
        self.assertEqual(to(out, HOST_PID)[1]["name"], SAVE_NAME)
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

    def test_foreign_vehicle_change_is_rejected(self):
        pid, _ = self.join_and_sync()
        out = self.core.handle(pid, {"t": "op", "lseq": 7, "kind": "fleet",
                                     "data": {"op": "vehicle.setLine", "nid": "p1:v3"}})
        self.assertEqual(types(out, pid), ["reject"])
        self.assertEqual(to(out, pid)[0]["lseq"], 7)
        out = self.core.handle(pid, {"t": "op", "lseq": 8, "kind": "fleet",
                                     "data": {"op": "vehicle.setLine", "nid": "p2:v1"}})
        self.assertEqual(types(out, HOST_PID), ["op"])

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


if __name__ == "__main__":
    unittest.main()
