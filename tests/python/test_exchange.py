"""Austausch über den Userdata-Ordner: Lua-Tabellen lesen/schreiben und die
Umhüllung aus der probe-Datei der Mod übernehmen (Format von app.saveUserdata
ist in der TF3-Referenz nicht beschrieben)."""

import json
import os
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "bridge"))

from tpf3mp import luatable  # noqa: E402
from tpf3mp.exchange import Exchange  # noqa: E402
from tpf3mp.paths import find_save_dir  # noqa: E402


class LuaTableTest(unittest.TestCase):
    def test_parse_variants(self):
        text = ('-- Kommentar {nicht das}\nreturn {\n  json = "[1,\\"a\\\\\\"b\\"]",\n'
                "  n = 3, f = -1.5e2, ok = true, nix = nil,\n  [\"x y\"] = [==[lang]]text]==],\n"
                "  liste = { 1, 2, 'drei' }, ['k'] = 0x10,\n}\n")
        t = luatable.parse(text)
        self.assertEqual(json.loads(t["json"]), [1, 'a"b'])
        self.assertEqual((t["n"], t["f"], t["ok"], t["x y"], t["k"]), (3, -150.0, True, "lang]]text", 16))
        self.assertEqual(t["liste"], [1, 2, "drei"])
        self.assertEqual(luatable.wrapper(text)[0], "-- Kommentar {nicht das}\nreturn ")

    def test_lua51_q_format_and_roundtrip(self):
        # string.format("%q") von Lua 5.1 schreibt Zeilenumbrüche als "\" + Umbruch
        self.assertEqual(luatable.parse('return { s = "a\\\nb\\0c\\200" }')["s"],
                         "a\nb\x00c" + b"\x80".decode("utf-8", errors="replace"))
        value = {"json": '[{"t":"chat","text":"Grüße\\n\\"x\\""}]', "n": 2, "l": [1, "z"]}
        self.assertEqual(luatable.parse(luatable.dumps(value)), value)


class ExchangeTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="lanmp_ex_")

    def write(self, name, text, age=0):
        path = os.path.join(self.dir, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        if age:
            os.utime(path, (time.time() - age, time.time() - age))

    def test_wrapper_from_probe(self):
        # Angenommen, saveUserdata schriebe "data = { ... }" – die Bridge übernimmt das.
        self.write("probe.lua", 'data = {\n  lanmp = "probe",\n  json = "{\\"saveGames\\":[\\"karte\\"]}"\n}\n')
        ex = Exchange(self.dir)
        ex.deliver([{"t": "a"}, {"t": "b"}])
        self.assertEqual(ex.receive(), [])
        with open(os.path.join(self.dir, f"in_{ex.epoch}_1.lua"), encoding="utf-8") as f:
            text = f.read()
        self.assertTrue(text.startswith("data = {") and text.endswith("}\n"), text)
        self.assertEqual(json.loads(luatable.parse(text)["json"]), [{"t": "a"}, {"t": "b"}])
        with open(os.path.join(self.dir, "status.lua"), encoding="utf-8") as f:
            st = json.loads(luatable.parse(f.read())["json"])
        self.assertEqual((st["epoch"], st["inSeq"]), (ex.epoch, 1))
        self.assertEqual(ex.probe["saveGames"], ["karte"])

    def test_receive_order_and_half_written_files(self):
        self.write("probe.lua", "return { lanmp = \"probe\" }\n")
        ex = Exchange(self.dir)
        self.write("out_abc_2.lua", 'return { json = "[{\\"t\\":\\"zwei\\"}]" }')
        self.write("out_abc_1.lua", 'return { json = "[{\\"t\\":\\"eins\\"}]" }')
        self.write("out_abc_3.lua", 'return { json = "[{\\"t\\":\\"dr')   # wird noch geschrieben
        self.assertEqual([m["t"] for m in ex.receive()], ["eins", "zwei"])
        self.assertTrue(os.path.exists(os.path.join(self.dir, "out_abc_3.lua")))
        self.write("out_abc_3.lua", 'return { json = "[{\\"t\\":\\"dr', age=10)   # bleibt kaputt
        self.write("out_abc_4.lua", 'return { json = "[{\\"t\\":\\"vier\\"}]" }')
        self.assertEqual([m["t"] for m in ex.receive()], ["vier"])
        self.assertEqual(ex.errors, 1)

    def test_find_save_dir(self):
        save = os.path.join(self.dir, "save")
        os.makedirs(save)
        for n in ("karte.sav", "karte.sav.lua", "andere.sav"):
            self.write(os.path.join("save", n), "x")
        self.assertEqual(find_save_dir(self.dir, ["karte", "andere"]), save)
        self.assertIsNone(find_save_dir(self.dir, ["fehlt"]))


if __name__ == "__main__":
    unittest.main()
