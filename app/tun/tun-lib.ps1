# Shared helper library for PerAppProxy v2.3 elevated TUN helper.
# Deployed to %ProgramFiles%\PerAppProxy\tun-lib.ps1 (admin-only ACL).
# v2.3: reparse-point path safety, recover self-heal, IPv6 anti-leak config checks,
#       pure-mode bare/restore support and stricter ProxyBridge stop verification.

function Write-JsonAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Data,
        [int]$Depth = 10
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $tmp = $Path + '.tmp'
    $json = $Data | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-TunLog {
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [Parameter(Mandatory)][string]$Message
    )
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
        if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $LogPath -Tail 800 -Encoding UTF8
            Set-Content -LiteralPath $LogPath -Value $tail -Encoding UTF8
        }
    } catch { }
}

function Get-ObjProp {
    param(
        $Obj,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Get-ObjKeys {
    param($Obj)
    if ($null -eq $Obj) { return @() }
    if ($Obj -is [System.Collections.IDictionary]) {
        return @($Obj.Keys | ForEach-Object { [string]$_ })
    }
    if ($Obj -is [pscustomobject]) {
        return @($Obj.PSObject.Properties | ForEach-Object { [string]$_.Name })
    }
    return @()
}

function Has-ObjProp {
    param(
        $Obj,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) {
        return [bool]$Obj.Contains($Name)
    }
    return ($null -ne $Obj.PSObject.Properties[$Name])
}

function Get-NormalizedFullPath {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
    return [IO.Path]::GetFullPath($PathValue).TrimEnd('\')
}

function Test-PathChainNoReparse {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$MustExist
    )
    # Walks every component from drive root down to the target. Rejects symlinks /
    # junctions (FileAttributes.ReparsePoint) anywhere in the chain to stop the
    # elevated helper from being tricked into reading attacker-controlled files.
    $full = ''
    try { $full = Get-NormalizedFullPath -PathValue $Path } catch {
        return [PSCustomObject]@{ Safe = $false; BadPath = [string]$Path; Reason = 'invalid path' }
    }
    if ([string]::IsNullOrWhiteSpace($full)) {
        return [PSCustomObject]@{ Safe = $false; BadPath = ''; Reason = 'empty path' }
    }
    $root = [IO.Path]::GetPathRoot($full)
    if ([string]::IsNullOrWhiteSpace($root)) {
        return [PSCustomObject]@{ Safe = $false; BadPath = $full; Reason = 'path has no root' }
    }
    $rest = $full.Substring($root.Length).Trim('\')
    $chain = New-Object 'System.Collections.Generic.List[string]'
    $chain.Add($root)
    $prefix = $root.TrimEnd('\')
    if ($rest) {
        foreach ($p in $rest.Split('\')) {
            if ([string]::IsNullOrEmpty($p)) { continue }
            $prefix = $prefix + '\' + $p
            $chain.Add($prefix)
        }
    }
    for ($i = 0; $i -lt $chain.Count; $i++) {
        $itemPath = $chain[$i]
        $isLast = ($i -eq ($chain.Count - 1))
        $item = $null
        try { $item = Get-Item -LiteralPath $itemPath -Force -ErrorAction Stop } catch { $item = $null }
        if ($null -eq $item) {
            if ($MustExist) {
                $reason = if ($isLast) { 'path does not exist' } else { 'parent directory does not exist' }
                return [PSCustomObject]@{ Safe = $false; BadPath = $itemPath; Reason = $reason }
            }
            return [PSCustomObject]@{ Safe = $true; BadPath = ''; Reason = '' }
        }
        $attrs = [int]$item.Attributes
        if (($attrs -band [int][IO.FileAttributes]::ReparsePoint) -ne 0) {
            return [PSCustomObject]@{ Safe = $false; BadPath = $itemPath; Reason = 'reparse point (symlink/junction) in path chain' }
        }
        $linkType = ''
        try { $linkType = [string]$item.LinkType } catch { }
        if ($linkType) {
            return [PSCustomObject]@{ Safe = $false; BadPath = $itemPath; Reason = ('link type ' + $linkType) }
        }
    }
    return [PSCustomObject]@{ Safe = $true; BadPath = ''; Reason = '' }
}

function Invoke-TunConfigKeyScan {
    param(
        $Node,
        [string]$JsonPath,
        [System.Collections.Generic.List[string]]$Errors
    )
    if ($null -eq $Node) { return }
    if ($Node -is [string] -or $Node -is [ValueType]) { return }

    if ($Node -is [System.Collections.IList] -or ($Node -is [array])) {
        $i = 0
        foreach ($item in $Node) {
            $childPath = '{0}[{1}]' -f $JsonPath, $i
            Invoke-TunConfigKeyScan -Node $item -JsonPath $childPath -Errors $Errors
            $i++
        }
        return
    }

    $keys = Get-ObjKeys -Obj $Node
    $bannedExact = @('path', 'output', 'external_ui', 'external_ui_download_url', 'external_ui_download_detour', 'directory', 'working_directory', 'cache_file')
    foreach ($k in $keys) {
        $childPath = if ([string]::IsNullOrEmpty($JsonPath)) { $k } else { $JsonPath + '.' + $k }
        $kl = $k.ToLowerInvariant()
        $isAllowedPath = ($childPath -eq 'log.output') -or ($childPath -match '^route\.rule_set\[\d+\]\.path$')
        if (-not $isAllowedPath) {
            if (($bannedExact -contains $kl) -or $kl.EndsWith('_path') -or $kl.StartsWith('external_ui')) {
                $Errors.Add("forbidden key at '$childPath'")
            }
        }
        $val = $null
        if ($Node -is [System.Collections.IDictionary]) {
            $val = $Node[$k]
        } else {
            $prop = $Node.PSObject.Properties[$k]
            if ($null -ne $prop) { $val = $prop.Value }
        }
        Invoke-TunConfigKeyScan -Node $val -JsonPath $childPath -Errors $Errors
    }
}

function Test-TunConfig {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$TunHome = ''
    )
    if ([string]::IsNullOrWhiteSpace($TunHome)) {
        $TunHome = Join-Path $env:ProgramData 'PerAppProxy'
    }
    $errors = New-Object 'System.Collections.Generic.List[string]'

    $cfgObj = $Config
    if ($Config -is [string]) {
        try {
            $cfgObj = $Config | ConvertFrom-Json
        } catch {
            $errors.Add('invalid JSON: ' + $_.Exception.Message)
            return [PSCustomObject]@{ Ok = $false; Errors = @($errors) }
        }
    }

    if ($null -eq $cfgObj) {
        $errors.Add('config object is null')
        return [PSCustomObject]@{ Ok = $false; Errors = @($errors) }
    }

    $tunHomeNorm = Get-NormalizedFullPath -PathValue $TunHome

    # 1. inbounds: exactly [tun(PerAppTun, auto_route=true), mixed(127.0.0.1)]
    $inbounds = @(Get-ObjProp -Obj $cfgObj -Name 'inbounds')
    if ($inbounds.Count -ne 2) {
        $errors.Add("inbounds count must be 2, got $($inbounds.Count)")
    } else {
        $in0 = $inbounds[0]
        $in1 = $inbounds[1]
        if ((Get-ObjProp $in0 'type') -ne 'tun') {
            $errors.Add('inbounds[0].type must be tun')
        }
        if ((Get-ObjProp $in0 'interface_name') -ne 'PerAppTun') {
            $errors.Add('inbounds[0].interface_name must be PerAppTun')
        }
        if ((Get-ObjProp $in0 'auto_route') -ne $true) {
            $errors.Add('inbounds[0].auto_route must be true')
        }
        if ((Get-ObjProp $in1 'type') -ne 'mixed') {
            $errors.Add('inbounds[1].type must be mixed')
        }
        if ((Get-ObjProp $in1 'listen') -ne '127.0.0.1') {
            $errors.Add('inbounds[1].listen must be 127.0.0.1')
        }
        $mport = Get-ObjProp $in1 'listen_port'
        try {
            $mportInt = [int]$mport
            if ($mportInt -lt 1024 -or $mportInt -gt 65535) {
                $errors.Add("inbounds[1].listen_port out of range: $mportInt")
            }
        } catch {
            $errors.Add('inbounds[1].listen_port must be integer')
        }
        $tunAddrs = @(Get-ObjProp -Obj $in0 -Name 'address')
        $hasV4 = $false
        $hasV6 = $false
        foreach ($a in $tunAddrs) {
            $as = [string]$a
            if ($as -match '^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$') { $hasV4 = $true }
            elseif ($as -match '^[0-9a-fA-F:]+/\d{1,3}$') { $hasV6 = $true }
        }
        if (-not $hasV4) { $errors.Add('inbounds[0].address must include an IPv4 CIDR') }
        if (-not $hasV6) { $errors.Add('inbounds[0].address must include an IPv6 CIDR (IPv6 takeover anti-leak)') }
    }

    # 2. experimental: only clash_api with external_controller == 127.0.0.1:9090
    $exp = Get-ObjProp -Obj $cfgObj -Name 'experimental'
    if ($null -eq $exp) {
        $errors.Add('missing experimental section')
    } else {
        foreach ($k in (Get-ObjKeys -Obj $exp)) {
            if ($k -ne 'clash_api') {
                $errors.Add("experimental.$k is not allowed")
            }
        }
        $clash = Get-ObjProp -Obj $exp -Name 'clash_api'
        if ($null -eq $clash) {
            $errors.Add('missing experimental.clash_api')
        } else {
            $allowedClashKeys = @('external_controller', 'access_control_allow_origin', 'access_control_allow_private_network')
            foreach ($ck in (Get-ObjKeys -Obj $clash)) {
                if ($allowedClashKeys -notcontains $ck) {
                    $errors.Add("experimental.clash_api.$ck is not allowed")
                }
            }
            if ((Get-ObjProp $clash 'external_controller') -ne '127.0.0.1:9090') {
                $errors.Add('experimental.clash_api.external_controller must be 127.0.0.1:9090')
            }
        }
    }

    # 3. log.output exact match under TunHome\logs\core-tun.log
    $logObj = Get-ObjProp -Obj $cfgObj -Name 'log'
    $logOut = [string](Get-ObjProp -Obj $logObj -Name 'output')
    $expectedLog = Get-NormalizedFullPath -PathValue (Join-Path $tunHomeNorm 'logs\core-tun.log')
    if ([string]::IsNullOrWhiteSpace($logOut)) {
        $errors.Add('log.output is required')
    } elseif ($logOut -match '\.\.') {
        $errors.Add('log.output must not contain ..')
    } else {
        try {
            $actualLog = Get-NormalizedFullPath -PathValue $logOut
            if (-not $actualLog.Equals($expectedLog, [StringComparison]::OrdinalIgnoreCase)) {
                $errors.Add("log.output must equal $expectedLog, got $actualLog")
            }
        } catch {
            $errors.Add("log.output is not a valid path: $logOut")
        }
    }

    # 4. route.rule_set local binary .srs strictly inside TunHome\rules\
    $routeObj = Get-ObjProp -Obj $cfgObj -Name 'route'
    $expectedRulesPrefix = (Get-NormalizedFullPath -PathValue (Join-Path $tunHomeNorm 'rules')) + '\'
    if (Has-ObjProp -Obj $routeObj -Name 'rule_set') {
        $rsRaw = $null
        if ($routeObj -is [System.Collections.IDictionary]) {
            $rsRaw = $routeObj['rule_set']
        } else {
            $rsProp = $routeObj.PSObject.Properties['rule_set']
            if ($null -ne $rsProp) { $rsRaw = $rsProp.Value }
        }
        $rsList = if ($null -ne $rsRaw) { @($rsRaw) } else { @() }
        $idx = 0
        foreach ($rs in $rsList) {
            if ((Get-ObjProp $rs 'type') -ne 'local') {
                $errors.Add("route.rule_set[$idx].type must be local")
            }
            if ((Get-ObjProp $rs 'format') -ne 'binary') {
                $errors.Add("route.rule_set[$idx].format must be binary")
            }
            $rp = [string](Get-ObjProp $rs 'path')
            if ([string]::IsNullOrWhiteSpace($rp)) {
                $errors.Add("route.rule_set[$idx].path is required")
            } elseif ($rp -match '\.\.') {
                $errors.Add("route.rule_set[$idx].path must not contain ..")
            } else {
                try {
                    $rpNorm = [IO.Path]::GetFullPath($rp)
                    if (-not $rpNorm.StartsWith($expectedRulesPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                        $errors.Add("route.rule_set[$idx].path must be inside $expectedRulesPrefix, got $rpNorm")
                    } elseif (-not $rpNorm.EndsWith('.srs', [StringComparison]::OrdinalIgnoreCase)) {
                        $errors.Add("route.rule_set[$idx].path must end with .srs")
                    }
                } catch {
                    $errors.Add("route.rule_set[$idx].path is invalid: $rp")
                }
            }
            $idx++
        }
    }

    # 4b. v2.3 TUN anti-leak route rules: DNS hijack (protocol dns + port 53) and IPv6 reject
    $routeRules = @(Get-ObjProp -Obj $routeObj -Name 'rules')
    $hasHijackDnsProto = $false
    $hasHijackDnsPort53 = $false
    $hasIpv6Reject = $false
    foreach ($rr in $routeRules) {
        $ract = [string](Get-ObjProp -Obj $rr -Name 'action')
        if ($ract -eq 'hijack-dns') {
            if ([string](Get-ObjProp -Obj $rr -Name 'protocol') -eq 'dns') { $hasHijackDnsProto = $true }
            $pp = @(Get-ObjProp -Obj $rr -Name 'port')
            foreach ($p in $pp) {
                if ([string]$p -eq '53') { $hasHijackDnsPort53 = $true }
            }
        }
        if (($ract -eq 'reject' -or $ract -eq 'block') -and ([string](Get-ObjProp -Obj $rr -Name 'ip_version') -eq '6')) {
            $hasIpv6Reject = $true
        }
    }
    if (-not $hasHijackDnsProto) { $errors.Add('route.rules must hijack protocol dns') }
    if (-not $hasHijackDnsPort53) { $errors.Add('route.rules must hijack destination port 53 (IPv4/IPv6 DNS leak guard)') }
    if (-not $hasIpv6Reject) { $errors.Add('route.rules must reject global IPv6 (ip_version=6 reject) to prevent IPv6 bypass') }

    # 4c. v2.3 split DNS: ipv4_only + explicit AAAA reject
    $dnsObj = Get-ObjProp -Obj $cfgObj -Name 'dns'
    if ($null -eq $dnsObj) {
        $errors.Add('missing dns section')
    } else {
        if ([string](Get-ObjProp -Obj $dnsObj -Name 'strategy') -ne 'ipv4_only') {
            $errors.Add('dns.strategy must be ipv4_only')
        }
        $dnsRules = @(Get-ObjProp -Obj $dnsObj -Name 'rules')
        $hasAaaaReject = $false
        foreach ($dr in $dnsRules) {
            $dact = [string](Get-ObjProp -Obj $dr -Name 'action')
            if ($dact -ne 'reject' -and $dact -ne 'block') { continue }
            $qt = @(Get-ObjProp -Obj $dr -Name 'query_type')
            foreach ($q in $qt) {
                if (([string]$q).ToUpperInvariant() -eq 'AAAA') { $hasAaaaReject = $true }
            }
        }
        if (-not $hasAaaaReject) { $errors.Add('dns.rules must reject AAAA queries (IPv6 anti-leak)') }
        $dnsServers = @(Get-ObjProp -Obj $dnsObj -Name 'servers')
        foreach ($ds in $dnsServers) {
            if ([string](Get-ObjProp -Obj $ds -Name 'type') -eq 'local') {
                $errors.Add('dns.servers must not use local resolver in TUN mode')
            }
        }
    }

    # 5. outbounds allowed types
    $allowedOutTypes = @('selector', 'urltest', 'vless', 'trojan', 'vmess', 'shadowsocks', 'hysteria2', 'direct')
    $outbounds = @(Get-ObjProp -Obj $cfgObj -Name 'outbounds')
    if ($outbounds.Count -eq 0) {
        $errors.Add('outbounds must not be empty')
    } else {
        $oi = 0
        foreach ($ob in $outbounds) {
            $ot = [string](Get-ObjProp $ob 'type')
            if ($allowedOutTypes -notcontains $ot) {
                $errors.Add("outbounds[$oi].type '$ot' is not allowed")
            }
            $oi++
        }
    }

    # 6. recursive banned key scan
    Invoke-TunConfigKeyScan -Node $cfgObj -JsonPath '' -Errors $errors

    return [PSCustomObject]@{
        Ok     = ($errors.Count -eq 0)
        Errors = @($errors)
    }
}

function Test-TunAdapterPresent {
    param([string]$Name = 'PerAppTun')
    try {
        foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.Name -eq $Name) { return $true }
        }
    } catch { }
    return $false
}

function Test-TunAdapterUp {
    param([string]$Name = 'PerAppTun')
    try {
        foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.Name -eq $Name -and $nic.OperationalStatus -eq [Net.NetworkInformation.OperationalStatus]::Up) {
                return $true
            }
        }
    } catch { }
    return $false
}

function Stop-TunCore {
    param(
        [Parameter(Mandatory)][string]$TunHome,
        [Parameter(Mandatory)][string]$SingBoxExe,
        [string]$AdapterName = 'PerAppTun',
        [int]$WaitSec = 6
    )
    $pidFile = Join-Path $TunHome 'run\tun-core.pid'
    if (Test-Path -LiteralPath $pidFile) {
        try {
            $savedPid = [int]((Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8).Trim())
            if ($savedPid -gt 0) {
                $p = Get-Process -Id $savedPid -ErrorAction SilentlyContinue
                if ($p -and $p.ProcessName -ieq 'sing-box') {
                    if (-not $p.Path -or ($p.Path -ieq $SingBoxExe)) {
                        Stop-Process -Id $savedPid -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        } catch { }
    }

    try {
        Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path -ieq $SingBoxExe) } |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }

    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue

    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-TunAdapterPresent -Name $AdapterName)) { break }
        Start-Sleep -Milliseconds 250
    }

    # Always remove Wintun PnP devices (including non-present ghost instances) so repeated TUN starts work.
    try {
        $devs = Get-PnpDevice -ErrorAction SilentlyContinue |
            Where-Object { $_.FriendlyName -eq $AdapterName -or $_.FriendlyName -match 'sing-tun' -or ($_.InstanceId -like 'SWD\WINTUN*' -and -not $_.FriendlyName) }
        foreach ($d in @($devs)) {
            if ($d.InstanceId) {
                & pnputil.exe /remove-device $d.InstanceId | Out-Null
            }
        }
        if (@($devs).Count -gt 0) { Start-Sleep -Milliseconds 500 }
    } catch { }

    $pnpResidue = $false
    try {
        $pnpResidue = [bool](@(Get-PnpDevice -ErrorAction SilentlyContinue |
            Where-Object { $_.FriendlyName -eq $AdapterName -or $_.FriendlyName -match 'sing-tun' }).Count -gt 0)
    } catch { }

    return [PSCustomObject]@{
        AdapterResidue = ([bool](Test-TunAdapterPresent -Name $AdapterName)) -or $pnpResidue
    }
}

