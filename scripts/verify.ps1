<#
.SYNOPSIS
    交付前验证清单：一次性检查 Python 环境是否处于健康状态。

.DESCRIPTION
    逐项检查并把结果标为 PASS / FAIL / WARN，最后给出总结。

    检查项：
      1. 命令解析：python / py / py -3 / pyw 是否都指向同一个版本
      2. uv 可用
      3. venv 创建（python -m venv 与 uv venv）
      4. PEP 668 护栏是否生效
      5. 全局 site-packages 是否干净（只有 pip）
      6. HKLM 注册表是否为空
      7. ARP 是否无 Python 条目
      8. 所有能找到的 venv 是否都活着
      9. 长路径设置

.PARAMETER SkipVenvScan
    跳过全盘 venv 扫描（较慢）。

.PARAMETER ExpectPyTag
    期望 py -<版本> 可用，如 "3.13"。不指定则跳过该项检查。

.EXAMPLE
    .\verify.ps1 -ExpectPyTag 3.13

.EXAMPLE
    .\verify.ps1 -SkipVenvScan
#>
[CmdletBinding()]
param(
    [switch]$SkipVenvScan,
    [string]$ExpectPyTag
)

$ErrorActionPreference = "Continue"

$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

$results = New-Object System.Collections.ArrayList

function Check([string]$Name, [scriptblock]$Test) {
    try {
        $r = & $Test
        if ($r -is [array]) {
            $status = $r[0]
            $detail = if ($r.Count -gt 1) { $r[1] } else { "" }
        } else {
            $status = if ($r) { "PASS" } else { "FAIL" }
            $detail = ""
        }
    } catch {
        $status = "FAIL"
        $detail = $_.Exception.Message
    }

    $color = switch ($status) {
        "PASS" { "Green" }
        "WARN" { "Yellow" }
        default { "Red" }
    }
    Write-Host ("  [{0}] {1,-34} {2}" -f $status, $Name, $detail) -ForegroundColor $color
    [void]$results.Add([pscustomobject]@{ Name = $Name; Status = $status; Detail = $detail })
}

Write-Host ""
Write-Host "=== Python 环境验证 ===" -ForegroundColor Cyan

# --- 1. 版本一致性 ---
$versions = @{}
foreach ($c in @("python", "py")) {
    if (Get-Command $c -ErrorAction SilentlyContinue) {
        $v = ((& $c -c "import sys;print(sys.version.split()[0])" 2>&1) -join "").Trim()
        if ($v -match '^\d+\.\d+\.\d+') { $versions[$c] = $v }
    }
}

Check "uv 已安装" {
    if (Get-Command uv -ErrorAction SilentlyContinue) {
        $v = ((& uv --version 2>&1) -join "").Trim()
        @("PASS", $v)
    } else { @("FAIL", "未找到 uv") }
}

foreach ($c in $versions.Keys) {
    Check "$c 可用" { @("PASS", $versions[$c]) }
}

