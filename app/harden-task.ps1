# Harden PerAppProxy-Controller scheduled task so Windows never kills it at 72h
# or on battery transitions, and auto-restarts it on failure.
# Supports dot-sourcing (for Test-HardenedTaskSettings offline unit tests).
param(
    [string]$TaskName = 'PerAppProxy-Controller',
    [string]$ScriptPath = '',
    [switch]$DryRun,
    [switch]$CheckOnly
)

function Get-TaskPropVal {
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

function Test-HardenedTaskSettings {
    param($Settings)
    $issues = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $Settings) {
        $issues.Add('missing_settings')
        return [PSCustomObject]@{
            Ok      = $false
            Issues  = @($issues)
            Summary = [ordered]@{}
        }
    }

    $etl = [string](Get-TaskPropVal -Obj $Settings -Name 'ExecutionTimeLimit')
    $disBat = [bool](Get-TaskPropVal -Obj $Settings -Name 'DisallowStartIfOnBatteries')
    $stopBat = [bool](Get-TaskPropVal -Obj $Settings -Name 'StopIfGoingOnBatteries')
    $rcRaw = Get-TaskPropVal -Obj $Settings -Name 'RestartCount'
    $rc = if ($null -ne $rcRaw) { [int]$rcRaw } else { 0 }
    $ri = [string](Get-TaskPropVal -Obj $Settings -Name 'RestartInterval')
    $mi = [string](Get-TaskPropVal -Obj $Settings -Name 'MultipleInstances')

    if ($etl -ne 'PT0S') {
        $issues.Add("ExecutionTimeLimit=$etl (expected PT0S)")
    }
    if ($disBat) {
        $issues.Add('DisallowStartIfOnBatteries=True (expected False)')
    }
    if ($stopBat) {
        $issues.Add('StopIfGoingOnBatteries=True (expected False)')
    }
    if ($rc -lt 999) {
        $issues.Add("RestartCount=$rc (expected >=999)")
    }
    if ($ri -ne 'PT1M') {
        $issues.Add("RestartInterval=$ri (expected PT1M)")
    }
    if ($mi -ne 'IgnoreNew') {
        $issues.Add("MultipleInstances=$mi (expected IgnoreNew)")
    }

    return [PSCustomObject]@{
        Ok      = ($issues.Count -eq 0)
        Issues  = @($issues)
        Summary = [ordered]@{
            ExecutionTimeLimit         = $etl
            DisallowStartIfOnBatteries = $disBat
            StopIfGoingOnBatteries     = $stopBat
            RestartCount               = $rc
            RestartInterval            = $ri
            MultipleInstances          = $mi
        }
    }
}

