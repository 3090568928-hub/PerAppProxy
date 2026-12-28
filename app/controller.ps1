param(
    [switch]$Show
)

$ErrorActionPreference = 'Stop'
$script:AppRoot = Split-Path -Parent $PSScriptRoot
$script:StateDir = Join-Path $script:AppRoot 'state'
$script:ConfigDir = Join-Path $script:AppRoot 'config'
$script:LogDir = Join-Path $script:AppRoot 'logs'
$script:RoutingPath = Join-Path $script:ConfigDir 'routing.json'
$script:ModesPath = Join-Path $script:ConfigDir 'modes.json'
$script:CoreCfg = Join-Path $script:ConfigDir 'sing-box.json'
$script:NextCfg = Join-Path $script:ConfigDir 'sing-box.next.json'
$script:TunCfg = Join-Path $script:ConfigDir 'sing-box.tun.json'
$script:TunNextCfg = Join-Path $script:ConfigDir 'sing-box.tun.next.json'
$script:CorePidPath = Join-Path $script:StateDir 'core.pid'
$script:ControllerPidPath = Join-Path $script:StateDir 'controller.pid'
$script:StatusPath = Join-Path $script:StateDir 'status.json'
$script:ModeReqPath = Join-Path $script:StateDir 'mode-request.json'
$script:ModeStatePath = Join-Path $script:StateDir 'mode.json'
$script:TunReqPath = Join-Path $script:StateDir 'tun-request.json'
$script:TunHome = Join-Path $env:ProgramData 'PerAppProxy'
# v2.3: elevated helper NEVER writes into the user-writable AppRoot; result lives in
# admin-protected %ProgramData%\PerAppProxy\run\tun-result.json (SYSTEM/Administrators F, Users R).
$script:TunResPath = Join-Path $script:TunHome 'run\tun-result.json'
$script:TunLegacyResPath = Join-Path $script:StateDir 'tun-result.json'
$script:CoreLog = Join-Path $script:LogDir 'core.log'
$script:ControllerLog = Join-Path $script:LogDir 'controller.log'
$script:SingBox = Join-Path $script:AppRoot 'app\sing-box.exe'
$script:GenScript = Join-Path $script:AppRoot 'app\gen_config.py'
$script:SetupProfileScript = Join-Path $script:AppRoot 'app\setup_profile.py'
$script:OpenUiVbs = Join-Path $script:AppRoot 'app\open-ui.vbs'
$script:ProxyBridgeExe = Join-Path $env:ProgramFiles 'ProxyBridge\ProxyBridge.exe'
$script:ProxyBridgeCliExe = Join-Path $env:ProgramFiles 'ProxyBridge\ProxyBridge_CLI.exe'
$script:PbProfilePath = Join-Path $env:APPDATA 'ProxyBridge\profiles\PerApp.pbprofile'
$script:PbProcessNames = @('ProxyBridge_CLI', 'ProxyBridge')
$script:TunPidPath = Join-Path $script:TunHome 'run\tun-core.pid'
$script:TunSingBox = Join-Path $env:ProgramFiles 'PerAppProxy\sing-box.exe'
$script:TunTask = '\PerAppProxy-Tun'

. (Join-Path $PSScriptRoot 'mode-lib.ps1')
$script:Python = Resolve-Python

foreach ($d in @($script:StateDir, $script:ConfigDir, $script:LogDir)) {
    if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
}

# ---------------------------------------------------------------- helpers

function Write-JsonAtomicFile {
    param([string]$Path, $Data, [int]$Depth = 8)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $tmp = $Path + '.tmp'
    $json = $Data | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-Log {
    param([string]$Message)
    try {
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:ControllerLog -Value $line -Encoding UTF8
        if ((Test-Path -LiteralPath $script:ControllerLog) -and ((Get-Item -LiteralPath $script:ControllerLog).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $script:ControllerLog -Tail 800 -Encoding UTF8
            Set-Content -LiteralPath $script:ControllerLog -Value $tail -Encoding UTF8
        }
    } catch { }
}

function Trim-CoreLog {
    try {
        if ((Test-Path -LiteralPath $script:CoreLog) -and ((Get-Item -LiteralPath $script:CoreLog).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $script:CoreLog -Tail 800 -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($tail) { Set-Content -LiteralPath $script:CoreLog -Value $tail -Encoding UTF8 -ErrorAction SilentlyContinue }
        }
    } catch { }
}

function Read-Routing {
    if (-not (Test-Path -LiteralPath $script:RoutingPath)) {
        return [pscustomobject]@{
            enabled       = $true
            node_id       = ''
            auto_failover = $false
            selector_mode = $true
            v2rayN_dir    = ''
            local_port    = 18080
            clash_port    = 9090
        }
    }
    $r = Get-Content -LiteralPath $script:RoutingPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $r.PSObject.Properties['local_port'] -or -not $r.local_port) {
        $r | Add-Member -NotePropertyName 'local_port' -NotePropertyValue 18080 -Force
    }
    if ($null -eq $r.PSObject.Properties['clash_port'] -or -not $r.clash_port) {
        $r | Add-Member -NotePropertyName 'clash_port' -NotePropertyValue 9090 -Force
    }
    return $r
}

function Write-Routing {
    param($Routing)
    Write-JsonAtomicFile -Path $script:RoutingPath -Data $Routing -Depth 8
}

function Get-DefaultModes {
    return [ordered]@{
        version    = 1
        mode       = 'perapp'
        game_guard = [ordered]@{
            enabled        = $false
            restore        = 'notify'
            exit_grace_sec = 60
            processes      = @('TslGame.exe', 'bfv.exe', 'crossfire.exe', 'GTA5.exe', 'cs2.exe', 'VALORANT-Win64-Shipping.exe')
        }
        tun        = [ordered]@{
            strict_route           = $true
            direct_processes_extra = @()
        }
    }
}

function Read-Modes {
    $cfg = Get-DefaultModes
    if (-not (Test-Path -LiteralPath $script:ModesPath)) { return $cfg }
    try {
        $raw = Get-Content -LiteralPath $script:ModesPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($raw) {
            if ($raw.mode -in @('perapp', 'tun', 'game', 'pure')) { $cfg.mode = [string]$raw.mode }
            if ($raw.game_guard) {
                if ($null -ne $raw.game_guard.enabled) { $cfg.game_guard.enabled = [bool]$raw.game_guard.enabled }
                if ($raw.game_guard.restore -in @('notify', 'auto')) { $cfg.game_guard.restore = [string]$raw.game_guard.restore }
                if ($null -ne $raw.game_guard.exit_grace_sec) {
                    $g = [int]$raw.game_guard.exit_grace_sec
                    if ($g -ge 5 -and $g -le 3600) { $cfg.game_guard.exit_grace_sec = $g }
                }
                if ($null -ne $raw.game_guard.processes) {
                    $cfg.game_guard.processes = @($raw.game_guard.processes | ForEach-Object { [string]$_ })
                }
            }
            if ($raw.tun) {
                if ($null -ne $raw.tun.strict_route) { $cfg.tun.strict_route = [bool]$raw.tun.strict_route }
                if ($null -ne $raw.tun.direct_processes_extra) {
                    $cfg.tun.direct_processes_extra = @($raw.tun.direct_processes_extra | ForEach-Object { [string]$_ })
                }
            }
        }
    } catch { }
    return $cfg
}

function Write-Modes {
    param([string]$ActiveMode)
    $cfg = Read-Modes
    if ($ActiveMode -in @('perapp', 'tun', 'game', 'pure')) {
        $cfg.mode = $ActiveMode
    }
    Write-JsonAtomicFile -Path $script:ModesPath -Data $cfg -Depth 8
}

function Test-TunAdapter {
    try {
        foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.Name -eq 'PerAppTun') { return $true }
        }
    } catch { }
    return $false
}

function Get-PbServiceState {
    try {
        $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
        if ($svc) { return [string]$svc.Status }
    } catch { }
    return 'Missing'
}

