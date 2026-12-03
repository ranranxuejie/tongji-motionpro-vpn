# 守护进程：MotionPro 一连上（或重连）就立刻把路由改成「只让校园网段走 VPN」，
# 恢复物理默认路由，从而不抢 Clash TUN、不影响代理节点。
#
# 由计划任务以 SYSTEM 身份常驻（见 install-watch.ps1），无 UAC。
# 手动：
#   .\watch-split.ps1 -Once     # 跑一轮
#   .\watch-split.ps1           # 常驻（Ctrl+C 停）
[CmdletBinding()]
param(
    [int]$IntervalSec = 2,
    [switch]$Once,
    [string]$LogPath = (Join-Path $env:ProgramData 'tongji-motionpro-vpn\watch.log'),
    [string]$StatePath = (Join-Path $env:ProgramData 'tongji-motionpro-vpn\netstate.json'),
    [string[]]$Domains = @('agi.tongji.edu.cn','hpc.tongji.edu.cn','www.tongji.edu.cn','study.tongji.edu.cn','my.tongji.edu.cn')
)

$ErrorActionPreference = 'SilentlyContinue'

$CampusPrefixes = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '202.120.0.0/16')
$CampusDns      = @('202.120.190.208', '202.120.190.108')
$VpnHost        = 'vpn.tongji.cn'
$TunMarkers     = @('Meta', 'Clash', 'TUN', 'Mihomo', 'sing-box')

function Write-WLog([string]$msg) {
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    try {
        $dir = Split-Path -Parent $LogPath
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 2MB) { Move-Item $LogPath "$LogPath.1" -Force }
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    } catch { }
    Write-Host $line
}

function Save-State($obj) {
    try {
        $dir = Split-Path -Parent $StatePath
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $obj | ConvertTo-Json | Set-Content -Path $StatePath -Encoding UTF8
    } catch { }
}
function Load-State {
    if (Test-Path $StatePath) { try { return Get-Content $StatePath -Raw | ConvertFrom-Json } catch { } }
    return $null
}

function Get-AdName([int]$ifIndex) {
    $a = Get-NetAdapter -InterfaceIndex $ifIndex -ErrorAction SilentlyContinue
    if ($a) { return "$($a.Name)|$($a.InterfaceDescription)" }
    return ''
}
function Test-IsTun([int]$ifIndex) {
    $n = Get-AdName $ifIndex
    foreach ($m in $TunMarkers) { if ($n -like "*$m*") { return $true } }
    return $false
}