function Stop-UserCore {
    param(
        [Parameter(Mandatory)][string]$AppRoot,
        [int]$WaitSec = 5
    )
    $userExe = Join-Path $AppRoot 'app\sing-box.exe'
    # Security (v2.3): elevated helper must not write or delete anything inside the
    # user-writable AppRoot (including state\core.pid). The medium-integrity
    # controller owns that pid file and removes it in its own Stop-Core path.
    try {
        Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path -ieq $userExe) } |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }

    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
        $l18080 = @(Get-NetTCPConnection -State Listen -LocalPort 18080 -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -eq '127.0.0.1' })
        $l9090 = @(Get-NetTCPConnection -State Listen -LocalPort 9090 -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -eq '127.0.0.1' })
        if ($l18080.Count -eq 0 -and $l9090.Count -eq 0) {
            return $true
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Stop-ProxyBridgeLayer {
    param([int]$WaitSec = 8)
    try {
        Get-Process -Name @('ProxyBridge_CLI', 'ProxyBridge') -ErrorAction SilentlyContinue |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }

    $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
    if (-not $svc) {
        return [PSCustomObject]@{ Ok = $false; Error = 'ProxyBridgeSvc not found' }
    }
    try {
        Set-Service -Name 'ProxyBridgeSvc' -StartupType Manual -ErrorAction Stop
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = 'Set-Service Manual failed: ' + $_.Exception.Message }
    }
    try {
        if ($svc.Status -ne 'Stopped') {
            Stop-Service -Name 'ProxyBridgeSvc' -Force -ErrorAction Stop
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = 'Stop-Service failed: ' + $_.Exception.Message }
    }

    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
        $pbProcs = @(Get-Process -Name @('ProxyBridge_CLI', 'ProxyBridge') -ErrorAction SilentlyContinue)
        foreach ($pp in $pbProcs) {
            try { Stop-Process -Id $pp.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
        $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Stopped' -and $pbProcs.Count -eq 0) {
            return [PSCustomObject]@{ Ok = $true; Error = '' }
        }
        Start-Sleep -Milliseconds 250
    }
    return [PSCustomObject]@{ Ok = $false; Error = 'ProxyBridgeSvc did not reach Stopped or ProxyBridge process still running within timeout' }
}

