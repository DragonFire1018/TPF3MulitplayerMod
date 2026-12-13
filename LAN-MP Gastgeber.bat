@echo off
title TPF3 LAN-Multiplayer - Gastgeber
cd /d "%~dp0bridge"
where py >nul 2>nul && (py -3 -m tpf3mp host %*) || (python -m tpf3mp host %*)
pause
