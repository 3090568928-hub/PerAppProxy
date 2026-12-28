# PerAppProxy v2.3 offline unit tests (PowerShell side).
# Covers:
#   - 4-mode state machine (plans, invariants, transitions, busy guard, rollback)
#   - ProxyBridge watchdog pure decision + boot anomaly evaluator + game guard
#   - ReparsePoint / symlink / junction path rejection
#   - recover self-heal (anomaly evaluation + cleanup/restore mock execution)
#   - TUN IPv6 anti-leak config whitelist validation (Test-TunConfig)
# Run:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_v23_ps.ps1
param([string]$AppRoot = '')
$ErrorActionPreference = 'Stop'
if (-not $AppRoot) { $AppRoot = Split-Path -Parent $PSScriptRoot }
. (Join-Path $AppRoot 'app\mode-lib.ps1')
. (Join-Path $AppRoot 'app\tun\tun-lib.ps1')

$script:PassCount = 0
$script:FailCount = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$script:Stopwatch = [Diagnostics.Stopwatch]::StartNew()
$script:StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

function Assert-True {
    param([bool]$Condition, [string]$Message = 'condition is false')
    if (-not $Condition) { throw $Message }
}
function Assert-Equal {
    param($Actual, $Expected, [string]$Label = 'value')
    if ([string]$Actual -ne [string]$Expected) {
        throw ("$Label expected '$Expected' got '$Actual'")
    }
}
function Assert-ArrayEqual {
    param($Actual, $Expected, [string]$Label = 'array')
    $a = @($Actual)
    $e = @($Expected)
    if ($a.Count -ne $e.Count) {
        throw ("$Label length expected $($e.Count) got $($a.Count) [$($a -join ',')]")
    }
    for ($i = 0; $i -lt $e.Count; $i++) {
        if ([string]$a[$i] -ne [string]$e[$i]) {
            throw ("$Label[$i] expected '$($e[$i])' got '$($a[$i])'")
        }
    }
}
function Test-Contains {
    param($List, [string]$Item, [string]$Label = 'list')
    foreach ($x in @($List)) {
        if ([string]$x -eq $Item) { return }
    }
    throw ("$Label missing '$Item' (got [$(@($List) -join ',')])")
}
function Run-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:PassCount++
        Write-Output ("PASS  " + $Name)
    } catch {
        $script:FailCount++
        $msg = $_.Exception.Message
        $script:Failures.Add($Name + ': ' + $msg)
        Write-Output ("FAIL  " + $Name + " :: " + $msg)
    }
}

# ------------------------------------------------------------------ mocks

