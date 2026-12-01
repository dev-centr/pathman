module pathman.shims;

import pathman.registry;
import std.algorithm : canFind, endsWith, filter, map, sort, startsWith;
import std.array : appender, array, join, split;
import std.digest.sha : sha256Of, toHexString;
import std.exception : enforce;
import std.file : copy, dirEntries, exists, isDir, isFile, mkdirRecurse, read, readText, remove, rename, SpanMode, thisExePath, timeLastModified, write;
import std.format : format, formattedWrite;
import std.json : JSONType, JSONValue;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, extension, setExtension, stripExtension;
import std.process : environment;
import std.stdio : stderr, writeln, writefln;
import std.string : lineSplitter, replace, strip, toLower;

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16z;
}

enum ShimScope
{
    user,
    machine,
}

enum ExtendMode
{
    overflow, /// Default: shim only binaries from overflowed PATH dirs + explicitly extended dirs.
    all,      /// Shim binaries from all non-system PATH dirs + explicitly extended dirs.
}

enum size_t DEFAULT_OVERFLOW_THRESHOLD = 2047;
enum string AUTO_OWNER = "pathman-auto";
enum string AUTO_PACKAGE = "pathman.auto";
enum string PIN_OWNER = "pathman";
enum string PIN_PACKAGE = "pathman.pin";

ShimScope parseShimScope(string s) pure @safe
{
    auto low = s.strip().toLower();
    if (low == "machine" || low == "system" || low == "admin")
        return ShimScope.machine;
    return ShimScope.user;
}

ExtendMode parseExtendMode(string s) pure @safe
{
    auto low = s.strip().toLower();
    if (low == "all" || low == "full")
        return ExtendMode.all;
    return ExtendMode.overflow;
}

struct ShimManifest
{
    string command;
    string target;
    string owner;
    string pkg;
    string pkgVersion;
    string workingDir = "inherit";
    string args;
    string sha256;
    string sourcePath;
    string[] shadowedTargets;
    string manifestPath;
    string shimPath;
}

struct ClassifiedPathDir
{
    string rawPath;
    string expandedPath;
    string normKey;
    bool isSystem;
    bool isExtended;
    bool isShimDir;
    bool isSystemRoot;
    bool isOverflowed;
    bool missingFromProcess;
    size_t startOffset;
    size_t endOffset;
    size_t priority; // 1-based global priority
}

struct DuplicateEntry
{
    string command;
    string skippedPath;
    string winnerPath;
    string reason; // "base-shim" | "higher-path" | "overflow-duplicate" | "foreign-auto-shim"
}

struct PlannedShim
{
    string command;
    string target;        // Real executable (or cmd.exe for scripts)
    string displayTarget; // Real binary or script path
    string sourcePath;    // Originating directory
    string args;          // Prefix args (e.g. for .cmd/.bat scripts)
    bool isScript;
    string[] shadowedTargets;
}

struct ExtendSyncOptions
{
    ShimScope scope_ = ShimScope.user;
    ExtendMode mode = ExtendMode.overflow;
    size_t threshold = DEFAULT_OVERFLOW_THRESHOLD;
    string shimDirOverride;
    string stubOverride;
    bool dryRun;
    bool noPath;
    bool exeOnly;
    bool allowShadow;
    bool noFilter;
    bool force;
}

struct ExtendSyncReport
{
    string baseShimDir;
    string autoShimDir;
    string mode;
    size_t threshold;
    size_t combinedPathLength;
    size_t overflowedDirCount;
    size_t extendedDirCount;
    size_t plannedCount;
    size_t created;
    size_t updated;
    size_t unchanged;
    size_t removed;
    size_t skippedForeign;
    DuplicateEntry[] duplicates;
    string[] warnings;
    EnsureTopResult pathResult;
}

