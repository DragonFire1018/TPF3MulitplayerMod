"""Netzwerkschicht: Gastgeber (TCP-Server) und Mitspieler (TCP-Client)."""

import asyncio
import errno
import base64
import hashlib
import json
import os
import socket
import time
from collections import deque

from . import DEFAULT_PORT, PROTOCOL_VERSION, __version__
from . import discovery, gameinfo, paths, protocol
from .core import COLORS, HOST_PID, SAVE_NAME, HostCore, format_step_trace, idle_trace_key
from .exchange import Exchange

POLL = 0.02          # s: Outbox der Mod abfragen
STATUS_EVERY = 1.0   # s: status.json schreiben
CHUNK = 512 * 1024   # Bytes pro Datei-Stück
PING_EVERY = 5.0
READ_TIMEOUT = 30.0


def local_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "127.0.0.1"


def resolve_save_dir(rt):
    """Spielstand-Ordner: angegeben, oder über die Spielstandnamen aus der
    probe-Datei der Mod im Userdata-Ordner gesucht (siehe paths.py)."""
    if rt.save_dir:
        return rt.save_dir
    rt.exchange.load_template()           # probe neu lesen (Spielstandnamen)
    names = list((rt.exchange.probe or {}).get("saveGames") or []) + [SAVE_NAME]
    found = paths.find_save_dir(rt.exchange.base, names)
    if found:
        rt.save_dir = found
        rt.out(f"Spielstand-Ordner gefunden: {found}")
    return found


def announce_exchange(rt):
    """Meldet im Konsolenfenster, in welchen Ordner die Mod schreibt."""
    def on_switch(directory, prefix):
        rt.out(f"Die Mod schreibt in {directory}" + (f" (Dateien {prefix}…)" if prefix else "") +
               " – die Bridge tauscht ab jetzt dort aus.")
    rt.exchange.on_switch = on_switch
    if rt.exchange.dir != rt.exchange.slots[0][0]:
        on_switch(rt.exchange.dir, rt.exchange.fprefix)


def save_files(save_dir, name=SAVE_NAME):
    """Alle Dateien eines Spielstands (z.B. name.sav, name.sav.lua, name.sav.jpg)."""
    if not save_dir or not os.path.isdir(save_dir):
        return []
    res = []
    for fn in os.listdir(save_dir):
        if fn == name or fn.startswith(name + "."):
            path = os.path.join(save_dir, fn)
            if os.path.isfile(path):
                res.append(path)
    return sorted(res)


DEFAULT_WEB_PORT = 47880
LOBBY_HTML = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lobby.html")


# "Adresse wird schon verwendet": Linux/macOS (errno) und Windows (WSAEADDRINUSE)
ADDR_IN_USE = {errno.EADDRINUSE, 10048}


class PortBusy(Exception):
    """Der Anschluss des Gastgebers ist schon belegt (meist: Bridge läuft bereits)."""

    def __init__(self, port):
        self.port = port
        super().__init__(
            f"Der Anschluss {port} ist auf diesem PC schon belegt. Meist läuft die Bridge hier bereits "
            "in einem anderen Fenster (\"TPF3 LAN-Multiplayer\"): dieses Fenster schließen bzw. die alte "
            "Bridge mit Strg+C beenden und dann neu starten. Auf einem PC immer nur eine Bridge starten.")


