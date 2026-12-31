# Elevated scheduled task installer/verifier for \PerAppProxy-NetFailover.
# Supports dot-sourcing for offline Test-NetFailoverTask unit tests.
param(
    [string]$TaskName = 'PerAppProxy-NetFailover',
    [string]$ScriptPath = '',
    [switch]$CheckOnly,
    [switch]$Uninstall
)

function Get-TaskField {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Test-NetFailoverTask {
    param($Task)
    $issues = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $Task) {
        return [PSCustomObject]@{ Ok = $false; Exists = $false; Issues = @('task_not_found'); Summary = [ordered]@{} }
    }
    $principal = Get-TaskField -Obj $Task -Name 'Principal'
    $settings = Get-TaskField -Obj $Task -Name 'Settings'

    $runLevel = [string](Get-TaskField -Obj $principal -Name 'RunLevel')
    $etl = [string](Get-TaskField -Obj $settings -Name 'ExecutionTimeLimit')
    $disBat = [bool](Get-TaskField -Obj $settings -Name 'DisallowStartIfOnBatteries')
    $stopBat = [bool](Get-TaskField -Obj $settings -Name 'StopIfGoingOnBatteries')
    $rcRaw = Get-TaskField -Obj $settings -Name 'RestartCount'
    $rc = if ($null -ne $rcRaw) { [int]$rcRaw } else { 0 }
    $ri = [string](Get-TaskField -Obj $settings -Name 'RestartInterval')
    $mi = [string](Get-TaskField -Obj $settings -Name 'MultipleInstances')

    if ($runLevel -ne 'Highest') { $issues.Add("RunLevel=$runLevel (expected Highest)") }
    if ($etl -ne 'PT0S') { $issues.Add("ExecutionTimeLimit=$etl (expected PT0S)") }
    if ($disBat) { $issues.Add('DisallowStartIfOnBatteries=True (expected False)') }
    if ($stopBat) { $issues.Add('StopIfGoingOnBatteries=True (expected False)') }
    if ($rc -lt 999) { $issues.Add("RestartCount=$rc (expected >=999)") }
    if ($ri -ne 'PT1M') { $issues.Add("RestartInterval=$ri (expected PT1M)") }
    if ($mi -ne 'IgnoreNew') { $issues.Add("MultipleInstances=$mi (expected IgnoreNew)") }

    return [PSCustomObject]@{
        Ok      = ($issues.Count -eq 0)
        Exists  = $true
        Issues  = @($issues)
        Summary = [ordered]@{
            RunLevel                   = $runLevel
            ExecutionTimeLimit         = $etl
            DisallowStartIfOnBatteries = $disBat
            StopIfGoingOnBatteries     = $stopBat
            RestartCount               = $rc
            RestartInterval            = $ri
            MultipleInstances          = $mi
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) {
        $ScriptPath = Join-Path $PSScriptRoot 'net-failover.ps1'
    }

    if ($CheckOnly) {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $chk = Test-NetFailoverTask -Task $t
        Write-Output ($chk | ConvertTo-Json -Depth 6 -Compress)
        exit $(if ($chk.Ok) { 0 } else { 2 })
    }

    if ($Uninstall) {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($t) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
            Write-Output (@{ Ok = $true; Action = 'uninstalled'; Task = $TaskName } | ConvertTo-Json -Compress)
        } else {
            Write-Output (@{ Ok = $true; Action = 'absent'; Task = $TaskName } | ConvertTo-Json -Compress)
        }
        exit 0
    }

    $srcMain = $ScriptPath
    $srcLib = Join-Path (Split-Path -Parent $srcMain) 'net-failover-lib.ps1'
    if (-not (Test-Path -LiteralPath $srcMain)) {
        throw "找不到守卫脚本: $srcMain"
    }
    if (-not (Test-Path -LiteralPath $srcLib)) {
        throw "找不到守卫库脚本: $srcLib"
    }

    # Security boundary (v2.3+): SYSTEM task MUST only execute from admin-ACL %ProgramFiles%\PerAppProxy\
    $appRoot = Split-Path -Parent (Split-Path -Parent $srcMain)
    $deployDir = Join-Path $env:ProgramFiles 'PerAppProxy'
    if (-not (Test-Path -LiteralPath $deployDir)) {
        [void](New-Item -ItemType Directory -Path $deployDir -Force)
    }
    $dstMain = Join-Path $deployDir 'net-failover.ps1'
    $dstLib = Join-Path $deployDir 'net-failover-lib.ps1'
    Copy-Item -LiteralPath $srcMain -Destination $dstMain -Force
    Copy-Item -LiteralPath $srcLib -Destination $dstLib -Force

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argsStr = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dstMain`" -AppRoot `"$appRoot`""
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argsStr
    $triggers = @(
        (New-ScheduledTaskTrigger -AtStartup),
        (New-ScheduledTaskTrigger -AtLogOn)
    )
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest

    [void](Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force -ErrorAction Stop)
    $after = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    $chkAfter = Test-NetFailoverTask -Task $after
    Write-Output ($chkAfter | ConvertTo-Json -Depth 6 -Compress)
    exit $(if ($chkAfter.Ok) { 0 } else { 1 })
}
