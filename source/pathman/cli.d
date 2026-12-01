module pathman.cli;

import pathman.registry;
import pathman.shims;
import pathman.utils;
import std.algorithm : canFind, count, countUntil, filter, remove, startsWith;
import std.array : array, insertInPlace;
import std.conv : to;
import std.file : exists, readText;
import std.json : JSONValue;
import std.process : environment, spawnProcess;
import std.stdio : stderr, writef, writefln, writeln;
import std.string : strip, toLower;

void showHelp(string subcommand = "") {
    if (subcommand == "") {
        writeln("Pathman - Windows PATH Management, Overflow Auto-Shimming & Shim-Aware Resolution");
        writeln("Usage: pathman <command> [args...]");
        writeln("       path -- <cmd>               : Shim-aware command lookup (alias: pathman which <cmd>)");
        writeln("       path <cmd>                  : Shorthand for `path -- <cmd>`");
        writeln("\nCore PATH commands:");
        writeln("  view                             : List all Registry PATH entries with global priorities");
        writeln("  status [--json]                  : Live PATH health, truncation warnings, Explorer hook & shim priority");
        writeln("  add <path> [--system]            : Add a new path entry");
        writeln("  remove <path_or_idx>             : Remove a path entry by path or 1-based index");
        writeln("  move <path_or_idx> <new_idx>     : Change priority of a path entry");
        writeln("\nOpenShellOrg CLI Shim extension (`pathman extend`, SH-1 / SH-17):");
        writeln("  extend sync [flags]              : Auto-shim discovered binaries into <shim-dir>\\auto & pin shims to top of PATH");
        writeln("     --mode=overflow|all           : Default `overflow` (only overflowed PATH dirs + extended dirs) or `all`");
        writeln("     --threshold=<chars>           : Overflow boundary in expanded chars (default: 2047)");
        writeln("     --scope=user|machine          : Target User (%USERPROFILE%\\.local\\bin) or Machine (%ProgramData%\\osh\\bin)");
        writeln("     --exe-only                    : Only import .exe/.com (skip .cmd/.bat script wrappers)");
        writeln("     --allow-shadow                : Allow auto-shims even if an earlier non-overflowed dir has the same command");
        writeln("     --no-filter                   : Include installer/uninstaller binaries normally skipped");
        writeln("     --stub=<osh-shim.exe>         : Explicit path to immutable osh-shim.exe dispatcher");
        writeln("     --dry-run | --no-path | --json");
        writeln("  extend watch [--poll=30] [flags] : Event-driven Registry watcher (SH-13) + dir mtime check");
        writeln("  extend add <dir>                 : Register an extra directory for auto-shimming without growing Registry PATH");
        writeln("  extend remove <dir>              : Remove an extra extended directory");
        writeln("  extend list                      : Show configured extended directories & current overflow classification");
        writeln("  extend conflicts [--json]        : Show duplicate/shadowed binaries skipped or recorded during sync");
        writeln("  extend clear [--scope=...]       : Remove all pathman-auto shims from <shim-dir>\\auto");
        writeln("\nShim management & shim-aware lookup:");
        writeln("  shim ensure-path [--scope=...]   : Promote <shim-dir> and <shim-dir>\\auto to indices 0 & 1 of PATH");
        writeln("  shim pin <cmd> <target> [--force]: Pin an explicit shim in base <shim-dir> to override duplicates");
        writeln("  which <cmd> [--all] [--resolve] [--json] : Shim-aware lookup (alias: `where`, `--`)");
        writeln("  shell-hook <pwsh|bash|nushell>   : Print opt-in TTY-safe shell helper for shim-aware `which`");
        writeln("\nAppend '?' or '--help' to any command for details.");
    } else {
        auto sub = subcommand.toLower();
        if (sub == "extend") {
            writeln("Usage: pathman extend <sync|watch|add|remove|list|conflicts|clear> [args...]");
            writeln("Extends Windows PATH safely using OpenShellOrg CLI Shims (<shim-dir>\\auto) at top priority.");
            writeln("Defaults to `--mode=overflow` (only directories past 2,047 chars or dropped from process PATH + extended dirs)");
            writeln("to minimize duplicate entries in legacy `where.exe` / `which.exe`.");
        } else if (sub == "which" || sub == "where") {
            writeln("Usage: pathman which <cmd> [--all] [--resolve] [--json]");
            writeln("Resolves <cmd> across Machine/User Registry PATH and extended dirs, dereferencing .shim.kdl manifests.");
            writeln("  --all     : Show every match (default shows all matches in table, or first match with --resolve)");
            writeln("  --resolve : Print only the dereferenced real target path(s), suitable for scripts");
            writeln("  --json    : Structured JSON output");
        } else {
            writeln("Help for " ~ subcommand ~ ": run `pathman --help` for full usage.");
        }
    }
}

