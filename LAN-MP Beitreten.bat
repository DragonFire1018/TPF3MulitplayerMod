@echo off
title TPF3 LAN-Multiplayer - Beitreten
cd /d "%~dp0bridge"
where py >nul 2>nul && (py -3 -m tpf3mp join %*) || (python -m tpf3mp join %*)
pause
