# pathman

Org overlay: `dev-centr/agent-rules`.

## Architecture & Separate Release Artifacts

This repository is the single home for DevCentr's Windows `PATH` tooling, while shipping **isolated Ibex NSIS installers and portable release ZIPs** so AV/SmartScreen review of the Explorer hook DLL never affects the core CLI or GUI:

1. **`DevCentr.Pathman`** (WinGet `pathman`, `Pathman-<ver>-windows-x64-setup.exe` + `pathman-<ver>-windows-x64.zip`: `pathman` / `path` CLI + `osh-shim.exe` + `pathman-where.exe`) — pure Registry `PATH` viewer/editor/health probe, overflow shim extender, and PowerShell `where` patch. Zero DLL injection.
2. **`DevCentr.PathmanGui`** (WinGet `pathman-gui`, `PathmanGui-<ver>-windows-x64-setup.exe` + `pathman-gui-<ver>-windows-x64.zip`: `pathman-gui.exe` + bundled `pathman`/`path` CLI) — native D + `dui` + `dew` desktop GUI using Win32 ClearType GDI rendering + CLI bundle (zero external DLLs, zero Qt, zero DLL injection).
3. **`DevCentr.ExplorerPathFix`** (`explorer-fix/` subpackage: `explorer-path-fix.exe` + `explorer-path-fix-hook.dll`) — tiny 2-file standalone Windows Explorer `shell32!RegenerateUserEnvironment` un-truncator.

Installers are authored declaratively with **Ibex** (`packaging/ibex/pathman/installer.kdl` and `packaging/ibex/pathman-gui/installer.kdl`) and built with `packaging/build-installers.ps1`.
