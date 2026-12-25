param(
    [switch]$Show
)

$ErrorActionPreference = 'Stop'
$script:AppRoot = Split-Path -Parent $PSScriptRoot
$script:StateDir = Join-Path $script:AppRoot 'state'
$script:ConfigDir = Join-Path $script:AppRoot 'config'
$script:LogDir = Join-Path $script:AppRoot 'logs'
$script:RoutingPath = Join-Path $script:ConfigDir 'routing.json'
$script:CoreCfg = Join-Path $script:ConfigDir 'sing-box.json'
$script:NextCfg = Join-Path $script:ConfigDir 'sing-box.next.json'
$script:CorePidPath = Join-Path $script:StateDir 'core.pid'
$script:ControllerPidPath = Join-Path $script:StateDir 'controller.pid'
$script:StatusPath = Join-Path $script:StateDir 'status.json'
$script:CoreLog = Join-Path $script:LogDir 'core.log'
$script:ControllerLog = Join-Path $script:LogDir 'controller.log'
$script:SingBox = Join-Path $script:AppRoot 'app\sing-box.exe'
$script:GenScript = Join-Path $script:AppRoot 'app\gen_config.py'
$script:OpenUiVbs = Join-Path $script:AppRoot 'app\open-ui.vbs'
$script:ProxyBridgeExe = 'C:\Program Files\ProxyBridge\ProxyBridge.exe'

function Resolve-PythonExe {
    $bundled = Join-Path $script:AppRoot 'runtime\python\python.exe'
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    throw '找不到 Python 运行环境（runtime\python\python.exe 缺失且系统未安装 Python）'
}
$script:Python = Resolve-PythonExe

foreach ($d in @($script:StateDir, $script:ConfigDir, $script:LogDir)) {
    if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
}

# ---------------------------------------------------------------- helpers

