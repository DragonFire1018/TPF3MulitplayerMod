#!/bin/sh
# Baut die Release-Pakete nach dist/:
#   lan_multiplayer_1-<tag>.zip        nur die Mod – entpacken in den TF3-Mod-Ordner
#   TPF3-LAN-Multiplayer-<tag>.zip     komplett: Mod, LAN-Bridge, Startdateien, Anleitung
# Aufruf: tools/build_release.sh [tag]   (ohne tag: v<Version aus bridge/tpf3mp>)
set -e
cd "$(dirname "$0")/.."
VERSION=$(python3 -c "import sys; sys.path.insert(0, 'bridge'); import tpf3mp; print(tpf3mp.__version__)")
TAG=${1:-v$VERSION}
DIST=dist
STAGE=$DIST/stage
rm -rf "$DIST"
mkdir -p "$STAGE/TPF3-LAN-Multiplayer"

(cd mod && zip -qr -X "../$DIST/lan_multiplayer_1-$TAG.zip" lan_multiplayer_1 -x '*/__pycache__/*' '*.pyc')

PKG=$STAGE/TPF3-LAN-Multiplayer
cp -R mod bridge docs README.md lanmp.sh "LAN-MP Gastgeber.bat" "LAN-MP Beitreten.bat" "LAN-MP Einstellungen.txt" "LAN-MP Spielpruefung.bat" "$PKG/"
mkdir -p "$PKG/tools"
cp tools/tf3_seedcheck.py "$PKG/tools/"
find "$PKG" -name __pycache__ -type d -prune -exec rm -rf {} +
find "$PKG" -name '*.pyc' -delete
chmod +x "$PKG/lanmp.sh"
(cd "$STAGE" && zip -qr -X "../TPF3-LAN-Multiplayer-$TAG.zip" TPF3-LAN-Multiplayer)
rm -rf "$STAGE"

echo "$TAG"
ls -l "$DIST"
