module pathman.cli;

import pathman.registry;
import pathman.shims;
import pathman.term;
import pathman.utils;
import pathman.where_patch;
import std.algorithm : canFind, count, countUntil, endsWith, filter, remove, startsWith;
import std.array : array, insertInPlace;
import std.conv : to;
import std.file : exists, thisExePath;
import std.format : format;
import std.json : JSONValue;
import std.path : baseName, dirName;
import std.process : environment, spawnProcess;

import std.string : strip, toLower;

version (Windows)
{
    import core.sys.windows.windows;
    import core.sys.windows.tlhelp32;
    import std.utf : toUTF8;

    private string detectParentProcessName()
    {
        DWORD selfPid = GetCurrentProcessId();
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap == INVALID_HANDLE_VALUE || snap is null) return "";
        scope(exit) CloseHandle(snap);

        DWORD parentPid = 0;
        string[DWORD] pidToName;
        PROCESSENTRY32W pe;
        pe.dwSize = PROCESSENTRY32W.sizeof;
        if (Process32FirstW(snap, &pe))
        {
            do
            {
                size_t len = 0;
                while (len < pe.szExeFile.length && pe.szExeFile[len] != 0) len++;
                string exeName = toUTF8(pe.szExeFile[0 .. len]).toLower();
                pidToName[pe.th32ProcessID] = exeName;
                if (pe.th32ProcessID == selfPid)
                    parentPid = pe.th32ParentProcessID;
            }
            while (Process32NextW(snap, &pe));
        }

        // If launched through osh-shim.exe, step one level higher to the real shell
        if (auto pName = parentPid in pidToName)
        {
            if (*pName == "pathman.exe" || *pName == "path.exe" || *pName == "osh-shim.exe")
            {
                // Re-walk to find grandparent
                pe.dwSize = PROCESSENTRY32W.sizeof;
                if (Process32FirstW(snap, &pe))
                {
                    do
                    {
                        if (pe.th32ProcessID == parentPid)
                        {
                            if (auto gp = pe.th32ParentProcessID in pidToName)
                                return *gp;
                            break;
                        }
                    }
                    while (Process32NextW(snap, &pe));
                }
            }
            return *pName;
        }
        return "";
    }
}

struct PathAliasAvailability
{
    bool pathAvailable;
    string preferredCmd; // "path" when unblocked, "pathman" when blocked
    string blockReason;  // empty when unblocked
}

/// Detect whether the short `path` command is unblocked in the current shell and PATH.
/// Automatically falls back to encouraging `pathman` if `cmd.exe`, Nushell, or a future
/// Windows/System32 `path.exe` shadows or reserves `path`.
PathAliasAvailability detectPathCommandAvailability()
{
    PathAliasAvailability res;
    res.pathAvailable = true;
    res.preferredCmd = "path";

    // 1. Shell built-in collisions (cmd.exe internal PATH command, Nushell `path` stdlib)
    if (environment.get("NU_VERSION", "").length > 0)
    {
        res.pathAvailable = false;
        res.preferredCmd = "pathman";
        res.blockReason = "Nushell reserves `path` as a built-in command namespace";
        return res;
    }

    version (Windows)
    {
        string parentExe = detectParentProcessName();
        if (parentExe == "cmd.exe")
        {
            res.pathAvailable = false;
            res.preferredCmd = "pathman";
            res.blockReason = "cmd.exe reserves `path` as an internal built-in command";
            return res;
        }
        if (parentExe == "nu.exe")
        {
            res.pathAvailable = false;
            res.preferredCmd = "pathman";
            res.blockReason = "Nushell reserves `path` as a built-in command namespace";
            return res;
        }
    }

    // 2. PATH binary shadowing check (e.g. if Microsoft ever ships System32\path.exe or WindowsApps\path.exe)
    auto matches = findCommand("path");
    if (matches.length == 0)
    {
        res.pathAvailable = false;
        res.preferredCmd = "pathman";
        res.blockReason = "`path` shim is not registered on PATH";
        return res;
    }

    auto first = matches[0];
    bool isOurs = false;
    string selfDirKey = normalizePathKey(dirName(thisExePath()));

    if (first.isShim)
    {
        string pkgLow = first.shimPackage.toLower();
        string targetLow = first.shimTarget.toLower();
        if (pkgLow == "devcentr.pathman" || pkgLow == "dev-centr.pathman" ||
            targetLow.endsWith(`\path.exe`) || targetLow.endsWith(`\pathman.exe`))
        {
            isOurs = true;
        }
    }
    else if (normalizePathKey(dirName(first.filePath)) == selfDirKey)
    {
        isOurs = true;
    }

    if (!isOurs)
    {
        res.pathAvailable = false;
        res.preferredCmd = "pathman";
        res.blockReason = format("`path` is shadowed by a higher-priority executable: %s", first.filePath);
        return res;
    }

    return res;
}