/// Canonical base shim directory per OpenShellOrg SH-1 / SH-2.
string canonicalShimDir(ShimScope scope_ = ShimScope.user, string overrideDir = "")
{
    if (overrideDir.length > 0)
        return buildNormalizedPath(absolutePath(overrideDir));

    version (Windows)
    {
        if (scope_ == ShimScope.machine)
        {
            string pd = environment.get("ProgramData", `C:\ProgramData`);
            enforce(pd.length > 0, "ProgramData environment variable is not set.");
            return buildNormalizedPath(buildPath(pd, "osh", "bin"));
        }
        string home = environment.get("USERPROFILE", "");
        enforce(home.length > 0, "USERPROFILE environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
    else
    {
        if (scope_ == ShimScope.machine)
            return "/usr/local/bin";
        string xdg = environment.get("XDG_BIN_HOME", "");
        if (xdg.length > 0)
            return buildNormalizedPath(xdg);
        string home = environment.get("HOME", "");
        enforce(home.length > 0, "HOME environment variable is not set.");
        return buildNormalizedPath(buildPath(home, ".local", "bin"));
    }
}

/// Canonical auto-imported shim subfolder (`<shim-dir>\auto`, SH-1 / SH-17).
string canonicalAutoShimDir(ShimScope scope_ = ShimScope.user, string overrideDir = "")
{
    return buildNormalizedPath(buildPath(canonicalShimDir(scope_, overrideDir), "auto"));
}

string pathmanStateDir()
{
    version (Windows)
    {
        string local = environment.get("LOCALAPPDATA", "");
        if (local.length > 0)
            return buildNormalizedPath(buildPath(local, "pathman"));
        string home = environment.get("USERPROFILE", ".");
        return buildNormalizedPath(buildPath(home, ".pathman"));
    }
    else
    {
        string xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length > 0)
            return buildNormalizedPath(buildPath(xdg, "pathman"));
        return buildNormalizedPath(buildPath(environment.get("HOME", "."), ".config", "pathman"));
    }
}

string extendedPathsConfigFile()
{
    return buildPath(pathmanStateDir(), "extended-paths.kdl");
}

string lastSyncReportFile()
{
    return buildPath(pathmanStateDir(), "auto-sync-report.json");
}

/// Locate the immutable `osh-shim.exe` static PE dispatcher (SH-3).
string findDispatcherStub(string explicitStub = "")
{
    if (explicitStub.length > 0 && exists(explicitStub) && isFile(explicitStub))
        return buildNormalizedPath(absolutePath(explicitStub));

    string envStub = environment.get("OSH_SHIM_STUB", "");
    if (envStub.length > 0 && exists(envStub) && isFile(envStub))
        return buildNormalizedPath(absolutePath(envStub));

    string selfDir = dirName(thisExePath());
    string localAppData = environment.get("LOCALAPPDATA", "");

    string[] candidates = [
        buildPath(selfDir, "osh-shim.exe"),
        buildPath(selfDir, "bin", "osh-shim.exe"),
        buildPath(selfDir, "..", "osh-shim.exe"),
        buildPath(selfDir, "..", "ibex-install-builder", "osh-shim.exe"),
    ];
    if (localAppData.length > 0)
    {
        candidates ~= buildPath(localAppData, "Programs", "DevCentr", "Pathman", "osh-shim.exe");
        candidates ~= buildPath(localAppData, "Programs", "DevCentr", "Ibex", "osh-shim.exe");
        candidates ~= buildPath(localAppData, "Rundock", "engine", "osh-shim.exe");
    }

    // Also search alongside `ibex.exe` if present on PATH
    foreach (seg; environment.get("PATH", "").split(";"))
    {
        auto s = seg.strip();
        if (!s.length) continue;
        auto probe = buildPath(s, "osh-shim.exe");
        if (exists(probe) && isFile(probe))
            return buildNormalizedPath(probe);
    }

    foreach (c; candidates)
    {
        if (c.length > 0 && exists(c) && isFile(c))
            return buildNormalizedPath(c);
    }
    return "";
}

string escapeKdl(string s) pure @safe
{
    return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\n", `\n`).replace("\r", `\r`).replace("\t", `\t`);
}

string unescapeKdl(string raw) pure @safe
{
    string s = raw.strip();
    if (s.length < 2 || s[0] != '"')
        return s;
    char[] outBuf;
    bool esc = false;
    for (size_t i = 1; i < s.length; i++)
    {
        char c = s[i];
        if (esc)
        {
            if (c == 'n') outBuf ~= '\n';
            else if (c == 'r') outBuf ~= '\r';
            else if (c == 't') outBuf ~= '\t';
            else outBuf ~= c;
            esc = false;
        }
        else if (c == '\\')
        {
            esc = true;
        }
        else if (c == '"')
        {
            break;
        }
        else
        {
            outBuf ~= c;
        }
    }
    return outBuf.idup;
}

string formatShimManifest(const ref ShimManifest m) pure @safe
{
    auto b = appender!string();
    b.formattedWrite("shim version=1 {\n");
    b.formattedWrite("    command \"%s\"\n", escapeKdl(m.command));
    b.formattedWrite("    target \"%s\"\n", escapeKdl(m.target));
    b.formattedWrite("    owner \"%s\"\n", escapeKdl(m.owner));
    if (m.pkg.length > 0)
        b.formattedWrite("    package \"%s\"\n", escapeKdl(m.pkg));
    if (m.pkgVersion.length > 0)
        b.formattedWrite("    package-version \"%s\"\n", escapeKdl(m.pkgVersion));
    b.formattedWrite("    working-dir \"%s\"\n", escapeKdl(m.workingDir.length > 0 ? m.workingDir : "inherit"));
    if (m.args.length > 0)
        b.formattedWrite("    args %s\n", m.args);
    if (m.sourcePath.length > 0)
        b.formattedWrite("    source-path \"%s\"\n", escapeKdl(m.sourcePath));
    if (m.sha256.length > 0)
        b.formattedWrite("    sha256 \"%s\"\n", escapeKdl(m.sha256));
    foreach (st; m.shadowedTargets)
    {
        b.formattedWrite("    shadowed-target \"%s\"\n", escapeKdl(st));
    }
    b.formattedWrite("}\n");
    return b.data;
}

ShimManifest parseShimManifestText(string text, string manifestPath = "", string shimPath = "") pure @safe
{
    ShimManifest m;
    m.manifestPath = manifestPath;
    m.shimPath = shimPath;
    foreach (rawLine; text.lineSplitter)
    {
        string line = rawLine.strip();
        if (line.length == 0 || line.startsWith("//") || line.startsWith("#"))
            continue;
        if (line.startsWith("command "))
            m.command = unescapeKdl(line["command ".length .. $]);
        else if (line.startsWith("target "))
            m.target = unescapeKdl(line["target ".length .. $]);
        else if (line.startsWith("owner "))
            m.owner = unescapeKdl(line["owner ".length .. $]);
        else if (line.startsWith("package "))
            m.pkg = unescapeKdl(line["package ".length .. $]);
        else if (line.startsWith("package-version "))
            m.pkgVersion = unescapeKdl(line["package-version ".length .. $]);
        else if (line.startsWith("working-dir "))
            m.workingDir = unescapeKdl(line["working-dir ".length .. $]);
        else if (line.startsWith("args "))
            m.args = line["args ".length .. $].strip();
        else if (line.startsWith("source-path "))
            m.sourcePath = unescapeKdl(line["source-path ".length .. $]);
        else if (line.startsWith("sha256 "))
            m.sha256 = unescapeKdl(line["sha256 ".length .. $]);
        else if (line.startsWith("shadowed-target "))
            m.shadowedTargets ~= unescapeKdl(line["shadowed-target ".length .. $]);
    }
    return m;
}

ShimManifest parseShimManifestFile(string manifestFile)
{
    string shimBin = setExtension(manifestFile, ".exe");
    // Strip `.shim` from `<cmd>.shim.kdl` -> `<cmd>.exe`
    if (manifestFile.toLower().endsWith(".shim.kdl"))
        shimBin = manifestFile[0 .. $ - ".shim.kdl".length] ~ ".exe";
    return parseShimManifestText(readText(manifestFile), manifestFile, shimBin);
}

/// Detect whether `exePath` is an OpenShellOrg CLI Shim and parse its sibling `.shim.kdl`.
bool tryReadShimManifestForExe(string exePath, out ShimManifest outManifest)
{
    string low = exePath.toLower();
    if (!low.endsWith(".exe"))
        return false;
    string manifestPath = exePath[0 .. $ - 4] ~ ".shim.kdl";
    if (!exists(manifestPath) || !isFile(manifestPath))
        return false;
    try
    {
        outManifest = parseShimManifestText(readText(manifestPath), manifestPath, exePath);
        return outManifest.target.length > 0;
    }
    catch (Exception)
    {
        return false;
    }
}

/// Extract human-readable real target from a ShimManifest (dereferencing cmd.exe /d /c script shims too).
string effectiveRealTarget(const ref ShimManifest m) pure @safe
{
    if (m.args.length > 0 && m.target.toLower().endsWith(`cmd.exe`))
    {
        // Format: `"/d" "/c" "C:\\...\\tool.cmd"` -> extract final quoted string
        size_t lastQuote = size_t.max;
        size_t prevQuote = size_t.max;
        foreach (i, char c; m.args)
        {
            if (c == '"' && (i == 0 || m.args[i - 1] != '\\'))
            {
                prevQuote = lastQuote;
                lastQuote = i;
            }
        }
        if (prevQuote != size_t.max && lastQuote > prevQuote)
        {
            return unescapeKdl(m.args[prevQuote .. lastQuote + 1]);
        }
    }
    return m.target;
}

/// Load explicitly configured extended directories (`%LOCALAPPDATA%\pathman\extended-paths.kdl`).
string[] loadExtendedDirs(string configFileOverride = "")
{
    string path = configFileOverride.length ? configFileOverride : extendedPathsConfigFile();
    if (!exists(path) || !isFile(path))
        return [];
    string[] dirs;
    foreach (rawLine; readText(path).lineSplitter)
    {
        string line = rawLine.strip();
        if (line.startsWith("dir "))
        {
            string val = unescapeKdl(line["dir ".length .. $]);
            if (val.length > 0)
                dirs ~= val;
        }
    }
    return dirs;
}

void saveExtendedDirs(string[] dirs, string configFileOverride = "")
{
    string path = configFileOverride.length ? configFileOverride : extendedPathsConfigFile();
    auto parent = dirName(path);
    if (!exists(parent))
        mkdirRecurse(parent);

    auto b = appender!string();
    b.formattedWrite("// Pathman extended PATH directories (auto-shimmed into <shim-dir>\\auto without bloating Registry PATH)\n");
    b.formattedWrite("extended-paths version=1 {\n");
    foreach (d; dirs)
    {
        b.formattedWrite("    dir \"%s\"\n", escapeKdl(d));
    }
    b.formattedWrite("}\n");
    writeAtomicText(path, b.data);
}

string addExtendedDir(string dir, string configFileOverride = "")
{
    auto abs = buildNormalizedPath(absolutePath(dir));
    auto key = normalizePathKey(abs);
    auto current = loadExtendedDirs(configFileOverride);
    foreach (existing; current)
    {
        if (normalizePathKey(existing) == key)
            return "Already in extended paths: " ~ existing;
    }
    current ~= abs;
    saveExtendedDirs(current, configFileOverride);
    return "Added extended path: " ~ abs;
}

string removeExtendedDir(string target, string configFileOverride = "")
{
    auto key = normalizePathKey(target);
    auto current = loadExtendedDirs(configFileOverride);
    string[] kept;
    bool removedAny = false;
    foreach (existing; current)
    {
        if (normalizePathKey(existing) == key)
            removedAny = true;
        else
            kept ~= existing;
    }
    if (!removedAny)
        return "Extended path not found: " ~ target;
    saveExtendedDirs(kept, configFileOverride);
    return "Removed extended path: " ~ target;
}

/// Returns true if `expandedDir` is a Windows system root that must never be auto-shimmed into `auto\`.
bool isExcludedSystemRoot(string expandedDir)
{
    string key = normalizePathKey(expandedDir);
    if (!key.length) return true;

    string winDir = normalizePathKey(environment.get("SystemRoot", `C:\Windows`));
    string localAppData = normalizePathKey(environment.get("LOCALAPPDATA", ""));

    string[] blocked = [
        winDir,
        winDir ~ `\system32`,
        winDir ~ `\syswow64`,
        winDir ~ `\system32\wbem`,
        winDir ~ `\system32\windowspowershell\v1.0`,
        winDir ~ `\system32\openssh`,
    ];
    if (localAppData.length > 0)
        blocked ~= localAppData ~ `\microsoft\windowsapps`;

    foreach (b; blocked)
    {
        if (key == b)
            return true;
    }
    return false;
}

/// Filter out common installer/uninstaller/crash-handler executables that cause noisy duplicates.
bool isJunkExecutableName(string lowerBaseName) pure @safe
{
    if (lowerBaseName.length == 0)
        return true;
    // unins000, unins001, ...
    if (lowerBaseName.startsWith("unins") && lowerBaseName.length >= 6)
    {
        bool allDigits = true;
        foreach (char c; lowerBaseName[5 .. $])
        {
            if (c < '0' || c > '9') { allDigits = false; break; }
        }
        if (allDigits) return true;
    }
    if (lowerBaseName.startsWith("vc_redist") || lowerBaseName.endsWith(".vshost"))
        return true;

    static immutable string[] exactJunk = [
        "uninstall", "uninst", "uninstaller", "setup", "install", "installer",
        "update", "updater", "squirrel", "crashpad_handler", "createdump",
        "elevate", "notification_helper", "chrome_pwa_launcher", "ie_to_edge_stub",
        "osh-shim", "maintenance", "maintenancetool", "repair",
    ];
    foreach (j; exactJunk)
    {
        if (lowerBaseName == j)
            return true;
    }
    return false;
}

/// Classify Registry PATH entries + extended directories, computing exact cumulative expanded offsets.
ClassifiedPathDir[] classifyPathEntries(
    PathEntry[] regEntries,
    string processPathRaw,
    string[] extendedDirs,
    size_t threshold,
    string baseShimDir,
    string autoShimDir,
    out size_t combinedExpandedLen
)
{
    bool[string] procSet;
    foreach (seg; splitPathSegments(processPathRaw))
    {
        auto k = normalizePathKey(seg);
        if (k.length) procSet[k] = true;
    }

    string baseKey = normalizePathKey(baseShimDir);
    string autoKey = normalizePathKey(autoShimDir);
    string userBaseKey = normalizePathKey(canonicalShimDir(ShimScope.user));
    string userAutoKey = normalizePathKey(canonicalAutoShimDir(ShimScope.user));
    string machBaseKey = normalizePathKey(canonicalShimDir(ShimScope.machine));
    string machAutoKey = normalizePathKey(canonicalAutoShimDir(ShimScope.machine));

    bool isAnyShimDir(string k)
    {
        return k == baseKey || k == autoKey ||
               k == userBaseKey || k == userAutoKey ||
               k == machBaseKey || k == machAutoKey;
    }

    // First compute total expanded length so we know if 4094-char shell32 User PATH drop risk applies
    size_t totalExpanded = 0;
    foreach (i, e; regEntries)
    {
        string exp = expandEnvStrings(e.path).strip();
        if (i > 0) totalExpanded += 1; // ';'
        totalExpanded += exp.length;
    }
    combinedExpandedLen = totalExpanded;
    bool shell32UserDropRisk = (totalExpanded > 4094);

    ClassifiedPathDir[] outDirs;
    size_t cursor = 0;
    bool[string] seenKeys;

    foreach (i, e; regEntries)
    {
        string exp = expandEnvStrings(e.path).strip();
        string norm = normalizePathKey(e.path);
        size_t startOff = (i > 0) ? cursor + 1 : 0;
        size_t endOff = startOff + exp.length;
        cursor = endOff;

        if (!norm.length || (norm in seenKeys))
            continue;
        seenKeys[norm] = true;

        ClassifiedPathDir d;
        d.rawPath = e.path;
        d.expandedPath = exp;
        d.normKey = norm;
        d.isSystem = e.isSystem;
        d.isExtended = false;
        d.isShimDir = isAnyShimDir(norm);
        d.isSystemRoot = isExcludedSystemRoot(exp);
        d.missingFromProcess = (norm !in procSet);
        d.startOffset = startOff;
        d.endOffset = endOff;
        d.priority = i + 1;
        d.isOverflowed = !d.isShimDir && (
            endOff > threshold ||
            d.missingFromProcess ||
            (shell32UserDropRisk && !e.isSystem)
        );
        outDirs ~= d;
    }

    size_t nextPrio = regEntries.length + 1;
    foreach (extDir; extendedDirs)
    {
        string exp = expandEnvStrings(extDir).strip();
        string norm = normalizePathKey(extDir);
        if (!norm.length || (norm in seenKeys))
            continue;
        seenKeys[norm] = true;

        ClassifiedPathDir d;
        d.rawPath = extDir;
        d.expandedPath = exp;
        d.normKey = norm;
        d.isSystem = false;
        d.isExtended = true;
        d.isShimDir = isAnyShimDir(norm);
        d.isSystemRoot = isExcludedSystemRoot(exp);
        d.missingFromProcess = true;
        d.isOverflowed = true;
        d.priority = nextPrio++;
        outDirs ~= d;
    }

    return outDirs;
}

private struct DiscoveredBin
{
    string command;       // Preserved casing without extension
    string lowerKey;      // Lowercase key for case-insensitive Windows deduplication
    string fullPath;      // Full path to .exe/.com/.cmd/.bat
    bool isScript;        // true for .cmd/.bat
    int extRank;          // 0=.exe, 1=.com, 2=.cmd, 3=.bat
}

private DiscoveredBin[] scanExecutablesInDir(string dir, bool exeOnly, bool noFilter)
{
    if (!exists(dir) || !isDir(dir))
        return [];

    DiscoveredBin[string] bestByKey;
    try
    {
        foreach (entry; dirEntries(dir, SpanMode.shallow))
        {
            if (!entry.isFile)
                continue;
            string name = baseName(entry.name);
            string ext = extension(name).toLower();
            int rank = -1;
            bool isScript = false;
            if (ext == ".exe") rank = 0;
            else if (ext == ".com") rank = 1;
            else if (!exeOnly && ext == ".cmd") { rank = 2; isScript = true; }
            else if (!exeOnly && ext == ".bat") { rank = 3; isScript = true; }
            else continue;

            string cmd = stripExtension(name);
            if (!cmd.length) continue;
            string low = cmd.toLower();
            if (!noFilter && isJunkExecutableName(low))
                continue;

            auto existing = low in bestByKey;
            if (existing is null || rank < existing.extRank)
            {
                bestByKey[low] = DiscoveredBin(cmd, low, buildNormalizedPath(entry.name), isScript, rank);
            }
        }
    }
    catch (Exception)
    {
        return [];
    }

    DiscoveredBin[] list = bestByKey.values;
    list.sort!((a, b) => a.lowerKey < b.lowerKey);
    return list;
}

/// Build the deduplicated plan of auto-imported shims for `<shim-dir>\auto`.
PlannedShim[] planAutoShims(
    ClassifiedPathDir[] dirs,
    string baseShimDir,
    ExtendSyncOptions opts,
    out DuplicateEntry[] duplicates
)
{
    // 1. Index explicit shims in base `<shim-dir>` (priority #1 — `auto\` must never duplicate them)
    string[string] baseShims;
    foreach (bin; scanExecutablesInDir(baseShimDir, false, true))
    {
        baseShims[bin.lowerKey] = bin.fullPath;
    }

    // 2. In overflow mode, index commands already reachable in earlier NON-overflowed PATH directories
    //    (including System32!) so `auto\` at top of PATH NEVER hijacks a higher-priority command.
    string[string] higherSafeBins;
    if (opts.mode == ExtendMode.overflow && !opts.allowShadow)
    {
        foreach (d; dirs)
        {
            if (d.isShimDir || d.isOverflowed || d.isExtended)
                continue;
            foreach (bin; scanExecutablesInDir(d.expandedPath, false, true))
            {
                if (bin.lowerKey !in higherSafeBins)
                    higherSafeBins[bin.lowerKey] = bin.fullPath;
            }
        }
    }

    // 3. Walk target directories in strict PATH order (first-seen wins)
    size_t[string] claimedIdx;
    PlannedShim[] planned;

    string cmdExe = buildNormalizedPath(buildPath(environment.get("SystemRoot", `C:\Windows`), "System32", "cmd.exe"));

    foreach (d; dirs)
    {
        if (d.isShimDir || d.isSystemRoot)
            continue;
        if (opts.mode == ExtendMode.overflow && !d.isOverflowed && !d.isExtended)
            continue;

        auto bins = scanExecutablesInDir(d.expandedPath, opts.exeOnly, opts.noFilter);
        foreach (bin; bins)
        {
            if (auto baseHit = bin.lowerKey in baseShims)
            {
                duplicates ~= DuplicateEntry(bin.command, bin.fullPath, *baseHit, "base-shim");
                continue;
            }
            if (auto safeHit = bin.lowerKey in higherSafeBins)
            {
                duplicates ~= DuplicateEntry(bin.command, bin.fullPath, *safeHit, "higher-path");
                continue;
            }
            if (auto winIdx = bin.lowerKey in claimedIdx)
            {
                auto winner = &planned[*winIdx];
                winner.shadowedTargets ~= bin.fullPath;
                duplicates ~= DuplicateEntry(bin.command, bin.fullPath, winner.displayTarget, "overflow-duplicate");
                continue;
            }

            PlannedShim ps;
            ps.command = bin.command;
            ps.displayTarget = bin.fullPath;
            ps.sourcePath = d.expandedPath;
            ps.isScript = bin.isScript;
            if (bin.isScript)
            {
                ps.target = cmdExe;
                ps.args = format(`"/d" "/c" "%s"`, escapeKdl(bin.fullPath));
            }
            else
            {
                ps.target = bin.fullPath;
                ps.args = "";
            }
            claimedIdx[bin.lowerKey] = planned.length;
            planned ~= ps;
        }
    }

    return planned;
}

private void writeAtomicText(string path, string content)
{
    auto parent = dirName(path);
    if (!exists(parent))
        mkdirRecurse(parent);
    string tmp = path ~ ".tmp";
    write(tmp, content);
    rename(tmp, path);
}

private void deployWindowsStub(string stubPath, string destPath)
{
    if (exists(destPath))
        remove(destPath);
    version (Windows)
    {
        if (!CreateHardLinkW(toUTF16z(destPath), toUTF16z(stubPath), null))
            copy(stubPath, destPath);
    }
    else
    {
        copy(stubPath, destPath);
    }
}

/// Core reconcile engine: syncs `<shim-dir>\auto` from classified PATH + extended directories.
ExtendSyncReport syncAutoShimsWithInputs(
    PathEntry[] regEntries,
    string processPathRaw,
    string[] extendedDirs,
    ExtendSyncOptions opts,
    bool persistReport = true
)
{
    ExtendSyncReport rep;
    rep.baseShimDir = canonicalShimDir(opts.scope_, opts.shimDirOverride);
    rep.autoShimDir = canonicalAutoShimDir(opts.scope_, opts.shimDirOverride);
    rep.mode = (opts.mode == ExtendMode.all) ? "all" : "overflow";
    rep.threshold = opts.threshold;
    rep.extendedDirCount = extendedDirs.length;

    // 1. Ensure both base shim dir and `auto` subfolder are at positions 0 and 1 of PATH
    if (!opts.noPath && opts.shimDirOverride.length == 0)
    {
        rep.pathResult = ensureShimDirsAtTop(rep.baseShimDir, rep.autoShimDir, opts.scope_ == ShimScope.machine, opts.dryRun);
        if (!rep.pathResult.ok)
            rep.warnings ~= rep.pathResult.message;
    }
    else
    {
        rep.pathResult.ok = true;
        rep.pathResult.message = "PATH update skipped (--no-path or --dir override).";
        if (!opts.dryRun)
        {
            if (!exists(rep.baseShimDir)) mkdirRecurse(rep.baseShimDir);
            if (!exists(rep.autoShimDir)) mkdirRecurse(rep.autoShimDir);
        }
    }

    // 2. Classify PATH entries and detect overflow
    size_t combinedLen = 0;
    auto dirs = classifyPathEntries(
        regEntries, processPathRaw, extendedDirs, opts.threshold,
        rep.baseShimDir, rep.autoShimDir, combinedLen
    );
    rep.combinedPathLength = combinedLen;
    foreach (d; dirs)
    {
        if (d.isOverflowed && !d.isExtended && !d.isSystemRoot && !d.isShimDir)
            rep.overflowedDirCount++;
    }

    if (combinedLen > 4094 && opts.scope_ == ShimScope.user)
    {
        rep.warnings ~= format(
            "Combined Registry PATH is %d chars (> 4,094): without DevCentr.ExplorerPathFix, shell32 drops the entire User PATH. Run elevated with `--scope=machine` or install ExplorerPathFix so shims survive.",
            combinedLen
        );
    }

    // 3. Plan deduplicated auto-shims
    auto planned = planAutoShims(dirs, rep.baseShimDir, opts, rep.duplicates);
    rep.plannedCount = planned.length;

    string stubPath = "";
    if (!opts.dryRun && planned.length > 0)
    {
        stubPath = findDispatcherStub(opts.stubOverride);
        enforce(stubPath.length > 0,
            "Immutable Windows dispatcher stub 'osh-shim.exe' not found (SH-3). Build with `dub build -c osh-shim` or pass --stub=<path>.");
    }

    // 4. Reconcile planned shims into `<shim-dir>\auto`
    bool[string] plannedKeys;
    foreach (ps; planned)
    {
        string lowKey = ps.command.toLower();
        plannedKeys[lowKey] = true;

        string manifestPath = buildPath(rep.autoShimDir, ps.command ~ ".shim.kdl");
        string shimBin = buildPath(rep.autoShimDir, ps.command ~ ".exe");

        // SH-11 Ownership check
        if (exists(manifestPath))
        {
            auto existing = parseShimManifestFile(manifestPath);
            if (existing.owner.length > 0 && existing.owner != AUTO_OWNER && !opts.force)
            {
                rep.skippedForeign++;
                rep.duplicates ~= DuplicateEntry(ps.command, ps.displayTarget, existing.target, "foreign-auto-shim");
                continue;
            }
            // Fast unchanged check
            if (exists(shimBin) &&
                existing.target == ps.target &&
                existing.args == ps.args &&
                existing.sourcePath == ps.sourcePath &&
                existing.shadowedTargets == ps.shadowedTargets)
            {
                rep.unchanged++;
                continue;
            }
            rep.updated++;
        }
        else if (exists(shimBin) && !opts.force)
        {
            rep.skippedForeign++;
            rep.duplicates ~= DuplicateEntry(ps.command, ps.displayTarget, shimBin, "foreign-auto-shim");
            continue;
        }
        else
        {
            rep.created++;
        }

        if (!opts.dryRun)
        {
            ShimManifest m;
            m.command = ps.command;
            m.target = ps.target;
            m.owner = AUTO_OWNER;
            m.pkg = AUTO_PACKAGE;
            m.pkgVersion = "1.0.0";
            m.workingDir = "inherit";
            m.args = ps.args;
            m.sourcePath = ps.sourcePath;
            m.shadowedTargets = ps.shadowedTargets;

            // Compute SHA-256 of the real binary/script (fast for normal CLIs)
            try
            {
                auto targetBytes = cast(const(ubyte)[]) read(ps.target);
                m.sha256 = sha256Of(targetBytes).toHexString().toLower().idup;
            }
            catch (Exception) {}

            deployWindowsStub(stubPath, shimBin);
            writeAtomicText(manifestPath, formatShimManifest(m));
        }
    }

    // 5. Prune stale `owner="pathman-auto"` shims no longer in planned set (SH-12)
    if (exists(rep.autoShimDir) && isDir(rep.autoShimDir))
    {
        foreach (entry; dirEntries(rep.autoShimDir, "*.shim.kdl", SpanMode.shallow))
        {
            if (!entry.isFile) continue;
            auto existing = parseShimManifestFile(entry.name);
            if (existing.owner != AUTO_OWNER)
                continue;
            string lowKey = existing.command.toLower();
            if (lowKey !in plannedKeys)
            {
                rep.removed++;
                if (!opts.dryRun)
                {
                    if (exists(entry.name)) remove(entry.name);
                    if (existing.shimPath.length > 0 && exists(existing.shimPath))
                        remove(existing.shimPath);
                }
            }
        }
    }

    if (persistReport && !opts.dryRun && opts.shimDirOverride.length == 0)
    {
        try
        {
            writeAtomicText(lastSyncReportFile(), reportToJson(rep).toPrettyString() ~ "\n");
        }
        catch (Exception) {}
    }

    return rep;
}

ExtendSyncReport syncAutoShims(ExtendSyncOptions opts)
{
    auto regEntries = getGlobalPath();
    auto procPath = environment.get("PATH", "");
    auto extDirs = loadExtendedDirs();
    return syncAutoShimsWithInputs(regEntries, procPath, extDirs, opts, true);
}

size_t clearAutoShims(ShimScope scope_, string shimDirOverride = "", bool dryRun = false)
{
    string autoDir = canonicalAutoShimDir(scope_, shimDirOverride);
    if (!exists(autoDir) || !isDir(autoDir))
        return 0;

    size_t count = 0;
    foreach (entry; dirEntries(autoDir, "*.shim.kdl", SpanMode.shallow))
    {
        if (!entry.isFile) continue;
        auto existing = parseShimManifestFile(entry.name);
        if (existing.owner != AUTO_OWNER)
            continue;
        count++;
        if (!dryRun)
        {
            if (exists(entry.name)) remove(entry.name);
            if (existing.shimPath.length > 0 && exists(existing.shimPath))
                remove(existing.shimPath);
        }
    }
    return count;
}

/// Explicitly register a manual shim in the base `<shim-dir>` to override any duplicate in `auto\`.
string pinManualShim(
    string commandName,
    string targetExe,
    ShimScope scope_ = ShimScope.user,
    string shimDirOverride = "",
    string stubOverride = "",
    bool force = false
)
{
    string cmd = commandName.strip();
    if (cmd.toLower().endsWith(".exe") || cmd.toLower().endsWith(".cmd") || cmd.toLower().endsWith(".bat"))
        cmd = cmd[0 .. $ - 4];
    enforce(cmd.length > 0, "Command name is required.");

    string absTarget = buildNormalizedPath(absolutePath(targetExe));
    enforce(exists(absTarget) && isFile(absTarget), "Target executable does not exist: " ~ absTarget);

    string baseDir = canonicalShimDir(scope_, shimDirOverride);
    string autoDir = canonicalAutoShimDir(scope_, shimDirOverride);
    mkdirRecurse(baseDir);
    mkdirRecurse(autoDir);

    string manifestPath = buildPath(baseDir, cmd ~ ".shim.kdl");
    string shimBin = buildPath(baseDir, cmd ~ ".exe");

    if (exists(manifestPath))
    {
        auto existing = parseShimManifestFile(manifestPath);
        if (existing.owner != PIN_OWNER && !force)
            throw new Exception(format("Shim conflict (SH-11): '%s' is owned by '%s'. Pass --force to override.", cmd, existing.owner));
    }
    else if (exists(shimBin) && !force)
    {
        throw new Exception(format("Shim conflict (SH-11): untracked binary at '%s'. Pass --force to replace.", shimBin));
    }

    string stub = findDispatcherStub(stubOverride);
    enforce(stub.length > 0, "osh-shim.exe dispatcher stub not found (SH-3). Pass --stub=<path>.");

    ShimManifest m;
    m.command = cmd;
    m.target = absTarget;
    m.owner = PIN_OWNER;
    m.pkg = PIN_PACKAGE;
    m.pkgVersion = "1.0.0";
    m.workingDir = "inherit";
    auto targetBytes = cast(const(ubyte)[]) read(absTarget);
    m.sha256 = sha256Of(targetBytes).toHexString().toLower().idup;

    deployWindowsStub(stub, shimBin);
    writeAtomicText(manifestPath, formatShimManifest(m));

    if (shimDirOverride.length == 0)
        ensureShimDirsAtTop(baseDir, autoDir, scope_ == ShimScope.machine);

    return format("Pinned '%s' -> %s in %s", cmd, absTarget, baseDir);
}

/// Event-driven Win32 Registry watcher (SH-13) + lightweight directory mtime check for `auto\` sync.
void watchExtendLoop(ExtendSyncOptions opts, uint pollSeconds = 30)
{
    version (Windows)
    {
        writeln("Pathman Extend Watcher started (Ctrl+C to stop).");
        writefln("  Mode: %s | Overflow threshold: %d chars | Dir mtime poll: %ds",
            opts.mode == ExtendMode.all ? "all" : "overflow", opts.threshold, pollSeconds);

        auto initial = syncAutoShims(opts);
        writefln("  Initial sync: %d active shims (+%d created, ~%d updated, -%d removed, %d duplicates skipped)",
            initial.plannedCount, initial.created, initial.updated, initial.removed, initial.duplicates.length);

        long[string] lastDirMtimes;
        void snapshotMtimes()
        {
            lastDirMtimes = null;
            size_t unused;
            auto dirs = classifyPathEntries(
                getGlobalPath(), environment.get("PATH", ""), loadExtendedDirs(),
                opts.threshold, canonicalShimDir(opts.scope_, opts.shimDirOverride),
                canonicalAutoShimDir(opts.scope_, opts.shimDirOverride), unused
            );
            foreach (d; dirs)
            {
                if (d.isShimDir || d.isSystemRoot) continue;
                if (opts.mode == ExtendMode.overflow && !d.isOverflowed && !d.isExtended) continue;
                if (exists(d.expandedPath) && isDir(d.expandedPath))
                {
                    try { lastDirMtimes[d.normKey] = timeLastModified(d.expandedPath).stdTime; }
                    catch (Exception) {}
                }
            }
        }
        bool anyDirMtimeChanged()
        {
            foreach (k, prevTime; lastDirMtimes)
            {
                if (exists(k) && isDir(k))
                {
                    try
                    {
                        if (timeLastModified(k).stdTime != prevTime)
                            return true;
                    }
                    catch (Exception) {}
                }
            }
            return false;
        }
        snapshotMtimes();

        HKEY hUserKey = null;
        HKEY hSysKey = null;
        RegOpenKeyExW(HKEY_CURRENT_USER, REG_KEY_USER.toUTF16z, 0, KEY_NOTIFY, &hUserKey);
        RegOpenKeyExW(HKEY_LOCAL_MACHINE, REG_KEY_SYSTEM.toUTF16z, 0, KEY_NOTIFY, &hSysKey);
        scope(exit)
        {
            if (hUserKey !is null) RegCloseKey(hUserKey);
            if (hSysKey !is null) RegCloseKey(hSysKey);
        }

        HANDLE hUserEvent = CreateEventW(null, TRUE, FALSE, null);
        HANDLE hSysEvent = (hSysKey !is null) ? CreateEventW(null, TRUE, FALSE, null) : null;
        scope(exit)
        {
            if (hUserEvent !is null) CloseHandle(hUserEvent);
            if (hSysEvent !is null) CloseHandle(hSysEvent);
        }

        enum DWORD REG_NOTIFY_LAST_SET = 0x00000004;
        DWORD waitMs = (pollSeconds == 0) ? INFINITE : (pollSeconds * 1000);

        while (true)
        {
            HANDLE[2] events;
            DWORD nEvents = 0;
            if (hUserKey !is null && hUserEvent !is null)
            {
                ResetEvent(hUserEvent);
                if (RegNotifyChangeKeyValue(hUserKey, FALSE, REG_NOTIFY_LAST_SET, hUserEvent, TRUE) == ERROR_SUCCESS)
                    events[nEvents++] = hUserEvent;
            }
            if (hSysKey !is null && hSysEvent !is null)
            {
                ResetEvent(hSysEvent);
                if (RegNotifyChangeKeyValue(hSysKey, FALSE, REG_NOTIFY_LAST_SET, hSysEvent, TRUE) == ERROR_SUCCESS)
                    events[nEvents++] = hSysEvent;
            }

            if (nEvents == 0)
            {
                Sleep(waitMs == INFINITE ? 30_000 : waitMs);
            }
            else
            {
                DWORD wr = WaitForMultipleObjects(nEvents, events.ptr, FALSE, waitMs);
                if (wr == WAIT_TIMEOUT)
                {
                    if (!anyDirMtimeChanged())
                        continue;
                }
                else
                {
                    // Debounce rapid installer multi-key writes
                    Sleep(500);
                }
            }

            auto rep = syncAutoShims(opts);
            snapshotMtimes();
            if (rep.created > 0 || rep.updated > 0 || rep.removed > 0 || rep.pathResult.changed)
            {
                writefln("[sync] %d active shims (+%d created, ~%d updated, -%d removed, %d duplicates)",
                    rep.plannedCount, rep.created, rep.updated, rep.removed, rep.duplicates.length);
            }
        }
    }
    else
    {
        writeln("pathman extend watch is Windows-only.");
    }
}

JSONValue reportToJson(const ref ExtendSyncReport rep)
{
    JSONValue root = JSONValue.emptyObject;
    root["baseShimDir"] = rep.baseShimDir;
    root["autoShimDir"] = rep.autoShimDir;
    root["mode"] = rep.mode;
    root["threshold"] = cast(long) rep.threshold;
    root["combinedPathLength"] = cast(long) rep.combinedPathLength;
    root["overflowedDirCount"] = cast(long) rep.overflowedDirCount;
    root["extendedDirCount"] = cast(long) rep.extendedDirCount;
    root["plannedCount"] = cast(long) rep.plannedCount;
    root["created"] = cast(long) rep.created;
    root["updated"] = cast(long) rep.updated;
    root["unchanged"] = cast(long) rep.unchanged;
    root["removed"] = cast(long) rep.removed;
    root["skippedForeign"] = cast(long) rep.skippedForeign;
    root["pathUpdated"] = rep.pathResult.changed;
    root["pathMessage"] = rep.pathResult.message;

    JSONValue[] dups;
    foreach (d; rep.duplicates)
    {
        JSONValue o = JSONValue.emptyObject;
        o["command"] = d.command;
        o["skippedPath"] = d.skippedPath;
        o["winnerPath"] = d.winnerPath;
        o["reason"] = d.reason;
        dups ~= o;
    }
    root["duplicates"] = JSONValue(dups);

    JSONValue[] warns;
    foreach (w; rep.warnings)
        warns ~= JSONValue(w);
    root["warnings"] = JSONValue(warns);
    return root;
}

/// Count active auto-imported shims in `<shim-dir>\auto`.
size_t countAutoShims(ShimScope scope_ = ShimScope.user, string shimDirOverride = "")
{
    string autoDir = canonicalAutoShimDir(scope_, shimDirOverride);
    if (!exists(autoDir) || !isDir(autoDir))
        return 0;
    size_t n = 0;
    foreach (entry; dirEntries(autoDir, "*.shim.kdl", SpanMode.shallow))
    {
        if (entry.isFile) n++;
    }
    return n;
}

/// Emit opt-in TTY-safe shell integration for shim-aware `which` without hooking System32\where.exe.
string renderShellHook(string shellName) pure @safe
{
    auto s = shellName.strip().toLower();
    if (s == "pwsh" || s == "powershell" || s == "ps")
    {
        return q"HOOK
# Pathman shim-aware `which` hook for PowerShell (zero DLL injection; preserves piped scripts)
function which {
    param(
        [Parameter(Mandatory=$true, Position=0)][string]$Command,
        [switch]$All,
        [switch]$Resolve
    )
    $argsList = @('which', $Command)
    if ($All) { $argsList += '--all' }
    if ($Resolve -or [Console]::IsOutputRedirected) { $argsList += '--resolve' }
    & pathman @argsList
}
HOOK";
    }
    if (s == "nushell" || s == "nu")
    {
        return q"HOOK
# Pathman shim-aware `which` helper for Nushell (zero DLL injection)
def --wrapped pwhich [cmd: string, ...rest: string] {
    ^pathman which $cmd ...$rest
}
HOOK";
    }
    if (s == "bash" || s == "zsh" || s == "sh")
    {
        return q"HOOK
# Pathman shim-aware `which` hook for Git Bash / POSIX shells (TTY-aware, pipe-safe)
which() {
    if [ -t 1 ]; then
        pathman which "$@"
    else
        pathman which --resolve "$@"
    fi
}
HOOK";
    }
    return "Unsupported shell '" ~ shellName ~ "'. Supported: pwsh, bash, nushell.";
}

unittest
{
    import std.file : rmdirRecurse, tempDir;

    // 1. Junk filter checks
    assert(isJunkExecutableName("unins000"));
    assert(isJunkExecutableName("uninstall"));
    assert(isJunkExecutableName("setup"));
    assert(isJunkExecutableName("vc_redist.x64"));
    assert(!isJunkExecutableName("rg"));
    assert(!isJunkExecutableName("node"));
    assert(!isJunkExecutableName("python3.12"));

    // 2. Manifest round-trip with source-path & shadowed-target
    ShimManifest m;
    m.command = "rg";
    m.target = `C:\Tools\rg\rg.exe`;
    m.owner = AUTO_OWNER;
    m.pkg = AUTO_PACKAGE;
    m.pkgVersion = "1.0.0";
    m.sourcePath = `C:\Tools\rg`;
    m.shadowedTargets = [`D:\Older\rg.exe`];
    auto kdl = formatShimManifest(m);
    auto parsed = parseShimManifestText(kdl);
    assert(parsed.command == "rg");
    assert(parsed.target == `C:\Tools\rg\rg.exe`);
    assert(parsed.owner == AUTO_OWNER);
    assert(parsed.sourcePath == `C:\Tools\rg`);
    assert(parsed.shadowedTargets.length == 1 && parsed.shadowedTargets[0] == `D:\Older\rg.exe`);

    // 3. Sandbox overflow classification + precedence-preserving duplicate handling + pruning
    auto root = buildPath(tempDir(), "pathman-extend-ut");
    if (exists(root)) rmdirRecurse(root);
    auto shimBase = buildPath(root, "shims");
    auto safeDir = buildPath(root, "safe-bin");
    auto overDir1 = buildPath(root, "overflow-1");
    auto overDir2 = buildPath(root, "overflow-2");
    auto fakeStub = buildPath(root, "osh-shim-stub.exe");
    mkdirRecurse(shimBase);
    mkdirRecurse(safeDir);
    mkdirRecurse(overDir1);
    mkdirRecurse(overDir2);
    scope(exit) if (exists(root)) rmdirRecurse(root);

    write(fakeStub, "MZ-FAKE-STUB");
    write(buildPath(shimBase, "pinned.exe"), "MZ-PIN");
    write(buildPath(safeDir, "shared.exe"), "MZ-SAFE");
    write(buildPath(overDir1, "shared.exe"), "MZ-OVER1-SHADOW");
    write(buildPath(overDir1, "pinned.exe"), "MZ-OVER1-PINNED");
    write(buildPath(overDir1, "alpha.exe"), "MZ-ALPHA1");
    write(buildPath(overDir1, "unins000.exe"), "MZ-JUNK");
    write(buildPath(overDir2, "alpha.exe"), "MZ-ALPHA2");
    write(buildPath(overDir2, "beta.exe"), "MZ-BETA");

    // Put safeDir before threshold (threshold=120), overDir1 & overDir2 past threshold
    auto regEntries = [
        PathEntry(safeDir, false),
        PathEntry(buildPath(root, "padding-directory-name-to-push-cumulative-length-past-threshold"), false),
        PathEntry(overDir1, false),
        PathEntry(overDir2, false),
    ];

    ExtendSyncOptions opts;
    opts.mode = ExtendMode.overflow;
    opts.threshold = safeDir.length + 10;
    opts.shimDirOverride = shimBase;
    opts.stubOverride = fakeStub;
    opts.noPath = true;

    auto rep = syncAutoShimsWithInputs(regEntries, safeDir, [], opts, false);
    assert(rep.created == 2); // alpha (from overDir1) + beta (from overDir2)
    assert(exists(buildPath(shimBase, "auto", "alpha.exe")));
    assert(exists(buildPath(shimBase, "auto", "beta.exe")));
    assert(!exists(buildPath(shimBase, "auto", "shared.exe")));   // blocked by higher-path guard
    assert(!exists(buildPath(shimBase, "auto", "pinned.exe")));   // blocked by base-shim guard
    assert(!exists(buildPath(shimBase, "auto", "unins000.exe"))); // blocked by junk filter

    auto alphaManifest = parseShimManifestFile(buildPath(shimBase, "auto", "alpha.shim.kdl"));
    assert(alphaManifest.target == buildNormalizedPath(buildPath(overDir1, "alpha.exe")));
    assert(alphaManifest.shadowedTargets.length == 1);
    assert(alphaManifest.shadowedTargets[0] == buildNormalizedPath(buildPath(overDir2, "alpha.exe")));

    // Idempotent second sync: 0 created, 0 updated, 2 unchanged
    auto rep2 = syncAutoShimsWithInputs(regEntries, safeDir, [], opts, false);
    assert(rep2.created == 0 && rep2.updated == 0 && rep2.unchanged == 2 && rep2.removed == 0);

    // Removing beta.exe from overDir2 prunes beta from auto\
    remove(buildPath(overDir2, "beta.exe"));
    auto rep3 = syncAutoShimsWithInputs(regEntries, safeDir, [], opts, false);
    assert(rep3.removed == 1);
    assert(!exists(buildPath(shimBase, "auto", "beta.exe")));
    assert(!exists(buildPath(shimBase, "auto", "beta.shim.kdl")));
}
