"""LAN-Bridge für die Transport-Fever-3-Mod "LAN Multiplayer".

Die Lua-Umgebung im Spiel hat keine Netzwerk-Sockets. Die Mod tauscht deshalb
Nachrichten über Dateien mit dieser Bridge aus; die Bridge verbindet die PCs
über TCP im lokalen Netzwerk.
"""

__version__ = "0.1.0"
PROTOCOL_VERSION = 1
DEFAULT_PORT = 47800
DISCOVERY_PORT = 47801