function Get-VpnIf {
    foreach ($i in (Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        if ($i.InterfaceAlias -notlike '*Array Networks*') { continue }
        $ip = (Get-NetIPAddress -InterfaceIndex $i.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
               Select-Object -First 1).IPAddress
        if ($ip -and $ip -notlike '169.254.*') {
            return [pscustomobject]@{ Index = $i.InterfaceIndex; Alias = $i.InterfaceAlias; Ip = $ip }
        }
    }
    return $null
}

function Get-VpnDefault($vpn) {
    Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object InterfaceIndex -eq $vpn.Index | Select-Object -First 1
}

function Get-PhysDefault {
    $vpn = Get-VpnIf
    foreach ($r in (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)) {
        if ($vpn -and $r.InterfaceIndex -eq $vpn.Index) { continue }
        if (Test-IsTun $r.InterfaceIndex) { continue }
        return $r
    }
    return $null
}

function Get-PhysGateway {
    # 依次尝试：现有默认路由 → MotionPro 钉住的端点路由 → DHCP → 上次记录
    $vpn = Get-VpnIf

    $d = Get-PhysDefault
    if ($d) { return [pscustomobject]@{ IfIndex = $d.InterfaceIndex; Gw = $d.NextHop; Src = 'default-route' } }

    # MotionPro 会把 vpn.tongji.cn 的 /32 钉到物理网关，用它反推最准
    $vpnIps = @(Resolve-DnsName $VpnHost -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress)
    foreach ($ip in $vpnIps) {
        foreach ($r in (Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "$ip/32" -ErrorAction SilentlyContinue)) {
            if ($vpn -and $r.InterfaceIndex -eq $vpn.Index) { continue }
            if (Test-IsTun $r.InterfaceIndex) { continue }
            if (-not $r.NextHop -or $r.NextHop -eq '0.0.0.0') { continue }
            return [pscustomobject]@{ IfIndex = $r.InterfaceIndex; Gw = $r.NextHop; Src = 'pinned-vpn-host' }
        }
    }
    # 退而求其次：任意非 on-link、非伪造 IP 的 /32
    foreach ($r in (Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.DestinationPrefix -match '/32$' })) {
        if ($vpn -and $r.InterfaceIndex -eq $vpn.Index) { continue }
        if (Test-IsTun $r.InterfaceIndex) { continue }
        if (-not $r.NextHop -or $r.NextHop -eq '0.0.0.0') { continue }
        if ($r.NextHop -like '198.18.*' -or $r.NextHop -like '169.254.*') { continue }
        $ad = Get-NetIPAddress -InterfaceIndex $r.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if (-not $ad) { continue }
        return [pscustomobject]@{ IfIndex = $r.InterfaceIndex; Gw = $r.NextHop; Src = 'pinned-endpoint' }
    }

    $cfg = Get-CimInstance Win32_NetworkAdapterConfiguration -ErrorAction SilentlyContinue |
           Where-Object { $_.IPEnabled -and $_.DefaultIPGateway } |
           Where-Object { $_.DefaultIPGateway | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } }
    if ($cfg) {
        $gw = ($cfg.DefaultIPGateway | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1)
        $ni = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $cfg.Description -and (Get-NetAdapter -InterfaceIndex $_.InterfaceIndex).InterfaceDescription -eq $cfg.Description } |
              Select-Object -First 1
        if ($ni) { return [pscustomobject]@{ IfIndex = $ni.InterfaceIndex; Gw = $gw; Src = 'dhcp' } }
    }

    $st = Load-State
    if ($st -and $st.physIf -and $st.physGw) {
        return [pscustomobject]@{ IfIndex = [int]$st.physIf; Gw = $st.physGw; Src = 'state' }
    }
    return $null
}

function Sync-CampusHosts {
    # TUN 打开后 Windows 会用 Clash 的 fake-ip DNS，解析不了校内域名；
    # 这里保证 hosts 里的校园域名块存在（本机 hosts 被别的程序清空过两次，所以由守护进程兜底）。
    $hf = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $begin = '# >>> tongji-vpn campus hosts (auto) >>>'
    $end   = '# <<< tongji-vpn campus hosts (auto) <<<'
    $cur = Get-Content $hf -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($cur -and ($cur -contains $begin)) { return }

    $entries = @()
    foreach ($d in $Domains) {
        $ips = @()
        foreach ($s in $CampusDns) {
            $ips = @(Resolve-DnsName $d -Server $s -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                     Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress)
            if ($ips.Count -gt 0) { break }
        }
        if ($ips.Count -eq 0) { continue }
        $entries += ("{0} {1}" -f $ips[0], $d)
    }
    if ($entries.Count -eq 0) { return }

    $kept = @(); $in = $false
    foreach ($l in @($cur)) {
        if ($l.Trim() -eq $begin) { $in = $true; continue }
        if ($l.Trim() -eq $end)   { $in = $false; continue }
        if (-not $in) { $kept += $l }
    }
    $out = @($kept) + @('', $begin) + $entries + @($end)
    try {
        [System.IO.File]::WriteAllLines($hf, [string[]]$out, (New-Object System.Text.UTF8Encoding($false)))
        ipconfig /flushdns | Out-Null
        Write-WLog "[hosts] 已写入/修复 $($entries.Count) 条校园域名"
    } catch {
        Write-WLog "[hosts] 写入失败: $($_.Exception.Message)"
    }
}

function Test-CampusRouted([int]$vpnIndex) {
    foreach ($p in $CampusPrefixes) {
        $r = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix $p -ErrorAction SilentlyContinue |
             Where-Object InterfaceIndex -eq $vpnIndex
        if (-not $r) { return $false }
    }
    return $true
}

