"""tools/tf3_seedcheck.py an einer kleinen, selbst gebauten 64-Bit-EXE prüfen."""

import os
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "tools"))

import tf3_seedcheck as sc  # noqa: E402

TEXT, RDATA, PDATA = 0x1000, 0x2000, 0x3000
IAT = 0x2100


def call_iat(at):
    """call [rip+x] auf den IAT-Platz, an RVA at."""
    return b"\xff\x15" + struct.pack("<i", IAT - (at + 6))


def build_exe(stamp=0x12345678, with_stub=False):
    img = bytearray(0x4000)
    img[0:2] = b"MZ"
    struct.pack_into("<I", img, 0x3C, 0x40)
    img[0x40:0x44] = b"PE\0\0"
    nsec = 4 if with_stub else 3
    struct.pack_into("<HHIIIHH", img, 0x44, 0x8664, nsec, stamp, 0, 0, 240, 0x22)
    opt = 0x58
    struct.pack_into("<H", img, opt, 0x20B)
    struct.pack_into("<I", img, opt + 16, TEXT)
    struct.pack_into("<Q", img, opt + 24, 0x140000000)
    struct.pack_into("<I", img, opt + 108, 16)
    struct.pack_into("<II", img, opt + 112 + 8 * 1, RDATA, 40)
    struct.pack_into("<II", img, opt + 112 + 8 * 3, PDATA, 24)
    secs = [(b".text", TEXT, 0x60000020), (b".rdata", RDATA, 0x40000040), (b".pdata", PDATA, 0x40000040)]
    if with_stub:
        secs.append((b".bind", 0x3800, 0x60000020))
    for i, (name, va, flags) in enumerate(secs):
        base = opt + 240 + 40 * i
        size = 0x800 if name == b".bind" else 0x1000
        struct.pack_into("<8sIIII", img, base, name, size, va, size, va)
        struct.pack_into("<I", img, base + 36, flags)
    # Lockvogel: liest die Uhr, sonst nichts
    a = TEXT
    img[a:a + 15] = b"\x48\x83\xec\x28" + call_iat(a + 4) + b"\x48\x83\xc4\x28\xc3"
    # sieht aus wie Luas makeseed + luaS_hash
    b = TEXT + 0x40
    code = (call_iat(b) + b"\x83\xf0\x20" + b"\xc1\xe1\x05" + b"\xc1\xea\x02" + b"\xc1\xe1\x05" + b"\xc1\xea\x02"
            + b"\x48\x8d\x05\0\0\0\0" + b"\x48\x8d\x0d\0\0\0\0" + b"\xc3")
    img[b:b + len(code)] = code
    # Importe
    struct.pack_into("<IIIII", img, RDATA, 0x2080, 0, 0, 0x2040, IAT)
    dll = b"api-ms-win-crt-time-l1-1-0.dll\0"
    img[0x2040:0x2040 + len(dll)] = dll
    struct.pack_into("<Q", img, 0x2080, 0x20D0)
    struct.pack_into("<H", img, 0x20D0, 0)
    img[0x20D2:0x20DA] = b"_time64\0"
    struct.pack_into("<Q", img, IAT, 0x20D0)
    # .pdata
    struct.pack_into("<III", img, PDATA, TEXT, TEXT + 0x10, 0)
    struct.pack_into("<III", img, PDATA + 12, b, b + len(code), 0)
    return bytes(img)


class SeedCheckTest(unittest.TestCase):
    def analyse(self, data):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "TransportFever3.exe")
            with open(p, "wb") as f:
                f.write(data)
            text, res = sc.analyse(p)
            with open(p, "rb") as f:
                self.assertEqual(f.read(), data)                # nur lesen
            return text, res

    def test_finds_seed_function(self):
        text, res = self.analyse(build_exe())
        self.assertEqual(res["stamp"], 0x12345678)
        self.assertEqual(res["best"], TEXT + 0x40)
        self.assertEqual(len(res["candidates"]), 2)
        self.assertGreater(res["candidates"][0][1], res["candidates"][1][1])
        self.assertIn("_time64", text)
        self.assertIn("winhttp.dll importiert: nein", text)
        self.assertFalse(res["steamstub"])

    def test_fallback_without_time_import(self):
        data = bytearray(build_exe())
        data[0x20D2:0x20DA] = b"_other_\0"          # Uhrzeit nicht importiert
        text, res = self.analyse(bytes(data))
        self.assertIn("Ersatzsuche", text)
        self.assertEqual(res["best"], TEXT + 0x40)

    def test_warns_about_steamstub(self):
        text, res = self.analyse(build_exe(with_stub=True))
        self.assertTrue(res["steamstub"])
        self.assertIn("SteamStub", text)

    def test_no_exe(self):
        text, res = self.analyse(b"kein Programm" * 10)
        self.assertIsNone(res)
        self.assertIn("FEHLER", text)


if __name__ == "__main__":
    unittest.main()