void viewPath() {
    auto entries = getGlobalPath();
    writeln("Index | Scope  | Path");
    writeln("------|--------|---------------------------------------------------");
    foreach (i, entry; entries) {
        writef("%5d | %s | %s\n", i + 1, entry.isSystem ? "System" : "User  ", entry.path);
    }
}

void addPath(string newPath, bool isSystem) {
    auto entries = getGlobalPath();
    auto key = normalizePathKey(newPath);
    if (entries.canFind!(e => normalizePathKey(e.path) == key)) {
        writefln("Path '%s' is already in the environment.", newPath);
        return;
    }

    PathEntry entry = { path: newPath, isSystem: isSystem };
    if (isSystem) {
        size_t sysEnd = entries.filter!(e => e.isSystem).count;
        entries.insertInPlace(sysEnd, entry);
    } else {
        entries ~= entry;
    }

    if (setGlobalPath(entries)) {
        writeln("Successfully added path.");
    } else {
        writeln("Error: Failed to update registry. You may need to run as administrator.");
    }
}

void removePath(string target) {
    auto entries = getGlobalPath();
    size_t idx = size_t.max;

    try {
        idx = target.to!size_t - 1;
    } catch (Exception) {
        auto key = normalizePathKey(target);
        auto found = entries.countUntil!(e => normalizePathKey(e.path) == key || e.path.toLower == target.toLower);
        if (found != -1) idx = cast(size_t) found;
    }

    if (idx >= entries.length) {
        writefln("Error: Could not find entry '%s'.", target);
        return;
    }

    entries = entries.remove(idx);
    if (setGlobalPath(entries)) {
        writeln("Successfully removed path.");
    } else {
        writeln("Error: Failed to update registry.");
    }
}

void movePath(string target, size_t newPos) {
    auto entries = getGlobalPath();
    size_t oldIdx = size_t.max;
    size_t targetIdx = newPos - 1;

    try {
        oldIdx = target.to!size_t - 1;
    } catch (Exception) {
        auto key = normalizePathKey(target);
        auto found = entries.countUntil!(e => normalizePathKey(e.path) == key || e.path.toLower == target.toLower);
        if (found != -1) oldIdx = cast(size_t) found;
    }

    if (oldIdx >= entries.length || targetIdx >= entries.length) {
        writeln("Error: Invalid indices.");
        return;
    }

    size_t sysCount = entries.filter!(e => e.isSystem).count;
    auto item = entries[oldIdx];
    entries = entries.remove(oldIdx);
    entries.insertInPlace(targetIdx, item);

    foreach (i, ref e; entries) {
        e.isSystem = (i < sysCount);
    }

    if (setGlobalPath(entries)) {
        writeln("Successfully moved path.");
    } else {
        writeln("Error: Failed to update registry.");
    }
}