function Add-RouteIfMissing([string]$prefix, [int]$ifIndex, [string]$nextHop, [int]$metric) {
    $ex = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix $prefix -ErrorAction SilentlyContinue |
          Where-Object { $_.InterfaceIndex -eq $ifIndex -and $_.NextHop -eq $nextHop }
    if (-not $ex) {
        New-NetRoute -DestinationPrefix $prefix -InterfaceIndex $ifIndex -NextHop $nextHop `
                     -RouteMetric $metric -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
        Write-WLog "[fix] + $prefix -> $nextHop@$ifIndex"
    }
}

function Repair {
    Sync-CampusHosts
    $vpn = Get-VpnIf
    $phys = Get-PhysGateway

    # ---- 未连 VPN：只确保物理默认路由存在（MotionPro 异常退出时可能没恢复） ----
    if (-not $vpn) {
        if (-not (Get-PhysDefault) -and $phys) {
            Add-RouteIfMissing '0.0.0.0/0' $phys.IfIndex $phys.Gw 10
            Write-WLog "[fix] VPN 未连接，已恢复物理默认路由 $($phys.Gw)@$($phys.IfIndex)"
        }
        return
    }

    $vpnDefault = Get-VpnDefault $vpn
    $campusOk = Test-CampusRouted $vpn.Index
    $physDefault = Get-PhysDefault

    if ($campusOk -and -not $vpnDefault -and $physDefault) { return }   # 已就绪

    if (-not $phys) { Write-WLog "[warn] 找不到物理网关，跳过"; return }

    $vpnGw = if ($vpnDefault) { $vpnDefault.NextHop } else { (Load-State).vpnGw }
    if (-not $vpnGw) { Write-WLog "[warn] 取不到 VPN 网关，跳过"; return }

    Write-WLog "[fix] 触发：vpn默认路由=$([bool]$vpnDefault) 校园路由=$campusOk 物理默认=$([bool]$physDefault) 物理网关=$($phys.Gw)@$($phys.IfIndex)($($phys.Src))"
    try {
        # 1) 恢复物理默认路由（关键：否则删掉 VPN 默认后就没网了）
        Add-RouteIfMissing '0.0.0.0/0' $phys.IfIndex $phys.Gw 10

        # 2) 校园网段 + 校内 DNS 走 VPN
        foreach ($p in $CampusPrefixes) { Add-RouteIfMissing $p $vpn.Index $vpnGw 1 }
        foreach ($d in $CampusDns)      { Add-RouteIfMissing "$d/32" $vpn.Index $vpnGw 1 }

        # 3) 钉住隧道端点（避免 202.120/16 把隧道自身导进去）
        foreach ($h in (Resolve-DnsName $VpnHost -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                        Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress)) {
            Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "$h/32" -ErrorAction SilentlyContinue |
                Where-Object { $_.NextHop -ne $phys.Gw } |
                Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            Add-RouteIfMissing "$h/32" $phys.IfIndex $phys.Gw 1
        }

        # 4) 删掉 VPN 默认路由（不再抢 TUN / Clash 的流量）
        if ($vpnDefault) {
            Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Where-Object InterfaceIndex -eq $vpn.Index |
                Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            Write-WLog "[fix] - VPN 默认路由"
        }

        # 5) 清掉 VPN 上多余的本地网段路由（保留校园网段）
        Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {
                $_.InterfaceIndex -eq $vpn.Index -and
                $_.DestinationPrefix -match '^(192\.168\.|10\.245\.|172\.(1[6-9]|2[0-9]|3[01])\.)' -and
                $CampusPrefixes -notcontains $_.DestinationPrefix
            } | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue

        # 6) 关掉 MotionPro 路由监控（下次连接前生效）
        foreach ($k in @('HKLM:\SOFTWARE\VPN\VPN2', 'HKLM:\SOFTWARE\WOW6432Node\VPN\VPN2')) {
            if (Test-Path $k) { Set-ItemProperty $k -Name SSTPRouteMonitorOff -Value 1 -Type DWord -ErrorAction SilentlyContinue }
        }

        Save-State @{ vpnIf = $vpn.Index; vpnGw = $vpnGw; physIf = $phys.IfIndex; physGw = $phys.Gw }
        Write-WLog "[fix] 完成：校园网段走 VPN，其余走物理网络/TUN"
    } catch {
        Write-WLog "[error] 修复失败: $($_.Exception.Message)"
    }
}

Write-WLog "=== watch-split 启动（间隔 ${IntervalSec}s，日志 $LogPath）==="
do {
    Repair
    if (-not $Once) { Start-Sleep -Seconds $IntervalSec }
} while (-not $Once)
Write-WLog "=== watch-split 结束 ==="
