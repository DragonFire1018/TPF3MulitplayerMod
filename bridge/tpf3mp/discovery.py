"""Automatisches Finden des Gastgebers im LAN per UDP-Broadcast."""

import asyncio
import json
import socket

from . import DISCOVERY_PORT, PROTOCOL_VERSION

QUERY = b"TPF3MP?"


class Responder(asyncio.DatagramProtocol):
    """Läuft beim Gastgeber und beantwortet Suchanfragen."""

    def __init__(self, info_fn):
        self.info_fn = info_fn
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        if data.strip() == QUERY:
            info = dict(self.info_fn(), tpf3mp=PROTOCOL_VERSION)
            self.transport.sendto(json.dumps(info).encode("utf-8"), addr)


async def start_responder(info_fn, port=DISCOVERY_PORT):
    loop = asyncio.get_running_loop()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("", port))
    transport, _ = await loop.create_datagram_endpoint(lambda: Responder(info_fn), sock=sock)
    return transport


class _Collector(asyncio.DatagramProtocol):
    def __init__(self):
        self.found = {}

    def datagram_received(self, data, addr):
        try:
            info = json.loads(data.decode("utf-8"))
        except ValueError:
            return
        if isinstance(info, dict) and info.get("tpf3mp"):
            info["address"] = addr[0]
            self.found[(addr[0], info.get("port"))] = info


async def discover(timeout=2.0, port=DISCOVERY_PORT, targets=("255.255.255.255",)):
    """Sucht Gastgeber im LAN. Gibt eine Liste von Infos zurück."""
    loop = asyncio.get_running_loop()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("", 0))
    transport, proto = await loop.create_datagram_endpoint(_Collector, sock=sock)
    try:
        for _ in range(3):
            for t in targets:
                try:
                    transport.sendto(QUERY, (t, port))
                except OSError:
                    pass
            await asyncio.sleep(timeout / 3)
    finally:
        transport.close()
    return list(proto.found.values())
