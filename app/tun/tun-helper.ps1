# Fixed-path elevated TUN/pure helper for PerAppProxy v2.3.
# Invoked ONLY by scheduled task \PerAppProxy-Tun with zero command-line arguments.
# Trusts only admin-protected %ProgramData%\PerAppProxy\install.json for AppRoot.
#
# v2.3 security + self-heal:
#  - Result file is written to admin-only %ProgramData%\PerAppProxy\run\tun-result.json.
#    This helper NEVER writes any file inside the user-writable AppRoot (prevents
#    symlink / junction arbitrary file overwrite privilege escalation).
#  - Every user-dir input (state\tun-request.json, config\sing-box.tun.json,
#    config\rules\*.srs and all ancestor dirs) is checked for FileAttributes.ReparsePoint
#    before reading; any symlink/junction is rejected and logged.
#  - Strict action whitelist: start | stop | restart | bare | restore | recover.
#    bare = pure mode (clean TUN/Wintun + stop ProxyBridge.exe/service Manual+Stopped)
#    restore = pure -> perapp/game (idempotent TUN cleanup + restore ProxyBridge Automatic+Running)
#    recover = boot self-heal (detect orphan TUN/WINTUN/zombie core/PB stuck and restore safe perapp)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'tun-lib.ps1')

$tunHome = Join-Path $env:ProgramData 'PerAppProxy'
$installPath = Join-Path $tunHome 'install.json'
$runDir = Join-Path $tunHome 'run'
$rulesDir = Join-Path $tunHome 'rules'
$logsDir = Join-Path $tunHome 'logs'
$logPath = Join-Path $logsDir 'tun-helper.log'
$singBoxExe = Join-Path $PSScriptRoot 'sing-box.exe'
$stagedCfg = Join-Path $runDir 'sing-box.tun.json'
$pidFile = Join-Path $runDir 'tun-core.pid'
$resultPath = Join-Path $runDir 'tun-result.json'

foreach ($d in @($runDir, $rulesDir, $logsDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        [void](New-Item -ItemType Directory -Path $d -Force)
    }
}

$mutex = New-Object System.Threading.Mutex($false, 'Global\PerAppProxyTunHelper')
$haveMutex = $false
try {
    $haveMutex = $mutex.WaitOne(1000, $false)
} catch [System.Threading.AbandonedMutexException] {
    $haveMutex = $true
}
if (-not $haveMutex) {
    Write-TunLog -LogPath $logPath -Message 'helper busy: mutex already held'
    exit 3
}

$steps = New-Object 'System.Collections.Generic.List[object]'
$reqId = ''
$action = ''
$targetMode = ''
$corePid = $null
$adapterResidue = $false

function Add-StepResult {
    param([string]$Name, [bool]$Ok, [int]$Ms)
    $steps.Add([ordered]@{
        name = $Name
        ok   = $Ok
        ms   = $Ms
    })
}

function Assert-SafeInputPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label,
        [switch]$MustExist
    )
    $chk = Test-PathChainNoReparse -Path $Path -MustExist:$MustExist
    if (-not $chk.Safe) {
        $msg = "reparse point rejected ($Label): $($chk.Reason) [$($chk.BadPath)]"
        Write-TunLog -LogPath $logPath -Message $msg
        throw $msg
    }
    return $chk
}

function Save-HelperResult {
    param(
        [bool]$Ok,
        [string]$ErrMsg = '',
        [string]$FailedStep = '',
        [string[]]$Anomalies = @(),
        [bool]$ActionTaken = $false
    )
    if ([string]::IsNullOrWhiteSpace($resultPath)) { return }
    $payload = [ordered]@{
        req_id          = $reqId
        action          = $action
        target_mode     = $targetMode
        ok              = $Ok
        error           = $ErrMsg
        failed_step     = $FailedStep
        core_pid        = $corePid
        adapter_residue = [bool]$adapterResidue
        anomalies       = @($Anomalies)
        action_taken    = [bool]$ActionTaken
        steps           = $steps.ToArray()
        ts              = (Get-Date).ToString('o')
    }
    try {
        Write-JsonAtomic -Path $resultPath -Data $payload -Depth 6
    } catch {
        Write-TunLog -LogPath $logPath -Message ('failed writing result: ' + $_.Exception.Message)
    }
}

