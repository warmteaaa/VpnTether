@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo 正在做跨设备环境自检（只读，不改任何东西）……
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Setup-Check.ps1"
echo.
echo 上面 [TODO] 的项目请按提示处理；[FIX] 的项目可用「VpnTether-一键适配.cmd」自动修。
pause
