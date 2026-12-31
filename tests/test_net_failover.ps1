# Offline unit tests for dual-NIC auto-failover guard (net-failover-lib / net-failover / install-net-failover).
param([string]$AppRoot = '')
$ErrorActionPreference = 'Stop'
if (-not $AppRoot) { $AppRoot = Split-Path -Parent $PSScriptRoot }
. (Join-Path $AppRoot 'app\net-failover-lib.ps1')
. (Join-Path $AppRoot 'app\install-net-failover.ps1')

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

Run-Case 'nf_tun_mode_skips_without_mutating_state' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState
    $r = Step-NetFailover -State $s -ProxyMode 'tun' -WlanAvailable $true -EthInternetOk $false -Now $t0
    Assert-Equal $r.Action 'skip' 'action'
    Assert-Equal $r.Reason 'tun_mode' 'reason'
    Assert-Equal $s.active_role 'ethernet' 'role unchanged'
    Assert-Equal $s.eth_fail_count 0 'fails unchanged'
}

Run-Case 'nf_no_wlan_backup_does_nothing' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState
    $r = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $false -EthInternetOk $false -Now $t0
    Assert-Equal $r.Action 'none' 'action'
    Assert-Equal $r.Reason 'no_wlan_backup' 'reason'
    Assert-Equal $s.eth_fail_count 0 'fails reset'
}

Run-Case 'nf_eth_healthy_resets_fail_count' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -Now $t0)
    Assert-Equal $s.eth_fail_count 1 'fail 1'
    $r = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $true -Now $t0.AddSeconds(10)
    Assert-Equal $r.Action 'none' 'healthy action'
    Assert-Equal $r.Reason 'eth_healthy' 'healthy reason'
    Assert-Equal $s.eth_fail_count 0 'fails reset'
}

Run-Case 'nf_two_fails_switches_to_wlan_with_metric_minus_2' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2 -CooldownSec 30
    $r1 = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 5 -WlanMetric 30 -Now $t0
    Assert-Equal $r1.Action 'none' 'first fail waits'
    Assert-Equal $r1.Reason 'eth_fail_1_of_2' 'first fail reason'
    $r2 = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 5 -WlanMetric 30 -Now $t0.AddSeconds(10)
    Assert-Equal $r2.Action 'switch_to_wlan' 'second fail switches'
    Assert-Equal $r2.TargetWlanMetric 3 'eth 5 -> wlan 3'
    Assert-True ($null -eq $r2.TargetEthMetric) 'no eth metric change when eth > 2'
    Assert-Equal $s.active_role 'wlan_failover' 'role switched'
    Assert-Equal $s.orig_wlan_metric 30 'orig wlan saved'
    Assert-Equal $r2.NextIntervalSec 30 'failover interval 30s'
}

Run-Case 'nf_eth_metric_1_boundary_lifts_eth_to_10_and_wlan_to_3' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 1 -WlanMetric 25 -EthAutoMetric 'Disabled' -WlanAutoMetric 'Enabled' -Now $t0)
    $r2 = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 1 -WlanMetric 25 -EthAutoMetric 'Disabled' -WlanAutoMetric 'Enabled' -Now $t0.AddSeconds(10)
    Assert-Equal $r2.Action 'switch_to_wlan' 'switches at boundary'
    Assert-Equal $r2.TargetEthMetric 10 'eth lifted to 10'
    Assert-Equal $r2.TargetWlanMetric 3 'wlan set to 3'
    Assert-Equal $s.orig_eth_metric 1 'orig eth saved'
    Assert-Equal $s.orig_eth_auto 'Disabled' 'orig eth auto saved'
}

Run-Case 'nf_revert_on_wlan_verify_fail_sets_60s_cooldown' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2 -RevertCooldownSec 60
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 1 -WlanMetric 28 -Now $t0)
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 1 -WlanMetric 28 -Now $t0.AddSeconds(10))

    $rev = Revert-NetFailoverOnWlanFail -State $s -Now $t0.AddSeconds(11)
    Assert-Equal $rev.Action 'revert_to_ethernet' 'revert action'
    Assert-Equal $rev.Reason 'wlan_verify_failed' 'revert reason'
    Assert-Equal $rev.RestoreWlanMetric 28 'restore wlan metric'
    Assert-Equal $rev.RestoreEthMetric 1 'restore eth metric'
    Assert-Equal $s.active_role 'ethernet' 'back to ethernet'

    # Cooldown (60s) blocks immediate re-switch even after 2 fails
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 28 -Now $t0.AddSeconds(20))
    $hold = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 28 -Now $t0.AddSeconds(30)
    Assert-Equal $hold.Action 'none' 'cooldown blocks re-switch'
    Assert-Equal $hold.Reason 'cooldown_hold' 'cooldown reason'

    # After 60s cooldown expires -> switches cleanly
    $go = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 28 -Now $t0.AddSeconds(72)
    Assert-Equal $go.Action 'switch_to_wlan' 'switches after 60s revert cooldown'
    Assert-Equal $go.TargetWlanMetric 23 'eth 25 -> wlan 23'
}