try {
    if (-not (Test-Path -LiteralPath $installPath)) {
        throw "missing install.json: $installPath"
    }
    $ic = Test-PathChainNoReparse -Path $installPath -MustExist
    if (-not $ic.Safe) {
        throw "reparse point rejected (install.json): $($ic.Reason) [$($ic.BadPath)]"
    }
    $install = Get-Content -LiteralPath $installPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $appRoot = [string]$install.app_root
    if ([string]::IsNullOrWhiteSpace($appRoot) -or -not [IO.Path]::IsPathRooted($appRoot)) {
        throw "invalid app_root in install.json: $appRoot"
    }
    # Verify every component of app_root (and target) has no reparse point BEFORE touching user dir.
    [void](Assert-SafeInputPath -Path $appRoot -Label 'app_root' -MustExist)

    $reqPath = Join-Path $appRoot 'state\tun-request.json'
    [void](Assert-SafeInputPath -Path $reqPath -Label 'tun-request.json' -MustExist)

    $req = Get-Content -LiteralPath $reqPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $action = [string]$req.action
    $reqId = [string]$req.req_id
    if (-not (Test-TunActionAllowed -Action $action)) {
        throw "invalid action: $action"
    }
    if ($reqId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
        throw "invalid req_id: $reqId"
    }
    $hasTargetMode = $false
    if ($null -ne $req.PSObject.Properties['target_mode']) { $hasTargetMode = $true }
    $rawTarget = ''
    if ($hasTargetMode) { $rawTarget = [string]$req.target_mode }
    if ([string]::IsNullOrWhiteSpace($rawTarget)) {
        $targetMode = 'perapp'
    } elseif (-not (Test-TunTargetModeValid -Mode $rawTarget)) {
        throw "invalid target_mode: $rawTarget"
    } else {
        $targetMode = $rawTarget
    }

    Write-TunLog -LogPath $logPath -Message "req=$reqId action=$action target=$targetMode start"

    if ($action -eq 'stop') {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $stopRes = Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe
        $adapterResidue = [bool]$stopRes.AdapterResidue
        $sw.Stop()
        Add-StepResult -Name 'stop-tun-core' -Ok (-not $adapterResidue) -Ms ([int]$sw.ElapsedMilliseconds)

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pbRes = Restore-ProxyBridge
        $sw.Stop()
        Add-StepResult -Name 'restore-proxybridge' -Ok ([bool]$pbRes.Ok) -Ms ([int]$sw.ElapsedMilliseconds)

        if (-not $pbRes.Ok) {
            Save-HelperResult -Ok $false -ErrMsg $pbRes.Error -FailedStep 'restore-proxybridge'
            Write-TunLog -LogPath $logPath -Message "req=$reqId stop failed: $($pbRes.Error)"
            exit 1
        }
        Save-HelperResult -Ok $true -ErrMsg $(if ($adapterResidue) { 'PerAppTun adapter residue detected' } else { '' })
        Write-TunLog -LogPath $logPath -Message "req=$reqId stop ok residue=$adapterResidue"
        exit 0
    }

    if ($action -eq 'bare') {
        # Enter pure mode: clean TUN/Wintun/PnP ghosts first, then stop ProxyBridge layer (Manual+Stopped).
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $stopRes = Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe
        $adapterResidue = [bool]$stopRes.AdapterResidue
        $sw.Stop()
        Add-StepResult -Name 'bare-stop-tun-core' -Ok (-not $adapterResidue) -Ms ([int]$sw.ElapsedMilliseconds)
        if ($adapterResidue) {
            $err = 'PerAppTun / WINTUN residue remains after bare cleanup'
            Save-HelperResult -Ok $false -ErrMsg $err -FailedStep 'bare-stop-tun-core'
            Write-TunLog -LogPath $logPath -Message "req=$reqId bare failed: $err"
            exit 1
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pbRes = Stop-ProxyBridgeLayer -WaitSec 8
        $sw.Stop()
        Add-StepResult -Name 'bare-stop-proxybridge' -Ok ([bool]$pbRes.Ok) -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $pbRes.Ok) {
            Save-HelperResult -Ok $false -ErrMsg ([string]$pbRes.Error) -FailedStep 'bare-stop-proxybridge'
            Write-TunLog -LogPath $logPath -Message "req=$reqId bare failed: $($pbRes.Error)"
            exit 1
        }
        Save-HelperResult -Ok $true
        Write-TunLog -LogPath $logPath -Message "req=$reqId bare ok residue=False"
        exit 0
    }

    if ($action -eq 'restore') {
        # Leave pure mode: idempotent TUN cleanup, then ProxyBridgeSvc Automatic + Running.
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $stopRes = Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe
        $adapterResidue = [bool]$stopRes.AdapterResidue
        $sw.Stop()
        Add-StepResult -Name 'restore-stop-tun-core' -Ok (-not $adapterResidue) -Ms ([int]$sw.ElapsedMilliseconds)

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pbRes = Restore-ProxyBridge
        $sw.Stop()
        Add-StepResult -Name 'restore-proxybridge' -Ok ([bool]$pbRes.Ok) -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $pbRes.Ok) {
            Save-HelperResult -Ok $false -ErrMsg ([string]$pbRes.Error) -FailedStep 'restore-proxybridge'
            Write-TunLog -LogPath $logPath -Message "req=$reqId restore failed: $($pbRes.Error)"
            exit 1
        }
        Save-HelperResult -Ok $true -ErrMsg $(if ($adapterResidue) { 'PerAppTun adapter residue detected' } else { '' })
        Write-TunLog -LogPath $logPath -Message "req=$reqId restore ok residue=$adapterResidue"
        exit 0
    }

    if ($action -eq 'recover') {
        $ops = @{
            GetSignals         = { Get-TunRecoverSignals -TunHome $tunHome -SingBoxExe $singBoxExe }
            StopTunCore        = { Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe }
            RestoreProxyBridge = { Restore-ProxyBridge }
        }
        $rr = Invoke-TunRecover -TargetMode $targetMode -Ops $ops
        foreach ($s in @($rr.Steps)) { $steps.Add($s) }
        $adapterResidue = [bool]$rr.AdapterResidue
        $anoms = @($rr.Anomalies)
        if (-not $rr.Ok) {
            Save-HelperResult -Ok $false -ErrMsg ([string]$rr.Error) -FailedStep ([string]$rr.FailedStep) -Anomalies $anoms -ActionTaken ([bool]$rr.ActionTaken)
            Write-TunLog -LogPath $logPath -Message "req=$reqId recover failed step=$($rr.FailedStep) err=$($rr.Error) anomalies=$($anoms -join ',')"
            exit 1
        }
        Save-HelperResult -Ok $true -Anomalies $anoms -ActionTaken ([bool]$rr.ActionTaken)
        Write-TunLog -LogPath $logPath -Message "req=$reqId recover ok anomalies=$($anoms -join ',') action_taken=$($rr.ActionTaken)"
        exit 0
    }

    # start / restart: s1 validate copied config and rules BEFORE mutating system
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $srcCfg = Join-Path $appRoot 'config\sing-box.tun.json'
    $cfgChk = Test-PathChainNoReparse -Path $srcCfg
    if (-not $cfgChk.Safe) {
        $err = "reparse point rejected (sing-box.tun.json): $($cfgChk.Reason) [$($cfgChk.BadPath)]"
        Write-TunLog -LogPath $logPath -Message $err
        throw $err
    }
    if (-not (Test-Path -LiteralPath $srcCfg)) {
        throw "missing candidate config: $srcCfg"
    }
    if (-not (Test-Path -LiteralPath $singBoxExe)) {
        throw "missing sing-box binary: $singBoxExe"
    }

    # Verify all rule-set files BEFORE copying anything from the user dir.
    $srcRulesDir = Join-Path $appRoot 'config\rules'
    $safeRuleFiles = New-Object 'System.Collections.Generic.List[object]'
    if (Test-Path -LiteralPath $srcRulesDir) {
        $rdChk = Test-PathChainNoReparse -Path $srcRulesDir
        if (-not $rdChk.Safe) {
            $err = "reparse point rejected (config\rules): $($rdChk.Reason) [$($rdChk.BadPath)]"
            Write-TunLog -LogPath $logPath -Message $err
            throw $err
        }
        foreach ($rf in @(Get-ChildItem -LiteralPath $srcRulesDir -Filter '*.srs' -File -ErrorAction SilentlyContinue)) {
            $rfChk = Test-PathChainNoReparse -Path $rf.FullName -MustExist
            if (-not $rfChk.Safe) {
                $err = "reparse point rejected ($($rf.Name)): $($rfChk.Reason) [$($rfChk.BadPath)]"
                Write-TunLog -LogPath $logPath -Message $err
                throw $err
            }
            $safeRuleFiles.Add($rf)
        }
    }

    Copy-Item -LiteralPath $srcCfg -Destination $stagedCfg -Force
    foreach ($rf in $safeRuleFiles) {
        Copy-Item -LiteralPath $rf.FullName -Destination (Join-Path $rulesDir $rf.Name) -Force
    }

    $cfgText = Get-Content -LiteralPath $stagedCfg -Raw -Encoding UTF8
    $val = Test-TunConfig -Config $cfgText -TunHome $tunHome
    if (-not $val.Ok) {
        $sw.Stop()
        $err = 'whitelist rejected: ' + ($val.Errors -join '; ')
        Add-StepResult -Name 's1-validate' -Ok $false -Ms ([int]$sw.ElapsedMilliseconds)
        Save-HelperResult -Ok $false -ErrMsg $err -FailedStep 's1-validate'
        Write-TunLog -LogPath $logPath -Message "req=$reqId $err"
        exit 1
    }

    $checkOut = & $singBoxExe check -c $stagedCfg 2>&1 | Out-String
    $checkCode = $LASTEXITCODE
    $sw.Stop()
    if ($checkCode -ne 0 -or $checkOut -match '(?i)\bFATAL\b') {
        $err = "sing-box check failed (rc=$checkCode): " + $checkOut.Trim()
        Add-StepResult -Name 's1-validate' -Ok $false -Ms ([int]$sw.ElapsedMilliseconds)
        Save-HelperResult -Ok $false -ErrMsg $err -FailedStep 's1-validate'
        Write-TunLog -LogPath $logPath -Message "req=$reqId $err"
        exit 1
    }
    if ($checkOut -match '(?i)\bWARN\b') {
        Write-TunLog -LogPath $logPath -Message ("req=$reqId check warn: " + $checkOut.Trim())
    }
    Add-StepResult -Name 's1-validate' -Ok $true -Ms ([int]$sw.ElapsedMilliseconds)

    # s2..s7 mutate system; any failure triggers internal rollback
    $failedStep = ''
    $failedErr = ''
    try {
        if ($action -eq 'restart') {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $sr = Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe
            $sw.Stop()
            Add-StepResult -Name 's2-stop-old-tun' -Ok (-not $sr.AdapterResidue) -Ms ([int]$sw.ElapsedMilliseconds)
            if ($sr.AdapterResidue) {
                $failedStep = 's2-stop-old-tun'
                throw 'existing PerAppTun adapter could not be removed'
            }
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $portsFree = Stop-UserCore -AppRoot $appRoot -WaitSec 5
        $sw.Stop()
        Add-StepResult -Name 's3-stop-user-core' -Ok $portsFree -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $portsFree) {
            $failedStep = 's3-stop-user-core'
            throw 'ports 18080/9090 still occupied after stopping user core'
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pbStop = Stop-ProxyBridgeLayer -WaitSec 8
        $sw.Stop()
        Add-StepResult -Name 's4-stop-proxybridge' -Ok ([bool]$pbStop.Ok) -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $pbStop.Ok) {
            $failedStep = 's4-stop-proxybridge'
            throw $pbStop.Error
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $proc = Start-Process -FilePath $singBoxExe -ArgumentList @('run', '-c', $stagedCfg, '-D', $runDir) -WorkingDirectory $runDir -WindowStyle Hidden -PassThru
        $corePid = [int]$proc.Id
        [IO.File]::WriteAllText($pidFile, [string]$corePid, (New-Object System.Text.UTF8Encoding($false)))
        $sw.Stop()
        Add-StepResult -Name 's5-start-tun-core' -Ok $true -Ms ([int]$sw.ElapsedMilliseconds)

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $deadline = (Get-Date).AddSeconds(12)
        $ready = $false
        do {
            Start-Sleep -Milliseconds 250
            if ($proc.HasExited) {
                break
            }
            $up = Test-TunAdapterUp -Name 'PerAppTun'
            $l18080 = @(Get-NetTCPConnection -State Listen -LocalPort 18080 -ErrorAction SilentlyContinue | Where-Object { [int]$_.OwningProcess -eq $corePid })
            $l9090 = @(Get-NetTCPConnection -State Listen -LocalPort 9090 -ErrorAction SilentlyContinue | Where-Object { [int]$_.OwningProcess -eq $corePid })
            if ($up -and $l18080.Count -gt 0 -and $l9090.Count -gt 0) {
                $ready = $true
                break
            }
        } while ((Get-Date) -lt $deadline)
        $sw.Stop()
        Add-StepResult -Name 's6-wait-tun-ready' -Ok $ready -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $ready) {
            $failedStep = 's6-wait-tun-ready'
            $detail = if ($proc.HasExited) { "TUN core exited early (code=$($proc.ExitCode))" } else { 'PerAppTun or ports 18080/9090 not ready within 12s' }
            throw $detail
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $probe = Test-TunConnectivity
        $sw.Stop()
        Add-StepResult -Name 's7-probe' -Ok ([bool]$probe.Ok) -Ms ([int]$sw.ElapsedMilliseconds)
        if (-not $probe.Ok) {
            $failedStep = $probe.FailedStep
            throw $probe.Detail
        }

        Save-HelperResult -Ok $true
        Write-TunLog -LogPath $logPath -Message "req=$reqId action=$action ok pid=$corePid"
        exit 0
    } catch {
        $failedErr = $_.Exception.Message
        if (-not $failedStep) { $failedStep = 's2-s7-error' }
        Write-TunLog -LogPath $logPath -Message "req=$reqId failed at ${failedStep}: $failedErr; rolling back"
        try {
            $rbStop = Stop-TunCore -TunHome $tunHome -SingBoxExe $singBoxExe
            $adapterResidue = [bool]$rbStop.AdapterResidue
        } catch {
            $adapterResidue = $true
        }
        $corePid = $null
        try { [void](Restore-ProxyBridge) } catch { }
        Save-HelperResult -Ok $false -ErrMsg $failedErr -FailedStep $failedStep
        exit 1
    }
} catch {
    $msg = $_.Exception.Message
    Write-TunLog -LogPath $logPath -Message "FATAL req=$reqId : $msg"
    Save-HelperResult -Ok $false -ErrMsg $msg -FailedStep 'init'
    exit 1
} finally {
    try { if ($haveMutex -and $mutex) { $mutex.ReleaseMutex() } } catch { }
}
