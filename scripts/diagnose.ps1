<#
.SYNOPSIS
    只读诊断 Windows 上的 Python 环境，不做任何修改。

.DESCRIPTION
    收集判断"当前环境处于什么状态"所需的全部事实：
    命令解析、版本、PEP 514 注册表、磁盘上的解释器、ARP 卸载项、
    项目 venv、全局 site-packages、磁盘空间、长路径设置。

    全部操作只读。可以放心在别人的机器上运行。

.PARAMETER SkipFullDiskScan
    跳过全盘 python.exe 扫描（可能耗时数分钟）。默认会扫。

.EXAMPLE
    .\diagnose.ps1

.EXAMPLE
    .\diagnose.ps1 -SkipFullDiskScan
#>
[CmdletBinding()]
param(
    [switch]$SkipFullDiskScan
)

$ErrorActionPreference = "Continue"

# 新进程 / 计划任务可能没有完整 PATH，先重建
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

function Section([string]$Title) {
    Write-Host ""
    Write-Host "=== $Title ===" -ForegroundColor Cyan
}

Section "0. 系统环境"
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
if ($os) {
    Write-Host ("  系统        {0} ({1})" -f $os.Caption, $os.OSArchitecture)
}
Write-Host ("  版本        {0} · Build {1}.{2}" -f $cv.DisplayVersion, $cv.CurrentBuild, $cv.UBR)
Write-Host ("  PowerShell  {0} ({1})" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition)
Write-Host ("  用户        {0} @ {1}" -f $env:USERNAME, $env:COMPUTERNAME)

Section "1. 命令解析"
foreach ($c in @("python", "python3", "py", "pyw", "uv", "uvx", "pip", "pip3", "pymanager")) {
    $g = Get-Command $c -All -ErrorAction SilentlyContinue
    if ($g) {
        $g | ForEach-Object { "  {0,-12} -> {1}" -f $_.Name, $_.Source }
    } else {
        "  {0,-12} -> (none)" -f $c
    }
}

Section "2. 版本"
foreach ($c in @("python", "py")) {
    if (Get-Command $c -ErrorAction SilentlyContinue) {
        $out = (& $c -c "import sys;print(sys.version.split()[0],'|',sys.executable)" 2>&1) -join ""
        "  {0,-6} : {1}" -f $c, $out.Trim()
    }
}
if (Get-Command uv -ErrorAction SilentlyContinue) {
    "  uv     : " + ((& uv --version 2>&1) -join "").Trim()
}

Section "3. py 运行时清单"
if (Get-Command py -ErrorAction SilentlyContinue) {
    & py list 2>&1 | Out-String | Write-Host
} else {
    "  (没有 py 命令)"
}

Section "4. uv 运行时清单"
if (Get-Command uv -ErrorAction SilentlyContinue) {
    & uv python list --only-installed 2>&1 | Out-String | Write-Host
} else {
    "  (没有 uv 命令)"
}

Section "5. 注册表 PEP 514 与旧启动器残留"
foreach ($h in @("HKCU:\Software\Python",
                 "HKLM:\Software\Python",
                 "HKLM:\Software\WOW6432Node\Python")) {
    "  [$h]"
    if (Test-Path $h) {
        Get-ChildItem $h -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch '\\InstallPath$' } |
            ForEach-Object { "    " + ($_.Name -replace [regex]::Escape($h), "") }
    } else {
        "    (absent)"
    }
}