function Get-PbServiceStartType {
    try {
        $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
        if (-not $svc) { return '' }
        try {
            $st = [string]$svc.StartType
            if ($st) { return $st }
        } catch { }
        $cim = Get-CimInstance Win32_Service -Filter "Name='ProxyBridgeSvc'" -ErrorAction SilentlyContinue
        if ($cim) {
            switch ([string]$cim.StartMode) {
                'Auto'     { return 'Automatic' }
                'Manual'   { return 'Manual' }
                'Disabled' { return 'Disabled' }
                default    { return [string]$cim.StartMode }
            }
        }
    } catch { }
    return ''
}

function Get-PbClientProcess {
    return @(Get-Process -Name $script:PbProcessNames -ErrorAction SilentlyContinue)
}

function Test-PbClientRunning {
    return ((Get-PbClientProcess).Count -gt 0)
}

function Save-ModeState {
    try {
        $pbRunning = Test-PbClientRunning
        $pbSvc = Get-PbServiceState
        $tunAd = Test-TunAdapter
        $script:ModeCtx.tun_adapter = $tunAd
        $obj = [ordered]@{
            mode            = [string]$script:ModeCtx.mode
            phase           = [string]$script:ModeCtx.phase
            target          = [string]$script:ModeCtx.target
            step            = [string]$script:ModeCtx.step
            req_id          = [string]$script:ModeCtx.req_id
            last_error      = [string]$script:ModeCtx.last_error
            rolled_back     = [bool]$script:ModeCtx.rolled_back
            tun_adapter     = [bool]$tunAd
            pb_running      = [bool]$pbRunning
            pb_svc          = $pbSvc
            auto            = $script:ModeCtx.auto
            suggest_restore = [string]$script:ModeCtx.suggest_restore
            updated         = (Get-Date).ToString('o')
        }
        Write-JsonAtomicFile -Path $script:ModeStatePath -Data $obj -Depth 6
    } catch { }
}

function Get-ModeLabel {
    param([string]$Mode)
    switch ($Mode) {
        'tun'    { return '全域 TUN' }
        'game'   { return '游戏·保AI' }
        'pure'   { return '游戏·零驱动' }
        default  { return '分应用' }
    }
}

function Get-CorePid {
    try {
        if (Test-Path -LiteralPath $script:CorePidPath) {
            return [int]((Get-Content -LiteralPath $script:CorePidPath -Raw -Encoding UTF8).Trim())
        }
    } catch { }
    return 0
}

function Get-TunCorePid {
    if ($script:lastTunCorePid -gt 0) { return [int]$script:lastTunCorePid }
    if (Test-Path -LiteralPath $script:TunResPath) {
        try {
            $r = Get-Content -LiteralPath $script:TunResPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($r -and $r.core_pid) { return [int]$r.core_pid }
        } catch { }
    }
    if (Test-Path -LiteralPath $script:TunPidPath) {
        try {
            return [int]((Get-Content -LiteralPath $script:TunPidPath -Raw -Encoding UTF8).Trim())
        } catch { }
    }
    return 0
}

function Get-ProcessPathFast {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return '' }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($p -and $p.Path) { return [string]$p.Path }
    } catch { }
    return ''
}

function Test-CoreRunning {
    param([switch]$CheckPort)
    # F10 fix: for elevated TUN core, medium-integrity controller cannot read Process.Path.
    if ($script:ModeCtx -and [string]$script:ModeCtx.mode -eq 'tun') {
        $tpid = Get-TunCorePid
        if ($tpid -le 0) { return $false }
        $proc = Get-Process -Id $tpid -ErrorAction SilentlyContinue
        if (-not $proc) { return $false }
        if (-not (Test-TunAdapter)) { return $false }
        if (-not $CheckPort) { return $true }
        $listen = Get-NetTCPConnection -State Listen -LocalPort ([int]$script:Routing.local_port) -ErrorAction SilentlyContinue
        foreach ($l in @($listen)) {
            if ([int]$l.OwningProcess -eq $tpid) { return $true }
        }
        return $false
    }

    $cpid = Get-CorePid
    if ($cpid -le 0) { return $false }
    $path = Get-ProcessPathFast -ProcessId $cpid
    if (-not $path -or $path -ine $script:SingBox) { return $false }
    if (-not $CheckPort) { return $true }
    $listen = Get-NetTCPConnection -State Listen -LocalPort ([int]$script:Routing.local_port) -ErrorAction SilentlyContinue
    foreach ($l in @($listen)) {
        if ([int]$l.OwningProcess -eq $cpid) { return $true }
    }
    return $false
}

function Save-Status {
    try {
        $alive = Test-CoreRunning
        $activePid = $null
        if ($alive) {
            $activePid = if ($script:ModeCtx -and [string]$script:ModeCtx.mode -eq 'tun') { Get-TunCorePid } else { Get-CorePid }
        }
        $obj = [ordered]@{
            enabled  = [bool]$script:Routing.enabled
            state    = $script:Status.state
            message  = $script:Status.message
            core_pid = $activePid
            node_id  = $script:Routing.node_id
            port     = $script:Routing.local_port
            mode     = if ($script:ModeCtx) { [string]$script:ModeCtx.mode } else { 'perapp' }
            updated  = (Get-Date).ToString('o')
        }
        Write-JsonAtomicFile -Path $script:StatusPath -Data $obj -Depth 4
    } catch { }
}

function Set-Status {
    param([string]$StateName, [string]$Message)
    $oldState = $script:Status.state
    $oldMsg = $script:Status.message
    $script:Status.state = $StateName
    $script:Status.message = $Message
    if ($StateName -eq 'error' -and ($oldState -ne 'error' -or $oldMsg -ne $Message)) {
        Write-Log ('ERROR: ' + $Message)
        if ($script:Notify) {
            try { $script:Notify.ShowBalloonTip(3000, 'PerAppProxy', $Message, [System.Windows.Forms.ToolTipIcon]::Error) } catch { }
        }
    } elseif ($StateName -ne 'error' -and $oldMsg -ne $Message) {
        Write-Log ($StateName + ': ' + $Message)
    }
    Update-Tray
    Save-Status
}

function Show-TrayInfo {
    param([string]$Message)
    if ($script:Notify) {
        try { $script:Notify.ShowBalloonTip(3500, 'PerAppProxy', $Message, [System.Windows.Forms.ToolTipIcon]::Info) } catch { }
    }
}

function Get-TrayIcon {
    param([ValidateSet('running', 'off', 'error')][string]$Kind = 'off')
    if ($null -eq $script:TrayIcons) { $script:TrayIcons = @{} }
    if ($script:TrayIcons.ContainsKey($Kind) -and $null -ne $script:TrayIcons[$Kind]) {
        return $script:TrayIcons[$Kind]
    }
    $icoFile = Join-Path $script:AppRoot ("app\ui\tray-$Kind.ico")
    if (Test-Path -LiteralPath $icoFile) {
        try {
            $loaded = New-Object System.Drawing.Icon($icoFile)
            $script:TrayIcons[$Kind] = $loaded
            return $loaded
        } catch {
            Write-Log ("Get-TrayIcon($Kind) load failed: " + $_.Exception.Message)
        }
    }
    switch ($Kind) {
        'running' { return [System.Drawing.SystemIcons]::Shield }
        'error'   { return [System.Drawing.SystemIcons]::Error }
        default   { return [System.Drawing.SystemIcons]::Application }
    }
}

function Dispose-TrayIcons {
    if ($null -ne $script:TrayIcons) {
        foreach ($ic in @($script:TrayIcons.Values)) {
            try { if ($null -ne $ic) { $ic.Dispose() } } catch { }
        }
        $script:TrayIcons = @{}
    }
}