/// Rich colorized welcome screen shown when bare `pathman` is invoked (and launched in a fresh terminal after install).
void showWelcomeScreen()
{
    auto avail = detectPathCommandAvailability();
    string c = avail.preferredCmd;
    auto wStatus = getWherePatchStatus();
    string userBase = canonicalShimDir(ShimScope.user);
    string userAuto = canonicalAutoShimDir(ShimScope.user);

    writeln();
    writeln(boldCyan("======================================================================"));
    writeln(boldWhite("  Welcome to Pathman") ~ dim(" - Windows PATH Manager & Overflow Shim Engine"));
    writeln(dim("  Copyright (c) DevCentr. License: MIT. https://devcentr.org"));
    writeln(boldCyan("======================================================================"));
    writeln();

    if (avail.pathAvailable)
    {
        writeln(boldGreen("  Quick tip: ") ~ "Use " ~ boldCyan("path") ~ " as your everyday command in PowerShell, pwsh, and Git Bash!");
        writeln(dim("             (Keep `pathman` handy for cmd.exe, Nushell, and scripts where `path` is a built-in.)"));
    }
    else
    {
        writeln(boldYellow("  Notice: ") ~ "Using " ~ boldCyan("pathman") ~ " as your primary command in this environment.");
        writeln(dim("          Reason: " ~ avail.blockReason ~ "."));
    }
    writeln();

    writeln(boldWhite("  Core features:"));
    writeln("  " ~ boldCyan("1. Inspect & Health") ~ "      " ~ bold(c ~ " status") ~ " / " ~ bold(c ~ " view"));
    writeln(dim("     Live 4,094-char Explorer cliff headroom, truncation audit, and shim priority checks."));
    writeln("  " ~ boldCyan("2. Safe Registry Edits") ~ "   " ~ bold(c ~ " add <dir>") ~ " / " ~ bold(c ~ " remove <id>") ~ " / " ~ bold(c ~ " move <from> <to>"));
    writeln(dim("     Preserves REG_EXPAND_SZ, broadcasts WM_SETTINGCHANGE, never truncates like setx."));
    writeln("  " ~ boldCyan("3. Overflow Auto-Shims") ~ "   " ~ bold(c ~ " extend sync") ~ " / " ~ bold(c ~ " extend watch") ~ " / " ~ bold(c ~ " extend conflicts"));
    writeln(dim("     Rescues truncated PATH bins into <shim-dir>\\auto at top priority with duplicate guards."));
    writeln("  " ~ boldCyan("4. Shim Lookup & `where`") ~ " " ~ bold(c ~ " which <cmd>") ~ " / " ~ bold(c ~ " where-patcher status"));
    writeln(dim("     Dereferences .shim.kdl targets and patches PowerShell/pwsh's broken `where` alias."));
    writeln();

    writeln(boldWhite("  Environment Snapshot:"));
    writeln("    Shim base folder : " ~ cyan(userBase) ~ dim("  (FreeCLI SH-1 canonical user shim dir)"));
    writeln("    Auto-shim folder : " ~ cyan(userAuto) ~ dim("  (overflowed & extended binaries)"));
    string patchBadge = (wStatus.ps51Patched || wStatus.pwsh7Patched)
        ? boldGreen("ACTIVE") ~ dim(format(" (PS 5.1=%s, pwsh 7=%s, machine where.exe=%s)",
            wStatus.ps51Patched ? "yes" : "no",
            wStatus.pwsh7Patched ? "yes" : "no",
            wStatus.machineWhereInstalled ? "yes" : "no"))
        : boldYellow("not installed") ~ dim(" - run `" ~ c ~ " where-patcher patch` to fix PowerShell `where`");
    writeln("    PowerShell where : " ~ patchBadge);
    writeln();
    writeln("  Run " ~ boldCyan(c ~ " --help") ~ " for full command reference, or " ~ boldCyan(c ~ " status") ~ " to check PATH health now.");
    writeln();
}

/// One help row, as fields. The formatter below pads and wraps; nobody counts spaces by hand.
struct HelpRow
{
    string cmd;    /// command words (colored as a command), or the flag names on a flag row
    string args;   /// arguments after the command words (plain)
    string desc;   /// description (one shade dimmer than the arguments)
    int depth;     /// 0 = command or usage row, 1 = flag row under the command above it
    bool usage;    /// usage rows color the whole left cell as a command line
}

/// Widest left cell that may share the description column. A wider left cell puts its
/// description on the next line, starting at the description column.
private enum size_t HELP_COL_MAX = 34;

private size_t helpLeftWidth(in HelpRow r)
{
    import std.range : walkLength;
    string left = r.cmd ~ (r.cmd.length && r.args.length ? " " : "") ~ r.args;
    return r.depth * 3 + left.walkLength;
}

