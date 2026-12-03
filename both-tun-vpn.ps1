# 让 Clash TUN 与 MotionPro 校园 VPN 同时生效。
#
#   .\both-tun-vpn.ps1              # 一键：VPN → 校园 hosts → 分流 → 开 TUN → 双向校验
#   .\both-tun-vpn.ps1 -CheckOnly   # 只读检查
#   .\both-tun-vpn.ps1 -Disable     # 关闭 TUN
#
# 原理：
#   1) MotionPro 分流后，校园网段（10/8、172.16/12、192.168/16、202.120/16）
#      有比 TUN 默认路由更精确的路由，校园流量不会进 TUN；
#   2) 真正的坑是 DNS：TUN 成为默认路由后 Windows 会改用 Clash 的 fake-ip DNS，
#      而 Clash 用的是公共 DoH，解析不了只在校内 DNS 里有的 *.tongji.edu.cn。
#      所以先把这些域名写进 hosts（真实内网 IP），彻底绕开 DNS 依赖；
#   3) 开 TUN 后立刻回验校园站点，失败就自动关 TUN 回滚。
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$Disable,
    [switch]$NoHosts,
    [string[]]$Domains = @(
        'agi.tongji.edu.cn',
        'hpc.tongji.edu.cn',
        'www.tongji.edu.cn',
        'study.tongji.edu.cn',
        'my.tongji.edu.cn'
    ),
    [int]$VpnTimeoutSec = 180
)

$ErrorActionPreference = 'SilentlyContinue'
$Root = $PSScriptRoot
$VpnScript   = Join-Path $Root 'vpn.ps1'
$SplitScript = Join-Path $Root 'split-vpn.ps1'
$Config      = Join-Path $Root 'motionpro.env'
$VergeDir    = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
$HostsFile   = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$CampusProbe = 'https://hpc.tongji.edu.cn/'
$GlobalProbe = 'https://www.google.com/'
$CampusDns   = @('202.120.190.208', '202.120.190.108')
$BlockBegin  = '# >>> tongji-vpn campus hosts (auto) >>>'
$BlockEnd    = '# <<< tongji-vpn campus hosts (auto) <<<'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------- mihomo 管道 API ----------
function Get-MihomoPipe {
    Get-ChildItem '\\.\pipe\' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'verge-mihomo-*' } |
        Select-Object -First 1 -ExpandProperty Name
}
function Get-MihomoSecret {
    $f = Join-Path $VergeDir 'config.yaml'
    if (Test-Path $f) {
        $m = Select-String -Path $f -Pattern '^\s*secret:\s*(\S+)' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { return $m.Matches[0].Groups[1].Value }
    }
    return 'set-your-secret'
}
function Invoke-Mihomo([string]$Method, [string]$Path, [string]$Body = '') {
    $pipeName = Get-MihomoPipe
    if (-not $pipeName) { throw '找不到 mihomo 命名管道（Clash Verge 没运行？）' }
    $secret = Get-MihomoSecret
    $p = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
    try {
        $p.Connect(3000)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $head = "$Method $Path HTTP/1.1`r`nHost: localhost`r`nAuthorization: Bearer $secret`r`nContent-Type: application/json`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n"
        $hb = [System.Text.Encoding]::UTF8.GetBytes($head)
        $p.Write($hb, 0, $hb.Length); $p.Flush()
        if ($bytes.Length -gt 0) { $p.Write($bytes, 0, $bytes.Length); $p.Flush() }
        $sr = New-Object System.IO.StreamReader($p, [System.Text.Encoding]::UTF8)
        return $sr.ReadToEnd()
    } finally { $p.Dispose() }
}
function Get-TunEnabled {
    # 以 TUN 网卡是否存在为准（比 API 更可靠）
    return [bool](Get-NetAdapter -ErrorAction SilentlyContinue |
                  Where-Object { $_.InterfaceDescription -match 'Meta|Clash|TUN' })
}