class WebLobby:
    """Kleiner HTTP-Server (nur 127.0.0.1) für die Lobby im Browser."""

    def __init__(self, runtime, port=DEFAULT_WEB_PORT):
        self.rt = runtime
        self.port = port
        self.server = None

    async def start(self):
        last = None
        for port in range(self.port, self.port + 10):
            try:
                self.server = await asyncio.start_server(self.on_request, "127.0.0.1", port)
                self.port = port
                return port
            except OSError as e:
                last = e
        raise last

    def close(self):
        if self.server:
            self.server.close()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.port}/"

    async def on_request(self, reader, writer):
        try:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=10)
            lines = head.decode("latin-1").split("\r\n")
            method, path = lines[0].split(" ")[:2]
            headers = {}
            for ln in lines[1:]:
                if ":" in ln:
                    k, v = ln.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            body = b""
            n = int(headers.get("content-length") or 0)
            if 0 < n <= 1 << 20:
                body = await reader.readexactly(n)
            status, ctype, payload = self.route(method, path.split("?")[0], body)
            writer.write((f"HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\n"
                          f"Content-Length: {len(payload)}\r\nCache-Control: no-store\r\n"
                          f"Connection: close\r\n\r\n").encode("latin-1") + payload)
            await writer.drain()
        except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError,
                ConnectionError, ValueError):
            pass
        finally:
            writer.close()

    def route(self, method, path, body):
        if method == "GET" and path in ("/", "/index.html"):
            try:
                with open(LOBBY_HTML, "rb") as f:
                    return "200 OK", "text/html; charset=utf-8", f.read()
            except OSError:
                return "500 Internal Server Error", "text/plain", b"lobby.html fehlt"
        if path.startswith("/api/"):
            data = {}
            if method == "POST":
                try:
                    data = json.loads(body.decode("utf-8") or "{}")
                except ValueError:
                    return "400 Bad Request", "application/json", b'{"error":"json"}'
                if not isinstance(data, dict):
                    data = {}
            res = self.rt.web_api(method, path[5:], data)
            if res is None:
                return "404 Not Found", "application/json", b'{"error":"unknown"}'
            return "200 OK", "application/json; charset=utf-8", json.dumps(res, ensure_ascii=False).encode("utf-8")
        return "404 Not Found", "text/plain", b"not found"


# Nachrichten, die nicht ins ausführliche Protokoll kommen (zu häufig, zu groß)
TRACE_SKIP = {"ping", "pong", "presence", "file_chunk"}
# Felder, die im Protokoll nur gekürzt erscheinen
TRACE_BULKY = ("data", "json", "players", "fp", "infra", "fleet", "rows", "proposal")


def summarize(msg):
    """Eine Nachricht als kurze Protokollzeile."""
    keep = {k: (f"<{len(str(v))} Zeichen>" if k in TRACE_BULKY else v) for k, v in msg.items()}
    text = json.dumps(keep, ensure_ascii=False, separators=(",", ":"), default=str)
    return text if len(text) <= 300 else text[:300] + " …"


class Printer:
    """Ausgabe ins Konsolenfenster und (falls geöffnet) in die Protokolldatei.

    __call__: wichtig – Konsole und Datei.
    detail:   Zustandszeilen – Konsole (außer ausfuehrlich = nein) und Datei.
    trace:    jede Nachricht – nur Datei (Konsole bei ausfuehrlich = alles)."""

    def __init__(self, quiet=False, level="normal"):
        self.quiet = quiet
        self.level = level             # "nein" | "normal" | "alles"
        self.lines = deque(maxlen=200)
        self.file = None

    def open(self, path):
        """Protokolldatei neu anlegen; die vom letzten Start bleibt als "(vorher)"."""
        try:
            if os.path.exists(path):
                root, ext = os.path.splitext(path)
                os.replace(path, f"{root} (vorher){ext}")
            self.file = open(path, "w", encoding="utf-8", buffering=1)
            return True
        except OSError as e:
            print(f"Protokolldatei {path} nicht möglich: {e}", flush=True)
            self.file = None
            return False

    def _file(self, line):
        if self.file:
            try:
                self.file.write(line + "\n")
            except (OSError, ValueError):
                self.file = None

    def file_only(self, text):
        self._file(text)

    def __call__(self, text):
        self.lines.append(time.strftime("%H:%M:%S ") + text)
        line = time.strftime("[%H:%M:%S] ") + text
        self._file(line)
        if not self.quiet:
            print(line, flush=True)

    def detail(self, text):
        line = time.strftime("[%H:%M:%S] ") + text
        self._file(line)
        if not self.quiet and self.level != "nein":
            print(line, flush=True)

    def trace(self, text):
        line = f"[{time.strftime('%H:%M:%S')}.{int(time.time() * 1000) % 1000:03d}] {text}"
        self._file(line)
        if not self.quiet and self.level == "alles":
            print(line, flush=True)


