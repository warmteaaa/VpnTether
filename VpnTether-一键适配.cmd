@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo 正在自检并自动适配到本机……
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Setup-Check.ps1" -Fix -Install
echo.
echo 完成。计划任务已指向本目录并启动。
pause
