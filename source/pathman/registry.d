module pathman.registry;

import core.sys.windows.windows;
import core.sys.windows.regstr;
import std.string : toStringz, strip;
import std.utf : toUTF16z, toUTF8;
import std.array : split, join;
import std.algorithm.iteration : map, filter;
import std.algorithm.searching : count, canFind;
import std.range : walkLength;
import std.conv : to;

enum REG_KEY_USER = `Environment`;
enum REG_KEY_SYSTEM = `SYSTEM\CurrentControlSet\Control\Session Manager\Environment`;

struct PathEntry {
    string path;
    bool isSystem;
}

string readRegistryValue(HKEY root, string keyPath, string valueName) {
    HKEY hKey;
    if (RegOpenKeyExW(root, keyPath.toUTF16z, 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return "";
    }
    scope(exit) RegCloseKey(hKey);

    DWORD type;
    DWORD size;
    if (RegQueryValueExW(hKey, valueName.toUTF16z, null, &type, null, &size) != ERROR_SUCCESS) {
        return "";
    }

    wchar[] buffer = new wchar[size / 2];
    if (RegQueryValueExW(hKey, valueName.toUTF16z, null, &type, cast(LPBYTE)buffer.ptr, &size) != ERROR_SUCCESS) {
        return "";
    }

    // Convert to slice and handle null terminator
    size_t len = size / 2;
    if (len > 0 && buffer[len - 1] == '\0') len--;
    
    return buffer[0..len].toUTF8;
}

bool writeRegistryValue(HKEY root, string keyPath, string valueName, string value, bool expand = true) {
    HKEY hKey;
    if (RegOpenKeyExW(root, keyPath.toUTF16z, 0, KEY_WRITE, &hKey) != ERROR_SUCCESS) {
        return false;
    }
    scope(exit) RegCloseKey(hKey);

    DWORD type = expand ? REG_EXPAND_SZ : REG_SZ;
    auto wValue = value.toUTF16z;
    DWORD size = cast(DWORD)((value.length + 1) * 2); // Approximation, better to get actual wstring length

    if (RegSetValueExW(hKey, valueName.toUTF16z, 0, type, cast(const(BYTE)*)wValue, size) != ERROR_SUCCESS) {
        return false;
    }

    // Notify system of environment change
    SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, cast(LPARAM)toStringz("Environment"), SMTO_ABORTIFHUNG, 5000, null);

    return true;
}

PathEntry[] getGlobalPath() {
    string uPathStr = readRegistryValue(HKEY_CURRENT_USER, REG_KEY_USER, "Path");
    string sPathStr = readRegistryValue(HKEY_LOCAL_MACHINE, REG_KEY_SYSTEM, "Path");

    PathEntry[] entries;
    
    foreach (p; sPathStr.split(";")) {
        if (p.strip.length > 0) entries ~= PathEntry(p.strip, true);
    }
    
    foreach (p; uPathStr.split(";")) {
        if (p.strip.length > 0) entries ~= PathEntry(p.strip, false);
    }
    
    return entries;
}

bool setGlobalPath(PathEntry[] entries) {
    string sPath = entries.filter!(e => e.isSystem).map!(e => e.path).join(";");
    string uPath = entries.filter!(e => !e.isSystem).map!(e => e.path).join(";");

    bool s1 = writeRegistryValue(HKEY_LOCAL_MACHINE, REG_KEY_SYSTEM, "Path", sPath, true);
    bool s2 = writeRegistryValue(HKEY_CURRENT_USER, REG_KEY_USER, "Path", uPath, true);

    return s1 && s2;
}

bool requiresElevation(PathEntry[] current, size_t oldIdx, size_t newIdx) {
    if (oldIdx >= current.length || newIdx >= current.length) return false;
    
    // Count current system entries
    size_t sysCount = current.filter!(e => e.isSystem).count;
    
    return current[oldIdx].isSystem || current[newIdx].isSystem || (newIdx < sysCount);
}