function Set-TunPersistent([bool]$Enable) {
    # 通过 Clash Verge 自身设置开关 TUN，再重启它让内核按正常路径生效。
    # （直接 PATCH mihomo 的 /configs 会让 Verge 与内核状态不一致，实测会导致内核退出）
    $vy = Join-Path $VergeDir 'verge.yaml'
    if (-not (Test-Path $vy)) { throw "找不到 verge.yaml: $vy" }
    $want = if ($Enable) { 'true' } else { 'false' }
    $text = [System.IO.File]::ReadAllText($vy, [System.Text.Encoding]::UTF8)
    $text = $text -replace '(?m)^enable_tun_mode:\s*(true|false)\s*$', "enable_tun_mode: $want"
    [System.IO.File]::WriteAllText($vy, $text, (New-Object System.Text.UTF8Encoding($false)))

    if ((Get-TunEnabled) -eq $Enable) { return $true }

    # 重启 Clash Verge（保留 clash-verge-service）
    # 注意：必须等旧进程彻底退出再启动，否则新实例会因单例检测直接退出（实测踩过）
    Get-Process clash-verge, verge-mihomo -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Kill() } catch {} }
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-Process clash-verge, verge-mihomo -ErrorAction SilentlyContinue)) { break }
    }
    Start-Sleep -Seconds 1
    $exe = 'C:\Program Files\Clash Verge\clash-verge.exe'
    if (-not (Test-Path $exe)) { throw "找不到 Clash Verge: $exe" }
    Start-Process -FilePath $exe
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 2
        if ((Get-TunEnabled) -eq $Enable) { return $true }
    }
    return $false
}

# ---------- 状态 ----------
function Get-VpnState {
    $ifaces = Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $_.InterfaceAlias -like '*Array Networks*' }
    foreach ($i in $ifaces) {
        $ip = (Get-NetIPAddress -InterfaceIndex $i.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
               Select-Object -First 1).IPAddress
        if ($ip -and $ip -notlike '169.254.*') {
            $def = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                   Where-Object InterfaceIndex -eq $i.InterfaceIndex
            $campus = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '10.0.0.0/8' -ErrorAction SilentlyContinue |
                      Where-Object InterfaceIndex -eq $i.InterfaceIndex
            return [pscustomobject]@{ Connected = $true; Ip = $ip; Index = $i.InterfaceIndex
                                      HasDefault = [bool]$def; HasCampus = [bool]$campus }
        }
    }
    return [pscustomobject]@{ Connected = $false; Ip = $null; Index = $null; HasDefault = $false; HasCampus = $false }
}

function Test-Url([string]$Url, [int]$Timeout = 10) {
    return [string](& curl.exe -4 -sk -o NUL -w '%{http_code}' --max-time $Timeout $Url 2>$null)
}

function Show-State {
    $v = Get-VpnState
    $tun = Get-TunEnabled
    "[state] VPN      : $(if ($v.Connected) { "已连接 $($v.Ip)" } else { '未连接' })"
    "[state] 校园路由 : $(if ($v.HasCampus) { '已分流' } else { '未分流' })"
    "[state] VPN 默认 : $(if ($v.HasDefault) { '是（全局模式）' } else { '否（物理默认）' })"
    "[state] TUN      : $(if ($tun -eq $true) { '开启' } elseif ($tun -eq $false) { '关闭' } else { '读取失败' })"
    "[state] hosts    : $(if ((Get-Content $HostsFile -ErrorAction SilentlyContinue) -contains $BlockBegin) { '已写入校园域名' } else { '未写入' })"
    "[state] 校园站点 : $(Test-Url $CampusProbe)"
    "[state] 公网站点 : $(Test-Url $GlobalProbe)"
}

# ---------- 校园域名写 hosts ----------
function Sync-CampusHosts {
    $entries = @()
    foreach ($d in $Domains) {
        $ips = $null
        foreach ($dns in $CampusDns) {
            $ips = Resolve-DnsName $d -Server $dns -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                   Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress
            if ($ips) { break }
        }
        $ips = @($ips)
        if ($ips.Count -eq 0) { Write-Host "[hosts] 跳过（校内 DNS 无记录）: $d"; continue }
        $entries += ("{0} {1}" -f $ips[0], $d)
        Write-Host "[hosts] $d -> $($ips[0])"
    }
    if ($entries.Count -eq 0) { return $false }

    $lines = @()
    if (Test-Path $HostsFile) {
        $lines = Get-Content $HostsFile -Encoding UTF8
        $inBlock = $false; $kept = @()
        foreach ($l in $lines) {
            if ($l.Trim() -eq $BlockBegin) { $inBlock = $true; continue }
            if ($l.Trim() -eq $BlockEnd)   { $inBlock = $false; continue }
            if (-not $inBlock) { $kept += $l }
        }
        $lines = $kept
    }
    $out = @($lines) + @('', $BlockBegin) + $entries + @($BlockEnd)
    Set-Content -Path $HostsFile -Value $out -Encoding UTF8
    ipconfig /flushdns | Out-Null
    return $true
}

