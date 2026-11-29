# Explorer PATH Fix

Standalone, zero-Windhawk-dependency Windows utility that fixes Windows Explorer's silent **4,094-character `User` `PATH` drop** inside `shell32!BuildEnvironmentPath` (tracked in [microsoft/winget-cli#6606](https://github.com/microsoft/winget-cli/issues/6606) and documented in [Windows PATH truncation](https://docs.devcentr.org/general-knowledge/reference/windows-path-truncation/)).

## How It Works

1. **`explorer-path-fix-hook.dll`** (`native/explorer_path_fix_hook.c`) — tiny, auditable pure-Win32 DLL loaded into `explorer.exe` via `SetWindowsHookExW(WH_CALLWNDPROC)` on `Shell_TrayWnd` (no kernel driver, no Windhawk dependency, no fragile internal instruction offsets or PDB downloads).
   - Hooks the **exported** `shell32!RegenerateUserEnvironment` via `explorer.exe`'s IAT.
   - Immediately rebuilds `explorer.exe`'s process `Path` from Registry `HKLM` + `HKCU` (expanding `REG_EXPAND_SZ`, deduplicating, up to **32,766 characters**) via `SetEnvironmentVariableW`.
   - Signals `Local\ExplorerPathFix_Active_<pid>` for live health verification and listens on `Local\ExplorerPathFix_Unload_<pid>` for clean live IAT restoration and detach without rebooting.
2. **`explorer-path-fix.exe`** (`source/app.d`, OpenShellOrg `prohelp` CLI):
   - `explorer-path-fix status [--json]` — inspects Registry lengths, dropped User entries, duplicates/missing directories, breaking edge-case warnings, and live Explorer hook status.
   - `explorer-path-fix apply` — loads the hook and repairs running `explorer.exe` immediately.
   - `explorer-path-fix watch` — zero-polling `TaskbarCreated` watcher that re-applies automatically if `explorer.exe` restarts.
   - `explorer-path-fix install [--machine] [--apply]` — idempotent logon Scheduled Task registration (resumable/retryable in DevCentr initial machine setup).
   - `explorer-path-fix uninstall` / `remove-hook` — clean teardown with zero reboot.

## Build & Verify Safely (Disposable Host Test)

```powershell
# 1. Build native hook DLL and disposable test host (MSVC)
.\native\build.ps1

# 2. Verify DLL load + Registry PATH expansion + clean unload without touching live explorer.exe
.\bin\test_host.exe .\bin\explorer-path-fix-hook.dll

# 3. Run D unit tests & build release CLI (LDC2)
dub test --compiler=ldc2
dub build --compiler=ldc2 --build=release

# 4. Inspect live system status and warnings
.\bin\explorer-path-fix.exe status
```

## Distribution & DevCentr Integration

- **WinGet manifests:** `packaging/winget/` (`Desktop-Tooling.ExplorerPathFix`, ready to publish once v0.1.0 GitHub Release is tagged).
- **Scriptbook PlayTime playbook:** `playbooks/install-explorer-path-fix.cmk`.
- **Long-term companion:** Pair with [OpenShellOrg CLI Shims (`SH-n`)](https://docs.opensh.org/open-shell-org/standard-cli-shims/) (`ibex shim`) so new CLIs stay O(1) on `PATH`.

## License

MIT
