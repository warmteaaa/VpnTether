param(
    [ValidateSet('Enable', 'Disable', 'Status')]
    [string]$Mode = 'Status',
    [int]$Port = 10808,
    [switch]$Whitelist,
    [int]$AutoRevertSeconds = 0,
    [string]$KeepFlagPath = ''
)
# 仅VPN出站（管理员级防火墙模式）
# 原理：把 Windows 防火墙三个配置档的「默认出站动作」改成 Block，停用系统原有全部出站允许规则，
#       只新增极少数放行规则（到手机代理端口的 TCP、到手机 DNS 的 53、DHCP）。
# 效果：内核级限制电脑侧出站路径，不依赖检测/轮询。拔 USB、关共享或改走其它网卡时，
#       原 Allow 已停用且三档默认 Block，不会回退到 Wi-Fi/校园网。
# 边界：若手机 VPN 断开但手机代理仍提供国内直连，Windows 无法直接读取手机 TUN 状态；
#       需要手机 VPN 自身的 kill switch/「屏蔽未通过 VPN 的连接」配合，电脑端出口复核是补充检测层。
# 需要管理员权限（改防火墙），会弹一次 UAC。Disable 按备份原样恢复。
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$baseDir = Split-Path -Parent $scriptDir
$dataDir = Join-Path $baseDir 'data'
$logFile = Join-Path $dataDir 'onlyvpn-firewall.log'
$backupFile = Join-Path $dataDir 'onlyvpn-firewall-backup.json'
$resultFile = Join-Path $dataDir 'onlyvpn-fw-result.txt'
$RulePrefix = 'VpnTether-OnlyVpn-'
$RuleGroup = 'VpnTether 仅VPN出站'

function Write-FwLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message
        [IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    Write-Output $Message
}

