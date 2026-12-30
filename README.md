# Windows Python governance with uv

Scripts and guidance for diagnosing and maintaining a Windows Python setup managed by uv. The project helps keep interpreter selection predictable, connect Python Install Manager (`py`) to a uv-managed runtime, and avoid accidental duplicate installations.

This is a Windows environment-maintenance toolkit, not a cross-platform Python installer. Read the relevant guide before running scripts that change the registry or user configuration.

## Start here

```powershell
# Read-only inspection; skips the full-disk executable scan.
.\scripts\diagnose.ps1 -SkipFullDiskScan
```

Then read [`docs/02-治理教程.md`](docs/02-治理教程.md) before changing the environment. When the existing uv runtime and target Python version are understood, the setup scripts can be used explicitly:

```powershell
# Only if the requested runtime is not installed yet.
uv python install 3.13 --default

# Configure the Python Install Manager's default version and install policy.
.\scripts\configure-pymanager.ps1 -MajorMinor 3.13

# Register the uv-managed interpreter for `py -3.13`.
.\scripts\setup-py-bridge.ps1 -MajorMinor 3.13

# Run the checks for the selected tag.
.\scripts\verify.ps1 -ExpectPyTag 3.13
```

`configure-pymanager.ps1 -Show` displays the current configuration without writing it. `setup-py-bridge.ps1` requires the requested uv-managed junction to exist; it does not install Python. It supports `-Force` to replace an otherwise valid registration. Review the proposed version before running either script.

## Updating uv and Python

The repository includes [`scripts/update-uv.ps1`](scripts/update-uv.ps1). It updates the standalone `uv`, `uvx`, and `uvw` executables from the uv wheel, then can upgrade the configured Python patch release. Before replacing binaries, it validates their versions and Authenticode signatures and requires the signer to match the installed `uv.exe`; it also keeps rollback copies during replacement.

Preview the normal update path without installing updates:

```powershell
.\scripts\update-uv.ps1 -DryRun
```

Useful parameters:

| Parameter | Purpose |
|---|---|
| `-DryRun` | Log planned work without updating binaries, Python, registry, or virtual environments; still logs and performs a read-only `py` path check |
| `-NoUvUpdate` / `-NoPythonUpgrade` | Skip one update phase |
| `-RepairVenvHome` | Explicitly repoint virtual environments that pin a Python patch directory to the stable junction |
| `-VenvScanRoots` | Add directories to scan for patch-pinned virtual environments |
| `-VenvScanDepth` | Set the scan depth (1–32; default 4) |
| `-IndexUrl` | Select the package index used to download the uv wheel |
| `-PythonMirror` | Select the source used by `uv python upgrade` |
| `-PythonVersion` | Select the Python major/minor line for patch upgrades (default `3.13`) |
| `-PythonUpgradeTimeoutSec` | Set the interpreter-upgrade timeout (default 180 seconds) |

Without `-IndexUrl`, the script uses pip configuration. If neither an explicit URL nor a configured index is found, it warns and falls back to pip's default index. `-PythonMirror` is optional; without it, uv uses its default Python download source. The script does not register a scheduled task; scheduling and update policy are covered in [`docs/04-更新策略.md`](docs/04-更新策略.md).

## Script reference

| Script | Use |
|---|---|
| [`scripts/diagnose.ps1`](scripts/diagnose.ps1) | Read-only inventory of Python commands, runtimes, registry entries, virtual environments, and related settings. `-SkipFullDiskScan` skips the slow executable scan. |
| [`scripts/configure-pymanager.ps1`](scripts/configure-pymanager.ps1) | Show or update the user-level `pymanager.json` settings. |
| [`scripts/setup-py-bridge.ps1`](scripts/setup-py-bridge.ps1) | Create a per-user PEP 514 registration that points to a uv junction. |
| [`scripts/verify.ps1`](scripts/verify.ps1) | Run environment checks; it may create and remove a temporary virtual environment. |
| [`scripts/update-uv.ps1`](scripts/update-uv.ps1) | Maintain uv executables, Python patch releases, virtual-environment references, and the `py` bridge. |

The setup bridge script currently uses the `x86_64` uv directory layout. Other architectures need an appropriate path template.

## Guides

- [`docs/02-治理教程.md`](docs/02-治理教程.md): diagnose, decide, make changes, and verify.
- [`docs/03-验收报告.md`](docs/03-验收报告.md): recorded validation results for one environment; not a guarantee for other machines.
- [`docs/04-更新策略.md`](docs/04-更新策略.md): what updates are automated, safeguards, and task-scheduling guidance.
- [`docs/01-让智能体看见你的文档.md`](docs/01-让智能体看见你的文档.md): where to place repository guidance for coding agents.

## Compatibility and safety

- Windows PowerShell 5.1. Validation results in `docs/03-验收报告.md` apply to the documented Windows 10 setup; validate other environments separately.
- `diagnose.ps1` is read-only. `verify.ps1` may create and remove a temporary environment.
- `configure-pymanager.ps1` changes the user configuration; `setup-py-bridge.ps1` changes `HKCU`.
- `update-uv.ps1` changes user-installed executables and may install or uninstall uv-managed Python patch releases. Use `-DryRun` first when reviewing behavior.
- These scripts are designed for a uv-managed setup. Do not run cleanup or uninstall operations until diagnostics and the governance guide confirm what owns each Python installation.

