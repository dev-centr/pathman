# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Changed
- Pathman GUI uses `app-essentials` `0.3.2`, so launch asks the suite App Updater and Check for updates talks to that service when it is running.

- The Pathman GUI left panel now uses DUI `NavRow` items, matching the other DevCentr apps. Hovering those rows already showed the hand cursor.
- Accent and destructive buttons use the quieter tinted DUI action style, so dark mode no longer inverts them to a high-contrast block.
- `pathman-gui` now depends on DUI commit `c749a947e72ecc3369a2a5e29bdaf875ce8b66ad` (`0.8.20`), which keeps chroma tint off shared app borders.
- `pathman-gui` now depends on DUI commit `f27861ceea44836e4c2754a7b7c6c1a09f53482c`.
- Starting `pathman` or `explorer-path-fix` from a file manager shows a notice window with the command output. The notice names the window `Pathman - Windows PATH & Shim Manager` and does not open it.
- Starting a `pathman-gui` command such as `--version` or `--help` from a file manager shows that same notice. Opening the Pathman window itself still opens the window.
- The notice stays open after the command exits, with the captured output still readable.
- `pathman-gui` now depends on `dew ~>0.1.31` and DUI commit `f27861ceea44836e4c2754a7b7c6c1a09f53482c`.

### Fixed
- `pathman-gui` starts through DUI's shared Win32 host setup and paints icon paths with `dew.raster`, so helper shields use the same stroke width, font, and smoothing policy as DUI Demo.
- `pathman-gui` now measures and paints labels with the same installed UI font. DUI asked GDI for Google Sans while layout measured Segoe UI, so a missing Google Sans face made GDI substitute a wider font and clip the last glyph (`PATH` rendered as `PATI`).
- Fixed the `pathman-gui` left sidebar staying stuck on the last page: each row's click handler captured the shared `foreach` loop variable, so every row selected the last item. Each row now gets its handler from `makeNavClickHandler(idx)`, the same fix DevCentr uses (`makeSidebarClickHandler`). `--headless-test` now clicks through the sidebar and checks each click lands on the clicked page.
- `explorer-path-fix` `status`, `apply` and `remove-hook` now target the `Shell_TrayWnd` owned by `explorer.exe` instead of the first `Shell_TrayWnd`. With the rustyfiles shell running, the first one belongs to the rustyfiles dock, so status checked the wrong process and apply would have hooked rustyfiles instead of Explorer. `status --json` adds `firstTrayPid`, `firstTrayProcess` and `alternativeShellTray`.
- The per-user logon task is now registered from XML (`LogonTrigger` naming the current user, `conhost.exe --headless` so no console window appears) because `schtasks /Create /SC ONLOGON` fails with "Access is denied" without elevation. The Explorer PATH Fix installer no longer relies on ibex `scheduled-tasks`; its post-install step runs `install --apply` and `apply-shell`, and pre-uninstall runs `uninstall` (which also stops the watcher and unloads the shells).
- The logon task runs `watch --shells`, so the Explorer watcher and the rustyfiles/Arke watcher are both covered at logon.
- `shells` treats a PATH as matching the Registry when it differs only by duplicate entries, since the hook removes duplicates.

### Added
- Sidebar rows show icons, and core action buttons (Add, Move Top/Up/Down, Remove, Sync Now, Clear Auto Shims, Add Extended Dir, Pin, Lookup, Install Helper, Manage in DevCentr) pair an icon with their label. Icons are Lucide SVGs (ISC license) vendored in `assets/icons/lucide/` with the license text.
- New **Explorer PATH Fix Helper** card on Home: **Install Helper** installs/enables the helper from standalone Pathman (`explorer-path-fix install --apply`, or WinGet `DevCentr.ExplorerPathFix` first if the CLI is missing), and **Manage in DevCentr** opens the deep link `devcentr://helpers/explorer-path-fix` (falls back to launching `Vibrato.exe` with that URI when the scheme is not registered).
- PATH-fix integration for the rustyfiles shell and Arke: `shells` (read-only report), `apply-shell`, `refresh-shell`, `remove-shell` and `watch-shells`. The hook DLL now also listens on `Local\ExplorerPathFix_Refresh_<pid>` so a loaded PATH fix can rebuild PATH on request in shells that never call `RegenerateUserEnvironment`.
- `--screenshot-page=<home|path|shims|conflicts|lookup|updates>` and `--screenshot-meter-value=<0..1>` flags for visual checks.

