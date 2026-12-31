# Standalone dual-NIC Ethernet <-> WLAN hotspot auto-failover guard.
# Does not modify controller.ps1, gen_config.py, or TUN routing.
param(
    [string]$AppRoot = '',
    [switch]$CheckOnly,
    [switch]$Once,
    [switch]$Restore,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$script:AppRoot = if ([string]::IsNullOrWhiteSpace($AppRoot)) { Split-Path -Parent $PSScriptRoot } else { $AppRoot }
$script:ProgramFilesRoot = Join-Path $env:ProgramFiles 'PerAppProxy'
$script:RunningFromProgramFiles = $PSScriptRoot.StartsWith($script:ProgramFilesRoot, [StringComparison]::OrdinalIgnoreCase)
if ($script:RunningFromProgramFiles) {
    $script:ProgramDataRoot = Join-Path $env:ProgramData 'PerAppProxy'
    $script:StateDir = Join-Path $script:ProgramDataRoot 'run'
    $script:LogDir = Join-Path $script:ProgramDataRoot 'logs'
} else {
    $script:StateDir = Join-Path $script:AppRoot 'state'
    $script:LogDir = Join-Path $script:AppRoot 'logs'
}
$script:ModeStatePath = Join-Path (Join-Path $script:AppRoot 'state') 'mode.json'
$script:FailoverStatePath = Join-Path $script:StateDir 'net-failover.json'
$script:LogPath = Join-Path $script:LogDir 'net-failover.log'
$script:DedicatedProbeIp = '119.29.29.29'
$script:DedicatedProbePrefix = '119.29.29.29/32'

. (Join-Path $PSScriptRoot 'net-failover-lib.ps1')

function Write-FailoverLog {
    param([string]$Message)
    if ($CheckOnly -or $DryRun) { return }
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) {
            [void](New-Item -ItemType Directory -Path $script:LogDir -Force)
        }
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
        if ((Test-Path -LiteralPath $script:LogPath) -and ((Get-Item -LiteralPath $script:LogPath).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $script:LogPath -Tail 800 -Encoding UTF8
            Set-Content -LiteralPath $script:LogPath -Value $tail -Encoding UTF8
        }
    } catch { }
}

