# Maintain the user's standalone uv binaries, Python patch line, and py bridge.
# Task registration is managed separately; output is written to the uv log.
#
# -DryRun             Preview actions; the log and read-only py check still run.
# -NoUvUpdate         Skip the standalone uv binaries.
# -NoPythonUpgrade    Skip the interpreter patch update.
# -RepairVenvHome     Allow rewriting discovered venv home paths.
# -VenvScanRoots      Add roots to the default venv scan.
# -VenvScanDepth      Scan depth for each root (default 4).
# -IndexUrl           pip index for the uv wheel fallback.
# -PythonMirror       uv mirror for Python downloads.

param(
    [string]$IndexUrl     = "",
    [string]$PythonMirror = "",
    [string]$PythonVersion = "3.13",
    [int]$PythonUpgradeTimeoutSec = 180,
    [string[]]$VenvScanRoots = @(),
    [ValidateRange(1, 32)]
    [int]$VenvScanDepth = 4,
    [switch]$DryRun,
    [switch]$NoUvUpdate,
    [switch]$NoPythonUpgrade,
    [switch]$RepairVenvHome
)

function Get-PipConfigIndexes {
    # Heuristically inspect common pip settings for the warning below.
    $sources = @()
    $files = @()
    if ($env:PIP_CONFIG_FILE) { $files += $env:PIP_CONFIG_FILE }
    $files += @(
        (Join-Path $env:APPDATA "pip\pip.ini"),
        (Join-Path $env:USERPROFILE ".config\pip\pip.ini"),
        (Join-Path $env:PROGRAMDATA "pip\pip.ini")
    )
    if ($env:PIP_INDEX_URL) { $sources += $env:PIP_INDEX_URL }
    foreach ($f in $files) {
        if (-not (Test-Path $f)) { continue }
        foreach ($line in (Get-Content $f -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*(index-url|extra-index-url)\s*=\s*(\S+)') {
                $sources += $Matches[2]
            }
        }
    }
    return $sources
}

function Test-MirrorConfigured {
    if ($IndexUrl) { return $true }
    return ((Get-PipConfigIndexes).Count -gt 0)
}

$ErrorActionPreference = "Continue"

$logDir     = Join-Path $env:USERPROFILE ".uv\logs"
$logFile    = Join-Path $logDir "auto-update.log"
$installDir = Join-Path $env:USERPROFILE ".local\bin"
$exeNames   = @("uv.exe", "uvx.exe", "uvw.exe")

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

# Rebuild PATH for child processes launched by Task Scheduler.
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

function Write-Log([string]$Text) {
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$stamp  $Text" | Add-Content -Path $logFile -Encoding UTF8
}