function New-ModeCtx {
    param([string]$Mode = 'perapp')
    return @{
        mode            = $Mode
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
}

function New-MockSnapshot {
    param([string]$Mode)
    if ($Mode -eq 'tun') {
        return [PSCustomObject]@{
            UserCoreRunning = $false
            TunCoreRunning  = $true
            PbSvcStatus     = 'Stopped'
            PbSvcStartType  = 'Manual'
            PbGuiRunning    = $false
            TunAdapter      = $true
            PbProfileMode   = 'tun'
        }
    }
    if ($Mode -eq 'pure') {
        return [PSCustomObject]@{
            UserCoreRunning = $true
            TunCoreRunning  = $false
            PbSvcStatus     = 'Stopped'
            PbSvcStartType  = 'Manual'
            PbGuiRunning    = $false
            TunAdapter      = $false
            PbProfileMode   = 'pure'
        }
    }
    return [PSCustomObject]@{
        UserCoreRunning = $true
        TunCoreRunning  = $false
        PbSvcStatus     = 'Running'
        PbSvcStartType  = 'Automatic'
        PbGuiRunning    = $true
        TunAdapter      = $false
        PbProfileMode   = $Mode
    }
}

function Get-MockHelperResult {
    param($State, [string]$Action)
    $spec = $State['Helper_' + $Action]
    if (-not $spec) { $spec = 'ok' }
    if ($spec -eq 'timeout') {
        return [PSCustomObject]@{ ok = $false; timeout = $true; error = 'timeout'; adapter_residue = $false; core_pid = $null }
    }
    if ($spec -eq 'fail') {
        return [PSCustomObject]@{ ok = $false; timeout = $false; error = ($Action + ' failed'); adapter_residue = $false; core_pid = $null }
    }
    if ($spec -eq 'residue') {
        return [PSCustomObject]@{ ok = $true; timeout = $false; error = 'PerAppTun adapter residue detected'; adapter_residue = $true; core_pid = $null }
    }
    return [PSCustomObject]@{ ok = $true; timeout = $false; error = ''; adapter_residue = $false; core_pid = 1234 }
}

$script:MockState = $null
$script:RecoverState = $null

function New-ModeMock {
    param([string]$Mode = 'perapp')
    $state = @{
        Calls          = New-Object 'System.Collections.Generic.List[string]'
        Phases         = New-Object 'System.Collections.Generic.List[object]'
        Mode           = $Mode
        PrecheckTun    = 'ok'
        PrecheckHelper = 'ok'
        VerifyPure     = 'ok'
        VerifyPb       = 'ok'
        Helper_start   = 'ok'
        Helper_stop    = 'ok'
        Helper_bare    = 'ok'
        Helper_restore = 'ok'
    }
    $script:MockState = $state
    $ops = @{
        PrecheckTun    = {
            param($from)
            $s = $script:MockState
            $s.Calls.Add('PrecheckTun')
            if ($s.PrecheckTun -eq 'ok') { return [PSCustomObject]@{ Ok = $true; Error = '' } }
            return [PSCustomObject]@{ Ok = $false; Error = 'precheck-tun-failed' }
        }
        PrecheckHelper = {
            param($from)
            $s = $script:MockState
            $s.Calls.Add('PrecheckHelper')
            if ($s.PrecheckHelper -eq 'ok') { return [PSCustomObject]@{ Ok = $true; Error = '' } }
            return [PSCustomObject]@{ Ok = $false; Error = 'precheck-helper-failed' }
        }
        StopPbGui      = { $script:MockState.Calls.Add('StopPbGui') }
        StartPbGui     = { $script:MockState.Calls.Add('StartPbGui'); return $true }
        RestartPbGui   = { $script:MockState.Calls.Add('RestartPbGui'); return $true }
        VerifyPb       = { $s = $script:MockState; $s.Calls.Add('VerifyPb'); return ($s.VerifyPb -eq 'ok') }
        WritePbProfile = { param($m) $script:MockState.Calls.Add('WritePbProfile:' + $m); return $true }
        StopUserCore   = { $script:MockState.Calls.Add('StopUserCore') }
        StartUserCore  = { $script:MockState.Calls.Add('StartUserCore'); return $true }
        InvokeHelper   = {
            param($act, $timeoutSec)
            $s = $script:MockState
            $s.Calls.Add('InvokeHelper:' + $act)
            return (Get-MockHelperResult -State $s -Action $act)
        }
        EndTask        = { $script:MockState.Calls.Add('EndTask') }
        VerifyTun      = { $script:MockState.Calls.Add('VerifyTun'); return $true }
        VerifyPure     = { $s = $script:MockState; $s.Calls.Add('VerifyPure'); return ($s.VerifyPure -eq 'ok') }
        OnStateChange  = {
            param($ctx)
            $s = $script:MockState
            $s.Mode = [string]$ctx.mode
            $s.Phases.Add([PSCustomObject]@{
                Phase        = [string]$ctx.phase
                InTransition = [bool]$ctx.in_transition
                Step         = [string]$ctx.step
            })
        }
        GetSnapshot    = { $s = $script:MockState; $s.Calls.Add('GetSnapshot'); return (New-MockSnapshot -Mode ([string]$s.Mode)) }
    }
    return @{ Ops = $ops; State = $state }
}

function Get-CallIndex {
    param($Calls, [string]$Name)
    $arr = @($Calls)
    for ($i = 0; $i -lt $arr.Count; $i++) {
        if ([string]$arr[$i] -eq $Name) { return $i }
    }
    return -1
}
function Assert-CallOrder {
    param($Calls, [string[]]$Expected)
    $pos = -1
    foreach ($e in $Expected) {
        $idx = -1
        for ($i = 0; $i -lt @($Calls).Count; $i++) {
            if ($i -gt $pos -and [string]@($Calls)[$i] -eq $e) { $idx = $i; break }
        }
        if ($idx -lt 0) { throw ("call order missing '$e' after index $pos; calls=[$(@($Calls) -join ',')]") }
        $pos = $idx
    }
}

function New-Sig {
    param(
        [bool]$TunAdapterPresent = $false,
        [int]$PnpWintunCount = 0,
        [int]$PnpWintunGhostCount = 0,
        [bool]$ElevatedCoreRunning = $false,
        [string]$PbSvcStatus = 'Running',
        [string]$PbSvcStartType = 'Automatic',
        [string]$ModeStatePhase = 'idle'
    )
    return [PSCustomObject]@{
        TunAdapterPresent   = $TunAdapterPresent
        PnpWintunCount      = $PnpWintunCount
        PnpWintunGhostCount = $PnpWintunGhostCount
        ElevatedCoreRunning = $ElevatedCoreRunning
        PbSvcStatus         = $PbSvcStatus
        PbSvcStartType      = $PbSvcStartType
        ModeStatePhase      = $ModeStatePhase
    }
}

function New-RecoverMock {
    param(
        [bool]$StopResidue = $false,
        [bool]$RestoreOk = $true
    )
    $state = @{
        Calls = New-Object 'System.Collections.Generic.List[string]'
        Signals = New-Sig
        StopResidue = $StopResidue
        RestoreOk = $RestoreOk
    }
    $script:RecoverState = $state
    $ops = @{
        GetSignals         = { return $script:RecoverState.Signals }
        StopTunCore        = { $s = $script:RecoverState; $s.Calls.Add('StopTunCore'); return [PSCustomObject]@{ AdapterResidue = [bool]$s.StopResidue } }
        RestoreProxyBridge = { $s = $script:RecoverState; $s.Calls.Add('RestoreProxyBridge'); return [PSCustomObject]@{ Ok = [bool]$s.RestoreOk; Error = $(if ($s.RestoreOk) { '' } else { 'restore-failed' }) } }
    }
    return @{ Ops = $ops; State = $state }
}

# ------------------------------------------------------------------ 4-mode state machine

$transitionPlanCases = @(
    @{ From = 'perapp'; To = 'perapp'; Plan = @() },
    @{ From = 'perapp'; To = 'game'; Plan = @('WritePbProfile', 'RestartPbGui', 'VerifyPb') },
    @{ From = 'game'; To = 'perapp'; Plan = @('WritePbProfile', 'RestartPbGui', 'VerifyPb') },
    @{ From = 'perapp'; To = 'tun'; Plan = @('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelperStart', 'VerifyTun') },
    @{ From = 'game'; To = 'tun'; Plan = @('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelperStart', 'VerifyTun') },
    @{ From = 'tun'; To = 'perapp'; Plan = @('InvokeHelperStop', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyNoTun') },
    @{ From = 'tun'; To = 'game'; Plan = @('InvokeHelperStop', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyNoTun') },
    @{ From = 'perapp'; To = 'pure'; Plan = @('PrecheckHelper', 'StopPbGui', 'InvokeHelperBare', 'WritePbProfile', 'StartUserCore', 'VerifyPure') },
    @{ From = 'game'; To = 'pure'; Plan = @('PrecheckHelper', 'StopPbGui', 'InvokeHelperBare', 'WritePbProfile', 'StartUserCore', 'VerifyPure') },
    @{ From = 'tun'; To = 'pure'; Plan = @('PrecheckHelper', 'StopPbGui', 'InvokeHelperBare', 'WritePbProfile', 'StartUserCore', 'VerifyPure') },
    @{ From = 'pure'; To = 'perapp'; Plan = @('PrecheckHelper', 'InvokeHelperRestore', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyPb') },
    @{ From = 'pure'; To = 'game'; Plan = @('PrecheckHelper', 'InvokeHelperRestore', 'WritePbProfile', 'StartUserCore', 'StartPbGui', 'VerifyPb') },
    @{ From = 'pure'; To = 'tun'; Plan = @('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelperStart', 'VerifyTun') }
)
foreach ($c in $transitionPlanCases) {
    $case = $c
    Run-Case ("plan_{0}_{1}" -f $case.From, $case.To) {
        $actual = Get-TransitionPlan -From $case.From -To $case.To
        Assert-ArrayEqual -Actual $actual -Expected $case.Plan -Label ("plan $($case.From)->$($case.To)")
    }
}

Run-Case 'invariant_pure_clean_ok' {
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot (New-MockSnapshot -Mode 'pure')
    Assert-True $inv.Ok ("expected ok, violations: " + (@($inv.Violations) -join '; '))
}
Run-Case 'invariant_pure_tun_adapter_violation' {
    $snap = New-MockSnapshot -Mode 'pure'; $snap.TunAdapter = $true
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'pure + TunAdapter must violate'
    Test-Contains -List $inv.Violations -Item 'I4: PerAppTun adapter residue present in pure mode' -Label 'violations'
}
Run-Case 'invariant_pure_pbgui_violation' {
    $snap = New-MockSnapshot -Mode 'pure'; $snap.PbGuiRunning = $true
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'pure + PbGui must violate'
    Test-Contains -List $inv.Violations -Item 'I4: ProxyBridge GUI running in pure mode' -Label 'violations'
}
Run-Case 'invariant_pure_pbsvc_running_violation' {
    $snap = New-MockSnapshot -Mode 'pure'; $snap.PbSvcStatus = 'Running'
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'pure + svc Running must violate'
    Test-Contains -List $inv.Violations -Item 'I4: ProxyBridgeSvc Running in pure mode' -Label 'violations'
}
Run-Case 'invariant_pure_pbsvc_automatic_violation' {
    $snap = New-MockSnapshot -Mode 'pure'; $snap.PbSvcStartType = 'Automatic'
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'pure + Automatic must violate'
    Test-Contains -List $inv.Violations -Item 'I4: ProxyBridgeSvc startup type is Automatic in pure mode' -Label 'violations'
}
Run-Case 'invariant_pure_tuncore_violation' {
    $snap = New-MockSnapshot -Mode 'pure'; $snap.TunCoreRunning = $true
    $inv = Test-ModeInvariant -Mode 'pure' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'pure + TunCore must violate'
    Test-Contains -List $inv.Violations -Item 'I4: TUN core running in pure mode' -Label 'violations'
}
Run-Case 'invariant_game_residue_violations' {
    $snap = New-MockSnapshot -Mode 'game'; $snap.TunAdapter = $true; $snap.TunCoreRunning = $true; $snap.PbProfileMode = 'perapp'
    $inv = Test-ModeInvariant -Mode 'game' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'game residue must violate'
    Assert-True (@($inv.Violations).Count -ge 3) ("expected >=3 violations got " + (@($inv.Violations) -join '; '))
}
Run-Case 'invariant_both_cores_violation' {
    $snap = New-MockSnapshot -Mode 'tun'; $snap.UserCoreRunning = $true; $snap.TunCoreRunning = $true
    $inv = Test-ModeInvariant -Mode 'tun' -Snapshot $snap
    Assert-True (-not $inv.Ok) 'both cores must violate I1'
    Test-Contains -List $inv.Violations -Item 'I1: both user core and TUN core are running' -Label 'violations'
}
Run-Case 'invariant_perapp_clean_ok' {
    $inv = Test-ModeInvariant -Mode 'perapp' -Snapshot (New-MockSnapshot -Mode 'perapp')
    Assert-True $inv.Ok ('expected ok, got ' + (@($inv.Violations) -join '; '))
}

Run-Case 'transition_perapp_to_pure_ok' {
    $m = New-ModeMock -Mode 'perapp'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops -ReqId 'req-1' -Source 'ui'
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'pure' 'final mode'
    Assert-Equal $ctx.phase 'idle' 'ctx phase'
    Assert-True (-not $ctx.in_transition) 'ctx in_transition reset'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('PrecheckHelper', 'StopPbGui', 'InvokeHelper:bare', 'WritePbProfile:pure', 'StartUserCore', 'VerifyPure')
    Assert-Equal (Get-CallIndex $m.State.Calls 'StartPbGui') -1 'StartPbGui must not be called entering pure'
    Assert-Equal (Get-CallIndex $m.State.Calls 'WritePbProfile:perapp') -1 'no rollback profile write on success'
}
Run-Case 'transition_game_to_pure_ok' {
    $m = New-ModeMock -Mode 'game'
    $ctx = New-ModeCtx -Mode 'game'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'pure' 'final mode'
    Assert-Equal (Get-CallIndex $m.State.Calls 'StartPbGui') -1 'no StartPbGui'
    Test-Contains -List $m.State.Calls -Item 'InvokeHelper:bare' -Label 'calls'
}
Run-Case 'transition_tun_to_pure_ok' {
    $m = New-ModeMock -Mode 'tun'
    $ctx = New-ModeCtx -Mode 'tun'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'pure' 'final mode'
    Test-Contains -List $m.State.Calls -Item 'InvokeHelper:bare' -Label 'calls'
    Assert-Equal (Get-CallIndex $m.State.Calls 'InvokeHelper:stop') -1 'tun->pure uses bare not stop'
    Assert-Equal (Get-CallIndex $m.State.Calls 'StartPbGui') -1 'no StartPbGui'
}
Run-Case 'transition_pure_to_perapp_ok' {
    $m = New-ModeMock -Mode 'pure'
    $ctx = New-ModeCtx -Mode 'pure'
    $res = Invoke-ModeTransition -Context $ctx -To 'perapp' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'perapp' 'final mode'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('PrecheckHelper', 'InvokeHelper:restore', 'WritePbProfile:perapp', 'StartUserCore', 'StartPbGui', 'VerifyPb')
}
Run-Case 'transition_pure_to_game_ok' {
    $m = New-ModeMock -Mode 'pure'
    $ctx = New-ModeCtx -Mode 'pure'
    $res = Invoke-ModeTransition -Context $ctx -To 'game' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'game' 'final mode'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('PrecheckHelper', 'InvokeHelper:restore', 'WritePbProfile:game', 'StartUserCore', 'StartPbGui', 'VerifyPb')
}
Run-Case 'transition_pure_to_tun_ok' {
    $m = New-ModeMock -Mode 'pure'
    $ctx = New-ModeCtx -Mode 'pure'
    $res = Invoke-ModeTransition -Context $ctx -To 'tun' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'tun' 'final mode'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('PrecheckTun', 'StopPbGui', 'StopUserCore', 'InvokeHelper:start', 'VerifyTun')
}
Run-Case 'transition_records_non_idle_phase_events' {
    $m = New-ModeMock -Mode 'perapp'
    $ctx = New-ModeCtx -Mode 'perapp'
    [void](Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops)
    $sawSwitching = $false
    $sawInTransition = $false
    foreach ($p in $m.State.Phases) {
        if ($p.Phase -eq 'switching') { $sawSwitching = $true }
        if ($p.InTransition) { $sawInTransition = $true }
    }
    Assert-True $sawSwitching 'expected switching phase event'
    Assert-True $sawInTransition 'expected in_transition=true event during transition'
    Assert-Equal $ctx.phase 'idle' 'final phase idle'
}
Run-Case 'transition_busy_when_phase_not_idle' {
    $m = New-ModeMock -Mode 'perapp'
    $ctx = New-ModeCtx -Mode 'perapp'
    $ctx.phase = 'switching'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must be busy fail'
    Assert-True $res.Busy 'busy flag'
    Assert-Equal $m.State.Calls.Count 0 'no ops called when busy'
}
Run-Case 'transition_busy_when_in_transition' {
    $m = New-ModeMock -Mode 'perapp'
    $ctx = New-ModeCtx -Mode 'perapp'
    $ctx.in_transition = $true
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True $res.Busy 'in_transition guard'
    Assert-Equal $m.State.Calls.Count 0 'no ops called'
}
Run-Case 'transition_same_mode_noop' {
    $m = New-ModeMock -Mode 'perapp'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'perapp' -Ops $m.Ops -ReqId 'same' -Source 'ui'
    Assert-True $res.Ok 'same-mode ok'
    Assert-Equal $res.Mode 'perapp' 'mode'
    $allowed = @('GetSnapshot')
    foreach ($c in $m.State.Calls) {
        Assert-True ($allowed -contains [string]$c) ("unexpected op in same-mode: $c")
    }
}
Run-Case 'transition_perapp_to_pure_bare_fail_rolls_back_perapp' {
    $m = New-ModeMock -Mode 'perapp'
    $m.State.Helper_bare = 'fail'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail'
    Assert-True $res.RolledBack 'rolled back flag'
    Assert-Equal $res.Mode 'perapp' 'rollback mode'
    Assert-True ($ctx.phase -eq 'idle') 'phase idle after rollback'
    Assert-True (-not $ctx.in_transition) 'in_transition cleared'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('InvokeHelper:bare', 'InvokeHelper:stop', 'WritePbProfile:perapp', 'StartUserCore', 'StartPbGui')
    Test-Contains -List $m.State.Calls -Item 'StartPbGui' -Label 'rollback calls'
}
Run-Case 'transition_pure_to_perapp_restore_fail_rolls_back_pure' {
    $m = New-ModeMock -Mode 'pure'
    $m.State.Helper_restore = 'fail'
    $ctx = New-ModeCtx -Mode 'pure'
    $res = Invoke-ModeTransition -Context $ctx -To 'perapp' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail'
    Assert-True $res.RolledBack 'rolled back flag'
    Assert-Equal $res.Mode 'pure' 'rollback mode pure'
    Assert-True ($ctx.phase -eq 'idle') 'phase idle'
    Test-Contains -List $m.State.Calls -Item 'InvokeHelper:bare' -Label 'rollback bare'
    Test-Contains -List $m.State.Calls -Item 'StopPbGui' -Label 'rollback stop pb'
    Assert-Equal (Get-CallIndex $m.State.Calls 'StartPbGui') -1 'no GUI start after failed restore'
}
Run-Case 'transition_perapp_to_pure_precheck_fail_no_helper' {
    $m = New-ModeMock -Mode 'perapp'
    $m.State.PrecheckHelper = 'fail'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail precheck'
    Assert-Equal $res.Mode 'perapp' 'mode unchanged'
    Assert-True (-not $res.RolledBack) 'no rollback on precheck fail'
    Assert-Equal (Get-CallIndex $m.State.Calls 'InvokeHelper:bare') -1 'no helper call on precheck fail'
    Assert-Equal $ctx.phase 'idle' 'phase idle'
}
Run-Case 'transition_pure_to_perapp_precheck_fail_stays_pure' {
    $m = New-ModeMock -Mode 'pure'
    $m.State.PrecheckHelper = 'fail'
    $ctx = New-ModeCtx -Mode 'pure'
    $res = Invoke-ModeTransition -Context $ctx -To 'perapp' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail precheck'
    Assert-Equal $res.Mode 'pure' 'stays pure'
    Assert-Equal (Get-CallIndex $m.State.Calls 'InvokeHelper:restore') -1 'no restore call'
}
Run-Case 'transition_perapp_to_tun_start_fail_rolls_back' {
    $m = New-ModeMock -Mode 'perapp'
    $m.State.Helper_start = 'fail'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'tun' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail'
    Assert-True $res.RolledBack 'rolled back'
    Assert-Equal $res.Mode 'perapp' 'rollback perapp'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('InvokeHelper:start', 'InvokeHelper:stop', 'WritePbProfile:perapp', 'StartUserCore', 'StartPbGui')
}
Run-Case 'transition_tun_to_perapp_helper_stop_ok' {
    $m = New-ModeMock -Mode 'tun'
    $ctx = New-ModeCtx -Mode 'tun'
    $res = Invoke-ModeTransition -Context $ctx -To 'perapp' -Ops $m.Ops
    Assert-True $res.Ok ("res not ok: " + $res.Error)
    Assert-Equal $res.Mode 'perapp' 'mode'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('InvokeHelper:stop', 'WritePbProfile:perapp', 'StartUserCore', 'StartPbGui')
}
Run-Case 'transition_perapp_to_tun_timeout_rolls_back' {
    $m = New-ModeMock -Mode 'perapp'
    $m.State.Helper_start = 'timeout'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'tun' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail timeout'
    Assert-True $res.RolledBack 'rolled back'
    Test-Contains -List $m.State.Calls -Item 'EndTask' -Label 'end task on timeout'
}
Run-Case 'transition_pure_verify_fail_rolls_back' {
    $m = New-ModeMock -Mode 'perapp'
    $m.State.VerifyPure = 'fail'
    $ctx = New-ModeCtx -Mode 'perapp'
    $res = Invoke-ModeTransition -Context $ctx -To 'pure' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'must fail verify pure'
    Assert-True $res.RolledBack 'rolled back'
    Assert-Equal $res.Mode 'perapp' 'rollback perapp'
}

# ------------------------------------------------------------------ watchdog + boot anomaly + game guard

Run-Case 'watchdog_pure_never_starts_gui' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'pure' -PbExeExists $true -PbGuiRunning $false) 'none' 'pure no gui'
    Assert-Equal (Get-PbWatchdogAction -Mode 'pure' -PbExeExists $true -PbGuiRunning $false -RelayOk $false -GraceOk $true -RestartAllowed $true) 'none' 'pure no restart'
}
Run-Case 'watchdog_pure_kills_stray' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'pure' -PbExeExists $true -PbGuiRunning $true) 'kill_stray' 'pure stray'
}
Run-Case 'watchdog_tun_kills_stray' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'tun' -PbExeExists $true -PbGuiRunning $true) 'kill_stray' 'tun stray'
    Assert-Equal (Get-PbWatchdogAction -Mode 'tun' -PbExeExists $true -PbGuiRunning $false) 'none' 'tun no gui'
}
Run-Case 'watchdog_perapp_starts_gui' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $true -PbGuiRunning $false) 'start_gui' 'perapp start'
    Assert-Equal (Get-PbWatchdogAction -Mode 'game' -PbExeExists $true -PbGuiRunning $false) 'start_gui' 'game start'
}
Run-Case 'watchdog_perapp_restarts_relay' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $true -PbGuiRunning $true -RelayOk $false -GraceOk $true -RestartAllowed $true) 'restart_gui' 'restart'
}
Run-Case 'watchdog_perapp_grace_blocks_restart' {
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $true -PbGuiRunning $true -RelayOk $false -GraceOk $false -RestartAllowed $true) 'none' 'grace block'
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $true -PbGuiRunning $true -RelayOk $false -GraceOk $true -RestartAllowed $false) 'none' 'restart block'
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $true -PbGuiRunning $true -RelayOk $true -GraceOk $true -RestartAllowed $true) 'none' 'relay ok'
    Assert-Equal (Get-PbWatchdogAction -Mode 'perapp' -PbExeExists $false -PbGuiRunning $false) 'none' 'no exe'
}

