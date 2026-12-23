module pathfix.health;

import std.algorithm : canFind;
import std.array : split;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.json : JSONValue;
import std.process : environment;
import std.string : strip, toLower;

import pathfix.compat : CompatibilityReport, CompatVerdict, runCompatibilityCheck, compatToJson = toJson;

/// Edge-case warning raised by live system PATH inspection.
struct EdgeCaseWarning
{
    string code;        /// e.g. OVER_4094_UNPROTECTED, APPROACHING_4094, APPROACHING_32767, LEGACY_2047_UI_RISK, DUPLICATES_OR_DEAD_DIRS
    string severity;    /// "critical", "warning", "info"
    string title;
    string detail;
    string action;
}

/// Resumable machine-setup state for DevCentr onboarding & PlayTime.
enum SetupState : string
{
    notNeeded = "not_needed",
    notInstalled = "not_installed",
    installedInactive = "installed_inactive",
    elevationDeferred = "elevation_deferred",
    active = "active",
}

/// Complete live PATH & Explorer hook status report.
struct PathFixStatus
{
    string schemaVersion = "1.0.0";
    string platform;
    size_t machineLength = 0;
    size_t userLength = 0;
    size_t combinedRegistryLength = 0;
    size_t processLength = 0;
    size_t duplicateCount = 0;
    size_t missingDirCount = 0;
    size_t droppedUserEntries = 0;
    uint explorerPid = 0;
    uint firstTrayPid = 0;          /// owner of the first Shell_TrayWnd (what FindWindowW returns)
    string firstTrayProcess;        /// its executable name; not explorer.exe when an alternative shell owns a taskbar window
    bool alternativeShellTray = false;
    bool hookDllPresent = false;
    string hookDllPath;
    bool hookActive = false;
    bool logonTaskInstalled = false;
    SetupState setupState = SetupState.notInstalled;
    CompatibilityReport compatibility;
    EdgeCaseWarning[] warnings;
}

/// Evaluate breaking Windows PATH edge cases purely from lengths, counts, and hook status.
EdgeCaseWarning[] evaluateEdgeCaseWarnings(
    size_t machineLen,
    size_t userLen,
    size_t combinedLen,
    size_t droppedUserEntries,
    size_t duplicateCount,
    size_t missingDirCount,
    bool hookActive
) pure @safe
{
    EdgeCaseWarning[] outWarn;

    if (combinedLen > 30_000)
    {
        outWarn ~= EdgeCaseWarning(
            "APPROACHING_32767_WIN32_LIMIT",
            "critical",
            format("Combined Registry PATH (%d chars) is near Win32's hard 32,767-char ceiling", combinedLen),
            "Even with explorer-path-fix active, Win32 SetEnvironmentVariableW / PEB variables cannot exceed 32,767 characters.",
            "Migrate CLI apps to FreeCLI CLI Shims (~/.local/bin) via `ibex shim` or prune stale PATH entries."
        );
    }

    if ((combinedLen > 4094 || droppedUserEntries > 0) && !hookActive)
    {
        outWarn ~= EdgeCaseWarning(
            "OVER_4094_UNPROTECTED",
            "critical",
            format("Windows Explorer PATH truncation active (%d combined chars; %d User entries dropped)", combinedLen, droppedUserEntries),
            "Windows shell32!BuildEnvironmentPath silently skips User PATH once Machine + User PATH reaches 4,095 characters.",
            "Run `explorer-path-fix install --apply` (or retry the DevCentr machine setup step) AND trim redundant PATH entries."
        );
    }
    else if (combinedLen > 4094 && hookActive)
    {
        outWarn ~= EdgeCaseWarning(
            "OVER_4094_MITIGATED",
            "info",
            format("Combined Registry PATH (%d chars) exceeds 4,094 — mitigated by active explorer-path-fix hook", combinedLen),
            "Explorer's PEB PATH is protected up to 32,767 characters, though legacy tools (setx, sysdm.cpl) still have lower ceilings.",
            "Continue migrating new CLIs to FreeCLI CLI Shims (~/.local/bin) so PATH stays lean long-term."
        );
    }
    else if (combinedLen >= 3500 && !hookActive)
    {
        outWarn ~= EdgeCaseWarning(
            "APPROACHING_4094",
            "warning",
            format("Combined Registry PATH (%d chars) is approaching the 4,094-char Explorer cliff", combinedLen),
            format("Only %d characters remain before Windows silently drops your entire User PATH (including winget).", 4094 - combinedLen),
            "Install `explorer-path-fix` proactively via DevCentr machine setup or prune long WinGet\\Packages entries."
        );
    }

    if (combinedLen > 2047 || userLen > 2047)
    {
        outWarn ~= EdgeCaseWarning(
            "LEGACY_2047_UI_RISK",
            "info",
            format("PATH exceeds legacy 2,047-char Windows UI/setx limits (User=%d, Combined=%d)", userLen, combinedLen),
            "Never edit PATH via `setx` (truncates at 1,024 chars) or legacy System Properties dialogs.",
            "Use `pathman`, PowerShell `[Environment]::SetEnvironmentVariable`, or FreeCLI CLI Shims (`ibex shim`)."
        );
    }

    if (duplicateCount > 0 || missingDirCount > 0)
    {
        outWarn ~= EdgeCaseWarning(
            "DUPLICATES_OR_DEAD_DIRS",
            "warning",
            format("Registry PATH contains %d duplicate(s) and %d nonexistent directory(s)", duplicateCount, missingDirCount),
            "Dead and duplicate PATH entries waste characters toward Windows truncation limits and slow command lookup.",
            "Clean up duplicates and missing folders to reclaim PATH headroom."
        );
    }

    return outWarn;
}