# =============================================================================
# Gastgeber
# =============================================================================
class HostRuntime:
    def __init__(self, name, exchange_dir, save_dir, port=DEFAULT_PORT, bind="0.0.0.0",
                 discovery_port=None, quiet=False, lobby=False, web_port=None, world_sync_minutes=0,
                 step_mode=False, det_random=True, det_order=True, det_towns=True, drift_resync=None, game=None, log_file=None, verbose="normal",
                 step_window=None, step_style="takt"):
        self.out = Printer(quiet, verbose)
        if log_file:
            self.out.open(log_file)
        self.exchange = Exchange(exchange_dir)
        announce_exchange(self)
        self.core = HostCore(name, players_file=os.path.join(exchange_dir, "players.json"), on_log=self.out,
                             lobby=lobby, world_sync_minutes=world_sync_minutes, step_mode=step_mode,
                             det_random=det_random, det_order=det_order, det_towns=det_towns, drift_resync=drift_resync, host_game=game, step_style=step_style,
                             **({"step_window": step_window} if step_window else {}))
        self.core.on_trace = self.out.detail
        self.verbose = verbose
        self.web = WebLobby(self, web_port) if web_port else None
        self.transfers = {}         # pid -> {"sent", "total"}
        self.save_dir = save_dir
        self.port = port
        self.bind = bind
        self.discovery_port = discovery_port
        self.writers = {}
        self.server = None
        self.stopped = asyncio.Event()
        self._save_seen = None
        self._last_save_hint = 0

    def info(self):
        return {"name": self.core.players[HOST_PID].name, "port": self.port,
                "players": len([p for p in self.core.players.values() if p.connected]),
                "started": self.core.started, "version": __version__}

    def dispatch(self, deliveries):
        to_mod = []
        for pid, msg in deliveries:
            if msg.get("t") not in TRACE_SKIP:
                self.out.trace(f"-> {pid} {summarize(msg)}")
            if pid == HOST_PID:
                to_mod.append(msg)
            else:
                w = self.writers.get(pid)
                if w is not None and not w.is_closing():
                    try:
                        w.write(protocol.encode(msg))
                    except (ConnectionError, RuntimeError):
                        pass
        if to_mod:
            self.exchange.deliver(to_mod)

    def write_status(self):
        self.exchange.write_status(role="host", playerId=HOST_PID, players=self.core.player_list(),
                                   trace=self.verbose != "nein",
                                   company=self.core.company,
                                   connected=True, hostAddress=f"{local_ip()}:{self.port}",
                                   lobbyStarted=self.core.started, bridgeVersion=__version__,
                                   stepMode=self.core.step_mode, stepStyle=self.core.step_style)

    # Browser-Lobby -----------------------------------------------------------
    def web_state(self):
        return {"role": "host", "step": self.core.step_state(), "me": HOST_PID, "connected": True, "started": self.core.started,
                "allReady": self.core.all_ready(), "host": f"{local_ip()}:{self.port}",
                "players": self.core.player_list(), "chat": list(self.core.chat),
                "transfers": self.transfers, "log": list(self.out.lines)[-40:],
                "desyncs": self.core.desyncs, "colors": COLORS, "version": __version__,
                "company": self.core.company, "worldSyncMinutes": self.core.world_sync_interval / 60.0,
                "dettest": {"running": self.core.dettest["phase"] if self.core.dettest else None,
                            "last": self.core.dettest_last}}

    def web_api(self, method, name, data):
        if name == "state":
            return self.web_state()
        if method != "POST":
            return None
        if name == "settings":
            self.dispatch(self.core.set_settings(HOST_PID, data.get("color"), data.get("ready")))
            if "company" in data:
                self.dispatch(self.core.set_company(data.get("company")))
        elif name == "chat":
            text = str(data.get("text", ""))[:500]
            if text.strip():
                msg = {"t": "chat", "text": text}
                self.dispatch(self.core.handle(HOST_PID, msg))
                self.exchange.deliver([{"t": "chat", "from": HOST_PID, "fromName": "Ich", "text": text}])
        elif name == "start":
            self.start_game()
        elif name == "resync":
            self.dispatch(self.core.handle(HOST_PID, {"t": "resync_request"}))
        elif name == "dettest":
            self.dispatch(self.core.handle(HOST_PID, {"t": "dettest_request"}))
        elif name == "stepmode":
            self.dispatch(self.core.set_step_mode(bool(data.get("on"))))
        elif name == "stepstyle":
            self.dispatch(self.core.set_step_style(str(data.get("style") or "")))
        elif name == "speed":
            self.dispatch(self.core.handle(HOST_PID, {"t": "speed_request", "speed": data.get("speed")}))
        else:
            return None
        self.write_status()
        return self.web_state()

    def start_game(self):
        self.dispatch(self.core.start_game())
        self.write_status()

    async def start(self):
        # Erst den Anschluss belegen: läuft hier schon eine Bridge, bleibt ihr
        # Austausch mit der Mod unberührt
        try:
            self.server = await asyncio.start_server(self.on_client, self.bind, self.port, limit=protocol.MAX_LINE)
        except OSError as e:
            if e.errno in ADDR_IN_USE or getattr(e, "winerror", None) == 10048:
                raise PortBusy(self.port) from None
            raise
        self.write_status()
        if self.discovery_port is not False:
            try:
                kw = {"port": self.discovery_port} if self.discovery_port else {}
                self.udp = await discovery.start_responder(self.info, **kw)
            except OSError as e:
                self.out(f"Automatische Suche nicht verfügbar ({e}); Mitspieler müssen die IP eingeben.")
        self.out(f"Gastgeber bereit auf {local_ip()}:{self.port} – Mitspieler können jetzt beitreten.")
        if self.web:
            await self.web.start()
            self.out(f"Lobby im Browser: {self.web.url}")
        if not self.core.started:
            self.out("Lobby offen – das Spiel startet, wenn du auf 'Spiel starten' klickst.")
        self.tasks = [asyncio.ensure_future(self.poll_mod()), asyncio.ensure_future(self.watch_saves()),
                      asyncio.ensure_future(self.ping_loop())]

    async def stop(self):
        for t in getattr(self, "tasks", []):
            t.cancel()
        if self.server:
            self.server.close()
        for w in list(self.writers.values()):
            w.close()
        if getattr(self, "udp", None):
            self.udp.close()
        if self.web:
            self.web.close()
        self.exchange.clear_status()
        self.stopped.set()

    async def on_client(self, reader, writer):
        addr = writer.get_extra_info("peername")
        pid = None
        try:
            first = await asyncio.wait_for(reader.readline(), timeout=10)
            msg = protocol.decode(first)
            if not msg or msg.get("t") != "join":
                return
            if msg.get("proto") != PROTOCOL_VERSION:
                writer.write(protocol.encode({"t": "error", "text":
                    f"Falsche Bridge-Version (Protokoll {msg.get('proto')} statt {PROTOCOL_VERSION})."}))
                await writer.drain()
                return
            pid, deliveries, err = self.core.join(msg.get("name"), msg.get("game"))
            if err:
                writer.write(protocol.encode({"t": "error", "text": err}))
                await writer.drain()
                return
            self.writers[pid] = writer
            self.out(f"{msg.get('name')} verbunden von {addr[0]} als {pid}")
            self.dispatch(deliveries)
            self.write_status()
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=READ_TIMEOUT)
                if not line:
                    break
                try:
                    m = protocol.decode(line)
                except ValueError:
                    continue
                if not m or m.get("t") in ("ping", "pong"):
                    continue
                if m.get("t") not in TRACE_SKIP:
                    self.out.trace(f"<- {pid} {summarize(m)}")
                self.dispatch(self.core.handle(pid, m))
                await writer.drain()
        except (asyncio.TimeoutError, ConnectionError, ValueError, asyncio.IncompleteReadError):
            pass
        finally:
            if pid is not None and self.writers.get(pid) is writer:
                del self.writers[pid]
                self.dispatch(self.core.leave(pid))
                self.write_status()
                self.out(f"{pid} getrennt")
            writer.close()

    async def poll_mod(self):
        last_status = 0
        while True:
            for m in self.exchange.receive():
                if m.get("t") not in TRACE_SKIP:
                    self.out.trace(f"<- Mod {summarize(m)}")
                self.dispatch(self.core.handle(HOST_PID, m))
            self.dispatch(self.core.tick())
            now = time.time()
            if now - last_status >= STATUS_EVERY:
                last_status = now
                self.write_status()
            await asyncio.sleep(POLL)

    async def ping_loop(self):
        while True:
            await asyncio.sleep(PING_EVERY)
            self.dispatch([(pid, {"t": "ping"}) for pid in list(self.writers)])

    async def watch_saves(self):
        """Wartet auf den Sitzungs-Spielstand und überträgt ihn."""
        while True:
            await asyncio.sleep(1.0)
            if not self.core.waiting_for_save():
                self._save_seen = None
                continue
            files = save_files(resolve_save_dir(self))
            if not files:
                if time.time() - self._last_save_hint > 30:
                    self._last_save_hint = time.time()
                    where = self.save_dir or "dem Spielstand-Ordner (noch unbekannt)"
                    self.out(f"Warte auf Spielstand '{SAVE_NAME}' in {where} – "
                             f"bitte im Spiel unter diesem Namen speichern.")
                continue
            sig = tuple((f, os.path.getsize(f), os.path.getmtime(f)) for f in files)
            if sig != self._save_seen:
                self._save_seen = sig      # erst übertragen, wenn sich nichts mehr ändert
                continue
            mtime = max(s[2] for s in sig)
            for pid in self.core.on_save_ready(mtime):
                asyncio.ensure_future(self.send_save(pid, files))
            # Schritt-Lockstep: der Gastgeber lädt gleichzeitig mit den Mitspielern
            self.dispatch(self.core.step_host_load())

    async def send_save(self, pid, files):
        writer = self.writers.get(pid)
        if writer is None:
            return
        try:
            total = 0
            all_size = sum(os.path.getsize(p) for p in files)
            prog = self.transfers[pid] = {"sent": 0, "total": all_size}
            for path in files:
                name = os.path.basename(path)
                h = hashlib.sha256()
                size = os.path.getsize(path)
                writer.write(protocol.encode({"t": "file_begin", "name": name, "size": size, "total": all_size}))
                with open(path, "rb") as f:
                    while True:
                        chunk = f.read(CHUNK)
                        if not chunk:
                            break
                        h.update(chunk)
                        writer.write(protocol.encode({"t": "file_chunk", "name": name,
                                                      "data": base64.b64encode(chunk).decode("ascii")}))
                        prog["sent"] += len(chunk)
                        await writer.drain()
                writer.write(protocol.encode({"t": "file_end", "name": name, "sha256": h.hexdigest()}))
                total += size
            await writer.drain()
            self.out(f"Spielstand ({total / 1e6:.1f} MB) an {pid} gesendet")
            self.dispatch(self.core.sync_files_sent(pid))
        except (ConnectionError, OSError) as e:
            self.out(f"Übertragung an {pid} fehlgeschlagen: {e}")