function Update-Tray {
    if ($null -eq $script:Notify) { return }
    try {
        $curMode = if ($script:ModeCtx) { [string]$script:ModeCtx.mode } else { 'perapp' }
        $modeLabel = Get-ModeLabel -Mode $curMode
        if (-not $script:Routing.enabled) {
            $text = "[$modeLabel] PerAppProxy：已关闭"
            $iconKind = 'off'
        } elseif ($script:Status.state -eq 'running') {
            $text = "[$modeLabel] 运行中 127.0.0.1:$($script:Routing.local_port)"
            $iconKind = 'running'
        } elseif ($script:Status.state -eq 'unconfigured') {
            $text = "[$modeLabel] 待添加节点（双击打开面板）"
            $iconKind = 'off'
        } elseif ($script:Status.state -eq 'error') {
            $text = "[$modeLabel] PerAppProxy：错误"
            $iconKind = 'error'
        } else {
            $text = "[$modeLabel] 正在切换/启动…"
            $iconKind = 'off'
        }
        if ($text.Length -gt 60) { $text = $text.Substring(0, 60) }
        $trayKey = "$text|$iconKind"
        if ($script:lastTrayText -ne $trayKey) {
            $script:Notify.Text = $text
            $script:Notify.Icon = Get-TrayIcon -Kind $iconKind
            $script:lastTrayText = $trayKey
        }
        if ($script:menuEnable) { $script:menuEnable.Checked = [bool]$script:Routing.enabled }
        if ($script:menuModeItems) {
            foreach ($k in $script:menuModeItems.Keys) {
                $script:menuModeItems[$k].Checked = ($k -eq $curMode)
            }
        }
    } catch { }
}

function Invoke-PythonGen {
    param([string[]]$Arguments)
    $oldEnc = $env:PYTHONIOENCODING
    $env:PYTHONIOENCODING = 'utf-8'
    try {
        $out = & $script:Python -B $script:GenScript --root $script:AppRoot @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        if ($null -eq $oldEnc) { Remove-Item Env:PYTHONIOENCODING -ErrorAction SilentlyContinue } else { $env:PYTHONIOENCODING = $oldEnc }
    }
    return [pscustomobject]@{ Code = $code; Output = $out.Trim() }
}

function Invoke-SetupProfile {
    param([string]$Mode)
    $oldEnc = $env:PYTHONIOENCODING
    $env:PYTHONIOENCODING = 'utf-8'
    try {
        $out = & $script:Python -B $script:SetupProfileScript --mode $Mode --root $script:AppRoot 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        if ($null -eq $oldEnc) { Remove-Item Env:PYTHONIOENCODING -ErrorAction SilentlyContinue } else { $env:PYTHONIOENCODING = $oldEnc }
    }
    if ($code -ne 0) {
        Write-Log ("setup_profile failed (mode=$Mode): " + $out.Trim())
        return $false
    }
    return $true
}

function Get-NodesInfo {
    $r = Invoke-PythonGen -Arguments @('--list-nodes')
    if ($r.Code -ne 0) { throw ("读取节点失败: " + $r.Output) }
    return ($r.Output | ConvertFrom-Json)
}

function Resolve-NodeLabel {
    param([string]$NodeId)
    foreach ($n in @($script:nodes)) {
        if ([string]$n.id -eq $NodeId) { return [string]$n.label }
    }
    return $NodeId
}

# ---------------------------------------------------------------- TUN helper bridge

function Test-TunTaskExists {
    & schtasks.exe /Query /TN $script:TunTask 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function End-TunTask {
    try { & schtasks.exe /End /TN $script:TunTask 2>$null | Out-Null } catch { }
}

function Invoke-TunHelper {
    param(
        [Parameter(Mandatory)][ValidateSet('start', 'stop', 'restart', 'bare', 'restore', 'recover')][string]$Action,
        [int]$TimeoutSec = 40,
        [ValidateSet('perapp', 'tun', 'game', 'pure')][string]$TargetMode = ''
    )
    $reqId = [guid]::NewGuid().ToString()
    $req = [ordered]@{
        req_id = $reqId
        action = $Action
        ts     = (Get-Date).ToString('o')
    }
    if ($TargetMode) { $req['target_mode'] = $TargetMode }
    Write-JsonAtomicFile -Path $script:TunReqPath -Data $req -Depth 4
    & schtasks.exe /Run /TN $script:TunTask 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Log ("Invoke-TunHelper: schtasks /Run failed (exit=$LASTEXITCODE) action=$Action")
        return [PSCustomObject]@{
            ok              = $false
            timeout         = $false
            error           = "schtasks /Run 失败 (exit=$LASTEXITCODE)"
            failed_step     = 'schtasks-run'
            core_pid        = $null
            adapter_residue = (Test-TunAdapter)
            anomalies       = @()
            action_taken    = $false
        }
    }

    $readWarned = $false
    $legacyWarned = $false
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 200
        if (-not (Test-Path -LiteralPath $script:TunResPath)) {
            # Compatibility: older deployments may still leave state\tun-result.json, but
            # v2.3 result is admin-protected. Never trust the user-writable legacy file;
            # only log once for diagnostics and keep waiting / degrade to safe timeout.
            if ((-not $legacyWarned) -and (Test-Path -LiteralPath $script:TunLegacyResPath)) {
                $legacyWarned = $true
                Write-Log ('TUN 结果缺失（新路径不存在），忽略用户目录旧结果并安全降级等待: ' + $script:TunResPath)
            }
            continue
        }
        $res = $null
        try {
            $raw = Get-Content -LiteralPath $script:TunResPath -Raw -Encoding UTF8
            $res = $raw | ConvertFrom-Json
        } catch {
            if (-not $readWarned) {
                $readWarned = $true
                Write-Log ('TUN 结果读取失败（安全降级为继续等待/超时）: ' + $_.Exception.Message)
            }
            continue
        }
        if ($res -and ([string]$res.req_id -eq $reqId)) {
            if ($res.ok -and $res.core_pid) {
                $script:lastTunCorePid = [int]$res.core_pid
            } elseif ($Action -in @('stop', 'bare', 'restore', 'recover')) {
                $script:lastTunCorePid = 0
            }
            $anoms = @()
            if ($null -ne $res.PSObject.Properties['anomalies'] -and $null -ne $res.anomalies) {
                $anoms = @($res.anomalies)
            }
            $taken = $false
            if ($null -ne $res.PSObject.Properties['action_taken']) { $taken = [bool]$res.action_taken }
            return [PSCustomObject]@{
                ok              = [bool]$res.ok
                timeout         = $false
                error           = [string]$res.error
                failed_step     = [string]$res.failed_step
                core_pid        = $res.core_pid
                adapter_residue = [bool]$res.adapter_residue
                anomalies       = $anoms
                action_taken    = $taken
            }
        }
    }

    Write-Log ("TUN 助手 ($Action) 超时 (${TimeoutSec}s)，结果路径=$($script:TunResPath) 存在=$(Test-Path -LiteralPath $script:TunResPath)")
    return [PSCustomObject]@{
        ok              = $false
        timeout         = $true
        error           = "TUN 助手 ($Action) 超时 (${TimeoutSec}s)"
        failed_step     = 'timeout'
        core_pid        = $null
        adapter_residue = (Test-TunAdapter)
        anomalies       = @()
        action_taken    = $false
    }
}

# ---------------------------------------------------------------- core & ProxyBridge ops

function Hide-PbTrayIcon {
    try {
        if (-not ('PbTrayHider' -as [type])) {
            Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class PbTrayHider {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct NOTIFYICONDATA {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szInfo;
        public uint uVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string cls, string title);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATA lpData);

    public static bool DeleteIcon(uint uid) {
        IntPtr h = FindWindow("ProxyBridgeNativeMainWnd", null);
        if (h == IntPtr.Zero) return false;
        var nid = new NOTIFYICONDATA {
            cbSize = (uint)Marshal.SizeOf(typeof(NOTIFYICONDATA)),
            hWnd = h,
            uID = uid,
            uFlags = 0
        };
        return Shell_NotifyIconW(2, ref nid);
    }
}
"@
        }
        return [PbTrayHider]::DeleteIcon(1)
    } catch {
        return $false
    }
}

function Stop-PbGui {
    try {
        [void](Hide-PbTrayIcon)
        Get-Process -Name $script:PbProcessNames -ErrorAction SilentlyContinue |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    Start-Sleep -Milliseconds 300
}

function Start-PbGui {
    if (Test-Path -LiteralPath $script:ProxyBridgeExe) {
        try {
            Start-Process -FilePath $script:ProxyBridgeExe -ArgumentList '--minimized' -WindowStyle Hidden
            $script:pbGraceUntil = (Get-Date).AddSeconds(20)
            $deadline = (Get-Date).AddSeconds(3)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 150
                if (Hide-PbTrayIcon) { break }
            }
            return $true
        } catch {
            Write-Log ('Start-PbGui failed: ' + $_.Exception.Message)
            return $false
        }
    }
    return $false
}

