"""Zweite Bridge auf demselben PC: verständliche Meldung statt Traceback.

Im Spiel gemeldet (0.5.11): OSError 10048 "nur jeweils einmal verwendet" beim
Start des Gastgebers, weil die Bridge in einem anderen Fenster schon lief."""

import asyncio
import os
import socket
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp.net import HostRuntime, PortBusy  # noqa: E402


class PortBusyTest(unittest.TestCase):
    def test_second_host_on_same_port(self):
        with tempfile.TemporaryDirectory() as d:
            blocker = socket.socket()
            blocker.bind(("127.0.0.1", 0))
            blocker.listen()
            port = blocker.getsockname()[1]
            ex = os.path.join(d, "lanmp")
            try:
                rt = HostRuntime("Anna", ex, None, port=port, bind="127.0.0.1", discovery_port=False, quiet=True)
                with self.assertRaises(PortBusy) as cm:
                    asyncio.run(rt.start())
                self.assertIn(str(port), str(cm.exception))
                self.assertIn("schon belegt", str(cm.exception))
                # der Austausch der laufenden Bridge bleibt unberührt
                self.assertFalse(any(n.startswith("status") for n in os.listdir(ex)))
            finally:
                blocker.close()


if __name__ == "__main__":
    unittest.main()
