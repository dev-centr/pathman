module pathman.health;

import pathman.registry;
import pathman.shims;
import pathman.term;
import pathman.where_patch;
import std.array : split;
import std.file : exists;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : Config, environment, execute;
import std.stdio : writeln, writefln;
import std.string : strip;

/// Surface live Windows PATH health, breaking edge-case warnings, and Explorer hook status.
/// Reuses `explorer-path-fix status --json` when installed (same contract powering DevCentr's Helpers page),
/// or falls back cleanly to direct Registry HKLM + HKCU inspection.
void showPathStatus(bool asJson)
{
    version (Windows)
    {
        // 1. Prefer live `explorer-path-fix status --json` if available
        try
        {
            auto r = execute(["explorer-path-fix", "status", "--json"], null, Config.suppressConsole);
            if (r.status == 0 && r.output.strip.length > 0)
            {
                if (asJson)
                {
                    writeln(r.output.strip);
                    return;
                }
                auto j = parseJSON(r.output);
                writefln("Pathman Live PATH Health (via explorer-path-fix)");
                writefln("  Registry PATH : Machine %d + User %d = %d chars (cliff: 4,094)",
                    j["machineLength"].integer, j["userLength"].integer, j["combinedRegistryLength"].integer);
                writefln("  Explorer Hook : %s | Logon Task: %s | Dropped User entries: %d",
                    j["hookActive"].type == JSONType.true_ ? "ACTIVE (32K protected)" : "inactive",
                    j["logonTaskInstalled"].type == JSONType.true_ ? "installed" : "not installed",
                    j["droppedUserEntries"].integer);
                if ("warnings" in j && j["warnings"].type == JSONType.array && j["warnings"].array.length > 0)
                {
                    writeln("\nWarnings & Edge Cases:");
                    foreach (w; j["warnings"].array)
                    {
                        writefln("  [%s] %s (%s)", w["severity"].str, w["title"].str, w["code"].str);
                        writefln("      Action: %s", w["action"].str);
                    }
                }
                else
                {
                    writeln("\nNo PATH truncation edge cases detected.");
                }
                return;
            }
        }
        catch (Exception)
        {
        }

        // 2. Direct Registry fallback (pure read-only, zero hook dependency)
        string mRaw = readRegPath(true);
        string uRaw = readRegPath(false);
        string pRaw = environment.get("PATH", "");
        size_t combined = (mRaw.length > 0 && uRaw.length > 0) ? mRaw.length + 1 + uRaw.length : mRaw.length + uRaw.length;

        bool[string] procSet;
        foreach (seg; pRaw.split(";"))
        {
            string n = normSeg(seg);
            if (n.length) procSet[n] = true;
        }
        size_t dropped = 0;
        size_t dupes = 0;
        size_t missing = 0;
        bool[string] seen;
        foreach (seg; mRaw.split(";"))
        {
            string s = seg.strip();
            if (!s.length) continue;
            string n = normSeg(s);
            if (n in seen) dupes++;
            else { seen[n] = true; if (!exists(s)) missing++; }
        }
        foreach (seg; uRaw.split(";"))
        {
            string s = seg.strip();
            if (!s.length) continue;
            string n = normSeg(s);
            if (n in seen) dupes++;
            else { seen[n] = true; if (!exists(s)) missing++; }
            if (n !in procSet) dropped++;
        }

        JSONValue[] warns;
        void addWarn(string code, string sev, string title, string action)
        {
            JSONValue o = JSONValue.emptyObject;
            o["code"] = code;
            o["severity"] = sev;
            o["title"] = title;
            o["action"] = action;
            warns ~= o;
        }
        if (combined > 4094 || dropped > 0)
            addWarn("OVER_4094_UNPROTECTED", "critical",
                format("Windows Explorer PATH truncation active (%d chars; %d User entries dropped)", combined, dropped),
                "Install DevCentr.ExplorerPathFix (separate release asset) or trim Registry PATH below 4,094 chars.");
        else if (combined >= 3500)
            addWarn("APPROACHING_4094", "warning",
                format("Combined Registry PATH (%d / 4,094 chars) is approaching Explorer's silent drop cliff (%d chars remaining)", combined, 4094 - combined),
                "Install DevCentr.ExplorerPathFix proactively or migrate CLIs to OpenShellOrg CLI Shims (~/.local/bin).");
        if (combined > 2047 || uRaw.length > 2047)
            addWarn("LEGACY_2047_UI_RISK", "info",
                format("PATH exceeds legacy 2,047-char Windows UI/setx limit (User=%d, Combined=%d)", uRaw.length, combined),
                "Never use `setx` (1,024-char truncation) or legacy System Properties dialogs; use `pathman`.");
        if (dupes > 0 || missing > 0)
            addWarn("DUPLICATES_OR_DEAD_DIRS", "warning",
                format("Registry PATH has %d duplicate(s) and %d missing directory(s)", dupes, missing),
                "Remove dead/duplicate entries with `pathman remove`.");

        // 3. Check OpenShellOrg CLI Shims top-of-PATH priority (SH-1, SH-17)
        string userBaseShim = canonicalShimDir(ShimScope.user);
        string userAutoShim = canonicalAutoShimDir(ShimScope.user);
        ptrdiff_t baseIdx = indexOfDirInScopePath(userBaseShim, false);
        ptrdiff_t autoIdx = indexOfDirInScopePath(userAutoShim, false);
        size_t autoShimCount = countAutoShims(ShimScope.user);
        size_t overflowedDirs = 0;
        {
            size_t dummyLen = 0;
            auto classified = classifyPathEntries(
                getGlobalPath(), pRaw, loadExtendedDirs(),
                DEFAULT_OVERFLOW_THRESHOLD, userBaseShim, userAutoShim, dummyLen
            );
            foreach (d; classified)
                if (d.isOverflowed && !d.isExtended && !d.isSystemRoot && !d.isShimDir)
                    overflowedDirs++;
        }
        bool shimTopOk = (baseIdx == 0 && autoIdx == 1);
        if (!shimTopOk)
        {
            addWarn("SHIM_NOT_TOP_OF_PATH", "warning",
                format("OpenShellOrg shim folders are not at top of User PATH (base index=%d, auto index=%d)", baseIdx, autoIdx),
                "Run `pathman shim ensure-path` or `pathman extend sync` to place %USERPROFILE%\\.local\\bin and \\auto at indices 0 and 1.");
        }
        if (overflowedDirs > 0 && autoShimCount == 0)
        {
            addWarn("OVERFLOWED_DIRS_UNSHIMMED", "info",
                format("%d PATH director(y/ies) exceed the 2,047-char truncation boundary with 0 auto-shims", overflowedDirs),
                "Run `pathman extend sync` to auto-shim overflowed binaries into %USERPROFILE%\\.local\\bin\\auto.");
        }

        if (asJson)
        {
            JSONValue root = JSONValue.emptyObject;
            root["machineLength"] = cast(long) mRaw.length;
            root["userLength"] = cast(long) uRaw.length;
            root["combinedRegistryLength"] = cast(long) combined;
            root["processLength"] = cast(long) pRaw.length;
            root["droppedUserEntries"] = cast(long) dropped;
            root["duplicateCount"] = cast(long) dupes;
            root["missingDirCount"] = cast(long) missing;
            root["hookActive"] = false;
            root["shimBaseIndex"] = cast(long) baseIdx;
            root["shimAutoIndex"] = cast(long) autoIdx;
            root["shimTopPriorityOk"] = shimTopOk;
            root["overflowedDirCount"] = cast(long) overflowedDirs;
            root["autoShimCount"] = cast(long) autoShimCount;
            root["warnings"] = JSONValue(warns);
            writeln(root.toPrettyString());
            return;
        }

        auto wp = getWherePatchStatus();
        writeln(boldCyan("Pathman Live PATH Health"));
        writefln("  Registry PATH : Machine %s + User %s = %s chars (cliff: 4,094)",
            bold(format("%d", mRaw.length)), bold(format("%d", uRaw.length)),
            combined >= 3500 ? boldYellow(format("%d", combined)) : boldGreen(format("%d", combined)));
        writeln("  Explorer Hook : " ~ dim("not installed (install separate DevCentr.ExplorerPathFix asset to protect >4,094)"));
        writefln("  Health Counts : %s dropped User entries | %d duplicates | %d missing dirs",
            dropped > 0 ? boldRed(format("%d", dropped)) : boldGreen("0"), dupes, missing);
        writefln("  CLI Shims     : %s (base idx=%d, auto idx=%d) | %d overflowed dirs | %s auto-shims",
            shimTopOk ? boldGreen("TOP PRIORITY OK") : boldYellow("NOT AT TOP"),
            baseIdx, autoIdx, overflowedDirs, boldCyan(format("%d", autoShimCount)));
        writeln("  PS `where`    : " ~ ((wp.ps51Patched || wp.pwsh7Patched)
            ? boldGreen("PATCHED") ~ dim(format(" (PS 5.1=%s, pwsh 7=%s, machine where.exe=%s)",
                wp.ps51Patched ? "yes" : "no", wp.pwsh7Patched ? "yes" : "no", wp.machineWhereInstalled ? "yes" : "no"))
            : boldYellow("unpatched") ~ dim(" (run `path where-patch install`)")));
        if (warns.length > 0)
        {
            writeln();
            writeln(boldWhite("Warnings & Edge Cases:"));
            foreach (w; warns)
            {
                string sev = w["severity"].str;
                string badge = sev == "critical" ? boldRed("[critical]")
                    : sev == "warning" ? boldYellow("[warning]")
                    : cyan("[info]");
                writefln("  %s %s %s", badge, w["title"].str, dim("(" ~ w["code"].str ~ ")"));
                writeln("      " ~ dim("Action: ") ~ w["action"].str);
            }
        }
        else
        {
            writeln();
            writeln(boldGreen("No PATH truncation edge cases detected."));
        }
    }
    else
    {
        writeln("Pathman Windows PATH health check is Windows-only.");
    }
}

