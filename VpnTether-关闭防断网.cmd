@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0VpnTether.ps1" -Action KillSwitch -NoKillSwitch
if errorlevel 1 echo 关闭防断网失败，请查看上方提示或 data\bridge.log。
echo 防断网已关闭（已持久保存，重启后仍然关闭；约 1 秒生效）。
pause