/// Shared column: the widest left cell that fits under HELP_COL_MAX, across every section of the page.
size_t helpColumn(in HelpRow[] rows)
{
    size_t col = 0;
    foreach (r; rows)
    {
        auto w = helpLeftWidth(r);
        if (w <= HELP_COL_MAX && w > col) col = w;
    }
    return col;
}

/// Prints one row at the shared column.
void printHelpRow(in HelpRow r, size_t col)
{
    import std.array : replicate;
    string indent = " ".replicate(2 + r.depth * 3);
    string left;
    if (r.depth > 0)
        left = cyan(r.cmd) ~ (r.args.length ? " " ~ r.args : "");
    else if (r.usage)
        left = boldCyan(r.cmd) ~ (r.args.length ? " " ~ r.args : "");
    else
        left = boldGreen(r.cmd) ~ (r.args.length ? " " ~ r.args : "");
    size_t descStart = 2 + col + 2;
    size_t used = 2 + helpLeftWidth(r);
    if (r.desc.length == 0)
    {
        writeln(indent ~ left);
        return;
    }
    if (used + 2 > descStart)
    {
        writeln(indent ~ left);
        writeln(" ".replicate(descStart) ~ dim(r.desc));
        return;
    }
    writeln(indent ~ left ~ " ".replicate(descStart - used) ~ dim(r.desc));
}

void showHelp(string subcommand = "", bool invokedAsPathman = false)
{
    auto avail = detectPathCommandAvailability();
    string c = avail.preferredCmd;

    if (subcommand == "")
    {
        // TODO: switch to the prohelp library's consuming-CLI version feature once it lands.
        writeln(boldCyan("Pathman") ~ " " ~ dim("v" ~ PATHMAN_VERSION) ~ dim(" - Windows PATH Management, Overflow Auto-Shimming & Shim-Aware Resolution"));
        writeln(dim("Copyright (c) DevCentr. License: MIT. https://devcentr.org"));
        if (!avail.pathAvailable)
        {
            writeln(boldYellow("Note: ") ~ dim("`path` is unavailable here (" ~ avail.blockReason ~ "); using ") ~ boldCyan("pathman") ~ dim("."));
        }
        else if (invokedAsPathman)
        {
            // Only a reader who typed the long name needs the suggestion.
            writeln(dim("Use ") ~ boldCyan("`path`") ~ dim(" instead of ") ~ bold("`pathman`") ~ dim(" for easier typing. Every `path` command also works under `pathman`."));
        }

        HelpRow[] usage = [
            HelpRow(c, "<command> [args...]", "", 0, true),
            HelpRow(c ~ " --", "<cmd>", "Shim-aware command lookup (alias: " ~ c ~ " which <cmd>)", 0, true),
            HelpRow(c, "<cmd>", "Shorthand for `" ~ c ~ " -- <cmd>`", 0, true),
            HelpRow("pathman", "", "Show the welcome overview", 0, true),
        ];
        HelpRow[] core = [
            HelpRow("view", "", "List all Registry PATH entries with global priorities"),
            HelpRow("status", "[--json]", "Live PATH health, truncation warnings, Explorer hook & shim priority"),
            HelpRow("add", "<path> [--system]", "Add a new path entry"),
            HelpRow("remove", "<path_or_idx>", "Remove a path entry by path or 1-based index"),
            HelpRow("move", "<path_or_idx> <new_idx>", "Change priority of a path entry"),
        ];
        HelpRow[] extend = [
            HelpRow("extend sync", "[flags]", "Auto-shim discovered bins into <shim-dir>\\auto & pin shims to top of PATH"),
            HelpRow("--mode=overflow|all", "", "Default `overflow` (overflowed PATH dirs + extended dirs) or `all`", 1),
            HelpRow("--threshold=<chars>", "", "Overflow boundary in expanded chars (default: 2047)", 1),
            HelpRow("--scope=user|machine", "", "Target User (%USERPROFILE%\\.local\\bin) or Machine (%ProgramData%\\osh\\bin)", 1),
            HelpRow("--exe-only | --allow-shadow | --no-filter | --stub=<osh-shim.exe> | --dry-run | --no-path | --json", "", "", 1),
            HelpRow("extend watch", "[--poll=30] [flags]", "Event-driven Registry watcher (SH-13) + dir mtime check"),
            HelpRow("extend add", "<dir>", "Register an extra directory without growing Registry PATH"),
            HelpRow("extend remove", "<dir>", "Remove an extra extended directory"),
            HelpRow("extend list", "", "Show configured extended directories & overflow classification"),
            HelpRow("extend conflicts", "[--json]", "Show duplicate/shadowed binaries skipped or recorded during sync"),
            HelpRow("extend clear", "[--scope=...]", "Remove all pathman-auto shims from <shim-dir>\\auto"),
        ];
        HelpRow[] shims = [
            HelpRow("shim ensure-path", "[--scope=...]", "Detect & promote <shim-dir> and <shim-dir>\\auto to indices 0 & 1"),
            HelpRow("shim pin", "<cmd> <target> [--force]", "Pin an explicit shim in base <shim-dir> to override duplicates"),
            HelpRow("which", "<cmd> [--all] [--resolve] [--json]", "Shim-aware lookup (aliases: `where`, `--`)"),
            HelpRow("where-patcher", "<patch|unpatch|status|reset-notice|test-notice> [--machine]", "Fix PowerShell/pwsh `where` alias & optional cross-shell `where.exe` notice"),
            HelpRow("shell-hook", "<pwsh|bash|nushell>", "Print opt-in TTY-safe shell helper for shim-aware `which`"),
        ];
        // One column for every section, so descriptions line up down the whole page.
        size_t col = helpColumn(usage ~ core ~ extend ~ shims);

        writeln();
        writeln(boldWhite("Usage:"));
        foreach (r; usage) printHelpRow(r, col);
        writeln();
        writeln(boldWhite("Core PATH commands:"));
        foreach (r; core) printHelpRow(r, col);
        writeln();
        writeln(boldWhite("FreeCLI CLI Shim extension (`" ~ c ~ " extend`, SH-1 / SH-17):"));
        foreach (r; extend) printHelpRow(r, col);
        writeln();
        writeln(boldWhite("Shim management, shim-aware lookup & PowerShell `where` fix:"));
        foreach (r; shims) printHelpRow(r, col);
        writeln();
        writeln(dim("Append '--help' or '-h' to any command for details."));
    }
    else
    {
        auto sub = subcommand.toLower();
        if (sub == "extend")
        {
            writeln(boldCyan("Usage: ") ~ bold(c ~ " extend <sync|watch|add|remove|list|conflicts|clear> [args...]"));
            writeln("Extends Windows PATH safely using FreeCLI CLI Shims (<shim-dir>\\auto) at top priority.");
            writeln("Defaults to `--mode=overflow` (only directories past 2,047 chars or dropped from process PATH + extended dirs)");
            writeln("to minimize duplicate entries in legacy `where.exe` / `which.exe`.");
        }
        else if (sub == "which" || sub == "where")
        {
            writeln(boldCyan("Usage: ") ~ bold(c ~ " which <cmd> [--all] [--resolve] [--json]"));
            writeln("Resolves <cmd> across Machine/User Registry PATH and extended dirs, dereferencing .shim.kdl manifests.");
            writeln("  " ~ bold("--all") ~ "     Show every match");
            writeln("  " ~ bold("--resolve") ~ " Print only the dereferenced real target path(s), suitable for scripts");
            writeln("  " ~ bold("--json") ~ "    Structured JSON output");
        }
        else if (sub == "where-patcher" || sub == "where-patch")
        {
            writeln(boldCyan("Usage: ") ~ bold(c ~ " where-patcher <patch|unpatch|status|reset-notice|test-notice> [--machine]"));
            writeln("Patches PowerShell 5.1 and PowerShell 7 (pwsh) profiles so `where <cmd>` resolves executables");
            writeln("while `<items> | where { ... }` pipeline filtering continues to forward to Where-Object.");
            writeln("Pass " ~ bold("--machine") ~ " (elevated) to also install a cross-shell `%ProgramData%\\osh\\bin\\where.exe` wrapper.");
            writeln("`unpatch` removes the profile blocks (and, with --machine, the where.exe wrapper).");
        }
        else
        {
            writeln("Help for " ~ bold(subcommand) ~ ": run `" ~ c ~ " --help` for full usage.");
        }
    }
}

