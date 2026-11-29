module pathfix.verify;

import pathfix.compat : CompatibilityReport, CompatCheckItem, CompatVerdict, runCompatibilityCheck;
import pathfix.health : collectLiveStatus;
import pathfix.injector : findHookDll;
import std.conv : to, ConvException;
import std.file : exists, thisExePath;
import std.format : format;
import std.json : JSONValue;
import std.process : Config, execute;
import std.string : splitLines, startsWith, strip;

/// Behavioral self-test verdict (Tier 3 evidence: actually exercises the fix in an isolated process).
enum VerifyVerdict : string
{
    verified = "verified",
    failed = "failed",
    incompatible = "incompatible",
}

/// Structured behavioral verification report adhering to the DevCentr Helper Probe Contract.
struct VerifyReport
{
    string schemaVersion = "1.0.0";
    string probeType = "verify";
    string evidenceTier = "behavioral";
    VerifyVerdict verdict = VerifyVerdict.failed;
    string osBuildSignature;
    size_t simulatedTruncatedLength = 0;
    size_t restoredPathLength = 0;
    size_t registryExpectedLength = 0;
    CompatCheckItem[] checks;
    string summary;
}

/// Run Tier-2 structural check followed by Tier-3 isolated subprocess behavioral verification.
/// Never injects into live explorer.exe!
VerifyReport runBehavioralVerify(string hookDllPath = "")
{
    VerifyReport rep;
    auto compat = runCompatibilityCheck(hookDllPath);
    rep.osBuildSignature = compat.osBuildSignature;

    rep.checks ~= CompatCheckItem(
        "structural-compat",
        compat.verdict != CompatVerdict.incompatible,
        true,
        format("[%s] %s", cast(string) compat.verdict, compat.summary)
    );

    if (compat.verdict == CompatVerdict.incompatible)
    {
        rep.verdict = VerifyVerdict.incompatible;
        rep.summary = "Structural compatibility failed — skipping behavioral hook test.";
        return rep;
    }

    version (Windows)
    {
        string dll = hookDllPath.length > 0 ? hookDllPath : findHookDll("");
        if (dll.length == 0 || !exists(dll))
        {
            rep.checks ~= CompatCheckItem("isolated-dll-roundtrip", false, true, "Hook DLL not found for isolated behavioral test.");
            rep.verdict = VerifyVerdict.failed;
            rep.summary = "Behavioral self-test failed: hook DLL missing.";
            return rep;
        }

        auto st = collectLiveStatus(dll);
        rep.registryExpectedLength = st.combinedRegistryLength;

        try
        {
            auto r = execute([thisExePath(), "--verify-worker", "--dll", dll], null, Config.suppressConsole);
            size_t truncLen = 0;
            size_t restoredLen = 0;
            string workerErr;
            foreach (line; r.output.splitLines())
            {
                string s = line.strip();
                if (s.startsWith("TRUNCATED_LEN="))
                {
                    try truncLen = to!size_t(s["TRUNCATED_LEN=".length .. $]); catch (ConvException) {}
                }
                else if (s.startsWith("RESTORED_LEN="))
                {
                    try restoredLen = to!size_t(s["RESTORED_LEN=".length .. $]); catch (ConvException) {}
                }
                else if (s.startsWith("ERROR="))
                {
                    workerErr = s["ERROR=".length .. $];
                }
            }
            rep.simulatedTruncatedLength = truncLen;
            rep.restoredPathLength = restoredLen;

            bool workerPassed = (r.status == 0 && restoredLen > truncLen && restoredLen >= 200);
            rep.checks ~= CompatCheckItem(
                "isolated-dll-roundtrip",
                workerPassed,
                true,
                workerPassed
                    ? format("Disposable child loaded hook DLL, expanded simulated %d-char Path -> %d chars, and unloaded cleanly.", truncLen, restoredLen)
                    : format("Disposable child behavioral test failed (exit=%d%s).", r.status, workerErr.length ? ": " ~ workerErr : "")
            );

            // Live behavioral check if hook is currently active and Registry PATH exceeds the 4,094-char cliff
            if (st.hookActive && st.combinedRegistryLength > 4094)
            {
                bool liveEffective = (st.droppedUserEntries == 0);
                rep.checks ~= CompatCheckItem(
                    "live-explorer-effectiveness",
                    liveEffective,
                    true,
                    liveEffective
                        ? format("Active hook verified live: 0 dropped User PATH entries at %d combined chars.", st.combinedRegistryLength)
                        : format("Hook is loaded, but %d User PATH entries are still dropped — OS may have changed its PATH loader.", st.droppedUserEntries)
                );
            }

            bool allOk = true;
            foreach (c; rep.checks)
                if (!c.passed && c.blocking)
                    allOk = false;

            if (allOk)
            {
                rep.verdict = VerifyVerdict.verified;
                rep.summary = format("Verified behavior on Windows %s: isolated hook DLL expanded Path (%d -> %d chars) and unloaded cleanly.",
                    rep.osBuildSignature, truncLen, restoredLen);
            }
            else
            {
                rep.verdict = VerifyVerdict.failed;
                rep.summary = "Behavioral verification failed on Windows " ~ rep.osBuildSignature ~ ".";
            }
        }
        catch (Exception e)
        {
            rep.checks ~= CompatCheckItem("isolated-dll-roundtrip", false, true, "Failed to launch disposable verify worker: " ~ e.msg);
            rep.verdict = VerifyVerdict.failed;
            rep.summary = "Behavioral verification threw: " ~ e.msg;
        }
    }
    else
    {
        rep.verdict = VerifyVerdict.incompatible;
        rep.summary = "Windows-only utility.";
    }
    return rep;
}

