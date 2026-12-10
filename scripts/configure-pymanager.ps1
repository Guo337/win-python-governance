<#
.SYNOPSIS
    配置 pymanager，避免它自动下载安装官方 CPython。

.DESCRIPTION
    两个字段决定行为：

      default_tag        —— 裸 py 用哪个运行时。省略公司名即表示核心命名空间。
      automatic_install  —— 关键。pymanager 在"零可管理运行时"状态下，
                            任何启动命令都会自动下载安装最新 CPython。
                            实测：py uninstall 3.14 成功后，下次 py --version 就又装回来了。
                            社区同款报告：pymanager issue #125

    本脚本会把 default_tag 设置为指定的主次版本号（不含补丁号，以便 uv 补丁升级后无需修改）。

.PARAMETER MajorMinor
    主次版本号，如 "3.13"。

.PARAMETER AutomaticInstall
    是否允许 pymanager 自动安装。默认 false（强烈建议保持 false）。

.PARAMETER Show
    只显示当前配置，不修改。

.EXAMPLE
    .\configure-pymanager.ps1 -MajorMinor 3.13

.EXAMPLE
    .\configure-pymanager.ps1 -Show
#>
[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+$')]
    [string]$MajorMinor,

    [bool]$AutomaticInstall = $false,

    [switch]$Show
)

$ErrorActionPreference = "Stop"

$cfgDir  = Join-Path $env:APPDATA "Python"
$cfgFile = Join-Path $cfgDir "pymanager.json"

if ($Show -or -not $MajorMinor) {
    Write-Host "配置文件: $cfgFile" -ForegroundColor Cyan
    if (Test-Path $cfgFile) {
        Get-Content $cfgFile -Raw | Write-Host
    } else {
        Write-Host "(不存在)" -ForegroundColor Yellow
    }
    if (-not $MajorMinor) {
        Write-Host ""
        Write-Host "要修改，请指定 -MajorMinor，例如：" -ForegroundColor Yellow
        Write-Host "    .\configure-pymanager.ps1 -MajorMinor 3.13"
    }
    return
}

New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null

# 保留未知字段，只改这两个
$cfg = [ordered]@{}
if (Test-Path $cfgFile) {
    try {
        $existing = Get-Content $cfgFile -Raw | ConvertFrom-Json
        foreach ($p in $existing.PSObject.Properties) {
            $cfg[$p.Name] = $p.Value
        }
    } catch {
        Write-Host "现有配置无法解析，将重写：$($_.Exception.Message)" -ForegroundColor Yellow
    }
}

$cfg["default_tag"]       = $MajorMinor
$cfg["automatic_install"] = $AutomaticInstall

$json = $cfg | ConvertTo-Json -Depth 10
Set-Content -Path $cfgFile -Value $json -Encoding UTF8

Write-Host "已写入 $cfgFile" -ForegroundColor Green
Get-Content $cfgFile -Raw | Write-Host

if ($AutomaticInstall) {
    Write-Host "警告：automatic_install = true，pymanager 可能在无运行时状态下自动安装 Python。" -ForegroundColor Yellow
}

# 验证
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

if (Get-Command py -ErrorAction SilentlyContinue) {
    Write-Host ""
    Write-Host "当前默认运行时：" -ForegroundColor Cyan
    $exe = (& py -c "import sys;print(sys.executable)" 2>&1) -join ""
    Write-Host "  $($exe.Trim())"
    if ($exe -notmatch 'uv\\python') {
        Write-Host "  注意：这不像是 uv 管理的解释器。若出现官方 CPython，见教程反模式 7.3。" -ForegroundColor Yellow
    }
}