/// Convert PathFixStatus to JSONValue for `--json` output and DevCentr integration.
JSONValue toJson(const ref PathFixStatus s)
{
    JSONValue j = JSONValue.emptyObject;
    j["schemaVersion"] = s.schemaVersion;
    j["platform"] = s.platform;
    j["machineLength"] = cast(long) s.machineLength;
    j["userLength"] = cast(long) s.userLength;
    j["combinedRegistryLength"] = cast(long) s.combinedRegistryLength;
    j["processLength"] = cast(long) s.processLength;
    j["duplicateCount"] = cast(long) s.duplicateCount;
    j["missingDirCount"] = cast(long) s.missingDirCount;
    j["droppedUserEntries"] = cast(long) s.droppedUserEntries;
    j["explorerPid"] = cast(long) s.explorerPid;
    j["firstTrayPid"] = cast(long) s.firstTrayPid;
    j["firstTrayProcess"] = s.firstTrayProcess;
    j["alternativeShellTray"] = s.alternativeShellTray;
    j["hookDllPresent"] = s.hookDllPresent;
    j["hookDllPath"] = s.hookDllPath;
    j["hookActive"] = s.hookActive;
    j["logonTaskInstalled"] = s.logonTaskInstalled;
    j["setupState"] = cast(string) s.setupState;
    j["compatibility"] = compatToJson(s.compatibility);

    JSONValue[] warns;
    foreach (w; s.warnings)
    {
        JSONValue o = JSONValue.emptyObject;
        o["code"] = w.code;
        o["severity"] = w.severity;
        o["title"] = w.title;
        o["detail"] = w.detail;
        o["action"] = w.action;
        warns ~= o;
    }
    j["warnings"] = JSONValue(warns);
    return j;
}