function Restore-ProxyBridge {
    param([int]$WaitSec = 8)
    # Never start ProxyBridge.exe GUI from elevated helper (medium-integrity controller owns GUI).
    $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
    if (-not $svc) {
        return [PSCustomObject]@{ Ok = $false; Error = 'ProxyBridgeSvc not found' }
    }
    try {
        Set-Service -Name 'ProxyBridgeSvc' -StartupType Automatic -ErrorAction Stop
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = 'Set-Service Automatic failed: ' + $_.Exception.Message }
    }
    try {
        if ($svc.Status -ne 'Running') {
            Start-Service -Name 'ProxyBridgeSvc' -ErrorAction Stop
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = 'Start-Service failed: ' + $_.Exception.Message }
    }

    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            return [PSCustomObject]@{ Ok = $true; Error = '' }
        }
        Start-Sleep -Milliseconds 250
    }
    return [PSCustomObject]@{ Ok = $false; Error = 'ProxyBridgeSvc did not reach Running within timeout' }
}

function Test-TunConnectivity {
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path -LiteralPath $curl)) { $curl = 'curl.exe' }

    $gOk = $false
    $gLast = ''
    for ($i = 1; $i -le 2; $i++) {
        $code = & $curl -s -o NUL -m 6 -w '%{http_code}' --noproxy '*' 'https://www.google.com/generate_204' 2>&1 | Out-String
        $gLast = $code.Trim()
        if ($LASTEXITCODE -eq 0 -and $gLast -eq '204') {
            $gOk = $true
            break
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $gOk) {
        return [PSCustomObject]@{
            Ok         = $false
            FailedStep = 'probe-google-204'
            Detail     = "google generate_204 failed (got '$gLast')"
        }
    }

    $bOk = $false
    $bLast = ''
    for ($i = 1; $i -le 2; $i++) {
        $code = & $curl -s -o NUL -m 6 -w '%{http_code}' --noproxy '*' 'https://www.baidu.com' 2>&1 | Out-String
        $bLast = $code.Trim()
        if ($LASTEXITCODE -eq 0 -and $bLast -eq '200') {
            $bOk = $true
            break
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $bOk) {
        return [PSCustomObject]@{
            Ok         = $false
            FailedStep = 'probe-baidu-200'
            Detail     = "baidu check failed (got '$bLast')"
        }
    }

    return [PSCustomObject]@{
        Ok         = $true
        FailedStep = ''
        Detail     = 'google=204 baidu=200'
    }
}

function Get-PnpWintunState {
    param([string]$AdapterName = 'PerAppTun')
    $any = 0
    $ghost = 0
    try {
        $devs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            $_.FriendlyName -eq $AdapterName -or $_.FriendlyName -match 'sing-tun' -or ($_.InstanceId -like 'SWD\WINTUN*')
        })
        $any = $devs.Count
        foreach ($d in $devs) {
            $present = $true
            try {
                if ($null -ne $d.Present) { $present = [bool]$d.Present }
                else { $present = ([string]$d.Status -eq 'OK') }
            } catch { }
            if (-not $present) { $ghost++ }
        }
    } catch { }
    return [PSCustomObject]@{ Any = $any; Ghost = $ghost }
}

