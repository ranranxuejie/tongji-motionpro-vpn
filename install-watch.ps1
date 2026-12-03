# 安装/卸载「MotionPro 连上就自动分流」守护任务（以 SYSTEM 常驻，无 UAC）。
#
#   .\install-watch.ps1            # 安装并立即启动
#   .\install-watch.ps1 -Uninstall # 卸载
#   .\install-watch.ps1 -Status    # 查看状态
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [switch]$Status,
    [string]$TaskName = 'TongjiVpnSplitWatch'
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Watcher = Join-Path $Root 'watch-split.ps1'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
    $extra = ''
    if ($Uninstall) { $extra = ' -Uninstall' }
    if ($Status)    { $extra = ' -Status' }
    $inner = "& '" + $PSCommandPath + "'" + $extra + " *> '" + (Join-Path $env:TEMP 'install-watch.log') + "'"
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-Command',$inner) | Out-Null
    "已请求管理员权限，日志: $(Join-Path $env:TEMP 'install-watch.log')"
    exit 0
}

if ($Status) {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { "未安装" ; exit 1 }
    $i = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    "任务: $($t.TaskName)  状态=$($t.State)  上次运行=$($i.LastRunTime)  结果=$($i.LastTaskResult)"
    Get-Process powershell -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $true } | Out-Null
    "常驻进程: " + ((Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match 'watch-split' }).Count)
    exit 0
}

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'watch-split' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    "已卸载守护任务"
    exit 0
}

if (-not (Test-Path $Watcher)) { throw "找不到 $Watcher" }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Watcher`""

$triggers = @(
    (New-ScheduledTaskTrigger -AtStartup),
    (New-ScheduledTaskTrigger -AtLogOn)
)

$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers `
    -Principal $principal -Settings $settings -Force | Out-Null

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 3
$i = Get-ScheduledTaskInfo -TaskName $TaskName
"已安装并启动: $TaskName"
"状态=$((Get-ScheduledTask -TaskName $TaskName).State) 上次结果=$($i.LastTaskResult)"
"日志: $(Join-Path $env:ProgramData 'tongji-motionpro-vpn\watch.log')"
