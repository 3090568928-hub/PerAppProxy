$ErrorActionPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$state = Join-Path $root 'state'
$pidPath = Join-Path $state 'controller.pid'
$uiServer = Join-Path $PSScriptRoot 'ui_server.py'

$pyw = Join-Path $root 'runtime\python\pythonw.exe'
if (-not (Test-Path -LiteralPath $pyw)) {
    $cmd = Get-Command pythonw.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $pyw = $cmd.Source }
}

function Test-ControllerAlive {
    if (-not (Test-Path -LiteralPath $pidPath)) { return $false }
    try {
        $id = [int]((Get-Content -LiteralPath $pidPath -Raw -Encoding UTF8).Trim())
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        return ($null -ne $p)
    } catch { return $false }
}

if (-not (Test-ControllerAlive)) {
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    Start-Process -FilePath $wscript -ArgumentList @('//nologo', (Join-Path $PSScriptRoot 'run-hidden.vbs')) -WindowStyle Hidden
    Start-Sleep -Milliseconds 1200
}

if ((Test-Path -LiteralPath $pyw) -and (Test-Path -LiteralPath $uiServer)) {
    Start-Process -FilePath $pyw -ArgumentList @($uiServer) -WorkingDirectory $root
} else {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show('找不到 PerAppProxy 运行组件（runtime\python\pythonw.exe 或 ui_server.py）。', 'PerAppProxy') | Out-Null
}