void maybeShowPathAliasTip(bool invokedAsPathman, string subcommand, bool machineOutput)
{
    if (!invokedAsPathman || machineOutput) return;
    if (!stderrIsTty()) return;
    auto avail = detectPathCommandAvailability();
    if (!avail.pathAvailable) return;
    stderr.writeln(dim("Tip: In PowerShell/pwsh/Bash you can run `" ~ avail.preferredCmd ~ " " ~ subcommand ~ "` (run `pathman` alone for the welcome overview).", true));
}

void viewPath()
{
    auto entries = getGlobalPath();
    writeln(boldWhite("Index | Scope  | Path"));
    writeln(dim("------|--------|---------------------------------------------------"));
    foreach (i, entry; entries)
    {
        string scopeCol = entry.isSystem ? cyan("System") : green("User  ");
        writef("%s | %s | %s\n", bold(format("%5d", i + 1)), scopeCol, entry.path);
    }
}

void addPath(string newPath, bool isSystem)
{
    auto entries = getGlobalPath();
    auto key = normalizePathKey(newPath);
    if (entries.canFind!(e => normalizePathKey(e.path) == key))
    {
        writefln("%s Path '%s' is already in the environment.", boldYellow("[info]"), newPath);
        return;
    }

    PathEntry entry = { path: newPath, isSystem: isSystem };
    if (isSystem)
    {
        size_t sysEnd = entries.filter!(e => e.isSystem).count;
        entries.insertInPlace(sysEnd, entry);
    }
    else
    {
        entries ~= entry;
    }

    if (setGlobalPath(entries))
        writeln(boldGreen("Successfully added path."));
    else
        writeln(boldRed("Error:") ~ " Failed to update registry. You may need to run as administrator.");
}

