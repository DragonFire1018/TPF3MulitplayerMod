@echo off
title TPF3 LAN-Multiplayer - Gastgeber
cd /d "%~dp0bridge"
rem Nur EIN Python starten: "a && b || c" wuerde bei einem Fehler der Bridge
rem (Rueckgabewert ungleich 0) zusaetzlich noch "c" ausfuehren.
where py >nul 2>nul
if errorlevel 1 (
    python -m tpf3mp host %*
) else (
    py -3 -m tpf3mp host %*
)
pause