function Test-ElevatedTunCoreRunning {
    param(
        [Parameter(Mandatory)][string]$TunHome,
        [Parameter(Mandatory)][string]$SingBoxExe
    )
    $pidFile = Join-Path $TunHome 'run\tun-core.pid'
    if (Test-Path -LiteralPath $pidFile) {
        try {
            $savedPid = [int]((Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8).Trim())
            if ($savedPid -gt 0) {
                $p = Get-Process -Id $savedPid -ErrorAction SilentlyContinue
                if ($p -and $p.ProcessName -ieq 'sing-box') {
                    if (-not $p.Path -or ($p.Path -ieq $SingBoxExe)) { return $true }
                }
            }
        } catch { }
    }
    try {
        $hit = Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ($_.Path -ieq $SingBoxExe) } |
            Select-Object -First 1
        if ($hit) { return $true }
    } catch { }
    return $false
}

function Get-TunRecoverSignals {
    param(
        [Parameter(Mandatory)][string]$TunHome,
        [Parameter(Mandatory)][string]$SingBoxExe,
        [string]$AdapterName = 'PerAppTun'
    )
    $pnp = Get-PnpWintunState -AdapterName $AdapterName
    $svcStatus = 'Missing'
    $svcStart = ''
    try {
        $svc = Get-Service -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
        if ($svc) {
            $svcStatus = [string]$svc.Status
            try { $svcStart = [string]$svc.StartType } catch { $svcStart = '' }
        }
    } catch { }
    return [PSCustomObject]@{
        TunAdapterPresent   = (Test-TunAdapterPresent -Name $AdapterName)
        PnpWintunCount      = [int]$pnp.Any
        PnpWintunGhostCount = [int]$pnp.Ghost
        ElevatedCoreRunning = (Test-ElevatedTunCoreRunning -TunHome $TunHome -SingBoxExe $SingBoxExe)
        PbSvcStatus         = $svcStatus
        PbSvcStartType      = $svcStart
    }
}

