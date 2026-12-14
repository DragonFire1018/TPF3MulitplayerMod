"""Kommandozeile der LAN-Bridge.

    python -m tpf3mp host --name Anna                (öffnet die Lobby im Browser)
    python -m tpf3mp join --name Ben                 (Spiel in der Browser-Lobby auswählen)
    python -m tpf3mp join --name Ben --host 192.168.1.20
    python -m tpf3mp host --name Anna --no-lobby     (ohne Lobby, Beitritt jederzeit)
"""

import argparse
import asyncio
import os
import sys
import webbrowser

from . import DEFAULT_PORT, __version__
from . import paths
from .net import DEFAULT_WEB_PORT, ClientRuntime, HostRuntime


def resolve_dirs(args, cfg):
    userdata = args.userdata or paths.find_userdata_dir() or cfg.get("userdata")
    save_dir = args.save_dir or cfg.get("save_dir")
    problems = []
    if not userdata or not os.path.isdir(userdata):
        problems.append("TF3-Userdata-Ordner nicht gefunden. Bitte mit --userdata angeben, z.B.\n"
                        r'   --userdata "C:\Program Files (x86)\Steam\userdata\<ID>\3493540\local"' "\n"
                        "   (Die Mod zeigt den Ordner im Fenster \"LAN Multiplayer\" an.)")
    if save_dir and not os.path.isdir(save_dir):
        problems.append(f"Spielstand-Ordner {save_dir} existiert nicht.")
    return userdata, save_dir, problems


def main(argv=None):
    ap = argparse.ArgumentParser(prog="tpf3mp", description="LAN-Bridge für Transport Fever 3 – LAN Multiplayer")
    ap.add_argument("--version", action="version", version=__version__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, helptext in (("host", "Sitzung eröffnen (Gastgeber)"), ("join", "Sitzung beitreten")):
        p = sub.add_parser(name, help=helptext)
        p.add_argument("--name", help="Dein Spielername")
        p.add_argument("--userdata", help="Userdata-Ordner von Transport Fever 3 (app.getUserDataFolder())")
        p.add_argument("--save-dir", help="Spielstand-Ordner (sonst automatisch über die Spielstandnamen gesucht)")
        p.add_argument("--port", type=int, default=DEFAULT_PORT)
        p.add_argument("--web-port", type=int, default=DEFAULT_WEB_PORT,
                       help="Port der Browser-Lobby auf diesem Rechner (0 = keine Browser-Lobby)")
        p.add_argument("--no-browser", action="store_true", help="Lobby nicht automatisch im Browser öffnen")
        if name == "join":
            p.add_argument("--host", help="IP des Gastgebers (sonst Auswahl in der Lobby bzw. automatische Suche)")
        else:
            p.add_argument("--no-lobby", action="store_true",
                           help="Ohne Lobby: das Spiel läuft sofort, Mitspieler steigen direkt ein")
            p.add_argument("--world-sync", type=float, default=30, metavar="MINUTEN",
                           help="Alle MINUTEN bekommen die Mitspieler die Karte neu, damit Gelände, Einwohner, "
                                "Städte und Fracht wieder exakt gleich sind (Standard 30, 0 = aus)")
    args = ap.parse_args(argv)

    cfg = paths.load_config()
    userdata, save_dir, problems = resolve_dirs(args, cfg)
    if problems:
        for pr in problems:
            print("FEHLER: " + pr)
        return 2
    name = args.name or cfg.get("name") or os.environ.get("USERNAME") or os.environ.get("USER") or "Spieler"
    cfg.update(userdata=userdata, name=name)
    if args.save_dir:
        cfg["save_dir"] = args.save_dir
    paths.save_config(cfg)

    exchange_dir = paths.exchange_dir(userdata)
    print(f"TPF3 LAN-Multiplayer Bridge {__version__}")
    print(f"  Spieler:      {name}")
    print(f"  Austausch:    {exchange_dir}")
    print(f"  Spielstände:  {save_dir or 'automatisch (über die Spielstandnamen der Mod)'}")
    print("  Beenden mit Strg+C\n")

    web_port = args.web_port or None

    def open_browser(rt):
        if rt.web and not args.no_browser:
            try:
                webbrowser.open(rt.web.url)
            except Exception:  # noqa: BLE001 - Browser ist optional
                pass

    async def run_host():
        rt = HostRuntime(name, exchange_dir, save_dir, port=args.port, lobby=not args.no_lobby,
                         web_port=web_port, world_sync_minutes=args.world_sync)
        await rt.start()
        if not rt.web and not rt.core.started:
            rt.out("Ohne Browser-Lobby: Spiel wird sofort gestartet.")
            rt.start_game()
        open_browser(rt)
        try:
            await rt.stopped.wait()
        finally:
            await rt.stop()

    async def run_join():
        rt = ClientRuntime(name, exchange_dir, save_dir, host=args.host, port=args.port, web_port=web_port,
                           auto_connect=bool(args.host) or not web_port)

        async def opener():
            await asyncio.sleep(0.5)
            open_browser(rt)
        asyncio.ensure_future(opener())
        await rt.run()

    try:
        asyncio.run(run_host() if args.cmd == "host" else run_join())
    except KeyboardInterrupt:
        print("\nBridge beendet.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
