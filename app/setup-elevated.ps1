# Elevated setup for PerAppProxy v2.3.0:
# - Installs/verifies ProxyBridge 4.4.0 (without disrupting running controller or PerAppTun)
# - Deploys fixed elevated helper & sing-box binary to %ProgramFiles%\PerAppProxy
# - Creates admin-protected %ProgramData%\PerAppProxy with strict ACLs and install.json
# - v2.3: hardens + verifies ACL for %ProgramData%\PerAppProxy\, install.json, run\ and
#   all helper data dirs (SYSTEM/Administrators FullControl, Users read-only) with readback;
#   this protects run\tun-result.json (the elevated helper's only output file).
# - Registers on-demand task \PerAppProxy-Tun (RunLevel Highest, zero UAC at runtime)
param(
    [string]$Installer = '',
    [string]$UserName = ''
)

$ErrorActionPreference = 'Stop'
$script:AppRoot = Split-Path -Parent $PSScriptRoot
$script:StateDir = Join-Path $script:AppRoot 'state'
if (-not (Test-Path -LiteralPath $script:StateDir)) { [void](New-Item -ItemType Directory -Path $script:StateDir -Force) }
$resultPath = Join-Path $script:StateDir 'setup-elevated-result.txt'

function Write-Result {
    param([bool]$Ok, [string]$Message)
    $text = $(if ($Ok) { 'OK' } else { 'FAIL' }) + "`n" + $Message + "`n" + (Get-Date).ToString('o')
    try { [IO.File]::WriteAllText($resultPath, $text, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

function Resolve-Installer {
    param([string]$Explicit)
    if ($Explicit) { return $Explicit }
    $candidates = @(
        (Join-Path $script:AppRoot 'installers\ProxyBridge-Setup-4.4.0.exe'),
        (Join-Path $script:AppRoot 'installer\ProxyBridge-Setup-4.4.0.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return $candidates[0]
}

function Test-TunAdapterActive {
    try {
        foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.Name -eq 'PerAppTun' -and $nic.OperationalStatus -eq [Net.NetworkInformation.OperationalStatus]::Up) {
                return $true
            }
        }
    } catch { }
    return $false
}

function Set-AdminProtectedAcl {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Directory
    )
    # SYSTEM + Administrators FullControl; Builtin Users read-only (RX for dirs, R for files).
    if ($Directory) {
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    } else {
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' '*S-1-5-32-545:R' | Out-Null
    }
    if ($LASTEXITCODE -ne 0) { throw "icacls 设置 $Path 权限失败 (exit=$LASTEXITCODE)" }
}

function Test-AdminProtectedAcl {
    param([Parameter(Mandatory)][string]$Path)
    $acl = Get-Acl -LiteralPath $Path
    $hasSystem = $false
    $hasAdmins = $false
    $badWriters = New-Object 'System.Collections.Generic.List[string]'
    foreach ($r in @($acl.Access)) {
        $sid = ''
        try { $sid = $r.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { }
        $rights = [string]$r.FileSystemRights
        $isFull = ($rights -match 'FullControl')
        $isWrite = ($rights -match 'Write|Modify|FullControl|AppendData|Delete|TakeOwnership|ChangePermissions')
        if ($r.AccessControlType -ne 'Allow') { continue }
        if ($sid -eq 'S-1-5-18' -and $isFull) { $hasSystem = $true }
        if ($sid -eq 'S-1-5-32-544' -and $isFull) { $hasAdmins = $true }
        if (($sid -ne 'S-1-5-18') -and ($sid -ne 'S-1-5-32-544') -and $isWrite) {
            $badWriters.Add($sid + ':' + $rights)
        }
    }
    if (-not $hasSystem) { throw "ACL 校验失败：$Path 缺少 SYSTEM 完全控制" }
    if (-not $hasAdmins) { throw "ACL 校验失败：$Path 缺少 Administrators 完全控制" }
    if ($badWriters.Count -gt 0) {
        throw ("ACL 校验失败：$Path 存在非管理员写权限: " + ($badWriters -join ', '))
    }
}

try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Result $false '需要管理员权限'
        exit 2
    }

    $pbDir = Join-Path $env:ProgramFiles 'ProxyBridge'
    $pbExe = Join-Path $pbDir 'ProxyBridge.exe'

    # 1. Install ProxyBridge 4.4.0 silently only when missing or version mismatch.
    $needInstall = $true
    if (Test-Path -LiteralPath $pbExe) {
        try {
            $ver = (Get-Item -LiteralPath $pbExe).VersionInfo.ProductVersion
            if ($ver -like '4.4.0*') { $needInstall = $false }
        } catch { }
    }
    if ($needInstall) {
        Write-Host '[1/5] 正在静默安装 ProxyBridge 4.4.0（WinDivert 驱动与系统服务）...' -ForegroundColor Cyan
        $installerPath = Resolve-Installer -Explicit $Installer
        if (-not (Test-Path -LiteralPath $installerPath)) { throw "找不到安装包: $installerPath" }
        $p = Start-Process -FilePath $installerPath -ArgumentList '/S' -PassThru -Wait
        if ($p.ExitCode -ne 0) { throw ("ProxyBridge 安装程序返回错误代码 " + $p.ExitCode) }
    } else {
        Write-Host '[1/5] 已检测到 ProxyBridge 4.4.0，跳过重复安装。' -ForegroundColor Green
    }

    # 2. Verify ProxyBridge service and files (do not start svc if PerAppTun is currently active).
    Write-Host '[2/5] 正在验证 ProxyBridgeSvc 服务与驱动文件...' -ForegroundColor Cyan
    Start-Sleep -Milliseconds 500
    $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
    if (-not $svc) { throw 'ProxyBridgeSvc 服务未创建' }
    if (-not (Test-TunAdapterActive)) {
        if ($svc.Status -ne 'Running') {
            try { Start-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue } catch { }
            Start-Sleep -Milliseconds 500
            $svc = Get-Service -Name 'ProxyBridgeSvc'
        }
        if ($svc.Status -ne 'Running') { throw ('ProxyBridgeSvc 未运行: ' + $svc.Status) }
    }
    foreach ($f in @('ProxyBridge.exe', 'ProxyBridge_CLI.exe', 'ProxyBridgeCore.dll', 'ProxyBridgeSvc.exe', 'WinDivert.dll', 'WinDivert64.sys')) {
        if (-not (Test-Path -LiteralPath (Join-Path $pbDir $f))) { throw "缺少文件 $f" }
    }

    # 3. Deploy fixed elevated TUN/pure helper to %ProgramFiles%\PerAppProxy.
    Write-Host '[3/5] 正在部署四模式提权助手到 Program Files\PerAppProxy...' -ForegroundColor Cyan
    $pf = Join-Path $env:ProgramFiles 'PerAppProxy'
    $pd = Join-Path $env:ProgramData 'PerAppProxy'
    $pdRules = Join-Path $pd 'rules'
    $pdRun = Join-Path $pd 'run'
    $pdLogs = Join-Path $pd 'logs'
    foreach ($d in @($pf, $pd, $pdRules, $pdRun, $pdLogs)) {
        if (-not (Test-Path -LiteralPath $d)) {
            [void](New-Item -ItemType Directory -Path $d -Force)
        }
    }

    $appDir = Join-Path $script:AppRoot 'app'
    $tunSrcDir = Join-Path $appDir 'tun'
    $payload = @(
        @{ Src = (Join-Path $appDir 'sing-box.exe'); Dst = (Join-Path $pf 'sing-box.exe') },
        @{ Src = (Join-Path $appDir 'wintun.dll'); Dst = (Join-Path $pf 'wintun.dll') },
        @{ Src = (Join-Path $tunSrcDir 'tun-helper.ps1'); Dst = (Join-Path $pf 'tun-helper.ps1') },
        @{ Src = (Join-Path $tunSrcDir 'tun-lib.ps1'); Dst = (Join-Path $pf 'tun-lib.ps1') },
        @{ Src = (Join-Path $tunSrcDir 'run-tun-helper.vbs'); Dst = (Join-Path $pf 'run-tun-helper.vbs') }
    )
    foreach ($item in $payload) {
        if (-not (Test-Path -LiteralPath $item.Src)) {
            throw "缺少部署文件: $($item.Src)"
        }
        Copy-Item -LiteralPath $item.Src -Destination $item.Dst -Force
    }

    # 4. Copy .srs rule sets into ProgramData and tighten ACLs (SYSTEM/Admins F, Users RX).
    Write-Host '[4/5] 正在同步分流规则集并固化 ProgramData NTFS 安全权限...' -ForegroundColor Cyan
    $srcRules = Join-Path $script:AppRoot 'config\rules'
    if (Test-Path -LiteralPath $srcRules) {
        Get-ChildItem -LiteralPath $srcRules -Filter '*.srs' -File -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $pdRules $_.Name) -Force
        }
    }
    # v2.3 ACL hardening: only SYSTEM/Administrators writable, Users read-only.
    Set-AdminProtectedAcl -Path $pd -Directory
    Set-AdminProtectedAcl -Path $pdRules -Directory
    Set-AdminProtectedAcl -Path $pdRun -Directory
    Set-AdminProtectedAcl -Path $pdLogs -Directory

    # Write admin-owned install.json (helper reads AppRoot ONLY from here).
    $targetUser = if ($UserName) { $UserName } else { $id.Name }
    $sbHash = (Get-FileHash -LiteralPath (Join-Path $pf 'sing-box.exe') -Algorithm SHA256).Hash
    $installObj = [ordered]@{
        app_root       = $script:AppRoot
        user           = $targetUser
        singbox_sha256 = $sbHash
        installed      = (Get-Date).ToString('o')
    }
    $installTmp = Join-Path $pd 'install.json.tmp'
    $installPath = Join-Path $pd 'install.json'
    [IO.File]::WriteAllText($installTmp, ($installObj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $installTmp -Destination $installPath -Force
    Set-AdminProtectedAcl -Path $installPath
    # Also harden any pre-existing files in run\ (old tun-result.json / tun-core.pid).
    Get-ChildItem -LiteralPath $pdRun -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
        Set-AdminProtectedAcl -Path $_.FullName
    }
    # Readback verification: fail setup if any non-admin write ACE remains.
    Test-AdminProtectedAcl -Path $pd
    Test-AdminProtectedAcl -Path $pdRules
    Test-AdminProtectedAcl -Path $pdRun
    Test-AdminProtectedAcl -Path $pdLogs
    Test-AdminProtectedAcl -Path $installPath

    # 5. Register on-demand highest-privilege task \PerAppProxy-Tun (no trigger, no args).
    Write-Host '[5/5] 正在注册按需提权任务 \PerAppProxy-Tun（运行时零 UAC 弹窗）...' -ForegroundColor Cyan
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $vbsArg = '//nologo "' + (Join-Path $pf 'run-tun-helper.vbs') + '"'
    $act = New-ScheduledTaskAction -Execute $wscript -Argument $vbsArg
    $pri = New-ScheduledTaskPrincipal -UserId $targetUser -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    Register-ScheduledTask -TaskName 'PerAppProxy-Tun' -TaskPath '\' -Action $act -Principal $pri -Settings $set -Force | Out-Null

    # If user configured a custom v2rayN directory, keep its TUN disabled to avoid conflict.
    $routingPath = Join-Path $script:AppRoot 'config\routing.json'
    if (Test-Path -LiteralPath $routingPath) {
        try {
            $rt = Get-Content -LiteralPath $routingPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($rt -and $rt.v2rayN_dir) {
                $v2cfg = Join-Path ([string]$rt.v2rayN_dir) 'guiConfigs\guiNConfig.json'
                if (Test-Path -LiteralPath $v2cfg) {
                    $cfg = Get-Content -LiteralPath $v2cfg -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($cfg.TunModeItem -and $cfg.TunModeItem.EnableTun) {
                        $cfg.TunModeItem.EnableTun = $false
                        $json = $cfg | ConvertTo-Json -Depth 20
                        [IO.File]::WriteAllText($v2cfg, $json, (New-Object System.Text.UTF8Encoding($false)))
                    }
                }
            }
        } catch { }
    }

    Write-Result $true 'ProxyBridge 4.4.0 已就绪，PerAppProxy-Tun 提权助手与安全权限已部署'
    Write-Host '提权组件部署完成！' -ForegroundColor Green
    exit 0
} catch {
    Write-Result $false $_.Exception.Message
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}