@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0VpnTether.ps1" -Action Once -Port 10808
if errorlevel 1 echo 连接失败，请检查 USB 共享、V2VPN 和「允许局域网连接」。