function Write-Result {
    param([string]$Text)
    try {
        [IO.File]::WriteAllText($resultFile, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $Text + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-SuspendEvidence {
    param([datetime]$Start, [datetime]$End)
    # 只有阶段耗时异常才查询；普通阶段不增加事件日志开销。
    $hits = New-Object System.Collections.ArrayList
    $queries = @(
        @{ Provider = 'Microsoft-Windows-Kernel-Power'; Ids = @(42, 107, 109, 506, 507, 566) },
        @{ Provider = 'Microsoft-Windows-Power-Troubleshooter'; Ids = @(1) },
        @{ Provider = 'Microsoft-Windows-Kernel-General'; Ids = @(1) },
        @{ Provider = 'Microsoft-Windows-Kernel-Boot'; Ids = @(20, 27, 28) }
    )
    foreach ($q in $queries) {
        try {
            $events = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $q.Provider; StartTime = $Start.AddSeconds(-2); EndTime = $End.AddSeconds(2) } -ErrorAction Stop |
                Where-Object { $q.Ids -contains $_.Id }
            foreach ($event in $events) {
                $firstLine = ([string]$event.Message -split "`r?`n")[0]
                [void]$hits.Add(($event.TimeCreated.ToString('HH:mm:ss') + ' ' + $event.ProviderName + ' ' + $event.Id + ' ' + $firstLine))
            }
        } catch { }
    }
    return ($hits -join '；')
}

function Write-Phase {
    param([string]$Tag)
    $now = Get-Date
    if (Get-Variable -Name 'PhaseLast' -Scope Script -ErrorAction SilentlyContinue) {
        $seconds = [math]::Round(($now - $script:PhaseLast).TotalSeconds, 2)
        $detail = ''
        if ($seconds -ge 300) {
            $evidence = Get-SuspendEvidence -Start $script:PhaseLast -End $now
            if (-not [string]::IsNullOrWhiteSpace($evidence)) {
                $detail = '；检测到睡眠/低功耗恢复或系统时间跳变，墙钟耗时包含挂起时间，不能视为规则处理耗时：' + $evidence
            } else {
                $detail = '；未发现明确休眠事件，需排查安全桌面等待、进程挂起或防火墙服务阻塞'
            }
        }
        Write-FwLog ('阶段耗时：' + $Tag + ' ' + $seconds + ' 秒' + $detail + '。')
    } else {
        Write-FwLog ('阶段耗时：' + $Tag + '（计时起点）。')
    }
    $script:PhaseLast = $now
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PhoneNetFast {
    # .NET 快路径：不 dot-source 主脚本，避免把 Watch/Install 等入口带进管理员进程。
    try {
        $interfaces = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        foreach ($nic in $interfaces) {
            if ($nic.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ([string]$nic.Description -notmatch 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)') { continue }
            $props = $nic.GetIPProperties()
            $gateway = @($props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork }) | Select-Object -First 1
            $address = @($props.UnicastAddresses | Where-Object {
                $_.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and -not [Net.IPAddress]::IsLoopback($_.Address)
            }) | Select-Object -First 1
            if ($null -eq $gateway -or $null -eq $address) { continue }
            $prefix = [int]$address.PrefixLength
            $ipBytes = $address.Address.GetAddressBytes()
            $subnetBytes = New-Object 'byte[]' 4
            for ($k = 0; $k -lt 4; $k++) {
                $bits = [Math]::Max(0, [Math]::Min(8, $prefix - 8 * $k))
                if ($bits -eq 8) { $subnetBytes[$k] = $ipBytes[$k] }
                elseif ($bits -eq 0) { $subnetBytes[$k] = 0 }
                else { $subnetBytes[$k] = $ipBytes[$k] -band [byte]((256 - [Math]::Pow(2, 8 - $bits))) }
            }
            return [pscustomobject]@{
                Alias = [string]$nic.Name
                Gateway = [string]$gateway.Address
                LocalIp = [string]$address.Address
                PrefixLength = $prefix
                Subnet = ('{0}.{1}.{2}.{3}/{4}' -f $subnetBytes[0], $subnetBytes[1], $subnetBytes[2], $subnetBytes[3], $prefix)
            }
        }
    } catch { }
    return $null
}

function Get-PhoneNet {
    $fast = Get-PhoneNetFast
    if ($null -ne $fast) { return $fast }
    $cfg = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
        $_.InterfaceDescription -like '*Remote NDIS*' -and $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' -and $_.IPv4Address -and $_.IPv4DefaultGateway
    }) | Select-Object -First 1
    if ($null -eq $cfg) { return $null }
    $gwObj = @($cfg.IPv4DefaultGateway) | Where-Object { $_.NextHop } | Select-Object -First 1
    $addrObj = @($cfg.IPv4Address) | Where-Object { $_.IPAddress } | Select-Object -First 1
    if ($null -eq $gwObj -or $null -eq $addrObj) { return $null }
    $prefix = [int]$addrObj.PrefixLength
    $ipBytes = ([Net.IPAddress]::Parse([string]$addrObj.IPAddress)).GetAddressBytes()
    $shift = 8 - [int]($prefix % 8)
    if ($shift -eq 8) { $shift = 0 }
    $subnetBytes = New-Object 'byte[]' 4
    for ($k = 0; $k -lt 4; $k++) {
        $bitsInOctet = [Math]::Max(0, [Math]::Min(8, $prefix - 8 * $k))
        if ($bitsInOctet -eq 8) { $subnetBytes[$k] = $ipBytes[$k] }
        elseif ($bitsInOctet -eq 0) { $subnetBytes[$k] = 0 }
        else { $subnetBytes[$k] = $ipBytes[$k] -band [byte]((256 - [Math]::Pow(2, 8 - $bitsInOctet))) }
    }
    $subnet = ('{0}.{1}.{2}.{3}/{4}' -f $subnetBytes[0], $subnetBytes[1], $subnetBytes[2], $subnetBytes[3], $prefix)
    return [pscustomobject]@{
        Alias = [string]$cfg.InterfaceAlias
        Gateway = [string]$gwObj.NextHop
        LocalIp = [string]$addrObj.IPAddress
        PrefixLength = $prefix
        Subnet = $subnet
    }
}

function Remove-OurRules {
    # 2026-12-29 提速：原来「列出全部防火墙规则再逐条删」，现在按前缀通配取一次 + 一次批量删。
    $names = @(Get-NetFirewallRule -Name ($RulePrefix + '*') -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
    if ($names.Count -eq 0) { return }
    try { Remove-NetFirewallRule -Name $names -ErrorAction SilentlyContinue } catch { }
    # 批量删完再确认一遍，残留的才逐条补刀
    foreach ($r in @(Get-NetFirewallRule -Name ($RulePrefix + '*') -ErrorAction SilentlyContinue)) {
        try { Remove-NetFirewallRule -Name $r.Name -ErrorAction Stop } catch { Write-FwLog ('删除规则失败：' + $r.Name + ' ' + $_.Exception.Message) }
    }
}

function Restore-Firewall {
    $backup = $null
    if (Test-Path -LiteralPath $backupFile) {
        try { $backup = Get-Content -LiteralPath $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $backup = $null }
    }
    Remove-OurRules
    if ($null -ne $backup) {
        foreach ($pn in @('Domain', 'Private', 'Public')) {
            $val = ''
            $prop = $backup.Profiles.PSObject.Properties[$pn]
            if ($null -ne $prop) { $val = [string]$prop.Value }
            if ($val) {
                try { Set-NetFirewallProfile -Profile $pn -DefaultOutboundAction $val -ErrorAction Stop }
                catch { try { Set-NetFirewallProfile -Profile $pn -DefaultOutboundAction Allow -ErrorAction Stop } catch { } }
            }
        }
        $names = @()
        try { if ($backup.DisabledAllowRuleNames) { $names = @($backup.DisabledAllowRuleNames) } } catch { }
        # 2026-12-29 提速：原来逐条 Enable-NetFirewallRule（163 次调用），现在一次把全部名字传进去。
        if ($names.Count -gt 0) {
            try { Enable-NetFirewallRule -Name $names -ErrorAction SilentlyContinue } catch { }
        }
        if (Test-Path -LiteralPath $backupFile) { Remove-Item -LiteralPath $backupFile -Force -ErrorAction SilentlyContinue }
        Write-FwLog ("已关闭仅VPN出站：恢复出站默认动作、重新启用 " + $names.Count + " 条原有出站允许规则、删除本模式规则。")
    } else {
        try { Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow -ErrorAction Stop } catch { }
        Write-FwLog '未找到备份文件：已删除本模式规则并把出站默认动作设为 Allow。'
    }
}

function Test-ProxyPortNow {
    param([string]$Gw, [int]$P)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($Gw, $P, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(1500)) { return $false }
        $client.EndConnect($async)
        return $true
    } catch { return $false } finally { $client.Close() }
}

function Invoke-Enable {
    # 无手机时直接 NOPHONE，连管理员检查都不必先做。
    $phone = Get-PhoneNet
    if ($null -eq $phone) {
        Write-FwLog '没有找到已连接的手机 USB 共享网卡（Remote NDIS）。请先插好手机并开启「USB 共享网络」后再开启仅VPN出站。'
        Write-Result 'NOPHONE'
        exit 1
    }
    if (-not (Test-IsAdmin)) {
        Write-FwLog '需要管理员权限：请双击『VpnTether-开启仅VPN出站.cmd』并在 UAC 里点「是」。'
        Write-Result 'NEEDADMIN'
        exit 2
    }
    $gw = $phone.Gateway
    $subnet = $phone.Subnet
    $alias = $phone.Alias
    Write-FwLog "检测到手机共享网卡：$alias，本机 $($phone.LocalIp)，网关/代理 $gw，子网 $subnet"

    $backupExists = Test-Path -LiteralPath $backupFile
    $backup = $null
    if ($backupExists) {
        try { $backup = Get-Content -LiteralPath $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $backup = $null }
    }
    $firstTime = $false
    if ($null -eq $backup) {
        $profileMap = [ordered]@{}
        foreach ($p in @(Get-NetFirewallProfile | Where-Object { $_.Name -in @('Domain', 'Private', 'Public') })) { $profileMap[[string]$p.Name] = [string]$p.DefaultOutboundAction }
        $allowNames = @(Get-NetFirewallRule -Direction Outbound -Action Allow -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Name -notlike ($RulePrefix + '*') } | ForEach-Object { [string]$_.Name })
        $backupObj = [pscustomobject]@{
            CreatedAt = (Get-Date).ToString('s')
            Profiles = [pscustomobject]$profileMap
            DisabledAllowRuleNames = $allowNames
            Gateway = $gw
            Subnet = $subnet
            InterfaceAlias = $alias
            Port = $Port
            Whitelist = [bool]$Whitelist
        }
        $backupObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $backupFile -Encoding UTF8
        $backup = $backupObj
        $firstTime = $true
        Write-FwLog ("已保存防火墙备份：$backupFile（原出站默认动作：" + (($profileMap.Keys | ForEach-Object { "$_=$($profileMap[$_])" }) -join '，') + "；原出站允许规则 $($allowNames.Count) 条）")
    } else {
        Write-FwLog '检测到已开启过仅VPN出站：按当前手机网卡刷新放行规则（原备份保留）。'
    }
    # 把本次仍启用的新出站 Allow 也并入备份；否则第三方后来新增的规则会绕过三档 Block。
    $currentAllowNames = @(Get-NetFirewallRule -Direction Outbound -Action Allow -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Name -notlike ($RulePrefix + '*') } | ForEach-Object { [string]$_.Name })
    $backup.DisabledAllowRuleNames = @(@($backup.DisabledAllowRuleNames) + $currentAllowNames | Sort-Object -Unique)
    # 记录本次实际模式；严格模式和旧白名单模式切换时，状态不能沿用旧值。
    $backup.Whitelist = [bool]$Whitelist
    $backup | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $backupFile -Encoding UTF8
    $cutoverStarted = $false

    try {
        # 先创建本程序的新规则，再停用原 Allow / 设置三档 Block。
        # 这样网卡消失或建规则失败时，只清理本前缀的半成品，不需要回滚用户原有策略。
        Write-Phase '删除本模式旧规则';
        Remove-OurRules

        New-NetFirewallRule -Name ($RulePrefix + 'AllowProxy') -DisplayName '仅VPN出站：只允许到手机代理端口' -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Protocol TCP -RemoteAddress $subnet -RemotePort $Port -InterfaceAlias $alias | Out-Null
        New-NetFirewallRule -Name ($RulePrefix + 'AllowPhoneDnsUdp') -DisplayName '仅VPN出站：允许到手机DNS(UDP)' -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Protocol UDP -RemoteAddress $gw -RemotePort 53 -InterfaceAlias $alias | Out-Null
        New-NetFirewallRule -Name ($RulePrefix + 'AllowPhoneDnsTcp') -DisplayName '仅VPN出站：允许到手机DNS(TCP)' -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Protocol TCP -RemoteAddress $gw -RemotePort 53 -InterfaceAlias $alias | Out-Null
        New-NetFirewallRule -Name ($RulePrefix + 'AllowDhcp') -DisplayName '仅VPN出站：允许DHCP续租' -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Protocol UDP -LocalPort 68 -RemotePort 67 | Out-Null

        Write-Phase '基础放行规则（代理/DNS/DHCP）';
        if ($Whitelist) {
            # 白名单程序自动发现（2026-12-29，跨设备可移植性改造）：
            # 原来这里是 8 条写死的绝对路径，换一台电脑必然失配 → 白名单失效 → 豆包/MiniMax/UU 被全拦。
            # 现在改为「按可执行文件名 + 常见安装根目录」自动定位，找到哪个算哪个，找不到就跳过（并记日志）。
            # 想手工指定时，把路径写进 data\onlyvpn-whitelist.txt（每行一个 exe 路径），优先级最高。
                # 两阶段搜索：先打「精准候选目录」（快，命中即止），再退回全盘扫描（慢，最后手段）。
                # 2026-12-29 实测：全盘 Depth4 扫描要 30 秒以上，不能放在主路径上。
                $exes = @()
                $manualList = Join-Path $dataDir 'onlyvpn-whitelist.txt'
                if (Test-Path -LiteralPath $manualList) {
                    try {
                        foreach ($line in ([IO.File]::ReadAllLines($manualList, [System.Text.Encoding]::UTF8))) {
                            $ln = $line.Trim()
                            if ($ln -and (-not $ln.StartsWith('#')) -and (Test-Path -LiteralPath $ln)) { $exes += $ln }
                        }
                    } catch { }
                }
                if ($exes.Count -eq 0) {
                    $wanted = @('Doubao.exe', 'MiniMax Code.exe', 'GameViewer.exe', 'GameViewerServer.exe',
                        'GameViewerHealthd.exe', 'GameViewerService.exe', 'uuyc-cli.exe', 'uuyc-mux.exe')
                    $pf86 = [Environment]::GetFolderPath('ProgramFilesX86')
                    $uname = $env:USERNAME
                    # 阶段一：精准候选目录（毫秒级命中）
                    $fastRoots = @()
                    foreach ($b2 in @($env:ProgramFiles, $pf86)) {
                        if ($b2) { $fastRoots += $b2 }
                    }
                    # 用户 profile 可能跨盘重定向（真机：环境变量指 C:\Users\x，实际装在 D:\Users\x）
                    foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
                        $r0 = $drive.Root
                        if (-not $r0 -or ($r0 -notmatch '^[A-Z]:')) { continue }
                        # 每个盘上的 Program Files / 应用商店目录（软件不一定装在 C 盘）
                        foreach ($sub in @('Program Files', 'Program Files (x86)', 'ProgramData', 'AppStoreSoftstore\Install')) {
                            $rp = Join-Path $r0 $sub
                            if (Test-Path -LiteralPath $rp) { $fastRoots += $rp }
                        }
                        if ($uname) {
                            $up = Join-Path $r0 ('Users\' + $uname)
                            if (Test-Path -LiteralPath $up) {
                                $fastRoots += (Join-Path $up 'AppData\Local\Programs')
                                $fastRoots += (Join-Path $up 'AppData\Local')
                                $fastRoots += (Join-Path $up 'AppData\Roaming')
                            }
                        }
                    }
                    $fastRoots = @($fastRoots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Sort-Object -Unique)
                    $remain = @()
                    foreach ($w in $wanted) {
                        $found = $null
                        foreach ($r in $fastRoots) {
                            if ($found) { break }
                            try {
                                $hit = Get-ChildItem -LiteralPath $r -Filter $w -File -Recurse -Depth 3 -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.exe' } | Select-Object -First 1
                                if ($hit) { $found = $hit.FullName }
                            } catch { }
                        }
                        if ($found) { $exes += $found } else { $remain += $w }
                    }
                    # 阶段二：全盘兜底（只在阶段一没找全时才跑，慢）
                    if ($remain.Count -gt 0) {
                        $slowRoots = @()
                        foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
                            $r0 = $drive.Root
                            if ($r0 -and ($r0 -match '^[A-Z]:')) { $slowRoots += $r0 }
                        }
                        foreach ($w in $remain) {
                            $found = $null
                            foreach ($r in $slowRoots) {
                                if ($found) { break }
                                try {
                                    $hit = Get-ChildItem -LiteralPath $r -Filter $w -File -Recurse -Depth 4 -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.exe' } | Select-Object -First 1
                                    if ($hit) { $found = $hit.FullName }
                                } catch { }
                            }
                            if ($found) { $exes += $found } else { Write-FwLog ('白名单自动发现未找到：' + $w + '（如需放行请在 data\onlyvpn-whitelist.txt 里写它的完整路径）') }
                        }
                    }
                }
                $exes = @($exes | Sort-Object -Unique)
            $i = 0
            foreach ($exe in $exes) {
                if (Test-Path -LiteralPath $exe) {
                    $i++
                    New-NetFirewallRule -Name ($RulePrefix + ('AllowApp' + $i)) -DisplayName ('仅VPN出站白名单：' + (Split-Path -Leaf $exe)) -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Program $exe | Out-Null
                }
            }
            # 收紧白名单（2026-12-29 用户拍板「收紧白名单 / IP 泄露风险最低」）：
            # 白名单程序（豆包 / MiniMax Code / UU远程）本来就在走手机 USB 共享网卡，
            # 但上面的 Allow 规则没绑网卡 —— 手机一拔，这些程序就会改走校园网 WLAN 直连，
            # 真实 IP 就从校园网出去了。加显式 Block 规则把它们锁在手机网卡上。
            # Windows 防火墙里 Block 规则优先于 Allow 规则，所以这条收紧是生效的。
            # 注意：不能用「Status = Up」筛选（2026-12-29 真机踩到）：
            # 校园网 WLAN 在未连接时状态是 Disconnected，但旧 IP（10.18.158.53）还留在网卡上，
            # 一旦它重新连上就会变成一条新的直连出口 —— 而那正是最需要提前锁住的一块网卡。
            # 所以判据改成「有 IPv4 地址」或「当前是 Up」，并且额外排除 RNDIS/USB 网卡（按网卡描述，不按名字，
            # 避免手机重新枚举后网卡名撞上别的适配器、被误锁导致豆包也出不了网）。
            $otherIfaces = @(@(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
                    $_.IPv4Address -or ($_.NetAdapter -and $_.NetAdapter.Status -eq 'Up')
                } | Where-Object {
                    $desc = ''
                    if ($_.NetAdapter) { $desc = [string]$_.NetAdapter.InterfaceDescription }
                    ($desc -notmatch 'Remote NDIS|RNDIS|USB.*(Network|Ethernet)')
                } | ForEach-Object { [string]$_.InterfaceAlias }) | Sort-Object -Unique | Where-Object { $_ -and ($_ -ne $alias) })
            Write-Phase '白名单程序放行规则';
            $k = 0
            foreach ($exe in $exes) {
                if (-not (Test-Path -LiteralPath $exe)) { continue }
                foreach ($ifc in $otherIfaces) {
                    $k++
                    New-NetFirewallRule -Name ($RulePrefix + ('BlockAppOn' + $k)) -DisplayName ('仅VPN出站收紧：禁止 ' + (Split-Path -Leaf $exe) + ' 走「' + $ifc + '」直连') -Group $RuleGroup -Direction Outbound -Action Block -Profile Any -Enabled True -Program $exe -InterfaceAlias $ifc | Out-Null
                }
            }
            Write-Phase '收紧（锁网卡）规则';
            $dnsServers = @()
            foreach ($d in @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
                if ($d.InterfaceAlias -eq $alias) { continue }
                foreach ($s in @($d.ServerAddresses)) { if ($s -and ($dnsServers -notcontains $s)) { $dnsServers += [string]$s } }
            }
            $j = 0
            foreach ($s in $dnsServers) {
                foreach ($proto in @('UDP', 'TCP')) {
                    $j++
                    New-NetFirewallRule -Name ($RulePrefix + ('AllowWlanDns' + $j)) -DisplayName ('仅VPN出站白名单：校园网 DNS ' + $proto + ' ' + $s) -Group $RuleGroup -Direction Outbound -Action Allow -Profile Any -Enabled True -Protocol $proto -RemoteAddress $s -RemotePort 53 | Out-Null
                }
            }
            Write-FwLog ("白名单模式：已放行 $i 个程序（豆包客户端、MiniMax Code、UU远程），并放行校园网 DNS：$($dnsServers -join '，')。")
            Write-FwLog ("白名单已收紧：新增 $k 条 Block 规则，禁止这些程序走「" + ($otherIfaces -join '、') + "」直连 —— 它们只能经手机 USB 共享出网（手机侧 VPN 断不关电脑的事由手机自己决定），绝不走校园网。")
            if ($k -eq 0) {
                Write-FwLog '警告：没有可锁的其它网卡，收紧未生效（本机只有手机 RNDIS 一块带 IP 的网卡）。'
            }
        } else {
            Write-FwLog '全断模式：除手机代理 / 手机 DNS / DHCP 外不放行任何程序（豆包客户端、MiniMax Code、UU远程 会同时断网）。'
        }

        Write-Phase '校园网 DNS 放行规则';

        # 阻断切换前第二次只读复检：覆盖休眠、拔线、关闭共享和 DHCP 参数变化。
        $phoneNow = Get-PhoneNet
        if ($null -eq $phoneNow) { throw 'NOPHONE: 切换前手机 USB 共享网卡已消失，尚未停用原规则或设置三档 Block。' }
        if ([string]$phoneNow.Alias -ne [string]$alias -or [string]$phoneNow.Gateway -ne [string]$gw -or [string]$phoneNow.Subnet -ne [string]$subnet) {
            throw ('NOPHONE: 切换前手机网卡参数已变化，已放弃本次切换；尚未停用原规则或设置三档 Block。')
        }

        # 最后才做破坏性切换。Allow 规则优先于默认 Block，两步都必须保留并做真值复核。
        $cutoverStarted = $true
        $names = @($backup.DisabledAllowRuleNames)
        $failCount = 0
        if ($names.Count -gt 0) {
            $needDisable = @(Get-NetFirewallRule -Name $names -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' } | ForEach-Object { [string]$_.Name })
            $alreadyOff = $names.Count - $needDisable.Count
            if ($needDisable.Count -gt 0) {
                try { Disable-NetFirewallRule -Name $needDisable -ErrorAction SilentlyContinue } catch { }
            }
            $stillEnabled = @(Get-NetFirewallRule -Name $names -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' })
            $failCount = $stillEnabled.Count
            foreach ($s in $stillEnabled) { Write-FwLog ('停用原规则失败（该规则仍放行）：' + $s.Name) }
            Write-FwLog ('停用原有出站允许规则：本次需停用 ' + $needDisable.Count + ' 条，原本已停用 ' + $alreadyOff + ' 条，失败 ' + $failCount + ' 条。')
        }
        if ($failCount -gt 0) { throw ('仍有 ' + $failCount + ' 条原出站 Allow 未能停用，不能宣称仅VPN出站已经生效。') }
        Set-NetFirewallProfile -Profile Domain,Private,Public -Enabled True -DefaultOutboundAction Block
        Write-Phase '阻断式切换（停原Allow并设三档Block）';
        $profilesNow = @(Get-NetFirewallProfile | Where-Object { $_.Name -in @('Domain', 'Private', 'Public') })
        $bad = @($profilesNow | Where-Object { $_.DefaultOutboundAction -ne 'Block' })
        if ($bad.Count -gt 0) { throw ('防火墙出站默认动作未全部变为 Block：' + (($bad | ForEach-Object { $_.Name + '=' + $_.DefaultOutboundAction }) -join '，')) }

        $portOk = Test-ProxyPortNow -Gw $gw -P $Port
        $modeName = '全断'
        Write-Phase '收尾校验';
        if ($Whitelist) { $modeName = '白名单保留（豆包/MiniMax Code/UU远程 可直连）' }
        Write-FwLog "仅VPN出站已开启：模式=$modeName；手机代理 ${gw}:$Port（子网 $subnet，网卡 $alias）；当前代理端口可达=$portOk。USB断开、关闭共享或改走其它网卡由内核规则持续封堵；手机上游 VPN 失效回退仍需手机 kill switch 与电脑端出口复核配合。"
        Write-Result "ENABLED whitelist=$([bool]$Whitelist) gateway=$gw port=$Port"
    } catch {
        $failure = $_.Exception.Message
        Write-FwLog ('开启未完成：' + $failure)
        if ($cutoverStarted -or $backupExists) {
            Write-FwLog '检测到既有开启状态或阻断切换已开始，按备份完整恢复原防火墙策略。'
            Restore-Firewall
        } else {
            Remove-OurRules
            if ($firstTime -and (Test-Path -LiteralPath $backupFile)) {
                Remove-Item -LiteralPath $backupFile -Force -ErrorAction SilentlyContinue
                Write-FwLog '已清理本次新建但未投入使用的备份；未改动任何原防火墙策略。'
            }
        }
        if ($failure.StartsWith('NOPHONE:')) {
            Write-Result ('NOPHONE ' + $failure.Substring(9))
        } else {
            Write-Result ('FAILED ' + $failure)
        }
        exit 1
    }

    if ($AutoRevertSeconds -gt 0) {
        if (-not $KeepFlagPath) { $KeepFlagPath = Join-Path $dataDir 'onlyvpn-keep.flag' }
        if (Test-Path -LiteralPath $KeepFlagPath) { Remove-Item -LiteralPath $KeepFlagPath -Force -ErrorAction SilentlyContinue }
        Write-FwLog "安全保险：$AutoRevertSeconds 秒内没有收到保留标记（$KeepFlagPath）就自动关闭仅VPN出站。"
        $deadline = (Get-Date).AddSeconds($AutoRevertSeconds)
        $kept = $false
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $KeepFlagPath) { $kept = $true; break }
            Start-Sleep -Seconds 2
        }
        if ($kept) {
            Remove-Item -LiteralPath $KeepFlagPath -Force -ErrorAction SilentlyContinue
            Write-FwLog '收到保留标记：仅VPN出站保持开启。'
            Write-Result "KEPT whitelist=$([bool]$Whitelist) gateway=$gw port=$Port"
        } else {
            Write-FwLog '自动回滚：超时未收到保留标记，关闭仅VPN出站。'
            Restore-Firewall
            Write-Result 'AUTOREVERTED'
            exit 3
        }
    }
}

