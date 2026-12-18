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
from . import gameinfo, paths
from .net import DEFAULT_WEB_PORT, ClientRuntime, HostRuntime, PortBusy


def normalize_userdata(path):
    """Eingabe aufräumen: Anführungszeichen weg; wer ...\\local\\mods oder
    ...\\local\\lanmp angibt, meint den Ordner darüber."""
    if not path:
        return path
    path = os.path.normpath(path.strip().strip('"').strip("'").strip())
    if os.path.basename(path).lower() in ("mods", paths.EXCHANGE_SUBDIR):
        path = os.path.dirname(path)
    return path


def ask_userdata(cands, ask=input, out=print):
    """Ordner im Konsolenfenster auswählen oder einfügen (nur interaktiv)."""
    out("Der TF3-Userdata-Ordner wurde nicht eindeutig gefunden.")
    for i, d in enumerate(cands, 1):
        out(f"  {i}) {d}")
    out('Nummer wählen oder den Ordner einfügen (der Ordner "local", in dem auch "mods" liegt),')
    out(r'z.B. C:\Program Files (x86)\Steam\userdata\<ID>\3493540\local')
    try:
        answer = ask("> ").strip()
    except (EOFError, KeyboardInterrupt):
        return None
    if answer.isdigit() and 1 <= int(answer) <= len(cands):
        return cands[int(answer) - 1]
    return normalize_userdata(answer) or None


