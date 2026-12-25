# Elevated setup for PerAppProxy: install ProxyBridge 4.4.0 (WinDivert service).
$ErrorActionPreference = 'Stop'
$script:AppRoot = Split-Path -Parent $PSScriptRoot
$script:StateDir = Join-Path $script:AppRoot 'state'
if (-not (Test-Path -LiteralPath $script:StateDir)) { [void](New-Item -ItemType Directory -Path $script:StateDir -Force) }
$resultPath = Join-Path $script:StateDir 'setup-elevated-result.txt'
$script:Installer = Join-Path $script:AppRoot 'installers\ProxyBridge-Setup-4.4.0.exe'

function Write-Result {
    param([bool]$Ok, [string]$Message)
    $text = $(if ($Ok) { 'OK' } else { 'FAIL' }) + "`n" + $Message + "`n" + (Get-Date).ToString('o')
    try { [IO.File]::WriteAllText($resultPath, $text, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Result $false '需要管理员权限'
        exit 2
    }
    if (-not (Test-Path -LiteralPath $script:Installer)) { throw "找不到安装包: $($script:Installer)" }

    $pbExe = 'C:\Program Files\ProxyBridge\ProxyBridge.exe'
    $needInstall = $true
    if (Test-Path -LiteralPath $pbExe) {
        try {
            $ver = (Get-Item -LiteralPath $pbExe).VersionInfo.ProductVersion
            if ($ver -like '4.4.0*') { $needInstall = $false }
        } catch { }
    }
    if ($needInstall) {
        Write-Host '[1/2] 正在静默安装 ProxyBridge 4.4.0（WinDivert 驱动与系统服务）...' -ForegroundColor Cyan
        $p = Start-Process -FilePath $script:Installer -ArgumentList '/S' -PassThru -Wait
        if ($p.ExitCode -ne 0) { throw ("ProxyBridge 安装程序返回错误代码 " + $p.ExitCode) }
    } else {
        Write-Host '[1/2] 已检测到 ProxyBridge 4.4.0，跳过重复安装。' -ForegroundColor Green
    }

    Write-Host '[2/2] 正在验证 ProxyBridgeSvc 服务与驱动文件...' -ForegroundColor Cyan
    Start-Sleep -Milliseconds 800
    $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
    if (-not $svc) { throw 'ProxyBridgeSvc 服务未创建' }
    if ($svc.Status -ne 'Running') {
        try { Start-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue } catch { }
        Start-Sleep -Milliseconds 600
        $svc = Get-Service -Name 'ProxyBridgeSvc'
    }
    if ($svc.Status -ne 'Running') { throw ('ProxyBridgeSvc 未运行: ' + $svc.Status) }
    foreach ($f in @('ProxyBridge.exe', 'ProxyBridge_CLI.exe', 'ProxyBridgeCore.dll', 'ProxyBridgeSvc.exe', 'WinDivert.dll', 'WinDivert64.sys')) {
        if (-not (Test-Path -LiteralPath (Join-Path 'C:\Program Files\ProxyBridge' $f))) { throw "缺少文件 $f" }
    }

    Write-Result $true 'ProxyBridge 4.4.0 系统服务已就绪'
    exit 0
} catch {
    Write-Result $false $_.Exception.Message
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
