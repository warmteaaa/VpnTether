# 一键打包：把本目录整理成一个可直接拷到别人电脑上运行的发布包
# 用法：双击「VpnTether-打包.cmd」或  powershell -File tools\Package.ps1 -OutputDir ..\release
#
# 设计要点：
#   · 自带 adb（adb.exe + AdbWinApi.dll + AdbWinUsbApi.dll）—— 别的电脑上没装 Android SDK 也能用；
#   · 不打包 data\ 目录 —— 本机的原始代理备份、暂停标记、日志不能带到别人电脑上；
#   · 打包后自动写 VERSION.txt（含每个文件的 SHA256），便于核对；
#   · cmd 文件统一重写为 UTF-8(BOM) + CRLF，避免中文乱码；
#   · 打包完不自动安装、不自动改任何系统状态 —— 只产出文件。
param(
    [string]$SourceDir = '',
    [string]$OutputDir = '',
    [switch]$IncludeAdb,
    [switch]$SkipCompile
)

$ErrorActionPreference = 'Stop'
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)

if (-not $SourceDir) { $SourceDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }
if (-not $OutputDir) { $OutputDir = Join-Path (Split-Path -Parent $SourceDir) ('release-VpnTether-' + (Get-Date -Format 'yyyyMMdd-HHmm')) }

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'

function Write-Step($t) { Write-Output ('' ) ; Write-Output ('=== ' + $t + ' ===') }

Write-Step '1. 编译桌面程序'
if (-not $SkipCompile) {
    $guiSrc = Join-Path $SourceDir 'VpnTetherGui.cs'
    if (Test-Path -LiteralPath $guiSrc) {
        if (-not (Test-Path -LiteralPath $csc)) { throw ('找不到 C# 编译器：' + $csc) }
        $exeOut = Join-Path $SourceDir 'VpnTether.exe'
        Get-CimInstance -ClassName Win32_Process -Filter "Name='VpnTether.exe'" -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Output ('  关闭正在运行的桌面程序 PID ' + $_.ProcessId); Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 800
        Push-Location $SourceDir
        try {
            & $csc /target:winexe /win32icon:VpnTether.ico /out:VpnTether.exe /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Net.NetworkInformation.dll /reference:System.Web.Extensions.dll VpnTetherGui.cs
            if ($LASTEXITCODE -ne 0) { throw ('编译失败，退出码 ' + $LASTEXITCODE) }
        } finally { Pop-Location }
        Write-Output ('  已编译 VpnTether.exe（' + (Get-Item -LiteralPath $exeOut).Length + ' 字节）')
    } else {
        Write-Output '  找不到 VpnTetherGui.cs，跳过编译（沿用现有 exe）'
    }
} else {
    Write-Output '  已指定 -SkipCompile，跳过编译'
}

Write-Step '2. 准备输出目录'
if (Test-Path -LiteralPath $OutputDir) {
    Write-Output ('  输出目录已存在，清空后重建：' + $OutputDir)
    Get-ChildItem -LiteralPath $OutputDir -Force | ForEach-Object {
        if ($_.PSIsContainer) { [System.IO.Directory]::Delete($_.FullName, $true) }
        else { [System.IO.File]::Delete($_.FullName) }
    }
} else {
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
}

Write-Step '3. 复制程序文件'
$files = @(
    'VpnTether.ps1',
    'VpnTether.exe',
    'VpnTetherGui.cs',
    'VpnTether.ico',
    'VpnTether.png',
    'CreateDesktopShortcut.ps1',
    '使用说明.md',
    '部署与打包说明.md',
    'VERSION.txt'
)
foreach ($f in $files) {
    $src = Join-Path $SourceDir $f
    if (Test-Path -LiteralPath $src) {
        Copy-Item -LiteralPath $src -Destination (Join-Path $OutputDir $f) -Force
        Write-Output ('  + ' + $f)
    } else {
        Write-Output ('  - ' + $f + '（源目录没有，跳过）')
    }
}