### Changed
- The Home PATH headroom card now meters System PATH and User PATH separately against the 2,047-character per-list limit, and keeps a third joined meter against Explorer's 4,094-character cliff. A single combined bar hid that one list can be over 2,047 while the other is not.
- The top-bar Refresh icon button now shows the label **Recheck PATH variable**.
- The Home headroom meter now uses DUI `v0.8.1`'s composable design-system `MeterStyle` (`ThemeTokens.meter` with `segmentSeverityHue = true`) via `ThemeController.setMeterStyle`, replacing the temporary local `pathman_gui.severity_meter` workaround.
- The Home headroom meter colors each segment by severity hue based on position (green on the left through yellow and orange to red on the right) instead of painting every filled segment red at critical. The partial fill of the boundary segment is kept.
- Help rows go through one column formatter (`HelpRow`, `printHelpRow` in `source/pathman/cli.d`) instead of hand-padded strings, with faint descriptions and cyan flags.
- Dropped trailing bare `help` and `?` help triggers (keeping leading `help` and `--help` / `-h`), removed `?` from the help footer, and updated the `pathman`-only tip to note every `path` command works under `pathman`.
- `where-patch` is renamed `where-patcher`, and its `install` / `uninstall` subcommands are renamed `patch` / `unpatch` (legacy names still work with a stderr warning).


## [0.6.0] - 2026-12-21

### Added
- Switched `pathman-gui` to **rimless window chrome** (`WindowChromeMode.rimless` with DWM rounded corners, drop shadow, resize borders, maximized work-area clamp, drag caption, and themed min/max/restore/close controls).
- Adopted the new thicker segmented `MeterBar` from `dui v0.1.22` (`MeterStyle.segmentedRounded` with `MeterTone.autoThreshold`, plus `segmentedSquared` / `continuous` / `continuousSquared` preview support) with pronounced empty-track contrast in both dark and light themes.
- Added a fixed bottom-left sidebar footer displaying the installed app version (`v0.6.0`) and a right-aligned **Update available** icon button (`lucideCircleArrowUp()`) with hover tooltip whenever `app-essentials` detects a newer release.
- Wired a lightweight startup background update check when auto-check is enabled, posting a thread-safe UI refresh (`WM_APP_REFRESH`) on completion.
- Added `--screenshot-light`, `--screenshot-meter=<rounded|squared|continuous|continuous-squared>`, `--screenshot-update=<ver>`, and `--screenshot-tooltip=update` flags for visual verification.

### Changed
- Decluttered the `44px` top bar to replace traditional OS chrome cleanly: logo + `"Pathman"` on the left, Refresh + ThemeToggle + window controls on the right. Moved the literal PATH headroom ratio (`X / 4,094 chars`) into the PATH Headroom section and removed the cryptic `"Shims: Top Priority"` badge from the top bar.
- Redesigned the **Home** page into a scrollable, beginner-friendly, page-like introduction to Windows `PATH`, the 4,094-char limit, overflow shims, and the PowerShell `where` fix, weaving technical shim-priority details and controls into the **Overflow Shims** page where they belong.
- Updated `dui` dependency to `v0.1.22`.

## [0.5.1] - 2026-12-21

### Fixed
- Fixed top-bar vertical alignment in `pathman-gui` (via `dew v0.1.23`): all 3 status/version badges now sit dead-center at `y = 22px` alongside the logo, title, and right-side icon buttons instead of riding 5px too high.
- Replaced the hand-drawn refresh icon with genuine MIT Lucide `lucideRefreshCw()` from `dui v0.1.21` and upgraded `GdiBackend` path rendering to track subpath breaks (`PathMoveTo`) and tessellate `PathQuadTo`/`PathCubicTo` curves smoothly.
- Added `WM_MOUSELEAVE` hover/tooltip clearing (`TrackMouseEvent`) and `WM_SETCURSOR` cursor feedback (`IDC_HAND` / `IDC_IBEAM`) in `gui/source/win32_host.d`.