void removePath(string target)
{
    auto entries = getGlobalPath();
    size_t idx = size_t.max;

    try
    {
        idx = target.to!size_t - 1;
    }
    catch (Exception)
    {
        auto key = normalizePathKey(target);
        auto found = entries.countUntil!(e => normalizePathKey(e.path) == key || e.path.toLower == target.toLower);
        if (found != -1) idx = cast(size_t) found;
    }

    if (idx >= entries.length)
    {
        writefln("%s Could not find entry '%s'.", boldRed("Error:"), target);
        return;
    }

    entries = entries.remove(idx);
    if (setGlobalPath(entries))
        writeln(boldGreen("Successfully removed path."));
    else
        writeln(boldRed("Error:") ~ " Failed to update registry.");
}

void movePath(string target, size_t newPos)
{
    auto entries = getGlobalPath();
    size_t oldIdx = size_t.max;
    size_t targetIdx = newPos - 1;

    try
    {
        oldIdx = target.to!size_t - 1;
    }
    catch (Exception)
    {
        auto key = normalizePathKey(target);
        auto found = entries.countUntil!(e => normalizePathKey(e.path) == key || e.path.toLower == target.toLower);
        if (found != -1) oldIdx = cast(size_t) found;
    }

    if (oldIdx >= entries.length || targetIdx >= entries.length)
    {
        writeln(boldRed("Error:") ~ " Invalid indices.");
        return;
    }

    size_t sysCount = entries.filter!(e => e.isSystem).count;
    auto item = entries[oldIdx];
    entries = entries.remove(oldIdx);
    entries.insertInPlace(targetIdx, item);

    foreach (i, ref e; entries)
    {
        e.isSystem = (i < sysCount);
    }

    if (setGlobalPath(entries))
        writeln(boldGreen("Successfully moved path."));
    else
        writeln(boldRed("Error:") ~ " Failed to update registry.");
}

int checkCommand(string cmd, bool showAll = true, bool resolveOnly = false, bool asJson = false)
{
    if (cmd == "--gui" || cmd == "gui")
    {
        import std.path : buildPath;
        string selfDir = dirName(thisExePath());
        string localApp = environment.get("LOCALAPPDATA", "");
        string[] cands = [
            buildPath(selfDir, "pathman-gui.exe"),
            "pathman-gui.exe",
        ];
        if (localApp.length > 0)
            cands ~= buildPath(localApp, "Programs", "DevCentr", "PathmanGui", "pathman-gui.exe");
        auto pathMatches = findCommand("pathman-gui");
        if (pathMatches.length > 0)
            cands ~= pathMatches[0].filePath;

        foreach (c; cands)
        {
            if (exists(c))
            {
                writeln(boldCyan("Launching Pathman GUI..."));
                spawnProcess([c]);
                return 0;
            }
        }
        writeln(boldRed("Error:") ~ " pathman-gui.exe not found. Install the separate Pathman GUI artifact or build with `dub build pathman:gui --compiler=ldc2 --build=release`.");
        return 1;
    }

    auto matches = findCommand(cmd);

    if (asJson)
    {
        JSONValue root = JSONValue.emptyObject;
        root["command"] = cmd;
        root["found"] = (matches.length > 0);
        if (matches.length > 0)
        {
            root["effectivePath"] = matches[0].filePath;
            root["resolvedTarget"] = matches[0].isShim ? matches[0].shimTarget : matches[0].filePath;
            root["isShim"] = matches[0].isShim;
        }
        JSONValue[] arr;
        foreach (m; matches)
        {
            JSONValue o = JSONValue.emptyObject;
            o["priority"] = cast(long) m.priority;
            o["scope"] = m.isExtended ? "Extended" : (m.isSystem ? "System" : "User");
            o["filePath"] = m.filePath;
            o["truncated"] = m.truncated;
            o["isShim"] = m.isShim;
            if (m.isShim)
            {
                o["shimTarget"] = m.shimTarget;
                o["shimOwner"] = m.shimOwner;
                o["shimPackage"] = m.shimPackage;
                if (m.shimSourcePath.length) o["shimSourcePath"] = m.shimSourcePath;
            }
            if (m.shadowedTargets.length > 0)
            {
                JSONValue[] sh;
                foreach (st; m.shadowedTargets) sh ~= JSONValue(st);
                o["shadowedTargets"] = JSONValue(sh);
            }
            arr ~= o;
        }
        root["matches"] = JSONValue(arr);
        writeln(root.toPrettyString());
        return matches.length > 0 ? 0 : 1;
    }

    if (matches.length == 0)
    {
        if (!resolveOnly)
            writefln("%s No executable found for '%s' in any PATH or extended directory.", boldYellow("[not found]"), bold(cmd));
        return 1;
    }

    if (resolveOnly)
    {
        if (showAll)
        {
            bool[string] printed;
            foreach (m; matches)
            {
                string t = m.isShim ? m.shimTarget : m.filePath;
                auto k = t.toLower();
                if (k !in printed)
                {
                    printed[k] = true;
                    writeln(t);
                }
            }
        }
        else
        {
            writeln(matches[0].isShim ? matches[0].shimTarget : matches[0].filePath);
        }
        return 0;
    }

    writeln(boldWhite("Priority | Scope    | State     | Path / Shim Target"));
    writeln(dim("---------|----------|-----------|-------------------------------------------------------"));
    foreach (idx, match; matches)
    {
        if (!showAll && idx > 0) break;
        string scopeStr = match.isExtended ? magenta("Extended") : (match.isSystem ? cyan("System  ") : green("User    "));
        string stateStr = match.truncated ? boldRed("TRUNCATED") : boldGreen("live     ");
        string pathStr = idx == 0 ? boldWhite(match.filePath) : match.filePath;
        writef("%s | %s | %s | %s\n", bold(format("%8d", match.priority)), scopeStr, stateStr, pathStr);
        if (match.isShim)
        {
            string meta = format("[owner=%s%s]",
                match.shimOwner.length ? match.shimOwner : "unknown",
                match.shimPackage.length ? (" pkg=" ~ match.shimPackage) : "");
            writef("         |          | %s | %s %s\n",
                boldCyan("shim ->  "),
                cyan(match.shimTarget),
                dim(meta));
            foreach (st; match.shadowedTargets)
            {
                writef("         |          | %s | %s\n", yellow("shadow   "), dim(st));
            }
        }
    }

    auto profiles = loadProfiles();
    foreach (p; profiles)
    {
        if (p.name == "windows" && p.runAdvice != "")
        {
            writeln();
            writeln(dim("Suggestion: " ~ p.runAdvice));
        }
    }
    return 0;
}