function Write-LogFile([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    # Decode redirected native output with the active Windows code page.
    foreach ($line in (Get-Content $Path -Encoding Default -ErrorAction SilentlyContinue)) {
        if ($line -match '^\s*$') { continue }
        Write-Log "  $line"
    }
}

function Get-UvVersion([string]$Exe) {
    try {
        $raw = (& $Exe --version 2>&1 | Out-String).Trim()
        if ($raw -match '^uv\s+(\S+)') { return $Matches[1] }
    } catch { }
    return $null
}

function Compare-Version([string]$A, [string]$B) {
    $pa = $A.Split('.') | ForEach-Object { [int]$_ }
    $pb = $B.Split('.') | ForEach-Object { [int]$_ }
    for ($i = 0; $i -lt 3; $i++) {
        if ($pa[$i] -ne $pb[$i]) { return $pa[$i] - $pb[$i] }
    }
    return 0
}

# PyPI wheel fallback; any attempted self-update must be restored before this runs.
function Invoke-UvWheelUpdate {
    try {
        return Invoke-UvWheelUpdateCore
    } catch {
        Write-Log "FAIL  unexpected PyPI fallback error: $($_.Exception.Message)"
        return 1
    }
}

function Restore-UvSnapshot {
    param(
        [string]$Backup,
        [string[]]$Names,
        [string]$InstallDirectory,
        [string]$ExpectedVersion
    )

    foreach ($name in $Names) {
        try {
            Copy-Item -LiteralPath (Join-Path $Backup $name) `
                      -Destination (Join-Path $InstallDirectory $name) `
                      -Force -ErrorAction Stop
        } catch {
            Write-Log "FAIL  cannot restore $name : $($_.Exception.Message)"
        }
    }

    $verified = $true
    foreach ($name in $Names) {
        try {
            $snapshotHash = (Get-FileHash -LiteralPath (Join-Path $Backup $name) `
                                         -Algorithm SHA256 -ErrorAction Stop).Hash
            $restoredHash = (Get-FileHash -LiteralPath (Join-Path $InstallDirectory $name) `
                                         -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($snapshotHash -ne $restoredHash) {
                throw "restored file does not match its snapshot"
            }
        } catch {
            Write-Log "FAIL  restored $name did not verify: $($_.Exception.Message)"
            $verified = $false
        }
    }

    $restoredVersion = Get-UvVersion (Join-Path $InstallDirectory "uv.exe")
    if ($restoredVersion -ne $ExpectedVersion) {
        Write-Log "FAIL  restored uv reports '$restoredVersion', expected $ExpectedVersion"
        $verified = $false
    }
    return $verified
}

function Get-UvExecutableVersion([string]$Exe) {
    try {
        $raw = (& $Exe --version 2>&1 | Out-String).Trim()
        $code = $LASTEXITCODE
        if ($code -eq 0 -and $raw -match '^(?:uv|uvx|uvw)\s+(\d+\.\d+\.\d+)') {
            return $Matches[1]
        }
    } catch { }
    return $null
}

function Test-UvInstallation {
    param(
        [string]$ExpectedSigner,
        [string]$ExpectedVersion,
        [switch]$AsWarning
    )

    $level = if ($AsWarning) { "WARN " } else { "FAIL " }
    $verified = $true
    foreach ($name in $exeNames) {
        $path = Join-Path $installDir $name
        $signature = Get-AuthenticodeSignature -FilePath $path
        if ($signature.Status -ne "Valid" -or -not $signature.SignerCertificate -or
            $signature.SignerCertificate.Thumbprint -ne $ExpectedSigner) {
            Write-Log "$level installed '$name' signature or signer did not verify"
            $verified = $false
            continue
        }
        $version = Get-UvExecutableVersion $path
        if (-not $version -or $version -ne $ExpectedVersion) {
            Write-Log "$level installed '$name' reports '$version', expected '$ExpectedVersion'"
            $verified = $false
        }
    }
    return $verified
}

function New-UvSnapshot {
    param([string]$ExpectedVersion)

    $recoveryRoot = Join-Path $env:USERPROFILE ".uv\recovery"
    $backup = $null
    try {
        New-Item -ItemType Directory -Force -Path $recoveryRoot -ErrorAction Stop | Out-Null
        $backup = Join-Path $recoveryRoot ("uv-update-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $backup -ErrorAction Stop | Out-Null
        foreach ($name in $exeNames) {
            $source = Join-Path $installDir $name
            $snapshot = Join-Path $backup $name
            Copy-Item -LiteralPath $source -Destination $snapshot -Force -ErrorAction Stop
            $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256 -ErrorAction Stop).Hash
            $snapshotHash = (Get-FileHash -LiteralPath $snapshot -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($sourceHash -ne $snapshotHash) {
                throw "snapshot does not match $name"
            }
        }
        if ((Get-UvVersion (Join-Path $backup "uv.exe")) -ne $ExpectedVersion) {
            throw "snapshot uv.exe does not report $ExpectedVersion"
        }
        return $backup
    } catch {
        Write-Log "FAIL  cannot create a verified uv snapshot: $($_.Exception.Message)"
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
        }
        return $null
    }
}

function Invoke-UvSelfUpdate {
    $uvExe = Join-Path $installDir "uv.exe"
    $installed = Get-UvVersion $uvExe
    if (-not $installed) {
        Write-Log "WARN  cannot run the installed uv.exe; self-update is unavailable"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $true }
    }

    $signature = Get-AuthenticodeSignature -FilePath $uvExe
    if ($signature.Status -ne "Valid" -or -not $signature.SignerCertificate) {
        Write-Log "WARN  installed uv.exe signer cannot be trusted; skipping self-update"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $true }
    }
    $expectedSigner = $signature.SignerCertificate.Thumbprint
    if (-not (Test-UvInstallation -ExpectedSigner $expectedSigner -ExpectedVersion $installed -AsWarning)) {
        Write-Log "WARN  installed uv executables are inconsistent; skipping self-update"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $true }
    }

    $backup = New-UvSnapshot -ExpectedVersion $installed
    if (-not $backup) {
        Write-Log "WARN  self-update skipped because a recovery snapshot could not be verified"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $true }
    }
    Write-Log "SELF  saved uv recovery snapshot at $backup"

    $previousDownloadUrl = $env:UV_DOWNLOAD_URL
    $hadDownloadUrl = Test-Path Env:UV_DOWNLOAD_URL
    $result = $null
    try {
        $env:UV_DOWNLOAD_URL = "https://mirrors.ustc.edu.cn/github-release/astral-sh/uv/LatestRelease/"
        Write-Log "SELF  running uv self update with USTC as the installer payload source"
        $result = Invoke-UvCommand -Arguments @("self", "update") `
            -TimeoutSec 300 -ExecutablePath $uvExe
    } catch {
        Write-Log "WARN  uv self update could not complete: $($_.Exception.Message)"
    } finally {
        if ($hadDownloadUrl) {
            $env:UV_DOWNLOAD_URL = $previousDownloadUrl
        } else {
            Remove-Item Env:UV_DOWNLOAD_URL -ErrorAction SilentlyContinue
        }
    }

    if ($result -and $result.TimedOut) {
        Write-Log "FAIL  uv self update timed out; snapshot retained at $backup"
        Write-Log "      fallback is disabled because the installer process may still be active"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $false }
    }

    if ($result -and $result.ExitCode -eq 0) {
        $after = Get-UvVersion $uvExe
        if ($after -and (Compare-Version $after $installed) -ge 0 -and
            (Test-UvInstallation -ExpectedSigner $expectedSigner -ExpectedVersion $after -AsWarning)) {
            if ($after -eq $installed) {
                Write-Log "OK    uv self update reports $after; all three executables verified"
            } else {
                Write-Log "OK    uv self update upgraded $installed -> $after; all three executables verified"
            }
            try {
                Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop
            } catch {
                Write-Log "WARN  could not remove recovery snapshot $backup : $($_.Exception.Message)"
            }
            return [pscustomobject]@{ ExitCode = 0; SafeToFallback = $false }
        }
        Write-Log "WARN  uv self update returned success but post-update verification failed"
    } elseif ($result) {
        Write-Log "WARN  uv self update returned $($result.ExitCode)"
    } else {
        Write-Log "WARN  uv self update could not be started"
    }

    $restored = Restore-UvSnapshot -Backup $backup -Names $exeNames `
        -InstallDirectory $installDir -ExpectedVersion $installed
    if (-not $restored) {
        Write-Log "FAIL  cannot verify recovery; snapshot retained at $backup"
        return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $false }
    }
    try {
        Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop
    } catch {
        Write-Log "WARN  could not remove verified recovery snapshot $backup : $($_.Exception.Message)"
    }
    Write-Log "WARN  original uv files restored; proceeding to the PyPI fallback"
    return [pscustomobject]@{ ExitCode = 1; SafeToFallback = $true }
}