function Write-JsonAtomicFile {
    param([string]$Path, $Data, [int]$Depth = 6)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $tmp = $Path + '.tmp'
    $json = $Data | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-CurrentProxyMode {
    if (Test-Path -LiteralPath $script:ModeStatePath) {
        try {
            $ms = Get-Content -LiteralPath $script:ModeStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($ms -and $ms.mode) { return [string]$ms.mode }
        } catch { }
    }
    return 'perapp'
}

function Read-PersistedFailoverState {
    if (-not (Test-Path -LiteralPath $script:FailoverStatePath)) { return $null }
    try {
        return (Get-Content -LiteralPath $script:FailoverStatePath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Save-PersistedFailoverState {
    param([hashtable]$State, $Eth, $Wlan)
    $obj = [ordered]@{
        active_role         = [string]$State.active_role
        orig_wlan_metric    = $State.orig_wlan_metric
        orig_wlan_auto      = [string]$State.orig_wlan_auto
        orig_eth_metric     = $State.orig_eth_metric
        orig_eth_auto       = [string]$State.orig_eth_auto
        failover_metric     = $State.failover_metric
        failover_eth_metric = $State.failover_eth_metric
        eth_if_index        = if ($Eth) { [int]$Eth.ifIndex } else { $null }
        wlan_if_index       = if ($Wlan) { [int]$Wlan.ifIndex } else { $null }
        last_action         = [string]$State.last_action
        last_reason         = [string]$State.last_reason
        updated             = (Get-Date).ToString('o')
    }
    Write-JsonAtomicFile -Path $script:FailoverStatePath -Data $obj -Depth 6
}

function Convert-NicRecord {
    param($Adapter, $IpIf, $DefaultRoute)
    $ifMetric = if ($IpIf -and $null -ne $IpIf.InterfaceMetric) { [int]$IpIf.InterfaceMetric } else { $null }
    $autoMetric = if ($IpIf) { [string]$IpIf.AutomaticMetric } else { '' }
    $routeMetric = if ($DefaultRoute -and $null -ne $DefaultRoute.RouteMetric) { [int]$DefaultRoute.RouteMetric } else { $null }
    $nextHop = if ($DefaultRoute) { [string]$DefaultRoute.NextHop } else { '' }
    $effMetric = if ($null -ne $ifMetric -and $null -ne $routeMetric) { $ifMetric + $routeMetric } else { $ifMetric }
    $avail = ([string]$Adapter.Status -eq 'Up') -and (-not [string]::IsNullOrWhiteSpace($nextHop))
    return [PSCustomObject]@{
        ifIndex         = [int]$Adapter.ifIndex
        Name            = [string]$Adapter.Name
        Description     = [string]$Adapter.InterfaceDescription
        Status          = [string]$Adapter.Status
        PhysicalMedia   = [string]$Adapter.PhysicalMediaType
        NextHop         = $nextHop
        InterfaceMetric = $ifMetric
        RouteMetric     = $routeMetric
        EffectiveMetric = $effMetric
        AutomaticMetric = $autoMetric
        Available       = [bool]$avail
    }
}

function Get-DualNicSnapshot {
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    $ipIfs = @{}
    foreach ($ip in @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        $ipIfs[[int]$ip.ifIndex] = $ip
    }
    $defRoutes = @{}
    foreach ($rt in @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue | Sort-Object RouteMetric)) {
        $idx = [int]$rt.ifIndex
        if (-not $defRoutes.ContainsKey($idx)) {
            $defRoutes[$idx] = $rt
        }
    }

    $ethCandidates = @()
    $wlanCandidates = @()
    foreach ($ad in $adapters) {
        $nm = [string]$ad.Name
        $desc = [string]$ad.InterfaceDescription
        $pm = [string]$ad.PhysicalMediaType
        if ($nm -match '蓝牙|Bluetooth|PerAppTun|Wintun|Loopback|本地连接\*' -or $pm -match 'BlueTooth' -or $desc -match 'Wintun|TAP-Windows|Hyper-V Virtual') {
            continue
        }
        $idx = [int]$ad.ifIndex
        $rec = Convert-NicRecord -Adapter $ad -IpIf $ipIfs[$idx] -DefaultRoute $defRoutes[$idx]
        if ($nm -match 'WLAN|Wi-Fi' -or $pm -match '802\.11' -or $desc -match 'Wi-Fi|Wireless') {
            $wlanCandidates += $rec
        } elseif ($nm -match '以太网|Ethernet' -or $pm -eq '802.3') {
            $ethCandidates += $rec
        }
    }

    $eth = ($ethCandidates | Where-Object { $_.Available } | Sort-Object @{ Expression = { if ($_.Name -match '以太网|Ethernet') { 0 } else { 1 } } }, EffectiveMetric | Select-Object -First 1)
    if (-not $eth) {
        $eth = ($ethCandidates | Sort-Object @{ Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { if ($_.Name -match '以太网|Ethernet') { 0 } else { 1 } } } | Select-Object -First 1)
    }

    $wlan = ($wlanCandidates | Where-Object { $_.Available } | Sort-Object @{ Expression = { if ($_.Name -match 'WLAN|Wi-Fi') { 0 } else { 1 } } }, EffectiveMetric | Select-Object -First 1)
    if (-not $wlan) {
        $wlan = ($wlanCandidates | Sort-Object @{ Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { if ($_.Name -match 'WLAN|Wi-Fi') { 0 } else { 1 } } } | Select-Object -First 1)
    }

    return [PSCustomObject]@{
        Ethernet = $eth
        Wlan     = $wlan
    }
}

function Test-TcpEndpoint {
    param(
        [Parameter(Mandatory)][string]$TargetHost,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 1500
    )
    $tcp = $null
    $ar = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect($TargetHost, $Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $tcp.EndConnect($ar)
            return [bool]$tcp.Connected
        }
        return $false
    } catch {
        return $false
    } finally {
        try { if ($ar -and $ar.AsyncWaitHandle) { $ar.AsyncWaitHandle.Close() } } catch { }
        try { if ($tcp) { $tcp.Close() } } catch { }
        try { if ($tcp) { $tcp.Dispose() } } catch { }
    }
}

function Test-DefaultInternet {
    if (Test-TcpEndpoint -TargetHost '223.5.5.5' -Port 443 -TimeoutMs 1500) { return $true }
    if (Test-TcpEndpoint -TargetHost '119.29.29.29' -Port 53 -TimeoutMs 1500) { return $true }
    return $false
}

function Test-EthernetDedicatedProbe {
    param(
        [Parameter(Mandatory)][int]$EthIfIndex,
        [Parameter(Mandatory)][string]$EthNextHop
    )
    if ([string]::IsNullOrWhiteSpace($EthNextHop)) { return $false }
    try {
        Remove-NetRoute -DestinationPrefix $script:DedicatedProbePrefix -InterfaceIndex $EthIfIndex -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue
        New-NetRoute -DestinationPrefix $script:DedicatedProbePrefix -InterfaceIndex $EthIfIndex -NextHop $EthNextHop -RouteMetric 1 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
        return (Test-TcpEndpoint -TargetHost $script:DedicatedProbeIp -Port 53 -TimeoutMs 1500)
    } catch {
        Write-FailoverLog ('dedicated probe error: ' + $_.Exception.Message)
        return $false
    } finally {
        Remove-NetRoute -DestinationPrefix $script:DedicatedProbePrefix -InterfaceIndex $EthIfIndex -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Set-NicMetricValue {
    param(
        [int]$IfIndex,
        $Metric,
        [string]$AutoMetric = 'Disabled'
    )
    if ($IfIndex -le 0) { return }
    if ($AutoMetric -eq 'Enabled') {
        Set-NetIPInterface -InterfaceIndex $IfIndex -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction Stop
    } elseif ($null -ne $Metric) {
        Set-NetIPInterface -InterfaceIndex $IfIndex -AddressFamily IPv4 -AutomaticMetric Disabled -InterfaceMetric ([int]$Metric) -ErrorAction Stop
    }
}

function Restore-NicMetrics {
    param($WlanIfIndex, $WlanMetric, [string]$WlanAuto, $EthIfIndex, $EthMetric, [string]$EthAuto)
    if ($null -ne $WlanIfIndex -and [int]$WlanIfIndex -gt 0) {
        try {
            Set-NicMetricValue -IfIndex ([int]$WlanIfIndex) -Metric $WlanMetric -AutoMetric $WlanAuto
        } catch {
            Write-FailoverLog ('restore WLAN metric failed: ' + $_.Exception.Message)
        }
    }
    if ($null -ne $EthMetric -and $null -ne $EthIfIndex -and [int]$EthIfIndex -gt 0) {
        try {
            Set-NicMetricValue -IfIndex ([int]$EthIfIndex) -Metric $EthMetric -AutoMetric $EthAuto
        } catch {
            Write-FailoverLog ('restore Ethernet metric failed: ' + $_.Exception.Message)
        }
    }
}

function Build-StatusReport {
    param([string]$ProxyMode, $DualNic, $Persisted, $DefaultOk, $StepResult = $null)
    return [ordered]@{
        ts                  = (Get-Date).ToString('o')
        proxy_mode          = $ProxyMode
        default_internet_ok = $DefaultOk
        ethernet            = $DualNic.Ethernet
        wlan                = $DualNic.Wlan
        persisted_state     = $Persisted
        decision            = $StepResult
    }
}

# ---------------------------------------------------------------- main

if ($CheckOnly) {
    $pm = Get-CurrentProxyMode
    $nics = Get-DualNicSnapshot
    $persisted = Read-PersistedFailoverState
    $defOk = Test-DefaultInternet
    Write-Output ((Build-StatusReport -ProxyMode $pm -DualNic $nics -Persisted $persisted -DefaultOk $defOk) | ConvertTo-Json -Depth 6 -Compress)
    exit 0
}

$mutex = $null
$haveMutex = $false
if (-not $DryRun) {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\PerAppProxyNetFailover')
    try { $haveMutex = $mutex.WaitOne(0, $false) } catch { $haveMutex = $true }
    if (-not $haveMutex) {
        Write-FailoverLog 'another net-failover instance is already running, exit'
        exit 0
    }
}

try {
    $state = New-NetFailoverState
    $persisted = Read-PersistedFailoverState
    if ($persisted -and ([string]$persisted.active_role -eq 'wlan_failover')) {
        $state.active_role = 'wlan_failover'
        if ($null -ne $persisted.orig_wlan_metric) { $state.orig_wlan_metric = [int]$persisted.orig_wlan_metric }
        if ($persisted.orig_wlan_auto) { $state.orig_wlan_auto = [string]$persisted.orig_wlan_auto }
        if ($null -ne $persisted.orig_eth_metric) { $state.orig_eth_metric = [int]$persisted.orig_eth_metric }
        if ($persisted.orig_eth_auto) { $state.orig_eth_auto = [string]$persisted.orig_eth_auto }
        if ($null -ne $persisted.failover_metric) { $state.failover_metric = [int]$persisted.failover_metric }
        if ($null -ne $persisted.failover_eth_metric) { $state.failover_eth_metric = [int]$persisted.failover_eth_metric }
    }

    if ($Restore) {
        $nics = Get-DualNicSnapshot
        $wIdx = if ($persisted -and $null -ne $persisted.wlan_if_index) { [int]$persisted.wlan_if_index } elseif ($nics.Wlan) { [int]$nics.Wlan.ifIndex } else { $null }
        $eIdx = if ($persisted -and $null -ne $persisted.eth_if_index) { [int]$persisted.eth_if_index } elseif ($nics.Ethernet) { [int]$nics.Ethernet.ifIndex } else { $null }
        if ($DryRun) {
            Write-Output ((Build-StatusReport -ProxyMode (Get-CurrentProxyMode) -DualNic $nics -Persisted $persisted -DefaultOk (Test-DefaultInternet)) | ConvertTo-Json -Depth 6 -Compress)
            exit 0
        }
        Restore-NicMetrics -WlanIfIndex $wIdx -WlanMetric $state.orig_wlan_metric -WlanAuto $state.orig_wlan_auto -EthIfIndex $eIdx -EthMetric $state.orig_eth_metric -EthAuto $state.orig_eth_auto
        $state.active_role = 'ethernet'
        $state.eth_fail_count = 0
        $state.eth_recover_count = 0
        $state.orig_eth_metric = $null
        $state.failover_metric = $null
        $state.failover_eth_metric = $null
        $state.last_action = 'manual_restore'
        $state.last_reason = 'restore_flag'
        Save-PersistedFailoverState -State $state -Eth $nics.Ethernet -Wlan $nics.Wlan
        Write-FailoverLog 'manual restore completed'
        Write-Output ((Build-StatusReport -ProxyMode (Get-CurrentProxyMode) -DualNic (Get-DualNicSnapshot) -Persisted (Read-PersistedFailoverState) -DefaultOk (Test-DefaultInternet)) | ConvertTo-Json -Depth 6 -Compress)
        exit 0
    }

    do {
        $pm = Get-CurrentProxyMode
        $nics = Get-DualNicSnapshot
        $eth = $nics.Ethernet
        $wlan = $nics.Wlan
        $wlanAvail = [bool]($wlan -and $wlan.Available)
        $ethMetric = if ($eth -and $null -ne $eth.EffectiveMetric) { [int]$eth.EffectiveMetric } else { 25 }
        $wlanMetric = if ($wlan -and $null -ne $wlan.EffectiveMetric) { [int]$wlan.EffectiveMetric } else { 30 }
        $ethAuto = if ($eth -and $eth.AutomaticMetric) { [string]$eth.AutomaticMetric } else { 'Enabled' }
        $wlanAuto = if ($wlan -and $wlan.AutomaticMetric) { [string]$wlan.AutomaticMetric } else { 'Enabled' }

        $ethInternetOk = $null
        $ethProbeOk = $null
        if ($pm -ne 'tun') {
            if ([string]$state.active_role -eq 'ethernet') {
                $ethInternetOk = Test-DefaultInternet
            } else {
                if ($wlanAvail -and $eth -and $eth.Status -eq 'Up' -and $eth.NextHop) {
                    if ($DryRun) {
                        $ethProbeOk = $false
                    } else {
                        $ethProbeOk = Test-EthernetDedicatedProbe -EthIfIndex ([int]$eth.ifIndex) -EthNextHop ([string]$eth.NextHop)
                    }
                } elseif ($wlanAvail) {
                    $ethProbeOk = $false
                }
            }
        }

        $res = Step-NetFailover `
            -State $state `
            -ProxyMode $pm `
            -WlanAvailable $wlanAvail `
            -EthInternetOk $ethInternetOk `
            -EthProbeOk $ethProbeOk `
            -EthMetric $ethMetric `
            -WlanMetric $wlanMetric `
            -EthAutoMetric $ethAuto `
            -WlanAutoMetric $wlanAuto `
            -Now (Get-Date)

        if ($DryRun) {
            Write-Output ((Build-StatusReport -ProxyMode $pm -DualNic $nics -Persisted $persisted -DefaultOk $ethInternetOk -StepResult $res) | ConvertTo-Json -Depth 6 -Compress)
            break
        }

        if ($res.Action -eq 'switch_to_wlan' -and $wlan) {
            Write-FailoverLog ("switch_to_wlan: eth_if=$($eth.ifIndex) eth_metric=$ethMetric wlan_if=$($wlan.ifIndex) orig_wlan=$wlanMetric target_wlan=$($res.TargetWlanMetric) target_eth=$($res.TargetEthMetric)")
            Save-PersistedFailoverState -State $state -Eth $eth -Wlan $wlan
            try {
                if ($null -ne $res.TargetEthMetric -and $eth) {
                    Set-NicMetricValue -IfIndex ([int]$eth.ifIndex) -Metric ([int]$res.TargetEthMetric) -AutoMetric 'Disabled'
                }
                Set-NicMetricValue -IfIndex ([int]$wlan.ifIndex) -Metric ([int]$res.TargetWlanMetric) -AutoMetric 'Disabled'
                Start-Sleep -Milliseconds 300
                $verifyOk = Test-DefaultInternet
                if (-not $verifyOk) {
                    $rev = Revert-NetFailoverOnWlanFail -State $state -Now (Get-Date)
                    Restore-NicMetrics -WlanIfIndex ([int]$wlan.ifIndex) -WlanMetric $rev.RestoreWlanMetric -WlanAuto $rev.RestoreWlanAuto -EthIfIndex $(if ($eth) { [int]$eth.ifIndex } else { $null }) -EthMetric $rev.RestoreEthMetric -EthAuto $rev.RestoreEthAuto
                    Save-PersistedFailoverState -State $state -Eth $eth -Wlan $wlan
                    Write-FailoverLog 'switch_to_wlan verify FAILED -> reverted to ethernet (60s cooldown)'
                } else {
                    Write-FailoverLog 'switch_to_wlan verify OK'
                }
            } catch {
                Write-FailoverLog ('switch_to_wlan error: ' + $_.Exception.Message + ' -> reverting')
                $rev = Revert-NetFailoverOnWlanFail -State $state -Now (Get-Date)
                Restore-NicMetrics -WlanIfIndex ([int]$wlan.ifIndex) -WlanMetric $rev.RestoreWlanMetric -WlanAuto $rev.RestoreWlanAuto -EthIfIndex $(if ($eth) { [int]$eth.ifIndex } else { $null }) -EthMetric $rev.RestoreEthMetric -EthAuto $rev.RestoreEthAuto
                Save-PersistedFailoverState -State $state -Eth $eth -Wlan $wlan
            }
        } elseif ($res.Action -eq 'restore_ethernet') {
            $wIdx = if ($wlan) { [int]$wlan.ifIndex } elseif ($persisted -and $null -ne $persisted.wlan_if_index) { [int]$persisted.wlan_if_index } else { $null }
            $eIdx = if ($eth) { [int]$eth.ifIndex } elseif ($persisted -and $null -ne $persisted.eth_if_index) { [int]$persisted.eth_if_index } else { $null }
            Restore-NicMetrics -WlanIfIndex $wIdx -WlanMetric $res.RestoreWlanMetric -WlanAuto $res.RestoreWlanAuto -EthIfIndex $eIdx -EthMetric $res.RestoreEthMetric -EthAuto $res.RestoreEthAuto
            Save-PersistedFailoverState -State $state -Eth $eth -Wlan $wlan
            Write-FailoverLog ("restore_ethernet: reason=$($res.Reason) wlan_if=$wIdx restore_wlan=$($res.RestoreWlanMetric)/$($res.RestoreWlanAuto)")
        }

        if ($Once) {
            Write-Output ((Build-StatusReport -ProxyMode $pm -DualNic $nics -Persisted (Read-PersistedFailoverState) -DefaultOk $ethInternetOk -StepResult $res) | ConvertTo-Json -Depth 6 -Compress)
            break
        }
        Start-Sleep -Seconds ([Math]::Max(2, [int]$res.NextIntervalSec))
    } while ($true)
} finally {
    if ($haveMutex -and $mutex) {
        try { $mutex.ReleaseMutex() } catch { }
    }
    if ($mutex) {
        try { $mutex.Dispose() } catch { }
    }
}
