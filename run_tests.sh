#!/bin/sh
# Alle Tests: Lua-Unit-Tests, Game-Script gegen nachgebaute TF3-API, Mod-Regeln,
# Austausch, Gastgeber-Logik, End-to-End (zwei Spieler + zwei Bridges)
set -e
cd "$(dirname "$0")"
LUA=$(command -v lua5.1 || command -v luajit || command -v lua)
"$LUA" tests/lua/test_units.lua
"$LUA" tests/lua/test_gamescript.lua
"$LUA" tests/lua/test_ui.lua
"$LUA" tests/lua/test_references.lua
python3 -m unittest discover -s tests/python -p 'test_*.py' -v
