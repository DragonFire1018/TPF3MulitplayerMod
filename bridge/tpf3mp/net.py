"""Netzwerkschicht: Gastgeber (TCP-Server) und Mitspieler (TCP-Client)."""

import asyncio
import base64
import hashlib
import os
import socket
import time

from . import DEFAULT_PORT, PROTOCOL_VERSION, __version__
from . import discovery, protocol
from .core import HOST_PID, SAVE_NAME, HostCore
from .exchange import Exchange

POLL = 0.05          # s: Outbox der Mod abfragen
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


class Printer:
    def __init__(self, quiet=False):
        self.quiet = quiet

    def __call__(self, text):
        if not self.quiet:
            print(time.strftime("[%H:%M:%S] ") + text, flush=True)


# =============================================================================
# Gastgeber
# =============================================================================
class HostRuntime:
    def __init__(self, name, exchange_dir, save_dir, port=DEFAULT_PORT, bind="0.0.0.0",
                 discovery_port=None, quiet=False):
        self.out = Printer(quiet)
        self.exchange = Exchange(exchange_dir)
        self.core = HostCore(name, players_file=os.path.join(exchange_dir, "players.json"), on_log=self.out)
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
                "version": __version__}

    def dispatch(self, deliveries):
        to_mod = []
        for pid, msg in deliveries:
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
                                   connected=True, hostAddress=f"{local_ip()}:{self.port}",
                                   bridgeVersion=__version__)

    async def start(self):
        self.write_status()
        self.server = await asyncio.start_server(self.on_client, self.bind, self.port, limit=protocol.MAX_LINE)
        if self.discovery_port is not False:
            try:
                kw = {"port": self.discovery_port} if self.discovery_port else {}
                self.udp = await discovery.start_responder(self.info, **kw)
            except OSError as e:
                self.out(f"Automatische Suche nicht verfügbar ({e}); Mitspieler müssen die IP eingeben.")
        self.out(f"Gastgeber bereit auf {local_ip()}:{self.port} – Mitspieler können jetzt beitreten.")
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
            pid, deliveries, err = self.core.join(msg.get("name"))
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
                self.dispatch(self.core.handle(HOST_PID, m))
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
            files = save_files(self.save_dir)
            if not files:
                if time.time() - self._last_save_hint > 30:
                    self._last_save_hint = time.time()
                    self.out(f"Warte auf Spielstand '{SAVE_NAME}' in {self.save_dir} – "
                             f"bitte im Spiel unter diesem Namen speichern.")
                continue
            sig = tuple((f, os.path.getsize(f), os.path.getmtime(f)) for f in files)
            if sig != self._save_seen:
                self._save_seen = sig      # erst übertragen, wenn sich nichts mehr ändert
                continue
            mtime = max(s[2] for s in sig)
            for pid in self.core.on_save_ready(mtime):
                asyncio.ensure_future(self.send_save(pid, files))

    async def send_save(self, pid, files):
        writer = self.writers.get(pid)
        if writer is None:
            return
        try:
            total = 0
            for path in files:
                name = os.path.basename(path)
                h = hashlib.sha256()
                size = os.path.getsize(path)
                writer.write(protocol.encode({"t": "file_begin", "name": name, "size": size}))
                with open(path, "rb") as f:
                    while True:
                        chunk = f.read(CHUNK)
                        if not chunk:
                            break
                        h.update(chunk)
                        writer.write(protocol.encode({"t": "file_chunk", "name": name,
                                                      "data": base64.b64encode(chunk).decode("ascii")}))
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
                 discovery_port=None):
        self.out = Printer(quiet)
        self.name = name
        self.exchange = Exchange(exchange_dir)
        self.save_dir = save_dir
        self.host = host
        self.port = port
        self.discovery_port = discovery_port
        self.writer = None
        self.pid = None
        self.players = []
        self.token = None
        self.incoming = {}
        self.stop_requested = False
        self.fatal = None

    def write_status(self):
        self.exchange.write_status(role="client", playerId=self.pid, players=self.players,
                                   connected=self.writer is not None,
                                   hostAddress=f"{self.host}:{self.port}" if self.host else None,
                                   sessionToken=self.token, bridgeVersion=__version__)

    async def find_host(self):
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
        poll = asyncio.ensure_future(self.poll_mod())
        try:
            backoff = 1
            while not self.stop_requested and not self.fatal:
                await self.find_host()
                try:
                    await self.session()
                    backoff = 1
                except (ConnectionError, OSError, asyncio.TimeoutError) as e:
                    self.out(f"Verbindung zum Gastgeber fehlgeschlagen: {e}")
                self.writer = None
                self.token = None          # nach Wiederverbindung neu synchronisieren
                self.write_status()
                if self.stop_requested or self.fatal:
                    break
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 10)
        finally:
            poll.cancel()
            self.exchange.clear_status()
        if self.fatal:
            self.out("Abbruch: " + self.fatal)

    async def session(self):
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(self.host, self.port, limit=protocol.MAX_LINE), timeout=10)
        self.writer = writer
        writer.write(protocol.encode({"t": "join", "name": self.name, "proto": PROTOCOL_VERSION,
                                      "version": __version__}))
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
        if t == "error":
            self.fatal = msg.get("text")
            self.out("Gastgeber meldet: " + str(self.fatal))
            return
        if t == "welcome":
            self.pid = msg.get("playerId")
            self.players = msg.get("players") or []
            self.out(f"Beigetreten als {self.pid} bei {msg.get('hostName')}")
            self.write_status()
            return
        if t == "players":
            self.players = msg.get("players") or []
            self.write_status()
            return
        if t == "file_begin":
            os.makedirs(self.save_dir, exist_ok=True)
            name = os.path.basename(msg["name"])
            tmp = os.path.join(self.save_dir, name + ".lanmp_part")
            self.incoming[name] = {"f": open(tmp, "wb"), "tmp": tmp, "h": hashlib.sha256(),
                                   "size": msg.get("size", 0), "got": 0}
            self.out(f"Empfange {name} ({msg.get('size', 0) / 1e6:.1f} MB) …")
            return
        if t == "file_chunk":
            inc = self.incoming.get(os.path.basename(msg["name"]))
            if inc:
                data = base64.b64decode(msg["data"])
                inc["f"].write(data)
                inc["h"].update(data)
                inc["got"] += len(data)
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
                    os.replace(inc["tmp"], os.path.join(self.save_dir, name))
            return
        if t == "sync_ready":
            self.token = msg.get("token")
            self.write_status()
            self.out(f">>> Spielstand empfangen. Bitte jetzt im Spiel '{msg.get('name')}' laden! <<<")
            self.exchange.deliver([{"t": "load_notice", "name": msg.get("name")}])
            return
        # alles andere geht an die Mod
        self.exchange.deliver([msg])

    async def poll_mod(self):
        last_status = 0
        while True:
            msgs = self.exchange.receive()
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