### Added
- Wired floating hover tooltips (via `dui v0.1.21` `TooltipController`) onto the top-bar Refresh button (`"Refresh live Registry PATH"`), ThemeToggleButton (`"Switch to light theme"` / `"Switch to dark theme"`), and top-bar status badges.
- Added `--screenshot-tooltip=<refresh|theme>` support and top-bar centering + tooltip assertions in `--headless-test`.

## [0.5.0] - 2026-12-20

### Added
- Created the **Pathman** product logo family (`assets/icons/pathman-glyph.svg`, `assets/icons/pathman-mark.svg`, `assets/icons/pathman-glyph-mono.svg`, `assets/icons/pathman-256.png`, and multi-size `assets/icons/pathman.ico` with 16–256px layers).
- Added `packaging/set-exe-icon.ps1` (electron/rcedit) to embed `pathman.ico` into `pathman-gui.exe` PE resources, and wired it into `packaging/build-installers.ps1`, `packaging/ibex/pathman-gui/installer.kdl`, and `.github/workflows/release.yml`.
- Wired `pathman.ico` into the Win32 window class (`wc.hIcon`/`wc.hIconSm`/`WM_SETICON`) and `iconPathmanMark` into the `pathman-gui` top bar and `README.adoc` header.
- Added resolution-aware UI zoom bounds (`MonitorFromWindow` + `GetMonitorInfoW` → `dew.App.setDisplayResolution`) on window creation, `WM_DPICHANGED`, and `WM_DISPLAYCHANGE`, plus `Ctrl++` / `Ctrl+-` / `Ctrl+0` zoom shortcuts.

### Changed
- Adopted the unified `dui` v0.1.20 design system in `pathman-gui`: standardized `44px` `WindowTitleBar` (`StandardTopBarHeight`), icon-only `ThemeToggleButton` (Lucide sun/moon, replacing the `"Light Theme"` / `"Dark Theme"` text button), and icon-only refresh button.
- Wired `dew.backend.win32_text.drawWin32SmoothTextW` (`gdiplus.dll` fallback) for text at `px >= 28` in `pathman-gui`'s `GdiBackend` so high-zoom text stays crisp and anti-aliased.
- Pinned `dui` (`v0.1.20`) and `dew` (`v0.1.22`) in `dub.sdl` and `dub.selections.json`.

## [0.4.0] - 2026-12-20

### Fixed
- Replaced `dew`'s headless `SoftwareBackend` (which renders `DrawOp.TextRun` as flat horizontal bars) with a native Win32 ClearType DIB/GDI `GdiBackend` and `GetTextExtentExPointW` text measurement in `pathman-gui`, restoring crisp readable text across all 6 views with Per-Monitor V2 DPI scaling, Unicode clipboard/text input, `/SUBSYSTEM:WINDOWS`, and `AttachConsole` support for CLI/CI flags.
- Updated `pathman-gui --headless-test` to verify multi-scanline GDI glyph pixels in the toolbar so text rendering regressions fail CI immediately. Added `--screenshot=<path.bmp>` and `--version`.
- Fixed the `emit-update-feed.ps1` invocation in `.github/workflows/release.yml` to pass `-App`, `-Version`, `-Repo`, `-Tag`, and scan an isolated `pathman-gui` feed directory, then generate `SHA256SUMS.txt` over all 5 release artifacts.
- Removed broken relative local-path pins from `dub.selections.json` and bumped `dui` (`v0.1.18`), `dew` (`0.1.19`), `tgc` (`0.2.1`), and `app-essentials` (`ea35981`).