/// Internal disposable subprocess entry point (`explorer-path-fix --verify-worker --dll <path>`).
/// Exercises the hook DLL strictly inside this throwaway process (never touches live explorer.exe).
int runVerifyWorker(string dllPath)
{
    import std.stdio : writeln;

    version (Windows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z;

        if (dllPath.length == 0 || !exists(dllPath))
        {
            writeln("ERROR=DLL path missing");
            return 3;
        }

        // 1. Simulate a truncated 20-char PATH inside this disposable process only
        if (!SetEnvironmentVariableW(toUTF16z("Path"), toUTF16z(`C:\Windows\System32;`)))
        {
            writeln("ERROR=SetEnvironmentVariableW failed");
            return 1;
        }
        DWORD beforeLen = GetEnvironmentVariableW(toUTF16z("Path"), null, 0);
        writeln("TRUNCATED_LEN=", beforeLen > 0 ? beforeLen - 1 : 0);

        // 2. Load hook DLL into this disposable process and invoke exported RepairNow()
        HMODULE hMod = LoadLibraryW(toUTF16z(dllPath));
        if (hMod is null)
        {
            writeln("ERROR=LoadLibraryW failed (", GetLastError(), ")");
            return 1;
        }

        alias RepairNowFn = extern (Windows) int function();
        auto fn = cast(RepairNowFn) GetProcAddress(hMod, "ExplorerPathFix_RepairNow");
        if (fn is null)
        {
            FreeLibrary(hMod);
            writeln("ERROR=ExplorerPathFix_RepairNow export missing");
            return 1;
        }

        int rc = fn();
        DWORD afterLen = GetEnvironmentVariableW(toUTF16z("Path"), null, 0);
        size_t restored = afterLen > 0 ? afterLen - 1 : 0;
        writeln("RESTORED_LEN=", restored);

        BOOL freed = FreeLibrary(hMod);
        if (rc != 1 || restored <= (beforeLen > 0 ? beforeLen - 1 : 0) || !freed)
        {
            writeln("ERROR=RepairNow returned ", rc, ", restored=", restored, ", freed=", freed);
            return 1;
        }
        return 0;
    }
    else
    {
        writeln("ERROR=Windows-only");
        return 3;
    }
}

/// Convert VerifyReport to JSONValue adhering to the DevCentr Helper Probe Contract.
JSONValue toJson(const ref VerifyReport r)
{
    JSONValue j = JSONValue.emptyObject;
    j["schemaVersion"] = r.schemaVersion;
    j["probeType"] = r.probeType;
    j["evidenceTier"] = r.evidenceTier;
    j["verdict"] = cast(string) r.verdict;
    j["osBuildSignature"] = r.osBuildSignature;
    j["simulatedTruncatedLength"] = cast(long) r.simulatedTruncatedLength;
    j["restoredPathLength"] = cast(long) r.restoredPathLength;
    j["registryExpectedLength"] = cast(long) r.registryExpectedLength;
    j["summary"] = r.summary;

    JSONValue[] chks;
    foreach (c; r.checks)
    {
        JSONValue o = JSONValue.emptyObject;
        o["id"] = c.id;
        o["passed"] = c.passed;
        o["blocking"] = c.blocking;
        o["detail"] = c.detail;
        chks ~= o;
    }
    j["checks"] = JSONValue(chks);
    return j;
}
