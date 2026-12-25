param(
    [Parameter(Mandatory)][ValidateSet('perapp', 'tun', 'game', 'pure')][string]$Mode,
    [int]$TimeoutSec = 60
)

$ErrorActionPreference = 'Stop'
$appRoot = Split-Path -Parent $PSScriptRoot
$stateDir = Join-Path $appRoot 'state'
if (-not (Test-Path -LiteralPath $stateDir)) {
    [void](New-Item -ItemType Directory -Path $stateDir -Force)
}
$reqPath = Join-Path $stateDir 'mode-request.json'
$modeStatePath = Join-Path $stateDir 'mode.json'

$reqId = [guid]::NewGuid().ToString()
$reqObj = [ordered]@{
    req_id = $reqId
    mode   = $Mode
    source = 'cli'
    ts     = (Get-Date).ToString('o')
}
$tmp = $reqPath + '.tmp'
[IO.File]::WriteAllText($tmp, ($reqObj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
Move-Item -LiteralPath $tmp -Destination $reqPath -Force

$deadline = (Get-Date).AddSeconds($TimeoutSec)
$finalState = $null
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 300
    if (Test-Path -LiteralPath $modeStatePath) {
        try {
            $st = Get-Content -LiteralPath $modeStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st -and ([string]$st.req_id -eq $reqId) -and ([string]$st.phase -eq 'idle')) {
                $finalState = $st
                break
            }
        } catch { }
    }
}

if ($null -eq $finalState) {
    $out = [ordered]@{
        ok          = $false
        req_id      = $reqId
        target_mode = $Mode
        error       = "timeout waiting for controller after ${TimeoutSec}s"
    }
    Write-Output ($out | ConvertTo-Json -Depth 4 -Compress)
    exit 1
}

Write-Output ($finalState | ConvertTo-Json -Depth 6 -Compress)
if (([string]$finalState.mode -eq $Mode) -and (-not [bool]$finalState.rolled_back)) {
    exit 0
}
exit 1