function Invoke-Disable {
    if (-not (Test-IsAdmin)) {
        Write-FwLog '需要管理员权限：请双击『VpnTether-关闭仅VPN出站.cmd』并在 UAC 里点「是」。'
        Write-Result 'NEEDADMIN'
        exit 2
    }
    Restore-Firewall
    Write-Result 'DISABLED'
    $profilesNow = @(Get-NetFirewallProfile | Where-Object { $_.Name -in @('Domain', 'Private', 'Public') })
    Write-FwLog ('当前出站默认动作：' + (($profilesNow | ForEach-Object { $_.Name + '=' + $_.DefaultOutboundAction }) -join '，'))
}

function Show-FwStatus {
    $exists = Test-Path -LiteralPath $backupFile
    $txt = '未开启'
    if ($exists) { $txt = '已开启' }
    Write-Output ('仅VPN出站防火墙：' + $txt)
    $rules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ($RulePrefix + '*') })
    Write-Output ('本模式防火墙规则：' + $rules.Count + ' 条')
    $tight = @($rules | Where-Object { $_.Name -like 'VpnTether-OnlyVpn-BlockAppOn*' })
    if ($tight.Count -gt 0) {
        Write-Output ('白名单收紧规则：' + $tight.Count + ' 条（禁止豆包/MiniMax Code/UU远程 改走校园网直连）')
    }
    $profilesNow = @(Get-NetFirewallProfile | Where-Object { $_.Name -in @('Domain', 'Private', 'Public') })
    Write-Output ('当前出站默认动作：' + (($profilesNow | ForEach-Object { $_.Name + '=' + $_.DefaultOutboundAction }) -join '，'))
    if ($exists) {
        try {
            $b = Get-Content -LiteralPath $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $wm = '全断'
            if ($b.Whitelist) { $wm = '白名单保留' }
            Write-Output ('开启于 ' + $b.CreatedAt + '，模式=' + $wm + '，网关=' + $b.Gateway + '，代理端口=' + $b.Port)
        } catch { }
    }
}

switch ($Mode) {
    'Enable' { Invoke-Enable }
    'Disable' { Invoke-Disable }
    'Status' { Show-FwStatus }
}