function Get-RecoverAnomalyList {
    param(
        [string]$TargetMode = 'perapp',
        $Signals
    )
    if ([string]::IsNullOrWhiteSpace($TargetMode)) { $TargetMode = 'perapp' }
    if (@('perapp', 'tun', 'game', 'pure') -notcontains $TargetMode) { $TargetMode = 'perapp' }
    $list = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $Signals) { return @() }

    $tunPresent = [bool]$Signals.TunAdapterPresent
    $pnpAny = 0
    if ($null -ne $Signals.PnpWintunCount) { $pnpAny = [int]$Signals.PnpWintunCount }
    $pnpGhost = 0
    if ($null -ne $Signals.PnpWintunGhostCount) { $pnpGhost = [int]$Signals.PnpWintunGhostCount }
    $elevCore = [bool]$Signals.ElevatedCoreRunning
    $pbSvcStatus = [string]$Signals.PbSvcStatus
    $pbSvcStart = [string]$Signals.PbSvcStartType

    if ($TargetMode -ne 'tun') {
        if ($tunPresent) { $list.Add('orphan_tun_adapter') }
        if ($pnpAny -gt 0) { $list.Add('wintun_pnp_residue') }
    } elseif ($pnpGhost -gt 0) {
        $list.Add('wintun_pnp_ghost')
    }

    if ($elevCore -and ($TargetMode -ne 'tun' -or (-not $tunPresent))) {
        $list.Add('zombie_tun_core')
    }

    if (($TargetMode -eq 'perapp' -or $TargetMode -eq 'game') -and (($pbSvcStatus -eq 'Stopped' -or $pbSvcStatus -eq 'StopPending') -or $pbSvcStart -eq 'Manual')) {
        $list.Add('proxybridge_service_stuck')
    }

    return @($list.ToArray())
}

