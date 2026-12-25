# -*- coding: utf-8 -*-
"""Extract real 32x32/48x48 PNG icons from Windows executables into state/icons."""
import hashlib
import json
import os
import subprocess

APP_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ICON_DIR = os.path.join(APP_ROOT, "state", "icons")


def icon_filename(key):
    safe = "".join(c if c.isalnum() or c in ("-", "_") else "_" for c in str(key))
    if not safe:
        safe = hashlib.md5(str(key).encode("utf-8")).hexdigest()[:10]
    return safe + ".png"


def extract_icons_batch(items):
    """Extract icons for list of (key, exe_path) tuples in a single PowerShell call."""
    os.makedirs(ICON_DIR, exist_ok=True)
    todo = []
    for key, exe_path in items:
        if not exe_path or not os.path.exists(exe_path):
            continue
        out_png = os.path.join(ICON_DIR, icon_filename(key))
        if not os.path.exists(out_png) or os.path.getsize(out_png) == 0:
            todo.append({"key": key, "exe": exe_path, "out": out_png})
    if not todo:
        return 0

    ps_script = r"""
param([string]$JsonPath)
Add-Type -AssemblyName System.Drawing
$items = Get-Content -LiteralPath $JsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
$ok = 0
foreach ($it in @($items)) {
    try {
        if (-not (Test-Path -LiteralPath $it.exe)) { continue }
        $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($it.exe)
        if ($null -eq $ico) { continue }
        $bmp = $ico.ToBitmap()
        $bmp.Save($it.out, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        $ico.Dispose()
        $ok++
    } catch { }
}
Write-Output $ok
"""
    tmp_json = os.path.join(ICON_DIR, "_extract_todo.json")
    tmp_ps = os.path.join(ICON_DIR, "_extract.ps1")
    try:
        with open(tmp_json, "w", encoding="utf-8") as f:
            json.dump(todo, f, ensure_ascii=False)
        with open(tmp_ps, "w", encoding="utf-8") as f:
            f.write(ps_script)
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", tmp_ps, tmp_json],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=25,
            creationflags=0x08000000,
        )
        return int((p.stdout or "0").strip().splitlines()[-1]) if p.returncode == 0 and p.stdout.strip() else 0
    except Exception:
        return 0
    finally:
        for f in (tmp_json, tmp_ps):
            try:
                if os.path.exists(f):
                    os.remove(f)
            except Exception:
                pass


if __name__ == "__main__":
    cfg_path = os.path.join(APP_ROOT, "config", "app-rules.json")
    if os.path.exists(cfg_path):
        with open(cfg_path, encoding="utf-8-sig") as f:
            data = json.load(f)
        pairs = [(a["id"], a.get("exe", "")) for a in data.get("apps", [])]
        n = extract_icons_batch(pairs)
        print("extracted:", n)
