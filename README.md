# Windows Python governance with uv

This repository contains diagnostics and maintenance scripts for a Windows
Python setup managed by uv. Its scripts inspect interpreter resolution,
configure the Python Install Manager (`py`) bridge, and maintain uv's
standalone executables and selected Python patch release.

The scripts are not a general-purpose Python installer. Read the relevant
guide before changing user configuration or registry entries.

## Start with inspection

```powershell
# Read-only inventory; omit the potentially slow full-disk executable scan.
.\scripts\diagnose.ps1 -SkipFullDiskScan

# Run the environment checks for the intended Python tag.
.\scripts\verify.ps1 -ExpectPyTag 3.13 -SkipVenvScan
```

Read [`docs/02-治理教程.md`](docs/02-治理教程.md) before changing an existing
environment. The setup scripts below have distinct side effects:

| Script | Effect |
|---|---|
| `scripts/configure-pymanager.ps1` | Writes the current user's `pymanager.json`; `-Show` is read-only. |
| `scripts/setup-py-bridge.ps1` | Writes a per-user PEP 514 registration under `HKCU`. |
| `scripts/verify.ps1` | Runs checks and creates/removes temporary virtual environments. |
| `scripts/update-uv.ps1` | Updates standalone uv binaries, may upgrade or uninstall uv-managed Python patch releases, and repairs the `py` bridge. |

## Updating uv and Python

`scripts/update-uv.ps1` maintains `uv.exe`, `uvx.exe`, and `uvw.exe` in
`%USERPROFILE%\.local\bin`. It first runs `uv self update`, using USTC's
latest-release mirror for the installer payload. It snapshots the installed
executables first, then checks that all three report the same non-decreasing
version and have valid Authenticode signatures from the existing signer.

If self-update fails after it may have changed files, the script restores and
verifies the snapshot before trying its PyPI-wheel fallback. If self-update is
skipped before changing files, it verifies the current files before fallback.
The fallback downloads the wheel with
`pip download`, verifies the staged files and signer, then replaces all three.
If restoration cannot be verified, the script retains the snapshot and stops
instead of starting another updater. A self-update timeout also retains the
snapshot and skips the fallback because the installer process may still be
active. The wheel fallback does not install uv into `site-packages`.

The script can also upgrade one Python patch line (default `3.13`). Before
doing so, it scans for virtual environments whose `pyvenv.cfg` points directly
to a patch-version directory. If any are found, it skips the interpreter
upgrade unless `-RepairVenvHome` was explicitly supplied. After the Python
upgrade command succeeds, it verifies that the updated junction's `python.exe`
reports the expected patch version before removing older patch releases of the
same minor line through `uv python uninstall`. It then checks the
`CPython\3.13` registry bridge against the versionless uv junction.
If replacement or final verification of the uv binaries fails, the updater
restores the pre-update files; a snapshot is retained under
`%USERPROFILE%\.uv\recovery\` if restoration cannot be verified.

Preview without downloading or changing installed state:

```powershell
.\scripts\update-uv.ps1 -DryRun
```

`-DryRun` still writes the log, reads the configured paths, and runs a
read-only `py` path check. It does not replace uv, upgrade/uninstall Python,
rewrite `pyvenv.cfg`, or write the registry.

Important parameters:

| Parameter | Purpose |
|---|---|
| `-NoUvUpdate` / `-NoPythonUpgrade` | Disable one update phase. |
| `-RepairVenvHome` | Explicitly repoint discovered patch-pinned uv venvs to their versionless junctions. This edits `pyvenv.cfg`. |
| `-VenvScanRoots` | Add roots to the default `%USERPROFILE%` scan. |
| `-VenvScanDepth` | Set recursive scan depth from 1 to 32; default 4. |
| `-IndexUrl` | Override the package index used only by the PyPI-wheel fallback. |
| `-PythonMirror` | Pass the source mirror to `uv python upgrade`. |
| `-PythonVersion` | Select the Python major/minor line for interpreter upgrades; default `3.13`. |
| `-PythonUpgradeTimeoutSec` | Set the interpreter command timeout; default 180 seconds. |

With no `-IndexUrl`, pip uses its own configuration and may fall back to the
default PyPI index. The script emits a warning when its configuration check
finds no index URL. With no `-PythonMirror`, uv uses its default Python
download source. Mirror settings belong in the task arguments or local pip
configuration, not in the script.

The update script does **not** register or change a scheduled task. Task
registration and timing are external to this repository's updater.

## Results and logs

Log: `%USERPROFILE%\.uv\logs\auto-update.log`. If it exceeds 512 KB, the script
retains the most recent 500 lines.

| Marker | Meaning |
|---|---|
| `OK` | uv is already current, uv was upgraded, or the Python patch check completed. Read the full line for the specific result. |
| `SKIP` | A phase was disabled, a pinned venv blocked interpreter upgrade, or the configured Python junction was absent. Some `SKIP` outcomes return exit code 0. |
| `WARN` | Self-update failed but the snapshot was restored and the PyPI fallback will run, or a non-fatal condition occurred. |
| `FAIL` | Both uv update paths failed, recovery could not be verified, Python upgrade or post-upgrade verification failed, a required command was unavailable, or bridge repair/verification failed. |
| `SELF` / `FALLBACK` | USTC-backed self-update and the configured PyPI-wheel fallback. |
| `DRYRUN` | The script described an action without applying it. |
| `BRIDGE` | Bridge repair or end-to-end `py` path verification. |
| `FIX` / `CLEAN` | A venv home was rewritten or an older interpreter was uninstalled. |

Do not use `LastTaskResult = 0` alone as proof that every phase updated
successfully. Inspect `WARN` and `SKIP` lines for cleanup, configuration, and
intentionally skipped interpreter work; a failed or timed-out Python upgrade
is recorded as `FAIL` and returns a nonzero result.

## Update policy

- Automate the uv standalone binaries and security patch releases within the
  selected Python minor line.
- Do not automatically upgrade Python to a new minor line or upgrade project
  dependencies. Review code and lockfile changes separately.
- Do not silently modify venv configuration. `-RepairVenvHome` is an explicit
  opt-in.
- Do not delete interpreter directories directly. The updater delegates old
  patch removal to `uv python uninstall`.

The implementation and operational policy are described in
[`docs/04-更新策略.md`](docs/04-更新策略.md). Its current source-level limits
are documented there, including how the updater verifies rollback and reports
Python upgrade failures.

## Guides

- [`docs/02-治理教程.md`](docs/02-治理教程.md): inspect and configure a Windows
  Python environment.
- [`docs/03-验收报告.md`](docs/03-验收报告.md): historical results for one
  machine; not a live status report.
- [`docs/04-更新策略.md`](docs/04-更新策略.md): updater behavior, safeguards,
  scheduling, and failure handling.
- [`docs/01-让智能体看见你的文档.md`](docs/01-让智能体看见你的文档.md):
  repository guidance for coding agents.

## Compatibility

The PowerShell scripts target Windows PowerShell 5.1. The bridge template
currently expects uv's `x86_64` directory layout and the `CPython\3.13` tag.
Changing `-PythonVersion` does not change that bridge tag; review the
implementation before using another Python minor line.