version (Windows)
{
    import core.sys.windows.windows : ExpandEnvironmentStringsW;
    import std.windows.registry : Registry, Key, Value, REGSAM, REG_VALUE_TYPE;
    import std.utf : toUTF16z, toUTF8;

    private string readRegPath(bool machine)
    {
        try
        {
            Key k = machine
                ? Registry.localMachine.getKey(`SYSTEM\CurrentControlSet\Control\Session Manager\Environment`, REGSAM.KEY_READ)
                : Registry.currentUser.getKey(`Environment`, REGSAM.KEY_READ);
            Value v = k.getValue("Path");
            string raw = v.value_SZ();
            if (raw.length == 0) return "";
            if (v.type == REG_VALUE_TYPE.REG_EXPAND_SZ)
            {
                auto wRaw = toUTF16z(raw);
                auto needed = ExpandEnvironmentStringsW(wRaw, null, 0);
                if (needed > 0 && needed <= 32_767)
                {
                    auto buf = new wchar[needed + 1];
                    auto written = ExpandEnvironmentStringsW(wRaw, buf.ptr, needed);
                    if (written > 0)
                    {
                        size_t len = written - 1;
                        while (len > 0 && buf[len - 1] == 0) len--;
                        return toUTF8(buf[0 .. len]);
                    }
                }
            }
            return raw;
        }
        catch (Exception)
        {
            return "";
        }
    }
}

private string normSeg(string s) pure nothrow @safe
{
    string t = s.strip();
    while (t.length > 0 && t[$ - 1] == '\\') t = t[0 .. $ - 1];
    char[] buf = new char[t.length];
    foreach (i, char c; t) buf[i] = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
    return buf.idup;
}
