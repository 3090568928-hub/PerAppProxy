# Elevated uninstall for PerAppProxy v2.4.0 + TUN helper + ProxyBridge integration.
$ErrorActionPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$state = Join-Path $root 'state'
$resultPath = Join-Path $state 'uninstall-result.txt'

function Write-Result {
    param([bool]$Ok, [string]$Message)
    $text = $(if ($Ok) { 'OK' } else { 'FAIL' }) + "`n" + $Message + "`n" + (Get-Date).ToString('o')
    try { [IO.File]::WriteAllText($resultPath, $text, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Result $false '需要管理员权限'
    exit 2
}

try {
    Write-Host '[1/6] 正在停止提权 TUN 核心并恢复 ProxyBridgeSvc...' -ForegroundColor Cyan
    $pfTun = Join-Path $env:ProgramFiles 'PerAppProxy'
    $pdTun = Join-Path $env:ProgramData 'PerAppProxy'
    $tunLibPath = Join-Path $pfTun 'tun-lib.ps1'
    if (-not (Test-Path -LiteralPath $tunLibPath)) {
        $tunLibPath = Join-Path $root 'app\tun\tun-lib.ps1'
    }
    if (Test-Path -LiteralPath $tunLibPath) {
        . $tunLibPath
        [void](Stop-TunCore -TunHome $pdTun -SingBoxExe (Join-Path $pfTun 'sing-box.exe'))
        [void](Restore-ProxyBridge)
    } else {
        Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($pfTun, [StringComparison]::OrdinalIgnoreCase) } |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
        Set-Service -Name 'ProxyBridgeSvc' -StartupType Automatic -ErrorAction SilentlyContinue
        Start-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
    }

    Write-Host '[2/6] 正在移除计划任务 \PerAppProxy-Tun、\PerAppProxy-Controller、\PerAppProxy-Restarter 与 \PerAppProxy-NetFailover...' -ForegroundColor Cyan
    Unregister-ScheduledTask -TaskName 'PerAppProxy-Tun' -Confirm:$false -ErrorAction SilentlyContinue
    & schtasks.exe /Delete /F /TN '\PerAppProxy-Tun' 2>$null | Out-Null
    & schtasks.exe /Delete /F /TN 'PerAppProxy-Controller' 2>$null | Out-Null
    & schtasks.exe /Delete /F /TN 'PerAppProxy-Restarter' 2>$null | Out-Null
    & schtasks.exe /Delete /F /TN 'PerAppProxy-NetFailover' 2>$null | Out-Null

    Write-Host '[3/6] 正在停止守护控制器、本地代理内核与控制面板...' -ForegroundColor Cyan
    $quitFlag = Join-Path $state 'quit.flag'
    if (-not (Test-Path -LiteralPath $state)) { [void](New-Item -ItemType Directory -Path $state -Force) }
    [IO.File]::WriteAllText($quitFlag, '1', (New-Object System.Text.UTF8Encoding($false)))
    Start-Sleep -Seconds 2
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains((Join-Path $root 'app\controller.ps1')) } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    $singBox = Join-Path $root 'app\sing-box.exe'
    Get-CimInstance Win32_Process -Filter "Name='sing-box.exe'" |
        Where-Object { $_.ExecutablePath -ieq $singBox } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    $uiScript = Join-Path $root 'app\ui_server.py'
    Get-CimInstance Win32_Process -Filter "Name='pythonw.exe' OR Name='python.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($uiScript) } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }

    Write-Host '[4/6] 正在清理提权助手部署目录与保护数据...' -ForegroundColor Cyan
    if (Test-Path -LiteralPath $pfTun) {
        Remove-Item -LiteralPath $pfTun -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $pdTun) {
        Remove-Item -LiteralPath $pdTun -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host '[5/6] 正在卸载 ProxyBridge（移除服务与 WinDivert 驱动）...' -ForegroundColor Cyan
    Get-Process -Name @('ProxyBridge_CLI', 'ProxyBridge') -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    Start-Sleep -Milliseconds 800
    $uninst = Join-Path $env:ProgramFiles 'ProxyBridge\uninst.exe'
    if (Test-Path -LiteralPath $uninst) {
        $p = Start-Process -FilePath $uninst -ArgumentList '/S' -PassThru -Wait
        Start-Sleep -Seconds 2
    }

    Write-Host '[6/6] 正在移除开机自启与桌面快捷方式...' -ForegroundColor Cyan
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Remove-ItemProperty -Path $runKey -Name 'PerAppCore' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $runKey -Name 'ProxyBridge' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $runKey -Name 'PerAppProxy' -ErrorAction SilentlyContinue
    $desktop = [Environment]::GetFolderPath('Desktop')
    foreach ($lnk in @('PerAppProxy 控制台.lnk', 'ProxyBridge 分应用规则.lnk', '分应用代理.lnk', 'V2 节点.lnk')) {
        Remove-Item -LiteralPath (Join-Path $desktop $lnk) -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath (Join-Path $state 'controller.pid'), (Join-Path $state 'core.pid'), $quitFlag -Force -ErrorAction SilentlyContinue

    Write-Result $true '已停止本地代理与提权助手、移除计划任务与保护目录并卸载 ProxyBridge（服务/驱动、开机自启与快捷方式已清理）；本目录文件保留，可直接删除整个文件夹。'
    Write-Host '卸载完成！如需彻底清理，直接删除当前 PerAppProxy 文件夹即可。' -ForegroundColor Green
    exit 0
} catch {
    Write-Result $false $_.Exception.Message
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}