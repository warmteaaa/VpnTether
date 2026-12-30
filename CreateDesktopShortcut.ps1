[CmdletBinding()]
param([switch]$DoNotOpen)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$exe = Join-Path $root 'VpnTether.exe'
if (-not (Test-Path -LiteralPath $exe)) {
    throw '没有找到 VpnTether.exe，请保持桌面程序文件完整。'
}

$desktop = [Environment]::GetFolderPath('Desktop')
$shortcutPath = Join-Path $desktop 'VpnTether.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $exe
$shortcut.WorkingDirectory = $root
$shortcut.IconLocation = "$exe,0"
$shortcut.Description = 'VpnTether —— 把手机的 VPN 通过 USB 共享给这台电脑'
$shortcut.Save()

# 记录安装路径：桌面程序被挪到别处时，GUI 靠这个键找回真实目录（2026-12-29）。
try {
    $installKey = 'HKCU:\Software\VpnTether'
    if (-not (Test-Path -LiteralPath $installKey)) { New-Item -Path $installKey -Force | Out-Null }
    New-ItemProperty -Path $installKey -Name 'InstallPath' -Value $root -PropertyType String -Force | Out-Null
} catch { }

Write-Output "桌面快捷方式已创建：VpnTether"
if (-not $DoNotOpen) { Start-Process -FilePath $exe -WorkingDirectory $root }
