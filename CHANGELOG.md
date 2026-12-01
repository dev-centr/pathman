# Changelog

All notable changes to this project will be documented in this file.

## [0.2.1] - 2026-12-01

### Fixed
- Fixed PowerShell hashtable splatting in `packaging/install.ps1` when invoking `register-osh-shim.ps1`.

## [0.2.0] - 2026-12-01

### Added
- `pathman extend` (`sync`, `watch`, `add`, `remove`, `list`, `conflicts`, `clear`) to auto-shim binaries from overflowed `PATH` directories (default `--mode=overflow`, threshold 2,047 chars) and extra registered directories into `<shim-dir>\auto` using the immutable `osh-shim.exe` static PE dispatcher (`SH-1`–`SH-17`).
- Precedence-preserving duplicate guards (base shim wins, higher non-overflowed `PATH` guard, first-seen overflow winner with `shadowed-target` manifest metadata, system root and installer junk filtering).
- `pathman shim ensure-path` and `pathman shim pin` to promote `<shim-dir>` and `<shim-dir>\auto` to indices `0` and `1` of `PATH` and explicitly pin duplicate overrides.
- Shim-aware lookup (`path which` / `path where` / `path -- <cmd>` with `--all`, `--resolve`, `--json`) dereferencing `.shim.kdl` manifests and flagging truncated directories, plus opt-in `path shell-hook <pwsh|bash|nushell>`.
- `path where-patch` (`install`, `uninstall`, `status`, `reset-notice`, `test-notice`) patching PowerShell 5.1 & PowerShell 7 (`pwsh`) profiles so `where <cmd>` works natively while preserving `| where { ... }` pipelines, plus optional Machine-scope `pathman-where.exe` wrapper and non-blocking native Windows modal notice dialog.
- Colorized / bolded TTY-aware output (`NO_COLOR` compliant), bare `pathman` welcome & core feature-axes overview, dynamic `path` block detection (auto-falling back to `pathman` in `cmd.exe`, Nushell, or if Windows shadows `path`), and `packaging/install.ps1` installer with unprioritized shim `PATH` repair and post-install welcome terminal launch.
- `pathman --version` / `version` command.

### Fixed
- Registry writer UTF-16 byte sizing, Unicode `WM_SETTINGCHANGE` broadcast, `REG_EXPAND_SZ` preservation, and avoiding `HKLM` writes on User-only `PATH` edits.

## [0.1.0] - 2026-04-05

### Added
- Initial project structure with `dub` support.
- CLI subcommands: `view`, `add`, `remove`, `move`.
- Registry management for User and System PATH scopes.
- `path -- <cmd>` functionality for finding executables with global priority listing.
- SDlang profile integration for shell-specific advice.
- Antora documentation ecosystem and the "Newline-Separated PATH Manifesto".
- Scaffolded Qt 6 GUI using `dqt`.
- C placeholder for environment translation shim.
