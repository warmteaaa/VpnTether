@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0VpnTether.ps1" -Action Uninstall
if errorlevel 1 echo 卸载失败，请查看上方提示或 data\bridge.log。
