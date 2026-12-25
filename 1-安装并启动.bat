@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"

echo ========================================================
echo    PerAppProxy v2.3.0 四模式分流代理 · 一键安装与启动
echo ========================================================
echo.
echo [步骤 1/2] 安装/校验 ProxyBridge 4.4.0 驱动，并部署四模式提权助手
echo            与 ProgramData 安全目录权限（将弹出一次管理员确认，请点「是」；
echo            日常切换模式无需再弹 UAC 确认）...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path '%~dp0' 'app\setup-elevated.ps1')) -Verb RunAs -PassThru -Wait; exit $p.ExitCode"
if errorlevel 1 (
    echo.
    echo [失败] 驱动或提权助手部署未完成（请确认点了 UAC「是」，且未被安全软件拦截）。
    if exist "%~dp0state\setup-elevated-result.txt" (
        echo --- 详细日志 ---
        type "%~dp0state\setup-elevated-result.txt"
    )
    echo.
    pause
    exit /b 1
)

echo.
echo [步骤 2/2] 正在初始化本地配置、创建桌面快捷方式并启动控制面板...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\setup-user.ps1" -OpenUI
if errorlevel 1 (
    echo.
    echo [失败] 用户态配置或启动失败，详情如下：
    if exist "%~dp0state\setup-user-result.txt" type "%~dp0state\setup-user-result.txt"
    echo.
    pause
    exit /b 1
)

echo.
echo ========================================================
echo    安装完成！控制面板已自动打开（v2.3.0 四模式互斥）。
echo    下一步：点击右上角「管理节点」，粘贴你的节点链接即可使用。
echo    支持模式：分应用 / 全域 TUN / 游戏·保AI / 游戏·零驱动
echo ========================================================
echo.
pause