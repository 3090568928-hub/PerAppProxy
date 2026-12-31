# Pure state-machine helpers for dual-NIC Ethernet <-> WLAN hotspot auto-failover.
# Dot-sourced by net-failover.ps1 and offline unit tests (zero OS/network writes).

function New-NetFailoverState {
    param(
        [int]$FailThreshold = 2,
        [int]$RecoverThreshold = 2,
        [int]$NormalProbeIntervalSec = 10,
        [int]$FailoverProbeIntervalSec = 30,
        [int]$CooldownSec = 30,
        [int]$RevertCooldownSec = 60,
        [int]$DefaultWlanMetric = 30
    )
    return @{
        active_role                 = 'ethernet'
        eth_fail_count              = 0
        eth_recover_count           = 0
        orig_wlan_metric            = $DefaultWlanMetric
        orig_wlan_auto              = 'Enabled'
        orig_eth_metric             = $null
        orig_eth_auto               = 'Enabled'
        failover_metric             = $null
        failover_eth_metric         = $null
        fail_threshold              = [Math]::Max(1, $FailThreshold)
        recover_threshold           = [Math]::Max(1, $RecoverThreshold)
        normal_probe_interval_sec   = [Math]::Max(2, $NormalProbeIntervalSec)
        failover_probe_interval_sec = [Math]::Max(5, $FailoverProbeIntervalSec)
        cooldown_sec                = [Math]::Max(0, $CooldownSec)
        revert_cooldown_sec         = [Math]::Max(0, $RevertCooldownSec)
        last_switch_at              = $null
        cooldown_until              = $null
        last_action                 = 'init'
        last_reason                 = ''
    }
}

function Test-NetFailoverInCooldown {
    param(
        [hashtable]$State,
        [datetime]$Now
    )
    if ($null -ne $State.cooldown_until -and $Now -lt [datetime]$State.cooldown_until) {
        return $true
    }
    if ($null -ne $State.last_switch_at -and [int]$State.cooldown_sec -gt 0) {
        if (($Now - [datetime]$State.last_switch_at).TotalSeconds -lt [int]$State.cooldown_sec) {
            return $true
        }
    }
    return $false
}

function New-NetFailoverResult {
    param(
        [hashtable]$State,
        [string]$Action,
        [string]$Reason,
        [int]$NextIntervalSec,
        $TargetWlanMetric = $null,
        $TargetEthMetric = $null,
        $RestoreWlanMetric = $null,
        [string]$RestoreWlanAuto = '',
        $RestoreEthMetric = $null,
        [string]$RestoreEthAuto = ''
    )
    $State.last_action = $Action
    $State.last_reason = $Reason
    return [PSCustomObject]@{
        Action            = $Action
        Reason            = $Reason
        ActiveRole        = [string]$State.active_role
        EthFailCount      = [int]$State.eth_fail_count
        EthRecoverCount   = [int]$State.eth_recover_count
        TargetWlanMetric  = $TargetWlanMetric
        TargetEthMetric   = $TargetEthMetric
        RestoreWlanMetric = $RestoreWlanMetric
        RestoreWlanAuto   = $RestoreWlanAuto
        RestoreEthMetric  = $RestoreEthMetric
        RestoreEthAuto    = $RestoreEthAuto
        NextIntervalSec   = $NextIntervalSec
        CooldownUntil     = $State.cooldown_until
    }
}

function Revert-NetFailoverOnWlanFail {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [datetime]$Now = (Get-Date)
    )
    $restoreWlan = $State.orig_wlan_metric
    $restoreWlanAuto = [string]$State.orig_wlan_auto
    $restoreEth = $State.orig_eth_metric
    $restoreEthAuto = [string]$State.orig_eth_auto

    $State.active_role = 'ethernet'
    $State.eth_fail_count = 0
    $State.eth_recover_count = 0
    $State.failover_metric = $null
    $State.failover_eth_metric = $null
    $State.orig_eth_metric = $null
    $State.last_switch_at = $Now
    $State.cooldown_until = $Now.AddSeconds([int]$State.revert_cooldown_sec)

    return (New-NetFailoverResult `
        -State $State `
        -Action 'revert_to_ethernet' `
        -Reason 'wlan_verify_failed' `
        -NextIntervalSec ([int]$State.normal_probe_interval_sec) `
        -RestoreWlanMetric $restoreWlan `
        -RestoreWlanAuto $restoreWlanAuto `
        -RestoreEthMetric $restoreEth `
        -RestoreEthAuto $restoreEthAuto)
}

