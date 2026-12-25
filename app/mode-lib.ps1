# Pure state-machine and environment resolution helpers for PerAppProxy v2.3.
# Dot-sourced by controller.ps1, setup-user.ps1, open-ui.ps1, and offline tests.
# v2.3: 4 mutually-exclusive modes (perapp | tun | game | pure).

function Resolve-Python {
    param([switch]$Windowed)
    $exe = if ($Windowed) { 'pythonw.exe' } else { 'python.exe' }
    $appRoot = Split-Path -Parent $PSScriptRoot
    if ($appRoot) {
        $bundled = [IO.Path]::Combine($appRoot, 'runtime\python', $exe)
        if ([IO.File]::Exists($bundled)) { return $bundled }
    }
    if ($env:LOCALAPPDATA) {
        $candidate = [IO.Path]::Combine($env:LOCALAPPDATA, 'Programs\Python\Python312', $exe)
        if ([IO.File]::Exists($candidate)) { return $candidate }
    }
    $cmd = Get-Command $exe -All -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -and ($_.Source -notmatch 'WindowsApps') -and ([IO.File]::Exists($_.Source)) } |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "找不到 $exe（runtime\python\$exe 缺失且系统未安装 Python）"
}

function Get-TransitionPlan {
    param(
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$From,
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$To
    )
    if ($From -eq $To) { return ,@() }
    $gameLike = @('perapp', 'game')
    if (($gameLike -contains $From) -and ($gameLike -contains $To)) {
        return ,@('WritePbProfile', 'RestartPbGui', 'VerifyPb')
    }
    if (($From -ne 'tun' -and $From -ne 'pure') -and $To -eq 'tun') {
        return ,@('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelperStart', 'VerifyTun')
    }
    if ($To -eq 'pure') {
        return ,@('PrecheckHelper', 'StopPbGui', 'InvokeHelperBare', 'WritePbProfile', 'StartUserCore', 'VerifyPure')
    }
    if ($From -eq 'pure' -and ($gameLike -contains $To)) {
        return ,@('PrecheckHelper', 'InvokeHelperRestore', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyPb')
    }
    if ($From -eq 'pure' -and $To -eq 'tun') {
        return ,@('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelperStart', 'VerifyTun')
    }
    # tun -> perapp | game
    return ,@('InvokeHelperStop', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyNoTun')
}

function Get-SnapPropValue {
    param($Snapshot, [string]$Name)
    if ($null -eq $Snapshot) { return $null }
    if ($Snapshot -is [System.Collections.IDictionary]) {
        if ($Snapshot.Contains($Name)) { return $Snapshot[$Name] }
        return $null
    }
    $p = $Snapshot.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Test-ModeInvariant {
    param(
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$Mode,
        [Parameter(Mandatory)]$Snapshot
    )
    $violations = New-Object 'System.Collections.Generic.List[string]'

    $userCore = [bool]$Snapshot.UserCoreRunning
    $tunCore = [bool]$Snapshot.TunCoreRunning
    $pbSvc = [string]$Snapshot.PbSvcStatus
    $pbGui = [bool]$Snapshot.PbGuiRunning
    $tunAd = [bool]$Snapshot.TunAdapter
    $pbProfile = [string]$Snapshot.PbProfileMode
    $pbStart = [string](Get-SnapPropValue -Snapshot $Snapshot -Name 'PbSvcStartType')

    # I1: at most one sing-box core alive
    if ($userCore -and $tunCore) {
        $violations.Add('I1: both user core and TUN core are running')
    }

    # I2: TUN core alive implies ProxyBridge svc stopped and no GUI
    if ($tunCore -and ($pbSvc -eq 'Running' -or $pbGui)) {
        $violations.Add('I2: ProxyBridge layer active while TUN core is running')
    }

    # I3: game purity
    if ($Mode -eq 'game') {
        if ($tunCore) {
            $violations.Add('I3: TUN core running in game mode')
        }
        if ($tunAd) {
            $violations.Add('I3: PerAppTun adapter residue present in game mode')
        }
        if ($pbProfile -and ($pbProfile -ne 'game')) {
            $violations.Add("I3: ProxyBridge profile mode is '$pbProfile', expected 'game'")
        }
    }

    # I4: pure (zero driver / zero WFP) purity
    if ($Mode -eq 'pure') {
        if ($tunCore) {
            $violations.Add('I4: TUN core running in pure mode')
        }
        if ($tunAd) {
            $violations.Add('I4: PerAppTun adapter residue present in pure mode')
        }
        if ($pbGui) {
            $violations.Add('I4: ProxyBridge GUI running in pure mode')
        }
        if ($pbSvc -eq 'Running') {
            $violations.Add('I4: ProxyBridgeSvc Running in pure mode')
        }
        if ($pbStart -eq 'Automatic') {
            $violations.Add('I4: ProxyBridgeSvc startup type is Automatic in pure mode')
        }
    }

    return [PSCustomObject]@{
        Ok         = ($violations.Count -eq 0)
        Violations = @($violations)
    }
}

function Test-BootAnomaly {
    param(
        [string]$TargetMode = 'perapp',
        $Signals
    )
    # Pure evaluator used by controller.ps1 on its first boot scan. It ONLY returns
    # reasons; helper `recover` performs the actual cleanup. If no anomaly is found
    # the controller must not call recover at all.
    if ([string]::IsNullOrWhiteSpace($TargetMode)) { $TargetMode = 'perapp' }
    if (@('perapp', 'tun', 'game', 'pure') -notcontains $TargetMode) { $TargetMode = 'perapp' }
    $reasons = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $Signals) {
        return [PSCustomObject]@{ Anomaly = $false; Reasons = @() }
    }
    $tunAd = [bool](Get-SnapPropValue -Snapshot $Signals -Name 'TunAdapterPresent')
    $pnpAny = 0
    $vPnpAny = Get-SnapPropValue -Snapshot $Signals -Name 'PnpWintunCount'
    if ($null -ne $vPnpAny) { $pnpAny = [int]$vPnpAny }
    $pnpGhost = 0
    $vPnpGhost = Get-SnapPropValue -Snapshot $Signals -Name 'PnpWintunGhostCount'
    if ($null -ne $vPnpGhost) { $pnpGhost = [int]$vPnpGhost }
    $elevCore = [bool](Get-SnapPropValue -Snapshot $Signals -Name 'ElevatedCoreRunning')
    $pbStatus = [string](Get-SnapPropValue -Snapshot $Signals -Name 'PbSvcStatus')
    $pbStart = [string](Get-SnapPropValue -Snapshot $Signals -Name 'PbSvcStartType')
    $phase = [string](Get-SnapPropValue -Snapshot $Signals -Name 'ModeStatePhase')

    if ($TargetMode -ne 'tun') {
        if ($tunAd) { $reasons.Add('orphan_tun_adapter') }
        if ($pnpAny -gt 0) { $reasons.Add('wintun_pnp_residue') }
    } elseif ($pnpGhost -gt 0) {
        $reasons.Add('wintun_pnp_ghost')
    }
    if ($elevCore -and ($TargetMode -ne 'tun' -or (-not $tunAd))) {
        $reasons.Add('zombie_tun_core')
    }
    if (($TargetMode -eq 'perapp' -or $TargetMode -eq 'game') -and (($pbStatus -eq 'Stopped' -or $pbStatus -eq 'StopPending') -or $pbStart -eq 'Manual')) {
        $reasons.Add('proxybridge_service_stuck')
    }
    if ($phase -and ($phase -ne 'idle')) {
        $reasons.Add('interrupted_transition')
    }
    return [PSCustomObject]@{
        Anomaly = ($reasons.Count -gt 0)
        Reasons = @($reasons.ToArray())
    }
}

function Get-PbWatchdogAction {
    param(
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$Mode,
        [bool]$PbExeExists = $true,
        [bool]$PbGuiRunning = $false,
        [bool]$RelayOk = $false,
        [bool]$GraceOk = $false,
        [bool]$RestartAllowed = $false
    )
    # Pure decision helper for the ProxyBridge watchdog in controller.ps1.
    # tun / pure: never start ProxyBridge.exe or the service; kill stray GUI only.
    # perapp / game: keep GUI alive and restart when relay is down after grace.
    if ($Mode -eq 'tun' -or $Mode -eq 'pure') {
        if ($PbGuiRunning) { return 'kill_stray' }
        return 'none'
    }
    if (-not $PbExeExists) { return 'none' }
    if (-not $PbGuiRunning) { return 'start_gui' }
    if ($GraceOk -and $RestartAllowed -and (-not $RelayOk)) { return 'restart_gui' }
    return 'none'
}

function Test-ModePrecheck {
    param($Pre)
    if ($null -eq $Pre) {
        return [PSCustomObject]@{ Ok = $true; Error = '' }
    }
    if ($Pre -is [bool]) {
        return [PSCustomObject]@{ Ok = $Pre; Error = '预检失败' }
    }
    $ok = $true
    $err = '预检失败'
    if ($Pre -is [hashtable]) {
        if ($Pre.ContainsKey('Ok')) { $ok = [bool]$Pre['Ok'] }
        if ($Pre.ContainsKey('Error') -and $Pre['Error']) { $err = [string]$Pre['Error'] }
    } else {
        $okProp = $Pre.PSObject.Properties['Ok']
        $errProp = $Pre.PSObject.Properties['Error']
        if ($null -ne $okProp) { $ok = [bool]$okProp.Value }
        if ($null -ne $errProp -and $errProp.Value) { $err = [string]$errProp.Value }
    }
    return [PSCustomObject]@{ Ok = $ok; Error = $err }
}

function Invoke-ModeOp {
    param(
        [Parameter(Mandatory)][hashtable]$Ops,
        [Parameter(Mandatory)][string]$Name,
        [object[]]$OpArgs = @()
    )
    if ($Ops.ContainsKey($Name) -and $null -ne $Ops[$Name]) {
        return (& $Ops[$Name] @OpArgs)
    }
    return $null
}

function Notify-ModeState {
    param(
        [Parameter(Mandatory)][hashtable]$Ops,
        [Parameter(Mandatory)][hashtable]$Context
    )
    if ($Ops.ContainsKey('OnStateChange') -and $null -ne $Ops['OnStateChange']) {
        try { & $Ops['OnStateChange'] $Context } catch { }
    }
}

function Invoke-ModeTransition {
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$To,
        [Parameter(Mandatory)][hashtable]$Ops,
        [string]$ReqId = '',
        [string]$Source = 'manual',
        [int]$TunStartTimeoutSec = 40,
        [int]$TunStopTimeoutSec = 25,
        [int]$PureTimeoutSec = 25
    )
    if ([bool]$Context.in_transition -or ([string]$Context.phase -ne 'idle')) {
        $Context.last_error = 'busy'
        Notify-ModeState -Ops $Ops -Context $Context
        return [PSCustomObject]@{
            Ok             = $false
            Mode           = [string]$Context.mode
            RolledBack     = $false
            Busy           = $true
            AdapterResidue = $false
            Error          = 'busy'
            Invariant      = $null
        }
    }

    $from = [string]$Context.mode
    if (-not $from) { $from = 'perapp' }

    if ($from -eq $To) {
        if ($ReqId) { $Context.req_id = $ReqId }
        $Context.last_error = ''
        $Context.rolled_back = $false
        $Context.phase = 'idle'
        $Context.target = ''
        $Context.step = ''
        if ($Source -ne 'guard') {
            $Context.manual_override = $true
            $Context.auto = $null
            $Context.suggest_restore = ''
        }
        Notify-ModeState -Ops $Ops -Context $Context
        $invSame = $null
        $snapSame = Invoke-ModeOp -Ops $Ops -Name 'GetSnapshot'
        if ($null -ne $snapSame) {
            $invSame = Test-ModeInvariant -Mode $from -Snapshot $snapSame
        }
        return [PSCustomObject]@{
            Ok             = $true
            Mode           = $from
            RolledBack     = $false
            Busy           = $false
            AdapterResidue = $false
            Error          = ''
            Invariant      = $invSame
        }
    }

    $Context.in_transition = $true
    $Context.phase = 'switching'
    $Context.target = $To
    $Context.step = 'preparing'
    $Context.req_id = $ReqId
    $Context.rolled_back = $false
    $Context.last_error = ''
    if ($Source -ne 'guard') {
        $Context.manual_override = $true
        $Context.auto = $null
        $Context.suggest_restore = ''
    }
    Notify-ModeState -Ops $Ops -Context $Context

    $adapterResidue = $false
    $errMsg = ''
    $rolledBack = $false

    try {
        if (($from -ne 'tun' -and $from -ne 'pure') -and ($To -ne 'tun' -and $To -ne 'pure')) {
            # perapp <-> game (no core restart)
            $Context.step = "正在写入 $To 规则…"
            Notify-ModeState -Ops $Ops -Context $Context
            $wp = Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @($To)
            if ($null -ne $wp -and ($wp -is [bool]) -and (-not $wp)) {
                throw "写入 $To profile 失败"
            }

            $Context.step = '正在重启 ProxyBridge 规则引擎…'
            Notify-ModeState -Ops $Ops -Context $Context
            if ($Ops.ContainsKey('RestartPbGui') -and $null -ne $Ops['RestartPbGui']) {
                $rp = Invoke-ModeOp -Ops $Ops -Name 'RestartPbGui'
                if ($null -ne $rp -and ($rp -is [bool]) -and (-not $rp)) {
                    throw '重启 ProxyBridge GUI 失败'
                }
            } else {
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopPbGui')
                [void](Invoke-ModeOp -Ops $Ops -Name 'StartPbGui')
            }

            $Context.step = '正在校验 ProxyBridge 状态…'
            Notify-ModeState -Ops $Ops -Context $Context
            $vp = Invoke-ModeOp -Ops $Ops -Name 'VerifyPb'
            if ($null -ne $vp -and ($vp -is [bool]) -and (-not $vp)) {
                throw 'ProxyBridge 状态校验失败'
            }

            $Context.mode = $To
            $Context.phase = 'idle'
            $Context.target = ''
            $Context.step = ''
            $Context.last_error = ''
        } elseif (($from -ne 'tun' -and $from -ne 'pure') -and $To -eq 'tun') {
            # perapp/game -> tun
            $Context.step = '正在预检 TUN 配置与提权助手…'
            Notify-ModeState -Ops $Ops -Context $Context
            $pre = Invoke-ModeOp -Ops $Ops -Name 'PrecheckTun' -OpArgs @($from)
            $preOut = Test-ModePrecheck -Pre $pre
            if (-not $preOut.Ok) {
                $errMsg = $preOut.Error
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = $errMsg
                $Context.rolled_back = $false
                Notify-ModeState -Ops $Ops -Context $Context
                return [PSCustomObject]@{
                    Ok             = $false
                    Mode           = $from
                    RolledBack     = $false
                    Busy           = $false
                    AdapterResidue = $false
                    Error          = $errMsg
                    Invariant      = $null
                }
            }

            try {
                $Context.step = '正在停止 ProxyBridge GUI…'
                Notify-ModeState -Ops $Ops -Context $Context
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopPbGui')

                $Context.step = '正在停止用户态内核…'
                Notify-ModeState -Ops $Ops -Context $Context
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopUserCore')

                $Context.step = '提权助手启动 TUN…'
                Notify-ModeState -Ops $Ops -Context $Context
                $hr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('start', $TunStartTimeoutSec)
                if ($null -eq $hr) {
                    throw 'TUN 助手无返回结果'
                }
                if ($hr.timeout) {
                    [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    throw "TUN 助手启动超时 (${TunStartTimeoutSec}s)"
                }
                if (-not [bool]$hr.ok) {
                    $he = if ($hr.error) { [string]$hr.error } else { 'TUN 助手启动失败' }
                    throw $he
                }

                $Context.step = '正在校验全域 TUN 状态…'
                Notify-ModeState -Ops $Ops -Context $Context
                $vt = Invoke-ModeOp -Ops $Ops -Name 'VerifyTun'
                if ($null -ne $vt -and ($vt -is [bool]) -and (-not $vt)) {
                    throw '全域 TUN 校验失败'
                }

                $Context.mode = 'tun'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = ''
                $Context.tun_adapter = $true
            } catch {
                $errMsg = $_.Exception.Message
                $Context.phase = 'rolling_back'
                $Context.step = '切换失败，正在回滚到分应用模式…'
                $Context.last_error = $errMsg
                Notify-ModeState -Ops $Ops -Context $Context

                try {
                    $rbRes = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('stop', 15)
                    if ($null -ne $rbRes -and $rbRes.timeout) {
                        [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    } elseif ($null -ne $rbRes -and $rbRes.adapter_residue) {
                        $adapterResidue = $true
                    }
                } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @('perapp')) } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartUserCore') } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartPbGui') } catch { }

                $rolledBack = $true
                $Context.mode = 'perapp'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.rolled_back = $true
                $Context.last_error = $errMsg
                $Context.tun_adapter = $adapterResidue
            }
        } elseif ($from -eq 'tun' -and ($To -eq 'perapp' -or $To -eq 'game')) {
            # tun -> perapp | game
            $Context.step = '正在停止全域 TUN 并恢复 ProxyBridge 服务…'
            Notify-ModeState -Ops $Ops -Context $Context
            $stopErr = ''
            $sr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('stop', $TunStopTimeoutSec)
            if ($null -ne $sr -and $sr.timeout) {
                [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                $sr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('stop', 15)
                if ($null -ne $sr -and $sr.timeout) {
                    [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    $stopErr = 'TUN 助手停止超时'
                }
            }
            if ($null -ne $sr) {
                if ($sr.adapter_residue) { $adapterResidue = $true }
                if (-not [bool]$sr.ok -and -not $stopErr) {
                    $stopErr = if ($sr.error) { [string]$sr.error } else { 'TUN 助手停止返回失败' }
                }
            } else {
                $stopErr = 'TUN 助手 stop 无返回'
            }

            $Context.step = "正在写入 $To 规则…"
            Notify-ModeState -Ops $Ops -Context $Context
            [void](Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @($To))

            $Context.step = '正在启动用户态内核…'
            Notify-ModeState -Ops $Ops -Context $Context
            [void](Invoke-ModeOp -Ops $Ops -Name 'StartUserCore')

            $Context.step = '正在启动 ProxyBridge GUI…'
            Notify-ModeState -Ops $Ops -Context $Context
            [void](Invoke-ModeOp -Ops $Ops -Name 'StartPbGui')

            $Context.mode = $To
            $Context.phase = 'idle'
            $Context.target = ''
            $Context.step = ''
            $Context.tun_adapter = $adapterResidue
            if ($adapterResidue) {
                $errMsg = '检测到 PerAppTun 虚拟网卡残留'
                $Context.last_error = $errMsg
            } elseif ($stopErr) {
                $errMsg = $stopErr
                $Context.last_error = $errMsg
            } else {
                $Context.last_error = ''
            }
        } elseif ($To -eq 'pure') {
            # perapp/game/tun -> pure (游戏·零驱动): stop PB GUI, helper bare cleans TUN/Wintun + stops ProxyBridge layer
            $Context.step = '正在预检提权助手…'
            Notify-ModeState -Ops $Ops -Context $Context
            $pre = Invoke-ModeOp -Ops $Ops -Name 'PrecheckHelper' -OpArgs @($from)
            $preOut = Test-ModePrecheck -Pre $pre
            if (-not $preOut.Ok) {
                $errMsg = $preOut.Error
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = $errMsg
                $Context.rolled_back = $false
                Notify-ModeState -Ops $Ops -Context $Context
                return [PSCustomObject]@{
                    Ok             = $false
                    Mode           = $from
                    RolledBack     = $false
                    Busy           = $false
                    AdapterResidue = $false
                    Error          = $errMsg
                    Invariant      = $null
                }
            }

            try {
                $Context.step = '正在停止 ProxyBridge GUI…'
                Notify-ModeState -Ops $Ops -Context $Context
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopPbGui')

                $Context.step = '提权助手清理虚拟网卡与代理驱动…'
                Notify-ModeState -Ops $Ops -Context $Context
                $hr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('bare', $PureTimeoutSec)
                if ($null -eq $hr) {
                    throw '提权助手 bare 无返回结果'
                }
                if ($hr.timeout) {
                    [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    throw "提权助手 bare 超时 (${PureTimeoutSec}s)"
                }
                if (-not [bool]$hr.ok) {
                    $he = if ($hr.error) { [string]$hr.error } else { '提权助手 bare 失败' }
                    throw $he
                }

                $Context.step = '正在写入游戏·零驱动规则…'
                Notify-ModeState -Ops $Ops -Context $Context
                $wp = Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @('pure')
                if ($null -ne $wp -and ($wp -is [bool]) -and (-not $wp)) {
                    throw '写入 pure profile 失败'
                }

                $Context.step = '正在启动纯用户态内核（无驱动）…'
                Notify-ModeState -Ops $Ops -Context $Context
                $sc = Invoke-ModeOp -Ops $Ops -Name 'StartUserCore'
                if ($null -ne $sc -and ($sc -is [bool]) -and (-not $sc)) {
                    throw '启动用户态内核失败'
                }

                $Context.step = '正在校验零驱动纯净状态…'
                Notify-ModeState -Ops $Ops -Context $Context
                $vp = Invoke-ModeOp -Ops $Ops -Name 'VerifyPure'
                if ($null -ne $vp -and ($vp -is [bool]) -and (-not $vp)) {
                    throw '零驱动纯净状态校验失败'
                }

                $Context.mode = 'pure'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = ''
                $Context.tun_adapter = $false
            } catch {
                $errMsg = $_.Exception.Message
                $Context.phase = 'rolling_back'
                $Context.step = '切换失败，正在回滚到分应用模式…'
                $Context.last_error = $errMsg
                Notify-ModeState -Ops $Ops -Context $Context

                try {
                    $rbRes = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('stop', 15)
                    if ($null -ne $rbRes -and $rbRes.timeout) {
                        [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    } elseif ($null -ne $rbRes -and $rbRes.adapter_residue) {
                        $adapterResidue = $true
                    }
                } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @('perapp')) } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartUserCore') } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartPbGui') } catch { }

                $rolledBack = $true
                $Context.mode = 'perapp'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.rolled_back = $true
                $Context.last_error = $errMsg
                $Context.tun_adapter = $adapterResidue
            }
        } elseif ($from -eq 'pure' -and ($To -eq 'perapp' -or $To -eq 'game')) {
            # pure -> perapp | game: helper restore cleanly returns ProxyBridgeSvc Automatic+Running
            $Context.step = '正在预检提权助手…'
            Notify-ModeState -Ops $Ops -Context $Context
            $pre = Invoke-ModeOp -Ops $Ops -Name 'PrecheckHelper' -OpArgs @($from)
            $preOut = Test-ModePrecheck -Pre $pre
            if (-not $preOut.Ok) {
                $errMsg = $preOut.Error
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = $errMsg
                $Context.rolled_back = $false
                Notify-ModeState -Ops $Ops -Context $Context
                return [PSCustomObject]@{
                    Ok             = $false
                    Mode           = $from
                    RolledBack     = $false
                    Busy           = $false
                    AdapterResidue = $false
                    Error          = $errMsg
                    Invariant      = $null
                }
            }

            try {
                $Context.step = '提权助手恢复 ProxyBridge 服务…'
                Notify-ModeState -Ops $Ops -Context $Context
                $hr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('restore', $PureTimeoutSec)
                if ($null -eq $hr) {
                    throw '提权助手 restore 无返回结果'
                }
                if ($hr.timeout) {
                    [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    throw "提权助手 restore 超时 (${PureTimeoutSec}s)"
                }
                if (-not [bool]$hr.ok) {
                    $he = if ($hr.error) { [string]$hr.error } else { '提权助手 restore 失败' }
                    throw $he
                }
                if ($hr.adapter_residue) {
                    $adapterResidue = $true
                    throw '检测到 PerAppTun 虚拟网卡残留'
                }

                $Context.step = "正在写入 $To 规则…"
                Notify-ModeState -Ops $Ops -Context $Context
                $wp = Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @($To)
                if ($null -ne $wp -and ($wp -is [bool]) -and (-not $wp)) {
                    throw "写入 $To profile 失败"
                }

                $Context.step = '正在启动用户态内核…'
                Notify-ModeState -Ops $Ops -Context $Context
                $sc = Invoke-ModeOp -Ops $Ops -Name 'StartUserCore'
                if ($null -ne $sc -and ($sc -is [bool]) -and (-not $sc)) {
                    throw '启动用户态内核失败'
                }

                $Context.step = '正在启动 ProxyBridge GUI…'
                Notify-ModeState -Ops $Ops -Context $Context
                $sp = Invoke-ModeOp -Ops $Ops -Name 'StartPbGui'
                if ($null -ne $sp -and ($sp -is [bool]) -and (-not $sp)) {
                    throw '启动 ProxyBridge GUI 失败'
                }

                $Context.step = '正在校验 ProxyBridge 状态…'
                Notify-ModeState -Ops $Ops -Context $Context
                $vp = Invoke-ModeOp -Ops $Ops -Name 'VerifyPb'
                if ($null -ne $vp -and ($vp -is [bool]) -and (-not $vp)) {
                    throw 'ProxyBridge 状态校验失败'
                }

                $Context.mode = $To
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = ''
                $Context.tun_adapter = $false
            } catch {
                $errMsg = $_.Exception.Message
                $Context.phase = 'rolling_back'
                $Context.step = '切换失败，正在回滚到游戏·零驱动模式…'
                $Context.last_error = $errMsg
                Notify-ModeState -Ops $Ops -Context $Context

                try {
                    $rbRes = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('bare', 20)
                    if ($null -ne $rbRes -and $rbRes.timeout) {
                        [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    } elseif ($null -ne $rbRes -and $rbRes.adapter_residue) {
                        $adapterResidue = $true
                    }
                } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StopPbGui') } catch { }

                $rolledBack = $true
                $Context.mode = 'pure'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.rolled_back = $true
                $Context.last_error = $errMsg
                $Context.tun_adapter = $adapterResidue
            }
        } elseif ($from -eq 'pure' -and $To -eq 'tun') {
            # pure -> tun: helper start handles stopping user core and ProxyBridge layer
            $Context.step = '正在预检 TUN 配置与提权助手…'
            Notify-ModeState -Ops $Ops -Context $Context
            $pre = Invoke-ModeOp -Ops $Ops -Name 'PrecheckTun' -OpArgs @($from)
            $preOut = Test-ModePrecheck -Pre $pre
            if (-not $preOut.Ok) {
                $errMsg = $preOut.Error
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = $errMsg
                $Context.rolled_back = $false
                Notify-ModeState -Ops $Ops -Context $Context
                return [PSCustomObject]@{
                    Ok             = $false
                    Mode           = $from
                    RolledBack     = $false
                    Busy           = $false
                    AdapterResidue = $false
                    Error          = $errMsg
                    Invariant      = $null
                }
            }

            try {
                $Context.step = '正在停止 ProxyBridge GUI…'
                Notify-ModeState -Ops $Ops -Context $Context
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopPbGui')

                $Context.step = '正在停止用户态内核…'
                Notify-ModeState -Ops $Ops -Context $Context
                [void](Invoke-ModeOp -Ops $Ops -Name 'StopUserCore')

                $Context.step = '提权助手启动 TUN…'
                Notify-ModeState -Ops $Ops -Context $Context
                $hr = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('start', $TunStartTimeoutSec)
                if ($null -eq $hr) {
                    throw 'TUN 助手无返回结果'
                }
                if ($hr.timeout) {
                    [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    throw "TUN 助手启动超时 (${TunStartTimeoutSec}s)"
                }
                if (-not [bool]$hr.ok) {
                    $he = if ($hr.error) { [string]$hr.error } else { 'TUN 助手启动失败' }
                    throw $he
                }

                $Context.step = '正在校验全域 TUN 状态…'
                Notify-ModeState -Ops $Ops -Context $Context
                $vt = Invoke-ModeOp -Ops $Ops -Name 'VerifyTun'
                if ($null -ne $vt -and ($vt -is [bool]) -and (-not $vt)) {
                    throw '全域 TUN 校验失败'
                }

                $Context.mode = 'tun'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.last_error = ''
                $Context.tun_adapter = $true
            } catch {
                $errMsg = $_.Exception.Message
                $Context.phase = 'rolling_back'
                $Context.step = '切换失败，正在回滚到分应用模式…'
                $Context.last_error = $errMsg
                Notify-ModeState -Ops $Ops -Context $Context

                try {
                    $rbRes = Invoke-ModeOp -Ops $Ops -Name 'InvokeHelper' -OpArgs @('stop', 15)
                    if ($null -ne $rbRes -and $rbRes.timeout) {
                        [void](Invoke-ModeOp -Ops $Ops -Name 'EndTask')
                    } elseif ($null -ne $rbRes -and $rbRes.adapter_residue) {
                        $adapterResidue = $true
                    }
                } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'WritePbProfile' -OpArgs @('perapp')) } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartUserCore') } catch { }
                try { [void](Invoke-ModeOp -Ops $Ops -Name 'StartPbGui') } catch { }

                $rolledBack = $true
                $Context.mode = 'perapp'
                $Context.phase = 'idle'
                $Context.target = ''
                $Context.step = ''
                $Context.rolled_back = $true
                $Context.last_error = $errMsg
                $Context.tun_adapter = $adapterResidue
            }
        } else {
            throw "unsupported transition: $from -> $To"
        }
    } catch {
        $errMsg = $_.Exception.Message
        $Context.phase = 'idle'
        $Context.target = ''
        $Context.step = ''
        $Context.last_error = $errMsg
    } finally {
        $Context.in_transition = $false
        Notify-ModeState -Ops $Ops -Context $Context
    }

    $inv = $null
    $snap = Invoke-ModeOp -Ops $Ops -Name 'GetSnapshot'
    if ($null -ne $snap) {
        $inv = Test-ModeInvariant -Mode ([string]$Context.mode) -Snapshot $snap
    }

    $ok = ([string]$Context.mode -eq $To) -and (-not $rolledBack) -and (-not $errMsg)
    return [PSCustomObject]@{
        Ok             = $ok
        Mode           = [string]$Context.mode
        RolledBack     = $rolledBack
        Busy           = $false
        AdapterResidue = $adapterResidue
        Error          = $errMsg
        Invariant      = $inv
    }
}

