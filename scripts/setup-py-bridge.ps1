<#
.SYNOPSIS
    为 uv 托管的 CPython 建立 PEP 514 桥接，让 py -3.X 可用。

.DESCRIPTION
    问题：py（Python Install Manager）的版本选择器（-3、-3.13）只匹配"核心公司名"。
    pymanager 源码 src/manage/tagutils.py：
        CORE_COMPANY_NAMES = frozenset(map(str.casefold, ["CPython", "PythonCore", ""]))
    而 uv 注册在 Astral 公司下（符合 PEP 514 礼节，不占官方命名空间），
    所以开箱状态 py -3.13 必然失败，并且报错会诱导用户去 py install 装第二份 Python。

    解法：三个关键决定，缺一不可
      1. 公司名用 CPython        —— 在核心名单里，且不被官方安装器占用
      2. 标签用 3.13（无补丁号）  —— uv 升级会删 Astral\CPython3.13.18，不会碰 CPython\3.13
      3. InstallPath 指向 junction —— uv 升级是重定向 junction，注册项零改动

    这是一个幂等操作，重复运行安全。

.PARAMETER MajorMinor
    主次版本号，如 "3.13"。必填。

.PARAMETER Force
    即使现有注册项指向的路径仍然有效，也强制重写。

.EXAMPLE
    .\setup-py-bridge.ps1 -MajorMinor 3.13

.EXAMPLE
    # 先看有哪些 junction，再决定版本号
    Get-ChildItem "$env:APPDATA\uv\python" -Directory -Force |
        Where-Object LinkType -eq Junction | Select-Object Name, Target
    .\setup-py-bridge.ps1 -MajorMinor 3.13
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d+\.\d+$')]
    [string]$MajorMinor,

    [switch]$Force
)

$ErrorActionPreference = "Stop"

$root   = Join-Path $env:APPDATA "uv\python"
$prefix = Join-Path $root "cpython-$MajorMinor-windows-x86_64-none"
$key    = "HKCU:\Software\Python\CPython\$MajorMinor"
$ip     = Join-Path $key "InstallPath"

Write-Host "uv 运行时目录: $root" -ForegroundColor Cyan

if (-not (Test-Path $root)) {
    throw "uv 运行时目录不存在：$root`n先运行：uv python install $MajorMinor --default"
}

# 必须指向 junction（不带补丁号），不能用版本目录
if (-not (Test-Path $prefix)) {
    Write-Host "未找到 junction：$prefix" -ForegroundColor Red
    Write-Host "当前可用的 junction：" -ForegroundColor Yellow
    Get-ChildItem $root -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.LinkType -eq "Junction" } |
        ForEach-Object { "  $($_.Name)  ->  $($_.Target)" }
    throw "请检查版本号，或先运行：uv python install $MajorMinor --default"
}

$item = Get-Item $prefix -Force
if ($item.LinkType -ne "Junction") {
    throw "$prefix 不是 junction。为防止补丁升级后失效，拒绝指向版本目录。"
}

if (-not (Test-Path (Join-Path $prefix "python.exe"))) {
    throw "$prefix 里没有 python.exe，junction 可能已损坏。"
}

Write-Host "junction   : $prefix" -ForegroundColor Green
Write-Host "指向       : $($item.Target)" -ForegroundColor Green

# 幂等检查
if (-not $Force -and (Test-Path $ip)) {
    $existing = (Get-ItemProperty $ip -ErrorAction SilentlyContinue)."(default)"
    if ($existing -eq $prefix -and (Test-Path (Join-Path $existing "python.exe"))) {
        Write-Host "桥接已存在且有效，无需改动：$existing" -ForegroundColor Green
        Write-Host "（如需强制重写，加 -Force）"
        return
    }
    Write-Host "现有注册项指向：$existing —— 将重写" -ForegroundColor Yellow
}

New-Item -Path $ip -Force | Out-Null

Set-ItemProperty -Path $key -Name "DisplayName"     -Value "CPython $MajorMinor (uv)"
Set-ItemProperty -Path $key -Name "SysVersion"      -Value $MajorMinor
Set-ItemProperty -Path $key -Name "SysArchitecture" -Value "64bit"
Set-ItemProperty -Path $key -Name "SupportUrl"      -Value "https://github.com/astral-sh/uv"
Set-ItemProperty -Path $key -Name "_Note"           -Value (
    "Hand-made PEP 514 bridge: lets py resolve uv-managed CPython. " +
    "InstallPath points at the cpython-$MajorMinor-* junction so patch upgrades need no edit. " +
    "Do not delete. See ~\.uv\README.md"
)

Set-ItemProperty -Path $ip -Name "(default)"              -Value $prefix
Set-ItemProperty -Path $ip -Name "ExecutablePath"         -Value (Join-Path $prefix "python.exe")
Set-ItemProperty -Path $ip -Name "WindowedExecutablePath" -Value (Join-Path $prefix "pythonw.exe")

Write-Host "桥接已建立：$key -> $prefix" -ForegroundColor Green

# 立刻验证
Write-Host ""
Write-Host "验证：" -ForegroundColor Cyan
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

if (Get-Command py -ErrorAction SilentlyContinue) {
    & py list 2>&1 | Out-String | Write-Host
    foreach ($a in @("", "-$MajorMinor", "-V:$MajorMinor")) {
        $out = (cmd /c "py $a -c ""print(1)"" 2>&1") -join ""
        $ok  = if ($out.Trim() -eq "1") { "OK  " } else { "FAIL" }
        "  [{0}] py {1}" -f $ok, $(if ($a) { $a } else { "(裸)" })
    }
} else {
    Write-Host "  没有 py 命令，无法验证。若未安装 Python Install Manager，桥接无实际作用。" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "别忘了配置 $env:APPDATA\Python\pymanager.json：" -ForegroundColor Yellow
Write-Host "    { `"default_tag`": `"$MajorMinor`", `"automatic_install`": false }"
Write-Host "可运行：.\configure-pymanager.ps1 -MajorMinor $MajorMinor"
