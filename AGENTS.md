# pathman

Org overlay: `dev-centr/agent-rules`.

## Architecture & Separate Release Artifacts

This repository is the single home for DevCentr's Windows `PATH` tooling, while shipping **three isolated release ZIPs** so AV/SmartScreen review of the Explorer hook DLL never affects the core CLI or GUI:

1. **`DevCentr.Pathman`** (WinGet `pathman`: `pathman` / `path` CLI + `osh-shim.exe` + `pathman-where.exe`) — pure Registry `PATH` viewer/editor/health probe, overflow shim extender, and PowerShell `where` patch. Zero DLL injection.
2. **`DevCentr.PathmanGui`** (WinGet `pathman-gui`: `pathman-gui.exe` + bundled `pathman`/`path` CLI) — native D + `dui` + `dew` desktop GUI + CLI bundle (zero external DLLs, zero Qt, zero DLL injection).
3. **`DevCentr.ExplorerPathFix`** (`explorer-fix/` subpackage: `explorer-path-fix.exe` + `explorer-path-fix-hook.dll`) — tiny 2-file standalone Windows Explorer `shell32!RegenerateUserEnvironment` un-truncator.
