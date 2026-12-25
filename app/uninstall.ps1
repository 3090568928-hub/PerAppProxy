# Elevated uninstall for PerAppProxy + ProxyBridge.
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
    Write-Host '需要管理员权限，请通过「2-完全卸载.bat」运行。' -ForegroundColor Red
    exit 2
}

try {
    Write-Host '[1/4] 正在停止本地代理内核与守护控制器...' -ForegroundColor Cyan
    $quitFlag = Join-Path $state 'quit.flag'
    if (Test-Path -LiteralPath $state) {
        [IO.File]::WriteAllText($quitFlag, '1', (New-Object System.Text.UTF8Encoding($false)))
    }
    Start-Sleep -Seconds 2
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains('controller.ps1') } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    $singBox = Join-Path $root 'app\sing-box.exe'
    Get-CimInstance Win32_Process -Filter "Name='sing-box.exe'" |
        Where-Object { $_.ExecutablePath -ieq $singBox } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }

    Write-Host '[2/4] 正在移除计划任务与开机自启...' -ForegroundColor Cyan
    & schtasks.exe /Delete /F /TN 'PerAppProxy-Controller' 2>$null | Out-Null
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Remove-ItemProperty -Path $runKey -Name 'PerAppCore' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $runKey -Name 'ProxyBridge' -ErrorAction SilentlyContinue

    Write-Host '[3/4] 正在卸载 ProxyBridge（移除服务与 WinDivert 驱动）...' -ForegroundColor Cyan
    Get-Process ProxyBridge -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    Start-Sleep -Milliseconds 800
    $uninst = 'C:\Program Files\ProxyBridge\uninst.exe'
    if (Test-Path -LiteralPath $uninst) {
        $p = Start-Process -FilePath $uninst -ArgumentList '/S' -PassThru -Wait
        Start-Sleep -Seconds 2
    }

    Write-Host '[4/4] 正在清理桌面快捷方式...' -ForegroundColor Cyan
    $desktop = [Environment]::GetFolderPath('Desktop')
    Remove-Item -LiteralPath (Join-Path $desktop 'PerAppProxy 控制台.lnk') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $desktop 'ProxyBridge 分应用规则.lnk') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $state 'controller.pid'), (Join-Path $state 'core.pid'), $quitFlag -Force -ErrorAction SilentlyContinue

    Write-Result $true '已停止本地代理并卸载 ProxyBridge（服务/驱动、开机自启与快捷方式已清理）；本目录文件保留，可直接删除整个文件夹。'
    Write-Host '卸载完成！如需彻底清理，直接删除当前 PerAppProxy 文件夹即可。' -ForegroundColor Green
    exit 0
} catch {
    Write-Result $false $_.Exception.Message
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