function Stop-Core {
    $cpid = Get-CorePid
    if ($cpid -gt 0 -and ((Get-ProcessPathFast -ProcessId $cpid) -ieq $script:SingBox)) {
        try { Stop-Process -Id $cpid -Force -ErrorAction SilentlyContinue } catch { }
    }
    try {
        Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -ieq $script:SingBox } |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    Start-Sleep -Milliseconds 350
    Remove-Item -LiteralPath $script:CorePidPath -Force -ErrorAction SilentlyContinue
}

function Start-Core {
    $script:lastStartError = ''
    if (-not (Test-Path -LiteralPath $script:SingBox)) { $script:lastStartError = '找不到 sing-box.exe'; return $false }
    if (-not (Test-Path -LiteralPath $script:CoreCfg)) { $script:lastStartError = '找不到 sing-box 配置'; return $false }
    Trim-CoreLog
    $port = [int]$script:Routing.local_port
    try {
        $p = Start-Process -FilePath $script:SingBox -ArgumentList @('run', '-c', $script:CoreCfg) -WorkingDirectory $script:AppRoot -WindowStyle Hidden -PassThru
        [IO.File]::WriteAllText($script:CorePidPath, [string]$p.Id, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        $script:lastStartError = '启动内核失败: ' + $_.Exception.Message
        return $false
    }
    $deadline = (Get-Date).AddSeconds(6)
    do {
        Start-Sleep -Milliseconds 200
        if ($p.HasExited) {
            $err = ''
            try { $err = (Get-Content -LiteralPath $script:CoreLog -Raw -Encoding UTF8 -ErrorAction SilentlyContinue) } catch { }
            if ($err) { $err = ($err -split "`r?`n" | Select-Object -Last 4) -join ' | ' }
            $script:lastStartError = '内核启动失败: ' + $err
            Write-Log ('Start-Core failed: ' + $script:lastStartError)
            Remove-Item -LiteralPath $script:CorePidPath -Force -ErrorAction SilentlyContinue
            return $false
        }
        $listen = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
        foreach ($l in @($listen)) {
            if ([int]$l.OwningProcess -eq $p.Id) { return $true }
        }
    } while ((Get-Date) -lt $deadline)
    $script:lastStartError = "本地端口 $port 未监听"
    return $false
}

function Precheck-Tun {
    if (-not (Test-TunTaskExists)) {
        return [PSCustomObject]@{ Ok = $false; Error = '未安装提权助手计划任务 \PerAppProxy-Tun' }
    }
    try {
        $nInfo = Get-NodesInfo
        if (-not $nInfo -or @($nInfo.nodes).Count -eq 0) {
            return [PSCustomObject]@{ Ok = $false; Error = '尚未配置代理节点，请先在「管理节点」粘贴分享链接' }
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = ('读取节点失败: ' + $_.Exception.Message) }
    }
    $modesCfg = Read-Modes
    if ([bool]$modesCfg.game_guard.enabled) {
        $watchNames = @($modesCfg.game_guard.processes | ForEach-Object { ([string]$_ -replace '\.exe$', '').Trim() } | Where-Object { $_ })
        if ($watchNames.Count -gt 0) {
            $hit = Get-Process -Name $watchNames -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) {
                return [PSCustomObject]@{ Ok = $false; Error = "检测到 $($hit.ProcessName).exe 运行中，拒绝切换 TUN" }
            }
        }
    }
    # F9 fix: refresh perapp sing-box.json too (without launching user core) so UI tag map stays fresh.
    [void](Invoke-PythonGen -Arguments @('--mode', 'perapp', '--out', $script:CoreCfg))
    $gen = Invoke-PythonGen -Arguments @('--mode', 'tun', '--tun-home', $script:TunHome, '--out', $script:TunNextCfg, '--check')
    if ($gen.Code -ne 0) {
        $tail = (($gen.Output -split "`r?`n") | Select-Object -Last 1)
        return [PSCustomObject]@{ Ok = $false; Error = ('TUN 配置校验失败: ' + $tail) }
    }
    Move-Item -LiteralPath $script:TunNextCfg -Destination $script:TunCfg -Force
    return [PSCustomObject]@{ Ok = $true; Error = '' }
}

function Get-ModeOps {
    return @{
        PrecheckTun    = { param($from) Precheck-Tun }
        PrecheckHelper = {
            param($from)
            if (Test-TunTaskExists) {
                return [PSCustomObject]@{ Ok = $true; Error = '' }
            }
            return [PSCustomObject]@{ Ok = $false; Error = '未安装提权助手计划任务 \PerAppProxy-Tun' }
        }
        StopPbGui      = { Stop-PbGui }
        StartPbGui     = { Start-PbGui }
        RestartPbGui   = {
            Stop-PbGui
            Start-PbGui
        }
        VerifyPb       = {
            $deadline = (Get-Date).AddSeconds(6)
            while ((Get-Date) -lt $deadline) {
                $pb = Test-PbClientRunning
                $svc = Get-Process -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
                if ($pb -and $svc) { return $true }
                Start-Sleep -Milliseconds 250
            }
            return $true
        }
        WritePbProfile = { param($targetMode) Invoke-SetupProfile -Mode $targetMode }
        StopUserCore   = { Stop-Core }
        StartUserCore  = {
            if (-not [bool]$script:Routing.enabled) { return $true }
            if (Test-CoreRunning) { return $true }
            if (-not (Test-Path -LiteralPath $script:CoreCfg)) {
                [void](Invoke-PythonGen -Arguments @('--mode', 'perapp', '--out', $script:CoreCfg))
            }
            return (Start-Core)
        }
        InvokeHelper   = { param($act, $timeoutSec) Invoke-TunHelper -Action $act -TimeoutSec $timeoutSec }
        EndTask        = { End-TunTask }
        VerifyTun      = {
            $script:ModeCtx.tun_adapter = Test-TunAdapter
            return [bool]$script:ModeCtx.tun_adapter
        }
        VerifyPure     = {
            $adapter = Test-TunAdapter
            $pbGui = Test-PbClientRunning
            $pbSvc = Get-PbServiceState
            $pbStart = Get-PbServiceStartType
            $script:ModeCtx.tun_adapter = $adapter
            return ((-not $adapter) -and (-not $pbGui) -and ($pbSvc -ne 'Running') -and ($pbStart -ne 'Automatic'))
        }
        OnStateChange  = { param($ctx) Save-ModeState; Update-Tray }
        GetSnapshot    = {
            $uRunning = $false
            $cpid = Get-CorePid
            if ($cpid -gt 0) {
                $up = Get-ProcessPathFast -ProcessId $cpid
                $uRunning = ($up -and ($up -ieq $script:SingBox))
            }
            $tRunning = $false
            $tpid = Get-TunCorePid
            if ($tpid -gt 0 -and (Get-Process -Id $tpid -ErrorAction SilentlyContinue) -and (Test-TunAdapter)) {
                $tRunning = $true
            }
            [PSCustomObject]@{
                UserCoreRunning = $uRunning
                TunCoreRunning  = $tRunning
                PbSvcStatus     = Get-PbServiceState
                PbSvcStartType  = Get-PbServiceStartType
                PbGuiRunning    = Test-PbClientRunning
                TunAdapter      = Test-TunAdapter
                PbProfileMode   = [string]$script:ModeCtx.mode
            }
        }
    }
}

function Rollback-ToPerApp {
    param([string]$Reason)
    Write-Log ("Rollback-ToPerApp: " + $Reason)
    $script:ModeCtx.in_transition = $true
    $script:ModeCtx.phase = 'rolling_back'
    $script:ModeCtx.target = 'perapp'
    $script:ModeCtx.step = '异常回滚到分应用模式…'
    $script:ModeCtx.last_error = $Reason
    Save-ModeState
    try {
        $rb = Invoke-TunHelper -Action 'stop' -TimeoutSec 15
        if ($rb.timeout) { End-TunTask }
        $script:lastTunCorePid = 0
        [void](Invoke-SetupProfile -Mode 'perapp')
        if ([bool]$script:Routing.enabled) {
            if (-not (Test-Path -LiteralPath $script:CoreCfg)) {
                [void](Invoke-PythonGen -Arguments @('--mode', 'perapp', '--out', $script:CoreCfg))
            }
            [void](Start-Core)
        }
        [void](Start-PbGui)
    } catch {
        Write-Log ('Rollback-ToPerApp error: ' + $_.Exception.Message)
    } finally {
        $script:ModeCtx.mode = 'perapp'
        $script:ModeCtx.phase = 'idle'
        $script:ModeCtx.target = ''
        $script:ModeCtx.step = ''
        $script:ModeCtx.rolled_back = $true
        $script:ModeCtx.last_error = $Reason
        $script:ModeCtx.in_transition = $false
        $script:tunRestartTimes = @()
        Write-Modes -ActiveMode 'perapp'
        Save-ModeState
        Set-Status 'error' ("已回滚到分应用模式：" + $Reason)
    }
}