private ExtendSyncOptions parseExtendOptions(string[] args, out bool asJson, out uint pollSeconds, out string[] positional)
{
    ExtendSyncOptions opts;
    asJson = false;
    pollSeconds = 30;
    foreach (a; args)
    {
        if (a.startsWith("--mode=")) opts.mode = parseExtendMode(a["--mode=".length .. $]);
        else if (a.startsWith("--threshold=")) opts.threshold = a["--threshold=".length .. $].to!size_t;
        else if (a.startsWith("--scope=")) opts.scope_ = parseShimScope(a["--scope=".length .. $]);
        else if (a.startsWith("--dir=")) opts.shimDirOverride = a["--dir=".length .. $];
        else if (a.startsWith("--stub=")) opts.stubOverride = a["--stub=".length .. $];
        else if (a.startsWith("--poll=")) pollSeconds = a["--poll=".length .. $].to!uint;
        else if (a == "--no-poll") pollSeconds = 0;
        else if (a == "--dry-run") opts.dryRun = true;
        else if (a == "--no-path") opts.noPath = true;
        else if (a == "--exe-only") opts.exeOnly = true;
        else if (a == "--allow-shadow") opts.allowShadow = true;
        else if (a == "--no-filter") opts.noFilter = true;
        else if (a == "--force" || a == "-force") opts.force = true;
        else if (a == "--json" || a == "-json") asJson = true;
        else positional ~= a;
    }
    return opts;
}