/// Collect live Windows PATH health, Registry audit, and active Explorer hook status.
PathFixStatus collectLiveStatus(string explicitDllPath = "")
{
    import pathfix.injector : findHookDll, findExplorerTrayPid, firstTrayWindow, isHookActiveForPid, isLogonTaskInstalled;

    PathFixStatus st;
    version (Windows)
    {
        st.platform = "windows";
        string mRaw = readRegistryPathValue(true);
        string uRaw = readRegistryPathValue(false);
        string pRaw = environment.get("PATH", "");

        st.machineLength = mRaw.length;
        st.userLength = uRaw.length;
        st.combinedRegistryLength = (mRaw.length > 0 && uRaw.length > 0)
            ? mRaw.length + 1 + uRaw.length
            : mRaw.length + uRaw.length;
        st.processLength = pRaw.length;

        // Audit duplicates, dead dirs, and dropped User entries
        bool[string] procSet;
        foreach (seg; pRaw.split(";"))
        {
            string n = normSeg(seg);
            if (n.length > 0) procSet[n] = true;
        }

        bool[string] seen;
        foreach (seg; mRaw.split(";"))
        {
            string s = seg.strip();
            if (s.length == 0) continue;
            string n = normSeg(s);
            if (n in seen) st.duplicateCount++;
            else
            {
                seen[n] = true;
                if (!exists(s)) st.missingDirCount++;
            }
        }
        foreach (seg; uRaw.split(";"))
        {
            string s = seg.strip();
            if (s.length == 0) continue;
            string n = normSeg(s);
            if (n in seen) st.duplicateCount++;
            else
            {
                seen[n] = true;
                if (!exists(s)) st.missingDirCount++;
            }
            if (n !in procSet) st.droppedUserEntries++;
        }

        st.hookDllPath = findHookDll(explicitDllPath);
        st.hookDllPresent = st.hookDllPath.length > 0;
        st.explorerPid = findExplorerTrayPid();
        auto firstTray = firstTrayWindow();
        st.firstTrayPid = firstTray.pid;
        st.firstTrayProcess = firstTray.processName;
        st.alternativeShellTray = firstTray.pid != 0 && firstTray.processName != "explorer.exe";
        st.hookActive = st.explorerPid != 0 && isHookActiveForPid(st.explorerPid);
        st.logonTaskInstalled = isLogonTaskInstalled();
        st.compatibility = runCompatibilityCheck(explicitDllPath);

        if (st.hookActive)
            st.setupState = SetupState.active;
        else if (st.logonTaskInstalled)
            st.setupState = SetupState.installedInactive;
        else if (st.combinedRegistryLength < 3500 && st.droppedUserEntries == 0)
            st.setupState = SetupState.notNeeded;
        else
            st.setupState = SetupState.notInstalled;

        st.warnings = evaluateEdgeCaseWarnings(
            st.machineLength,
            st.userLength,
            st.combinedRegistryLength,
            st.droppedUserEntries,
            st.duplicateCount,
            st.missingDirCount,
            st.hookActive
        );
    }
    else
    {
        st.platform = "non-windows";
        st.setupState = SetupState.notNeeded;
    }
    return st;
}

version (Windows)
{
    import core.sys.windows.windows : ExpandEnvironmentStringsW;
    import std.windows.registry : Registry, Key, Value, REGSAM, REG_VALUE_TYPE;
    import std.utf : toUTF16z, toUTF8;

    private string readRegistryPathValue(bool machine)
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
    while (t.length > 0 && t[$ - 1] == '\\')
        t = t[0 .. $ - 1];
    // ascii lowercase
    char[] buf = new char[t.length];
    foreach (i, char c; t)
        buf[i] = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
    return buf.idup;
}

unittest
{
    auto w1 = evaluateEdgeCaseWarnings(1302, 3738, 5041, 51, 5, 5, false);
    assert(w1.length == 3);
    assert(w1[0].code == "OVER_4094_UNPROTECTED");
    assert(w1[0].severity == "critical");

    auto w2 = evaluateEdgeCaseWarnings(1302, 3738, 5041, 0, 0, 0, true);
    assert(w2.length == 2);
    assert(w2[0].code == "OVER_4094_MITIGATED");
    assert(w2[0].severity == "info");

    auto w3 = evaluateEdgeCaseWarnings(1302, 2400, 3703, 0, 0, 0, false);
    assert(w3[0].code == "APPROACHING_4094");
}
