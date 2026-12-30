@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0CreateDesktopShortcut.ps1"
if errorlevel 1 echo 创建失败，请确认 VpnTether.exe 与本脚本在同一目录。