int cmdExtend(string[] args)
{
    if (args.length == 0)
    {
        showHelp("extend");
        return 2;
    }
    string sub = args[0].toLower();
    bool asJson = false;
    uint pollSeconds = 30;
    string[] pos;
    auto opts = parseExtendOptions(args[1 .. $], asJson, pollSeconds, pos);

    if (sub == "sync")
    {
        auto rep = syncAutoShims(opts);
        if (asJson)
        {
            writeln(reportToJson(rep).toPrettyString());
            return rep.pathResult.ok ? 0 : 1;
        }
        writeln(boldCyan(format("Pathman Extend Sync (%s mode, threshold=%d chars)", rep.mode, rep.threshold)));
        writeln("  Base shim dir : " ~ cyan(rep.baseShimDir));
        writeln("  Auto shim dir : " ~ cyan(rep.autoShimDir));
        writeln("  PATH priority : " ~ (rep.pathResult.ok ? boldGreen(rep.pathResult.message) : boldRed(rep.pathResult.message)));
        writeln(format("  Sources       : %s overflowed PATH dirs | %s extended dirs (combined PATH=%d chars)",
            bold(rep.overflowedDirCount.to!string), bold(rep.extendedDirCount.to!string), rep.combinedPathLength));
        writeln(format("  Shims         : %s active (%s created, %s updated, %s unchanged, %s removed, %d foreign skipped)",
            boldWhite(rep.plannedCount.to!string),
            green("+" ~ rep.created.to!string),
            cyan("~" ~ rep.updated.to!string),
            dim("=" ~ rep.unchanged.to!string),
            yellow("-" ~ rep.removed.to!string),
            rep.skippedForeign));
        if (rep.duplicates.length > 0)
        {
            writeln("  Duplicates    : " ~ boldYellow(rep.duplicates.length.to!string ~ " skipped/shadowed") ~ dim(" (run `path extend conflicts` to inspect)"));
        }
        foreach (w; rep.warnings)
        {
            writeln("  " ~ boldYellow("[WARN]") ~ " " ~ w);
        }
        return rep.pathResult.ok ? 0 : 1;
    }

    if (sub == "watch")
    {
        watchExtendLoop(opts, pollSeconds);
        return 0;
    }

    if (sub == "add")
    {
        if (pos.length == 0)
        {
            stderr.writeln("Usage: path extend add <dir>");
            return 2;
        }
        writeln(boldGreen(addExtendedDir(pos[0])));
        writeln(dim("Run `path extend sync` to materialize shims in <shim-dir>\\auto."));
        return 0;
    }

    if (sub == "remove")
    {
        if (pos.length == 0)
        {
            stderr.writeln("Usage: path extend remove <dir>");
            return 2;
        }
        writeln(boldYellow(removeExtendedDir(pos[0])));
        writeln(dim("Run `path extend sync` to prune removed shims from <shim-dir>\\auto."));
        return 0;
    }

    if (sub == "list")
    {
        auto extDirs = loadExtendedDirs();
        size_t combinedLen = 0;
        auto classified = classifyPathEntries(
            getGlobalPath(),
            environment.get("PATH", ""),
            extDirs,
            opts.threshold,
            canonicalShimDir(opts.scope_, opts.shimDirOverride),
            canonicalAutoShimDir(opts.scope_, opts.shimDirOverride),
            combinedLen
        );
        writeln(boldWhite("Configured Extended Directories (not added to Registry PATH):"));
        if (extDirs.length == 0)
            writeln(dim("  (none - add one with `path extend add <dir>`)"));
        else
            foreach (d; extDirs) writeln("  - " ~ cyan(d));

        writeln();
        writeln(boldWhite(format("Overflowed Registry PATH Directories (threshold=%d chars, combined=%d chars):", opts.threshold, combinedLen)));
        size_t overCount = 0;
        foreach (d; classified)
        {
            if (d.isOverflowed && !d.isExtended && !d.isShimDir && !d.isSystemRoot)
            {
                overCount++;
                string scopeTag = d.isSystem ? cyan("System") : green("User");
                string dropTag = d.missingFromProcess ? boldRed(", DROPPED") : "";
                writefln("  [%s] offset %4d..%4d (%s%s) %s",
                    bold(format("%3d", d.priority)), d.startOffset, d.endOffset,
                    scopeTag, dropTag, d.expandedPath);
            }
        }
        if (overCount == 0)
            writeln(dim("  (none currently past threshold)"));
        return 0;
    }

    if (sub == "conflicts")
    {
        opts.dryRun = true;
        opts.noPath = true;
        auto rep = syncAutoShims(opts);
        if (asJson)
        {
            writeln(reportToJson(rep)["duplicates"].toPrettyString());
            return 0;
        }
        if (rep.duplicates.length == 0)
        {
            writeln(boldGreen("No duplicate or shadowed binaries detected."));
            return 0;
        }
        writeln(boldYellow(format("Duplicate / Shadowed Binaries (%d):", rep.duplicates.length)));
        writeln(boldWhite("Command              | Reason             | Winner -> Skipped"));
        writeln(dim("---------------------|--------------------|---------------------------------------------"));
        foreach (d; rep.duplicates)
        {
            writefln("%s | %s | %s", bold(format("%-20s", d.command)), yellow(format("%-18s", d.reason)), green(d.winnerPath));
            writefln("%-20s | %-18s |   %s", "", "", dim("skipped: " ~ d.skippedPath));
        }
        writeln();
        writeln(dim("Tip: Run `path shim pin <cmd> <preferred-exe>` to explicitly override a duplicate in base <shim-dir>."));
        return 0;
    }

    if (sub == "clear")
    {
        auto removed = clearAutoShims(opts.scope_, opts.shimDirOverride, opts.dryRun);
        writefln("%s %d pathman-auto shim(s) in %s.",
            opts.dryRun ? boldYellow("[dry-run] Would remove") : boldGreen("Removed"),
            removed,
            cyan(canonicalAutoShimDir(opts.scope_, opts.shimDirOverride)));
        return 0;
    }

    stderr.writeln(boldRed("Unknown extend subcommand: ", true), sub);
    showHelp("extend");
    return 2;
}