Write-Step '4. 复制 cmd 入口'
$cmdDir = Join-Path $OutputDir ''
$cmdSource = Join-Path $SourceDir ''
Get-ChildItem -LiteralPath $SourceDir -Filter '*.cmd' -File -ErrorAction SilentlyContinue | ForEach-Object {
    $target = Join-Path $OutputDir $_.Name
    $text = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8)
    if ($text.Length -gt 0 -and [int]$text[0] -eq 0xFEFF) { $text = $text.Substring(1) }
    $text = $text -replace "`r`n", "`n"
    $text = $text -replace "`n", "`r`n"
    [System.IO.File]::WriteAllText($target, $text, $Utf8Bom)
    Write-Output ('  + ' + $_.Name)
}

Write-Step '5. 复制 tools'
$toolsOut = Join-Path $OutputDir 'tools'
New-Item -ItemType Directory -Path $toolsOut -Force | Out-Null
foreach ($t in @('OnlyVpnFirewall.ps1', 'Setup-Check.ps1', 'Package.ps1')) {
    $src = Join-Path (Join-Path $SourceDir 'tools') $t
    if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $toolsOut $t) -Force; Write-Output ('  + tools\' + $t) }
    else { Write-Output ('  - tools\' + $t + '（缺少）') }
}

Write-Step '6. 自带 adb'
$adbOut = Join-Path $OutputDir 'adb'
if ($IncludeAdb) {
    $adbSrc = $null
    foreach ($c in @($env:PHONEVPN_ADB, 'D:\Program Files (x86)\pcsuite\adb_41\adb.exe')) {
        if ($c -and (Test-Path -LiteralPath $c)) { $adbSrc = $c; break }
    }
    if (-not $adbSrc) {
        $cmd = Get-Command adb -ErrorAction SilentlyContinue
        if ($cmd) { $adbSrc = $cmd.Source }
    }
    if ($adbSrc) {
        New-Item -ItemType Directory -Path $adbOut -Force | Out-Null
        Copy-Item -LiteralPath $adbSrc -Destination (Join-Path $adbOut 'adb.exe') -Force
        Get-ChildItem -LiteralPath (Split-Path -Parent $adbSrc) -Filter 'AdbWin*.dll' -File -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $adbOut $_.Name) -Force
        }
        Write-Output ('  已打包 adb：' + $adbSrc)
    } else {
        Write-Output '  找不到 adb，跳过（目标电脑需自行安装 adb 或设置 PHONEVPN_ADB）'
    }
} else {
    Write-Output '  未指定 -IncludeAdb，跳过（如需自带 adb 加上该开关）'
}

Write-Step '7. 写 VERSION.txt'
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add(('版本：' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
    [void]$lines.Add('说明：手机 VPN 自动共享 —— 发布包文件清单与哈希')
    [void]$lines.Add('')
    foreach ($item in (Get-ChildItem -LiteralPath $OutputDir -Recurse -File | Sort-Object FullName)) {
        $rel = $item.FullName.Substring($OutputDir.Length).TrimStart('\')
        $hash = ([BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($item.FullName))) -replace '-', '')
        [void]$lines.Add(('  ' + $rel.PadRight(46) + '  ' + $item.Length.ToString().PadLeft(9) + '  '+ $hash.Substring(0,16)))
    }
    [System.IO.File]::WriteAllText((Join-Path $OutputDir 'VERSION.txt'), ($lines -join "`r`n") + "`r`n", $Utf8Bom)
} finally { $sha.Dispose() }
Write-Output ('  已写 VERSION.txt（' + (Get-ChildItem -LiteralPath $OutputDir -Recurse -File).Count + ' 个文件）')

Write-Step '完成'
Write-Output ('发布包：' + $OutputDir)
Write-Output ''
Write-Output '接下来在目标电脑上：'
Write-Output '  1) 解压整个文件夹（不要只拷 exe，脚本和 adb 是必需的）'
Write-Output '  2) 双击「VpnTether-首次安装.cmd」—— 自检 + 适配 + 注册开机自启 + 建桌面快捷方式，一步到位'
Write-Output '  3) 手机开「USB 共享网络」→ V2VPN 勾「允许局域网连接」（无需 USB 调试）'
Write-Output '  4) 电脑点「安全连接」：国内出口会提示并恢复普通上网；非国内出口会先开严格防火墙再接管'
Write-Output '  5) 为覆盖手机上游 VPN 断开的瞬时窗口，请在手机侧开启「始终开启 VPN / 屏蔽未通过 VPN 的连接」'