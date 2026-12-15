@echo off
title TPF3 LAN-Multiplayer - Spielpruefung
cd /d "%~dp0"
rem Liest TransportFever3.exe (aendert nichts) und schreibt
rem tf3_seedcheck_bericht.txt fuer den Entwickler der Mod.
where py >nul 2>nul
if errorlevel 1 (
    python tools\tf3_seedcheck.py %*
) else (
    py -3 tools\tf3_seedcheck.py %*
)
pause
