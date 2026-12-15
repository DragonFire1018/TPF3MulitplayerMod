"""LAN-Bridge für die Transport-Fever-3-Mod "LAN Multiplayer".

Die Skript-API von TF3 hat keine Netzwerkfunktionen. Die Mod tauscht deshalb
Nachrichten über Dateien im Userdata-Ordner aus (app.saveUserdata /
app.loadUserdata); die Bridge liest und schreibt diese Dateien und verbindet
die PCs über TCP im lokalen Netzwerk.
"""

__version__ = "0.5.17"
PROTOCOL_VERSION = 5
DEFAULT_PORT = 47800
DISCOVERY_PORT = 47801
