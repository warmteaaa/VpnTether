@echo off
cd /d "%~dp0"
net session >nul 2>&1
if not "%errorlevel%"=="0" (
  echo Requesting administrator permission ^(UAC^)...
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\OnlyVpnFirewall.ps1" -Mode Disable
if errorlevel 1 echo Failed. See data\onlyvpn-firewall.log
echo.
echo Done. See data\onlyvpn-firewall.log for details.
pause