function Step-NetFailover {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$ProxyMode = 'perapp',
        [bool]$WlanAvailable = $false,
        [Nullable[bool]]$EthInternetOk = $null,
        [Nullable[bool]]$EthProbeOk = $null,
        [int]$EthMetric = 25,
        [int]$WlanMetric = 30,
        [string]$EthAutoMetric = 'Enabled',
        [string]$WlanAutoMetric = 'Enabled',
        [datetime]$Now = (Get-Date)
    )
    $normalInt = [int]$State.normal_probe_interval_sec
    $failoverInt = [int]$State.failover_probe_interval_sec

    # 1. TUN mode gate: never touch routes while Wintun owns default routing.
    if ($ProxyMode -eq 'tun') {
        $curInt = if ([string]$State.active_role -eq 'wlan_failover') { $failoverInt } else { $normalInt }
        return (New-NetFailoverResult -State $State -Action 'skip' -Reason 'tun_mode' -NextIntervalSec $curInt)
    }

    # 2. Primary ethernet role
    if ([string]$State.active_role -eq 'ethernet') {
        if (-not $WlanAvailable) {
            $State.eth_fail_count = 0
            return (New-NetFailoverResult -State $State -Action 'none' -Reason 'no_wlan_backup' -NextIntervalSec $normalInt)
        }
        if ($EthInternetOk -eq $true) {
            $State.eth_fail_count = 0
            return (New-NetFailoverResult -State $State -Action 'none' -Reason 'eth_healthy' -NextIntervalSec $normalInt)
        }
        if ($EthInternetOk -eq $false) {
            $State.eth_fail_count = [int]$State.eth_fail_count + 1
            $thr = [int]$State.fail_threshold
            if ([int]$State.eth_fail_count -lt $thr) {
                return (New-NetFailoverResult -State $State -Action 'none' -Reason "eth_fail_$($State.eth_fail_count)_of_$thr" -NextIntervalSec $normalInt)
            }
            if (Test-NetFailoverInCooldown -State $State -Now $Now) {
                return (New-NetFailoverResult -State $State -Action 'none' -Reason 'cooldown_hold' -NextIntervalSec $normalInt)
            }

            $targetEthMetric = $null
            if ($EthMetric -le 2) {
                $targetEthMetric = 10
                $targetWlanMetric = 3
                $State.orig_eth_metric = $EthMetric
                $State.orig_eth_auto = $EthAutoMetric
                $State.failover_eth_metric = $targetEthMetric
            } else {
                $targetWlanMetric = [Math]::Max(1, $EthMetric - 2)
                $State.orig_eth_metric = $null
                $State.orig_eth_auto = $EthAutoMetric
                $State.failover_eth_metric = $null
            }

            $State.orig_wlan_metric = $WlanMetric
            $State.orig_wlan_auto = $WlanAutoMetric
            $State.failover_metric = $targetWlanMetric
            $State.active_role = 'wlan_failover'
            $State.eth_fail_count = 0
            $State.eth_recover_count = 0
            $State.last_switch_at = $Now
            $State.cooldown_until = $Now.AddSeconds([int]$State.cooldown_sec)

            return (New-NetFailoverResult `
                -State $State `
                -Action 'switch_to_wlan' `
                -Reason 'eth_down_threshold' `
                -NextIntervalSec $failoverInt `
                -TargetWlanMetric $targetWlanMetric `
                -TargetEthMetric $targetEthMetric)
        }
        return (New-NetFailoverResult -State $State -Action 'none' -Reason 'no_probe' -NextIntervalSec $normalInt)
    }

    # 3. Failover WLAN role
    $restoreWlan = $State.orig_wlan_metric
    $restoreWlanAuto = [string]$State.orig_wlan_auto
    $restoreEth = $State.orig_eth_metric
    $restoreEthAuto = [string]$State.orig_eth_auto

    # User turned off hotspot / disconnected WiFi -> restore immediately (bypass cooldown).
    if (-not $WlanAvailable) {
        $State.active_role = 'ethernet'
        $State.eth_fail_count = 0
        $State.eth_recover_count = 0
        $State.failover_metric = $null
        $State.failover_eth_metric = $null
        $State.orig_eth_metric = $null
        $State.last_switch_at = $Now
        $State.cooldown_until = $Now.AddSeconds([int]$State.cooldown_sec)
        return (New-NetFailoverResult `
            -State $State `
            -Action 'restore_ethernet' `
            -Reason 'wlan_lost' `
            -NextIntervalSec $normalInt `
            -RestoreWlanMetric $restoreWlan `
            -RestoreWlanAuto $restoreWlanAuto `
            -RestoreEthMetric $restoreEth `
            -RestoreEthAuto $restoreEthAuto)
    }

    if ($EthProbeOk -eq $true) {
        $State.eth_recover_count = [int]$State.eth_recover_count + 1
        $rThr = [int]$State.recover_threshold
        if ([int]$State.eth_recover_count -lt $rThr) {
            return (New-NetFailoverResult -State $State -Action 'hold_wlan' -Reason "eth_recover_$($State.eth_recover_count)_of_$rThr" -NextIntervalSec $failoverInt)
        }
        if (Test-NetFailoverInCooldown -State $State -Now $Now) {
            return (New-NetFailoverResult -State $State -Action 'hold_wlan' -Reason 'cooldown_hold' -NextIntervalSec $failoverInt)
        }
        $State.active_role = 'ethernet'
        $State.eth_fail_count = 0
        $State.eth_recover_count = 0
        $State.failover_metric = $null
        $State.failover_eth_metric = $null
        $State.orig_eth_metric = $null
        $State.last_switch_at = $Now
        $State.cooldown_until = $Now.AddSeconds([int]$State.cooldown_sec)
        return (New-NetFailoverResult `
            -State $State `
            -Action 'restore_ethernet' `
            -Reason 'eth_recovered' `
            -NextIntervalSec $normalInt `
            -RestoreWlanMetric $restoreWlan `
            -RestoreWlanAuto $restoreWlanAuto `
            -RestoreEthMetric $restoreEth `
            -RestoreEthAuto $restoreEthAuto)
    }

    $State.eth_recover_count = 0
    return (New-NetFailoverResult -State $State -Action 'hold_wlan' -Reason 'eth_still_down' -NextIntervalSec $failoverInt)
}
