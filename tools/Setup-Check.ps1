[CmdletBinding()]
param(
    [switch]$Fix,          # 自动修复能自动修的项
    [switch]$Install,      # 顺便安装计划任务
    [int]$Port = 10808
)
# 跨设备环境自检与适配（2026-12-29 新增）
# 目的：把这个软件从「本机专用」变成「拿到别的电脑上就能跑」。
# 用法：
#   1) 双击「VpnTether-环境自检.cmd」      → 只体检，输出报告，不改任何东西
#   2) 双击「VpnTether-一键适配.cmd」      → 体检 + 自动修复 + 安装计划任务
#   3) powershell -File tools\Setup-Check.ps1 -Fix -Install
#
# 设计原则：
#   · 只读体检绝不改系统（不加 -Fix 时零副作用，可放心在别人的电脑上跑）
#   · 每一项都写清楚「缺什么、怎么补、补完怎么验」
#   · 修不了的（需要装软件/需要手机操作）明确列成「需要你来做」，并给步骤
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$dataDir = Join-Path $root 'data'
if (-not (Test-Path -LiteralPath $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }

$script:FixList = New-Object System.Collections.ArrayList
$script:TodoList = New-Object System.Collections.ArrayList
$script:PassList = New-Object System.Collections.ArrayList

function Write-Head([string]$t) {
    Write-Output ''
    Write-Output ('===== ' + $t + ' =====')
}
function Add-Pass([string]$t) { [void]$script:PassList.Add($t); Write-Output ('  [OK]   ' + $t) }
function Add-Fix([string]$t) { [void]$script:FixList.Add($t); Write-Output ('  [FIX]  ' + $t) }
function Add-Todo([string]$t) { [void]$script:TodoList.Add($t); Write-Output ('  [TODO] ' + $t) }

Write-Output ('手机 VPN 共享 · 跨设备环境自检    ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
Write-Output ('安装目录：' + $root)
Write-Output ('计算机：' + $env:COMPUTERNAME + '   用户：' + $env:USERNAME)

# ---------- 1. 必要文件 ----------
Write-Head '1. 必要文件'
foreach ($f in @('VpnTether.ps1', 'VpnTether.exe', 'VpnTetherGui.cs')) {
    if (Test-Path -LiteralPath (Join-Path $root $f)) { Add-Pass ($f + ' 存在') } else { Add-Todo ('缺少 ' + $f) }
}
if (-not (Test-Path -LiteralPath (Join-Path $root 'tools\OnlyVpnFirewall.ps1'))) { Add-Todo '缺少 tools\OnlyVpnFirewall.ps1（防火墙模式不可用，但代理模式仍可用）' } else { Add-Pass 'tools\OnlyVpnFirewall.ps1 存在' }

# ---------- 2. PowerShell 版本 ----------
Write-Head '2. PowerShell 版本'
$ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (Test-Path -LiteralPath $ps51) { Add-Pass ('Windows PowerShell 5.1 存在：' + $ps51) } else { Add-Todo '找不到 powershell.exe 5.1（计划任务依赖它）' }
Write-Output ('  当前会话版本：' + $PSVersionTable.PSVersion.ToString())

# ---------- 3. 端口占用 ----------
Write-Head ('3. 代理端口 ' + $Port + ' 冲突检查')
$inUse = $false
try {
    $c = New-Object System.Net.Sockets.TcpClient
    $a = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
    if ($a.AsyncWaitHandle.WaitOne(500)) { $c.EndConnect($a); $inUse = $true }
    $c.Close()
} catch { }
if ($inUse) {
    Write-Output ('  端口 ' + $Port + ' 已被占用 —— 如果手机代理用的是别的端口，改用那个端口（各 cmd 里的 -Port 参数）')
} else { Add-Pass ('端口 ' + $Port + ' 空闲') }

# ---------- 4. adb（界面路线必需） ----------
Write-Head '4. adb（手机界面自动化路线）'
$adb = $null
# 发布包自带的 adb 优先（打包脚本把 adb.exe + 两个 DLL 放进 adb\ 子目录）。
# 目标电脑没装 Android SDK 时，这条是唯一能用的 adb —— 必须排在所有自动搜索之前，
# 否则自检会误报「没找到 adb」，而主脚本其实用的是包内那份（两边口径必须一致）。
$bundledAdb = Join-Path $root 'adb\adb.exe'
if (Test-Path -LiteralPath $bundledAdb) { $adb = $bundledAdb }
if (-not $adb -and $env:PHONEVPN_ADB -and (Test-Path -LiteralPath $env:PHONEVPN_ADB)) { $adb = $env:PHONEVPN_ADB }
if (-not $adb) {
    $pf86 = [Environment]::GetFolderPath('ProgramFilesX86')
    foreach ($b2 in @($env:ProgramFiles, $pf86, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, $env:ProgramData)) {
        if (-not $b2) { continue }
        foreach ($rel in @('Android\Sdk\platform-tools\adb.exe', 'Android\platform-tools\adb.exe')) {
            $p = Join-Path $b2 $rel
            if (Test-Path -LiteralPath $p) { $adb = $p; break }
        }
        if ($adb) { break }
    }
}
if (-not $adb) {
    try {
        $hit = Get-ChildItem -Path 'C:\', 'D:\', 'E:\' -Filter 'adb.exe' -File -Recurse -Depth 4 -ErrorAction SilentlyContinue |
            Where-Object { $_.DirectoryName -match 'platform-tools|adb' } | Select-Object -First 1
        if ($hit) { $adb = $hit.FullName }
    } catch { }
}
if (-not $adb) {
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { $adb = $cmd.Source }
}
if ($adb) {
    Add-Pass ('找到 adb：' + $adb)
    $dev = (& $adb devices 2>&1) -join ' | '
    Write-Output ('  adb devices：' + $dev)
    if ($dev -match '\tdevice') { Add-Pass '已检测到手机（USB 调试已授权）' }
    else { Add-Todo '没有检测到已授权的手机：插好数据线 → 手机上打开「USB 调试」→ 弹窗点「允许」（建议勾「始终允许」）' }
} else {
    Add-Todo '没找到 adb：界面路线（自动点手机上的 USB 共享开关）不可用。装一个即可：手机厂商的「手机助手」自带 adb，或安装 Android Platform Tools 后把 adb.exe 路径写进环境变量 PHONEVPN_ADB'
}

# ---------- 5. 手机 USB 共享网卡 ----------
Write-Head '5. 手机 USB 共享网卡'
$rnd = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)' })
if ($rnd.Count -gt 0) {
    foreach ($a in $rnd) { Add-Pass ('检测到手机共享网卡：' + $a.Name + '（' + $a.InterfaceDescription + '）') }
} else {
    Add-Todo '当前没有手机 USB 共享网卡 —— 这是正常的（没插手机）。插上数据线并打开手机「USB 共享网络」后就会出现'
}

# ---------- 6. 计划任务 ----------
Write-Head '6. 计划任务 VpnTether'
$task = Get-ScheduledTask -TaskName VpnTether -ErrorAction SilentlyContinue
if ($null -ne $task) {
    Add-Pass ('任务已存在，状态：' + $task.State)
    $oldPath = ''
    foreach ($a in $task.Actions) { if ($a.Arguments -match '-File\s+"?([^"\s]+)') { $oldPath = $Matches[1] } }
    $expected = Join-Path $root 'VpnTether.ps1'
    if ($oldPath -and ($oldPath -ne $expected)) {
        Add-Fix ('任务指向旧路径：' + $oldPath + ' → 应改为 ' + $expected + '（换目录/换电脑后必须修）')
        if ($Fix) {
            try {
                $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $args = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $expected + '" -Action Watch -Port ' + $Port + ' -PollSeconds 1'
                $act = New-ScheduledTaskAction -Execute $psExe -Argument $args -WorkingDirectory $root
                $trg = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
                $pr = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
                $st = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
                Register-ScheduledTask -TaskName VpnTether -Action $act -Trigger $trg -Principal $pr -Settings $st -Description '手机 USB VPN 共享自动配置' -Force | Out-Null
                Add-Pass '已把计划任务改到新路径'
            } catch { Add-Todo ('计划任务改路径失败：' + $_.Exception.Message) }
        }
    }
} else {
    Add-Fix '计划任务未安装'
    if ($Fix -or $Install) {
        try {
            $psExe2 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $expected2 = Join-Path $root 'VpnTether.ps1'
            $args2 = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $expected2 + '" -Action Watch -Port ' + $Port + ' -PollSeconds 1'
            $act2 = New-ScheduledTaskAction -Execute $psExe2 -Argument $args2 -WorkingDirectory $root
            $trg2 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            $pr2 = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
            $st2 = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName VpnTether -Action $act2 -Trigger $trg2 -Principal $pr2 -Settings $st2 -Description '手机 USB VPN 共享自动配置' -Force | Out-Null
            Add-Pass '已安装计划任务'
        } catch { Add-Todo ('计划任务安装失败：' + $_.Exception.Message) }
    }
}

# ---------- 7. 系统代理状态 ----------
Write-Head '7. 系统代理'
try {
    $reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    # StrictMode 2.0 下属性不存在会直接抛，所以逐个判断再读
    $pe = 0; $psrv = ''
    if ($reg.PSObject.Properties['ProxyEnable']) { $pe = [int]$reg.ProxyEnable }
    if ($reg.PSObject.Properties['ProxyServer']) { $psrv = [string]$reg.ProxyServer }
    Write-Output ('  ProxyEnable = ' + $pe + '   ProxyServer = ' + $psrv)
    if ($pe -eq 1) { Add-Pass ('系统代理已开启（走手机代理 ' + $psrv + '）') } else { Add-Pass '系统代理已关闭（直连）' }
} catch { Add-Todo ('读系统代理失败：' + $_.Exception.Message) }
Write-Output ''
Write-Output '自检完成。以上 [TODO] 项需要你按提示处理；[FIX] 项用 -Fix 参数可自动修。'
if ($Install) {
    Write-Output ''
    Write-Output '正在安装计划任务……'
    try {
        & (Join-Path $root 'VpnTether.ps1') -Action Install -Port $Port
    } catch { Write-Output ('安装失败：' + $_.Exception.Message) }
}