function Invoke-UvUpdate {
    try {
        $selfResult = Invoke-UvSelfUpdate
        if ($selfResult.ExitCode -eq 0) { return 0 }
        if (-not $selfResult.SafeToFallback) {
            $script:UvUpdateSafeToContinue = $false
            return 1
        }

        Write-Log "FALLBACK  trying the configured PyPI wheel source"
        $fallbackResult = Invoke-UvWheelUpdate
        $currentVersion = Get-UvVersion (Join-Path $installDir "uv.exe")
        $currentSignature = Get-AuthenticodeSignature -FilePath (Join-Path $installDir "uv.exe")
        $installationVerified = $currentVersion -and $currentSignature.Status -eq "Valid" -and
            $currentSignature.SignerCertificate -and
            (Test-UvInstallation -ExpectedSigner $currentSignature.SignerCertificate.Thumbprint `
                                 -ExpectedVersion $currentVersion -AsWarning)
        if (-not $installationVerified) {
            $script:UvUpdateSafeToContinue = $false
            Write-Log "FAIL  uv files are not verified after the update attempts"
            return 1
        }
        if ($fallbackResult -ne 0) {
            Write-Log "WARN  uv update failed, but the installed executables remain verified"
        }
        return $fallbackResult
    } catch {
        $script:UvUpdateSafeToContinue = $false
        Write-Log "FAIL  unexpected uv update error: $($_.Exception.Message)"
        return 1
    }
}

function Invoke-UvWheelUpdateCore {
    $uvExe     = Join-Path $installDir "uv.exe"
    $installed = Get-UvVersion $uvExe
    if (-not $installed) {
        Write-Log "FAIL  cannot run '$uvExe --version'; aborting"
        return 1
    }

    $python = (Get-Command python.exe -ErrorAction SilentlyContinue).Source
    if (-not $python) {
        Write-Log "FAIL  python.exe not on PATH; cannot reach the PyPI mirror"
        return 1
    }

    $tmp = Join-Path $env:TEMP ("uv-update-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
    $backup = $null
    $preserveBackup = $false
    $replacementStarted = $false
    $rollbackComplete = $false
    $committed = $false
    try {
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        $dlOut = Join-Path $tmp "pip.out"
        $dlErr = Join-Path $tmp "pip.err"

        # Download the wheel without installing it into the selected interpreter.
        # Omit --index-url when unspecified so pip applies its own configuration.
        $argLine = '-m pip download uv --no-deps --no-cache-dir'
        if ($IndexUrl) { $argLine += ' --index-url ' + $IndexUrl }
        $argLine += ' -d "' + $tmp + '"'
        $proc = Start-Process -FilePath $python -ArgumentList $argLine `
                              -Wait -NoNewWindow -PassThru `
                              -RedirectStandardOutput $dlOut `
                              -RedirectStandardError $dlErr
        $dlCode = $proc.ExitCode

        # Keep pip's output so the log shows which indexes it actually used.
        Write-LogFile $dlOut
        Write-LogFile $dlErr

        $wheel = Get-ChildItem $tmp -Filter "uv-*.whl" -ErrorAction SilentlyContinue |
                 Select-Object -First 1

        if ($dlCode -ne 0 -or -not $wheel) {
            Write-Log "FAIL  could not fetch the wheel from the mirror (exit=$dlCode); nothing changed"
            return 1
        }

        if ($wheel.Name -notmatch '^uv-(\d+\.\d+\.\d+)') {
            Write-Log "FAIL  unexpected wheel name '$($wheel.Name)'; nothing changed"
            return 1
        }
        $available = $Matches[1]

        $installedSignature = Get-AuthenticodeSignature -FilePath $uvExe
        if ($installedSignature.Status -ne "Valid" -or -not $installedSignature.SignerCertificate) {
            Write-Log "FAIL  installed uv.exe signature is '$($installedSignature.Status)'; cannot establish signer trust"
            return 1
        }
        $expectedSigner = $installedSignature.SignerCertificate.Thumbprint
        $versionComparison = Compare-Version $available $installed
        $installationVerified = Test-UvInstallation -ExpectedSigner $expectedSigner `
            -ExpectedVersion $installed -AsWarning

        if ($versionComparison -lt 0) {
            if ($installationVerified) {
                Write-Log "OK    installed version $installed is newer than wheel $available; nothing to do"
                return 0
            }
            Write-Log "FAIL  wheel $available is older than inconsistent installed binaries $installed"
            return 1
        }
        if ($versionComparison -eq 0 -and $installationVerified) {
            Write-Log "OK    already up to date ($installed); newest found $available, nothing to do"
            return 0
        }
        if ($versionComparison -eq 0) {
            Write-Log "repair: reinstalling the verified $available wheel to repair inconsistent executables"
        } else {
            Write-Log "update: $installed -> $available (from $($wheel.Name))"
        }

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($wheel.FullName)
        try {
            foreach ($name in $exeNames) {
                $entry = $zip.Entries |
                         Where-Object { $_.FullName -like "*.data/scripts/$name" } |
                         Select-Object -First 1
                if (-not $entry) {
                    Write-Log "FAIL  '$name' missing from the wheel; nothing changed"
                    return 1
                }
                [IO.Compression.ZipFileExtensions]::ExtractToFile(
                    $entry, (Join-Path $tmp $name), $true)
            }
        } finally {
            $zip.Dispose()
        }

        # Require the staged uv version to match the wheel's version.
        $stagedVersion = Get-UvVersion (Join-Path $tmp "uv.exe")
        if ($stagedVersion -ne $available) {
            Write-Log "FAIL  staged uv reports '$stagedVersion', wheel claims '$available'; aborting"
            return 1
        }

        foreach ($name in $exeNames) {
            $stagedPath = Join-Path $tmp $name
            $binaryVersion = Get-UvExecutableVersion $stagedPath
            if ($binaryVersion -ne $available) {
                Write-Log "FAIL  staged '$name' reports '$binaryVersion', wheel claims '$available'; aborting"
                return 1
            }
            $sig = Get-AuthenticodeSignature -FilePath $stagedPath
            if ($sig.Status -ne "Valid") {
                Write-Log "FAIL  '$name' signature is '$($sig.Status)', not Valid; aborting"
                return 1
            }
            if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $expectedSigner) {
                Write-Log "FAIL  '$name' signer does not match the installed uv.exe signer; aborting"
                return 1
            }
        }
        Write-Log "  signature and signer match installed uv.exe; staged version verified"

        # Keep the recovery snapshot outside the temporary download directory.
        $recoveryRoot = Join-Path $env:USERPROFILE ".uv\recovery"
        New-Item -ItemType Directory -Force -Path $recoveryRoot -ErrorAction Stop | Out-Null
        $backup = Join-Path $recoveryRoot ("uv-update-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $backup -ErrorAction Stop | Out-Null
        foreach ($name in $exeNames) {
            try {
                Copy-Item -LiteralPath (Join-Path $installDir $name) `
                          -Destination (Join-Path $backup $name) -Force -ErrorAction Stop
                $originalHash = (Get-FileHash -LiteralPath (Join-Path $installDir $name) `
                                              -Algorithm SHA256 -ErrorAction Stop).Hash
                $snapshotHash = (Get-FileHash -LiteralPath (Join-Path $backup $name) `
                                              -Algorithm SHA256 -ErrorAction Stop).Hash
                if ($originalHash -ne $snapshotHash) {
                    throw "snapshot does not match the installed file"
                }
            } catch {
                Write-Log "FAIL  cannot snapshot $name : $($_.Exception.Message)"
                Write-Log "      nothing was replaced; uv stays at $installed"
                return 1
            }
        }

        $replacementStarted = $true
        foreach ($name in $exeNames) {
            try {
                Move-Item -LiteralPath (Join-Path $tmp $name) `
                          -Destination (Join-Path $installDir $name) `
                          -Force -ErrorAction Stop
            } catch {
                # A running executable may be locked; report the failed replacement.
                Write-Log "FAIL  cannot replace $name : $($_.Exception.Message)"
                $preserveBackup = $true
                $rollbackComplete = Restore-UvSnapshot -Backup $backup -Names $exeNames `
                    -InstallDirectory $installDir -ExpectedVersion $installed
                if ($rollbackComplete) {
                    $preserveBackup = $false
                    Write-Log "      rollback verified; uv restored to $installed"
                } else {
                    Write-Log "      recovery snapshot retained at $backup"
                }
                return 1
            }
        }

        $after = Get-UvVersion $uvExe
        if ($after -ne $available) {
            Write-Log "FAIL  after replace uv reports '$after', expected '$available'"
            $preserveBackup = $true
            $rollbackComplete = Restore-UvSnapshot -Backup $backup -Names $exeNames `
                -InstallDirectory $installDir -ExpectedVersion $installed
            if ($rollbackComplete) {
                $preserveBackup = $false
                Write-Log "      rollback verified; uv restored to $installed"
            } else {
                Write-Log "      recovery snapshot retained at $backup"
            }
            return 1
        }

        if (-not (Test-UvInstallation -ExpectedSigner $expectedSigner -ExpectedVersion $available)) {
            $preserveBackup = $true
            $rollbackComplete = Restore-UvSnapshot -Backup $backup -Names $exeNames `
                -InstallDirectory $installDir -ExpectedVersion $installed
            if ($rollbackComplete) {
                $preserveBackup = $false
                Write-Log "      rollback verified; uv restored to $installed"
            } else {
                Write-Log "      recovery snapshot retained at $backup"
            }
            return 1
        }

        $committed = $true
        Write-Log "OK    upgraded $installed -> $after"
        return 0
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        if ($replacementStarted -and -not $committed -and -not $rollbackComplete -and
            $backup -and (Test-Path -LiteralPath $backup)) {
            Write-Log "FAIL  update did not complete; attempting recovery from snapshot"
            $preserveBackup = $true
            $rollbackComplete = Restore-UvSnapshot -Backup $backup -Names $exeNames `
                -InstallDirectory $installDir -ExpectedVersion $installed
            if ($rollbackComplete) {
                $preserveBackup = $false
                Write-Log "      rollback verified; uv restored to $installed"
            } else {
                Write-Log "      recovery snapshot retained at $backup"
            }
        }
        if ($backup -and (Test-Path -LiteralPath $backup) -and -not $preserveBackup) {
            try {
                Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop
            } catch {
                Write-Log "WARN  could not remove recovery snapshot $backup : $($_.Exception.Message)"
            }
        }
    }
}

