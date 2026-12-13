#!/bin/sh
# Alle Tests: Lua-Unit-Tests, Gastgeber-Logik, End-to-End (zwei Spieler + zwei Bridges)
set -e
cd "$(dirname "$0")"
LUA=$(command -v lua5.1 || command -v luajit || command -v lua)
mkdir -p .test_tmp
TMPDIR_LANMP=.test_tmp "$LUA" tests/lua/test_units.lua
python3 -m unittest discover -s tests/python -p 'test_*.py' -v
rm -rf .test_tmp