# =============================================================================
# Mitspieler
# =============================================================================
class ClientRuntime:
    def __init__(self, name, exchange_dir, save_dir, host=None, port=DEFAULT_PORT, quiet=False,
                 discovery_port=None, web_port=None, auto_connect=True, game=None, log_file=None,
                 verbose="normal"):
        self.out = Printer(quiet, verbose)
        if log_file:
            self.out.open(log_file)
        self.verbose = verbose
        self.game = gameinfo.public(game) if game else None
        self.web = WebLobby(self, web_port) if web_port else None
        self.auto_connect = auto_connect or bool(host)
        self.found = []             # gefundene Gastgeber (für die Lobby)
        self.started = False
        self.chat = deque(maxlen=100)
        self.transfer = None
        self.connect_event = asyncio.Event()
        self.pending_settings = {}
        self.name = name
        self.exchange = Exchange(exchange_dir)
        announce_exchange(self)
        self.save_dir = save_dir
        self.host = host
        self.port = port
        self.discovery_port = discovery_port
        self.writer = None
        self.pid = None
        self.players = []
        self.company = None
        self.dettest_last = None
        self.step_mode = False
        self.step_info = {}
        self.token = None
        self.incoming = {}
        self.stop_requested = False
        self.fatal = None

    def write_status(self):
        self.exchange.write_status(role="client", playerId=self.pid, players=self.players,
                                   trace=self.verbose != "nein",
                                   company=self.company, connected=self.writer is not None,
                                   hostAddress=f"{self.host}:{self.port}" if self.host else None,
                                   sessionToken=self.token, lobbyStarted=self.started,
                                   bridgeVersion=__version__, stepMode=self.step_mode)

    def send(self, msg):
        if self.writer is not None and not self.writer.is_closing():
            try:
                self.writer.write(protocol.encode(msg))
                return True
            except (ConnectionError, RuntimeError):
                pass
        return False

    # Browser-Lobby -----------------------------------------------------------
    def web_state(self):
        return {"role": "client", "me": self.pid, "connected": self.writer is not None and self.pid is not None,
                "started": self.started, "host": f"{self.host}:{self.port}" if self.host else None,
                "found": self.found, "players": self.players, "chat": list(self.chat),
                "transfer": self.transfer, "synced": self.token is not None,
                "log": list(self.out.lines)[-40:], "error": self.fatal, "colors": COLORS,
                "version": __version__, "company": self.company,
                "dettest": {"running": None, "last": self.dettest_last},
                "step": dict(self.step_info, on=self.step_mode)}

    def web_api(self, method, name, data):
        if name == "state":
            return self.web_state()
        if method != "POST":
            return None
        if name == "connect":
            host = str(data.get("host") or "").strip()
            if host:
                if ":" in host:
                    host, _, port = host.rpartition(":")
                    try:
                        self.port = int(port)
                    except ValueError:
                        pass
                elif data.get("port"):
                    self.port = int(data["port"])
                self.host = host
                self.fatal = None
                self.connect_event.set()
        elif name == "settings":
            msg = {"t": "lobby"}
            for k in ("color", "ready"):
                if k in data:
                    msg[k] = data[k]
            if not self.send(msg):
                self.pending_settings.update(msg)
        elif name == "chat":
            text = str(data.get("text", ""))[:500]
            if text.strip() and self.send({"t": "chat", "text": text}):
                self.chat.append({"from": "Ich", "text": text, "ts": time.time()})
                self.exchange.deliver([{"t": "chat", "from": self.pid, "fromName": "Ich", "text": text}])
        elif name == "resync":
            self.send({"t": "resync_request"})
        elif name == "speed":
            self.send({"t": "speed_request", "speed": data.get("speed")})
        else:
            return None
        return self.web_state()

    async def discover_loop(self):
        kw = {"port": self.discovery_port} if self.discovery_port else {}
        while not self.stop_requested:
            try:
                self.found = await discovery.discover(**kw)
            except OSError:
                self.found = []
            await asyncio.sleep(3 if self.writer is None else 15)

    async def find_host(self):
        if not self.auto_connect:
            # Auswahl in der Browser-Lobby abwarten
            if not self.host:
                self.out("Wähle in der Lobby (Browser) ein Spiel aus.")
            while not self.host and not self.stop_requested:
                self.connect_event.clear()
                await self.connect_event.wait()
            return
        while not self.host and not self.stop_requested:
            self.out("Suche Gastgeber im LAN …")
            kw = {"port": self.discovery_port} if self.discovery_port else {}
            found = await discovery.discover(**kw)
            if found:
                h = found[0]
                self.host, self.port = h["address"], int(h.get("port") or DEFAULT_PORT)
                self.out(f"Gastgeber gefunden: {h.get('name')} auf {self.host}:{self.port}")
                return
            self.out("Kein Gastgeber gefunden – neuer Versuch in 3 s (oder IP mit --host angeben).")
            await asyncio.sleep(3)

    async def run(self):
        self.write_status()
        tasks = [asyncio.ensure_future(self.poll_mod())]
        if self.web:
            await self.web.start()
            self.out(f"Lobby im Browser: {self.web.url}")
            tasks.append(asyncio.ensure_future(self.discover_loop()))
        try:
            backoff = 1
            while not self.stop_requested:
                if self.fatal:
                    if not self.web:
                        break
                    # In der Browser-Lobby kann man ein anderes Spiel wählen
                    self.host = None
                    self.auto_connect = False
                await self.find_host()
                if self.stop_requested:
                    break
                try:
                    await self.session()
                    backoff = 1
                except (ConnectionError, OSError, asyncio.TimeoutError) as e:
                    self.out(f"Verbindung zum Gastgeber fehlgeschlagen: {e}")
                self.writer = None
                self.pid = None
                self.token = None          # nach Wiederverbindung neu synchronisieren
                self.write_status()
                if self.stop_requested or (self.fatal and not self.web):
                    break
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 10)
        finally:
            for t in tasks:
                t.cancel()
            if self.web:
                self.web.close()
            self.exchange.clear_status()
        if self.fatal:
            self.out("Abbruch: " + self.fatal)

    async def session(self):
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(self.host, self.port, limit=protocol.MAX_LINE), timeout=10)
        self.writer = writer
        writer.write(protocol.encode({"t": "join", "name": self.name, "proto": PROTOCOL_VERSION,
                                      "version": __version__, "game": self.game}))
        if self.pending_settings:
            writer.write(protocol.encode(self.pending_settings))
            self.pending_settings = {}
        await writer.drain()
        pinger = asyncio.ensure_future(self.ping_loop(writer))
        try:
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=READ_TIMEOUT)
                if not line:
                    self.out("Gastgeber hat die Verbindung beendet.")
                    return
                try:
                    msg = protocol.decode(line)
                except ValueError:
                    continue
                if msg:
                    await self.on_host_message(msg)
        finally:
            pinger.cancel()
            writer.close()

    async def ping_loop(self, writer):
        while True:
            await asyncio.sleep(PING_EVERY)
            writer.write(protocol.encode({"t": "ping"}))

    async def on_host_message(self, msg):
        t = msg.get("t")
        if t == "ping":
            return
        if t not in TRACE_SKIP:
            self.out.trace(f"<- Gastgeber {summarize(msg)}")
        if t == "error":
            self.fatal = msg.get("text")
            self.out("Gastgeber meldet: " + str(self.fatal))
            return
        if t == "welcome":
            self.pid = msg.get("playerId")
            self.players = msg.get("players") or []
            self.company = msg.get("company") or self.company
            self.started = bool(msg.get("started", True))
            self.step_mode = bool(msg.get("stepMode"))
            self.out(f"Beigetreten als {self.pid} bei {msg.get('hostName')}"
                     + ("" if self.started else " – Lobby, warte auf den Spielstart"))
            self.write_status()
            return
        if t == "players":
            self.players = msg.get("players") or []
            self.company = msg.get("company") or self.company
            if "started" in msg:
                self.started = bool(msg["started"])
            if "stepMode" in msg:
                self.step_mode = bool(msg["stepMode"])
            self.write_status()
            return
        if t == "step_mode":
            self.step_mode = bool(msg.get("on"))
            self.write_status()
        if t in ("step_start", "step_speed", "turn"):
            if "speed" in msg:
                self.step_info["speed"] = msg["speed"]
            if t == "turn":
                self.step_info["turn"] = msg.get("n")
        if t == "dettest_done":
            self.dettest_last = {"ok": msg.get("ok"), "text": msg.get("text"), "rows": msg.get("rows")}
            self.out(str(msg.get("text")))
        if t == "chat":
            self.chat.append({"from": msg.get("fromName") or msg.get("from"), "text": msg.get("text"),
                              "ts": time.time()})
        if t == "file_begin":
            save_dir = resolve_save_dir(self)
            if not save_dir:
                self.out("Spielstand-Ordner unbekannt – bitte einmal im Spiel speichern "
                         "oder die Bridge mit --save-dir starten.")
                return
            os.makedirs(save_dir, exist_ok=True)
            name = os.path.basename(msg["name"])
            tmp = os.path.join(save_dir, name + ".lanmp_part")
            self.incoming[name] = {"f": open(tmp, "wb"), "tmp": tmp, "h": hashlib.sha256(),
                                   "size": msg.get("size", 0), "got": 0}
            if self.transfer is None or self.transfer.get("done"):
                self.transfer = {"got": 0, "total": msg.get("total") or msg.get("size", 0), "done": False}
            self.out(f"Empfange {name} ({msg.get('size', 0) / 1e6:.1f} MB) …")
            return
        if t == "file_chunk":
            inc = self.incoming.get(os.path.basename(msg["name"]))
            if inc:
                data = base64.b64decode(msg["data"])
                inc["f"].write(data)
                inc["h"].update(data)
                inc["got"] += len(data)
                if self.transfer:
                    self.transfer["got"] += len(data)
            return
        if t == "file_end":
            name = os.path.basename(msg["name"])
            inc = self.incoming.pop(name, None)
            if inc:
                inc["f"].close()
                if inc["h"].hexdigest() != msg.get("sha256"):
                    self.out(f"Prüfsumme von {name} falsch – Datei verworfen.")
                    os.remove(inc["tmp"])
                else:
                    os.replace(inc["tmp"], os.path.join(os.path.dirname(inc["tmp"]), name))
            return
        if t == "sync_ready":
            if self.transfer:
                self.transfer["done"] = True
            self.token = msg.get("token")
            self.write_status()
            self.out(f">>> Spielstand empfangen. Bitte jetzt im Spiel '{msg.get('name')}' laden! <<<")
            self.exchange.deliver([{"t": "load_notice", "name": msg.get("name")}])
            return
        # alles andere geht an die Mod
        self.exchange.deliver([msg])

    async def poll_mod(self):
        last_status = 0
        idle_key = object()
        while True:
            msgs = self.exchange.receive()
            for m in msgs:
                if m.get("t") == "step_trace":
                    key = idle_trace_key(m)
                    if key is None or key != idle_key:
                        idle_key = key
                        self.out.detail(format_step_trace(self.name + " (diese Mod)", m))
                elif m.get("t") not in TRACE_SKIP:
                    self.out.trace(f"Mod -> Gastgeber {summarize(m)}" if self.writer is not None
                                   else f"Mod (nicht verbunden, verworfen) {summarize(m)}")
            if self.writer is not None and msgs:
                for m in msgs:
                    self.writer.write(protocol.encode(m))
                try:
                    await self.writer.drain()
                except (ConnectionError, AttributeError):
                    pass
            now = time.time()
            if now - last_status >= STATUS_EVERY:
                last_status = now
                self.write_status()
            await asyncio.sleep(POLL)
