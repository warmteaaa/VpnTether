@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo 正在打包（自带 adb、排除本机 data 目录、生成 VERSION.txt）……
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Package.ps1" -IncludeAdb
if errorlevel 1 (
  echo.
  echo 打包失败，请查看上面的提示。
  pause
  exit /b 1
)
echo.
echo 打包完成。发布包在上一级目录的 release-VpnTether-* 文件夹里。
pause