function Request-ModeSwitch {
    param(
        [ValidateSet('perapp', 'tun', 'game', 'pure')][string]$To,
        [string]$ReqId = '',
        [string]$Source = 'manual'
    )
    $script:Routing = Read-Routing
    $ops = Get-ModeOps
    $res = Invoke-ModeTransition -Context $script:ModeCtx -To $To -Ops $ops -ReqId $ReqId -Source $Source -TunStartTimeoutSec 40 -TunStopTimeoutSec 25
    Write-Log ("ModeTransition to=$To src=$Source ok=$($res.Ok) mode=$($res.Mode) rb=$($res.RolledBack) err=$($res.Error)")

    if ($res.Mode -in @('perapp', 'tun', 'game', 'pure')) {
        Write-Modes -ActiveMode ([string]$res.Mode)
    }
    if ($res.Mode -eq 'tun' -and $res.Ok) {
        $script:tunRestartTimes = @()
        $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
        Set-Status 'running' ("全域 TUN 运行中 · PerAppTun · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
    } elseif ($res.RolledBack) {
        Set-Status 'error' ("切换失败已回滚到分应用: " + $res.Error)
    } elseif ($res.Ok -and [bool]$script:Routing.enabled -and (Test-CoreRunning)) {
        $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
        Set-Status 'running' ("运行中 · $(Get-ModeLabel $res.Mode) · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
    } elseif ($res.AdapterResidue) {
        Set-Status 'error' $res.Error
    }
    Save-ModeState
    Update-Tray
    Save-Status
    return $res
}

function Write-ModeRequestFile {
    param([string]$Mode, [string]$Source = 'tray')
    $req = [ordered]@{
        req_id = [guid]::NewGuid().ToString()
        mode   = $Mode
        source = $Source
        ts     = (Get-Date).ToString('o')
    }
    Write-JsonAtomicFile -Path $script:ModeReqPath -Data $req -Depth 4
}

function Apply-Routing {
    if ($script:applying) { return }
    $script:applying = $true
    try {
        $script:Routing = Read-Routing
        $curMode = if ($script:ModeCtx) { [string]$script:ModeCtx.mode } else { 'perapp' }

        if (-not [bool]$script:Routing.enabled) {
            if ($curMode -eq 'tun') {
                $script:applying = $false
                [void](Request-ModeSwitch -To 'perapp' -Source 'disable')
                $script:applying = $true
            }
            Stop-Core
            Set-Status 'stopped' '已关闭（需要代理的程序将无法联网）'
            $script:configValid = $true
            return
        }

        try {
            $nodesInfo = Get-NodesInfo
            $script:nodes = @($nodesInfo.nodes)
        } catch {
            $script:nodes = @()
        }
        if ($script:nodes.Count -eq 0) {
            if ($curMode -eq 'tun') {
                $script:applying = $false
                [void](Request-ModeSwitch -To 'perapp' -Source 'unconfigured')
                $script:applying = $true
            }
            Stop-Core
            $script:configValid = $false
            Set-Status 'unconfigured' '尚未配置节点：请打开控制面板点击「管理节点」粘贴你的分享链接'
            return
        }

        if ($curMode -eq 'tun') {
            Set-Status 'applying' '正在重载全域 TUN 配置…'
            [System.Windows.Forms.Application]::DoEvents()
            # F9: regenerate perapp sing-box.json for UI tag mapping (do NOT launch user core).
            $genPer = Invoke-PythonGen -Arguments @('--mode', 'perapp', '--out', $script:NextCfg, '--check')
            if ($genPer.Code -eq 0) {
                Move-Item -LiteralPath $script:NextCfg -Destination $script:CoreCfg -Force
            }
            $genTun = Invoke-PythonGen -Arguments @('--mode', 'tun', '--tun-home', $script:TunHome, '--out', $script:TunNextCfg, '--check')
            if ($genTun.Code -ne 0) {
                $script:configValid = $false
                $msg = 'TUN 配置生成失败: ' + (($genTun.Output -split "`r?`n") | Select-Object -Last 1)
                Set-Status 'error' $msg
                return
            }
            $script:configValid = $true
            Move-Item -LiteralPath $script:TunNextCfg -Destination $script:TunCfg -Force
            $hr = Invoke-TunHelper -Action 'restart' -TimeoutSec 40
            if ($hr.timeout) {
                End-TunTask
                Rollback-ToPerApp -Reason 'TUN 重载超时'
                return
            }
            if (-not $hr.ok) {
                Rollback-ToPerApp -Reason ("TUN 重载失败: " + $hr.error)
                return
            }
            try { $script:nodes = @((Get-NodesInfo).nodes) } catch { }
            $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
            Set-Status 'running' ("全域 TUN 运行中 · PerAppTun · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
            Save-ModeState
            return
        }

        Set-Status 'applying' '正在启动本地代理内核…'
        [System.Windows.Forms.Application]::DoEvents()
        $gen = Invoke-PythonGen -Arguments @('--mode', 'perapp', '--out', $script:NextCfg, '--check')
        if ($gen.Code -ne 0) {
            $script:configValid = $false
            $msg = '配置生成失败: ' + (($gen.Output -split "`r?`n") | Select-Object -Last 1)
            Set-Status 'error' $msg
            return
        }
        $script:configValid = $true
        Stop-Core
        Move-Item -LiteralPath $script:NextCfg -Destination $script:CoreCfg -Force
        $ok = Start-Core
        if ($ok) {
            try { $script:nodes = @((Get-NodesInfo).nodes) } catch { }
            $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
            $modeTag = if ($curMode -eq 'pure') { '游戏·零驱动 · ' } else { '' }
            Set-Status 'running' ("运行中 · ${modeTag}127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
        } else {
            Set-Status 'error' $script:lastStartError
        }
    } catch {
        $script:configValid = $false
        Set-Status 'error' ('应用失败: ' + $_.Exception.Message)
    } finally {
        $script:applying = $false
        Update-Tray
        Save-Status
    }
}

# ---------------------------------------------------------------- external launchers

function Open-ModernPanel {
    try {
        $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
        if (Test-Path -LiteralPath $script:OpenUiVbs) {
            Start-Process -FilePath $wscript -ArgumentList @('//nologo', $script:OpenUiVbs) -WindowStyle Hidden
        }
    } catch {
        Write-Log ('Open-ModernPanel failed: ' + $_.Exception.Message)
    }
}

function Open-ProxyBridge {
    try {
        if ($script:ModeCtx -and ([string]$script:ModeCtx.mode -eq 'pure')) {
            Show-TrayInfo '当前为游戏·零驱动模式：ProxyBridge 已停用，若需分应用规则请先切回分应用模式'
            return
        }
        if (-not ('PBWin' -as [type])) {
            Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class PBWin {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);
    public static IntPtr FindMain() { return FindWindow("ProxyBridgeNativeMainWnd", null); }
    public static void ShowMain() {
        IntPtr h = FindMain();
        if (h != IntPtr.Zero) { ShowWindow(h, 9); SetForegroundWindow(h); }
    }
}
"@
        }
        [PBWin]::ShowMain()
        if ([PBWin]::FindMain() -eq [IntPtr]::Zero) {
            if (Test-Path -LiteralPath $script:ProxyBridgeExe) {
                Start-Process -FilePath $script:ProxyBridgeExe
            }
        }
    } catch {
        Write-Log ('Open-ProxyBridge: ' + $_.Exception.Message)
    }
}

function Initialize-Tray {
    $script:Notify = New-Object System.Windows.Forms.NotifyIcon
    $script:Notify.Icon = Get-TrayIcon -Kind 'off'
    $script:Notify.Text = 'PerAppProxy'
    $script:Notify.Visible = $true

    $script:menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('打开控制面板')
    $miOpen.Add_Click({ Open-ModernPanel })
    [void]$script:menu.Items.Add($miOpen)

    $miMode = New-Object System.Windows.Forms.ToolStripMenuItem('模式')
    $script:menuModeItems = @{}
    foreach ($entry in @(
        @{ Key = 'perapp'; Text = '分应用' },
        @{ Key = 'tun';    Text = '全域 TUN' },
        @{ Key = 'game';   Text = '游戏·保AI' },
        @{ Key = 'pure';   Text = '游戏·零驱动' }
    )) {
        $sub = New-Object System.Windows.Forms.ToolStripMenuItem($entry.Text)
        $modeKey = $entry.Key
        $sub.Add_Click(({ Write-ModeRequestFile -Mode $modeKey -Source 'tray' }).GetNewClosure())
        [void]$miMode.DropDownItems.Add($sub)
        $script:menuModeItems[$modeKey] = $sub
    }
    [void]$script:menu.Items.Add($miMode)

    $script:menuEnable = New-Object System.Windows.Forms.ToolStripMenuItem('启用本地代理内核')
    $script:menuEnable.Add_Click({
        try {
            if ($script:ModeCtx.mode -ne 'perapp') {
                Show-TrayInfo '请先切回分应用模式再停用内核'
                return
            }
            $r = Read-Routing
            $r.enabled = -not [bool]$r.enabled
            Write-Routing -Routing $r
            $script:Routing = $r
            Apply-Routing
        } catch { }
    })
    [void]$script:menu.Items.Add($script:menuEnable)

    $miReload = New-Object System.Windows.Forms.ToolStripMenuItem('重载内核配置')
    $miReload.Add_Click({ Apply-Routing })
    [void]$script:menu.Items.Add($miReload)

    [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('退出（停止本地代理）')
    $miExit.Add_Click({ $script:exitRequested = $true })
    [void]$script:menu.Items.Add($miExit)

    $script:Notify.ContextMenuStrip = $script:menu
    $script:Notify.Add_MouseDoubleClick({ Open-ModernPanel })
}

function Get-BootSignals {
    # Local (medium-integrity) signals for the first-round boot anomaly scan.
    $tunAd = Test-TunAdapter
    $pnpAny = 0
    $pnpGhost = 0
    try {
        $devs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            $_.FriendlyName -eq 'PerAppTun' -or $_.FriendlyName -match 'sing-tun' -or ($_.InstanceId -like 'SWD\WINTUN*')
        })
        $pnpAny = $devs.Count
        foreach ($d in $devs) {
            $present = $true
            try {
                if ($null -ne $d.Present) { $present = [bool]$d.Present }
                else { $present = ([string]$d.Status -eq 'OK') }
            } catch { }
            if (-not $present) { $pnpGhost++ }
        }
    } catch { }
    $elevCore = $false
    try {
        if (Test-Path -LiteralPath $script:TunPidPath) {
            $tp = [int]((Get-Content -LiteralPath $script:TunPidPath -Raw -Encoding UTF8).Trim())
            if ($tp -gt 0) {
                $p = Get-Process -Id $tp -ErrorAction SilentlyContinue
                if ($p -and $p.ProcessName -ieq 'sing-box') { $elevCore = $true }
            }
        }
    } catch { }
    if (-not $elevCore) {
        try {
            $hit = Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -and ($_.Path -ieq $script:TunSingBox) } |
                Select-Object -First 1
            if ($hit) { $elevCore = $true }
        } catch { }
    }
    $phase = ''
    if (Test-Path -LiteralPath $script:ModeStatePath) {
        try {
            $ms = Get-Content -LiteralPath $script:ModeStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($ms) { $phase = [string]$ms.phase }
        } catch { }
    }
    return [PSCustomObject]@{
        TunAdapterPresent   = $tunAd
        PnpWintunCount      = $pnpAny
        PnpWintunGhostCount = $pnpGhost
        ElevatedCoreRunning = $elevCore
        PbSvcStatus         = Get-PbServiceState
        PbSvcStartType      = Get-PbServiceStartType
        ModeStatePhase      = $phase
    }
}

function Stop-Controller {
    # F5 fix: leave TUN cleanly before exiting so elevated core is never orphaned.
    # pure mode: intentionally keep ProxyBridge stopped + Manual (zero driver) on exit.
    if ($script:ModeCtx -and ([string]$script:ModeCtx.mode -eq 'tun')) {
        try {
            Write-Log 'Stop-Controller: leaving TUN mode (20s budget)'
            $sr = Invoke-TunHelper -Action 'stop' -TimeoutSec 20
            if ($sr.timeout) { End-TunTask }
        } catch {
            Write-Log ('Stop-Controller TUN stop error: ' + $_.Exception.Message)
        }
        $script:ModeCtx.mode = 'perapp'
        $script:lastTunCorePid = 0
        Save-ModeState
    }
    try { Stop-Core } catch { }
    try { if ($script:Notify) { $script:Notify.Visible = $false; $script:Notify.Dispose() } } catch { }
    Remove-Item -LiteralPath $script:ControllerPidPath -Force -ErrorAction SilentlyContinue
    try { if ($script:AppCtx) { $script:AppCtx.ExitThread() } } catch { }
}

# ---------------------------------------------------------------- main

$mutex = New-Object System.Threading.Mutex($false, 'Global\PerAppProxyController')
$haveMutex = $false
try { $haveMutex = $mutex.WaitOne(0, $false) } catch { $haveMutex = $true }
if (-not $haveMutex) {
    Write-Log 'another controller instance is already running, exit'
    exit 0
}

try {
    [IO.File]::WriteAllText($script:ControllerPidPath, [string]$PID, (New-Object System.Text.UTF8Encoding($false)))
    $script:Status = @{ state = 'stopped'; message = '已停止' }
    $script:ModeCtx = @{
        mode            = 'perapp'
        phase           = 'idle'
        target          = ''
        step            = ''
        req_id          = ''
        last_error      = ''
        rolled_back     = $false
        tun_adapter     = $false
        auto            = $null
        suggest_restore = ''
        in_transition   = $false
        manual_override = $false
    }
    $script:GuardState = @{
        auto_triggered  = $false
        manual_override = $false
        trigger         = ''
        empty_since     = $null
        suggest_restore = ''
    }
    $script:tunRestartTimes = @()
    $script:lastTunCorePid = 0
    $script:applying = $false
    $script:configValid = $true
    $script:retryAt = Get-Date
    $script:exitRequested = $false
    $script:Notify = $null
    $script:lastTrayText = ''
    $script:menuModeItems = @{}
    $script:nodes = @()
    $script:lastProcCheck = Get-Date
    $script:lastPortCheck = (Get-Date).AddSeconds(5)
    $script:lastPbCheck = (Get-Date).AddSeconds(3)
    $script:lastPbRestart = (Get-Date).AddSeconds(20)
    $script:pbGraceUntil = (Get-Date).AddSeconds(25)
    $script:lastAdapterGuardCheck = Get-Date
    $script:lastLogTrim = (Get-Date).AddMinutes(10)

    $script:Routing = Read-Routing

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    Initialize-Tray
    try { $script:nodes = @((Get-NodesInfo).nodes) } catch { }

    # v2.3: first-round boot anomaly scan (power-loss self-heal). The elevated helper's
    # `recover` is invoked ONLY when an anomaly is detected; otherwise boot stays quiet.
    $bootModes = Read-Modes
    $desiredBootMode = [string]$bootModes.mode
    if (@('perapp', 'tun', 'game', 'pure') -notcontains $desiredBootMode) { $desiredBootMode = 'perapp' }
    try {
        $bootSig = Get-BootSignals
        $bootCheck = Test-BootAnomaly -TargetMode $desiredBootMode -Signals $bootSig
        if ($bootCheck.Anomaly) {
            Write-Log ('boot anomaly scan: [' + (@($bootCheck.Reasons) -join ', ') + '] target=' + $desiredBootMode + ' -> invoke helper recover')
            # recover always cleans up and restores the safe perapp baseline (service Automatic+Running),
            # so pass TargetMode 'perapp' even if the interrupted desired mode was tun/pure.
            $rr = Invoke-TunHelper -Action 'recover' -TimeoutSec 25 -TargetMode 'perapp'
            if ($rr.timeout) { End-TunTask }
            if ($rr.ok) {
                Write-Log ('boot recover ok: action_taken=' + $rr.action_taken + ' anomalies=' + (@($rr.anomalies) -join ','))
                $desiredBootMode = 'perapp'
                Write-Modes -ActiveMode 'perapp'
                $script:lastTunCorePid = 0
            } else {
                Write-Log ('boot recover failed: ' + $rr.error + '; trying helper restore fallback')
                $fb = Invoke-TunHelper -Action 'restore' -TimeoutSec 15 -TargetMode 'perapp'
                if ($fb.timeout) { End-TunTask }
                Write-Log ('boot recover fallback restore ok=' + $fb.ok + ' err=' + $fb.error)
                $desiredBootMode = 'perapp'
                Write-Modes -ActiveMode 'perapp'
                $script:lastTunCorePid = 0
            }
        } else {
            Write-Log ('boot anomaly scan clean (target=' + $desiredBootMode + ')')
        }
    } catch {
        Write-Log ('boot anomaly scan error: ' + $_.Exception.Message)
    }

    # Always establish v2.1 perapp baseline first, then apply desired mode from modes.json.
    Apply-Routing
    Save-ModeState
    if ([bool]$script:Routing.enabled -and $desiredBootMode -eq 'game') {
        [void](Request-ModeSwitch -To 'game' -Source 'boot')
    } elseif ([bool]$script:Routing.enabled -and $desiredBootMode -eq 'tun' -and $script:Status.state -ne 'unconfigured') {
        [void](Request-ModeSwitch -To 'tun' -Source 'boot')
    } elseif ([bool]$script:Routing.enabled -and $desiredBootMode -eq 'pure') {
        [void](Request-ModeSwitch -To 'pure' -Source 'boot')
    }
    if ($Show) { Open-ModernPanel }

    $script:Timer = New-Object System.Windows.Forms.Timer
    $script:Timer.Interval = 500
    $script:Timer.Add_Tick({
        # v2.3: hold explicit transition state (in_transition or phase != idle) so the
        # watchdog loop never races the elevated helper or re-starts ProxyBridge mid-switch.
        if ($script:ModeCtx.in_transition -or ([string]$script:ModeCtx.phase -ne 'idle')) { return }
        try {
            $now = Get-Date

            # Consume mode-request.json (single-writer state machine)
            if (Test-Path -LiteralPath $script:ModeReqPath) {
                $mreq = $null
                try {
                    $mreq = Get-Content -LiteralPath $script:ModeReqPath -Raw -Encoding UTF8 | ConvertFrom-Json
                } catch { }
                Remove-Item -LiteralPath $script:ModeReqPath -Force -ErrorAction SilentlyContinue
                if ($mreq -and ($mreq.mode -in @('perapp', 'tun', 'game', 'pure'))) {
                    $src = if ($mreq.source) { [string]$mreq.source } else { 'ui' }
                    $rid = if ($mreq.req_id) { [string]$mreq.req_id } else { '' }
                    if ($src -ne 'guard') {
                        $script:GuardState.manual_override = $true
                        $script:GuardState.suggest_restore = ''
                    }
                    [void](Request-ModeSwitch -To ([string]$mreq.mode) -ReqId $rid -Source $src)
                    return
                }
            }

            $showFlag = Join-Path $script:StateDir 'show.flag'
            if (Test-Path -LiteralPath $showFlag) {
                Remove-Item -LiteralPath $showFlag -Force -ErrorAction SilentlyContinue
                Open-ModernPanel
            }
            $syncFlag = Join-Path $script:StateDir 'sync.flag'
            if (Test-Path -LiteralPath $syncFlag) {
                Remove-Item -LiteralPath $syncFlag -Force -ErrorAction SilentlyContinue
                $script:Routing = Read-Routing
                try { $script:nodes = @((Get-NodesInfo).nodes) } catch { }
                if ([bool]$script:Routing.enabled -and (Test-CoreRunning)) {
                    $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
                    Set-Status 'running' ("运行中 · $(Get-ModeLabel $script:ModeCtx.mode) · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
                } elseif (-not [bool]$script:Routing.enabled) {
                    Apply-Routing
                }
            }
            $reloadFlag = Join-Path $script:StateDir 'reload.flag'
            if (Test-Path -LiteralPath $reloadFlag) {
                Remove-Item -LiteralPath $reloadFlag -Force -ErrorAction SilentlyContinue
                $script:Routing = Read-Routing
                Apply-Routing
            }
            $pbReloadFlag = Join-Path $script:StateDir 'pb-reload.flag'
            if (Test-Path -LiteralPath $pbReloadFlag) {
                Remove-Item -LiteralPath $pbReloadFlag -Force -ErrorAction SilentlyContinue
                try {
                    $pm = [string]$script:ModeCtx.mode
                    if ($pm -eq 'tun' -or $pm -eq 'pure') {
                        # F4/v2.3: in TUN and pure mode refresh profile file only, NEVER start ProxyBridge GUI.
                        Write-Log "pb-reload.flag ($pm): updating profile without starting GUI"
                        [void](Invoke-SetupProfile -Mode $pm)
                    } else {
                        Write-Log "pb-reload.flag ($pm): refreshing ProxyBridge profile and reloading GUI"
                        Stop-PbGui
                        [void](Invoke-SetupProfile -Mode $pm)
                        [void](Start-PbGui)
                    }
                } catch {
                    Write-Log ('pb-reload failed: ' + $_.Exception.Message)
                }
            }
            $quitFlag = Join-Path $script:StateDir 'quit.flag'
            if (Test-Path -LiteralPath $quitFlag) {
                Remove-Item -LiteralPath $quitFlag -Force -ErrorAction SilentlyContinue
                $script:exitRequested = $true
            }
            $restartFlag = Join-Path $script:StateDir 'restart.flag'
            if (Test-Path -LiteralPath $restartFlag) {
                Remove-Item -LiteralPath $restartFlag -Force -ErrorAction SilentlyContinue
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $cmd = "Start-Sleep -Seconds 2; & '" + ($PSCommandPath -replace "'", "''") + "'"
                Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-Command', $cmd) -WindowStyle Hidden
                Stop-Controller
                return
            }
            if ($script:exitRequested) {
                Stop-Controller
                return
            }

            # Every 3s: adapter state update + optional game guard (no WMI)
            if ($now -ge $script:lastAdapterGuardCheck) {
                $script:lastAdapterGuardCheck = $now.AddSeconds(3)
                $adNow = Test-TunAdapter
                if ($adNow -ne [bool]$script:ModeCtx.tun_adapter) {
                    $script:ModeCtx.tun_adapter = $adNow
                    Save-ModeState
                }
                $modesCfg = Read-Modes
                if ([bool]$modesCfg.game_guard.enabled) {
                    $watchNames = @($modesCfg.game_guard.processes | ForEach-Object { ([string]$_ -replace '\.exe$', '').Trim() } | Where-Object { $_ })
                    $runningNames = @()
                    if ($watchNames.Count -gt 0) {
                        $runningNames = @(Get-Process -Name $watchNames -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName + '.exe' })
                    }
                    $guardRes = Step-GameGuard -GuardState $script:GuardState -CurrentMode ([string]$script:ModeCtx.mode) -GuardConfig $modesCfg.game_guard -RunningProcessNames $runningNames -Now $now
                    if ($guardRes.Action -eq 'switch_game') {
                        Write-Log ("game-guard: trigger $($guardRes.Trigger) -> game")
                        $script:ModeCtx.auto = $guardRes.Auto
                        $script:ModeCtx.suggest_restore = ''
                        Show-TrayInfo "检测到 $($guardRes.Trigger) 运行，已自动切换至游戏模式"
                        [void](Request-ModeSwitch -To 'game' -Source 'guard')
                        return
                    } elseif ($guardRes.Action -eq 'notify_restore') {
                        if ($script:ModeCtx.suggest_restore -ne 'tun') {
                            $script:ModeCtx.suggest_restore = 'tun'
                            Save-ModeState
                            Show-TrayInfo '游戏已退出，可切回全域 TUN'
                        }
                    } elseif ($guardRes.Action -eq 'switch_tun') {
                        Write-Log 'game-guard: game exited, auto restoring tun'
                        $script:ModeCtx.auto = $null
                        $script:ModeCtx.suggest_restore = ''
                        Show-TrayInfo '游戏已退出，正在自动切回全域 TUN'
                        [void](Request-ModeSwitch -To 'tun' -Source 'guard')
                        return
                    }
                }
            }

            # Lightweight health check: process every 2s (no WMI), port listen every 5s
            if ($now -ge $script:lastProcCheck) {
                $script:lastProcCheck = $now.AddSeconds(2)
                $checkPort = ($now -ge $script:lastPortCheck)
                if ($checkPort) { $script:lastPortCheck = $now.AddSeconds(5) }
                $running = Test-CoreRunning -CheckPort:$checkPort

                if ([string]$script:ModeCtx.mode -eq 'tun' -and [bool]$script:Routing.enabled -and -not $running -and -not $script:applying) {
                    $cutoff = $now.AddMinutes(-5)
                    $script:tunRestartTimes = @($script:tunRestartTimes | Where-Object { $_ -gt $cutoff })
                    if ($script:tunRestartTimes.Count -ge 2) {
                        Rollback-ToPerApp -Reason 'TUN 内核反复退出'
                        return
                    }
                    Write-Log 'TUN core unhealthy, attempting helper restart'
                    $script:tunRestartTimes += $now
                    $hr = Invoke-TunHelper -Action 'restart' -TimeoutSec 40
                    if ($hr.timeout) {
                        End-TunTask
                        Rollback-ToPerApp -Reason 'TUN 重拉超时'
                        return
                    }
                    if (-not $hr.ok) {
                        Rollback-ToPerApp -Reason ("TUN 重拉失败: " + $hr.error)
                        return
                    }
                    $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
                    Set-Status 'running' ("全域 TUN 运行中 · PerAppTun · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
                    Save-ModeState
                } elseif ([string]$script:ModeCtx.mode -ne 'tun') {
                    if ($script:Routing.enabled -and $script:Status.state -eq 'running' -and -not $running) {
                        Set-Status 'error' '本地内核已退出，准备自动重启'
                        $script:retryAt = $now.AddSeconds(3)
                    }
                    if ($script:Routing.enabled -and -not $running -and -not $script:applying -and $script:configValid -and $now -ge $script:retryAt) {
                        $script:retryAt = $now.AddSeconds(8)
                        Apply-Routing
                    }
                    if (-not $script:Routing.enabled -and $running) {
                        Stop-Core
                        Set-Status 'stopped' '已关闭（需要代理的程序将无法联网）'
                    }
                }
            }

            # ProxyBridge watchdog every 15s (v2.3: pure = zero driver; never auto-start PB in pure/tun)
            $curWMode = [string]$script:ModeCtx.mode
            if ($now -ge $script:lastPbCheck -and ([bool]$script:Routing.enabled -or $curWMode -eq 'tun' -or $curWMode -eq 'pure')) {
                $script:lastPbCheck = $now.AddSeconds(15)
                $pbProcs = @(Get-PbClientProcess)
                $pbGuiRunning = ($pbProcs.Count -gt 0)
                $relayOk = $false
                if ($pbGuiRunning) {
                    $svcProc = Get-Process -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
                    if ($svcProc) {
                        $relay = Get-NetTCPConnection -State Listen -LocalPort 34010 -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -eq $svcProc.Id }
                        $relayOk = [bool]$relay
                    }
                }
                $pbAct = Get-PbWatchdogAction -Mode $curWMode -PbExeExists (Test-Path -LiteralPath $script:ProxyBridgeExe) -PbGuiRunning $pbGuiRunning -RelayOk $relayOk -GraceOk ($now -ge $script:pbGraceUntil) -RestartAllowed ($now -ge $script:lastPbRestart)
                if ($pbAct -eq 'kill_stray') {
                    Write-Log ("mode=$curWMode : killing stray ProxyBridge client")
                    Stop-PbGui
                    Save-ModeState
                } elseif ($pbAct -eq 'start_gui' -and [bool]$script:Routing.enabled) {
                    Write-Log 'ProxyBridge client not running, starting hidden'
                    [void](Start-PbGui)
                    Save-ModeState
                } elseif ($pbAct -eq 'restart_gui' -and [bool]$script:Routing.enabled) {
                    Write-Log 'ProxyBridge relay port 34010 not listening, restarting client'
                    Stop-PbGui
                    $script:lastPbRestart = $now.AddSeconds(45)
                    Start-Sleep -Milliseconds 200
                    [void](Start-PbGui)
                    Save-ModeState
                } elseif ($pbGuiRunning -and ($curWMode -eq 'perapp' -or $curWMode -eq 'game')) {
                    [void](Hide-PbTrayIcon)
                }

                # pure mode extra guard: ProxyBridgeSvc must stay Manual + Stopped. If something
                # re-enabled/started it, heal through elevated helper `bare` under explicit transition state.
                if ($curWMode -eq 'pure' -and (-not $script:ModeCtx.in_transition) -and ([string]$script:ModeCtx.phase -eq 'idle')) {
                    $snapPure = [PSCustomObject]@{
                        UserCoreRunning = (Test-CoreRunning)
                        TunCoreRunning  = ((Test-TunAdapter) -and ((Get-TunCorePid) -gt 0))
                        PbSvcStatus     = (Get-PbServiceState)
                        PbSvcStartType  = (Get-PbServiceStartType)
                        PbGuiRunning    = Test-PbClientRunning
                        TunAdapter      = (Test-TunAdapter)
                        PbProfileMode   = 'pure'
                    }
                    $invPure = Test-ModeInvariant -Mode 'pure' -Snapshot $snapPure
                    if (-not $invPure.Ok) {
                        Write-Log ('pure watchdog: purity violation [' + (@($invPure.Violations) -join '; ') + '], invoking helper bare self-heal')
                        $script:ModeCtx.in_transition = $true
                        $script:ModeCtx.phase = 'healing'
                        $script:ModeCtx.target = 'pure'
                        $script:ModeCtx.step = '正在修复游戏·零驱动纯净状态…'
                        try {
                            Save-ModeState
                            Update-Tray
                            $hrHeal = Invoke-TunHelper -Action 'bare' -TimeoutSec 20 -TargetMode 'pure'
                            if ($hrHeal.timeout) { End-TunTask }
                            if (-not $hrHeal.ok) { Write-Log ('pure self-heal bare failed: ' + $hrHeal.error) }
                            else { Write-Log 'pure self-heal bare ok' }
                        } catch {
                            Write-Log ('pure self-heal error: ' + $_.Exception.Message)
                        } finally {
                            $script:ModeCtx.in_transition = $false
                            $script:ModeCtx.phase = 'idle'
                            $script:ModeCtx.target = ''
                            $script:ModeCtx.step = ''
                            Save-ModeState
                            Update-Tray
                        }
                    }
                }
            }

            if ($now -ge $script:lastLogTrim) {
                $script:lastLogTrim = $now.AddMinutes(10)
                Trim-CoreLog
            }
        } catch {
            Write-Log ('timer: ' + $_.Exception.Message)
        }
    })
    $script:Timer.Start()

    $script:AppCtx = New-Object System.Windows.Forms.ApplicationContext
    [System.Windows.Forms.Application]::Run($script:AppCtx)
} catch {
    Write-Log ('FATAL: ' + $_.Exception.Message + ' | ' + $_.ScriptStackTrace)
    try { if ($script:Notify) { $script:Notify.Visible = $false } } catch { }
    try { Remove-Item -LiteralPath $script:ControllerPidPath -Force -ErrorAction SilentlyContinue } catch { }
} finally {
    try { if ($script:Notify) { $script:Notify.Visible = $false; $script:Notify.Dispose() } } catch { }
    try { Dispose-TrayIcons } catch { }
    try { if ($mutex) { $mutex.ReleaseMutex() } } catch { }
}
