@echo off
chcp 65001 >nul
cd /d "%~dp0"
title 手机 VPN 共享 · 首次安装

echo ============================================================
echo   手机 VPN 自动共享 · 一键首次安装
echo   整个过程不需要管理员权限，只有最后的可选防火墙需要
echo ============================================================
echo.
echo [1/4] 环境自检（只读，不改你电脑上的任何东西）……
echo ------------------------------------------------------------
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Setup-Check.ps1"
if errorlevel 1 echo.
echo.
echo [2/4] 自动适配 + 注册开机自启（改计划任务指向本目录）……
echo ------------------------------------------------------------
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Setup-Check.ps1" -Fix -Install
if errorlevel 1 echo 自检或适配过程中有项目失败，请看上面的 [TODO] 提示。
echo.
echo [3/4] 创建桌面控制程序「VpnTether」……
echo ------------------------------------------------------------
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0CreateDesktopShortcut.ps1"
if errorlevel 1 echo 创建失败，请确认 VpnTether.exe 与本脚本在同一目录。
echo.
echo [4/4] 还需要你在手机上手动做三件事
echo ------------------------------------------------------------
echo   1) 手机上打开「USB 调试」，并在弹窗点「允许」（建议勾「始终允许」）
echo   2) 手机上打开「USB 共享网络」（关键词「USB 共享」，各品牌菜单名不同）
echo   3) 手机 V2VPN 勾上「允许局域网连接 / Allow LAN」
echo.
echo   USB 共享那个开关永远由你自己点。程序只会把那一页弹到手机屏幕上，
echo   不会替你点任何开关，也不会改手机的 VPN 或 USB 配置。
echo.
echo ============================================================
echo   首次安装完成
echo   以后：手机插上并开好 USB 共享 → 电脑自动接管代理
echo         不用时点桌面程序的「恢复网络」
echo ============================================================
echo.
echo 下一步：手机开 USB 共享和 V2VPN，电脑点「安全连接」；严格防火墙需要 UAC。
echo.
pause
