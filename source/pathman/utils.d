module pathman.utils;

/// Product version. Single source of truth is the root VERSION file (skill version-source).
/// Evaluated inside `pathman` (via a function, not `enum`) so downstream packages that also
/// put their own `VERSION` file on `stringImportPaths` (e.g. `app-essentials`) cannot shadow it.
private immutable string _pathmanVersionLiteral = import("VERSION").strip;
string PATHMAN_VERSION() @safe pure nothrow @nogc { return _pathmanVersionLiteral; }

unittest
{
    import std.algorithm : all, canFind;
    import std.ascii : isDigit;
    // VERSION must be a bare SemVer with no "v" prefix and no trailing whitespace.
    assert(PATHMAN_VERSION.length >= 5);
    assert(PATHMAN_VERSION.all!(c => c.isDigit || c == '.' || c == '-' || (c >= 'a' && c <= 'z')));
    assert(PATHMAN_VERSION.canFind('.'));
}

import core.sys.windows.windows;
import pathman.registry;
import pathman.shims;
import kdl;
import std.algorithm : canFind;
import std.array : split;
import std.file : exists, isDir, isFile, readText;
import std.path : buildNormalizedPath, buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : strip, toLower;
import std.utf : toUTF16z, toUTF8;

struct CommandMatch {
    string filePath;
    size_t priority;
    bool isSystem;
    bool isExtended;
    bool truncated;        // True if its directory is omitted from live process PATH
    bool isShim;
    string shimTarget;     // Dereferenced real target from .shim.kdl
    string shimOwner;
    string shimPackage;
    string shimSourcePath;
    string[] shadowedTargets;
}

struct Profile {
    string name;
    string queryCommand;
    string description;
    string runAdvice;
}

string expandEnvironmentStrings(string input) {
    return expandEnvStrings(input);
}

Profile[] loadProfiles() {
    if (!exists("profiles.kdl")) return [];

    try {
        string content = readText("profiles.kdl");
        KdlDocument root = parseKdl(content);
        Profile[] profiles;

        string childStr(const ref KdlNode n, string key) {
            auto c = n.child(key);
            if (c !is null && c.arguments.length > 0 && c.arguments[0].kind == KdlValueKind.string_)
                return c.arguments[0].asString;
            return "";
        }

        foreach (profilesNode; root.nodes) {
            if (profilesNode.name == "profiles") {
                foreach (pNode; profilesNode.children) {
                    if (pNode.name == "profile") {
                        Profile p;
                        if (pNode.arguments.length > 0 && pNode.arguments[0].kind == KdlValueKind.string_)
                            p.name = pNode.arguments[0].asString;

                        p.queryCommand = childStr(pNode, "query_command");
                        p.description = childStr(pNode, "description");
                        p.runAdvice = childStr(pNode, "run_advice");

                        profiles ~= p;
                    }
                }
            }
        }
        return profiles;
    } catch (Exception e) {
        writeln("Note: Using default behavior (profiles.kdl not found or invalid: ", e.msg, ")");
        return [];
    }
}

/// Shim-aware command lookup across Machine Registry PATH, User Registry PATH, and extended dirs.
CommandMatch[] findCommand(string cmd) {
    auto entries = getGlobalPath();
    auto extDirs = loadExtendedDirs();
    auto procPath = environment.get("PATH", "");

    bool[string] procSet;
    foreach (seg; splitPathSegments(procPath)) {
        auto k = normalizePathKey(seg);
        if (k.length) procSet[k] = true;
    }

    CommandMatch[] matches;
    string[] extensions = ["", ".exe", ".com", ".cmd", ".bat", ".ps1"];
    bool[string] seenDirs;

    void probeDir(string rawDir, size_t priority, bool isSystem, bool isExtended) {
        string expandedDir = expandEnvStrings(rawDir).strip();
        string normKey = normalizePathKey(rawDir);
        if (!normKey.length || (normKey in seenDirs)) return;
        seenDirs[normKey] = true;

        if (!exists(expandedDir) || !isDir(expandedDir)) return;

        foreach (ext; extensions) {
            string fullPath = buildNormalizedPath(buildPath(expandedDir, cmd ~ ext));
            if (exists(fullPath) && isFile(fullPath)) {
                CommandMatch m;
                m.filePath = fullPath;
                m.priority = priority;
                m.isSystem = isSystem;
                m.isExtended = isExtended;
                m.truncated = (normKey !in procSet);

                ShimManifest sm;
                if (tryReadShimManifestForExe(fullPath, sm)) {
                    m.isShim = true;
                    m.shimTarget = effectiveRealTarget(sm);
                    m.shimOwner = sm.owner;
                    m.shimPackage = sm.pkg;
                    m.shimSourcePath = sm.sourcePath;
                    m.shadowedTargets = sm.shadowedTargets;
                }

                matches ~= m;
                break;
            }
        }
    }

    foreach (i, entry; entries) {
        probeDir(entry.path, i + 1, entry.isSystem, false);
    }

    size_t nextPrio = entries.length + 1;
    foreach (extDir; extDirs) {
        probeDir(extDir, nextPrio++, false, true);
    }

    return matches;
}