# 旧版 Python Launcher 是独立的 MSI 产品，和 pymanager 无关
"  --- 旧版 Python Launcher 残留检查 ---"
$legacyHits = 0
foreach ($f in @("C:\Windows\py.exe", "C:\Windows\pyw.exe")) {
    if (Test-Path $f) { "    [!] 存在: $f"; $legacyHits++ }
}
foreach ($k in @("HKLM:\Software\Python\PyLauncher",
                 "HKLM:\Software\WOW6432Node\Python\PyLauncher",
                 "HKCU:\Software\Python\PyLauncher")) {
    if (Test-Path $k) { "    [!] 存在: $k"; $legacyHits++ }
}
$legacyMsi = Get-ChildItem 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
                          'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' `
                          -ErrorAction SilentlyContinue |
             ForEach-Object { Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue } |
             Where-Object { $_.DisplayName -match '^Python Launcher' }
if ($legacyMsi) {
    $legacyMsi | ForEach-Object { "    [!] ARP 条目: $($_.DisplayName) $($_.DisplayVersion)" }
    $legacyHits += @($legacyMsi).Count
}
if ($legacyHits -eq 0) { "    (无残留)" } else { "    合计 $legacyHits 项残留" }

Section "6. 磁盘上的 python.exe"
if ($SkipFullDiskScan) {
    "  (已跳过全盘扫描)"
} else {
    "  扫描中，可能需要几分钟..."
    $exclude = '\\venv|\\\.venv\\|uv\\cache|site-packages|node_modules|\\Windows\\|WinSxS|\\penv'
    $hits = Get-ChildItem C:\, D:\ -Recurse -Filter python.exe -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch $exclude }
    if ($hits) {
        $hits | ForEach-Object { "  " + $_.FullName }
        "  合计: $($hits.Count) 处"
    } else {
        "  (未找到)"
    }
}

Section "7. ARP 卸载项"
$arpFound = $false
foreach ($k in @("HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall",
                 "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
                 "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall")) {
    Get-ChildItem $k -ErrorAction SilentlyContinue | ForEach-Object {
        $d = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DisplayName
        if ($d -match 'Python|PyManager') {
            "  $d   [$($_.PSChildName)]"
            $arpFound = $true
        }
    }
}
if (-not $arpFound) { "  (无 Python 相关条目)" }

Section "8. 项目 venv"
$venvs = Get-ChildItem $env:USERPROFILE, D:\ -Recurse -Filter pyvenv.cfg -File -Force -ErrorAction SilentlyContinue |
         Where-Object { $_.FullName -notmatch 'uv\\cache' } |
         ForEach-Object { Split-Path $_.FullName -Parent }
if ($venvs) {
    foreach ($v in $venvs) {
        $cfg   = Join-Path $v 'pyvenv.cfg'
        $c     = Get-Content $cfg -ErrorAction SilentlyContinue
        $vhome = (($c | Where-Object { $_ -match '^home\s*=' }) -replace '^home\s*=\s*', '').Trim()
        $alive = Test-Path (Join-Path $v 'Scripts\python.exe')
        $mark  = if ($alive) { "OK  " } else { "DEAD" }
        "  [$mark] $v"
        "         home = $vhome"
    }
    "  合计: $($venvs.Count) 个"
} else {
    "  (未找到)"
}

Section "9. 全局 site-packages"
$spDirs = Get-ChildItem "$env:APPDATA\uv\python",
                        "$env:LOCALAPPDATA\Programs\Python",
                        "C:\Python*" -Recurse -Filter site-packages -Directory -ErrorAction SilentlyContinue
if ($spDirs) {
    foreach ($p in $spDirs) {
        "  [$p]"
        Get-ChildItem $p -ErrorAction SilentlyContinue | ForEach-Object { "    " + $_.Name }
    }
} else {
    "  (未找到)"
}

Section "10. 磁盘空间"
Get-PSDrive C, D -ErrorAction SilentlyContinue | ForEach-Object {
    "  $($_.Name): 已用 $([math]::Round($_.Used/1GB,1)) GB / 剩余 $([math]::Round($_.Free/1GB,1)) GB"
}
if (Get-Command uv -ErrorAction SilentlyContinue) {
    $sz = & uv cache size 2>&1 | Select-Object -Last 1
    if ("$sz" -match '^\d+$') { "  uv cache: $([math]::Round([int64]$sz/1MB,1)) MB" }
}

Section "11. 长路径设置"
$lp = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' `
        -Name LongPathsEnabled -ErrorAction SilentlyContinue).LongPathsEnabled
"  LongPathsEnabled = $lp"
$pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
           (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
"  待重启标记     = $pending"

Write-Host ""
Write-Host "诊断完成。下一步：docs/02-治理教程.md 第 3 节（决策树）" -ForegroundColor Green
