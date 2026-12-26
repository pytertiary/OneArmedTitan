@echo off
setlocal
title OAR-DITAN Update
echo Checking One-armed robber and the installed mod...
if /i "%~1"=="-CheckOnly" goto check
"%~dp0ScriptUpdate.exe"
if errorlevel 1 (
    echo See README.md for manual installation.
    pause
    exit /b 1
)
echo Ready. Start One-armed robber in Steam, then open OAR-DITAN.exe.
pause
exit /b 0
:check
"%~dp0ScriptUpdate.exe" -CheckOnly
exit /b %errorlevel%