Check "python 与 py 版本一致" {
    if ($versions.Count -lt 2) { return @("WARN", "命令不全，无法比较") }
    $uniq = @($versions.Values | Sort-Object -Unique)
    if ($uniq.Count -eq 1) { @("PASS", $uniq[0]) }
    else { @("FAIL", ($versions.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ", ") }
}

Check "python 来自 uv" {
    if (Get-Command python -ErrorAction SilentlyContinue) {
        $exe = ((python -c "import sys;print(sys.executable)" 2>&1) -join "").Trim()
        if ($exe -match 'uv\\python') { @("PASS", $exe) }
        else { @("WARN", "不在 uv 目录: $exe") }
    } else { @("FAIL", "没有 python") }
}

# --- 2. py 版本选择器 ---
if ($ExpectPyTag) {
    foreach ($arg in @("-$ExpectPyTag", "-V:$ExpectPyTag")) {
        Check "py $arg 可用" {
            $out = (cmd /c "py $arg -c ""print(1)"" 2>&1") -join ""
            if ($out.Trim() -eq "1") { @("PASS", "") }
            else { @("FAIL", (($out -split "`n")[0]).Trim()) }
        }
    }
}

if (Get-Command pyw -ErrorAction SilentlyContinue) {
    Check "pyw 可用" {
        $out = (cmd /c 'pyw -c "print(1)" 2>&1') -join ""
        if ($out.Trim() -eq "1") { @("PASS", "") } else { @("FAIL", $out.Trim()) }
    }
}

# --- 3. venv 创建能力 ---
$tmpVenv = Join-Path $env:TEMP ("verify-venv-" + [guid]::NewGuid().ToString("N").Substring(0, 6))
Check "python -m venv" {
    if (-not (Get-Command python -ErrorAction SilentlyContinue)) { return @("FAIL", "没有 python") }
    & python -m venv $tmpVenv 2>&1 | Out-Null
    if (Test-Path (Join-Path $tmpVenv "Scripts\python.exe")) { @("PASS", "") }
    else { @("FAIL", "未生成 Scripts\python.exe") }
}
Remove-Item $tmpVenv -Recurse -Force -ErrorAction SilentlyContinue

$tmpUv = Join-Path $env:TEMP ("verify-uvvenv-" + [guid]::NewGuid().ToString("N").Substring(0, 6))
Check "uv venv" {
    & uv venv $tmpUv -q 2>&1 | Out-Null
    if (Test-Path (Join-Path $tmpUv "Scripts\python.exe")) { @("PASS", "") }
    else { @("FAIL", "未生成 Scripts\python.exe") }
}
Remove-Item $tmpUv -Recurse -Force -ErrorAction SilentlyContinue

# --- 4. PEP 668 护栏 ---
Check "PEP 668 护栏生效" {
    if (-not (Get-Command python -ErrorAction SilentlyContinue)) { return @("WARN", "没有 python") }
    $out = (python -m pip install verify-dummy-package-xyz 2>&1) -join "`n"
    if ($out -match 'externally-managed-environment') { @("PASS", "全局 pip install 被拒绝") }
    elseif ($out -match 'No module named pip')        { @("WARN", "全局 pip 已被删除（见教程 7.5）") }
    else { @("WARN", "未见 PEP 668 拦截") }
}

# --- 5. 全局 site-packages ---
Check "全局 site-packages 干净" {
    $dirs = Get-ChildItem "$env:APPDATA\uv\python", "$env:LOCALAPPDATA\Programs\Python", "C:\Python*" `
                -Recurse -Filter site-packages -Directory -ErrorAction SilentlyContinue
    if (-not $dirs) { return @("WARN", "未找到任何 site-packages") }
    $extra = @()
    foreach ($d in $dirs) {
        $names = Get-ChildItem $d -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -notmatch '^(pip|pip-.*\.dist-info|README\.txt|setuptools|setuptools-.*\.dist-info|wheel|wheel-.*\.dist-info)$' }
        $extra += $names
    }
    if ($extra.Count -eq 0) { @("PASS", "只有 pip") }
    else { @("WARN", "多出 $($extra.Count) 项: " + (($extra | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ", ")) }
}

# --- 6. HKLM 注册表 ---
foreach ($h in @("HKLM:\Software\Python", "HKLM:\Software\WOW6432Node\Python")) {
    Check "$h 为空" {
        if (Test-Path $h) { @("WARN", "存在（有机器级 Python）") }
        else { @("PASS", "") }
    }
}

# --- 7. ARP ---
Check "ARP 无 Python 条目" {
    $found = @()
    foreach ($k in @("HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall",
                     "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
                     "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall")) {
        Get-ChildItem $k -ErrorAction SilentlyContinue | ForEach-Object {
            $d = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DisplayName
            if ($d -match 'Python|PyManager') { $found += $d }
        }
    }
    if ($found.Count -eq 0) { @("PASS", "") }
    else { @("WARN", ($found -join ", ")) }
}

# --- 8. 已有 venv 存活 ---
if (-not $SkipVenvScan) {
    Check "已有 venv 全部存活" {
        $venvs = Get-ChildItem $env:USERPROFILE, D:\ -Recurse -Filter pyvenv.cfg -File -Force -ErrorAction SilentlyContinue |
                 Where-Object { $_.FullName -notmatch 'uv\\cache' } |
                 ForEach-Object { Split-Path $_.FullName -Parent }
        if (-not $venvs) { return @("WARN", "未找到 venv") }
        $dead = @()
        foreach ($v in $venvs) {
            $py = Join-Path $v "Scripts\python.exe"
            if (-not (Test-Path $py)) { $dead += $v; continue }
            $out = (& $py -c "print('ok')" 2>&1) -join ""
            if ($out.Trim() -ne "ok") { $dead += $v }
        }
        if ($dead.Count -eq 0) { @("PASS", "$($venvs.Count) 个全部正常") }
        else { @("FAIL", "$($dead.Count) 个损坏: " + (($dead | Select-Object -First 3) -join ", ")) }
    }
}

# --- 9. 长路径 ---
Check "LongPathsEnabled" {
    $lp = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' `
            -Name LongPathsEnabled -ErrorAction SilentlyContinue).LongPathsEnabled
    if ($lp -eq 1) { @("PASS", "= 1") }
    else { @("WARN", "= $lp （未开启）") }
}

# --- 总结 ---
$fail = ($results | Where-Object { $_.Status -eq "FAIL" }).Count
$warn = ($results | Where-Object { $_.Status -eq "WARN" }).Count
$pass = ($results | Where-Object { $_.Status -eq "PASS" }).Count

Write-Host ""
Write-Host "=== 总结 ===" -ForegroundColor Cyan
Write-Host "  PASS: $pass    WARN: $warn    FAIL: $fail" -ForegroundColor $(
    if ($fail -gt 0) { "Red" } elseif ($warn -gt 0) { "Yellow" } else { "Green" })

if ($fail -gt 0) {
    Write-Host ""
    Write-Host "失败项：" -ForegroundColor Red
    $results | Where-Object { $_.Status -eq "FAIL" } | ForEach-Object {
        Write-Host "  - $($_.Name): $($_.Detail)" -ForegroundColor Red
    }
    exit 1
}

Write-Host ""
Write-Host "验证通过。" -ForegroundColor Green
exit 0
