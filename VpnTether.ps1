[CmdletBinding()]
param(
    # -ForceFirewall：强制现场重扫防火墙规则（GUI 操作防火墙后用；平时复用磁盘缓存即可）。
    [switch]$ForceFirewall,
    # -SkipDrift：现场读规则但跳过较慢的漂移检查（GUI 防火墙动作后的快速刷新）。
    [switch]$SkipDrift,
    [ValidateSet('Install', 'Watch', 'Once', 'Tether', 'Restore', 'Status', 'StatusJson', 'Uninstall', 'KillSwitch')]
    [string]$Action = 'Watch',
    [int]$Port = 10808,
    [ValidateRange(1, 30)]
    [int]$PollSeconds = 1,
    [switch]$NoAutoTether,
    [switch]$NoKillSwitch,
    [string]$BlackholeProxy = '127.0.0.1:1',
    [ValidateRange(1, 10)]
    [int]$KillSwitchFailCount = 1,
    [ValidateRange(0, 600)]
    [int]$KillSwitchGraceSeconds = 0,
    [ValidateRange(0, 3600)]
    [int]$KillSwitchCooldownSeconds = 0
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# 控制台输出编码（UTF-8）的设置已挪到文件末尾（所有函数定义之后、switch 之前）：
# 这样设置失败时 catch 里能调用 Write-Log 把失败写进日志，而不是静默吞掉。

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $ScriptRoot 'data'
$BackupFile = Join-Path $DataDir 'original-proxy.json'
$PauseFile = Join-Path $DataDir 'manual-restore-pause.json'
$StateFile = Join-Path $DataDir 'last-state.json'
# 供桌面程序读取的状态快照（由脚本产出，GUI 只读）
$StatusJsonFile = Join-Path $DataDir 'status.json'
$LogFile = Join-Path $DataDir 'bridge.log'
$TaskName = 'VpnTether'
$RegistryPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$DefaultBypass = '<local>;localhost;127.*;10.*;192.168.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*'

# 防断网（fail-closed）相关：用户级封堵，VPN 不可用时把系统代理指向黑洞地址。
$KillSwitchFile = Join-Path $DataDir 'killswitch.json'
# 防断网开关的状态文件（2026-12-29 新增）：内容为 on / off。
# 为什么不用计划任务参数当唯一真值：开关一次要重装计划任务（10–25 秒），而且
# 一次性状态进程读不到后台任务的真实参数 → 卡片显示的是改动前的状态。
$KillSwitchStateFile = Join-Path $DataDir 'killswitch.state'
# 防火墙快照的磁盘缓存（2026-12-29 新增）：
# 现场扫一遍防火墙规则 + 漂移检查要 9–11 秒，而后台监控每 30 轮才刷新一次快照，
# 所以把快照落到磁盘，一次性进程（动作结束后的状态刷新）直接复用，不必重扫。
$FirewallSnapshotCacheFile = Join-Path $DataDir 'firewall-snapshot.json'
# 「仅VPN出站」防火墙模式的备份文件：存在 = 电脑处于管理员级「只放行到手机代理」状态（见 tools\OnlyVpnFirewall.ps1）。
$OnlyVpnFwBackupFile = Join-Path $DataDir 'onlyvpn-firewall-backup.json'
$KillSwitchEnabled = -not $NoKillSwitch
$script:KillSwitchSuspectCount = 0
$script:KillSwitchInternetMissCount = 0
$script:KillSwitchGraceUntil = [datetime]::MinValue
$script:KillSwitchLastInternetProbe = [datetime]::MinValue
$script:KillSwitchEnteredAt = $null
$script:KillSwitchManagedServer = ''

$AutoTether = -not $NoAutoTether
$script:AdbEnvironmentReady = $false
$script:LastTetherSettingsOpen = (Get-Date).AddMinutes(-10)
# 日志去重用（R-8）：同一句话 5 分钟内只记一次，重复次数另行合并成一行。
$script:LastLogText = ''
$script:LastLogTime = [datetime]::MinValue
$script:LastLogCount = 0
# 防火墙规则漂移检测的轮次计数（R-8）。
$script:KillSwitchRoundCount = 0
# 防火墙状态快照缓存（读防火墙规则约 700 ms，不能每轮都读）
$script:FirewallSnapshot = $null
# 任务状态缓存（StrictMode 2.0 下未声明的变量会直接报错，脚本级变量必须先初始化）。
$script:TaskStateCache = ""
$script:TaskStateCacheAt = Get-Date

function Ensure-DataDirectory {
    if (-not (Test-Path -LiteralPath $DataDir)) {
        New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    }
}

function Get-AdbPath {
    # 跨设备可移植性（2026-12-29）：原来第 2 条候选是本机写死的 'D:\Program Files (x86)\pcsuite\adb_41\adb.exe'，
    # 换设备必然失配。现在改为「环境变量 → 常见 SDK/模拟器目录 → 全盘按文件名搜 → PATH」四段式。
    $candidates = @()
    # 发布包自带的 adb（打包脚本会把 adb.exe + AdbWinApi.dll + AdbWinUsbApi.dll 放进 adb\ 子目录）。
    # 目标电脑没装 Android SDK 时，这条是唯一能用的 adb —— 必须排在所有自动搜索之前。
    $bundledAdb = Join-Path $ScriptRoot 'adb\adb.exe'
    if (Test-Path -LiteralPath $bundledAdb) { $candidates += $bundledAdb }
    if ($env:PHONEVPN_ADB) { $candidates += $env:PHONEVPN_ADB }
    $pf86 = [Environment]::GetFolderPath('ProgramFilesX86')
    foreach ($b2 in @($env:ProgramFiles, $pf86, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, $env:ProgramData)) {
        if (-not $b2) { continue }
        $candidates += (Join-Path $b2 'Android\Sdk\platform-tools\adb.exe')
        $candidates += (Join-Path $b2 'Android\platform-tools\adb.exe')
    }
    # 常见手机厂商/模拟器自带的 adb（含本机的 pcsuite）
    $vendorHints = @('pcsuite\adb', 'Nox\bin', 'MuMuPlayer\vmonitor\bin', 'LDPlayer\LDPlayer9', 'BlueStacks_nxt', 'AppData\Local\Android\Sdk')
    foreach ($b2 in @($env:ProgramFiles, $pf86, $env:LOCALAPPDATA, $env:APPDATA, 'D:\', 'C:\')) {
        if (-not $b2 -or -not (Test-Path -LiteralPath $b2)) { continue }
        foreach ($h in $vendorHints) { $candidates += (Join-Path $b2 ($h + '\adb.exe')) }
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    # 全盘按文件名找（Depth 限制，避免太慢）；找不到再走 PATH
    try {
        $hit = Get-ChildItem -Path 'C:\', 'D:\', 'E:\' -Filter 'adb.exe' -File -Recurse -Depth 4 -ErrorAction SilentlyContinue |
            Where-Object { $_.DirectoryName -match 'platform-tools|adb' } | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    } catch { }
    $command = Get-Command adb -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function Initialize-AdbEnvironment {
    if ($script:AdbEnvironmentReady) { return }
    # adb.exe 需要同目录的 AdbWinApi.dll / AdbWinUsbApi.dll；用包内自带 adb 时把它的目录加进 PATH。
    $bundledDir = Join-Path $ScriptRoot 'adb'
    if (Test-Path -LiteralPath (Join-Path $bundledDir 'adb.exe')) {
        $currentPath = [string]$env:PATH
        if ($currentPath -notlike ('*' + $bundledDir + '*') -and $currentPath -notlike ('*' + $bundledDir + ';*')) {
            $env:PATH = $bundledDir + ';' + $currentPath
        }
    }
    # 跨设备可移植性（2026-12-29）：旧版本机 ADB home 绝对路径已移除，
    # 换设备必然不存在 → 整段不执行。现在改为「优先用当前用户的 .android；没有就用脚本目录下的 data\adbhome」，
    # 并且只有在目标目录真的存在时才改 HOME/USERPROFILE（避免把 USERPROFILE 指到不存在的目录导致 adb 行为异常）。
    $adbHome = ''
    $defaultAdbHome = Join-Path $env:USERPROFILE '.android'
    if (Test-Path -LiteralPath $defaultAdbHome) { $adbHome = $defaultAdbHome }
    if (-not $adbHome) {
        $localAdbHome = Join-Path $DataDir 'adbhome'
        if (Test-Path -LiteralPath $localAdbHome) { $adbHome = $localAdbHome }
    }
    if ($adbHome) {
        $env:HOME = $adbHome
        $env:USERPROFILE = $adbHome
        $env:ANDROID_USER_HOME = $adbHome
    }
    $script:AdbEnvironmentReady = $true
}

function Invoke-NativeStdout {
    # 实测（2026-12-28 20:44–20:57）：脚本级 $ErrorActionPreference='Stop' 下，原生命令只要往 stderr
    # 写一行（如 adb 守护进程刚被结束时那句 "* daemon not running; starting now"），
    # `2>&1 | Out-String` 会抛 RemoteException 进 catch —— 于是「adb 在、只是重启了守护进程」
    # 被误判成 NoAdb「未找到 ADB 工具」，日志连续 13 分钟都这么写。
    # 这里只在这一次调用期间把 stderr 放开为 Continue，并且只返回 stdout（过滤掉 ErrorRecord），
    # 不把 stderr 的提示文字混进页面 XML / 文本结果里。
    # -IncludeStderr：默认关（XML/文本解析必须干净）；调用方需要看 adb 的报错
    # （如 "error: device offline"、"no permissions"，它们走 stderr）时显式打开。
    param([string]$FilePath, [string[]]$Arguments, [switch]$IncludeStderr)
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $chunks = & $FilePath @Arguments 2>&1
    } finally {
        $ErrorActionPreference = $prev
    }
    $out = @()
    $err = @()
    foreach ($item in @($chunks)) {
        if ($item -is [string]) { $out += $item }
        elseif ($IncludeStderr) { $err += [string]$item }
    }
    $lines = @($out)
    if ($IncludeStderr -and $err.Count -gt 0) { $lines += $err }
    return ($lines -join "`r`n")
}

function Get-AdbDevice {
    $adb = Get-AdbPath
    if (-not $adb) { return [pscustomobject]@{ State = 'NoAdb'; Serial = ''; AdbPath = '' } }
    Initialize-AdbEnvironment
    try {
        # 带 stderr：adb 自己起不来时（守护进程被换版本、被杀）错误只写 stderr，stdout 是空的。
        # 老代码不取 stderr → 这类情况被误判成「没插手机」（NoDevice），与事实不符。
        $raw = Invoke-NativeStdout -FilePath $adb -Arguments @('devices') -IncludeStderr
    } catch {
        return [pscustomobject]@{ State = 'NoAdb'; Serial = ''; AdbPath = $adb }
    }
    # adb 能正常列设备时一定打印这一行表头；没有它 = adb 自身不可用（不是「没插手机」）。
    if ($raw -notmatch 'List of devices attached') {
        $detail = ($raw -replace "`r?`n", ' ').Trim()
        Write-Log "adb devices 未正常返回（视作 ADB 不可用）：$detail"
        return [pscustomobject]@{ State = 'NoAdb'; Serial = ''; AdbPath = $adb }
    }
    $rows = @()
    foreach ($line in ($raw -split "`r?`n")) {
        # adb 的状态不止 5 种：authorizing / connecting / no permissions / unknown 也会出现。
        # 原白名单把它们一律丢掉 → 一条 row 都没有 → 返回 NoDevice（文案说"没插手机"，与事实不符）。
        # 这里只把它们映射到已有的三个语义（device / unauthorized / offline），不新增 switch 分支。
        if ($line -match '^(\S+)\s+(.+?)\s*$') {
            $serial = $Matches[1]
            $rawState = $Matches[2]
            if ($rawState -match '^device$') { $rows += [pscustomobject]@{ Serial = $serial; State = 'device' } }
            elseif ($rawState -match '^(unauthorized|authorizing|no permissions.*)$') { $rows += [pscustomobject]@{ Serial = $serial; State = 'unauthorized' } }
            elseif ($rawState -match '^(offline|connecting|recovery|sideload|unknown)$') { $rows += [pscustomobject]@{ Serial = $serial; State = 'offline' } }
        }
    }
    if ($rows.Count -eq 0) { return [pscustomobject]@{ State = 'NoDevice'; Serial = ''; AdbPath = $adb } }
    $online = $rows | Where-Object { $_.State -eq 'device' } | Select-Object -First 1
    if ($null -ne $online) { return [pscustomobject]@{ State = 'Device'; Serial = $online.Serial; AdbPath = $adb } }
    $unauthorized = $rows | Where-Object { $_.State -eq 'unauthorized' } | Select-Object -First 1
    if ($null -ne $unauthorized) { return [pscustomobject]@{ State = 'Unauthorized'; Serial = $unauthorized.Serial; AdbPath = $adb } }
    return [pscustomobject]@{ State = 'Offline'; Serial = ($rows[0].Serial); AdbPath = $adb }
}

function Invoke-AdbShell {
    param(
        [string]$AdbPath,
        [string]$Serial,
        [string]$Command,
        [switch]$IncludeError
    )
    $arguments = @()
    if ($Serial) { $arguments += @('-s', $Serial) }
    $arguments += @('shell', $Command)
    try {
        # -IncludeError：默认只回 stdout（XML 解析路径必须干净）；需要看 adb 报错的三处显式打开。
        $output = Invoke-NativeStdout -FilePath $AdbPath -Arguments $arguments -IncludeStderr:$IncludeError
        return $output.Trim()
    } catch {
        return ''
    }
}





function Get-PhoneTetheringGuidance {
    # 2026-12-29 用户拍板：取消一切「操控手机」的操作。
    # 程序不再用 adb 弹设置页、不再点任何开关、不再改手机 USB 功能、不再读手机界面树。
    # 本函数只给一段人话指引 —— 由用户自己在手机上打开 USB 共享。
    return [pscustomobject]@{
        Result = 'Manual'
        Message = '请在手机上打开 USB 共享：设置 → 其他网络与连接（或 WLAN 与网络）→ 个人热点/网络共享 → USB 共享。各品牌叫法略有差异，关键词是「USB 共享」。打开后回到电脑点「安全连接」。'
    }
}
function Invoke-Tether {
    # 「手机 USB 共享」入口：现在只做电脑侧 —— 检测到手机共享网卡就顺带把代理配好；
    # 检测不到就给一段人话指引，由用户自己在手机上打开。
    # 2026-12-29 用户拍板：程序不再操作手机（不弹设置页、不点开关）。
    $link = Get-PhoneLink
    if ($null -eq $link) {
        $guide = Get-PhoneTetheringGuidance
        Write-Log ('未检测到手机 USB 共享：' + $guide.Message)
        Write-Output $guide.Message
        return
    }
    Write-Output ('已检测到手机 USB 共享（' + $link.InterfaceAlias + '，网关 ' + $link.Gateway + '）。')
    if (-not (Wait-ProxyPort -Gateway $link.Gateway -TimeoutSeconds 8)) {
        Write-Output ("手机 " + $link.Gateway + " 的 $Port 端口未开放。请确认 V2VPN 已连接，并开启「允许局域网连接」。")
        return
    }
    $lock = Enter-BridgeLock -TimeoutMs 5000
    if ($null -eq $lock) {
        Write-Output '写锁被占用，本次没有配置代理；请点「安全连接」重试。'
        return
    }
    try {
        Clear-ManualRestorePause
        Set-BridgeProxy -Link $link
    } finally {
        Exit-BridgeLock -Handle $lock
    }
    Write-Output ("已配置好代理：$($link.Gateway):$Port。")
}

function Write-Log {
    param([string]$Message)
    Ensure-DataDirectory
    $now = Get-Date
    # 去重（R-8）：同一句话在 5 分钟内重复出现只记一条；等下一条不同消息到来时补记「重复 N 次」。
    # 起因：Watch 每秒轮询，日志里「手机已接入」一天记了 105 条，真实事件被淹没。
    if ($script:LastLogText -eq $Message -and ($now - $script:LastLogTime).TotalSeconds -lt 300) {
        $script:LastLogCount++
        return
    }
    if ($script:LastLogCount -gt 0 -and $script:LastLogText -ne '') {
        $repeatLine = '{0}  {1}（同一事件重复 {2} 次，已合并）' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $script:LastLogText, $script:LastLogCount
        try { Add-Content -LiteralPath $LogFile -Value $repeatLine -Encoding UTF8 } catch { }
        $script:LastLogCount = 0
    }
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
    $script:LastLogText = $Message
    $script:LastLogTime = $now
}

function Write-State {
    param(
        [string]$Status,
        [string]$Gateway = '',
        [string]$InterfaceAlias = '',
        [string]$Message = ''
    )
    Ensure-DataDirectory
    $payload = [pscustomobject]@{
        Time = (Get-Date).ToString('s')
        Status = $Status
        Gateway = $Gateway
        InterfaceAlias = $InterfaceAlias
        ProxyPort = $Port
        Message = $Message
    }
    $json = $payload | ConvertTo-Json
    # 原子替换，避免 GUI 等读者拿到半截 JSON
    $tmpFile = "$StateFile.tmp"
    try {
        Set-Content -LiteralPath $tmpFile -Value $json -Encoding UTF8
        if (Test-Path -LiteralPath $StateFile) {
            [System.IO.File]::Replace($tmpFile, $StateFile, $null)
        } else {
            [System.IO.File]::Move($tmpFile, $StateFile)
        }
    } catch {
        try { Set-Content -LiteralPath $StateFile -Value $json -Encoding UTF8 } catch { }
        if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ProxyConfig {
    $item = Get-ItemProperty -Path $RegistryPath
    $enabled = 0
    $server = $null
    $override = $null
    if ($item.PSObject.Properties['ProxyEnable']) { $enabled = [int]$item.ProxyEnable }
    if ($item.PSObject.Properties['ProxyServer']) { $server = [string]$item.ProxyServer }
    if ($item.PSObject.Properties['ProxyOverride']) { $override = [string]$item.ProxyOverride }
    [pscustomobject]@{
        ProxyEnable = $enabled
        ProxyEnableWasPresent = [bool]$item.PSObject.Properties['ProxyEnable']
        ProxyServer = $server
        ProxyServerWasPresent = [bool]$item.PSObject.Properties['ProxyServer']
        ProxyOverride = $override
        ProxyOverrideWasPresent = [bool]$item.PSObject.Properties['ProxyOverride']
    }
}

function Save-BackupObject {
    param([object]$Backup)
    Ensure-DataDirectory
    $Backup | ConvertTo-Json | Set-Content -LiteralPath $BackupFile -Encoding UTF8
}

function Initialize-Backup {
    param([object]$Link)
    if (Test-Path -LiteralPath $BackupFile) { return }

    $current = Get-ProxyConfig
    $isManagedByThisBridge = $false
    if ($null -ne $Link -and $current.ProxyServer) {
        $isManagedByThisBridge = ($current.ProxyServer -eq ('{0}:{1}' -f $Link.Gateway, $Port))
    }

    if ($isManagedByThisBridge) {
        # 本机首次部署前已经由本桥接方案临时设置过代理；原始状态是直连。
        $backup = [pscustomobject]@{
            ProxyEnable = 0
            ProxyEnableWasPresent = $true
            ProxyServer = $null
            ProxyServerWasPresent = $false
            ProxyOverride = $null
            ProxyOverrideWasPresent = $false
        }
    } else {
        $backup = [pscustomobject]@{
            ProxyEnable = $current.ProxyEnable
            ProxyEnableWasPresent = $current.ProxyEnableWasPresent
            ProxyServer = $current.ProxyServer
            ProxyServerWasPresent = $current.ProxyServerWasPresent
            ProxyOverride = $current.ProxyOverride
            ProxyOverrideWasPresent = $current.ProxyOverrideWasPresent
        }
    }
    Save-BackupObject -Backup $backup
    Write-Log '已保存原始 Windows 代理配置。'
}

function Update-WinInetProxy {
    if (-not ('VpnTether.WinInet' -as [type])) {
        Add-Type -Namespace VpnTether -Name WinInet -MemberDefinition @'
[DllImport("wininet.dll", SetLastError=true)]
public static extern bool InternetSetOption(IntPtr hInternet, int option, IntPtr buffer, int length);
'@
    }
    [void][VpnTether.WinInet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
    [void][VpnTether.WinInet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
}

function Get-PhoneLink {
    # 2026-12-29 实测提速（重要）：原来用 Get-NetAdapter -IncludeHidden + Get-NetIPConfiguration，
    # 实测一次要 1–5 秒。后台监控每轮都要调它 → 防断网所谓的「零延迟」其实被拖成 5–6 秒一轮，
    # 一次卡片操作的状态刷新也要多等好几秒。
    # 现在优先用 .NET 的 NetworkInformation（实测 80 毫秒），字段一一对应：
    #   Name → InterfaceAlias；Description → 认 RNDIS/USB；
    #   GetIPProperties().GatewayAddresses → 网关；UnicastAddresses → 本机 IPv4；
    #   GetPhysicalAddress() → MAC（判断是不是同一根线，语义与原来一致）。
    # 认不出来（.NET 命名与 Windows 不一致等）就退回原来的慢路径，行为完全不变。
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            $desc = [string]$nic.Description
            if ($desc -notmatch 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)') { continue }
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            $props = $null
            try { $props = $nic.GetIPProperties() } catch { $props = $null }
            if ($null -eq $props) { continue }
            $gateway = ''
            foreach ($g in @($props.GatewayAddresses)) {
                if ($g.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $t = [string]$g.Address
                if ($t -and $t -ne '0.0.0.0') { $gateway = $t; break }
            }
            if (-not $gateway) { continue }
            $address = ''
            foreach ($u in @($props.UnicastAddresses)) {
                if ($u.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $t = [string]$u.Address
                if ($t -and $t -ne '0.0.0.0') { $address = $t; break }
            }
            if (-not $address) { continue }
            $mac = ''
            try {
                $raw = [string]$nic.GetPhysicalAddress().ToString()
                if ($raw -and $raw.Length -ge 12) { $mac = ($raw -replace '(..)(?=.)', '$1-') }
            } catch { $mac = '' }
            return [pscustomobject]@{
                InterfaceAlias = [string]$nic.Name
                InterfaceGuid = [string]$nic.Id
                InterfaceIndex = 0
                MacAddress = $mac
                Gateway = $gateway
                ComputerAddress = $address
            }
        }
    } catch { }
    # —— 退回原来的慢路径（.NET 认不出时用，行为与旧版完全一致）——
    $adapters = Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)'
    }
    foreach ($adapter in $adapters) {
        # 拔线瞬间会抛「找不到任何 InterfaceIndex 属性等于 N 的 MSFT_NetIPInterface 对象」：
        # 网卡刚被系统移除，Get-NetAdapter 还列得出它，但按 ifIndex 查 IP 配置已经查不到了。
        # 这会让整个 Watch 本轮抛异常（2026-12-29 14:03:36 实测），拔线那一轮不写状态、不判防断网。
        # 这里用 SilentlyContinue + try/catch 双保险，把「网卡正好消失」当成「没有手机链路」处理。
        $config = $null
        try {
            $config = Get-NetIPConfiguration -InterfaceIndex $adapter.ifIndex -ErrorAction SilentlyContinue
        } catch {
            $config = $null
        }
        if ($null -eq $config -or $null -eq $config.IPv4DefaultGateway) { continue }
        $gatewayEntry = @($config.IPv4DefaultGateway)[0]
        $gateway = [string]$gatewayEntry.NextHop
        if (-not $gateway -or $gateway -eq '0.0.0.0') { continue }
        $address = ''
        if ($null -ne $config.IPv4Address) {
            $address = [string](@($config.IPv4Address)[0].IPAddress)
        }
        return [pscustomobject]@{
            InterfaceAlias = [string]$adapter.Name
            InterfaceGuid = [string]$adapter.InterfaceGuid
            InterfaceIndex = [int]$adapter.ifIndex
            MacAddress = [string]$adapter.MacAddress
            Gateway = $gateway
            ComputerAddress = $address
        }
    }
    return $null
}

function Get-LinkSignature {
    param([object]$Link)
    if ($null -eq $Link) { return '' }
    # 用网卡 MAC 标识“这一次物理连接”。实测（2026-12-27）：
    #   网关 <手机网关> 重插后可能复用；InterfaceGuid 重插后不变；
    #   只有 MAC 每次枚举 RNDIS 网卡都会重新生成（D6-CE-… → C2-03-…）。
    # 因此 MAC 是“拔下并重新接入”的唯一可靠信号；MAC 缺失时退回 GUID。
    $identity = [string]$Link.MacAddress
    if ([string]::IsNullOrWhiteSpace($identity)) { $identity = [string]$Link.InterfaceGuid }
    return '{0}|{1}|{2}' -f $identity, $Link.Gateway, $Port
}

function Test-ProxyPort {
    param(
        [string]$Gateway,
        [int]$TimeoutMs = 1200
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($Gateway, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($async)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Wait-ProxyPort {
    # 提速（R-8）：原来每 1 秒探一次、每次探测最长再等 1.2 秒，
    # 端口其实早就开了也要多等一整轮才被发现（Invoke-Once 里最坏要等 20 多秒）。
    # 改成「按秒的截止时间 + 250 ms 一次探测、每次探测最多 400 ms」：
    # 端口一开就能在约 0.3 秒内被认出来，总预算不变，失败时反馈更快。
    param(
        [string]$Gateway,
        [int]$TimeoutSeconds = 8
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-ProxyPort -Gateway $Gateway -TimeoutMs 400) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Test-ProxyInternet {
    # TimeoutSec 可调（R-8）：后台监控的 D2 判据继续用 12 秒（不能动，动了假阳性会变多）；
    # 手动「安全连接」只是「连上了没有」的反馈，用 6 秒，避免用户干等 12 秒。
    param(
        [string]$Gateway,
        [int]$TimeoutSec = 12
    )
    try {
        $response = Invoke-WebRequest -Uri 'https://www.gstatic.com/generate_204' `
            -Proxy ('http://{0}:{1}' -f $Gateway, $Port) -TimeoutSec $TimeoutSec -UseBasicParsing
        return ($response.StatusCode -eq 204)
    } catch {
        return $false
    }
}

function Get-ProxyExitInfo {
    # 通过“手机代理本身”查询公网出口，绝不直连探测；结果用于识别中国大陆出口。
    # 国家/地区来自第三方 IP 地理库，只能说明观测到的出口，不能单独证明手机 VPN 的加密状态。
    param([string]$Gateway, [int]$TimeoutSec = 8)
    $proxy = 'http://{0}:{1}' -f $Gateway, $Port
    try {
        $trace = Invoke-WebRequest -Uri 'https://www.cloudflare.com/cdn-cgi/trace' -Proxy $proxy -TimeoutSec $TimeoutSec -UseBasicParsing -Headers @{ 'Cache-Control' = 'no-cache' }
        if ($trace.StatusCode -eq 200 -and $trace.Content -match '(?m)^loc=([A-Z0-9]{2})$') {
            $code = $Matches[1].ToUpperInvariant()
            $ip = ''
            if ($trace.Content -match '(?m)^ip=([^\r\n]+)$') { $ip = $Matches[1].Trim() }
            return [pscustomobject]@{ Ip = $ip; CountryCode = $code; Country = $code; Source = 'Cloudflare' }
        }
    } catch { }
    try {
        # 大陆直连时 Cloudflare/ipinfo 可能不可达；此备用只用于识别明确的中国大陆出口。
        $cnTrace = Invoke-WebRequest -Uri 'https://myip.ipip.net/' -Proxy $proxy -TimeoutSec $TimeoutSec -UseBasicParsing -Headers @{ 'Cache-Control' = 'no-cache' }
        if ($cnTrace.StatusCode -eq 200 -and $cnTrace.Content -match '中国|China') {
            $ip = ''
            $ipMatch = [regex]::Match([string]$cnTrace.Content, '(?<![0-9])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])')
            if ($ipMatch.Success) { $ip = $ipMatch.Value }
            return [pscustomobject]@{ Ip = $ip; CountryCode = 'CN'; Country = 'CN'; Source = 'IPIP.net' }
        }
    } catch { }
    try {
        $response = Invoke-WebRequest -Uri 'https://ipinfo.io/json' -Proxy $proxy -TimeoutSec $TimeoutSec -UseBasicParsing -Headers @{ 'Cache-Control' = 'no-cache' }
        $obj = $response.Content | ConvertFrom-Json
        $code = ([string]$obj.country).ToUpperInvariant()
        if ($response.StatusCode -eq 200 -and $code.Length -eq 2) {
            return [pscustomobject]@{ Ip = [string]$obj.ip; CountryCode = $code; Country = $code; Source = 'ipinfo.io' }
        }
    } catch { }
    return $null
}

function Test-SecureProxyInternet {
    # 安全会话的外网验证同时要求 HTTPS 可达且出口不是中国大陆。
    # 它仍是检测层；真正的路径封堵由常驻内核防火墙负责，不能把检测速度说成零窗口。
    param([string]$Gateway, [int]$TimeoutSec = 8)
    $info = Get-ProxyExitInfo -Gateway $Gateway -TimeoutSec $TimeoutSec
    $script:LastProxyExitInfo = $info
    if ($null -eq $info) { return $false }
    return ([string]$info.CountryCode -notin @('CN', 'XX'))
}

function Test-OnlyVpnFirewallStrict {
    # 只有“严格模式 + 三档 Block + 自有基础规则在位 + 原 Allow 全停用”才允许 Watch 自动写手机代理。
    param([object]$Link = $null)
    if (-not (Test-Path -LiteralPath $OnlyVpnFwBackupFile)) { return $false }
    try {
        $backup = Get-Content -LiteralPath $OnlyVpnFwBackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $backup -or ($backup.PSObject.Properties['Whitelist'] -and [bool]$backup.Whitelist)) { return $false }
        if ($null -ne $Link) {
            if ([string]$backup.Gateway -ne [string]$Link.Gateway -or [string]$backup.InterfaceAlias -ne [string]$Link.InterfaceAlias) { return $false }
        }
        $rules = @(Get-NetFirewallRule -Name 'VpnTether-OnlyVpn-*' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' })
        if ($rules.Count -lt 4) { return $false }
        if (@($rules | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-AllowApp*' }).Count -gt 0) { return $false }
        $otherAllow = @(Get-NetFirewallRule -Direction Outbound -Action Allow -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Name -notlike 'VpnTether-OnlyVpn-*' })
        if ($otherAllow.Count -gt 0) { return $false }
        $profiles = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { $_.Name -in @('Domain', 'Private', 'Public') })
        if ($profiles.Count -ne 3) { return $false }
        return (@($profiles | Where-Object { $_.DefaultOutboundAction -ne 'Block' }).Count -eq 0)
    } catch { return $false }
}

function Enable-OnlyVpnFirewallStrict {
    # 先建立内核封堵，再允许调用方写系统代理。严格模式不建 AllowApp 直连白名单。
    param([object]$Link = $null)
    if (Test-OnlyVpnFirewallStrict -Link $Link) { return 'ok' }
    $fwTool = Join-Path $ScriptRoot 'tools\OnlyVpnFirewall.ps1'
    if (-not (Test-Path -LiteralPath $fwTool)) { return 'missing' }
    try {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $fwTool, '-Mode', 'Enable')
        Write-Output '即将开启严格「仅VPN出站」：不走系统代理的程序（含部分远程控制软件）会被暂停联网。请在 UAC 中点「是」。'
        $started = Get-Date
        $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru -ErrorAction Stop
        if ($proc.ExitCode -eq 0 -and (Test-OnlyVpnFirewallStrict -Link $Link)) { return 'ok' }
        $resultFile = Join-Path $DataDir 'onlyvpn-fw-result.txt'
        if (Test-Path -LiteralPath $resultFile -and (Get-Item -LiteralPath $resultFile).LastWriteTime -ge $started.AddSeconds(-1)) {
            $result = [IO.File]::ReadAllText($resultFile, [Text.Encoding]::UTF8)
            if ($result -match 'NOPHONE') { return 'nophone' }
        }
        Write-Log ('严格防火墙开启后真值复核未通过，进程退出码=' + $proc.ExitCode)
        return 'failed'
    } catch {
        Write-Log ('开启严格仅VPN出站失败：' + $_.Exception.Message)
        return 'failed'
    }
}

# ---- 跨进程写互斥（P0-2）----
# 为什么：Restore（GUI 子进程）、Once（GUI 子进程）、Watch（计划任务进程）三路都会写 HKCU，
# 而 Watch 的"读 pause → 写注册表"之间原本没有临界区：它读到旧判断就会把别人刚写的结果覆盖。
# 用命名 Mutex 而不是锁文件：进程被强杀时内核自动释放，不会留下要人工清理的僵尸锁。
$BridgeLockName = 'Local\VpnTether.Write'
# 界面路线的独立锁：后台监控和「开启手机 USB 共享」会同时去点同一个开关，第二次点会把刚打开的关掉。
$TetherUiLockName = 'Local\VpnTether.UiTether'

function Enter-BridgeLock {
    # 两处用途共用同一套取锁语义：写注册表用 $BridgeLockName，手机界面路线用 $TetherUiLockName。
    # 关键语义：WaitOne 抛 AbandonedMutexException 时，当前线程已经获得了该互斥量
    # （.NET Framework：前一个持有者被终止后，等待者获得所有权并抛此异常），
    # 所以 catch 里置 $acquired = $true 是对的，随后必须由 Exit-BridgeLock 配对 ReleaseMutex。
    # WaitOne 的第二参数 exitContext 保持 $false：超时只返回 $false，不会抛 AbandonedMutexException。
    param([int]$TimeoutMs = 3000, [string]$Name = $BridgeLockName)
    $mutex = New-Object System.Threading.Mutex($false, $Name)
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne($TimeoutMs, $false)
    } catch [System.Threading.AbandonedMutexException] {
        # 上一持有者被强杀：该异常本身即表示锁已归本线程，视为已获得，不能当失败放行。
        $acquired = $true
    }
    if (-not $acquired) {
        try { $mutex.Dispose() } catch { }
        return $null
    }
    return $mutex
}

function Exit-BridgeLock {
    param([object]$Handle)
    if ($null -eq $Handle) { return }
    # ReleaseMutex 失败最常见的原因是「在非持有线程上释放」。
    # 原来两个 catch 都静默吞掉：若持有线程仍然活着，互斥量会被一直占着，
    # 后续所有写入都要等满超时后失败（表现为「锁被焊死」）。所以写进日志而不是吞掉，
    # 并且 Write-Log 再包一层 try，避免它抛异常盖掉调用方 finally 里的原始异常。
    try { $Handle.ReleaseMutex() } catch {
        try { Write-Log ('释放写锁失败（可能是跨线程释放）：' + $_.Exception.Message) } catch { }
    }
    try { $Handle.Dispose() } catch {
        try { Write-Log ('释放写锁句柄失败：' + $_.Exception.Message) } catch { }
    }
}

function Set-BridgeProxy {
    # 调用方必须先持 Enter-BridgeLock 写锁；本函数不加锁（避免嵌套加锁掩盖遗漏）。
    param([object]$Link)
    Initialize-Backup -Link $Link
    $server = '{0}:{1}' -f $Link.Gateway, $Port
    Set-ItemProperty -Path $RegistryPath -Name ProxyEnable -Type DWord -Value 1
    Set-ItemProperty -Path $RegistryPath -Name ProxyServer -Type String -Value $server
    Set-ItemProperty -Path $RegistryPath -Name ProxyOverride -Type String -Value $DefaultBypass
    Update-WinInetProxy
    Write-State -Status 'Connected' -Gateway $Link.Gateway -InterfaceAlias $Link.InterfaceAlias -Message "Windows 系统代理已设置为 $server"
    Write-Log "手机已接入：$($Link.InterfaceAlias)，系统代理已设置为 $server。"
}

function Get-KillSwitchState {
    # 读防断网标记文件；读不到 / 损坏都当作「没有标记」。
    if (-not (Test-Path -LiteralPath $KillSwitchFile)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $KillSwitchFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { return $null }
        return $obj
    } catch {
        return $null
    }
}

function Set-KillSwitchState {
    param(
        [string]$Reason = '',
        [string]$Gateway = '',
        [switch]$Clear
    )
    if ($Clear) {
        if (Test-Path -LiteralPath $KillSwitchFile) {
            Remove-Item -LiteralPath $KillSwitchFile -Force -ErrorAction SilentlyContinue
        }
        return
    }
    Ensure-DataDirectory
    $payload = [pscustomobject]@{
        Time = (Get-Date).ToString('s')
        Reason = $Reason
        Gateway = $Gateway
        Proxy = $BlackholeProxy
    }
    # 原子替换（临时名带 PID + GUID，和 pause 文件同一套理由：并发写不能共用 .tmp）
    $tmpFile = "$KillSwitchFile.tmp.$PID." + ([Guid]::NewGuid().ToString('N'))
    $payload | ConvertTo-Json | Set-Content -LiteralPath $tmpFile -Encoding UTF8
    if (Test-Path -LiteralPath $KillSwitchFile) {
        try {
            [System.IO.File]::Replace($tmpFile, $KillSwitchFile, $null)
        } catch {
            Remove-Item -LiteralPath $KillSwitchFile -Force -ErrorAction SilentlyContinue
            [System.IO.File]::Move($tmpFile, $KillSwitchFile)
        }
    } else {
        [System.IO.File]::Move($tmpFile, $KillSwitchFile)
    }
}

function Test-KillSwitchActive {
    # 以注册表为真值：当前系统代理是否正指向黑洞地址。
    $current = Get-ProxyConfig
    if ([string]::IsNullOrWhiteSpace([string]$current.ProxyServer)) { return $false }
    return ($current.ProxyServer -eq $BlackholeProxy)
}

function Enter-KillSwitch {
    # 进入防断网：把系统代理改写为黑洞地址（ProxyEnable 保持 1 → 走代理的应用连不上，而不是直连）。
    # 调用方不需要持锁：本函数自己取写锁，并在锁内复检 pause。
    param(
        [string]$Reason = '',
        [string]$Gateway = ''
    )
    if (-not $KillSwitchEnabled) { return $false }
    $lock = Enter-BridgeLock -TimeoutMs 3000
    if ($null -eq $lock) {
        Write-Log '获取写锁超时，本轮未进入防断网状态。'
        return $false
    }
    try {
        # pause 优先：用户手动恢复过 → 绝不进黑洞（宁可不断网，也不违背用户的显式意图）。
        if ($null -ne (Get-ManualRestorePause)) {
            Write-Log '存在手动恢复记录（自动接管已暂停），不进入防断网状态。'
            return $false
        }
        if (Test-KillSwitchActive) { return $true }
        # 先备份原始配置：否则「原始配置备份」会把黑洞地址当成原值，
        # 之后「恢复网络」会把黑洞还原回去 → 用户永远断网。
        # 偏差③修复（R-8）：不能传 -Link $null —— 那样 Initialize-Backup 拿不到
        # 「当前代理就是本桥接设的手机网关」这一信息，会把手机网关当成用户原始配置记下来，
        # 之后「一键恢复」会恢复成手机网关（等于没恢复）。这里传入当前应受管的网关。
        $expectedGateway = $Gateway
        if ([string]::IsNullOrWhiteSpace($expectedGateway) -and -not [string]::IsNullOrWhiteSpace([string]$script:KillSwitchManagedServer)) {
            $expectedGateway = ([string]$script:KillSwitchManagedServer -split ':')[0]
        }
        $backupLink = $null
        if (-not [string]::IsNullOrWhiteSpace($expectedGateway)) {
            $backupLink = [pscustomobject]@{ Gateway = $expectedGateway }
        }
        Initialize-Backup -Link $backupLink
        Set-ItemProperty -Path $RegistryPath -Name ProxyEnable -Type DWord -Value 1
        Set-ItemProperty -Path $RegistryPath -Name ProxyServer -Type String -Value $BlackholeProxy
        Set-ItemProperty -Path $RegistryPath -Name ProxyOverride -Type String -Value $DefaultBypass
        Update-WinInetProxy
        Set-KillSwitchState -Reason $Reason -Gateway $Gateway
        Write-State -Status 'KillSwitch' -Gateway $Gateway -Message "手机 VPN 不可用（$Reason），系统代理已切到黑洞地址 $BlackholeProxy：走系统代理的应用现在全部连不上，避免真实 IP 泄露。点「安全连接」或「恢复网络」可解除。"
        Write-Log "已进入防断网状态：原因=$Reason；系统代理改为黑洞地址 $BlackholeProxy（走代理的应用全部连不上，防止真实 IP 泄露）。"
        $script:KillSwitchEnteredAt = Get-Date
        $script:KillSwitchSuspectCount = 0
        $script:KillSwitchInternetMissCount = 0
        return $true
    } finally {
        Exit-BridgeLock -Handle $lock
    }
}

function Exit-KillSwitch {
    # 退出防断网：切回手机网关。
    param(
        [object]$Link,
        [string]$Reason = ''
    )
    $lock = Enter-BridgeLock -TimeoutMs 3000
    if ($null -eq $lock) {
        Write-Log '获取写锁超时，本轮未退出防断网状态。'
        return $false
    }
    try {
        if ($null -ne (Get-ManualRestorePause)) {
            # 用户已手动恢复 → 代理由 Restore-OriginalProxy 按备份还原原始配置，
            # 这里只清标记，不能把代理切回手机网关（那等于抢回用户已收回的接管权）。
            Set-KillSwitchState -Clear
            Write-Log '存在手动恢复记录：代理交由「恢复网络」还原，已清除防断网标记。'
            return $true
        }
        if ($null -eq $Link) {
            Write-Log '手机不在场，保持防断网状态。'
            return $false
        }
        Set-BridgeProxy -Link $Link
        Set-KillSwitchState -Clear
        Write-Log "已退出防断网状态：系统代理切回手机网关 $($Link.Gateway):$Port（$Reason）。"
        $script:KillSwitchEnteredAt = $null
        $script:KillSwitchSuspectCount = 0
        $script:KillSwitchInternetMissCount = 0
        return $true
    } finally {
        Exit-BridgeLock -Handle $lock
    }
}

function Update-KillSwitch {
    # 每轮调用的防断网判定器：判 D1/D2/D3/D4，负责进/出封堵。
    # 2026-12-29 用户要求「零延迟、不采样」后：
    #   · 去掉连续轮次去抖（默认 KillSwitchFailCount=1：第一次失败就进封堵）；
    #   · 去掉宽限与冷却（默认都是 0 秒）；
    #   · D2 每轮都做一次完整的外网验证，不再按 30 秒抽样；
    #   · 真正的零窗口守护由管理员级防火墙「仅VPN出站」模式承担（tools\OnlyVpnFirewall.ps1），
    #     本函数只在用户级代理层做即时失败切换，两者叠加。
    # 设计要点：
    #   · pause 优先：用户手动恢复过 → 一律不进封堵；
    #   · 退出封堵要求「端口通 + 外网验证通过」，每轮都试，恢复即切回。
    param(
        [object]$Link,
        [bool]$IsPaused = $false,
        [bool]$IsNewLink = $false
    )
    if (-not $KillSwitchEnabled) { return }

    $now = Get-Date

    # 1) pause 优先
    if ($IsPaused) {
        $script:KillSwitchSuspectCount = 0
        $script:KillSwitchInternetMissCount = 0
        return
    }

    # 2) 已经在封堵态 → 判断能否退出（冷却 0 秒时每轮都试）
    if (Test-KillSwitchActive) {
        if ($null -eq $Link) { return }
        if ($null -ne $script:KillSwitchEnteredAt) {
            $cooldownLeft = ($script:KillSwitchEnteredAt.AddSeconds($KillSwitchCooldownSeconds) - $now).TotalSeconds
            if ($cooldownLeft -gt 0) { return }
        }
        if (-not (Test-ProxyPort -Gateway $Link.Gateway)) { return }
        $script:KillSwitchLastInternetProbe = $now
        if (Test-SecureProxyInternet -Gateway $Link.Gateway) {
            Exit-KillSwitch -Link $Link -Reason '手机 VPN 外网与非大陆出口验证已恢复'        }
        return
    }

    # 3) 没在封堵态，但有过期标记 → 清掉（例如上次异常退出后代理已被还原）
    if ($null -ne (Get-KillSwitchState)) {
        Set-KillSwitchState -Clear
        Write-Log '清理过期的防断网标记（当前系统代理并非黑洞地址）。'
    }

    if ($null -ne $Link) {
        # 新链路：只重置计数并记录受管网关；宽限为 0 秒时立刻开始判定（零延迟）。
        if ($IsNewLink) {
            $script:KillSwitchSuspectCount = 0
            $script:KillSwitchInternetMissCount = 0
            $script:KillSwitchManagedServer = ('{0}:{1}' -f $Link.Gateway, $Port)
            if ($KillSwitchGraceSeconds -gt 0) {
                $script:KillSwitchGraceUntil = $now.AddSeconds($KillSwitchGraceSeconds)
                return
            }
        }
        if ($now -lt $script:KillSwitchGraceUntil) { return }

        # 受管服务器为空（例如手动「安全连接」刚写回代理、或 Watch 重启后第一轮）
        # 时必须先用当前手机网关初始化，否则 D4 会把正确的手机网关代理误判成「被外部改动」，
        # 造成「进黑洞 → 退出 → 又进黑洞」每 2 秒抖动（实测 2026-12-29 12:46:57–12:47:03）。
        $expectedServer = ('{0}:{1}' -f $Link.Gateway, $Port)
        if ([string]::IsNullOrWhiteSpace($script:KillSwitchManagedServer)) {
            $script:KillSwitchManagedServer = $expectedServer
        }

        # D4：代理被外部改掉（直连或换成别的服务器）→ 现在正在泄露 → 抢回并封堵。
        # 当前值正好等于本机手机网关时视为正常，并同步受管值（覆盖手动 Once 写回的场景）。
        $current = Get-ProxyConfig
        if ($current.ProxyEnable -eq 1 -and $current.ProxyServer -eq $expectedServer) {
            $script:KillSwitchManagedServer = $expectedServer
        } elseif ($current.ProxyEnable -ne 1 -or ($current.ProxyServer -ne $script:KillSwitchManagedServer -and -not [string]::IsNullOrWhiteSpace([string]$current.ProxyServer))) {
            Enter-KillSwitch -Reason '系统代理被外部改动（已不是手机网关）' -Gateway $Link.Gateway
            return
        }

        # D1：端口不通，连续 N 轮（默认 1 轮 = 立刻）封堵
        if (-not (Test-ProxyPort -Gateway $Link.Gateway)) {
            $script:KillSwitchSuspectCount++
            if ($script:KillSwitchSuspectCount -ge $KillSwitchFailCount) {
                Enter-KillSwitch -Reason '手机 VPN 代理端口不通' -Gateway $Link.Gateway
            }
            return
        }
        $script:KillSwitchSuspectCount = 0

        # D2：HTTPS 可达且出口不是中国大陆才放行；VPN 失效但代理回退到国内直连时也封堵。
        $script:KillSwitchLastInternetProbe = $now
        if (Test-SecureProxyInternet -Gateway $Link.Gateway) {
            $script:KillSwitchInternetMissCount = 0
        } else {
            $script:KillSwitchInternetMissCount++
            if ($script:KillSwitchInternetMissCount -ge $KillSwitchFailCount) {
                Enter-KillSwitch -Reason '手机 VPN 端口通但外网验证失败' -Gateway $Link.Gateway
            }
        }
        return
    }

    # D3：手机不在场（拔线 / 关 USB 共享）→ 宽限 0 秒时立刻封堵
    if ($now -lt $script:KillSwitchGraceUntil) { return }
    $current = Get-ProxyConfig
    if ($current.ProxyEnable -ne 1 -and [string]::IsNullOrWhiteSpace([string]$current.ProxyServer)) {
        # 本来就没有托管代理（用户早就恢复成直连）→ 没有需要封堵的东西
        return
    }
    Enter-KillSwitch -Reason '手机已拔出或 USB 共享已关闭' -Gateway ''
}

function Set-ManualRestorePause {
    $link = Get-PhoneLink
    $signature = Get-LinkSignature -Link $link
    $gateway = ''
    if ($null -ne $link) { $gateway = [string]$link.Gateway }
    Ensure-DataDirectory
    $payload = [pscustomobject]@{
        Time = (Get-Date).ToString('s')
        Signature = $signature
        Gateway = $gateway
        Scope = 'manual'
    }
    # 先写临时文件再整份替换，避免其它进程读到半截 JSON。
    # 临时文件名必须带唯一后缀：本函数有两个调用点（Restore 首行、Uninstall 首行），
    # 两个进程同时落 pause 时若共用同一个 .tmp，会互相覆盖临时文件 →
    # 半截 JSON 被 replace 进去 → 读者解析失败 → 被当成「没有 pause」→ 代理被写回。
    $tmpFile = "$PauseFile.tmp.$PID." + ([Guid]::NewGuid().ToString('N'))
    $payload | ConvertTo-Json | Set-Content -LiteralPath $tmpFile -Encoding UTF8
    if (Test-Path -LiteralPath $PauseFile) {
        try {
            [System.IO.File]::Replace($tmpFile, $PauseFile, $null)
        } catch {
            Remove-Item -LiteralPath $PauseFile -Force -ErrorAction SilentlyContinue
            [System.IO.File]::Move($tmpFile, $PauseFile)
        }
    } else {
        [System.IO.File]::Move($tmpFile, $PauseFile)
    }
}

function New-PauseUnreadableMarker {
    # 「读不到」不等于「没有暂停」。这里返回一个非空的占位对象：
    # 调用方一律用 "$null -ne $pause" 判暂停 → 读不到时按暂停处理（fail-safe）：
    # 宁可暂停，也不因为一次读取失败就把用户刚恢复的网络又接管回去。
    # 该对象只在 pause 文件损坏/读失败时出现，Clear-ManualRestorePause 删文件后即恢复正常。
    $logged = Get-Variable -Name 'PauseReadErrorLogged' -Scope Script -ErrorAction SilentlyContinue
    if ($null -eq $logged -or -not $logged.Value) {
        $script:PauseReadErrorLogged = $true
        try { Write-Log '暂停标记无法读取或内容已损坏，本次按「已暂停」处理（避免误接管）。' } catch { }
    }
    return [pscustomobject]@{ Scope = 'unreadable'; Signature = ''; Gateway = '' }
}

function Get-ManualRestorePause {
    if (-not (Test-Path -LiteralPath $PauseFile)) { return $null }
    $raw = ''
    try {
        $raw = Get-Content -LiteralPath $PauseFile -Raw -Encoding UTF8
    } catch {
        return (New-PauseUnreadableMarker)
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { return (New-PauseUnreadableMarker) }
    $pause = $null
    try {
        $pause = $raw | ConvertFrom-Json
    } catch {
        return (New-PauseUnreadableMarker)
    }
    # 「文件存在但解析不出合法标记」= 读不到，不是「没有暂停」→ 一律按「已暂停」处理（fail-safe）。
    # 判据两道：
    #   ① 必须是真正的 JSON 对象（System.Management.Automation.PSCustomObject）；
    #   ② 必须带非空的 Scope 字段（写入方 Set-ManualRestorePause 恒写 Scope='manual'）。
    # 不要用 "$pause -isnot [pscustomobject]"：PS 5.1 里 [pscustomobject] 是
    # [System.Management.Automation.PSObject] 的别名，PowerShell 把任何值都包成 PSObject，
    # 该判断对任意非 $null 值恒为 True → "-isnot" 恒为 False → 子句是空操作（实测）。
    if ($null -eq $pause) { return (New-PauseUnreadableMarker) }
    if ($pause -isnot [System.Management.Automation.PSCustomObject]) { return (New-PauseUnreadableMarker) }
    $scopeProp = $pause.PSObject.Properties['Scope']
    if ($null -eq $scopeProp -or [string]::IsNullOrWhiteSpace([string]$scopeProp.Value)) { return (New-PauseUnreadableMarker) }
    return $pause
}

function Clear-ManualRestorePause {
    if (Test-Path -LiteralPath $PauseFile) {
        Remove-Item -LiteralPath $PauseFile -Force -ErrorAction SilentlyContinue
    }
    # 复位「本进程已记过一条读取失败日志」的标志：
    # 标志的作用是「同一次损坏事件只记一条」，不是「本进程只记一次」。
    # 恢复（用户显式解除暂停）之后若再次损坏，应当再记一条，否则第二次损坏静默无声。
    $script:PauseReadErrorLogged = $false
}

function Restore-OnlyVpnFirewall {
    # 「恢复网络」必须把「仅VPN出站」防火墙一起恢复 —— 这是本条修复的核心。
    # 起因（2026-12-29 14:03 用户实测）：拔掉数据线 → 点「恢复原来网络」→ 连 WiFi → 频繁断联。
    # 根因：旧实现只恢复了注册表代理，防火墙仍然是三档 Block，只放行「到手机代理 / 手机 DNS /
    # DHCP / 8 个白名单程序 / 校园网 DNS」—— 手机不在场时，普通应用走 WiFi 的出站全被内核丢弃，
    # 应用不停重连 = 频繁断联。用户看到的是「WiFi 明明连上了却上不了网」。
    #
    # 返回值：'ok' = 已关闭；'skip' = 没关成（未开启 / 用户取消 UAC / -Skip）；'failed' = 关失败。
    # 注意：调用方必须在本函数返回后才去碰注册表 —— 这里会弹 UAC、要等用户点「是」，
    # 期间绝对不能占着写锁（Enter-BridgeLock），否则用户的其它操作全被卡住。
    param([switch]$Skip)
    if ($Skip) { return 'skip' }
    if (-not (Test-Path -LiteralPath $OnlyVpnFwBackupFile)) { return 'notenabled' }
    $fwTool = Join-Path $ScriptRoot 'tools\OnlyVpnFirewall.ps1'
    if (-not (Test-Path -LiteralPath $fwTool)) { return 'skip' }
    try {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $fwTool, '-Mode', 'Disable')
        Write-Output '正在关闭「仅VPN出站」防火墙（会弹出 UAC，请点「是」）……'
        $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru -ErrorAction Stop
        if ($proc.ExitCode -eq 0) {
            # 再确认一次：备份文件被删掉 = 防火墙确实还原了
            if (-not (Test-Path -LiteralPath $OnlyVpnFwBackupFile)) { return 'ok' }
            return 'failed'
        }
        return 'failed'
    } catch {
        Write-Log ('关闭仅VPN出站防火墙失败：' + $_.Exception.Message)
        return 'failed'
    }
}

function Restore-OriginalProxy {
    # -SkipFirewallRestore：卸载流程用 —— 卸载时不该弹 UAC 打断用户，改为在输出里提示手动关。
    param([switch]$SkipFirewallRestore)
    # 先落暂停标记，再动注册表：后台监控只要看到 pause 文件就一定不写回代理。
    # 反过来（先改注册表、后写 pause）中间有几十到几百毫秒空窗，
    # 监控恰好在这一刻读到没有 pause，就会把代理写回去 —— 表现就是「点了恢复、过一会儿代理又变回 1」。
    # P0-2：整段放进跨进程写锁内。拿不到锁就直接报错且什么都不改，
    # 不能出现"界面说恢复了、其实没改"这种静默失败。
    $lock = Enter-BridgeLock -TimeoutMs 5000
    if ($null -eq $lock) {
        throw '另一个进程正在修改系统代理，本次恢复未执行，请稍后重试。'
    }
    try {
        Set-ManualRestorePause

        if (-not (Test-Path -LiteralPath $BackupFile)) {
            Set-ItemProperty -Path $RegistryPath -Name ProxyEnable -Type DWord -Value 0
            Update-WinInetProxy
            # 防断网：还原的是备份里的原始配置（不是黑洞地址）→ 黑洞自然解除，标记一并清掉。
            Set-KillSwitchState -Clear
            Write-State -Status 'Restored' -Message '未找到备份，仅关闭了系统代理。'
            Write-Output '已关闭系统代理。未找到原始配置备份，因此未删除其他代理字段。'
        } else {
            $backup = Get-Content -LiteralPath $BackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($backup.ProxyEnableWasPresent) {
                Set-ItemProperty -Path $RegistryPath -Name ProxyEnable -Type DWord -Value ([int]$backup.ProxyEnable)
            } elseif ((Get-ItemProperty -Path $RegistryPath).PSObject.Properties['ProxyEnable']) {
                Remove-ItemProperty -Path $RegistryPath -Name ProxyEnable -Force -ErrorAction SilentlyContinue
            }

            if ($backup.ProxyServerWasPresent) {
                Set-ItemProperty -Path $RegistryPath -Name ProxyServer -Type String -Value ([string]$backup.ProxyServer)
            } elseif ((Get-ItemProperty -Path $RegistryPath).PSObject.Properties['ProxyServer']) {
                Remove-ItemProperty -Path $RegistryPath -Name ProxyServer -Force -ErrorAction SilentlyContinue
            }

            if ($backup.ProxyOverrideWasPresent) {
                Set-ItemProperty -Path $RegistryPath -Name ProxyOverride -Type String -Value ([string]$backup.ProxyOverride)
            } elseif ((Get-ItemProperty -Path $RegistryPath).PSObject.Properties['ProxyOverride']) {
                Remove-ItemProperty -Path $RegistryPath -Name ProxyOverride -Force -ErrorAction SilentlyContinue
            }

            Update-WinInetProxy
            # 防断网：还原的是备份里的原始配置（不是黑洞地址）→ 黑洞自然解除，标记一并清掉。
            Set-KillSwitchState -Clear
            Write-State -Status 'Restored' -Message '已恢复原始 Windows 代理配置；后台监控仍保留。'
            Write-Log '已手动恢复原始代理配置；自动接管已持久暂停，需手动点「安全连接」解除。'
            Write-Output '已恢复原来的网络配置，自动接管已暂停。重新插拔手机也不会自动接管，点「安全连接」即可重新启用。'
        }
    } finally {
        Exit-BridgeLock -Handle $lock
    }

    # 防火墙恢复放在写锁之外（2026-12-29 14:03 用户实测「拔线→恢复原网络→连WiFi→频繁断联」）：
    # 这一步要弹 UAC 等用户点「是」，可能几十秒；占着写锁会把整个桥接卡死。
    $fwRestored = Restore-OnlyVpnFirewall -Skip:$SkipFirewallRestore
    if ($fwRestored -eq 'ok') {
        Write-Log '已一并关闭「仅VPN出站」防火墙：出站默认动作恢复原样，出站不再被内核拦截。'
        Write-Output '已同时关闭「仅VPN出站」防火墙，现在电脑可以正常走 WiFi / 校园网直连上网。'
    } elseif ($fwRestored -eq 'notenabled') {
        Write-Log '仅VPN出站防火墙未开启，无需恢复。'
    } elseif ($fwRestored -eq 'skip') {
        Write-Log '提示：仅VPN出站防火墙仍然开启（非管理员无法关闭），如需直连上网请双击「VpnTether-关闭仅VPN出站.cmd」。'
        Write-Output '注意：仅VPN出站防火墙仍然开启，电脑现在依然只能走手机代理；要恢复直连上网，请双击「VpnTether-关闭仅VPN出站.cmd」。'
    } else {
        Write-Log '关闭仅VPN出站防火墙未成功，出站可能仍被内核拦截；请手动双击「VpnTether-关闭仅VPN出站.cmd」。'
        Write-Error '关闭「仅VPN出站」防火墙没有成功，电脑可能仍然上不了网；请手动双击「VpnTether-关闭仅VPN出站.cmd」，并在 UAC 里点「是」。'
    }
}
function Invoke-Once {
    $link = Get-PhoneLink
    if ($null -eq $link) {
        # 手机没开 USB 共享 → 只给指引，程序不再操作手机（2026-12-29 用户拍板）。
        $guide = Get-PhoneTetheringGuidance
        Write-Log ('「安全连接」未发现手机 USB 共享：' + $guide.Message)
        throw $guide.Message
    }
    if (-not (Wait-ProxyPort -Gateway $link.Gateway -TimeoutSeconds 8)) {
        throw "手机 $($link.Gateway) 的 $Port 端口未开放。请确认 V2VPN 已启动，并开启「允许局域网连接」。"
    }

    # 先通过手机代理识别公网出口，查询不会从校园网直连。
    $exitInfo = Get-ProxyExitInfo -Gateway $link.Gateway
    if ($null -eq $exitInfo -and (Test-Path -LiteralPath $OnlyVpnFwBackupFile)) {
        # 旧规则可能仍绑着上一次 RNDIS 网卡/网关；先刷新严格规则，再重试一次。
        $prepared = Enable-OnlyVpnFirewallStrict -Link $link
        if ($prepared -eq 'ok') { $exitInfo = Get-ProxyExitInfo -Gateway $link.Gateway }
    }
    if ($null -eq $exitInfo) {
        throw '无法确认手机代理的公网出口。为避免把国内直连误认为 VPN，本次未改动代理或防火墙。'
    }
    if ([string]$exitInfo.CountryCode -eq 'CN') {
        Write-Output ('DOMESTIC_IP 检测到手机当前公网 IP 在中国大陆：' + $exitInfo.Ip + '（' + $exitInfo.Source + '），未确认手机 VPN 已接管。')
        Write-Log ('检测到中国大陆手机出口，未按 VPN 接入：' + $exitInfo.Ip + '；按用户要求恢复正常上网。')
        Restore-OriginalProxy
        Write-Output '已恢复正常上网。若要使用防泄露模式，请先在手机上连接 VPN，再重新点「安全连接」。'
        return
    }

    if ([string]$exitInfo.CountryCode -eq 'XX') {
        throw '出口查询返回未知地区（XX），不能确认 VPN 状态，本次未改动代理或防火墙。'
    }

    # 先建严格内核防火墙，再写系统代理，顺序不能反过来。
    $fw = Enable-OnlyVpnFirewallStrict -Link $link
    if ($fw -eq 'nophone') { throw '开启过程中手机 USB 共享已断开；未设置手机代理。' }
    if ($fw -ne 'ok') { throw '严格「仅VPN出站」未能确认生效，本次未设置手机代理。请查看 data\onlyvpn-firewall.log。' }

    $lock = Enter-BridgeLock -TimeoutMs 5000
    if ($null -eq $lock) { throw '另一个进程正在修改系统代理，请稍后重试（本次未做任何改动）。' }
    try {
        Clear-ManualRestorePause
        # 防断网：写回手机网关即解除封堵，标记一并清掉。
        Set-KillSwitchState -Clear
        $linkNow = Get-PhoneLink
        if ($null -eq $linkNow) { throw '写入代理前手机 USB 共享已断开；严格防火墙仍保持封堵。' }
        Set-BridgeProxy -Link $linkNow
        $link = $linkNow
    } finally {
        Exit-BridgeLock -Handle $lock
    }
    if (Test-SecureProxyInternet -Gateway $link.Gateway -TimeoutSec 8) {
        Write-Output "连接成功：严格仅VPN出站已生效，系统代理为 $($link.Gateway):$Port，当前出口 $($script:LastProxyExitInfo.Ip)（$($script:LastProxyExitInfo.CountryCode)）。"
        Write-Output '提示：电脑侧换路封堵已生效；要覆盖手机上游 VPN 断开的瞬时窗口，请在手机 VPN/系统设置中开启「始终开启 VPN」和「屏蔽未通过 VPN 的连接」。'
    } else {
        Enter-KillSwitch -Reason '连接后出口复核未通过（可能已回退到国内直连）' -Gateway $link.Gateway | Out-Null
        throw '连接后出口复核未通过，已切到黑洞代理；内核严格防火墙继续保持封堵。请检查手机 VPN 后重试。'
    }
}

function Invoke-Watch {
    Write-Log "后台监控已启动，轮询间隔 $PollSeconds 秒，代理端口 $Port，自动开启 USB 共享：$AutoTether，防断网：$KillSwitchEnabled。"
    # 开跑前先写一份状态快照：GUI 一打开就能读到内容，不用等第一轮轮询。
    # 启动时先用磁盘缓存（后台监控上次退出前写的），没有缓存才现场扫一次：
    # 现场扫要 10–20 秒，会让「刚修好自启」的头 20 秒里状态文件是旧的。
    try {
        $script:FirewallSnapshot = Get-CachedFirewallSnapshot
        if ($null -eq $script:FirewallSnapshot) { $script:FirewallSnapshot = Get-FirewallSnapshot -Link (Get-PhoneLink) }
        $null = Write-StatusJson
    } catch { try { Write-Log ('启动时写状态快照失败：' + $_.Exception.Message) } catch { } }
    $hadLink = $false
    $lastSignature = ''
    $loggedPause = ''
    $nextTetherAttempt = (Get-Date)

    while ($true) {
        try {
            # 每轮重新读一次防断网开关状态（状态文件，微秒级）：
            # 用户点卡片开关后 1 秒内生效，不必重装计划任务（旧做法 10–25 秒）。
            $KillSwitchEnabled = Get-KillSwitchPreference -Fast
            $link = Get-PhoneLink
            if ($null -eq $link) {
                if ($hadLink) {
                    Write-Log '手机 USB 共享已断开；按设定保留当前代理，等待用户手动恢复。'
                    Write-State -Status 'Disconnected' -Message '手机已断开；点击「恢复网络」即可恢复。'
                    # 拔线场景的宽限独立计时：从「有链路→无链路」这一刻起算 KillSwitchGraceSeconds。
                    # （R-7 落地偏差①：R-7 §3.3-6 要求独立计时，原块只在 IsNewLink 设置宽限 → 拔线会立即封堵。）
                    $script:KillSwitchGraceUntil = (Get-Date).AddSeconds($KillSwitchGraceSeconds)
                }
                $hadLink = $false
                $lastSignature = ''
                $loggedPause = ''
                # 不要在这里删手动恢复记录：它表示“这一次物理连接内不要再自动接管”，
                # 必须活到物理连接变化（重新插上）之后再按新连接处理。
                # 防断网：拔线场景也要判（防止手机网关 IP 被复用、手机代理 fallback 直连），
                # 但 pause 优先 → 用户手动恢复过时绝不进封堵。
                $pauseWhenGone = Get-ManualRestorePause
                Update-KillSwitch -Link $null -IsPaused ($null -ne $pauseWhenGone) -IsNewLink $false

                $script:KillSwitchRoundCount = $script:KillSwitchRoundCount + 1
                if (($script:KillSwitchRoundCount % 10) -eq 0) {
                    try { $script:FirewallSnapshot = Get-FirewallSnapshot -Link $null } catch { try { Write-Log ('刷新防火墙快照失败：' + $_.Exception.Message) } catch { } }
                }
                # 状态快照：每轮都写（≈1 秒一次）。
                # GUI 靠「文件时间戳」判断状态新不新鲜 → 不每轮写，界面就要等 10 秒才跟上。
                try { $null = Write-StatusJson } catch { try { Write-Log ('刷新状态快照失败：' + $_.Exception.Message) } catch { } }
                if ($AutoTether -and (Get-Date) -ge $nextTetherAttempt) {
                    # 后台监控（2026-12-29 起不再操作手机）：只提示用户手动打开 USB 共享。
                    # 原逻辑是每 10 秒弹一次设置页 —— 用户拍板取消，改为每 60 秒记一次提示。
                    $guide = Get-PhoneTetheringGuidance
                    Write-Log ('手机 USB 共享未开启（程序不再操作手机，请手动打开）：' + $guide.Message)
                    if (-not (Test-KillSwitchActive)) {
                        Write-State -Status 'TetherManual' -Message $guide.Message
                    }
                    $nextTetherAttempt = (Get-Date).AddSeconds(60)
                }

                Start-Sleep -Seconds $PollSeconds
                continue
            }

            $signature = Get-LinkSignature -Link $link
            $pause = Get-ManualRestorePause
            # 用户 2026-12-28 拍板：手动恢复后持久暂停自动接管，拔下再插也不自动恢复，
            # 只有显式点「安全连接」（或重新安装自动共享）才解除。
            $isPaused = ($null -ne $pause)
            $isNewLink = (-not $hadLink -or $signature -ne $lastSignature)

            # 防断网判定放在写代理之前：判定进入封堵后，本轮就不再把代理写回手机网关，
            # 否则同一个 Watch 进程会一边写黑洞、一边写手机网关，互相打架。
            Update-KillSwitch -Link $link -IsPaused $isPaused -IsNewLink $isNewLink

            # 防火墙规则漂移检测（每 30 轮 ≈ 30 s 查一次，代价很小）：
            # 手机重新共享若换了网卡名或网关，防火墙放行规则会失配 → 出站被全拦。
            # 这里给一条明确提示，避免用户只看到「莫名其妙断网」。
            # 状态快照：每轮都写（≈1 秒一次），且放在漂移检查之前 ——
            # 漂移检查要 5–15 秒，放在后面会让状态文件在这段时间里显得"过期"。
            try { $null = Write-StatusJson } catch { try { Write-Log ('刷新状态快照失败：' + $_.Exception.Message) } catch { } }
            $script:KillSwitchRoundCount = $script:KillSwitchRoundCount + 1
            if (($script:KillSwitchRoundCount % 10) -eq 0) {
                $fwDrift = Test-OnlyVpnFirewallDrift -Link $link
                if ($null -ne $fwDrift) { Write-Log $fwDrift }
                # 刷新防火墙快照缓存（供状态文件复用，避免 GUI 每次刷都读防火墙）。
                try { $script:FirewallSnapshot = Get-FirewallSnapshot -Link $link } catch { try { Write-Log ('刷新防火墙快照失败：' + $_.Exception.Message) } catch { } }
            }

            if ($isNewLink) {
                $hadLink = $true
                $lastSignature = $signature
                if ($isPaused) {
                    if ($loggedPause -ne $signature) {
                        Write-Log '自动接管处于暂停状态（用户手动恢复过）；重新插拔不会自动接管，点「安全连接」才启用。'
                        Write-State -Status 'Paused' -Gateway $link.Gateway -InterfaceAlias $link.InterfaceAlias -Message '已手动恢复原网络，自动接管已暂停；拔下再插也不会自动接管，点「安全连接」才会重新启用。'
                        $loggedPause = $signature
                    }
                } elseif (-not (Test-OnlyVpnFirewallStrict -Link $link)) {
                    # 安全默认：没有严格内核防火墙时，后台绝不自动写手机代理。
                    # 用户点「安全连接」后由 Invoke-Once 先建防火墙再接管，消除接入窗口。
                    Write-State -Status 'SecureRequired' -Gateway $link.Gateway -InterfaceAlias $link.InterfaceAlias -Message '手机已就绪；请点「安全连接」，先启用严格仅VPN出站再接入。'
                    Write-Log '检测到新手机链路，但严格仅VPN出站未生效；本轮不自动写代理，等待用户一键安全连接。'
                } elseif (Wait-ProxyPort -Gateway $link.Gateway -TimeoutSeconds 8) {
                    # 端口等待放在锁外（最多耗 8 秒）；锁内只做"复检 pause + 写注册表"，持有时间压到毫秒级。
                    $wrote = $false
                    $lock = Enter-BridgeLock -TimeoutMs 3000
                    if ($null -eq $lock) {
                        Write-Log '获取写锁超时，本轮跳过写代理，下一轮再试。'
                    } else {
                        try {
                            if ($null -eq (Get-ManualRestorePause)) {
                                if (Test-KillSwitchActive) {
                                    Write-Log '处于防断网状态，本轮不把代理写回手机网关。'
                                } else {
                                    Set-BridgeProxy -Link $link
                                    $wrote = $true
                                }
                            } else {
                                Write-Log '写锁内复检到暂停标记，放弃本轮写代理。'
                                Write-State -Status 'Paused' -Gateway $link.Gateway -InterfaceAlias $link.InterfaceAlias -Message '写锁内复检到暂停标记，已放弃写代理。'
                                $loggedPause = $signature
                            }
                        } finally {
                            Exit-BridgeLock -Handle $lock
                        }
                        # 出网探测最长 12 秒，必须在锁外做，否则会挡住用户点"恢复"。
                        if ($wrote -and (Test-SecureProxyInternet -Gateway $link.Gateway)) {
                            Write-Log '手机 VPN 外网与非大陆出口验证通过。'
                        } elseif ($wrote) {
                            Write-Log '代理端口已接通，但手机 VPN 外网验证暂未通过。'
                        }
                    }
                } else {
                    Write-State -Status 'ProxyNotReady' -Gateway $link.Gateway -InterfaceAlias $link.InterfaceAlias -Message '手机网卡已出现，等待 V2VPN 代理端口开放。'
                    Write-Log '手机网卡已出现，但代理端口暂未开放；将继续自动重试。'
                }
            } elseif (-not $isPaused) {
                # 分支二：端口探测（最长 1.2 秒）放在锁外，锁内只做「复检 pause + 复读代理值 + 写注册表」。
                # 原来 Test-ProxyPort 在锁内 → 写锁每 3 秒被持有最长 1.2 秒，会拖慢用户点「立即连接 / 一键恢复」。
                $target = '{0}:{1}' -f $link.Gateway, $Port
                $current = Get-ProxyConfig
                $needWrite = ($current.ProxyEnable -ne 1 -or $current.ProxyServer -ne $target)
                # 非严格防火墙下不自动接管；避免未开防护就先接入。
                if ($needWrite -and -not (Test-OnlyVpnFirewallStrict -Link $link)) { $needWrite = $false }
                # R-7 落地偏差②：已在防断网态（代理=黑洞）时不再进锁、不写「不做代理校正」日志，
                # 否则端口可达期间每 3 秒一条刷屏、每轮抢一次写锁（原块只在锁内判，外面照进）。
                if ($needWrite -and (Test-KillSwitchActive)) { $needWrite = $false }
                if ($needWrite -and (Test-ProxyPort -Gateway $link.Gateway)) {
                    $lock = Enter-BridgeLock -TimeoutMs 3000
                    if ($null -eq $lock) {
                        Write-Log '获取写锁超时，本轮跳过代理校正。'
                    } else {
                        try {
                            # 锁内复检 pause，并重新读一次代理值，避免用锁外读到的旧值做决定。
                            if ($null -eq (Get-ManualRestorePause)) {
                                if (Test-KillSwitchActive) {
                                    Write-Log '处于防断网状态，本轮不做代理校正。'
                                } else {
                                    $current2 = Get-ProxyConfig
                                    # 锁内复读手机网卡：拔线瞬间锁外取到的 $link 可能已失效，
                                    # 照旧值写代理会把系统代理指向一个已经不存在的地址。
                                    $linkNow = Get-PhoneLink
                                    if ($null -eq $linkNow) {
                                        Write-Log '锁内复读时手机网卡已消失，放弃本轮代理校正。'
                                    } else {
                                        $target2 = '{0}:{1}' -f $linkNow.Gateway, $Port
                                        if ($current2.ProxyEnable -ne 1 -or $current2.ProxyServer -ne $target2) {
                                            Set-BridgeProxy -Link $linkNow
                                        }
                                    }
                                }
                            } else {
                                Write-Log '写锁内复检到暂停标记，放弃本轮代理校正。'
                            }
                        } finally {
                            Exit-BridgeLock -Handle $lock
                        }
                    }
                }
            }
        } catch {
            Write-Log "监控本轮异常：$($_.Exception.Message)"
        }
        Start-Sleep -Seconds $PollSeconds
    }
}

function Install-BridgeTask {
    $link = Get-PhoneLink
    Initialize-Backup -Link $link
    # 显式重新安装/开启自动共享，视为用户要恢复自动接管。
    # 拿不到锁时必须报错：否则「安装完成」是假的 —— pause 还在、任务在跑，却永远不会接管。
    $lock = Enter-BridgeLock -TimeoutMs 5000
    if ($null -eq $lock) {
        throw '另一个进程正在修改系统代理，本次未解除暂停，请稍后重试。'
    }
    try { Clear-ManualRestorePause } finally { Exit-BridgeLock -Handle $lock }

    $powerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $scriptPath = Join-Path $ScriptRoot 'VpnTether.ps1'
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action Watch -Port {1} -PollSeconds {2}' -f $scriptPath, $Port, $PollSeconds
    # 防断网开关（2026-12-29）：真值放进 data\killswitch.state，后台监控每轮读它 → 开关 1 秒内生效。
    # 任务参数里的 -NoKillSwitch 只作为老 Watch 进程 / 老安装的兼容兜底，两边保持一致。
    $killOn = $true
    if ($NoKillSwitch) { $killOn = $false }
    elseif (Test-Path -LiteralPath $KillSwitchStateFile) {
        try {
            $v = ([IO.File]::ReadAllText($KillSwitchStateFile, [Text.Encoding]::UTF8)).Trim().ToLowerInvariant()
            if ($v -eq 'off') { $killOn = $false }
        } catch { }
    }
    Set-KillSwitchPreference -Enabled $killOn
    if (-not $killOn) { $arguments += ' -NoKillSwitch' }
    $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    $taskAction = New-ScheduledTaskAction -Execute $powerShellExe -Argument $arguments -WorkingDirectory $ScriptRoot
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

    # 记录安装路径（2026-12-29）：桌面程序被用户挪到桌面等别处时，
    # GUI 靠这个注册表键找回真实目录 —— 否则 exe 旁边没有 VpnTether.ps1 就只能报「不在一个文件夹里」。
    try {
        $installKey = 'HKCU:\Software\VpnTether'
        if (-not (Test-Path -LiteralPath $installKey)) { New-Item -Path $installKey -Force | Out-Null }
        New-ItemProperty -Path $installKey -Name 'InstallPath' -Value $ScriptRoot -PropertyType String -Force | Out-Null
    } catch {
        try { Write-Log ('写入安装路径注册表失败：' + $_.Exception.Message) } catch { }
    }
    # 必须先停掉正在跑的旧实例再注册（2026-12-29 实测修掉的真缺陷）：
    # 计划任务设置了 MultipleInstances=IgnoreNew —— 旧 Watch 进程还在跑时，
    # Start-ScheduledTask 不会起新实例，于是「改了参数也切不过来」：
    # 例如点「防断网」关掉（Install -NoKillSwitch），旧进程仍按老参数跑，状态永远显示「已就绪」。
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        $alive = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $ScriptRoot + '*') -and $_.CommandLine -like '*-Action Watch*' })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    }
    Register-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger $trigger -Principal $principal -Settings $settings -Description '手机 USB VPN 共享自动配置（当前用户，无需管理员权限）' -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
    # 等新实例真正起来再收工，否则调用方读到的还是旧状态。
    $ready = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $ready) {
        $task = Get-ScheduledTask -TaskName $TaskName
        if ($task.State -eq 'Running') { break }
        Start-Sleep -Milliseconds 500
    }
    Write-Log '已安装并启动当前用户登录自动任务。'
    Write-Output '安装完成：已启动后台监控，以后每次登录 Windows 也会自动启动。'
    Write-Output '手机接入并开启 USB 共享、V2VPN 后，请点「安全连接」；严格防火墙生效前后台不会自动配置代理。'
}

function Uninstall-BridgeTask {
    # 先落暂停标记，再停任务。
    # Stop-ScheduledTask 是异步终止请求，旧 Watch 进程还会跑完当前那一轮；
    # 而 Watch 的两条写代理路径都在写锁内复检 pause —— pause 一旦存在，它就写不回来。
    # 这一步必须排在 Stop 之前：顺序是 Stop → Unregister → Restore，而 pause 要到 Restore 首行才落，
    # 旧进程可能在 pause 落盘前拿到写锁把代理写回，Restore 还原完它又写一次。
    Set-ManualRestorePause

    $unregisterError = ''
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

        # 等任务真正不再是 Running（Stop 只是发出终止请求）。
        $deadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $deadline) {
            $current = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($null -eq $current -or $current.State -ne 'Running') { break }
            Start-Sleep -Milliseconds 300
        }

        # 兜底：清掉仍存活的 Watch 进程（命令行同时含本脚本名与 -Action Watch）。
        # 不会误伤自己：本函数的命令行是 -Action Uninstall，或 GUI 的 -EncodedCommand，都不含 -Action Watch。
        # 同一用户自己的进程，无需管理员权限。强杀会让它手里的 Mutex 变 abandoned，
        # 下一个持有者会拿到它（Enter-BridgeLock 已按这个语义处理），不会把锁焊死。
        $watchers = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -like '*VpnTether.ps1*' -and $_.CommandLine -like '*-Action Watch*' })
        foreach ($watcher in $watchers) {
            Write-Log "结束残留的后台监控进程：PID $($watcher.ProcessId)"
            try {
                Stop-Process -Id $watcher.ProcessId -Force -ErrorAction Stop
            } catch {
                try { Write-Log ('结束残留进程失败：' + $_.Exception.Message) } catch { }
            }
        }

        try {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        } catch {
            $unregisterError = $_.Exception.Message
            try { Write-Log ('卸载计划任务失败：' + $unregisterError) } catch { }
        }
    }

    # 放在最后：此时旧进程已被挡（pause 在）或已死，还原不会再被写回。
    # Restore-OriginalProxy 内部首行会再落一次 pause（幂等），并持写锁还原三字段；
    # 拿不到锁它会 throw → 这里补一句可操作提示后原样 rethrow，仍然不静默。
    try {
        # 卸载时不做 UAC 提权（避免在卸载流程里弹窗打断）；防火墙残留会在输出里提示手动关。
        Restore-OriginalProxy -SkipFirewallRestore
    } catch {
        Write-Output ('后台任务已停止，但恢复原始网络失败：' + $_.Exception.Message)
        Write-Output '请再点一次「恢复网络」即可（任务已停，不会再被接管）。'
        throw
    }

    Write-Output '后台自动任务已卸载，原网络已恢复。'
    if ($unregisterError) {
        Write-Output ('注意：后台任务可能仍在运行（' + $unregisterError + '），请到任务计划程序里确认。')
        Write-Output '注意：暂停标记只挡「写代理」，不挡后台自动尝试开启手机 USB 共享；要彻底停掉请到任务计划程序里删除该任务。'
    }
}

function Test-OnlyVpnFirewallDrift {
    # 检查「仅VPN出站」防火墙的放行规则是否还匹配当前手机网卡与网关。
    # 手机重新共享可能换网卡名（以太网 2 → 以太网 3）或换网关/网段 → 旧规则失配 →
    # 出站被防火墙全拦（fail-closed，不泄露，但用户不知道为什么断）。
    # 返回 $null（未开启 / 一致）或一段说明（已漂移）。读防火墙不需要管理员权限。
    param([object]$Link = $null)
    if ($null -eq $Link) { $Link = Get-PhoneLink }
    if ($null -eq $Link) { return $null }
    $problems = @()
    $proxyRule = Get-NetFirewallRule -Name 'VpnTether-OnlyVpn-AllowProxy' -ErrorAction SilentlyContinue
    if ($null -eq $proxyRule -or $proxyRule.Enabled -ne 'True') { return $null }
    $ifaceFilter = $proxyRule | Get-NetFirewallInterfaceFilter -ErrorAction SilentlyContinue
    $bound = ''
    if ($null -ne $ifaceFilter) { $bound = [string](@($ifaceFilter.InterfaceAlias) -join ',') }
    if ($bound -and ($bound -notlike ('*' + $Link.InterfaceAlias + '*'))) {
        $problems += ('放行规则绑定的网卡是「' + $bound + '」，当前手机网卡是「' + $Link.InterfaceAlias + '」')
    }
    # 白名单收紧（R-8）：豆包 / MiniMax Code / UU远程 的出站被 Block 规则锁在手机 RNDIS 网卡上。
    # 检查方式改成「覆盖度」：把当前所有非手机网卡列出来，逐个看有没有对应的 Block 收紧规则。
    # 这样既能发现「收紧规则没生成」，也能发现「新插了网卡 / 网卡改名」造成的漏锁。
    $tightRules = @(Get-NetFirewallRule -Name 'VpnTether-OnlyVpn-BlockAppOn*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Enabled -eq 'True' })
    # 2026-12-29 提速：原来对每条收紧规则单独调一次 Get-NetFirewallInterfaceFilter（24 次 ≈ 6 秒）。
    # 收紧规则的显示名里就写着它锁的是哪块网卡（「…走「WLAN」直连」），直接解析即可，零额外调用。
    $blockedIfaces = @()
    foreach ($tr in $tightRules) {
        $dn = [string]$tr.DisplayName
        if ($dn -match '「(.+?)」') { $blockedIfaces += $Matches[1] }
    }
    $blockedIfaces = @($blockedIfaces | Where-Object { $_ } | Sort-Object -Unique)
    $otherIfaces = @(@(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
            $_.IPv4Address -or ($_.NetAdapter -and $_.NetAdapter.Status -eq 'Up')
        } | Where-Object {
            $desc = ''
            if ($_.NetAdapter) { $desc = [string]$_.NetAdapter.InterfaceDescription }
            ($desc -notmatch 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)')
        } | ForEach-Object { [string]$_.InterfaceAlias }) | Sort-Object -Unique | Where-Object { $_ -and ($_ -ne $Link.InterfaceAlias) })
    foreach ($ifc in $otherIfaces) {
        if ($blockedIfaces -notcontains $ifc) {
            $problems += ('网卡「' + $ifc + '」上没有白名单收紧规则，豆包/MiniMax Code/UU远程 可能从它直连出去')
        }
    }
    if ($tightRules.Count -eq 0) {
        $problems += '白名单尚未收紧（没有 Block 规则），豆包/MiniMax Code/UU远程 仍可能改走校园网直连'
    }
    $dnsRule = Get-NetFirewallRule -Name 'VpnTether-OnlyVpn-AllowPhoneDnsUdp' -ErrorAction SilentlyContinue
    if ($null -ne $dnsRule -and $dnsRule.Enabled -eq 'True') {
        $addrFilter = $dnsRule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
        $allowed = ''
        if ($null -ne $addrFilter) { $allowed = [string](@($addrFilter.RemoteAddress) -join ',') }
        if ($allowed -and ($allowed -notlike ('*' + $Link.Gateway + '*'))) {
            $problems += ('放行规则里的手机网关是「' + $allowed + '」，当前网关是「' + $Link.Gateway + '」')
        }
    }
    if ($problems.Count -eq 0) { return $null }
    return ('仅VPN出站防火墙规则与当前手机网络不一致：' + ($problems -join '；') + '。请双击「VpnTether-开启仅VPN出站.cmd」刷新；刷新前出站会被系统拦截（fail-closed，不泄露真实 IP）。')
}

function Get-FirewallSnapshot {
    # 「仅VPN出站」防火墙的现状快照（与 Show-Status / Show-StatusJson 同一口径）。
    # -SkipDrift：跳过「规则与当前网卡是否漂移」的检查（它要读全部规则 + 逐条查过滤器，约 5–15 秒）。
    # GUI 刚操作完防火墙时用得上：规则条数是现场读的（准），漂移提示可以晚一点再补。
    param(
        [object]$Link = $null,
        [switch]$SkipDrift
    )
    $fwRules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-*' -and $_.Enabled -eq 'True' })
    $fwTight = @($fwRules | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-BlockAppOn*' })
    $fwMode = 'none'
    $fwText = '未开启（只有系统代理层防护）'
    if ($fwRules.Count -gt 0) {
        $fwMode = 'custom'
        $fwText = ('已开启：放行 ' + $fwRules.Count + ' 条规则，其余出站一律拦截')
        if (Test-Path -LiteralPath $OnlyVpnFwBackupFile) {
            try {
                $fwBackup = Get-Content -LiteralPath $OnlyVpnFwBackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $fwBackup -and $fwBackup.PSObject.Properties['Whitelist'] -and [bool]$fwBackup.Whitelist) {
                    $fwMode = 'whitelist'
                    $fwText = $fwText + '（白名单版：豆包/MiniMax Code/UU远程 允许直连）'
                } else {
                    $fwMode = 'strict'
                    $fwText = $fwText + '（全断版：任何程序都不能直连）'
                }
            } catch { }
        }
        if ($fwTight.Count -gt 0) {
            $fwText = $fwText + '（白名单已收紧：' + $fwTight.Count + ' 条规则禁止它们改走校园网直连）'
        }
        if (-not $SkipDrift) {
            $fwDrift = Test-OnlyVpnFirewallDrift -Link $Link
            if ($null -ne $fwDrift) { $fwText = $fwText + ' ⚠ ' + $fwDrift }
        }
        # 三档默认出站动作必须是 Block —— Windows 里 Allow 规则优先于默认 Block，
        # 档位没设成 Block 就等于「规则建好了但根本不拦截」（2026-12-29 加的真值校验）。
        $blockedProfiles = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { $_.DefaultOutboundAction -eq 'Block' })
        if ($blockedProfiles.Count -lt 3) {
            $fwText = $fwText + ' ⚠ 三档默认出站动作只有 ' + $blockedProfiles.Count + '/3 是 Block，实际不会拦截，请重新开启一次'
        }
    } elseif (Test-Path -LiteralPath $OnlyVpnFwBackupFile) {
        $fwText = '备份文件在，但未找到启用的放行规则（可能已被手工清理）；请以三档默认出站动作为准'
    }
    if ($fwRules.Count -gt 0 -and $null -eq $Link) {
        $fwText = $fwText + ' ⚠ 手机不在场，此时连 WiFi 也无法上网（出站被防火墙全拦）'
    }
    $strictReady = Test-OnlyVpnFirewallStrict -Link $Link
    if ($fwRules.Count -gt 0 -and -not $strictReady) {
        $fwText = $fwText + ' ⚠ 严格生效判据未全部满足（模式、原 Allow、三档 Block 或网卡参数需复核）'
    }
    return [pscustomobject]@{ Mode = $fwMode; Text = $fwText; RuleCount = $fwRules.Count; TightCount = $fwTight.Count; StrictReady = [bool]$strictReady }
}

function Get-TaskStateFast {
    # 任务状态很少变，缓存 5 秒：后台监控每轮都要写状态快照，
    # 每次都问一次任务计划程序要 1 秒，会把轮询拖慢一倍。
    if ($script:TaskStateCache -and ((Get-Date) - $script:TaskStateCacheAt).TotalSeconds -lt 5) {
        return $script:TaskStateCache
    }
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $state = '未安装'
    if ($null -ne $task) { $state = [string]$task.State }
    $script:TaskStateCache = $state
    $script:TaskStateCacheAt = Get-Date
    return $state
}

function Get-StatusPayload {
    param([object]$Firewall = $null)
    # 给桌面程序（GUI）用的结构化状态输出（2026-12-29）。
    # 为什么需要它：防火墙状态在 Windows 里只能靠 Get-NetFirewallRule 读，
    # GUI 是纯 C# 程序，自己重造一遍防火墙查询既啰嗦又容易和脚本口径不一致
    # （脚本已经用「规则探测」修过「备份文件在就显示未开启」的误报）。
    # 所以统一由脚本产出 JSON，GUI 只负责显示 —— 一份口径，两个消费者。
    $proxy = Get-ProxyConfig
    $link = Get-PhoneLink
    $taskState = Get-TaskStateFast

    $paused = $false
    try { $paused = ($null -ne (Get-ManualRestorePause)) } catch { }

    # 防断网：读标记文件（不是读注册表 —— 封堵时注册表里是黑洞地址，看不出「本来配的是什么」）
    # 2026-12-29 修误报：原先默认值就是「未启用」，于是「开着但此刻没封堵（待命）」
    # 和「真的用「关闭防断网.cmd」关掉了」共用同一个字符串，界面一律显示「未启用 / 当前关闭」。
    # 现在三态分开：已封堵 / 已就绪（待命）/ 未启用（真被关掉）。
    # 2026-12-29 真值修正：防断网「是否关闭」必须看状态文件（on/off），
    # 不能只看当前进程自己的参数 —— 一次性 StatusJson 进程没带 -NoKillSwitch，值恒为 true，
    # 于是用户把防断网关掉后卡片仍显示「已就绪」，这正是「显示生效后还是改动前状态」的元凶。
    $killEnabledNow = Get-KillSwitchPreference
    $killState = '已就绪（待命：手机 VPN 不可用时自动断网）'
    if ($killEnabledNow -and (Test-KillSwitchActive)) {
        $killState = '已封堵（系统代理指向黑洞地址，走代理的应用全部连不上）'
    } elseif (-not $killEnabledNow) {
        $killState = '未启用（已用「VpnTether-关闭防断网.cmd」关闭）'
    }

    # 防火墙：规则探测 + 模式标注（与 Show-Status 同一口径）。
    # 整段抽成 Get-FirewallSnapshot：读防火墙规则实测 700 ms 以上，Watch 每轮都读会明显拖慢；
    # 现在 Watch 每 30 轮刷新一次快照并缓存，状态文件直接复用缓存。
    if ($null -eq $Firewall) { $Firewall = Get-FirewallSnapshot -Link $link }
    $fw = $Firewall

    $payload = [pscustomobject]@{
        TaskState = $taskState
        LinkPresent = ($null -ne $link)
        InterfaceAlias = $(if ($null -ne $link) { [string]$link.InterfaceAlias } else { '' })
        Gateway = $(if ($null -ne $link) { [string]$link.Gateway } else { '' })
        ProxyEnable = [int]$proxy.ProxyEnable
        ProxyServer = [string]$proxy.ProxyServer
        Paused = [bool]$paused
        KillSwitch = [string]$killState
        FirewallMode = [string]$fw.Mode
        FirewallText = [string]$fw.Text
        FirewallRuleCount = [int]$fw.RuleCount
        FirewallTightCount = [int]$fw.TightCount
        FirewallStrictReady = $(if ($fw.PSObject.Properties['StrictReady']) { [bool]$fw.StrictReady } else { $false })
        BackupPresent = [bool](Test-Path -LiteralPath $BackupFile)
        LogFile = [string]$LogFile
        Version = '1.6.0'
    }
    return $payload
}

function Save-FirewallSnapshotCache {
    param([object]$Snapshot)
    try {
        $payload = [pscustomobject]@{ At = (Get-Date).ToString('o'); Snapshot = $Snapshot }
        $payload | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $FirewallSnapshotCacheFile -Encoding UTF8
    } catch { }
}

function Get-CachedFirewallSnapshot {
    # 读磁盘上的防火墙快照缓存（60 秒内有效）。读不到/太旧就返回 $null，调用方现场读。
    try {
        if (-not (Test-Path -LiteralPath $FirewallSnapshotCacheFile)) { return $null }
        $obj = Get-Content -LiteralPath $FirewallSnapshotCacheFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $obj -or $null -eq $obj.Snapshot) { return $null }
        $age = (Get-Date) - [datetime]::Parse([string]$obj.At)
        if ($age.TotalSeconds -gt 60 -or $age.TotalSeconds -lt -5) { return $null }
        return $obj.Snapshot
    } catch { return $null }
}

function Write-StatusJson {
    # 把状态写成 data\status.json：GUI 每 10 秒刷一次，如果每次都起一个 powershell 进程读状态，
    # 光是启动 + Get-NetFirewallRule 就要 3 秒以上（实测），界面会明显卡。
    # 这里由脚本产出唯一真值文件，GUI 只读文件 → 一份口径、两个消费者、读取 <10 ms。
    # 防火墙快照优先用 Watch 缓存的那份（防火墙状态变化很慢，30 轮刷一次足够）；
    # 缓存为空（脚本刚启动、还没跑满一轮）才现场读一次。
    # 防火墙快照：优先用内存缓存（后台监控进程）→ 磁盘缓存（60 秒内）→ 现场重扫。
    # 现场重扫要 9–11 秒，而 GUI 每做一次卡片操作都会写一次状态 —— 这一步是「点一下等半天」的主因。
    $fwCache = $script:FirewallSnapshot
    if ($null -eq $fwCache -and -not $ForceFirewall -and -not $SkipDrift) { $fwCache = Get-CachedFirewallSnapshot }
    if ($null -eq $fwCache) {
        $fwCache = Get-FirewallSnapshot -Link (Get-PhoneLink) -SkipDrift:$SkipDrift
        Save-FirewallSnapshotCache -Snapshot $fwCache
    } else {
        # 缓存顺带续期：最多每 30 秒写一次磁盘，避免每秒写盘。
        try {
            $needSave = $true
            if (Test-Path -LiteralPath $FirewallSnapshotCacheFile) {
                if (((Get-Date) - (Get-Item -LiteralPath $FirewallSnapshotCacheFile).LastWriteTime).TotalSeconds -lt 30) { $needSave = $false }
            }
            if ($needSave) { Save-FirewallSnapshotCache -Snapshot $fwCache }
        } catch { }
    }
    $payload = Get-StatusPayload -Firewall $fwCache
    Ensure-DataDirectory
    # 每轮都写（内容不变也写）：GUI 用文件时间戳判断「状态是不是新鲜的」，
    # 不写就会让时间戳停在旧值，GUI 误以为快照过期而多起一个 powershell 进程（+3 秒）。
    $json = ($payload | ConvertTo-Json -Depth 4)
    $tmp = "$StatusJsonFile.tmp.$PID" + ([Guid]::NewGuid().ToString('N'))
    try {
        $json | Set-Content -LiteralPath $tmp -Encoding UTF8
        if (Test-Path -LiteralPath $StatusJsonFile) {
            # 原子替换：备份路径必须给一个真实文件名。
            # 传 $null（或空串）会让 .NET 的 File.Replace 抛「路径的形式不合法」——
            # 实测 PS 5.1 下 $null 被当成空路径，替换永远失败，状态文件从此不再更新，
            # GUI 会一直显示过期快照（2026-12-29 16:35 发现的真缺陷）。
            $bak = "$StatusJsonFile.bak"
            [System.IO.File]::Replace($tmp, $StatusJsonFile, $bak)
            try { [System.IO.File]::Delete($bak) } catch { }
        } else {
            [System.IO.File]::Move($tmp, $StatusJsonFile)
        }
    } catch {
        # 这里不能静默：状态文件写不出去 = GUI 显示的全是过期数据，用户会以为程序没在工作。
        try { Write-Log ('写状态快照失败：' + $_.Exception.Message) } catch { }
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    }
    return $payload
}

function Get-KillSwitchPreference {
    # 防断网开关的真值（2026-12-29）。
    # 优先级：状态文件（on/off，能在 1 秒内生效） > 计划任务参数 -NoKillSwitch（老安装，向后兼容）。
    param([switch]$Fast)
    try {
        if (Test-Path -LiteralPath $KillSwitchStateFile) {
            $v = ([IO.File]::ReadAllText($KillSwitchStateFile, [Text.Encoding]::UTF8)).Trim().ToLowerInvariant()
            if ($v -eq 'off') { return $false }
            if ($v -eq 'on') { return $true }
        }
    } catch { }
    if ($Fast) { return (-not $NoKillSwitch) }
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $t -and $t.Actions -and @($t.Actions).Count -gt 0) {
            if ([string]@($t.Actions)[0].Arguments -match '(?i)-NoKillSwitch') { return $false }
        }
    } catch { }
    return (-not $NoKillSwitch)
}

function Set-KillSwitchPreference {
    param([bool]$Enabled)
    Ensure-DataDirectory
    $v = if ($Enabled) { 'on' } else { 'off' }
    $tmp = "$KillSwitchStateFile.tmp.$PID." + ([Guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $tmp -Value $v -Encoding UTF8
    if (Test-Path -LiteralPath $KillSwitchStateFile) {
        try { [System.IO.File]::Replace($tmp, $KillSwitchStateFile, $null) }
        catch {
            Remove-Item -LiteralPath $KillSwitchStateFile -Force -ErrorAction SilentlyContinue
            [System.IO.File]::Move($tmp, $KillSwitchStateFile)
        }
    } else {
        [System.IO.File]::Move($tmp, $KillSwitchStateFile)
    }
}

function Invoke-KillSwitch {
    # 开关防断网：只写一个状态文件，不碰计划任务（旧做法要 10–25 秒）。
    $wantOn = -not $NoKillSwitch
    Set-KillSwitchPreference -Enabled $wantOn
    if (-not $wantOn) {
        # 正处于封堵态（系统代理指向黑洞）时关闭防断网，必须把代理还原：
        # 后台监控不再进封堵，但也不会退出封堵 → 电脑会一直连不上网。
        try {
            if (Test-KillSwitchActive) {
                $link = Get-PhoneLink
                if ($null -ne $link) {
                    if (-not (Exit-KillSwitch -Link $link -Reason '用户关闭了防断网')) {
                        Write-Log '关闭防断网时退出封堵态未成功，代理可能仍指向黑洞地址。'
                    }
                } else {
                    $lock = Enter-BridgeLock -TimeoutMs 3000
                    if ($null -ne $lock) {
                        try {
                            Set-ItemProperty -Path $RegistryPath -Name ProxyEnable -Type DWord -Value 0
                            Update-WinInetProxy
                            Set-KillSwitchState -Clear
                            Write-Log '手机不在场：已把系统代理恢复为直连。'
                        } finally { Exit-BridgeLock -Handle $lock }
                    }
                }
            }
        } catch { try { Write-Log ('关闭防断网时还原代理失败：' + $_.Exception.Message) } catch { } }
        Write-Log '防断网已关闭（状态文件 off）：后台监控会在 1 秒内停止封堵。'
        Write-Output '防断网已关闭（已持久保存，重启后仍然关闭）。'
    } else {
        Write-Log '防断网已开启（状态文件 on）：后台监控会在 1 秒内恢复待命。'
        Write-Output '防断网已开启（手机 VPN 不可用时会自动断网）。'
    }
}

function Write-FreshStatus {
    # 一次性动作结束后强制重扫防火墙，再写 status.json；不能复用动作前的内存/磁盘缓存。
    try {
        $script:FirewallSnapshot = Get-FirewallSnapshot -Link (Get-PhoneLink) -SkipDrift
        Save-FirewallSnapshotCache -Snapshot $script:FirewallSnapshot
        $null = Write-StatusJson
    } catch { try { Write-Log ('动作后写状态快照失败：' + $_.Exception.Message) } catch { } }
}

function Show-StatusJson {
    # 一次性打印状态 JSON（给命令行 / 排障用），**同时把快照写回 data\status.json**。
    # 2026-12-29：GUI 的状态卡片可以直接开关功能（防断网 / 仅VPN出站 / 系统代理），
    # 操作完必须立刻刷新快照，否则界面要等后台那 10 秒才跟上 —— 这里顺带写一次文件。
    $payload = Write-StatusJson
    Write-Output ($payload | ConvertTo-Json -Depth 4)
}
function Show-Status {
    $proxy = Get-ProxyConfig
    $link = Get-PhoneLink
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskState = '未安装'
    if ($null -ne $task) { $taskState = [string]$task.State }
    $gateway = ''
    $interfaceAlias = ''
    if ($null -ne $link) {
        $gateway = $link.Gateway
        $interfaceAlias = $link.InterfaceAlias
    }
    $pauseState = '无（自动接管未被暂停）'
    if ($null -ne (Get-ManualRestorePause)) { $pauseState = '有（用户手动恢复过，自动接管已持久暂停）' }
    $killEnabledNow = Get-KillSwitchPreference
    $killState = '已就绪（待命：手机 VPN 不可用时自动断网）'
    if (Test-KillSwitchActive) { $killState = '已封堵（系统代理指向黑洞地址，走代理的应用全部连不上）' }
    elseif (-not $killEnabledNow) { $killState = '未启用（已用「VpnTether-关闭防断网.cmd」关闭）' }
    # 防火墙状态改用「规则探测」而不是「备份文件是否存在」（R-8 修误报）：
    # 备份文件被删 / 规则被手工清掉时，备份不在但防火墙其实还开着 → 旧写法会误报「未开启」。
    $fwState = '未开启（只有系统代理层防护）'
    $fwRules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-*' -and $_.Enabled -eq 'True' })
    $fwTight = @($fwRules | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-BlockAppOn*' })
    $fwDrift = $null
    if ($fwRules.Count -gt 0) {
        $fwMode = ''
        if (Test-Path -LiteralPath $OnlyVpnFwBackupFile) {
            try {
                $fwBackup = Get-Content -LiteralPath $OnlyVpnFwBackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $fwBackup -and $fwBackup.PSObject.Properties['Whitelist'] -and [bool]$fwBackup.Whitelist) {
                    $fwMode = '（白名单版：豆包/MiniMax Code/UU远程 允许直连）'
                } else {
                    $fwMode = '（全断版：任何程序都不能直连）'
                }
            } catch { $fwMode = '' }
        }
        $fwState = ('已开启：放行 ' + $fwRules.Count + ' 条规则，其余出站一律拦截' + $fwMode)
        if ($fwTight.Count -gt 0) {
            $fwState = $fwState + '（白名单已收紧：' + $fwTight.Count + ' 条规则禁止豆包/MiniMax Code/UU远程 改走校园网直连）'
        }
    } elseif (Test-Path -LiteralPath $OnlyVpnFwBackupFile) {
        $fwState = '备份文件在，但未找到启用的放行规则（可能已被手工清理）；请以三档默认出站动作为准'
    }
    if ($fwRules.Count -gt 0) {
        $fwDrift = Test-OnlyVpnFirewallDrift -Link $link
        if ($null -ne $fwDrift) { $fwState = $fwState + ' ⚠ ' + $fwDrift }
        # 手机不在场 + 防火墙还开着 = 连 WiFi 也上不了网（内核层全拦），用户只会看到「频繁断联」。
        # 2026-12-29 14:03 用户实测踩到：拔线 → 恢复原网络 → 连 WiFi → 频繁断联。
        # 这里明确点破，并说明「恢复网络」现在会一并关闭防火墙。
        if ($null -eq $link) {
            $fwState = $fwState + ' ⚠ 手机不在场，此时连 WiFi 也无法上网（出站被防火墙全拦）；点「恢复网络」会一并关闭防火墙'
        }
    }
    [pscustomobject]@{
        后台任务 = $taskState
        手机USB共享 = $(if ($null -ne $link) { '已连接' } else { '未连接' })
        手机网卡 = $interfaceAlias
        手机地址 = $gateway
        系统代理已开启 = $(if ($proxy.ProxyEnable -eq 1) { '是' } else { '否' })
        当前代理 = $proxy.ProxyServer
        防断网状态 = $killState
        仅VPN出站防火墙 = $fwState
        暂停标记 = $pauseState
        原始配置备份 = $(if (Test-Path -LiteralPath $BackupFile) { '已保存' } else { '未保存' })
        日志文件 = $LogFile
    } | Format-List
}

# 实测（2026-12-28 21:05）：计划任务里的 PowerShell 5.1 默认用 GBK(936) 解码原生命令的 stdout，
# 中文 adb 输出会变乱码。GUI 起子进程时已显式设过 OutputEncoding=UTF8，只有后台 Watch 会中招。
# 放在所有函数定义之后：失败时 catch 里可以调用 Write-Log 把原因写进日志，而不是静默吞掉。
# 不改变执行时序 —— 唯一的执行入口是下面的 switch，它在这行之后才运行。
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch {
    try { Write-Log ('设置控制台输出编码失败（界面自动化的中文可能乱码）：' + $_.Exception.Message) } catch { }
}

try {
    switch ($Action) {
        'Install' { Install-BridgeTask; Write-FreshStatus }
        'Watch' { Invoke-Watch }
        'Once' { Invoke-Once; Write-FreshStatus }
        'Tether' { Invoke-Tether; Write-FreshStatus }
        'Restore' { Restore-OriginalProxy; Write-FreshStatus }
        'KillSwitch' { Invoke-KillSwitch; Write-FreshStatus }
        'Status' { Show-Status }
        'StatusJson' { Show-StatusJson }
        'Uninstall' { Uninstall-BridgeTask; Write-FreshStatus }
    }
} catch {
    Write-Log "操作失败：$($_.Exception.Message)"
    Write-FreshStatus
    Write-Error $_.Exception.Message
    exit 1
}
