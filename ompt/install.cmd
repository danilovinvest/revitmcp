@echo off
rem Double-click launcher: runs install.ps1 without changing the machine execution policy.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
echo.
pause
