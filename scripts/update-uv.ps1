# Keep the uv binary and the CPython patch release up to date without relying
# on GitHub being reachable.
#
# uv binary: `uv self update` can only fetch from github.com. The same binaries
# ship in the `uv` wheel on PyPI, published by Astral and byte-identical (same
# SHA256, same Authenticode signature) to the standalone build, so the wheel is
# used purely as a transport. The executables stay in %USERPROFILE%\.local\bin,
# which keeps uv's own `self update` working for manual use.
#
# Interpreter: `uv python upgrade` supports --mirror, but it installs the new
# patch alongside the old one and only retargets the versionless junction, so
# superseded patches are cleaned up afterwards.
#
# Runs unattended from Task Scheduler; output appended to ~/.uv/logs/auto-update.log
#
# -DryRun            report what would change, make no system changes (still logs)
# -NoUvUpdate        skip the uv binary update
# -NoPythonUpgrade   skip the interpreter patch upgrade
# -RepairVenvHome    rewrite venvs that pin a patch version to the junction
# -VenvScanRoots     additional roots to scan for patch-pinned virtual environments
# -VenvScanDepth     recursive search depth for each venv scan root (default: 4)
#
# -IndexUrl / -PythonMirror are left empty by default, which means "whatever
# pip / uv are configured to use". In mainland China the default PyPI is slow or
# unreachable, so pass a mirror explicitly:
#
#   -IndexUrl     https://<pypi-mirror-host>/simple
#   -PythonMirror https://<python-build-standalone-mirror>
#
# Example Task Scheduler action:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden `
#     -File "%USERPROFILE%\.uv\update-uv.ps1" -IndexUrl <your-mirror>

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
    # Whatever pip itself would use, so a missing -IndexUrl can be reported as
    # "no mirror at all" rather than silently landing on the default PyPI.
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

# Task Scheduler starts with a minimal environment, so rebuild PATH first.
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "User")

function Write-Log([string]$Text) {
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$stamp  $Text" | Add-Content -Path $logFile -Encoding UTF8
}