function Step-GameGuard {
    param(
        [Parameter(Mandatory)][hashtable]$GuardState,
        [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$CurrentMode,
        [Parameter(Mandatory)]$GuardConfig,
        [string[]]$RunningProcessNames = @(),
        [datetime]$Now = (Get-Date)
    )
    if (-not [bool]$GuardConfig.enabled) {
        return [PSCustomObject]@{ Action = 'none'; Trigger = ''; Auto = $null; SuggestRestore = '' }
    }

    $watchSet = @{}
    foreach ($p in @($GuardConfig.processes)) {
        $nm = [string]$p
        if (-not $nm) { continue }
        $base = ($nm -replace '\.exe$', '').Trim().ToLowerInvariant()
        if ($base) { $watchSet[$base] = $nm }
    }

    $matched = ''
    foreach ($rn in @($RunningProcessNames)) {
        $rBase = ([string]$rn -replace '\.exe$', '').Trim().ToLowerInvariant()
        if ($rBase -and $watchSet.ContainsKey($rBase)) {
            $matched = $watchSet[$rBase]
            break
        }
    }

    if ($CurrentMode -eq 'tun' -and $matched) {
        $autoInfo = [ordered]@{
            from    = 'tun'
            trigger = $matched
            at      = $Now.ToString('o')
        }
        $GuardState.auto_triggered = $true
        $GuardState.manual_override = $false
        $GuardState.trigger = $matched
        $GuardState.empty_since = $null
        $GuardState.suggest_restore = ''
        return [PSCustomObject]@{
            Action         = 'switch_game'
            Trigger        = $matched
            Auto           = $autoInfo
            SuggestRestore = ''
        }
    }

    if ($CurrentMode -eq 'game' -and [bool]$GuardState.auto_triggered -and (-not [bool]$GuardState.manual_override)) {
        if ($matched) {
            $GuardState.empty_since = $null
            return [PSCustomObject]@{ Action = 'none'; Trigger = $matched; Auto = $null; SuggestRestore = '' }
        }
        if ($null -eq $GuardState.empty_since) {
            $GuardState.empty_since = $Now
            return [PSCustomObject]@{ Action = 'none'; Trigger = ''; Auto = $null; SuggestRestore = '' }
        }
        $grace = 60
        if ($null -ne $GuardConfig.exit_grace_sec) {
            $grace = [int]$GuardConfig.exit_grace_sec
        }
        $elapsed = ($Now - [datetime]$GuardState.empty_since).TotalSeconds
        if ($elapsed -ge $grace) {
            if ([string]$GuardConfig.restore -eq 'auto') {
                $GuardState.auto_triggered = $false
                $GuardState.empty_since = $null
                $GuardState.suggest_restore = ''
                return [PSCustomObject]@{ Action = 'switch_tun'; Trigger = ''; Auto = $null; SuggestRestore = '' }
            }
            $GuardState.suggest_restore = 'tun'
            return [PSCustomObject]@{ Action = 'notify_restore'; Trigger = ''; Auto = $null; SuggestRestore = 'tun' }
        }
    }

    return [PSCustomObject]@{ Action = 'none'; Trigger = ''; Auto = $null; SuggestRestore = '' }
}