### Changed
- Replaced bespoke `packaging/install.ps1` and `packaging/install-gui.ps1` scripts with declarative **Ibex** NSIS installer projects (`packaging/ibex/pathman/installer.kdl` and `packaging/ibex/pathman-gui/installer.kdl`) built by `packaging/build-installers.ps1`, emitting `Pathman-<ver>-windows-x64-setup.exe` and `PathmanGui-<ver>-windows-x64-setup.exe` with SH-n shims, `update-config.kdl`, Start Menu shortcuts, Apps & Features uninstall entries, always-on logs, and `post-install` / `pre-uninstall` hooks for `extend sync` and `where-patch`.
- Updated `packaging/winget/stamp-winget.ps1` and `.github/workflows/release.yml` (`publish-winget`) for schema `1.28.0` `nullsoft` manifests covering both `DevCentr.Pathman` (`pathman`) and `DevCentr.PathmanGui` (`pathman-gui`).
- Console text follows FreeCLI CLI Output CO-21..CO-24: a Windows console gets UTF-16 through WriteConsoleW and a file or pipe gets raw UTF-8 bytes (no BOM, LF), so non-ASCII text such as Unicode paths no longer shows as mojibake on a legacy code page (437/850). The console code page is never changed. `packaging/verify-console-encoding.ps1` checks it in fresh Windows PowerShell 5.1 and pwsh consoles on code page 437.
- `PATHMAN_VERSION` is no longer hand-written in `source/pathman/utils.d`; it comes from `VERSION`.

### Added
- `path` / `pathman` help now prints the CLI version on its title line (`Pathman v0.4.0 - ...`). The version is read from the root `VERSION` file at build time.
- Release workflow fails when the `vX.Y.Z` tag does not equal `VERSION`.
- Standardized **Updates & Diagnostics** Settings page in `pathman-gui` backed by `app-essentials` and `dui.updates_diagnostics` (SHA-256 verified GitHub Release updates, rotating logs, redacted debug info clipboard copy/dump export, external log openers) plus `latest.json` (`devcentr.update-feed/v1`) generation in `.github/workflows/release.yml`.

## [0.3.8] - 2026-12-01

### Changed
- The title's second line ends with https://devcentr.org.

## [0.3.7] - 2026-12-01

### Changed
- The title's second line is only "Copyright (c) DevCentr. License: MIT".

## [0.3.6] - 2026-12-01

### Changed
- The title byline says "Copyright (c) DevCentr" instead of a year.

## [0.3.5] - 2026-12-01

### Changed
- The title's second line is the byline, copyright, and license together: "By DevCentr. Copyright (c) 2026. License: MIT".

## [0.3.4] - 2026-12-01

### Changed
- The title's second line says "By DevCentr".

## [0.3.3] - 2026-12-01

### Changed
- The welcome heading says "Core features" instead of "Core Feature Axes".

## [0.3.2] - 2026-12-01

### Fixed
- Help and welcome text uses ASCII hyphens so Windows consoles on the OEM code page no longer show the em dash as mojibake.
- The title's second line names DevCentr.

## [0.3.1] - 2026-12-01

### Changed
- Bundled the full Pathman CLI (`pathman.exe`, `path.exe`, `pathman-where.exe`, `profiles.sdl`) inside the `pathman-gui-<ver>-windows-x64.zip` release artifact and `packaging/install-gui.ps1`.
- Added WinGet manifests for `DevCentr.PathmanGui` (moniker `pathman-gui`, exposing `pathman-gui`, `pathman`, `path`) alongside `DevCentr.Pathman` (moniker `pathman`, exposing `pathman`, `path`).

## [0.3.0] - 2026-12-01

### Added
- Standalone **Pathman GUI** edition (`pathman:gui` -> `pathman-gui.exe`) built in pure D with `dui` (`~>0.1.6`) and `dew` (`~>0.1.9`) on a zero-dependency native Win32 host (replacing the old Qt 6 placeholder), shipped as a separate release artifact (`pathman-gui-<ver>-windows-x64.zip`) with `packaging/install-gui.ps1`.
- Five full interactive views in Pathman GUI: **Overview** (4,094-char headroom bar, shim priority fix, overflow sync, PowerShell `where` patch controls), **PATH Entries** (filter, search, add, remove, reorder), **Overflow Shims** (mode toggle, extended directories, active shims), **Conflicts** (1-click pin to base shim), and **Command Lookup** (shim-aware `which`), plus Light/Dark theme toggle synced with Win11 dark titlebar.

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