function Write-LogFile([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    # Native tools on a Chinese Windows write stderr in the ANSI code page, so
    # decode with the system default rather than UTF-8.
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

# Returns the process exit code: 0 = up to date or upgraded, 1 = left untouched.
function Invoke-UvUpdate {
    try {
        return Invoke-UvUpdateCore
    } catch {
        # Any terminating error (a locked file during the snapshot, a failed
        # move, an I/O error) must surface as a failure, never as exit 0.
        Write-Log "FAIL  unexpected error: $($_.Exception.Message)"
        return 1
    }
}

function Invoke-UvUpdateCore {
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
    try {
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        $dlOut = Join-Path $tmp "pip.out"
        $dlErr = Join-Path $tmp "pip.err"

        # `pip download` only fetches, it never installs, so the interpreter's
        # PEP 668 marker is not in the way.
        #
        # Start-Process is used instead of `&` so pip's stderr lands in the log
        # as plain text; piping a native command through PowerShell wraps every
        # stderr line in a NativeCommandError record with source-formatted
        # noise around it.
        #
        # No --index-url at all when $IndexUrl is empty: pip then falls back to
        # its own configuration (pip.ini), which is the sane default when the
        # operator has already configured a mirror system-wide.
        $argLine = '-m pip download uv --no-deps --no-cache-dir'
        if ($IndexUrl) { $argLine += ' --index-url ' + $IndexUrl }
        $argLine += ' -d "' + $tmp + '"'
        $proc = Start-Process -FilePath $python -ArgumentList $argLine `
                              -Wait -NoNewWindow -PassThru `
                              -RedirectStandardOutput $dlOut `
                              -RedirectStandardError $dlErr
        $dlCode = $proc.ExitCode

        # Always keep pip's report in the log: it names the indexes it actually
        # used, which is how a fallback to pip.ini's extra-index becomes visible.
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

        if ((Compare-Version $available $installed) -le 0) {
            Write-Log "OK    already up to date ($installed); newest found $available, nothing to do"
            return 0
        }

        Write-Log "update: $installed -> $available (from $($wheel.Name))"

        $installedSignature = Get-AuthenticodeSignature -FilePath $uvExe
        if ($installedSignature.Status -ne "Valid" -or -not $installedSignature.SignerCertificate) {
            Write-Log "FAIL  installed uv.exe signature is '$($installedSignature.Status)'; cannot establish signer trust"
            return 1
        }
        $expectedSigner = $installedSignature.SignerCertificate.Thumbprint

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

        # The staged binary must report the wheel's version and carry a valid
        # signature from the currently installed uv publisher.
        $stagedVersion = Get-UvVersion (Join-Path $tmp "uv.exe")
        if ($stagedVersion -ne $available) {
            Write-Log "FAIL  staged uv reports '$stagedVersion', wheel claims '$available'; aborting"
            return 1
        }

        foreach ($name in $exeNames) {
            $sig = Get-AuthenticodeSignature (Join-Path $tmp $name)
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

        # Snapshot the current binaries so a partial replacement can be undone;
        # ending up with uv 0.13.13 and uvx 0.13.5 would be worse than staying
        # on the old release.
        $backup = Join-Path $tmp "backup"
        New-Item -ItemType Directory -Force -Path $backup | Out-Null
        foreach ($name in $exeNames) {
            try {
                Copy-Item -LiteralPath (Join-Path $installDir $name) `
                          -Destination (Join-Path $backup $name) -Force -ErrorAction Stop
            } catch {
                Write-Log "FAIL  cannot snapshot $name : $($_.Exception.Message)"
                Write-Log "      nothing was replaced; uv stays at $installed"
                return 1
            }
        }

        $replaced = @()
        foreach ($name in $exeNames) {
            try {
                Move-Item -LiteralPath (Join-Path $tmp $name) `
                          -Destination (Join-Path $installDir $name) `
                          -Force -ErrorAction Stop
                $replaced += $name
            } catch {
                # Windows keeps a running executable locked, so the replace
                # fails while something is using uv. Do not retry - the lock
                # would still be there.
                Write-Log "FAIL  cannot replace $name : $($_.Exception.Message)"
                foreach ($done in $replaced) {
                    try {
                        Copy-Item -LiteralPath (Join-Path $backup $done) `
                                  -Destination (Join-Path $installDir $done) `
                                  -Force -ErrorAction Stop
                        Write-Log "      rolled back $done"
                    } catch {
                        Write-Log "      could not roll back $done : $($_.Exception.Message)"
                    }
                }
                Write-Log "      uv stays at $((Get-UvVersion $uvExe)) until the next run"
                return 1
            }
        }

        $after = Get-UvVersion $uvExe
        if ($after -ne $available) {
            Write-Log "FAIL  after replace uv reports '$after', expected '$available'"
            return 1
        }

        Write-Log "OK    upgraded $installed -> $after"
        return 0
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- py <-> uv bridge health ------------------------------------------------
#
# `py` resolves runtimes through PEP 514, but pymanager only matches version
# strings against the "core" company names (CPython / PythonCore / empty) -
# see CORE_COMPANY_NAMES in pymanager's src/manage/tagutils.py. uv registers
# itself under the `Astral` company, so out of the box `py -3.13` fails and the
# error message nudges you into installing a second, official CPython.
#
# ~\.uv\README.md explains the hand-written bridge that closes that gap. This
# function keeps it honest: the registration must point at the version-less
# junction so a uv patch upgrade needs no edit, while a junction that vanished
# would otherwise leave `py` failing with 0x80070003.

$bridgeCompany = "CPython"
$bridgeTag     = "3.13"
$bridgeKey     = "HKCU:\Software\Python\$bridgeCompany\$bridgeTag"
$bridgeRoot    = Join-Path $env:APPDATA "uv\python"
$managerConfig = Join-Path $env:APPDATA "Python\pymanager.json"

function Get-UvJunction {
    # uv puts a cpython-<major.minor>-<platform> junction next to each versioned
    # directory. Only those survive a patch upgrade, so only those are usable.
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

    # Prove end to end that `py` resolves to this exact junction executable.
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

# --- interpreter patch upgrade ----------------------------------------------
#
# Patch releases carry security fixes, so staying current matters. But an
# upgrade deletes the old versioned directory, and a venv records the
# interpreter it was built against in pyvenv.cfg `home`. Two shapes exist:
#
#   home = ...\cpython-3.13-windows-x86_64-none     <- junction, survives
#   home = ...\cpython-3.13.17-windows-x86_64-none  <- pinnned, breaks
#
# venvs created while the versionless junction exists get the safe shape; ones
# created before it existed (or with an explicit patch version) pin the patch
# number and would break. So: scan first, upgrade only when nothing pins.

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
            # Refusing is the point: an upgrade would delete the interpreter
            # these venvs point at, and they would fail with a missing DLL.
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
        Write-Log "WARN  interpreter upgrade timed out after ${PythonUpgradeTimeoutSec}s and was killed"
        Write-Log "        the old version is still installed and untouched"
        return 0
    }
    $code = $res.ExitCode

    # Opportunistic: a mirror hiccup must not turn a good uv update into a
    # failed task. Report it as WARN and let the next run retry.
    if ($code -ne 0) {
        Write-Log "WARN  interpreter upgrade returned $code; left as-is, will retry next run"
        return 0
    }

    $afterJunction = Get-UvJunction | Where-Object { $_.Name -match "^cpython-$([regex]::Escape($PythonVersion))-" } |
                     Select-Object -First 1
    if (-not $afterJunction) {
        Write-Log "WARN  the cpython-$PythonVersion junction is gone after the upgrade"
        return 0
    }
    $after = Split-Path $afterJunction.Target -Leaf

    $reported = ((& python -c "import sys;print(sys.version.split()[0])" 2>&1) | Out-String).Trim()
    if ($beforeVer -eq $after) {
        Write-Log "OK    interpreter already current ($reported)"
    } else {
        Write-Log "OK    interpreter $beforeVer -> $after (reports $reported)"
    }

    Remove-SupersededPatches -Keep $after
    return 0
}

# uv installs the new patch next to the old one and only retargets the
# junction, so every upgrade leaves the previous patch behind (~60 MB each).
# Removing it needs `uv python uninstall` rather than a plain delete, so uv's
# own bookkeeping stays consistent.
# Start-Process with redirection leaves ExitCode empty in Windows PowerShell
# 5.1 unless -Wait is used, and -Wait cannot enforce a deadline. Driving the
# Process object directly gives both a real exit code and a timeout.
function Invoke-UvCommand {
    param([string[]]$Arguments, [int]$TimeoutSec = 180)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = (Get-Command uv).Source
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
    # Read both streams asynchronously, otherwise a full pipe buffer would
    # block the child forever.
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

$sourceLabel = if ($IndexUrl) { $IndexUrl } else { "pip default (pip.ini)" }
Write-Log "=== auto-update start (source=$sourceLabel) ==="
if ($DryRun) { Write-Log "DRYRUN  no change will be made" }

if (-not (Test-MirrorConfigured)) {
    Write-Log "WARN  no package index configured: -IndexUrl is empty and pip.ini has no index-url"
    Write-Log "        falling back to the default PyPI, which may be slow or unreachable"
    Write-Log "        fix: pass -IndexUrl https://<your-mirror>/simple"
}

if ($NoUvUpdate) {
    Write-Log "SKIP  uv binary update (disabled by -NoUvUpdate)"
    $result = 0
} elseif ($DryRun) {
    Write-Log "DRYRUN  would check the PyPI index and replace uv/uvx/uvw if newer"
    $result = 0
} else {
    $result = Invoke-UvUpdate
}

# Run the interpreter upgrade before the bridge check: uv is what moves the
# junction, so the bridge must be verified against the post-upgrade state.
$pyResult = Update-PythonInterpreter
if ($pyResult -ne 0 -and $result -eq 0) { $result = $pyResult }

# Checked after the update, because a uv upgrade is exactly what can move the
# junction the bridge depends on.
$bridgeResult = Repair-PyBridge
if ($bridgeResult -ne 0 -and $result -eq 0) { $result = $bridgeResult }

# Trim the log so it cannot grow without bound.
if ((Get-Item $logFile).Length -gt 512KB) {
    $tail = Get-Content -Path $logFile -Tail 500
    Set-Content -Path $logFile -Value $tail -Encoding UTF8
}

Write-Log "=== auto-update end ==="
exit $result
