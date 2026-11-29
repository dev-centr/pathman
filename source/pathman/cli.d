module pathman.cli;

import std.stdio;
import std.file;
import std.process;
import std.string;
import std.array;
import std.algorithm;
import std.conv : to;
import pathman.registry;

void showHelp(string subcommand = "") {
    if (subcommand == "") {
        writeln("Pathman - Windows PATH Management API");
        writeln("Usage: path [view|status|add|remove|move|--] [args...]");
        writeln("       path -- <cmd> : Check which paths contain <cmd>");
        writeln("       path <cmd>    : (Alias for path -- <cmd> if no subcommand collision)");
        writeln("\nSubcommands:");
        writeln("  view                : List all PATH entries with global priorities");
        writeln("  status [--json]     : Live PATH health, truncation warnings, and Explorer hook status");
        writeln("  add <path>          : Add a new path entry");
        writeln("  remove <path_or_idx>: Remove a path entry by path or index");
        writeln("  move <path_or_idx> <new_idx> : Change priority of a path entry");
        writeln("\nAppends '?' or 'help' to any command for more details.");
    } else {
        // Detailed help for subcommand
        writeln("Help for " ~ subcommand ~ "...");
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
    // Check if duplicate
    if (entries.canFind!(e => e.path.toLower == newPath.toLower)) {
        writefln("Path '%s' is already in the environment.", newPath);
        return;
    }

    PathEntry entry = { path: newPath, isSystem: isSystem };
    if (isSystem) {
        // Prepend to system part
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

    // Try parsing as 1-based index
    try {
        idx = target.to!size_t - 1;
    } catch (Exception) {
        // Find by string match
        auto found = entries.countUntil!(e => e.path.toLower == target.toLower);
        if (found != -1) idx = cast(size_t)found;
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
        auto found = entries.countUntil!(e => e.path.toLower == target.toLower);
        if (found != -1) oldIdx = cast(size_t)found;
    }

    if (oldIdx >= entries.length || targetIdx >= entries.length) {
        writeln("Error: Invalid indices.");
        return;
    }

    auto item = entries[oldIdx];
    entries = entries.remove(oldIdx);
    entries.insertInPlace(targetIdx, item);

    // Re-calculate System/User scope based on position
    size_t sysCount = getGlobalPath().filter!(e => e.isSystem).count;
    // If it's now in the 'system' zone, it becomes a system path
    foreach (i, ref e; entries) {
        // This is a simplistic rule: first N entries are system
        // But we should probably preserve the original count or logic.
        // User wants: "If a System entry is moved below a User entry, demote it."
        // And "If a user sets the priority of a User string to an index that places it in the System domain, elevate to insert as System."
        if (i < sysCount) e.isSystem = true;
        else e.isSystem = false;
    }

    if (setGlobalPath(entries)) {
        writeln("Successfully moved path.");
    } else {
        writeln("Error: Failed to update registry.");
    }
}

import pathman.utils;

void checkCommand(string cmd) {
    if (cmd == "--gui" || cmd == "gui") {
        if (exists("pathman-gui.exe")) {
            writeln("Launching Pathman GUI...");
            spawnProcess(["pathman-gui.exe"]);
            return;
        } else {
            writeln("Error: pathman-gui.exe not found. Ensure you have built the GUI subpackage.");
            return;
        }
    }

    auto matches = findCommand(cmd);
    if (matches.length == 0) {
        writefln("No executable found for '%s' in any PATH directory.", cmd);
        return;
    }

    writeln("Priority | Scope  | Full Path");
    writeln("---------|--------|--------------------------------------------------");
    foreach (match; matches) {
        writef("%8d | %s | %s\n", match.priority, match.isSystem ? "System" : "User  ", match.filePath);
    }

    // Show profile advice if available
    auto profiles = loadProfiles();
    foreach (p; profiles) {
        if (p.name == "windows" && p.runAdvice != "") {
             writefln("\nSuggestion: %s", p.runAdvice);
        }
    }
}