function Invoke-TunRecover {
    param(
        [string]$TargetMode = 'perapp',
        [Parameter(Mandatory)][hashtable]$Ops
    )
    # Ops: GetSignals() -> signals object; StopTunCore() -> {AdapterResidue}; RestoreProxyBridge() -> {Ok, Error}
    $steps = New-Object 'System.Collections.Generic.List[object]'
    $signals = $null
    if ($Ops.ContainsKey('GetSignals') -and $null -ne $Ops['GetSignals']) {
        $signals = & $Ops['GetSignals']
    }
    $anomalies = @(Get-RecoverAnomalyList -TargetMode $TargetMode -Signals $signals)
    if ($anomalies.Count -eq 0) {
        return [PSCustomObject]@{
            Ok             = $true
            ActionTaken    = $false
            Anomalies      = @()
            AdapterResidue = $false
            Error          = ''
            FailedStep     = ''
            Steps          = @()
        }
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $stopRes = & $Ops['StopTunCore']
    $sw.Stop()
    $adapterResidue = [bool]$stopRes.AdapterResidue
    $steps.Add([ordered]@{
        name = 'recover-stop-tun-core'
        ok   = (-not $adapterResidue)
        ms   = [int]$sw.ElapsedMilliseconds
    })
    if ($adapterResidue) {
        return [PSCustomObject]@{
            Ok             = $false
            ActionTaken    = $true
            Anomalies      = $anomalies
            AdapterResidue = $true
            Error          = 'PerAppTun / WINTUN residue remains after recover cleanup'
            FailedStep     = 'recover-stop-tun-core'
            Steps          = $steps.ToArray()
        }
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $pbRes = & $Ops['RestoreProxyBridge']
    $sw.Stop()
    $pbOk = [bool]$pbRes.Ok
    $steps.Add([ordered]@{
        name = 'recover-restore-proxybridge'
        ok   = $pbOk
        ms   = [int]$sw.ElapsedMilliseconds
    })
    if (-not $pbOk) {
        return [PSCustomObject]@{
            Ok             = $false
            ActionTaken    = $true
            Anomalies      = $anomalies
            AdapterResidue = $false
            Error          = [string]$pbRes.Error
            FailedStep     = 'recover-restore-proxybridge'
            Steps          = $steps.ToArray()
        }
    }

    return [PSCustomObject]@{
        Ok             = $true
        ActionTaken    = $true
        Anomalies      = $anomalies
        AdapterResidue = $false
        Error          = ''
        FailedStep     = ''
        Steps          = $steps.ToArray()
    }
}

function Test-TunActionAllowed {
    param([string]$Action)
    return (@('start', 'stop', 'restart', 'bare', 'restore', 'recover') -ccontains $Action)
}

function Test-TunTargetModeValid {
    param([string]$Mode)
    return (@('perapp', 'tun', 'game', 'pure') -ccontains $Mode)
}