function Write-Log {
    param([string]$Message)
    try {
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:ControllerLog -Value $line -Encoding UTF8
        if ((Test-Path -LiteralPath $script:ControllerLog) -and ((Get-Item -LiteralPath $script:ControllerLog).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $script:ControllerLog -Tail 800 -Encoding UTF8
            Set-Content -LiteralPath $script:ControllerLog -Value $tail -Encoding UTF8
        }
    } catch { }
}

function Trim-CoreLog {
    try {
        if ((Test-Path -LiteralPath $script:CoreLog) -and ((Get-Item -LiteralPath $script:CoreLog).Length -gt 2MB)) {
            $tail = Get-Content -LiteralPath $script:CoreLog -Tail 800 -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($tail) { Set-Content -LiteralPath $script:CoreLog -Value $tail -Encoding UTF8 -ErrorAction SilentlyContinue }
        }
    } catch { }
}

function Read-Routing {
    if (-not (Test-Path -LiteralPath $script:RoutingPath)) {
        return [pscustomobject]@{
            enabled       = $true
            node_id       = ''
            auto_failover = $false
            selector_mode = $true
            v2rayN_dir    = ''
            local_port    = 18080
            clash_port    = 9090
        }
    }
    return (Get-Content -LiteralPath $script:RoutingPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Write-Routing {
    param($Routing)
    $json = $Routing | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($script:RoutingPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-CorePid {
    try {
        if (Test-Path -LiteralPath $script:CorePidPath) {
            return [int]((Get-Content -LiteralPath $script:CorePidPath -Raw -Encoding UTF8).Trim())
        }
    } catch { }
    return 0
}

function Get-ProcessPathFast {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return '' }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($p -and $p.Path) { return [string]$p.Path }
    } catch { }
    return ''
}

function Test-CoreRunning {
    param([switch]$CheckPort)
    $cpid = Get-CorePid
    if ($cpid -le 0) { return $false }
    $path = Get-ProcessPathFast -ProcessId $cpid
    if (-not $path -or $path -ine $script:SingBox) { return $false }
    if (-not $CheckPort) { return $true }
    $listen = Get-NetTCPConnection -State Listen -LocalPort ([int]$script:Routing.local_port) -ErrorAction SilentlyContinue
    foreach ($l in @($listen)) {
        if ([int]$l.OwningProcess -eq $cpid) { return $true }
    }
    return $false
}

function Save-Status {
    try {
        $alive = Test-CoreRunning
        $obj = [ordered]@{
            enabled  = [bool]$script:Routing.enabled
            state    = $script:Status.state
            message  = $script:Status.message
            core_pid = if ($alive) { Get-CorePid } else { $null }
            node_id  = $script:Routing.node_id
            port     = $script:Routing.local_port
            updated  = (Get-Date).ToString('o')
        }
        $json = $obj | ConvertTo-Json -Depth 4
        [IO.File]::WriteAllText($script:StatusPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Set-Status {
    param([string]$StateName, [string]$Message)
    $oldState = $script:Status.state
    $oldMsg = $script:Status.message
    $script:Status.state = $StateName
    $script:Status.message = $Message
    if ($StateName -eq 'error' -and ($oldState -ne 'error' -or $oldMsg -ne $Message)) {
        Write-Log ('ERROR: ' + $Message)
        if ($script:Notify) {
            try { $script:Notify.ShowBalloonTip(3000, 'PerAppProxy', $Message, [System.Windows.Forms.ToolTipIcon]::Error) } catch { }
        }
    } elseif ($StateName -ne 'error' -and $oldMsg -ne $Message) {
        Write-Log ($StateName + ': ' + $Message)
    }
    Update-Tray
    Save-Status
}

function Update-Tray {
    if ($null -eq $script:Notify) { return }
    try {
        if (-not $script:Routing.enabled) {
            $text = 'PerAppProxy：已关闭'
            $icon = [System.Drawing.SystemIcons]::Application
        } elseif ($script:Status.state -eq 'running') {
            $text = "PerAppProxy：运行中 127.0.0.1:$($script:Routing.local_port)"
            $icon = [System.Drawing.SystemIcons]::Shield
        } elseif ($script:Status.state -eq 'unconfigured') {
            $text = 'PerAppProxy：待添加节点（双击打开面板）'
            $icon = [System.Drawing.SystemIcons]::Information
        } elseif ($script:Status.state -eq 'error') {
            $text = 'PerAppProxy：错误'
            $icon = [System.Drawing.SystemIcons]::Error
        } else {
            $text = 'PerAppProxy：正在启动…'
            $icon = [System.Drawing.SystemIcons]::Application
        }
        if ($text.Length -gt 60) { $text = $text.Substring(0, 60) }
        if ($script:lastTrayText -ne $text) {
            $script:Notify.Text = $text
            $script:Notify.Icon = $icon
            $script:lastTrayText = $text
        }
        if ($script:menuEnable) { $script:menuEnable.Checked = [bool]$script:Routing.enabled }
    } catch { }
}

function Invoke-PythonGen {
    param([string[]]$Arguments)
    $oldEnc = $env:PYTHONIOENCODING
    $env:PYTHONIOENCODING = 'utf-8'
    try {
        $out = & $script:Python $script:GenScript --root $script:AppRoot @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        if ($null -eq $oldEnc) { Remove-Item Env:PYTHONIOENCODING -ErrorAction SilentlyContinue } else { $env:PYTHONIOENCODING = $oldEnc }
    }
    return [pscustomobject]@{ Code = $code; Output = $out.Trim() }
}

function Get-NodesInfo {
    $r = Invoke-PythonGen -Arguments @('--list-nodes')
    if ($r.Code -ne 0) { throw ("读取节点失败: " + $r.Output) }
    return ($r.Output | ConvertFrom-Json)
}

function Resolve-NodeLabel {
    param([string]$NodeId)
    foreach ($n in @($script:nodes)) {
        if ([string]$n.id -eq $NodeId) { return [string]$n.label }
    }
    if (@($script:nodes).Count -gt 0) { return [string]$script:nodes[0].label }
    return $NodeId
}

# ---------------------------------------------------------------- core management

function Stop-Core {
    $cpid = Get-CorePid
    if ($cpid -gt 0 -and ((Get-ProcessPathFast -ProcessId $cpid) -ieq $script:SingBox)) {
        try { Stop-Process -Id $cpid -Force -ErrorAction SilentlyContinue } catch { }
    }
    try {
        Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -ieq $script:SingBox } |
            ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    Start-Sleep -Milliseconds 350
    Remove-Item -LiteralPath $script:CorePidPath -Force -ErrorAction SilentlyContinue
}

function Start-Core {
    $script:lastStartError = ''
    if (-not (Test-Path -LiteralPath $script:SingBox)) { $script:lastStartError = '找不到 sing-box.exe'; return $false }
    if (-not (Test-Path -LiteralPath $script:CoreCfg)) { $script:lastStartError = '找不到 sing-box 配置'; return $false }
    Trim-CoreLog
    $port = [int]$script:Routing.local_port
    try {
        $p = Start-Process -FilePath $script:SingBox -ArgumentList @('run', '-c', $script:CoreCfg) -WorkingDirectory $script:AppRoot -WindowStyle Hidden -PassThru
        [IO.File]::WriteAllText($script:CorePidPath, [string]$p.Id, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        $script:lastStartError = '启动内核失败: ' + $_.Exception.Message
        return $false
    }
    $deadline = (Get-Date).AddSeconds(6)
    do {
        Start-Sleep -Milliseconds 200
        if ($p.HasExited) {
            $err = ''
            try { $err = (Get-Content -LiteralPath $script:CoreLog -Raw -Encoding UTF8 -ErrorAction SilentlyContinue) } catch { }
            if ($err) { $err = ($err -split "`r?`n" | Select-Object -Last 4) -join ' | ' }
            $script:lastStartError = '内核启动失败: ' + $err
            Write-Log ('Start-Core failed: ' + $script:lastStartError)
            Remove-Item -LiteralPath $script:CorePidPath -Force -ErrorAction SilentlyContinue
            return $false
        }
        $listen = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
        foreach ($l in @($listen)) {
            if ([int]$l.OwningProcess -eq $p.Id) { return $true }
        }
    } while ((Get-Date) -lt $deadline)
    $script:lastStartError = "本地端口 $port 未监听"
    return $false
}

function Apply-Routing {
    if ($script:applying) { return }
    $script:applying = $true
    try {
        $script:Routing = Read-Routing
        if (-not [bool]$script:Routing.enabled) {
            Stop-Core
            Set-Status 'stopped' '已关闭（需要代理的程序将无法联网）'
            $script:configValid = $true
            return
        }

        # Check whether user has configured any nodes yet.
        try {
            $info = Get-NodesInfo
            $script:nodes = @($info.nodes)
        } catch {
            $script:nodes = @()
        }
        if ($script:nodes.Count -eq 0) {
            Stop-Core
            $script:configValid = $false
            Set-Status 'unconfigured' '尚未配置节点：请打开控制面板点击「管理节点」粘贴你的分享链接'
            return
        }

        Set-Status 'applying' '正在启动本地代理内核…'
        [System.Windows.Forms.Application]::DoEvents()
        $gen = Invoke-PythonGen -Arguments @('--out', $script:NextCfg, '--check')
        if ($gen.Code -ne 0) {
            $script:configValid = $false
            $msg = '配置生成失败: ' + (($gen.Output -split "`r?`n") | Select-Object -Last 1)
            Set-Status 'error' $msg
            return
        }
        $script:configValid = $true
        Stop-Core
        Move-Item -LiteralPath $script:NextCfg -Destination $script:CoreCfg -Force
        $ok = Start-Core
        if ($ok) {
            $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
            Set-Status 'running' ("运行中 · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
        } else {
            Set-Status 'error' $script:lastStartError
        }
    } catch {
        $script:configValid = $false
        Set-Status 'error' ('应用失败: ' + $_.Exception.Message)
    } finally {
        $script:applying = $false
        Update-Tray
        Save-Status
    }
}

# ---------------------------------------------------------------- external launchers

function Open-ModernPanel {
    try {
        $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
        if (Test-Path -LiteralPath $script:OpenUiVbs) {
            Start-Process -FilePath $wscript -ArgumentList @('//nologo', $script:OpenUiVbs) -WindowStyle Hidden
        }
    } catch {
        Write-Log ('Open-ModernPanel failed: ' + $_.Exception.Message)
    }
}

function Open-ProxyBridge {
    try {
        if (-not ('PBWin' -as [type])) {
            Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class PBWin {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);
    public static IntPtr FindMain() { return FindWindow("ProxyBridgeNativeMainWnd", null); }
    public static void ShowMain() {
        IntPtr h = FindMain();
        if (h != IntPtr.Zero) { ShowWindow(h, 9); SetForegroundWindow(h); }
    }
}
"@
        }
        [PBWin]::ShowMain()
        if ([PBWin]::FindMain() -eq [IntPtr]::Zero) {
            if (Test-Path -LiteralPath $script:ProxyBridgeExe) {
                Start-Process -FilePath $script:ProxyBridgeExe
            }
        }
    } catch {
        Write-Log ('Open-ProxyBridge: ' + $_.Exception.Message)
    }
}

function Initialize-Tray {
    $script:Notify = New-Object System.Windows.Forms.NotifyIcon
    $script:Notify.Icon = [System.Drawing.SystemIcons]::Application
    $script:Notify.Text = 'PerAppProxy'
    $script:Notify.Visible = $true

    $script:menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('打开控制面板')
    $miOpen.Add_Click({ Open-ModernPanel })
    [void]$script:menu.Items.Add($miOpen)

    $miRules = New-Object System.Windows.Forms.ToolStripMenuItem('打开底层规则（ProxyBridge）')
    $miRules.Add_Click({ Open-ProxyBridge })
    [void]$script:menu.Items.Add($miRules)

    $script:menuEnable = New-Object System.Windows.Forms.ToolStripMenuItem('启用本地代理内核')
    $script:menuEnable.Add_Click({
        try {
            $r = Read-Routing
            $r.enabled = -not [bool]$r.enabled
            Write-Routing -Routing $r
            $script:Routing = $r
            Apply-Routing
        } catch { }
    })
    [void]$script:menu.Items.Add($script:menuEnable)

    $miReload = New-Object System.Windows.Forms.ToolStripMenuItem('重载内核配置')
    $miReload.Add_Click({ Apply-Routing })
    [void]$script:menu.Items.Add($miReload)

    [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('退出（停止本地代理）')
    $miExit.Add_Click({ $script:exitRequested = $true })
    [void]$script:menu.Items.Add($miExit)

    $script:Notify.ContextMenuStrip = $script:menu
    $script:Notify.Add_MouseDoubleClick({ Open-ModernPanel })
}

function Stop-Controller {
    try { Stop-Core } catch { }
    try { if ($script:Notify) { $script:Notify.Visible = $false; $script:Notify.Dispose() } } catch { }
    Remove-Item -LiteralPath $script:ControllerPidPath -Force -ErrorAction SilentlyContinue
    try { if ($script:AppCtx) { $script:AppCtx.ExitThread() } } catch { }
}

# ---------------------------------------------------------------- main

$mutex = New-Object System.Threading.Mutex($false, 'Global\PerAppProxyController')
$haveMutex = $false
try { $haveMutex = $mutex.WaitOne(0, $false) } catch { $haveMutex = $true }
if (-not $haveMutex) {
    Write-Log 'another controller instance is already running, exit'
    exit 0
}

try {
    [IO.File]::WriteAllText($script:ControllerPidPath, [string]$PID, (New-Object System.Text.UTF8Encoding($false)))
    $script:Status = @{ state = 'stopped'; message = '已停止' }
    $script:applying = $false
    $script:configValid = $true
    $script:retryAt = Get-Date
    $script:exitRequested = $false
    $script:Notify = $null
    $script:lastTrayText = ''
    $script:nodes = @()
    $script:lastProcCheck = Get-Date
    $script:lastPortCheck = (Get-Date).AddSeconds(5)
    $script:lastPbCheck = (Get-Date).AddSeconds(3)
    $script:lastPbRestart = (Get-Date).AddSeconds(20)
    $script:pbGraceUntil = (Get-Date).AddSeconds(25)
    $script:lastLogTrim = (Get-Date).AddMinutes(10)

    $script:Routing = Read-Routing

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    Initialize-Tray
    Apply-Routing
    if ($Show) { Open-ModernPanel }

    $script:Timer = New-Object System.Windows.Forms.Timer
    $script:Timer.Interval = 500
    $script:Timer.Add_Tick({
        try {
            $now = Get-Date
            $showFlag = Join-Path $script:StateDir 'show.flag'
            if (Test-Path -LiteralPath $showFlag) {
                Remove-Item -LiteralPath $showFlag -Force -ErrorAction SilentlyContinue
                Open-ModernPanel
            }
            $syncFlag = Join-Path $script:StateDir 'sync.flag'
            if (Test-Path -LiteralPath $syncFlag) {
                Remove-Item -LiteralPath $syncFlag -Force -ErrorAction SilentlyContinue
                $script:Routing = Read-Routing
                try { $script:nodes = @((Get-NodesInfo).nodes) } catch { }
                if ([bool]$script:Routing.enabled -and (Test-CoreRunning)) {
                    $nodeLabel = Resolve-NodeLabel -NodeId ([string]$script:Routing.node_id)
                    Set-Status 'running' ("运行中 · 127.0.0.1:$($script:Routing.local_port) · $nodeLabel")
                } elseif (-not [bool]$script:Routing.enabled) {
                    Apply-Routing
                }
            }
            $reloadFlag = Join-Path $script:StateDir 'reload.flag'
            if (Test-Path -LiteralPath $reloadFlag) {
                Remove-Item -LiteralPath $reloadFlag -Force -ErrorAction SilentlyContinue
                $script:Routing = Read-Routing
                Apply-Routing
            }
            $pbReloadFlag = Join-Path $script:StateDir 'pb-reload.flag'
            if (Test-Path -LiteralPath $pbReloadFlag) {
                Remove-Item -LiteralPath $pbReloadFlag -Force -ErrorAction SilentlyContinue
                try {
                    Write-Log 'pb-reload.flag: refreshing ProxyBridge profile and reloading GUI'
                    $pb = Get-Process -Name 'ProxyBridge' -ErrorAction SilentlyContinue
                    foreach ($pp in @($pb)) { try { Stop-Process -Id $pp.Id -Force -ErrorAction SilentlyContinue } catch { } }
                    Start-Sleep -Milliseconds 350
                    & $script:Python (Join-Path $script:AppRoot 'app\setup_profile.py') | Out-Null
                    if (Test-Path -LiteralPath $script:ProxyBridgeExe) {
                        Start-Process -FilePath $script:ProxyBridgeExe -ArgumentList '--minimized' -WindowStyle Hidden
                    }
                    $script:pbGraceUntil = $now.AddSeconds(15)
                } catch {
                    Write-Log ('pb-reload failed: ' + $_.Exception.Message)
                }
            }
            $quitFlag = Join-Path $script:StateDir 'quit.flag'
            if (Test-Path -LiteralPath $quitFlag) {
                Remove-Item -LiteralPath $quitFlag -Force -ErrorAction SilentlyContinue
                $script:exitRequested = $true
            }
            $restartFlag = Join-Path $script:StateDir 'restart.flag'
            if (Test-Path -LiteralPath $restartFlag) {
                Remove-Item -LiteralPath $restartFlag -Force -ErrorAction SilentlyContinue
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $cmd = "Start-Sleep -Seconds 2; & '" + ($PSCommandPath -replace "'", "''") + "'"
                Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-Command', $cmd) -WindowStyle Hidden
                Stop-Controller
                return
            }
            if ($script:exitRequested) {
                Stop-Controller
                return
            }

            if ($now -ge $script:lastProcCheck) {
                $script:lastProcCheck = $now.AddSeconds(2)
                $checkPort = ($now -ge $script:lastPortCheck)
                if ($checkPort) { $script:lastPortCheck = $now.AddSeconds(5) }
                $running = Test-CoreRunning -CheckPort:$checkPort
                if ($script:Routing.enabled -and $script:Status.state -eq 'running' -and -not $running) {
                    Set-Status 'error' '本地内核已退出，准备自动重启'
                    $script:retryAt = $now.AddSeconds(3)
                }
                if ($script:Routing.enabled -and -not $running -and -not $script:applying -and $script:configValid -and $now -ge $script:retryAt) {
                    $script:retryAt = $now.AddSeconds(8)
                    Apply-Routing
                }
                if (-not $script:Routing.enabled -and $running) {
                    Stop-Core
                    Set-Status 'stopped' '已关闭（需要代理的程序将无法联网）'
                }
            }

            if ($script:Routing.enabled -and $now -ge $script:lastPbCheck) {
                $script:lastPbCheck = $now.AddSeconds(15)
                if (Test-Path -LiteralPath $script:ProxyBridgeExe) {
                    $pb = Get-Process -Name 'ProxyBridge' -ErrorAction SilentlyContinue
                    if (-not $pb) {
                        Write-Log 'ProxyBridge GUI not running, starting minimized'
                        try { Start-Process -FilePath $script:ProxyBridgeExe -ArgumentList '--minimized' -WindowStyle Hidden } catch { }
                        $script:pbGraceUntil = $now.AddSeconds(20)
                    } elseif ($now -ge $script:pbGraceUntil -and $now -ge $script:lastPbRestart) {
                        $svc = Get-Process -Name 'ProxyBridgeSvc' -ErrorAction SilentlyContinue
                        $relay = $null
                        if ($svc) {
                            $relay = Get-NetTCPConnection -State Listen -LocalPort 34010 -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -eq $svc.Id }
                        }
                        if (-not $relay) {
                            Write-Log 'ProxyBridge relay port 34010 not listening, restarting GUI'
                            foreach ($pp in @($pb)) { try { Stop-Process -Id $pp.Id -Force -ErrorAction SilentlyContinue } catch { } }
                            $script:lastPbRestart = $now.AddSeconds(45)
                            Start-Sleep -Milliseconds 500
                            try { Start-Process -FilePath $script:ProxyBridgeExe -ArgumentList '--minimized' -WindowStyle Hidden } catch { }
                            $script:pbGraceUntil = $now.AddSeconds(20)
                        }
                    }
                }
            }

            if ($now -ge $script:lastLogTrim) {
                $script:lastLogTrim = $now.AddMinutes(10)
                Trim-CoreLog
            }
        } catch {
            Write-Log ('timer: ' + $_.Exception.Message)
        }
    })
    $script:Timer.Start()

    $script:AppCtx = New-Object System.Windows.Forms.ApplicationContext
    [System.Windows.Forms.Application]::Run($script:AppCtx)
} catch {
    Write-Log ('FATAL: ' + $_.Exception.Message + ' | ' + $_.ScriptStackTrace)
    try { if ($script:Notify) { $script:Notify.Visible = $false } } catch { }
    try { Remove-Item -LiteralPath $script:ControllerPidPath -Force -ErrorAction SilentlyContinue } catch { }
} finally {
    try { if ($mutex) { $mutex.ReleaseMutex() } } catch { }
}
