$ErrorActionPreference = 'SilentlyContinue'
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
[PBWin]::ShowMain()
if ([PBWin]::FindMain() -eq [IntPtr]::Zero) {
    $exe = Join-Path $env:ProgramFiles 'ProxyBridge\ProxyBridge.exe'
    if (Test-Path -LiteralPath $exe) {
        Start-Process -FilePath $exe
    } else {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show('未找到 ProxyBridge。请先双击目录里的「1-安装并启动.bat」完成安装。', 'PerAppProxy') | Out-Null
    }
}