# Explorer PATH Fix

Standalone, zero-Windhawk-dependency Windows utility that fixes Windows Explorer's silent **4,094-character `User` `PATH` drop** inside `shell32!BuildEnvironmentPath` (tracked in [microsoft/winget-cli#6606](https://github.com/microsoft/winget-cli/issues/6606) and documented in [Windows PATH truncation](https://docs.devcentr.org/general-knowledge/reference/windows-path-truncation/)).

## How It Works

1. **`explorer-path-fix-hook.dll`** (`native/explorer_path_fix_hook.c`) — tiny, auditable pure-Win32 DLL loaded into `explorer.exe` via `SetWindowsHookExW(WH_CALLWNDPROC)` on `Shell_TrayWnd` (no kernel driver, no Windhawk dependency, no fragile internal instruction offsets or PDB downloads).
   - Hooks the **exported** `shell32!RegenerateUserEnvironment` via `explorer.exe`'s IAT.
   - Immediately rebuilds `explorer.exe`'s process `Path` from Registry `HKLM` + `HKCU` (expanding `REG_EXPAND_SZ`, deduplicating, up to **32,766 characters**) via `SetEnvironmentVariableW`.
   - Signals `Local\ExplorerPathFix_Active_<pid>` for live health verification and listens on `Local\ExplorerPathFix_Unload_<pid>` for clean live IAT restoration and detach without rebooting.
2. **`explorer-path-fix.exe`** (`source/app.d`, FreeCLI `prohelp` CLI):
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

## Alternative Shells: rustyfiles and Arke

`status`, `apply` and `remove-hook` look for the `Shell_TrayWnd` owned by
`explorer.exe`. An alternative shell can own a `Shell_TrayWnd` of its own: rustyfiles runs its
dock "beside" Explorer, hides Explorer's taskbar, and creates a `Shell_TrayWnd` that
`FindWindowW` returns first. Earlier versions used `FindWindowW`, so with such a shell running they
reported the rustyfiles dock PID, found no hook there, and `apply` would have targeted rustyfiles
instead of Explorer. `status --json` now also reports `firstTrayPid`, `firstTrayProcess` and
`alternativeShellTray`.

Explorer keeps running under the rustyfiles shell, so the Explorer hook still matters for
programs Explorer starts. Programs started from the rustyfiles dock or from Arke inherit the
environment of the rustyfiles or Arke process instead. Neither program supports in-process
plugins (Arke documents that it will not run them; rustyfiles has no plugin API), so the
equivalent integration loads the same hook DLL into those processes from outside:

- `explorer-path-fix shells [--json]` lists running rustyfiles and Arke processes, whether the
  PATH fix is loaded in each, and whether the process PATH matches the Registry PATH (read-only).
- `explorer-path-fix apply-shell [--target rustyfiles|arke] [--pid <pid>]` loads the hook DLL into
  those processes through a thread hook on one of their windows and rebuilds their PATH from the
  Registry. It refuses PIDs that are not rustyfiles or Arke.
- `explorer-path-fix refresh-shell` asks a loaded PATH fix to rebuild PATH again. These shells never
  call `RegenerateUserEnvironment`, so the DLL's IAT hook never fires in them; the DLL now also waits
  on `Local\ExplorerPathFix_Refresh_<pid>`.
- `explorer-path-fix watch --shells` is what the logon task runs: it keeps Explorer covered (TaskbarCreated watcher) and also runs the `watch-shells` loop below on a background thread. `install` registers it as a per-user XML task (a plain `schtasks /SC ONLOGON` is refused without elevation) launched through `conhost.exe --headless` so no console window appears.
- `explorer-path-fix watch-shells` keeps the PATH fix loaded as shell processes start and refreshes
  it when the Registry PATH changes.
- `explorer-path-fix remove-shell` unloads it again.

Caveat for Arke: when Windows broadcasts an environment change, Arke rebuilds its own environment
from `CreateEnvironmentBlock`, which can overwrite a repair until the next refresh.

## Distribution & DevCentr Integration

- **WinGet manifests:** `packaging/winget/` (`Desktop-Tooling.ExplorerPathFix`, ready to publish once v0.1.0 GitHub Release is tagged).
- **Scriptbook PlayTime playbook:** `playbooks/install-explorer-path-fix.cmk`.
- **Long-term companion:** Pair with [FreeCLI CLI Shims (`SH-n`)](https://docs.freecli.org/freecli/standard-cli-shims/)/ (`ibex shim`) so new CLIs stay O(1) on `PATH`.

## License

MIT