# Repair the per-user PEP 514 registration and verify the interpreter selected by py.

$bridgeCompany = "CPython"
$bridgeTag     = "3.13"
$bridgeKey     = "HKCU:\Software\Python\$bridgeCompany\$bridgeTag"
$bridgeRoot    = Join-Path $env:APPDATA "uv\python"
$managerConfig = Join-Path $env:APPDATA "Python\pymanager.json"

function Get-UvJunction {
    # Select versionless uv junctions, not patch-version directories.
    if (-not (Test-Path $bridgeRoot)) { return @() }
    return @(
        Get-ChildItem $bridgeRoot -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.LinkType -eq "Junction" -and $_.Name -match '^cpython-\d+\.\d+-' } |
        Sort-Object { [version]($_.Name -replace '^cpython-(\d+\.\d+)-.*$', '$1') } -Descending
    )
}

function Set-PyBridge([string]$Prefix, [string]$MajorMinor) {
    $installPath = Join-Path $bridgeKey "InstallPath"
    New-Item -Path $installPath -Force -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $bridgeKey   -Name "DisplayName"     -Value "CPython $MajorMinor (uv)" -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $bridgeKey   -Name "SysVersion"      -Value $MajorMinor -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $bridgeKey   -Name "SysArchitecture" -Value "64bit" -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $bridgeKey   -Name "SupportUrl"      -Value "https://github.com/astral-sh/uv" -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $bridgeKey   -Name "_Note"           -Value "Hand-made PEP 514 bridge: lets py resolve uv-managed CPython. InstallPath points at the cpython-$MajorMinor-* junction so patch upgrades need no edit. Do not delete. See ~\.uv\README.md" -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $installPath -Name "(default)"              -Value $Prefix -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $installPath -Name "ExecutablePath"         -Value (Join-Path $Prefix "python.exe") -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $installPath -Name "WindowedExecutablePath" -Value (Join-Path $Prefix "pythonw.exe") -ErrorAction Stop | Out-Null
}

