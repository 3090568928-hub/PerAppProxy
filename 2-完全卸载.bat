@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"

echo ========================================================
echo    PerAppProxy v2.3.0 四模式分流代理 · 完全卸载
echo ========================================================
echo.
echo 即将停止本地代理、清理提权 TUN 助手与安全保护目录、移除计划任务、
echo 开机自启与桌面快捷方式，并静默卸载 ProxyBridge 驱动与系统服务。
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
    echo [完成] 已干净卸载提权助手、计划任务、服务/驱动、开机自启与桌面快捷方式。
    echo 如需彻底删除文件，直接删掉当前 PerAppProxy 文件夹即可。
)
echo.
pause