# ---------- 主流程 ----------
if ($CheckOnly) { Show-State; exit 0 }

if ($Disable) {
    if (Set-TunPersistent $false) { "[both] 已关闭 TUN" } else { "[both] 关闭 TUN 失败" }
    Show-State
    exit 0
}

# 需要管理员：自提权一次
if (-not (Test-Admin)) {
    # 用 -Command 方式提权：-File 方式在某些上下文里会静默失败（实测）
    $extra = ''
    if ($NoHosts) { $extra += ' -NoHosts' }
    if ($PSBoundParameters.ContainsKey('Domains')) { $extra += " -Domains " + (($Domains | ForEach-Object { "'$_'" }) -join ",") }
    $inner = "& '" + $PSCommandPath + "'" + $extra + " *> '" + (Join-Path $env:TEMP 'both-tun-vpn-elevated.log') + "'"
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $inner) | Out-Null
    "[both] 已请求管理员权限（UAC），请在弹窗点『是』"
    "[both] 提权进程日志: $(Join-Path $env:TEMP 'both-tun-vpn-elevated.log')"
    exit 0
}

# 1) VPN
$v = Get-VpnState
if (-not $v.Connected) {
    "[both] VPN 未连接，先连接…"
    & powershell -NoProfile -ExecutionPolicy Bypass -File $VpnScript up -Config $Config
    $v = Get-VpnState
    if (-not $v.Connected) { "[both] VPN 连接失败，中止" | Write-Error; exit 2 }
}
"[both] VPN 已连接: $($v.Ip)"

# 2) 校园域名 hosts（解决 TUN 下 DNS 解析不到校内域名）
if (-not $NoHosts) {
    if (Sync-CampusHosts) { "[both] 校园域名已写入 hosts" }
    else { "[both] 警告：hosts 未写入，TUN 下校内域名可能解析失败" }
}

# 3) 分流
$v = Get-VpnState
if (-not ($v.HasCampus -and -not $v.HasDefault)) {
    "[both] 把 MotionPro 切到分流模式…"
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $SplitScript, 'on', '-PreferIPv4')
    if (Test-Path $Config) { $a += @('-Config', $Config) }
    & powershell.exe @a | Out-Null
    Start-Sleep -Seconds 3
    $v = Get-VpnState
    if (-not $v.HasCampus) { "[both] 分流失败，中止" | Write-Error; exit 3 }
}
"[both] 分流就绪"

# 4) 开 TUN 前确认校园通
$campusCode = Test-Url $CampusProbe
if ($campusCode -eq '000' -or $campusCode -eq '') {
    "[both] 校园站点当前不可达（$campusCode），不打开 TUN" | Write-Error
    exit 4
}
"[both] 开 TUN 前校园正常: $campusCode"

# 5) 开 TUN
if ((Get-TunEnabled) -ne $true) {
    "[both] 开启 Clash TUN …"
    try {
        if (-not (Set-TunPersistent $true)) { "[both] TUN 开启失败" | Write-Error; exit 5 }
    } catch {
        "[both] 无法连接 mihomo（$($_.Exception.Message)），请先在 Clash Verge 里启动内核" | Write-Error
        exit 5
    }
    Start-Sleep -Seconds 6
}

# 6) 回验
$campusCode = Test-Url $CampusProbe
$globalCode = Test-Url $GlobalProbe
if ($campusCode -eq '000' -or $campusCode -eq '') {
    "[both] 开 TUN 后校园不可达（$campusCode），回滚 TUN" | Write-Error
    Set-TunPersistent $false | Out-Null
    Show-State
    exit 6
}
"[both] 完成：校园 $campusCode / 公网 $globalCode"
Show-State
exit 0
