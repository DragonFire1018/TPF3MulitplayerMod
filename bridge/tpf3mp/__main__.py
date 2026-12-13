"""Kommandozeile der LAN-Bridge.

    python -m tpf3mp host --name Anna
    python -m tpf3mp join --name Ben                 (Gastgeber automatisch suchen)
    python -m tpf3mp join --name Ben --host 192.168.1.20
"""

import argparse
import asyncio
import os
import sys

from . import DEFAULT_PORT, __version__
from . import paths
from .net import ClientRuntime, HostRuntime


def resolve_dirs(args, cfg):
    mod_dir = args.mod_dir or cfg.get("mod_dir") or paths.find_mod_dir()
    save_dir = args.save_dir or cfg.get("save_dir") or paths.find_save_dir()
    problems = []
    if not mod_dir or not os.path.isfile(os.path.join(mod_dir, "mod.lua")):
        problems.append("Mod-Ordner nicht gefunden. Bitte mit --mod-dir angeben, z.B.\n"
                        r'   --mod-dir "C:\Program Files (x86)\Steam\userdata\<ID>\3493540\local\mods\lan_multiplayer_1"')
    if not save_dir or not os.path.isdir(save_dir):
        problems.append("Spielstand-Ordner nicht gefunden. Bitte mit --save-dir angeben, z.B.\n"
                        r'   --save-dir "C:\Program Files (x86)\Steam\userdata\<ID>\3493540\local\save"')
    return mod_dir, save_dir, problems


def main(argv=None):
    ap = argparse.ArgumentParser(prog="tpf3mp", description="LAN-Bridge für Transport Fever 3 – LAN Multiplayer")
    ap.add_argument("--version", action="version", version=__version__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, helptext in (("host", "Sitzung eröffnen (Gastgeber)"), ("join", "Sitzung beitreten")):
        p = sub.add_parser(name, help=helptext)
        p.add_argument("--name", help="Dein Spielername (bestimmt deine Firma)")
        p.add_argument("--mod-dir", help="Ordner der Mod (…/mods/lan_multiplayer_1)")
        p.add_argument("--save-dir", help="Spielstand-Ordner von Transport Fever 3")
        p.add_argument("--port", type=int, default=DEFAULT_PORT)
        if name == "join":
            p.add_argument("--host", help="IP des Gastgebers (sonst automatische Suche im LAN)")
    args = ap.parse_args(argv)

    cfg = paths.load_config()
    mod_dir, save_dir, problems = resolve_dirs(args, cfg)
    if problems:
        for pr in problems:
            print("FEHLER: " + pr)
        return 2
    name = args.name or cfg.get("name") or os.environ.get("USERNAME") or os.environ.get("USER") or "Spieler"
    cfg.update(mod_dir=mod_dir, save_dir=save_dir, name=name)
    paths.save_config(cfg)

    exchange_dir = os.path.join(mod_dir, "exchange")
    print(f"TPF3 LAN-Multiplayer Bridge {__version__}")
    print(f"  Spieler:      {name}")
    print(f"  Mod:          {mod_dir}")
    print(f"  Spielstände:  {save_dir}")
    print("  Beenden mit Strg+C\n")

    async def run_host():
        rt = HostRuntime(name, exchange_dir, save_dir, port=args.port)
        await rt.start()
        try:
            await rt.stopped.wait()
        finally:
            await rt.stop()

    async def run_join():
        rt = ClientRuntime(name, exchange_dir, save_dir, host=args.host, port=args.port)
        await rt.run()

    try:
        asyncio.run(run_host() if args.cmd == "host" else run_join())
    except KeyboardInterrupt:
        print("\nBridge beendet.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