function Set-TaskSettingsViaCom {
    param(
        [Parameter(Mandatory)][string]$Name,
        [bool]$TryAtLogon = $true
    )
    $svc = New-Object -ComObject 'Schedule.Service'
    $svc.Connect()
    $folder = $svc.GetFolder('\')
    $task = $folder.GetTask($Name)
    $def = $task.Definition
    $s = $def.Settings
    $s.ExecutionTimeLimit = 'PT0S'
    $s.DisallowStartIfOnBatteries = $false
    $s.StopIfGoingOnBatteries = $false
    $s.RestartCount = 999
    $s.RestartInterval = 'PT1M'
    $s.MultipleInstances = 2  # TASK_INSTANCES_IGNORE_NEW

    $logonNote = ''
    if ($TryAtLogon) {
        try {
            $hasLogon = $false
            foreach ($tr in $def.Triggers) {
                if ($tr.Type -eq 9) { $hasLogon = $true; break } # TASK_TRIGGER_LOGON
            }
            if (-not $hasLogon) {
                $tLogon = $def.Triggers.Create(9)
                $tLogon.Enabled = $true
            }
        } catch {
            $logonNote = 'at_logon_trigger_skipped_non_admin'
        }
    }
    # TASK_CREATE_OR_UPDATE = 6, TASK_LOGON_INTERACTIVE_TOKEN = 3
    [void]$folder.RegisterTaskDefinition($Name, $def, 6, $null, $null, 3)
    return $logonNote
}

function Invoke-HardenScheduledTask {
    param(
        [string]$TaskName = 'PerAppProxy-Controller',
        [string]$ScriptPath = '',
        [switch]$DryRun,
        [switch]$CheckOnly
    )
    $planned = [ordered]@{
        ExecutionTimeLimit         = 'PT0S'
        DisallowStartIfOnBatteries = $false
        StopIfGoingOnBatteries     = $false
        RestartCount               = 999
        RestartInterval            = 'PT1M'
        MultipleInstances          = 'IgnoreNew'
        ScriptPath                 = $ScriptPath
    }
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $task) {
        if ($DryRun) {
            return [PSCustomObject]@{
                Ok      = $true
                Mode    = 'dryrun'
                Task    = $TaskName
                Issues  = @('task_not_found')
                Note    = 'no_changes_written'
                Planned = $planned
                Summary = [ordered]@{}
            }
        }
        return [PSCustomObject]@{
            Ok      = $false
            Mode    = if ($CheckOnly) { 'check' } else { 'apply' }
            Task    = $TaskName
            Issues  = @('task_not_found')
            Note    = ''
            Summary = [ordered]@{}
        }
    }

    $before = Test-HardenedTaskSettings -Settings $task.Settings
    if ($CheckOnly) {
        return [PSCustomObject]@{
            Ok      = [bool]$before.Ok
            Mode    = 'check'
            Task    = $TaskName
            Issues  = $before.Issues
            Note    = ''
            Summary = $before.Summary
        }
    }

    if ($DryRun) {
        return [PSCustomObject]@{
            Ok      = $true
            Mode    = 'dryrun'
            Task    = $TaskName
            Issues  = $before.Issues
            Note    = 'no_changes_written'
            Planned = $planned
            Summary = $before.Summary
        }
    }

    $noteParts = New-Object 'System.Collections.Generic.List[string]'
    $applied = $false
    try {
        $newSettings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -RestartCount 999 `
            -RestartInterval (New-TimeSpan -Minutes 1) `
            -MultipleInstances IgnoreNew
        [void](Set-ScheduledTask -TaskName $TaskName -Settings $newSettings -ErrorAction Stop)
        $applied = $true
    } catch {
        $noteParts.Add('set_scheduled_task_fallback:' + $_.Exception.Message)
        try {
            $comNote = Set-TaskSettingsViaCom -Name $TaskName -TryAtLogon:$true
            if ($comNote) { $noteParts.Add($comNote) }
            $applied = $true
        } catch {
            $noteParts.Add('com_fallback_failed:' + $_.Exception.Message)
        }
    }

    # Attempt optional AtLogOn trigger (non-admin accounts keep HKCU\Run\PerAppCore fallback).
    if ($applied) {
        try {
            $curTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            $hasLogon = $false
            foreach ($tr in @($curTask.Triggers)) {
                if ($tr -and $tr.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger') {
                    $hasLogon = $true
                    break
                }
            }
            if (-not $hasLogon) {
                $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
                $allTriggers = @($curTask.Triggers) + @($logonTrigger)
                [void](Set-ScheduledTask -TaskName $TaskName -Trigger $allTriggers -ErrorAction Stop)
                $noteParts.Add('at_logon_trigger_added')
            }
        } catch {
            $noteParts.Add('at_logon_trigger_kept_hkcu_run_fallback')
        }
    }

    $afterTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $after = Test-HardenedTaskSettings -Settings $(if ($afterTask) { $afterTask.Settings } else { $null })
    return [PSCustomObject]@{
        Ok      = ($applied -and $after.Ok)
        Mode    = 'apply'
        Task    = $TaskName
        Issues  = $after.Issues
        Note    = ($noteParts -join '; ')
        Summary = $after.Summary
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $res = Invoke-HardenScheduledTask -TaskName $TaskName -ScriptPath $ScriptPath -DryRun:$DryRun -CheckOnly:$CheckOnly
    Write-Output ($res | ConvertTo-Json -Depth 6 -Compress)
    if ($CheckOnly) {
        exit $(if ($res.Ok) { 0 } else { 2 })
    }
    exit $(if ($res.Ok) { 0 } else { 1 })
}
