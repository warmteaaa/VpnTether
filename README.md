# VpnTether

通过 USB 网络共享，把 Android 手机上的 VPN/代理网络提供给 Windows 电脑使用，并在异常断链时尽量阻止电脑回落到校园网、WLAN 或其他普通直连出口。

> 项目仅用于你自己的设备和合法网络环境。它不会绕过平台封号、验证码或设备管理策略；防火墙规则会影响本机程序联网，启用前请先阅读说明。

## 功能

- 识别 Android USB 共享产生的 RNDIS 网卡、网关和本地代理端口。
- 通过手机代理检查公网出口；中国大陆出口会提示“未确认 VPN 接管”，并恢复普通上网。
- 可选启用 Windows 内核防火墙严格模式：只放行手机代理、手机 DNS、DHCP 等必要链路，其他出站默认阻断。
- USB 断开、关闭网络共享或网卡消失时保持 fail-closed，避免自动改走 WLAN/校园网。
- USB 共享断开后不自动接管，需要用户手动恢复网络。
- 提供 WinForms 桌面界面、计划任务后台监控和一组命令行入口。

## 目录说明

```text
VpnTether.ps1              主脚本：状态、连接、恢复、后台 Watch、计划任务
VpnTetherGui.cs            Windows 桌面界面源码
VpnTether.exe              由源码编译的桌面程序（源码包可不提交二进制）
tools/
  OnlyVpnFirewall.ps1      严格防火墙备份、启用、复检与恢复
  Package.ps1              发布包打包脚本
  Setup-Check.ps1          环境自检
使用说明.md                 日常使用说明
部署与打包说明.md           新电脑部署、打包和已知限制
```

运行后生成的 `data/` 目录包含本机代理备份、防火墙备份、日志、暂停标记和状态文件，**不应提交到 Git**。

## 快速开始

1. 在手机上打开 VPN/代理客户端，并允许局域网连接。
2. 用 USB 连接电脑，在手机系统设置中打开“USB 共享网络”。
3. 双击 `VpnTether-首次安装.cmd` 完成自检、计划任务注册和桌面快捷方式创建。
4. 打开 VpnTether，点击“安全连接”。
5. 首次启用严格防火墙时，需要在 Windows UAC 中手动确认。

如果手机只打开了 USB 共享但没有连接 VPN，程序检测到出口仍在中国大陆时会提示并恢复普通上网，不会开启严格防火墙。

## 手动恢复

USB 共享断开后，程序不会自动恢复普通上网。确认环境安全后，在界面中点击“恢复网络”，或运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\VpnTether.ps1 -Action Restore
```

如果启用过严格防火墙，恢复过程需要管理员权限，并依据 `data\onlyvpn-firewall-backup.json` 还原防火墙配置。

## 从源码编译

使用 Windows 自带的 .NET Framework C# 编译器：

```powershell
C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe `
  /target:winexe `
  /out:VpnTether.exe `
  /win32icon:VpnTether.ico `
  VpnTetherGui.cs
```

也可以运行打包脚本生成发布目录：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Package.ps1
```

## 安全边界

Windows 防火墙可以在网卡消失、USB 断开、共享关闭或系统试图切换到其他网络时阻断本机出站，但不能直接观察手机内部的 TUN/VPN 状态。

如果 USB 连接仍在，而手机 VPN 断开后手机代理自行回退到国内直连，电脑端只能在出口探测后进入阻断/黑洞，存在检测窗口。要进一步缩短或消除手机侧回退窗口，应在 Android 系统中启用：

- “始终开启 VPN”；
- “屏蔽未通过 VPN 的连接”（部分 ROM 称为“阻止未使用 VPN 的连接”或系统级 kill switch）。

本项目不会自动修改手机 VPN 配置，也不依赖 ADB 完成日常共享。

## 开发注意

- PowerShell 脚本和 CMD 文件使用 UTF-8 BOM 与 CRLF，以兼容 Windows PowerShell 5.1。
- 防火墙规则前缀为 `VpnTether-OnlyVpn-*`。
- 严格模式会影响不读取系统代理的桌面程序；需要额外放行时，应基于最小目的地址、端口和程序路径显式配置。
- 引用函数时建议使用“函数名 @ SHA256 前 16 位”，避免依赖容易变化的行号。

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
