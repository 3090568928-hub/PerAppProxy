# Non-elevated user setup: init config, write ProxyBridge profile, startup entries, shortcuts, start controller.
param(
    [switch]$HotReload,
    [switch]$OpenUI
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$state = Join-Path $root 'state'
$config = Join-Path $root 'config'
$logs = Join-Path $root 'logs'
foreach ($d in @($state, $config, $logs)) {
    if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
}
$resultPath = Join-Path $state 'setup-user-result.txt'
$pbExe = 'C:\Program Files\ProxyBridge\ProxyBridge.exe'
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'

function Resolve-PythonExe {
    $bundled = Join-Path $root 'runtime\python\python.exe'
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    throw '找不到 Python 运行环境（runtime\python\python.exe 缺失且系统未安装 Python）'
}
$py = Resolve-PythonExe

function Write-Result {
    param([bool]$Ok, [string]$Message)
    $text = $(if ($Ok) { 'OK' } else { 'FAIL' }) + "`n" + $Message + "`n" + (Get-Date).ToString('o')
    try { [IO.File]::WriteAllText($resultPath, $text, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

function Test-ControllerRunning {
    $pidPath = Join-Path $state 'controller.pid'
    if (-not (Test-Path -LiteralPath $pidPath)) { return $false }
    try {
        $ctrlPid = [int]((Get-Content -LiteralPath $pidPath -Raw -Encoding UTF8).Trim())
        $proc = Get-Process -Id $ctrlPid -ErrorAction SilentlyContinue
        if (-not $proc) { return $false }
        $ci = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $ctrlPid) -ErrorAction SilentlyContinue
        return [bool]($ci -and $ci.CommandLine -and $ci.CommandLine.Contains('controller.ps1'))
    } catch { return $false }
}

try {
    if (-not (Test-Path -LiteralPath $pbExe)) { throw 'ProxyBridge 尚未安装，请先双击「1-安装并启动.bat」完成安装' }

    if ($HotReload -and (Test-ControllerRunning) -and (Get-Process -Name 'ProxyBridge' -ErrorAction SilentlyContinue)) {
        & $py (Join-Path $root 'app\setup_profile.py') | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '写入 ProxyBridge 配置失败' }

        $reloadFlag = Join-Path $state 'reload.flag'
        [IO.File]::WriteAllText($reloadFlag, '', (New-Object System.Text.UTF8Encoding($false)))

        $deadline = (Get-Date).AddSeconds(20)
        $ready = $false
        do {
            Start-Sleep -Milliseconds 500
            if (-not (Test-Path -LiteralPath $reloadFlag)) { $ready = $true; break }
        } while ((Get-Date) -lt $deadline)
        if (-not $ready) { throw '热重载超时，请检查 logs\controller.log' }

        Write-Result $true '已完成热重载'
        exit 0
    }

    # 1. Initialize default routing.json and blank nodes.txt (preserves existing user config).
    & $py (Join-Path $root 'app\init_state.py') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '初始化 config\routing.json 失败' }

    # 2. If user configured a custom v2rayN directory, make sure its TUN mode is off to avoid conflict.
    $routingPath = Join-Path $config 'routing.json'
    if (Test-Path -LiteralPath $routingPath) {
        try {
            $rt = Get-Content -LiteralPath $routingPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($rt.v2rayN_dir) {
                $v2cfg = Join-Path $rt.v2rayN_dir 'guiConfigs\guiNConfig.json'
                if (Test-Path -LiteralPath $v2cfg) {
                    $cfg = Get-Content -LiteralPath $v2cfg -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($cfg.TunModeItem -and $cfg.TunModeItem.EnableTun) {
                        $cfg.TunModeItem.EnableTun = $false
                        [IO.File]::WriteAllText($v2cfg, ($cfg | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
                    }
                }
            }
        } catch { }
    }

    # 3. Write ProxyBridge PerApp profile and settings.
    & $py (Join-Path $root 'app\setup_profile.py') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '写入 ProxyBridge 规则配置失败' }

    # 4. Register detached interactive scheduled task BEFORE stopping existing processes.
    $taskName = 'PerAppProxy-Controller'
    $taskCmd = '"' + $wscript + '" //nologo "' + (Join-Path $root 'app\run-hidden.vbs') + '"'
    & schtasks.exe /Create /TN $taskName /TR $taskCmd /SC ONCE /ST 23:59 /IT /F | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "注册计划任务 $taskName 失败 (exit=$LASTEXITCODE)" }

    # 5. Stop previous controller / sing-box / ProxyBridge GUI cleanly.
    Get-Process ProxyBridge -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    $pidPath = Join-Path $state 'controller.pid'
    if (Test-Path -LiteralPath $pidPath) {
        try {
            $oldPid = [int]((Get-Content -LiteralPath $pidPath -Raw -Encoding UTF8).Trim())
            $oldProc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $oldPid) -ErrorAction SilentlyContinue
            if ($oldProc -and $oldProc.CommandLine -and $oldProc.CommandLine.Contains('controller.ps1')) {
                Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    }
    Get-CimInstance Win32_Process -Filter "Name='sing-box.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -ieq (Join-Path $root 'app\sing-box.exe') } |
        ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    Start-Sleep -Milliseconds 600

    # 6. Register HKCU startup entries.
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (-not (Test-Path $runKey)) { [void](New-Item -Path $runKey -Force) }
    Set-ItemProperty -Path $runKey -Name 'ProxyBridge' -Value ('"' + $pbExe + '" --minimized')
    Set-ItemProperty -Path $runKey -Name 'PerAppCore' -Value ('"' + $wscript + '" //nologo "' + (Join-Path $root 'app\run-hidden.vbs') + '"')

    # 7. Create Desktop shortcuts.
    $ws = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')

    $lnkUi = Join-Path $desktop 'PerAppProxy 控制台.lnk'
    $scUi = $ws.CreateShortcut($lnkUi)
    $scUi.TargetPath = $wscript
    $scUi.Arguments = '//nologo "' + (Join-Path $root 'app\open-ui.vbs') + '"'
    $scUi.WorkingDirectory = $root
    $scUi.IconLocation = (Join-Path $env:SystemRoot 'System32\imageres.dll') + ',77'
    $scUi.Description = '打开 PerAppProxy 控制台（管理节点、开关程序代理、测速与日志）'
    $scUi.Save()

    $lnkRules = Join-Path $desktop 'ProxyBridge 分应用规则.lnk'
    $scRules = $ws.CreateShortcut($lnkRules)
    $scRules.TargetPath = $wscript
    $scRules.Arguments = '//nologo "' + (Join-Path $root 'app\open-rules.vbs') + '"'
    $scRules.WorkingDirectory = $root
    $scRules.IconLocation = (Join-Path $env:SystemRoot 'System32\imageres.dll') + ',78'
    $scRules.Description = '打开 ProxyBridge 底层规则窗口与连接日志'
    $scRules.Save()

    # 8. Start resident controller via detached scheduled task.
    & schtasks.exe /Run /TN $taskName | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "启动计划任务 $taskName 失败 (exit=$LASTEXITCODE)" }

    $statusPath = Join-Path $state 'status.json'
    $deadline = (Get-Date).AddSeconds(20)
    $st = $null
    do {
        Start-Sleep -Milliseconds 500
        if (Test-Path -LiteralPath $statusPath) {
            try { $st = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
        }
    } while ((Get-Date) -lt $deadline -and (-not $st -or ($st.state -ne 'running' -and $st.state -ne 'unconfigured')))
    if (-not $st -or ($st.state -ne 'running' -and $st.state -ne 'unconfigured')) {
        throw ('守护控制器启动异常: ' + ($st | ConvertTo-Json -Compress))
    }

    $pbDeadline = (Get-Date).AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 500
        $pbProc = Get-Process -Name 'ProxyBridge' -ErrorAction SilentlyContinue
    } while ((Get-Date) -lt $pbDeadline -and (-not $pbProc))
    if (-not $pbProc) { throw 'ProxyBridge GUI 未由控制器拉起' }

    if ($OpenUI -or $st.state -eq 'unconfigured') {
        Start-Process -FilePath $wscript -ArgumentList @('//nologo', (Join-Path $root 'app\open-ui.vbs')) -WindowStyle Hidden
    }

    $msg = if ($st.state -eq 'running') {
        '安装成功！本地代理已在 127.0.0.1:' + $st.port + ' 运行，桌面已创建快捷方式。'
    } else {
        '安装成功！尚未导入节点，已自动打开控制面板，请点击「管理节点」粘贴你的节点链接。'
    }
    Write-Result $true $msg
    Write-Host $msg -ForegroundColor Green
    exit 0
} catch {
    Write-Result $false $_.Exception.Message
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
