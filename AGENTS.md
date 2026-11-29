# pathman

Org overlay: `dev-centr/agent-rules`.

## Architecture & Separate Release Artifacts

This repository is the single home for DevCentr's Windows `PATH` tooling, while shipping **two isolated release ZIPs and WinGet packages** so AV/SmartScreen review of the Explorer hook DLL never affects the core `pathman` CLI/GUI:

1. **`DevCentr.Pathman`** (`pathman` / `path` CLI + `pathman-gui`) — pure Registry `PATH` viewer/editor/health probe (`pathman status [--json]`). Zero DLL injection.
2. **`DevCentr.ExplorerPathFix`** (`explorer-fix/` subpackage: `explorer-path-fix.exe` + `explorer-path-fix-hook.dll`) — tiny 2-file standalone Windows Explorer `shell32!RegenerateUserEnvironment` un-truncator.