def resolve_dirs(args, cfg, interactive=False, ask=input, out=print, settings=None, settings_file=None):
    """Userdata- und Spielstand-Ordner bestimmen.

    Vorrang: --userdata, dann "LAN-MP Einstellungen.txt", dann der Ordner mit
    der frischesten probe-Datei der Mod, dann der gemerkte Ordner, dann die
    beste Vermutung unter Steam; zuletzt (im Konsolenfenster) nachfragen –
    die Antwort wird in die Einstellungsdatei eingetragen."""
    settings = paths.load_settings() if settings is None else settings
    settings_file = settings_file or paths.settings_path()
    from_file = normalize_userdata(settings.get("userdata"))
    remembered = normalize_userdata(cfg.get("userdata"))
    problems = []
    if args.userdata:
        userdata = normalize_userdata(args.userdata)
    elif from_file:
        userdata = from_file
        if not os.path.isdir(userdata):
            problems.append(f'Der Ordner aus "{paths.SETTINGS_NAME}" (userdata = {userdata}) existiert nicht. '
                            "Bitte dort korrigieren oder die Zeile leeren, dann sucht die Bridge selbst.")
            return userdata, None, problems
    else:
        userdata = paths.find_userdata_by_probe() \
            or (remembered if remembered and os.path.isdir(remembered) else None) or paths.find_userdata_dir()
        if (not userdata or not os.path.isdir(userdata)) and interactive:
            userdata = ask_userdata(paths.candidate_userdata_dirs(), ask=ask, out=out)
            if userdata and os.path.isdir(userdata) and paths.save_setting("userdata", userdata, settings_file):
                out(f'Gespeichert in "{settings_file}".')
    save_dir = args.save_dir or settings.get("spielstaende") or cfg.get("save_dir")
    if not userdata or not os.path.isdir(userdata):
        cands = paths.candidate_userdata_dirs()
        found = ("\n   Gefundene Steam-Ordner: " + ", ".join(cands)) if cands else \
            "\n   Unter Steam wurde kein Ordner userdata\\<ID>\\3493540\\local gefunden."
        problems.append("TF3-Userdata-Ordner nicht gefunden" +
                        (f" ({userdata})" if userdata else "") +
                        f'. Bitte in "{paths.SETTINGS_NAME}" eintragen (userdata = ...) oder mit --userdata angeben, z.B.\n'
                        r'   userdata = C:\Program Files (x86)\Steam\userdata\<ID>\3493540\local' "\n"
                        '   (der Ordner "local", in dem auch "mods" liegt; die Mod zeigt ihn in der Tafel '
                        '"LAN Multiplayer" an)' + found)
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
            p.add_argument("--lockstep", action="store_true",
                           help="Lockstep (wie OpenTTD): alle Spiele rechnen exakt dasselbe "
                                "(auch in der Lobby umschaltbar)")
            p.add_argument("--takt", choices=("gleich", "runden"), default=None,
                           help="Art des Lockstep: gleich = Spiele laufen flüssig, Aktionen zu fester "
                                "Spielzeit (Standard); runden = Spiele stehen, der Gastgeber gibt Runden vor")
    args = ap.parse_args(argv)

    cfg = paths.load_config()
    settings = paths.load_settings()
    userdata, save_dir, problems = resolve_dirs(args, cfg, interactive=sys.stdin.isatty(), settings=settings)
    if problems:
        for pr in problems:
            print("FEHLER: " + pr)
        return 2
    if args.cmd == "join" and not args.host and settings.get("host"):
        args.host = settings["host"]
    name = args.name or settings.get("name") or cfg.get("name") or os.environ.get("USERNAME") or os.environ.get("USER") or "Spieler"
    cfg.update(userdata=userdata, name=name)
    if args.save_dir:
        cfg["save_dir"] = args.save_dir
    paths.save_config(cfg)

    exchange_dir = paths.exchange_dir(userdata)
    header = []

    def head(text):
        header.append(text)
        print(text)
    head(f"TPF3 LAN-Multiplayer Bridge {__version__} ({args.cmd})")
    head(f"  Spieler:      {name}")
    head(f"  Userdata:     {userdata}")
    head(f"  Austausch:    {exchange_dir}")
    head("                (oder mods\\lan_multiplayer_1\\lanmp bzw. mod_presets – je nachdem, wo die Mod schreiben kann)")
    head(f"  Spielstände:  {save_dir or 'automatisch (über die Spielstandnamen der Mod)'}")
    game = gameinfo.detect(override=settings.get("spielordner") or None)
    head(f"  Spiel:        {gameinfo.describe(game) if game.get('dir') else 'Spielordner nicht gefunden – Spielversion/DLCs werden nicht verglichen'}"
         f"{' (' + game['dir'] + ')' if game.get('dir') else ''}")
    level = settings.get("ausfuehrlich", "").strip().lower()
    verbose = "nein" if level in ("nein", "aus", "0", "false") else ("alles" if level == "alles" else "normal")
    try:
        window = int(settings.get("vorlauf", "").strip() or 0) or None
    except ValueError:
        window = None
    def step_style(value):
        return "runden" if str(value).strip().lower() in ("runden", "runde", "alt") else "takt"
    log_file = os.path.join(paths.package_dir(), "LAN-MP Protokoll.txt")
    head(f"  Protokoll:    {log_file} (ausführlich: {verbose})")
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
                         web_port=web_port, world_sync_minutes=args.world_sync,
                         step_mode=args.lockstep or settings.get("lockstep", "").strip().lower() in ("1", "ja", "an", "true"),
                         det_random=settings.get("zufall", "").strip().lower() not in ("aus", "nein", "0", "false"),
                         det_order=settings.get("reihenfolge", "").strip().lower() not in ("aus", "nein", "0", "false", "unsortiert"),
                         det_towns=settings.get("stadtbewertung", "").strip().lower() not in ("aus", "nein", "0", "false"),
                         drift_resync=settings.get("abweichung_neuladen", "").strip().lower() in ("an", "ja", "1", "true"),
                         game=game, log_file=log_file, verbose=verbose, step_window=window,
                         step_style=step_style(args.takt or settings.get("takt", "")))
        for line in header:
            rt.out.file_only(line)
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
                           auto_connect=bool(args.host) or not web_port, game=game, log_file=log_file,
                           verbose=verbose)
        for line in header:
            rt.out.file_only(line)

        async def opener():
            await asyncio.sleep(0.5)
            open_browser(rt)
        asyncio.ensure_future(opener())
        await rt.run()

    try:
        asyncio.run(run_host() if args.cmd == "host" else run_join())
    except KeyboardInterrupt:
        print("\nBridge beendet.")
    except PortBusy as e:
        print("\nFEHLER: " + str(e))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
