module pathfix.compat;

import std.algorithm : canFind;
import std.conv : to, ConvException;
import std.file : exists, read;
import std.format : format;
import std.json : JSONValue;
import std.path : baseName;
import std.string : strip;

/// Overall pre-flight compatibility verdict for explorer-path-fix.
enum CompatVerdict : string
{
    compatible = "compatible",
    untestedBuild = "untested_build",
    incompatible = "incompatible",
}

/// Single pre-flight check row.
struct CompatCheckItem
{
    string id;
    bool passed;
    bool blocking;  /// If true and !passed -> verdict becomes `incompatible`
    string detail;
}

/// Structured compatibility report consumed by CLI, PlayTime, and DevCentr Helpers.
struct CompatibilityReport
{
    string schemaVersion = "1.0.0";
    string probeType = "compat";
    string evidenceTier = "structural";
    CompatVerdict verdict = CompatVerdict.incompatible;
    string osDisplayVersion;
    string osBuildSignature;
    uint windowsBuild = 0;
    uint windowsUbr = 0;
    string hostArch;
    string hookDllArch;
    bool shell32ExportFound = false;
    string[] matchedImportModules;
    CompatCheckItem[] checks;
    string summary;
}

/// Run full read-only pre-flight compatibility verification (zero injection into explorer.exe!).
CompatibilityReport runCompatibilityCheck(string hookDllPath = "")
{
    import pathfix.injector : findHookDll;

    CompatibilityReport rep;
    version (Windows)
    {
        // 1. Read Windows build & DisplayVersion from Registry
        readWindowsBuildInfo(rep.osDisplayVersion, rep.windowsBuild, rep.windowsUbr);
        rep.osBuildSignature = format("%u.%u", rep.windowsBuild, rep.windowsUbr);
        bool knownBuildRange = (rep.windowsBuild >= 19041 && rep.windowsBuild <= 26999);
        bool minimumWin10 = (rep.windowsBuild >= 19041);
        rep.checks ~= CompatCheckItem(
            "os-build",
            knownBuildRange,
            !minimumWin10,
            format("Windows %s (Build %u.%u) — %s",
                rep.osDisplayVersion.length ? rep.osDisplayVersion : "unknown",
                rep.windowsBuild, rep.windowsUbr,
                knownBuildRange ? "within tested Win10/Win11 range (19041-26999)"
                    : (minimumWin10 ? "newer untested Windows build — verify behavior before deploying broadly"
                                    : "older than Windows 10 2004 (19041) — unsupported"))
        );

        // 2. Host architecture vs hook DLL PE machine type
        rep.hostArch = detectHostArch();
        string dll = hookDllPath.length > 0 ? hookDllPath : findHookDll("");
        if (dll.length > 0 && exists(dll))
        {
            rep.hookDllArch = readPeMachineName(dll);
            bool archMatch = (rep.hookDllArch == rep.hostArch);
            rep.checks ~= CompatCheckItem(
                "arch-match",
                archMatch,
                true,
                archMatch
                    ? format("Host arch (%s) matches hook DLL (%s).", rep.hostArch, rep.hookDllArch)
                    : format("Architecture mismatch: host is %s but hook DLL is %s.", rep.hostArch, rep.hookDllArch)
            );
        }
        else
        {
            rep.hookDllArch = "missing";
            rep.checks ~= CompatCheckItem(
                "hook-dll-present",
                false,
                true,
                hookDllPath.length > 0
                    ? format("Specified hook DLL not found: %s", hookDllPath)
                    : "explorer-path-fix-hook.dll not found next to executable."
            );
        }

        // 3. Verify shell32.dll exports RegenerateUserEnvironment
        rep.shell32ExportFound = hasShell32RegenExport();
        rep.checks ~= CompatCheckItem(
            "shell32-export",
            rep.shell32ExportFound,
            true,
            rep.shell32ExportFound
                ? "shell32.dll exports RegenerateUserEnvironment."
                : "shell32.dll does NOT export RegenerateUserEnvironment on this OS build."
        );

        // 4. Static on-disk PE import scan of Windows shell modules (zero process handle required!)
        string[] shellModules = [
            `C:\Windows\explorer.exe`,
            `C:\Windows\System32\explorerframe.dll`,
            `C:\Windows\System32\twinui.pcshell.dll`,
        ];
        foreach (modPath; shellModules)
        {
            if (exists(modPath) && peBinaryContainsAsciiToken(modPath, "RegenerateUserEnvironment"))
            {
                rep.matchedImportModules ~= baseName(modPath);
            }
        }
        bool hasImporter = rep.matchedImportModules.length > 0;
        rep.checks ~= CompatCheckItem(
            "explorer-import-site",
            hasImporter,
            true,
            hasImporter
                ? format("Verified RegenerateUserEnvironment import site in: %s", joinList(rep.matchedImportModules))
                : "None of explorer.exe / explorerframe.dll / twinui.pcshell.dll reference RegenerateUserEnvironment on this OS build."
        );

        // Derive overall verdict
        bool anyBlockingFail = false;
        bool anyNonBlockingWarn = false;
        foreach (c; rep.checks)
        {
            if (!c.passed)
            {
                if (c.blocking) anyBlockingFail = true;
                else anyNonBlockingWarn = true;
            }
        }

        if (anyBlockingFail)
        {
            rep.verdict = CompatVerdict.incompatible;
            rep.summary = "Incompatible with this Windows build or binary architecture — refusing to hook explorer.exe.";
        }
        else if (anyNonBlockingWarn)
        {
            rep.verdict = CompatVerdict.untestedBuild;
            rep.summary = format("Hooks verified on Windows %s (%u.%u), but build is outside the previously tested range.",
                rep.osDisplayVersion, rep.windowsBuild, rep.windowsUbr);
        }
        else
        {
            rep.verdict = CompatVerdict.compatible;
            rep.summary = format("Compatible with Windows %s (%u.%u, %s) — verified shell32 export and %s import site.",
                rep.osDisplayVersion, rep.windowsBuild, rep.windowsUbr, rep.hostArch, joinList(rep.matchedImportModules));
        }
    }
    else
    {
        rep.verdict = CompatVerdict.incompatible;
        rep.summary = "Windows-only utility (not applicable on non-Windows OS).";
    }
    return rep;
}