int cmdShim(string[] args)
{
    if (args.length == 0)
    {
        stderr.writeln("Usage: path shim <ensure-path|pin> [args...]");
        return 2;
    }
    string sub = args[0].toLower();
    ShimScope scope_ = ShimScope.user;
    string dirOverride = "";
    string stubOverride = "";
    bool force = false;
    bool dryRun = false;
    string[] pos;
    foreach (a; args[1 .. $])
    {
        if (a.startsWith("--scope=")) scope_ = parseShimScope(a["--scope=".length .. $]);
        else if (a.startsWith("--dir=")) dirOverride = a["--dir=".length .. $];
        else if (a.startsWith("--stub=")) stubOverride = a["--stub=".length .. $];
        else if (a == "--force" || a == "-force") force = true;
        else if (a == "--dry-run") dryRun = true;
        else pos ~= a;
    }

    if (sub == "ensure-path")
    {
        auto baseDir = canonicalShimDir(scope_, dirOverride);
        auto autoDir = canonicalAutoShimDir(scope_, dirOverride);
        auto res = ensureShimDirsAtTop(baseDir, autoDir, scope_ == ShimScope.machine, dryRun);
        writeln(res.ok ? boldGreen(res.message) : boldRed(res.message));
        return res.ok ? 0 : 1;
    }
    if (sub == "pin")
    {
        if (pos.length < 2)
        {
            stderr.writeln("Usage: path shim pin <command> <target-exe> [--scope=user|machine] [--force]");
            return 2;
        }
        writeln(boldGreen(pinManualShim(pos[0], pos[1], scope_, dirOverride, stubOverride, force)));
        return 0;
    }

    stderr.writeln(boldRed("Unknown shim subcommand: ", true), sub);
    return 2;
}

int cmdWherePatch(string[] args)
{
    if (args.length == 0)
    {
        showHelp("where-patcher");
        return 2;
    }
    string sub = args[0].toLower();
    // install/uninstall were the 0.3.x names; they keep working with a notice until a later release.
    if (sub == "install" || sub == "uninstall")
    {
        string repl = sub == "install" ? "patch" : "unpatch";
        stderr.writeln(boldYellow("warning: ", true) ~ "'where-patcher " ~ sub ~ "' is now 'where-patcher " ~ repl ~ "'; the old name will be removed in a later release");
        sub = repl;
    }
    bool includeMachine = args.canFind("--machine") || args.canFind("--system");

    if (sub == "status")
    {
        auto st = getWherePatchStatus();
        writeln(boldCyan("Pathman PowerShell / `where.exe` Patch Status"));
        writeln("  Windows PowerShell 5.1 : " ~ (st.ps51Patched ? boldGreen("PATCHED") : boldYellow("not patched")) ~ dim(" (" ~ st.ps51ProfilePath ~ ")"));
        writeln("  PowerShell 7 (pwsh)    : " ~ (st.pwsh7Patched ? boldGreen("PATCHED") : boldYellow("not patched")) ~ dim(" (" ~ st.pwsh7ProfilePath ~ ")"));
        writeln("  Cross-shell where.exe  : " ~ (st.machineWhereInstalled ? boldGreen("INSTALLED") : dim("not installed (optional --machine)")) ~ dim(" (" ~ st.machineWherePath ~ ")"));
        writeln("  One-time modal notice  : " ~ (st.noticeDismissed ? dim("dismissed (`where-patcher reset-notice` to re-enable)") : boldCyan("active (will show on `where.exe <token>`)")));
        return 0;
    }
    if (sub == "patch")
    {
        auto r = installWherePatch(includeMachine);
        foreach (p; r.updatedProfiles)
            writeln(boldGreen("[OK]") ~ " Patched PowerShell profile: " ~ cyan(p));
        if (includeMachine)
            writeln((r.machineInstalled ? boldGreen("[OK] ") : boldYellow("[WARN] ")) ~ r.machineMessage);
        writeln(dim("Open a new PowerShell / pwsh terminal to use `where <command>` natively (pipeline `| where { ... }` still works!)."));
        return (!includeMachine || r.machineInstalled) ? 0 : 1;
    }
    if (sub == "unpatch")
    {
        auto notes = uninstallWherePatch(includeMachine);
        if (notes.length == 0)
            writeln(dim("No Pathman where-patcher entries found."));
        else
            foreach (n; notes) writeln(boldYellow("[removed] ") ~ n);
        return 0;
    }
    if (sub == "reset-notice")
    {
        resetWhereNoticeDismissed();
        writeln(boldGreen("Reset where.exe notice flag - modal dialog will show again on the next `where.exe <token>` call."));
        return 0;
    }
    if (sub == "test-notice")
    {
        return showWhereNoticeDialog(true);
    }

    stderr.writeln(boldRed("Unknown where-patcher subcommand: ", true), sub);
    showHelp("where-patcher");
    return 2;
}
