@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"

echo ========================================================
echo    PerAppProxy 分应用代理 · 完全卸载
echo ========================================================
echo.
echo 即将停止本地代理、移除开机自启与桌面快捷方式，并卸载 ProxyBridge 驱动/服务。
echo （将弹出一次管理员确认，请点「是」继续；或直接关闭本窗口取消）
echo.
pause

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path '%~dp0' 'app\uninstall.ps1')) -Verb RunAs -PassThru -Wait; exit $p.ExitCode"
if errorlevel 1 (
    echo.
    echo [提示] 卸载过程未完全成功，请查看下方信息：
    if exist "%~dp0state\uninstall-result.txt" type "%~dp0state\uninstall-result.txt"
) else (
    echo.
    echo [完成] 已干净卸载服务、驱动、开机自启与桌面快捷方式。
    echo 如需彻底删除文件，直接删掉当前 PerAppProxy 文件夹即可。
)
echo.
pause
