module pathman.registry;

import core.sys.windows.windows;
import std.algorithm : canFind, filter, map;
import std.array : array, join, split;
import std.file : exists, mkdirRecurse;
import std.path : absolutePath, buildNormalizedPath;
import std.string : strip, toLower;
import std.utf : toUTF16, toUTF16z, toUTF8;

enum REG_KEY_USER = `Environment`;
enum REG_KEY_SYSTEM = `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`;

private enum DWORD REG_SZ_KIND = 1;
private enum DWORD REG_EXPAND_SZ_KIND = 2;

struct PathEntry {
    string path;
    bool isSystem;
}

struct RawRegistryPath {
    string value;
    DWORD regType = REG_EXPAND_SZ_KIND;
    bool existed;
}

string expandEnvStrings(string input) {
    if (input.length == 0) return "";
    auto wInput = input.toUTF16z;
    DWORD needed = ExpandEnvironmentStringsW(wInput, null, 0);
    if (needed == 0) return input;

    auto buffer = new wchar[needed + 1];
    DWORD written = ExpandEnvironmentStringsW(wInput, buffer.ptr, cast(DWORD) buffer.length);
    if (written == 0) return input;

    size_t len = written;
    while (len > 0 && buffer[len - 1] == 0) len--;
    return buffer[0 .. len].toUTF8;
}

/// Normalize a Windows PATH segment (expands %VARS%, normalizes slashes, strips trailing slash, lowercases).
string normalizePathKey(string raw) {
    auto s = raw.strip();
    if (!s.length) return "";
    auto expanded = expandEnvStrings(s).strip();
    auto norm = buildNormalizedPath(expanded);
    while (norm.length > 3 && (norm[$ - 1] == '\\' || norm[$ - 1] == '/'))
        norm = norm[0 .. $ - 1];
    return norm.toLower();
}