Run-Case 'nf_failover_recovers_after_two_eth_probes_and_cooldown' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2 -RecoverThreshold 2 -CooldownSec 30
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 35 -WlanAutoMetric 'Disabled' -Now $t0)
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 35 -WlanAutoMetric 'Disabled' -Now $t0.AddSeconds(10))

    $down = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthProbeOk $false -Now $t0.AddSeconds(40)
    Assert-Equal $down.Action 'hold_wlan' 'still down holds wlan'
    Assert-Equal $down.Reason 'eth_still_down' 'still down reason'
    Assert-Equal $s.eth_recover_count 0 'recover count zero'

    $rec1 = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthProbeOk $true -Now $t0.AddSeconds(70)
    Assert-Equal $rec1.Action 'hold_wlan' 'first recover holds'
    Assert-Equal $rec1.Reason 'eth_recover_1_of_2' 'first recover reason'

    # Reset on flap
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthProbeOk $false -Now $t0.AddSeconds(100))
    Assert-Equal $s.eth_recover_count 0 'flap resets recover count'

    # 2 consecutive recovers -> restore exact orig metrics
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthProbeOk $true -Now $t0.AddSeconds(130))
    $rec2 = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthProbeOk $true -Now $t0.AddSeconds(160)
    Assert-Equal $rec2.Action 'restore_ethernet' 'second recover restores'
    Assert-Equal $rec2.Reason 'eth_recovered' 'recovered reason'
    Assert-Equal $rec2.RestoreWlanMetric 35 'exact orig wlan metric'
    Assert-Equal $rec2.RestoreWlanAuto 'Disabled' 'exact orig wlan auto'
    Assert-Equal $s.active_role 'ethernet' 'back to ethernet'
}

Run-Case 'nf_failover_wlan_lost_restores_immediately_even_in_cooldown' {
    $t0 = [datetime]'2026-12-30 02:00:00'
    $s = New-NetFailoverState -FailThreshold 2 -CooldownSec 30
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 30 -Now $t0)
    [void](Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $true -EthInternetOk $false -EthMetric 25 -WlanMetric 30 -Now $t0.AddSeconds(10))

    $lost = Step-NetFailover -State $s -ProxyMode 'perapp' -WlanAvailable $false -EthProbeOk $false -Now $t0.AddSeconds(12)
    Assert-Equal $lost.Action 'restore_ethernet' 'wlan lost restores immediately'
    Assert-Equal $lost.Reason 'wlan_lost' 'wlan lost reason'
    Assert-Equal $lost.RestoreWlanMetric 30 'restores orig wlan metric'
    Assert-Equal $s.active_role 'ethernet' 'back to ethernet'
}

Run-Case 'nf_install_task_evaluator_checks_all_fields' {
    $bad = Test-NetFailoverTask -Task @{
        Principal = @{ RunLevel = 'Limited' }
        Settings  = @{ ExecutionTimeLimit = 'PT72H'; DisallowStartIfOnBatteries = $true; StopIfGoingOnBatteries = $true; RestartCount = 0; RestartInterval = ''; MultipleInstances = 'Parallel' }
    }
    Assert-True (-not $bad.Ok) 'unhardened task must fail'
    Assert-True (@($bad.Issues).Count -eq 7) ("expected 7 issues, got " + (@($bad.Issues) -join '; '))

    $good = Test-NetFailoverTask -Task @{
        Principal = @{ RunLevel = 'Highest' }
        Settings  = @{ ExecutionTimeLimit = 'PT0S'; DisallowStartIfOnBatteries = $false; StopIfGoingOnBatteries = $false; RestartCount = 999; RestartInterval = 'PT1M'; MultipleInstances = 'IgnoreNew' }
    }
    Assert-True $good.Ok ('hardened task should pass, got: ' + (@($good.Issues) -join '; '))
}

Run-Case 'nf_ast_parse_zero_errors_all_three_scripts' {
    foreach ($rel in @('app\net-failover-lib.ps1', 'app\net-failover.ps1', 'app\install-net-failover.ps1')) {
        $fp = Join-Path $AppRoot $rel
        $tokens = $null
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($fp, [ref]$tokens, [ref]$errs)
        Assert-Equal @($errs).Count 0 ("$rel AST errors: " + ((@($errs) | ForEach-Object { $_.Message }) -join '; '))
    }
}

Run-Case 'nf_dryrun_exits_0_outputs_json_no_state_write' {
    $tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('pap-nf-test-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path (Join-Path $tmpRoot 'state') -Force)
    $stateFile = Join-Path $tmpRoot 'state\net-failover.json'
    $nfScript = Join-Path $AppRoot 'app\net-failover.ps1'
    try {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $nfScript -AppRoot $tmpRoot -DryRun | Out-String
        Assert-Equal $LASTEXITCODE 0 ('dryrun rc != 0: ' + $out)
        $parsed = $out | ConvertFrom-Json
        Assert-True ($null -ne $parsed.PSObject.Properties['proxy_mode']) 'json has proxy_mode'
        Assert-True ($null -ne $parsed.PSObject.Properties['ethernet']) 'json has ethernet property'
        Assert-True ($null -ne $parsed.PSObject.Properties['decision']) 'json has decision'
        Assert-True (-not (Test-Path -LiteralPath $stateFile)) 'dryrun must not create net-failover.json'
    } finally {
        if (Test-Path -LiteralPath $tmpRoot) {
            Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$script:Stopwatch.Stop()
$endedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$total = $script:PassCount + $script:FailCount
Write-Output ("[test_net_failover] start={0} end={1} elapsed_ms={2} total={3} pass={4} fail={5}" -f $script:StartedAt, $endedAt, [int]$script:Stopwatch.ElapsedMilliseconds, $total, $script:PassCount, $script:FailCount)
if ($script:FailCount -gt 0) {
    Write-Output '--- FAILURES ---'
    foreach ($f in $script:Failures) { Write-Output $f }
    exit 1
}
exit 0