/// Convert CompatibilityReport to JSONValue.
JSONValue toJson(const ref CompatibilityReport r)
{
    JSONValue j = JSONValue.emptyObject;
    j["schemaVersion"] = r.schemaVersion;
    j["probeType"] = r.probeType;
    j["evidenceTier"] = r.evidenceTier;
    j["verdict"] = cast(string) r.verdict;
    j["osDisplayVersion"] = r.osDisplayVersion;
    j["osBuildSignature"] = r.osBuildSignature;
    j["windowsBuild"] = cast(long) r.windowsBuild;
    j["windowsUbr"] = cast(long) r.windowsUbr;
    j["hostArch"] = r.hostArch;
    j["hookDllArch"] = r.hookDllArch;
    j["shell32ExportFound"] = r.shell32ExportFound;
    j["summary"] = r.summary;

    JSONValue[] mods;
    foreach (m; r.matchedImportModules) mods ~= JSONValue(m);
    j["matchedImportModules"] = JSONValue(mods);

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

/// Read PE IMAGE_FILE_HEADER.Machine from an on-disk PE file (pure read-only).
string readPeMachineName(string pePath)
{
    try
    {
        auto bytes = cast(const(ubyte)[]) read(pePath, 4096);
        if (bytes.length < 0x40 || bytes[0] != 'M' || bytes[1] != 'Z')
            return "invalid";
        uint peOff = readU32LE(bytes, 0x3C);
        if (peOff + 6 > bytes.length)
            return "invalid";
        if (bytes[peOff] != 'P' || bytes[peOff + 1] != 'E' || bytes[peOff + 2] != 0 || bytes[peOff + 3] != 0)
            return "invalid";
        ushort machine = readU16LE(bytes, peOff + 4);
        if (machine == 0x8664) return "x64";
        if (machine == 0xAA64) return "arm64";
        if (machine == 0x014C) return "x86";
        return format("0x%04X", machine);
    }
    catch (Exception)
    {
        return "unreadable";
    }
}

/// Fast read-only check for an ASCII import symbol token in a PE file on disk.
private bool peBinaryContainsAsciiToken(string pePath, string token)
{
    try
    {
        auto raw = cast(const(ubyte)[]) read(pePath);
        auto needle = cast(const(ubyte)[]) token;
        return raw.canFind(needle);
    }
    catch (Exception)
    {
        return false;
    }
}

private ushort readU16LE(const(ubyte)[] b, size_t off) pure nothrow @safe
{
    return cast(ushort)(b[off] | (cast(ushort) b[off + 1] << 8));
}

private uint readU32LE(const(ubyte)[] b, size_t off) pure nothrow @safe
{
    return cast(uint) b[off]
        | (cast(uint) b[off + 1] << 8)
        | (cast(uint) b[off + 2] << 16)
        | (cast(uint) b[off + 3] << 24);
}

private string joinList(const(string)[] arr) pure @safe
{
    import std.array : join;
    return arr.join(", ");
}

version (Windows)
{
    import core.sys.windows.windows;
    import std.windows.registry : Registry, Key, REGSAM;
    import std.utf : toUTF16z;

    private string detectHostArch()
    {
        SYSTEM_INFO si;
        GetNativeSystemInfo(&si);
        enum ushort ARCH_AMD64 = 9;
        enum ushort ARCH_ARM64 = 12;
        enum ushort ARCH_INTEL = 0;
        if (si.wProcessorArchitecture == ARCH_AMD64) return "x64";
        if (si.wProcessorArchitecture == ARCH_ARM64) return "arm64";
        if (si.wProcessorArchitecture == ARCH_INTEL) return "x86";
        return "unknown";
    }

    private bool hasShell32RegenExport()
    {
        HMODULE h = LoadLibraryW(toUTF16z("shell32.dll"));
        if (h is null) return false;
        scope (exit) FreeLibrary(h);
        return GetProcAddress(h, "RegenerateUserEnvironment") !is null
            || GetProcAddress(h, "SHELL32_RegenerateUserEnvironment") !is null;
    }

    private void readWindowsBuildInfo(out string displayVer, out uint buildNum, out uint ubr)
    {
        try
        {
            Key k = Registry.localMachine.getKey(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`, REGSAM.KEY_READ);
            try displayVer = k.getValue("DisplayVersion").value_SZ().strip(); catch (Exception) {}
            try
            {
                string bStr = k.getValue("CurrentBuildNumber").value_SZ().strip();
                buildNum = to!uint(bStr);
            }
            catch (Exception) {}
            try ubr = k.getValue("UBR").value_DWORD(); catch (Exception) {}
        }
        catch (Exception)
        {
        }
    }
}