int checkCommand(string cmd, bool showAll = true, bool resolveOnly = false, bool asJson = false) {
    if (cmd == "--gui" || cmd == "gui") {
        if (exists("pathman-gui.exe")) {
            writeln("Launching Pathman GUI...");
            spawnProcess(["pathman-gui.exe"]);
            return 0;
        } else {
            writeln("Error: pathman-gui.exe not found. Ensure you have built the GUI subpackage.");
            return 1;
        }
    }

    auto matches = findCommand(cmd);

    if (asJson) {
        JSONValue root = JSONValue.emptyObject;
        root["command"] = cmd;
        root["found"] = (matches.length > 0);
        if (matches.length > 0) {
            root["effectivePath"] = matches[0].filePath;
            root["resolvedTarget"] = matches[0].isShim ? matches[0].shimTarget : matches[0].filePath;
            root["isShim"] = matches[0].isShim;
        }
        JSONValue[] arr;
        foreach (m; matches) {
            JSONValue o = JSONValue.emptyObject;
            o["priority"] = cast(long) m.priority;
            o["scope"] = m.isExtended ? "Extended" : (m.isSystem ? "System" : "User");
            o["filePath"] = m.filePath;
            o["truncated"] = m.truncated;
            o["isShim"] = m.isShim;
            if (m.isShim) {
                o["shimTarget"] = m.shimTarget;
                o["shimOwner"] = m.shimOwner;
                o["shimPackage"] = m.shimPackage;
                if (m.shimSourcePath.length) o["shimSourcePath"] = m.shimSourcePath;
            }
            if (m.shadowedTargets.length > 0) {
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

    if (matches.length == 0) {
        if (!resolveOnly)
            writefln("No executable found for '%s' in any PATH or extended directory.", cmd);
        return 1;
    }

    if (resolveOnly) {
        if (showAll) {
            bool[string] printed;
            foreach (m; matches) {
                string t = m.isShim ? m.shimTarget : m.filePath;
                auto k = t.toLower();
                if (k !in printed) {
                    printed[k] = true;
                    writeln(t);
                }
            }
        } else {
            writeln(matches[0].isShim ? matches[0].shimTarget : matches[0].filePath);
        }
        return 0;
    }

    writeln("Priority | Scope    | State     | Path / Shim Target");
    writeln("---------|----------|-----------|-------------------------------------------------------");
    foreach (idx, match; matches) {
        if (!showAll && idx > 0) break;
        string scopeStr = match.isExtended ? "Extended" : (match.isSystem ? "System  " : "User    ");
        string stateStr = match.truncated ? "TRUNCATED" : "live     ";
        writef("%8d | %s | %s | %s\n", match.priority, scopeStr, stateStr, match.filePath);
        if (match.isShim) {
            writef("         |          | shim ->   | %s [owner=%s%s]\n",
                match.shimTarget,
                match.shimOwner.length ? match.shimOwner : "unknown",
                match.shimPackage.length ? (" pkg=" ~ match.shimPackage) : "");
            foreach (st; match.shadowedTargets) {
                writef("         |          | shadow    | %s\n", st);
            }
        }
    }

    auto profiles = loadProfiles();
    foreach (p; profiles) {
        if (p.name == "windows" && p.runAdvice != "") {
            writefln("\nSuggestion: %s", p.runAdvice);
        }
    }
    return 0;
}

private ExtendSyncOptions parseExtendOptions(string[] args, out bool asJson, out uint pollSeconds, out string[] positional) {
    ExtendSyncOptions opts;
    asJson = false;
    pollSeconds = 30;
    foreach (a; args) {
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

int cmdExtend(string[] args) {
    if (args.length == 0) {
        showHelp("extend");
        return 2;
    }
    string sub = args[0].toLower();
    bool asJson = false;
    uint pollSeconds = 30;
    string[] pos;
    auto opts = parseExtendOptions(args[1 .. $], asJson, pollSeconds, pos);

    if (sub == "sync") {
        auto rep = syncAutoShims(opts);
        if (asJson) {
            writeln(reportToJson(rep).toPrettyString());
            return rep.pathResult.ok ? 0 : 1;
        }
        writefln("Pathman Extend Sync (%s mode, threshold=%d chars)", rep.mode, rep.threshold);
        writefln("  Base shim dir : %s", rep.baseShimDir);
        writefln("  Auto shim dir : %s", rep.autoShimDir);
        writefln("  PATH priority : %s", rep.pathResult.message);
        writefln("  Sources       : %d overflowed PATH dirs | %d extended dirs (combined PATH=%d chars)",
            rep.overflowedDirCount, rep.extendedDirCount, rep.combinedPathLength);
        writefln("  Shims         : %d active (+%d created, ~%d updated, =%d unchanged, -%d removed, %d foreign skipped)",
            rep.plannedCount, rep.created, rep.updated, rep.unchanged, rep.removed, rep.skippedForeign);
        if (rep.duplicates.length > 0) {
            writefln("  Duplicates    : %d skipped/shadowed (run `pathman extend conflicts` to inspect)", rep.duplicates.length);
        }
        foreach (w; rep.warnings) {
            writefln("  [WARN] %s", w);
        }
        return rep.pathResult.ok ? 0 : 1;
    }

    if (sub == "watch") {
        watchExtendLoop(opts, pollSeconds);
        return 0;
    }

    if (sub == "add") {
        if (pos.length == 0) {
            stderr.writeln("Usage: pathman extend add <dir>");
            return 2;
        }
        writeln(addExtendedDir(pos[0]));
        writeln("Run `pathman extend sync` to materialize shims in <shim-dir>\\auto.");
        return 0;
    }

    if (sub == "remove") {
        if (pos.length == 0) {
            stderr.writeln("Usage: pathman extend remove <dir>");
            return 2;
        }
        writeln(removeExtendedDir(pos[0]));
        writeln("Run `pathman extend sync` to prune removed shims from <shim-dir>\\auto.");
        return 0;
    }

    if (sub == "list") {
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
        writeln("Configured Extended Directories (not added to Registry PATH):");
        if (extDirs.length == 0) {
            writeln("  (none — add one with `pathman extend add <dir>`)");
        } else {
            foreach (d; extDirs)
                writefln("  - %s", d);
        }
        writefln("\nOverflowed Registry PATH Directories (threshold=%d chars, combined=%d chars):", opts.threshold, combinedLen);
        size_t overCount = 0;
        foreach (d; classified) {
            if (d.isOverflowed && !d.isExtended && !d.isShimDir && !d.isSystemRoot) {
                overCount++;
                writefln("  [%3d] offset %4d..%4d (%s%s) %s",
                    d.priority, d.startOffset, d.endOffset,
                    d.isSystem ? "System" : "User",
                    d.missingFromProcess ? ", DROPPED" : "",
                    d.expandedPath);
            }
        }
        if (overCount == 0)
            writeln("  (none currently past threshold)");
        return 0;
    }

    if (sub == "conflicts") {
        // Compute live dry-run plan so conflict list is always fresh and non-mutating
        opts.dryRun = true;
        opts.noPath = true;
        auto rep = syncAutoShims(opts);
        if (asJson) {
            writeln(reportToJson(rep)["duplicates"].toPrettyString());
            return 0;
        }
        if (rep.duplicates.length == 0) {
            writeln("No duplicate or shadowed binaries detected.");
            return 0;
        }
        writefln("Duplicate / Shadowed Binaries (%d):", rep.duplicates.length);
        writeln("Command              | Reason             | Winner -> Skipped");
        writeln("---------------------|--------------------|---------------------------------------------");
        foreach (d; rep.duplicates) {
            writefln("%-20s | %-18s | %s", d.command, d.reason, d.winnerPath);
            writefln("%-20s | %-18s |   skipped: %s", "", "", d.skippedPath);
        }
        writeln("\nTip: Run `pathman shim pin <cmd> <preferred-exe>` to explicitly override a duplicate in base <shim-dir>.");
        return 0;
    }

    if (sub == "clear") {
        auto removed = clearAutoShims(opts.scope_, opts.shimDirOverride, opts.dryRun);
        writefln("%s %d pathman-auto shim(s) in %s.",
            opts.dryRun ? "[dry-run] Would remove" : "Removed",
            removed,
            canonicalAutoShimDir(opts.scope_, opts.shimDirOverride));
        return 0;
    }

    stderr.writeln("Unknown extend subcommand: ", sub);
    showHelp("extend");
    return 2;
}

int cmdShim(string[] args) {
    if (args.length == 0) {
        stderr.writeln("Usage: pathman shim <ensure-path|pin> [args...]");
        return 2;
    }
    string sub = args[0].toLower();
    ShimScope scope_ = ShimScope.user;
    string dirOverride = "";
    string stubOverride = "";
    bool force = false;
    bool dryRun = false;
    string[] pos;
    foreach (a; args[1 .. $]) {
        if (a.startsWith("--scope=")) scope_ = parseShimScope(a["--scope=".length .. $]);
        else if (a.startsWith("--dir=")) dirOverride = a["--dir=".length .. $];
        else if (a.startsWith("--stub=")) stubOverride = a["--stub=".length .. $];
        else if (a == "--force" || a == "-force") force = true;
        else if (a == "--dry-run") dryRun = true;
        else pos ~= a;
    }

    if (sub == "ensure-path") {
        auto baseDir = canonicalShimDir(scope_, dirOverride);
        auto autoDir = canonicalAutoShimDir(scope_, dirOverride);
        auto res = ensureShimDirsAtTop(baseDir, autoDir, scope_ == ShimScope.machine, dryRun);
        writeln(res.message);
        return res.ok ? 0 : 1;
    }
    if (sub == "pin") {
        if (pos.length < 2) {
            stderr.writeln("Usage: pathman shim pin <command> <target-exe> [--scope=user|machine] [--force]");
            return 2;
        }
        writeln(pinManualShim(pos[0], pos[1], scope_, dirOverride, stubOverride, force));
        return 0;
    }

    stderr.writeln("Unknown shim subcommand: ", sub);
    return 2;
}