RawRegistryPath readRawRegistryPath(bool isSystem) {
    RawRegistryPath res;
    HKEY root = isSystem ? HKEY_LOCAL_MACHINE : HKEY_CURRENT_USER;
    string keyPath = isSystem ? REG_KEY_SYSTEM : REG_KEY_USER;

    HKEY hKey;
    if (RegOpenKeyExW(root, keyPath.toUTF16z, 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return res;
    }
    scope(exit) RegCloseKey(hKey);

    DWORD type = REG_EXPAND_SZ_KIND;
    DWORD size = 0;
    if (RegQueryValueExW(hKey, "Path".toUTF16z, null, &type, null, &size) != ERROR_SUCCESS || size == 0) {
        return res;
    }

    auto buffer = new wchar[(size / wchar.sizeof) + 2];
    DWORD readBytes = cast(DWORD)(buffer.length * wchar.sizeof);
    if (RegQueryValueExW(hKey, "Path".toUTF16z, null, &type, cast(LPBYTE) buffer.ptr, &readBytes) != ERROR_SUCCESS) {
        return res;
    }

    size_t len = readBytes / wchar.sizeof;
    while (len > 0 && buffer[len - 1] == '\0') len--;

    res.value = buffer[0 .. len].toUTF8;
    res.regType = (type == REG_SZ_KIND || type == REG_EXPAND_SZ_KIND) ? type : REG_EXPAND_SZ_KIND;
    res.existed = true;
    return res;
}

string readRegistryValue(HKEY root, string keyPath, string valueName) {
    HKEY hKey;
    if (RegOpenKeyExW(root, keyPath.toUTF16z, 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return "";
    }
    scope(exit) RegCloseKey(hKey);

    DWORD type = 0;
    DWORD size = 0;
    if (RegQueryValueExW(hKey, valueName.toUTF16z, null, &type, null, &size) != ERROR_SUCCESS || size == 0) {
        return "";
    }

    auto buffer = new wchar[(size / wchar.sizeof) + 2];
    DWORD readBytes = cast(DWORD)(buffer.length * wchar.sizeof);
    if (RegQueryValueExW(hKey, valueName.toUTF16z, null, &type, cast(LPBYTE) buffer.ptr, &readBytes) != ERROR_SUCCESS) {
        return "";
    }

    size_t len = readBytes / wchar.sizeof;
    while (len > 0 && buffer[len - 1] == '\0') len--;

    return buffer[0 .. len].toUTF8;
}

bool writeRegistryValue(HKEY root, string keyPath, string valueName, string value, bool expand = true) {
    return writeRegistryValueTyped(root, keyPath, valueName, value, expand ? REG_EXPAND_SZ_KIND : REG_SZ_KIND);
}

bool writeRegistryValueTyped(HKEY root, string keyPath, string valueName, string value, DWORD regType) {
    HKEY hKey;
    if (RegOpenKeyExW(root, keyPath.toUTF16z, 0, KEY_SET_VALUE, &hKey) != ERROR_SUCCESS) {
        return false;
    }
    scope(exit) RegCloseKey(hKey);

    DWORD targetType = (regType == REG_SZ_KIND || regType == REG_EXPAND_SZ_KIND) ? regType : REG_EXPAND_SZ_KIND;
    auto wValue = toUTF16(value) ~ cast(wchar) 0;
    DWORD byteSize = cast(DWORD)(wValue.length * wchar.sizeof);

    if (RegSetValueExW(hKey, valueName.toUTF16z, 0, targetType, cast(const(BYTE)*) wValue.ptr, byteSize) != ERROR_SUCCESS) {
        return false;
    }

    // Broadcast Unicode WM_SETTINGCHANGE so Explorer and new shells observe updated Environment
    DWORD msgRes = 0;
    SendMessageTimeoutW(
        HWND_BROADCAST,
        WM_SETTINGCHANGE,
        0,
        cast(LPARAM) toUTF16z("Environment"),
        SMTO_ABORTIFHUNG,
        5000,
        &msgRes
    );

    return true;
}

bool writeScopePath(bool isSystem, string[] parts, DWORD regType = REG_EXPAND_SZ_KIND) {
    HKEY root = isSystem ? HKEY_LOCAL_MACHINE : HKEY_CURRENT_USER;
    string keyPath = isSystem ? REG_KEY_SYSTEM : REG_KEY_USER;
    return writeRegistryValueTyped(root, keyPath, "Path", parts.join(";"), regType);
}

string[] splitPathSegments(string raw) {
    return raw.split(";").map!(p => p.strip()).filter!(p => p.length > 0).array;
}

PathEntry[] getGlobalPath() {
    auto sRaw = readRawRegistryPath(true);
    auto uRaw = readRawRegistryPath(false);

    PathEntry[] entries;
    foreach (p; splitPathSegments(sRaw.value)) {
        entries ~= PathEntry(p, true);
    }
    foreach (p; splitPathSegments(uRaw.value)) {
        entries ~= PathEntry(p, false);
    }
    return entries;
}

/// Only writes a scope's Registry key when its value actually changed (so User edits never require elevation).
bool setGlobalPath(PathEntry[] entries) {
    auto oldSys = readRawRegistryPath(true);
    auto oldUsr = readRawRegistryPath(false);

    string sPath = entries.filter!(e => e.isSystem).map!(e => e.path).join(";");
    string uPath = entries.filter!(e => !e.isSystem).map!(e => e.path).join(";");

    bool ok = true;
    if (sPath != oldSys.value) {
        ok = ok && writeRegistryValueTyped(HKEY_LOCAL_MACHINE, REG_KEY_SYSTEM, "Path", sPath, oldSys.regType);
    }
    if (uPath != oldUsr.value) {
        ok = ok && writeRegistryValueTyped(HKEY_CURRENT_USER, REG_KEY_USER, "Path", uPath, oldUsr.regType);
    }
    return ok;
}

/// Count how many times `dir` appears in the given scope's Registry PATH.
size_t countDirInScopePath(string dir, bool isSystem) {
    auto raw = readRawRegistryPath(isSystem);
    auto want = normalizePathKey(dir);
    size_t hits = 0;
    foreach (part; splitPathSegments(raw.value)) {
        if (normalizePathKey(part) == want)
            hits++;
    }
    return hits;
}

/// Return the 0-based index of `dir` in the given scope's Registry PATH, or -1 if absent.
ptrdiff_t indexOfDirInScopePath(string dir, bool isSystem) {
    auto raw = readRawRegistryPath(isSystem);
    auto want = normalizePathKey(dir);
    foreach (i, part; splitPathSegments(raw.value)) {
        if (normalizePathKey(part) == want)
            return cast(ptrdiff_t) i;
    }
    return -1;
}

/// Pure helper: place `topEntries` at indices 0..N-1 of `existing`, removing any lower duplicates.
string[] promoteToFront(string[] existing, string[] topEntries, string[] topKeys) pure nothrow @safe {
    // Callers pass normalized keys matching `existing` via a parallel array when pure;
    // see `promoteSegmentsToFront` for the Windows-normalized entry point.
    string[] rest;
    foreach (i, p; existing) {
        bool isTop = false;
        foreach (k; topKeys) {
            if (p == k) { isTop = true; break; }
        }
        if (!isTop) rest ~= p;
    }
    return topEntries ~ rest;
}

string[] promoteSegmentsToFront(string[] existing, string[] topEntries, string[] topKeys) {
    string[] rest;
    foreach (p; existing) {
        auto key = normalizePathKey(p);
        if (!topKeys.canFind(key))
            rest ~= p;
    }
    return topEntries ~ rest;
}

private string preferredShimRegEntry(string absDir, bool isSystem, DWORD regType) {
    if (regType == REG_EXPAND_SZ_KIND) {
        if (isSystem) {
            if (normalizePathKey(absDir) == normalizePathKey(`%ProgramData%\osh\bin`))
                return `%ProgramData%\osh\bin`;
            if (normalizePathKey(absDir) == normalizePathKey(`%ProgramData%\osh\bin\auto`))
                return `%ProgramData%\osh\bin\auto`;
        } else {
            if (normalizePathKey(absDir) == normalizePathKey(`%USERPROFILE%\.local\bin`))
                return `%USERPROFILE%\.local\bin`;
            if (normalizePathKey(absDir) == normalizePathKey(`%USERPROFILE%\.local\bin\auto`))
                return `%USERPROFILE%\.local\bin\auto`;
        }
    }
    return absDir;
}

struct EnsureTopResult {
    bool ok;
    bool changed;
    string[] topEntries;
    string message;
}

/// Ensure BOTH the base shim folder and its `auto` subfolder exist on disk and sit at
/// positions 0 and 1 (highest priority) of the scope's Registry PATH (SH-1, SH-17).
EnsureTopResult ensureShimDirsAtTop(string baseDir, string autoDir, bool isSystem, bool dryRun = false) {
    EnsureTopResult res;
    auto absBase = buildNormalizedPath(absolutePath(baseDir));
    auto absAuto = buildNormalizedPath(absolutePath(autoDir));

    if (!dryRun) {
        if (!exists(absBase)) mkdirRecurse(absBase);
        if (!exists(absAuto)) mkdirRecurse(absAuto);
    }

    auto raw = readRawRegistryPath(isSystem);
    auto parts = splitPathSegments(raw.value);

    string baseEntry = preferredShimRegEntry(absBase, isSystem, raw.regType);
    string autoEntry = preferredShimRegEntry(absAuto, isSystem, raw.regType);
    string baseKey = normalizePathKey(absBase);
    string autoKey = normalizePathKey(absAuto);
    res.topEntries = [baseEntry, autoEntry];

    bool alreadyTop = (parts.length >= 2 &&
        normalizePathKey(parts[0]) == baseKey &&
        normalizePathKey(parts[1]) == autoKey);
    if (alreadyTop) {
        foreach (p; parts[2 .. $]) {
            auto k = normalizePathKey(p);
            if (k == baseKey || k == autoKey) {
                alreadyTop = false;
                break;
            }
        }
    }

    if (alreadyTop) {
        res.ok = true;
        res.changed = false;
        res.message = "Already at top of " ~ (isSystem ? "Machine" : "User") ~ " PATH: " ~ baseEntry ~ ";" ~ autoEntry;
        return res;
    }

    ptrdiff_t prevBaseIdx = -1;
    ptrdiff_t prevAutoIdx = -1;
    size_t baseCount = 0;
    size_t autoCount = 0;
    foreach (i, p; parts) {
        auto k = normalizePathKey(p);
        if (k == baseKey) { if (prevBaseIdx == -1) prevBaseIdx = cast(ptrdiff_t) i; baseCount++; }
        if (k == autoKey) { if (prevAutoIdx == -1) prevAutoIdx = cast(ptrdiff_t) i; autoCount++; }
    }
    bool wasUnprioritized = (baseCount > 0 || autoCount > 0);

    auto updated = promoteSegmentsToFront(parts, [baseEntry, autoEntry], [baseKey, autoKey]);
    res.changed = true;
    import std.format : format;
    string scopeLabel = isSystem ? "Machine" : "User";
    if (dryRun) {
        res.ok = true;
        res.message = wasUnprioritized
            ? format("[dry-run] Detected unprioritized %s shim PATH (base idx=%d, auto idx=%d); would promote to indices 0 and 1: %s;%s",
                scopeLabel, prevBaseIdx, prevAutoIdx, baseEntry, autoEntry)
            : format("[dry-run] Would place at top of %s PATH: %s;%s", scopeLabel, baseEntry, autoEntry);
        return res;
    }

    res.ok = writeScopePath(isSystem, updated, raw.regType);
    if (res.ok) {
        res.message = wasUnprioritized
            ? format("Detected unprioritized %s shim PATH (base idx=%d, auto idx=%d); corrected to top of %s PATH (indices 0 and 1): %s;%s",
                scopeLabel, prevBaseIdx, prevAutoIdx, scopeLabel, baseEntry, autoEntry)
            : format("Placed at top of %s PATH: %s;%s", scopeLabel, baseEntry, autoEntry);
    } else {
        res.message = "Error: Failed to update " ~ scopeLabel ~ " PATH in Registry (elevation may be required).";
    }
    return res;
}

bool requiresElevation(PathEntry[] current, size_t oldIdx, size_t newIdx) {
    if (oldIdx >= current.length || newIdx >= current.length) return false;
    size_t sysCount = current.filter!(e => e.isSystem).array.length;
    return current[oldIdx].isSystem || current[newIdx].isSystem || (newIdx < sysCount);
}

unittest {
    auto outParts = promoteSegmentsToFront(
        [`C:\Tools`, `C:\Users\demo\.local\bin`, `C:\Other`, `C:\Users\demo\.local\bin\auto\`],
        [`%USERPROFILE%\.local\bin`, `%USERPROFILE%\.local\bin\auto`],
        [normalizePathKey(`C:\Users\demo\.local\bin`), normalizePathKey(`C:\Users\demo\.local\bin\auto`)]
    );
    assert(outParts.length == 4);
    assert(outParts[0] == `%USERPROFILE%\.local\bin`);
    assert(outParts[1] == `%USERPROFILE%\.local\bin\auto`);
    assert(outParts[2] == `C:\Tools`);
    assert(outParts[3] == `C:\Other`);
}