Run-Case 'boot_anomaly_clean_perapp' {
    $r = Test-BootAnomaly -TargetMode 'perapp' -Signals (New-Sig)
    Assert-True (-not $r.Anomaly) ('unexpected: ' + (@($r.Reasons) -join ','))
}
Run-Case 'boot_anomaly_orphan_adapter' {
    $r = Test-BootAnomaly -TargetMode 'perapp' -Signals (New-Sig -TunAdapterPresent $true)
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'orphan_tun_adapter' -Label 'reasons'
}
Run-Case 'boot_anomaly_wintun_residue' {
    $r = Test-BootAnomaly -TargetMode 'perapp' -Signals (New-Sig -PnpWintunCount 1 -PnpWintunGhostCount 1)
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'wintun_pnp_residue' -Label 'reasons'
}
Run-Case 'boot_anomaly_ghost_target_tun' {
    $r = Test-BootAnomaly -TargetMode 'tun' -Signals (New-Sig -TunAdapterPresent $true -PnpWintunCount 1 -PnpWintunGhostCount 1 -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual')
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'wintun_pnp_ghost' -Label 'reasons'
}
Run-Case 'boot_anomaly_zombie_tun_core' {
    $r = Test-BootAnomaly -TargetMode 'game' -Signals (New-Sig -ElevatedCoreRunning $true)
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'zombie_tun_core' -Label 'reasons'
}
Run-Case 'boot_anomaly_pb_stuck_stopped' {
    $r = Test-BootAnomaly -TargetMode 'perapp' -Signals (New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual')
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'proxybridge_service_stuck' -Label 'reasons'
}
Run-Case 'boot_anomaly_pb_stuck_manual' {
    $r = Test-BootAnomaly -TargetMode 'game' -Signals (New-Sig -PbSvcStatus 'Running' -PbSvcStartType 'Manual')
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'proxybridge_service_stuck' -Label 'reasons'
}
Run-Case 'boot_anomaly_interrupted_transition' {
    $r = Test-BootAnomaly -TargetMode 'perapp' -Signals (New-Sig -ModeStatePhase 'switching')
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'interrupted_transition' -Label 'reasons'
}
Run-Case 'boot_anomaly_tun_healthy_clean' {
    $r = Test-BootAnomaly -TargetMode 'tun' -Signals (New-Sig -TunAdapterPresent $true -PnpWintunCount 1 -PnpWintunGhostCount 0 -ElevatedCoreRunning $true -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual')
    Assert-True (-not $r.Anomaly) ('unexpected: ' + (@($r.Reasons) -join ','))
}
Run-Case 'boot_anomaly_pure_clean' {
    $r = Test-BootAnomaly -TargetMode 'pure' -Signals (New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual')
    Assert-True (-not $r.Anomaly) ('unexpected: ' + (@($r.Reasons) -join ','))
}
Run-Case 'boot_anomaly_pure_orphan_adapter' {
    $r = Test-BootAnomaly -TargetMode 'pure' -Signals (New-Sig -TunAdapterPresent $true -PnpWintunCount 1 -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual')
    Assert-True $r.Anomaly 'expected anomaly'
    Test-Contains -List $r.Reasons -Item 'orphan_tun_adapter' -Label 'reasons'
}
Run-Case 'game_guard_pure_no_auto_switch' {
    $gs = @{ auto_triggered = $false; manual_override = $false; trigger = ''; empty_since = $null; suggest_restore = '' }
    $gc = [PSCustomObject]@{ enabled = $true; restore = 'notify'; exit_grace_sec = 60; processes = @('cs2.exe') }
    $r = Step-GameGuard -GuardState $gs -CurrentMode 'pure' -GuardConfig $gc -RunningProcessNames @('cs2.exe')
    Assert-Equal $r.Action 'none' 'pure guard action'
}
Run-Case 'game_guard_tun_to_game_trigger' {
    $gs = @{ auto_triggered = $false; manual_override = $false; trigger = ''; empty_since = $null; suggest_restore = '' }
    $gc = [PSCustomObject]@{ enabled = $true; restore = 'notify'; exit_grace_sec = 60; processes = @('cs2.exe') }
    $r = Step-GameGuard -GuardState $gs -CurrentMode 'tun' -GuardConfig $gc -RunningProcessNames @('cs2.exe')
    Assert-Equal $r.Action 'switch_game' 'tun guard action'
    Assert-True $gs.auto_triggered 'auto_triggered set'
}
Run-Case 'game_guard_game_exit_restore' {
    $now = [datetime]'2026-12-25 12:00:00'
    $gs = @{ auto_triggered = $true; manual_override = $false; trigger = 'cs2.exe'; empty_since = $null; suggest_restore = '' }
    $gc = [PSCustomObject]@{ enabled = $true; restore = 'notify'; exit_grace_sec = 60; processes = @('cs2.exe') }
    $r1 = Step-GameGuard -GuardState $gs -CurrentMode 'game' -GuardConfig $gc -RunningProcessNames @() -Now $now
    Assert-Equal $r1.Action 'none' 'first empty tick'
    $r2 = Step-GameGuard -GuardState $gs -CurrentMode 'game' -GuardConfig $gc -RunningProcessNames @() -Now $now.AddSeconds(61)
    Assert-Equal $r2.Action 'notify_restore' 'after grace'
    $gs2 = @{ auto_triggered = $true; manual_override = $false; trigger = 'cs2.exe'; empty_since = $null; suggest_restore = '' }
    $gc2 = [PSCustomObject]@{ enabled = $true; restore = 'auto'; exit_grace_sec = 60; processes = @('cs2.exe') }
    [void](Step-GameGuard -GuardState $gs2 -CurrentMode 'game' -GuardConfig $gc2 -RunningProcessNames @() -Now $now)
    $r3 = Step-GameGuard -GuardState $gs2 -CurrentMode 'game' -GuardConfig $gc2 -RunningProcessNames @() -Now $now.AddSeconds(61)
    Assert-Equal $r3.Action 'switch_tun' 'auto restore tun'
}

# ------------------------------------------------------------------ ReparsePoint rejection

$script:ReparseTmp = $null
$baseTmp = Join-Path ([IO.Path]::GetTempPath()) ('pap-v23-ps-' + [guid]::NewGuid().ToString('N'))
$realDir = Join-Path $baseTmp 'real'
$stateDir = Join-Path $realDir 'state'
[void](New-Item -ItemType Directory -Path $stateDir -Force)
$reqFile = Join-Path $stateDir 'tun-request.json'
[IO.File]::WriteAllText($reqFile, '{}', (New-Object System.Text.UTF8Encoding($false)))
$juncDir = Join-Path $baseTmp 'junc'
& cmd.exe /c "mklink /J `"$juncDir`" `"$realDir`"" | Out-Null
$juncCreated = Test-Path -LiteralPath $juncDir
$script:ReparseTmp = @{ Base = $baseTmp; Real = $realDir; Req = $reqFile; Junc = $juncDir; Created = $juncCreated }

Run-Case 'reparse_normal_path_safe' {
    $chk = Test-PathChainNoReparse -Path $script:ReparseTmp.Req -MustExist
    Assert-True $chk.Safe ("expected safe, got " + $chk.Reason)
    $chkDir = Test-PathChainNoReparse -Path $script:ReparseTmp.Real -MustExist
    Assert-True $chkDir.Safe ("expected dir safe, got " + $chkDir.Reason)
}
Run-Case 'reparse_junction_chain_rejected' {
    Assert-True $script:ReparseTmp.Created 'mklink /J junction could not be created'
    $p = Join-Path $script:ReparseTmp.Junc 'state\tun-request.json'
    $chk = Test-PathChainNoReparse -Path $p -MustExist
    Assert-True (-not $chk.Safe) 'junction chain must be rejected'
    Assert-True ($chk.Reason -match 'reparse') ("reason should mention reparse: $($chk.Reason)")
}
Run-Case 'reparse_junction_dir_rejected' {
    Assert-True $script:ReparseTmp.Created 'junction missing'
    $chk = Test-PathChainNoReparse -Path $script:ReparseTmp.Junc -MustExist
    Assert-True (-not $chk.Safe) 'junction dir must be rejected'
}
Run-Case 'reparse_missing_mustexist_rejected' {
    $p = Join-Path $script:ReparseTmp.Base 'missing-dir\file.json'
    $chk = Test-PathChainNoReparse -Path $p -MustExist
    Assert-True (-not $chk.Safe) 'missing with MustExist must be unsafe'
}
Run-Case 'reparse_missing_optional_safe' {
    $p = Join-Path $script:ReparseTmp.Base 'missing-dir\file.json'
    $chk = Test-PathChainNoReparse -Path $p
    Assert-True $chk.Safe ("expected safe for optional missing, got " + $chk.Reason)
}
Run-Case 'tun_action_whitelist_exact' {
    foreach ($a in @('start', 'stop', 'restart', 'bare', 'restore', 'recover')) {
        Assert-True (Test-TunActionAllowed -Action $a) ("expected allowed: $a")
    }
    foreach ($a in @('', 'evil', 'START', 'Bare', 'exec', 'start ')) {
        Assert-True (-not (Test-TunActionAllowed -Action $a)) ("expected rejected: [$a]")
    }
}
Run-Case 'tun_target_mode_whitelist' {
    foreach ($m in @('perapp', 'tun', 'game', 'pure')) {
        Assert-True (Test-TunTargetModeValid -Mode $m) ("expected valid mode: $m")
    }
    foreach ($m in @('', 'PURE', 'foo')) {
        Assert-True (-not (Test-TunTargetModeValid -Mode $m)) ("expected invalid mode: [$m]")
    }
}

# cleanup junction test dir
if ($script:ReparseTmp) {
    if ($script:ReparseTmp.Junc -and (Test-Path -LiteralPath $script:ReparseTmp.Junc)) {
        & cmd.exe /c "rmdir `"$($script:ReparseTmp.Junc)`"" | Out-Null
    }
    if (Test-Path -LiteralPath $script:ReparseTmp.Base) {
        Remove-Item -LiteralPath $script:ReparseTmp.Base -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ------------------------------------------------------------------ recover self-heal

Run-Case 'recover_anomaly_clean_none' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'perapp' -Signals (New-Sig))
    Assert-Equal $a.Count 0 'clean anomalies'
}
Run-Case 'recover_anomaly_orphan_adapter' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'perapp' -Signals (New-Sig -TunAdapterPresent $true -PnpWintunCount 1))
    Test-Contains -List $a -Item 'orphan_tun_adapter' -Label 'anomalies'
    Test-Contains -List $a -Item 'wintun_pnp_residue' -Label 'anomalies'
}
Run-Case 'recover_anomaly_wintun_residue' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'game' -Signals (New-Sig -PnpWintunCount 1 -PnpWintunGhostCount 1))
    Test-Contains -List $a -Item 'wintun_pnp_residue' -Label 'anomalies'
}
Run-Case 'recover_anomaly_ghost_target_tun' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'tun' -Signals (New-Sig -TunAdapterPresent $true -PnpWintunCount 2 -PnpWintunGhostCount 1 -ElevatedCoreRunning $true -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'))
    Assert-ArrayEqual -Actual $a -Expected @('wintun_pnp_ghost') -Label 'target tun ghost anomalies'
}
Run-Case 'recover_anomaly_zombie_core' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'perapp' -Signals (New-Sig -ElevatedCoreRunning $true))
    Assert-ArrayEqual -Actual $a -Expected @('zombie_tun_core') -Label 'zombie anomalies'
}
Run-Case 'recover_anomaly_pb_stuck_stopped' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'perapp' -Signals (New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'))
    Assert-ArrayEqual -Actual $a -Expected @('proxybridge_service_stuck') -Label 'pb stuck anomalies'
}
Run-Case 'recover_anomaly_pb_stuck_manual' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'game' -Signals (New-Sig -PbSvcStatus 'Running' -PbSvcStartType 'Manual'))
    Assert-ArrayEqual -Actual $a -Expected @('proxybridge_service_stuck') -Label 'pb manual anomalies'
}
Run-Case 'recover_anomaly_pure_clean_none' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'pure' -Signals (New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'))
    Assert-Equal $a.Count 0 'pure clean anomalies'
}
Run-Case 'recover_anomaly_pure_orphan_adapter' {
    $a = @(Get-RecoverAnomalyList -TargetMode 'pure' -Signals (New-Sig -TunAdapterPresent $true -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'))
    Test-Contains -List $a -Item 'orphan_tun_adapter' -Label 'pure orphan anomalies'
}
Run-Case 'recover_invoke_clean_no_actions' {
    $m = New-RecoverMock
    $res = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True $res.Ok 'clean recover ok'
    Assert-True (-not $res.ActionTaken) 'clean recover no action'
    Assert-Equal $m.State.Calls.Count 0 'no cleanup calls when clean'
}
Run-Case 'recover_invoke_anomaly_cleans_and_restores' {
    $m = New-RecoverMock
    $m.State.Signals = New-Sig -TunAdapterPresent $true -PnpWintunCount 2 -PnpWintunGhostCount 1 -ElevatedCoreRunning $true -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'
    $res = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True $res.Ok ("recover should ok: " + $res.Error)
    Assert-True $res.ActionTaken 'action taken'
    Assert-CallOrder -Calls $m.State.Calls -Expected @('StopTunCore', 'RestoreProxyBridge')
    Test-Contains -List $res.Anomalies -Item 'orphan_tun_adapter' -Label 'anomalies'
    Test-Contains -List $res.Anomalies -Item 'zombie_tun_core' -Label 'anomalies'
    Test-Contains -List $res.Anomalies -Item 'proxybridge_service_stuck' -Label 'anomalies'
    Assert-Equal @($res.Steps).Count 2 'steps count'
    Assert-Equal $res.Steps[0].name 'recover-stop-tun-core' 'step0'
    Assert-Equal $res.Steps[1].name 'recover-restore-proxybridge' 'step1'
    Assert-True (-not $res.AdapterResidue) 'no residue'
}
Run-Case 'recover_invoke_stop_residue_fails' {
    $m = New-RecoverMock -StopResidue $true
    $m.State.Signals = New-Sig -TunAdapterPresent $true -PnpWintunCount 1
    $res = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'residue must fail'
    Assert-True $res.ActionTaken 'action taken'
    Assert-Equal $res.FailedStep 'recover-stop-tun-core' 'failed step'
    Assert-True $res.AdapterResidue 'adapter residue flag'
    Assert-Equal (Get-CallIndex $m.State.Calls 'RestoreProxyBridge') -1 'must not restore PB after residue'
}
Run-Case 'recover_invoke_restore_fail_fails' {
    $m = New-RecoverMock -RestoreOk $false
    $m.State.Signals = New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'
    $res = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True (-not $res.Ok) 'restore fail'
    Assert-Equal $res.FailedStep 'recover-restore-proxybridge' 'failed step'
    Assert-Equal $res.Error 'restore-failed' 'error'
    Assert-Equal @($res.Anomalies).Count 1 'anomalies preserved'
}
Run-Case 'recover_invoke_idempotent_second_clean' {
    $m = New-RecoverMock
    $m.State.Signals = New-Sig -PbSvcStatus 'Stopped' -PbSvcStartType 'Manual'
    $res1 = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True $res1.Ok 'first recover ok'
    Assert-True $res1.ActionTaken 'first action'
    $m.State.Signals = New-Sig -PbSvcStatus 'Running' -PbSvcStartType 'Automatic'
    $res2 = Invoke-TunRecover -TargetMode 'perapp' -Ops $m.Ops
    Assert-True $res2.Ok 'second recover ok'
    Assert-True (-not $res2.ActionTaken) 'second action_taken false'
    Assert-Equal @($m.State.Calls).Count 2 'second call added no cleanup'
}

# ------------------------------------------------------------------ Test-TunConfig IPv6 hardening

function New-ValidTunCfg {
    param([string]$TunHome)
    $th = Get-NormalizedFullPath -PathValue $TunHome
    return [ordered]@{
        experimental = [ordered]@{ clash_api = [ordered]@{ external_controller = '127.0.0.1:9090' } }
        log          = [ordered]@{ level = 'warn'; timestamp = $true; output = (Join-Path $th 'logs\core-tun.log') }
        dns          = [ordered]@{
            servers  = @(
                [ordered]@{ type = 'udp'; tag = 'dns-cn'; server = '223.5.5.5' },
                [ordered]@{ type = 'https'; tag = 'dns-proxy'; server = '1.1.1.1'; detour = 'proxy' }
            )
            rules    = @(
                [ordered]@{ query_type = @('AAAA'); action = 'reject' },
                [ordered]@{ domain_suffix = @('example.com'); server = 'dns-cn' }
            )
            final    = 'dns-proxy'
            strategy = 'ipv4_only'
        }
        inbounds     = @(
            [ordered]@{ type = 'tun'; tag = 'tun-in'; interface_name = 'PerAppTun'; address = @('198.18.0.1/30', 'fdfe:dcba:9876::1/126'); mtu = 9000; auto_route = $true; strict_route = $true; stack = 'gvisor'; route_exclude_address = @('127.0.0.0/8', '::1/128') },
            [ordered]@{ type = 'mixed'; tag = 'mixed-in'; listen = '127.0.0.1'; listen_port = 18080 }
        )
        outbounds    = @(
            [ordered]@{ type = 'selector'; tag = 'proxy'; outbounds = @('direct') },
            [ordered]@{ type = 'direct'; tag = 'direct' }
        )
        route        = [ordered]@{
            auto_detect_interface  = $true
            default_domain_resolver = [ordered]@{ server = 'dns-cn' }
            rules                  = @(
                [ordered]@{ action = 'sniff' },
                [ordered]@{ protocol = 'dns'; action = 'hijack-dns' },
                [ordered]@{ port = @(53); action = 'hijack-dns' },
                [ordered]@{ ip_is_private = $true; outbound = 'direct' },
                [ordered]@{ ip_version = 6; action = 'reject' }
            )
            final                  = 'proxy'
            rule_set               = @(
                [ordered]@{ type = 'local'; tag = 'geosite-google'; format = 'binary'; path = (Join-Path $th 'rules\geosite-google.srs') }
            )
        }
    }
}

$script:TunCfgHome = Join-Path ([IO.Path]::GetTempPath()) ('pap-v23-tuncfg-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path (Join-Path $script:TunCfgHome 'rules') -Force)
[void](New-Item -ItemType Directory -Path (Join-Path $script:TunCfgHome 'logs') -Force)

Run-Case 'tunconfig_valid_base_ok' {
    $v = Test-TunConfig -Config (New-ValidTunCfg $script:TunCfgHome) -TunHome $script:TunCfgHome
    Assert-True $v.Ok ('expected ok errors=' + (@($v.Errors) -join '; '))
}
Run-Case 'tunconfig_missing_ipv6_address_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['inbounds'][0]['address'] = @('198.18.0.1/30')
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'missing ipv6 address must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'IPv6') 'error mentions IPv6'
}
Run-Case 'tunconfig_missing_port53_hijack_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['route']['rules'] = @($c['route']['rules'] | Where-Object { -not ($_.Contains('port')) })
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'missing port53 hijack must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'port 53') 'error mentions port 53'
}
Run-Case 'tunconfig_missing_ipv6_reject_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['route']['rules'] = @($c['route']['rules'] | Where-Object { $_.Contains('ip_version') -eq $false })
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'missing ipv6 reject must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'IPv6') 'error mentions IPv6'
}
Run-Case 'tunconfig_dns_wrong_strategy_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['dns']['strategy'] = 'prefer_ipv4'
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'wrong dns strategy must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'ipv4_only') 'error mentions ipv4_only'
}
Run-Case 'tunconfig_dns_missing_aaaa_reject_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['dns']['rules'] = @($c['dns']['rules'] | Where-Object { $_.Contains('query_type') -eq $false })
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'missing AAAA reject must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'AAAA') 'error mentions AAAA'
}
Run-Case 'tunconfig_dns_local_server_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['dns']['servers'] = @([ordered]@{ type = 'local'; tag = 'dns-local' })
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'local dns server must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'local resolver') 'error mentions local resolver'
}
Run-Case 'tunconfig_banned_external_ui_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['experimental']['external_ui'] = 'ui'
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'external_ui must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'external_ui') 'error mentions external_ui'
}
Run-Case 'tunconfig_log_output_outside_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['log']['output'] = 'C:\Windows\Temp\evil.log'
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'outside log output must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'log.output must equal') 'error mentions log.output'
}
Run-Case 'tunconfig_rule_set_outside_rejected' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['route']['rule_set'][0]['path'] = 'C:\Windows\Temp\evil.srs'
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'outside rule_set must fail'
    Assert-True ((@($v.Errors) -join '; ') -match 'inside') 'error mentions inside'
}


# ------------------------------------------------------------------ Portable v2.3.0 extensions

Run-Case 'tunconfig_allows_trojan_vmess_shadowsocks' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['outbounds'] = @(
        [ordered]@{ type = 'selector'; tag = 'proxy'; outbounds = @('n1', 'n2', 'n3', 'n4') },
        [ordered]@{ type = 'vless'; tag = 'n1'; server = '203.0.113.10'; server_port = 443 },
        [ordered]@{ type = 'trojan'; tag = 'n2'; server = '203.0.113.11'; server_port = 443 },
        [ordered]@{ type = 'vmess'; tag = 'n3'; server = '203.0.113.12'; server_port = 443 },
        [ordered]@{ type = 'shadowsocks'; tag = 'n4'; server = '203.0.113.13'; server_port = 8388 },
        [ordered]@{ type = 'direct'; tag = 'direct' }
    )
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True $v.Ok ('expected multi-proto ok, errors=' + (@($v.Errors) -join '; '))
}
Run-Case 'tunconfig_allows_hysteria2' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['outbounds'] = @(
        [ordered]@{ type = 'selector'; tag = 'proxy'; outbounds = @('n1', 'n2') },
        [ordered]@{ type = 'vless'; tag = 'n1'; server = '203.0.113.10'; server_port = 443 },
        [ordered]@{ type = 'hysteria2'; tag = 'n2'; server = '203.0.113.15'; server_port = 443; password = 'dummy'; tls = [ordered]@{ enabled = $true; server_name = 'example.com' } },
        [ordered]@{ type = 'direct'; tag = 'direct' }
    )
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True $v.Ok ('expected hysteria2 ok, errors=' + (@($v.Errors) -join '; '))
}
Run-Case 'tunconfig_rejects_disallowed_outbound_type' {
    $c = New-ValidTunCfg $script:TunCfgHome
    $c['outbounds'] = @(
        [ordered]@{ type = 'http'; tag = 'bad'; server = '203.0.113.14'; server_port = 8080 },
        [ordered]@{ type = 'direct'; tag = 'direct' }
    )
    $v = Test-TunConfig -Config $c -TunHome $script:TunCfgHome
    Assert-True (-not $v.Ok) 'http outbound must be rejected'
    Assert-True ((@($v.Errors) -join '; ') -match 'not allowed') 'error mentions not allowed'
}
Run-Case 'resolve_python_prefers_bundled_runtime' {
    $fakeRoot = Join-Path ([IO.Path]::GetTempPath()) ('pap-py-test-' + [guid]::NewGuid().ToString('N'))
    $fakeApp = Join-Path $fakeRoot 'app'
    $fakeBundled = Join-Path $fakeRoot 'runtime\python'
    [void](New-Item -ItemType Directory -Path $fakeApp -Force)
    [void](New-Item -ItemType Directory -Path $fakeBundled -Force)
    Copy-Item -LiteralPath (Join-Path $AppRoot 'app\mode-lib.ps1') -Destination (Join-Path $fakeApp 'mode-lib.ps1') -Force
    $fakeExe = Join-Path $fakeBundled 'python.exe'
    [IO.File]::WriteAllText($fakeExe, 'stub', (New-Object System.Text.UTF8Encoding($false)))
    try {
        $psCmd = ". '" + (Join-Path $fakeApp 'mode-lib.ps1') + "'; Write-Output (Resolve-Python)"
        $got = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $psCmd | Out-String).Trim()
        Assert-Equal $got $fakeExe 'bundled python path'
    } finally {
        if (Test-Path -LiteralPath $fakeRoot) { Remove-Item -LiteralPath $fakeRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if (Test-Path -LiteralPath $script:TunCfgHome) {
    Remove-Item -LiteralPath $script:TunCfgHome -Recurse -Force -ErrorAction SilentlyContinue
}

$script:Stopwatch.Stop()
$endedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$total = $script:PassCount + $script:FailCount
Write-Output ("[test_v23_ps] start={0} end={1} elapsed_ms={2} total={3} pass={4} fail={5}" -f $script:StartedAt, $endedAt, [int]$script:Stopwatch.ElapsedMilliseconds, $total, $script:PassCount, $script:FailCount)
if ($script:FailCount -gt 0) {
    Write-Output '--- FAILURES ---'
    foreach ($f in $script:Failures) { Write-Output $f }
    exit 1
}
exit 0