function Set-ManagerDefaultTag([string]$Tag) {
    if (-not (Test-Path $managerConfig)) { return $false }
    try {
        $cfg = Get-Content $managerConfig -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($cfg.default_tag -eq $Tag) { return $false }
        if ($DryRun) { return $true }
        $cfg.default_tag = $Tag
        $cfg | ConvertTo-Json -Depth 5 | Set-Content -Path $managerConfig -Encoding UTF8 -ErrorAction Stop
        return $true
    } catch {
        Write-Log "WARN  cannot update pymanager.json: $($_.Exception.Message)"
        return $false
    }
}

function Repair-PyBridge {
    $junctions = Get-UvJunction
    $targetJunction = $junctions |
                      Where-Object { $_.Name -match "^cpython-$([regex]::Escape($bridgeTag))-" } |
                      Select-Object -First 1
    if (-not $targetJunction) {
        Write-Log "BRIDGE  no cpython-$bridgeTag junction found under $bridgeRoot; refusing cross-version fallback"
        if (Test-Path $bridgeKey) {
            if ($DryRun) {
                Write-Log "DRYRUN  would remove stale $bridgeCompany\$bridgeTag registration"
            } else {
                try {
                    Remove-Item $bridgeKey -Recurse -Force -ErrorAction Stop
                    Write-Log "BRIDGE  removed stale $bridgeCompany\$bridgeTag registration"
                } catch {
                    Write-Log "FAIL  cannot remove stale bridge registration: $($_.Exception.Message)"
                    return 1
                }
            }
        }
        return 0
    }

    $registered = $null
    if (Test-Path $bridgeKey) {
        $registered = (Get-ItemProperty (Join-Path $bridgeKey "InstallPath") -ErrorAction SilentlyContinue)."(default)"
    }
    $expectedPath = $targetJunction.FullName.TrimEnd([char[]]@('\', '/'))
    $registeredPath = if ($registered) { $registered.TrimEnd([char[]]@('\', '/')) } else { $null }
    $matchesJunction = $registeredPath -and
        [string]::Equals($registeredPath, $expectedPath, [StringComparison]::OrdinalIgnoreCase)
    $live = $matchesJunction -and (Test-Path (Join-Path $expectedPath "python.exe"))

    if (-not $live) {
        if ($DryRun) {
            Write-Log "DRYRUN  would register $bridgeCompany\$bridgeTag -> $($targetJunction.Name)"
        } else {
            Write-Log "BRIDGE  rebuilding $bridgeCompany\$bridgeTag -> $($targetJunction.Name)"
            try {
                Set-PyBridge -Prefix $targetJunction.FullName -MajorMinor $bridgeTag
            } catch {
                Write-Log "FAIL  cannot write the bridge key: $($_.Exception.Message)"
                return 1
            }
        }
    } else {
        Write-Log "BRIDGE  OK    $bridgeCompany\$bridgeTag -> $registered"
    }

    if (Set-ManagerDefaultTag $bridgeTag) {
        if ($DryRun) {
            Write-Log "DRYRUN  would set pymanager default_tag -> $bridgeTag"
        } else {
            Write-Log "BRIDGE  updated pymanager default_tag -> $bridgeTag"
        }
    }

    # Verify py resolves to the expected junction executable.
    $exe = ((& py -c "import sys;print(sys.executable)" 2>&1) | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $exe) {
        Write-Log "WARN  'py' does not launch: $exe"
        return 1
    }
    $expectedExe = Join-Path $expectedPath "python.exe"
    $resolvedExe = $exe.TrimEnd([char[]]@('\', '/'))
    if (-not [string]::Equals($resolvedExe, $expectedExe, [StringComparison]::OrdinalIgnoreCase)) {
        Write-Log "WARN  'py' resolves to $exe, expected $expectedExe"
        return 1
    }
    Write-Log "BRIDGE  OK    py -> $exe"
    return 0
}

# Inspect venv home paths before upgrading: a patch-pinned venv can keep using
# an older interpreter after the corresponding directory is removed.

function Get-PinnedVenvs {
    $pinned = @()
    $roots = @($env:USERPROFILE) + @($VenvScanRoots)
    $roots = @($roots |
        Where-Object { $_ } |
        ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } |
        Select-Object -Unique)
    $cfgs = @()
    Write-Log "venv guard: roots=$($roots -join '; ') depth=$VenvScanDepth"
    foreach ($root in $roots) {
        if (-not (Test-Path $root)) {
            Write-Log "WARN  venv scan root not found: $root"
            continue
        }
        $excludePattern = '\\\.uv\\cache\\|\\node_modules\\|\\\.git\\|\\Windows\\'
        $isProfileRoot = [string]::Equals(
            $root.TrimEnd([char[]]@('\', '/')),
            $env:USERPROFILE.TrimEnd([char[]]@('\', '/')),
            [StringComparison]::OrdinalIgnoreCase
        )
        if ($isProfileRoot) { $excludePattern = '\\AppData\\|' + $excludePattern }
        $cfgs += Get-ChildItem $root -Recurse -Depth $VenvScanDepth -Filter "pyvenv.cfg" -File -Force -ErrorAction SilentlyContinue |
                 Where-Object {
                     $_.FullName -notmatch $excludePattern
                 }
    }
    foreach ($cfg in ($cfgs | Sort-Object -Property FullName -Unique)) {
        $homePath = (Get-Content $cfg.FullName -ErrorAction SilentlyContinue |
                 Where-Object { $_ -match '^home\s*=' }) -replace '^home\s*=\s*', ''
        if ($homePath -and $homePath -match 'uv\\python\\cpython-\d+\.\d+\.\d+-') {
            $pinned += [pscustomobject]@{
                Venv = Split-Path $cfg.FullName -Parent
                Home = $homePath
                Cfg  = $cfg.FullName
            }
        }
    }
    return $pinned
}

function Repair-VenvHome {
    param($Pinned)
    $fixed = 0
    foreach ($p in $Pinned) {
        $newHome = $p.Home -replace '(cpython-\d+\.\d+)\.\d+(-)', '$1$2'
        if ($newHome -eq $p.Home) { continue }
        if (-not (Test-Path (Join-Path $newHome "python.exe"))) {
            Write-Log "WARN  cannot repair $($p.Venv): $newHome has no python.exe"
            continue
        }
        try {
            $lines = Get-Content $p.Cfg
            $out = foreach ($line in $lines) {
                if ($line -match '^home\s*=') { "home = $newHome" } else { $line }
            }
            Set-Content -Path $p.Cfg -Value $out -Encoding ASCII
            Write-Log "FIX   $($p.Venv)"
            Write-Log "        home: $($p.Home)"
            Write-Log "          ->  $newHome"
            $fixed++
        } catch {
            Write-Log "WARN  cannot rewrite $($p.Cfg): $($_.Exception.Message)"
        }
    }
    return $fixed
}

function Update-PythonInterpreter {
    if ($NoPythonUpgrade) {
        Write-Log "SKIP  interpreter upgrade (disabled by -NoPythonUpgrade)"
        return 0
    }
    if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
        Write-Log "FAIL  uv not on PATH; cannot upgrade the interpreter"
        return 1
    }

    $pinned = Get-PinnedVenvs
    if (@($pinned).Count -gt 0) {
        if ($RepairVenvHome) {
            if ($DryRun) {
                Write-Log "DRYRUN  would repoint $(@($pinned).Count) venv(s) to the junction:"
                foreach ($p in $pinned) { Write-Log "          $($p.Venv)" }
            } else {
                $n = Repair-VenvHome $pinned
                Write-Log "FIX   repointed $n of $(@($pinned).Count) venv(s) to the junction"
                $pinned = Get-PinnedVenvs
            }
        }
        if (@($pinned).Count -gt 0) {
            # Do not remove an interpreter directory still referenced by a venv.
            Write-Log "SKIP  interpreter upgrade: $(@($pinned).Count) venv(s) pin a patch version"
            foreach ($p in $pinned) {
                Write-Log "        $($p.Venv)"
                Write-Log "          home = $($p.Home)"
            }
            Write-Log "        fix with: update-uv.ps1 -RepairVenvHome"
            return 0
        }
    }

    $junction = Get-UvJunction | Where-Object { $_.Name -match "^cpython-$([regex]::Escape($PythonVersion))-" } |
                Select-Object -First 1
    if (-not $junction) {
        Write-Log "SKIP  interpreter upgrade: no cpython-$PythonVersion junction under $bridgeRoot"
        return 0
    }
    $before = $junction.Target
    $beforeVer = Split-Path $before -Leaf

    if ($DryRun) {
        Write-Log "DRYRUN  would run: uv python upgrade $PythonVersion"
        Remove-SupersededPatches -Keep $beforeVer
        return 0
    }

    $uvArgs = @("python", "upgrade", $PythonVersion)
    if ($PythonMirror) {
        $uvArgs += @("--mirror", $PythonMirror)
    } else {
        Write-Log "NOTE  no -PythonMirror given; the patch download comes from the official"
        Write-Log "      python-build-standalone host, which may be slow or unreachable"
    }

    $res = Invoke-UvCommand -Arguments $uvArgs -TimeoutSec $PythonUpgradeTimeoutSec
    if ($res.TimedOut) {
        Write-Log "FAIL  interpreter upgrade timed out after ${PythonUpgradeTimeoutSec}s and was killed"
        Write-Log "        inspect uv-managed Python versions before retrying"
        return 1
    }
    $code = $res.ExitCode

    if ($code -ne 0) {
        Write-Log "FAIL  interpreter upgrade returned $code; inspect its state before retrying"
        return 1
    }

    $afterJunction = Get-UvJunction | Where-Object { $_.Name -match "^cpython-$([regex]::Escape($PythonVersion))-" } |
                     Select-Object -First 1
    if (-not $afterJunction) {
        Write-Log "FAIL  the cpython-$PythonVersion junction is missing after the upgrade"
        return 1
    }
    $after = Split-Path $afterJunction.Target -Leaf

    $targetPython = Join-Path $afterJunction.FullName "python.exe"
    if (-not (Test-Path -LiteralPath $targetPython)) {
        Write-Log "FAIL  the cpython-$PythonVersion junction has no python.exe after the upgrade"
        return 1
    }
    $reported = ((& $targetPython -c "import sys;print(sys.version.split()[0])" 2>&1) | Out-String).Trim()
    $pythonExitCode = $LASTEXITCODE
    $patch = Get-PatchOf $after
    $expectedPythonVersion = if ($patch) { "$($patch.Minor).$($patch.Patch)" } else { $null }
    if ($pythonExitCode -ne 0 -or -not $expectedPythonVersion -or $reported -ne $expectedPythonVersion) {
        Write-Log "FAIL  upgraded interpreter verification failed: exit=$pythonExitCode, reported='$reported', expected='$expectedPythonVersion'"
        return 1
    }

    if ($beforeVer -eq $after) {
        Write-Log "OK    interpreter already current ($reported)"
    } else {
        Write-Log "OK    interpreter $beforeVer -> $after (reports $reported)"
    }

    Remove-SupersededPatches -Keep $after
    return 0
}

# Run uv commands with captured output, an explicit timeout, and a real exit code.
function Invoke-UvCommand {
    param(
        [string[]]$Arguments,
        [int]$TimeoutSec = 180,
        [string]$ExecutablePath
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = if ($ExecutablePath) { $ExecutablePath } else { (Get-Command uv).Source }
    $psi.Arguments              = ($Arguments | ForEach-Object {
                                      if ($_ -match '\s') { '"' + $_ + '"' } else { $_ }
                                  }) -join ' '
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::Default
    $psi.StandardErrorEncoding  = [Text.Encoding]::Default

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()
    # Drain both streams concurrently to avoid blocking on a full pipe.
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = -not $proc.WaitForExit($TimeoutSec * 1000)
    if ($timedOut) {
        try { $proc.Kill() } catch { }
        try { $null = $proc.WaitForExit(5000) } catch { }
    } else {
        $proc.WaitForExit()
    }

    foreach ($line in ($stdoutTask.Result -split "`r?`n")) {
        if ($line -match '^\s*$') { continue }
        Write-Log "  $line"
    }
    foreach ($line in ($stderrTask.Result -split "`r?`n")) {
        if ($line -match '^\s*$') { continue }
        Write-Log "  $line"
    }

    return [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $proc.ExitCode })
        TimedOut = $timedOut
    }
}

function Get-PatchOf {
    param([string]$Name)
    $m = [regex]::Match($Name, '^cpython-(\d+\.\d+)\.(\d+)-')
    if (-not $m.Success) { return $null }
    return [pscustomobject]@{ Minor = $m.Groups[1].Value; Patch = [int]$m.Groups[2].Value }
}

function Remove-SupersededPatches {
    param([string]$Keep)
    if (-not (Test-Path $bridgeRoot)) { return }

    $keepInfo = Get-PatchOf $Keep
    if (-not $keepInfo) { return }

    $dirs = Get-ChildItem $bridgeRoot -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { -not $_.LinkType }
    foreach ($d in $dirs) {
        $info = Get-PatchOf $d.Name
        if (-not $info) { continue }
        if ($info.Minor -ne $keepInfo.Minor) { continue }
        if ($info.Patch -ge $keepInfo.Patch) { continue }

        $ver = "$($info.Minor).$($info.Patch)"
        if ($DryRun) {
            Write-Log "DRYRUN  would uninstall superseded interpreter $ver ($($d.Name))"
            continue
        }
        $bytesBefore = (Get-ChildItem $d.FullName -Recurse -File -ErrorAction SilentlyContinue |
                        Measure-Object Length -Sum).Sum
        $res = Invoke-UvCommand -Arguments @("python", "uninstall", $ver) -TimeoutSec 120
        if ($res.ExitCode -eq 0) {
            Write-Log ("CLEAN  removed superseded interpreter {0} ({1:N0} MB)" -f $ver, ($bytesBefore / 1MB))
        } else {
            Write-Log "WARN  uv python uninstall $ver returned $($res.ExitCode); left in place"
        }
    }
}

$fallbackSource = if ($IndexUrl) { $IndexUrl } else { "pip default (pip.ini)" }
Write-Log "=== auto-update start (primary=uv self update/USTC, fallback=$fallbackSource) ==="
$script:UvUpdateSafeToContinue = $true
if ($DryRun) { Write-Log "DRYRUN  no change will be made" }

if (-not (Test-MirrorConfigured)) {
    Write-Log "WARN  no PyPI fallback index configured: -IndexUrl is empty and pip.ini has no index-url"
    Write-Log "        if self-update fails, pip will use its default PyPI index"
    Write-Log "        configure -IndexUrl https://<your-mirror>/simple for the fallback"
}

if ($NoUvUpdate) {
    Write-Log "SKIP  uv binary update (disabled by -NoUvUpdate)"
    $result = 0
} elseif ($DryRun) {
    Write-Log "DRYRUN  would run uv self update, then use the PyPI wheel fallback if needed"
    $result = 0
} else {
    $result = Invoke-UvUpdate
}

# Update the interpreter before checking the bridge that points to its junction.
if ($UvUpdateSafeToContinue) {
    $pyResult = Update-PythonInterpreter
} else {
    Write-Log "FAIL  interpreter maintenance skipped because uv executables could not be verified"
    $pyResult = 1
}
if ($pyResult -ne 0 -and $result -eq 0) { $result = $pyResult }

# Check the bridge against the post-update junction state.
$bridgeResult = Repair-PyBridge
if ($bridgeResult -ne 0 -and $result -eq 0) { $result = $bridgeResult }

# Retain a bounded tail when the log exceeds the size limit.
if ((Get-Item $logFile).Length -gt 512KB) {
    $tail = Get-Content -Path $logFile -Tail 500
    Set-Content -Path $logFile -Value $tail -Encoding UTF8
}

Write-Log "=== auto-update end ==="
exit $result
