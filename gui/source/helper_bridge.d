/// Standalone Pathman GUI integration with the Explorer PATH Fix helper and with
/// DevCentr's helper management view.
///
/// Pathman is a standalone app, so it can install/enable the Explorer PATH Fix
/// helper on the user's behalf (the same steps DevCentr's Helpers page runs), and
/// it can hand off to DevCentr through the devcentr:// deep-link scheme.
module pathman_gui.helper_bridge;

import std.file : exists, isDir, dirEntries, SpanMode;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : strip, indexOf;

/// Deep link that opens DevCentr (Vibrato) on Helpers, focused on Explorer PATH Fix.
/// DevCentr parses devcentr://helpers/<helper-id> (and vibrato://helpers/<helper-id>)
/// from its command line; Windows delivers it as %1 once the scheme is registered.
enum devcentrHelperDeepLink = "devcentr://helpers/explorer-path-fix";
enum explorerPathFixHelperId = "explorer-path-fix";

struct ExplorerFixStatus
{
    bool cliFound;
    string exePath;
    bool statusRead;
    bool hookActive;
    bool logonTaskInstalled;
    bool hookDllPresent;
    string setupState;
    string compatVerdict;
}

private bool isFileSafe(string p) @trusted
{
    try return p.length > 0 && exists(p) && !isDir(p);
    catch (Exception) return false;
}

private string[] pathDirs() @trusted
{
    import std.algorithm : splitter;
    string[] out_;
    foreach (d; splitter(environment.get("PATH", ""), ';'))
        if (d.length) out_ ~= d;
    return out_;
}

/// Locate explorer-path-fix.exe: PATH, then the per-user DevCentr install folder
/// (newest versioned subfolder), then next to this executable.
string resolveExplorerPathFixExe() @trusted
{
    foreach (d; pathDirs())
    {
        auto p = buildPath(d, "explorer-path-fix.exe");
        if (isFileSafe(p)) return p;
    }
    auto local = environment.get("LOCALAPPDATA", "");
    if (local.length)
    {
        auto root = buildPath(local, "Programs", "DevCentr", "Pathman", "explorer-fix");
        auto direct = buildPath(root, "explorer-path-fix.exe");
        if (isFileSafe(direct)) return direct;
        try
        {
            if (exists(root) && isDir(root))
            {
                string best;
                foreach (e; dirEntries(root, SpanMode.shallow))
                {
                    if (!e.isDir) continue;
                    auto p = buildPath(e.name, "explorer-path-fix.exe");
                    if (isFileSafe(p) && (best.length == 0 || p > best))
                        best = p;
                }
                if (best.length) return best;
            }
        }
        catch (Exception) {}
    }
    try
    {
        import std.file : thisExePath;
        auto beside = buildPath(dirName(thisExePath()), "explorer-path-fix.exe");
        if (isFileSafe(beside)) return beside;
    }
    catch (Exception) {}
    return "";
}

private string jsonKey(string key) @safe pure
{
    return "\"" ~ key ~ "\"";
}

private bool jsonBool(string json, string key) @safe pure
{
    auto k = jsonKey(key);
    auto i = json.indexOf(k);
    if (i < 0) return false;
    auto rest = json[i + k.length .. $];
    auto c = rest.indexOf(':');
    if (c < 0) return false;
    rest = rest[c + 1 .. $].strip();
    return rest.length >= 4 && rest[0 .. 4] == "true";
}

private string jsonString(string json, string key) @safe pure
{
    auto k = jsonKey(key);
    auto i = json.indexOf(k);
    if (i < 0) return "";
    auto rest = json[i + k.length .. $];
    auto c = rest.indexOf(':');
    if (c < 0) return "";
    rest = rest[c + 1 .. $].strip();
    if (!rest.length || rest[0] != '"') return "";
    auto e = rest[1 .. $].indexOf('"');
    return e < 0 ? "" : rest[1 .. 1 + e];
}

/// Read-only probe of the helper (explorer-path-fix status --json). Never mutates PATH.
ExplorerFixStatus probeExplorerPathFix() @trusted
{
    import std.process : execute, Config;
    ExplorerFixStatus st;
    st.exePath = resolveExplorerPathFixExe();
    st.cliFound = st.exePath.length > 0;
    if (!st.cliFound) return st;
    try
    {
        auto r = execute([st.exePath, "status", "--json"], null, Config.suppressConsole);
        if (r.output.strip.length)
        {
            st.statusRead = true;
            st.hookActive = jsonBool(r.output, "hookActive");
            st.logonTaskInstalled = jsonBool(r.output, "logonTaskInstalled");
            st.hookDllPresent = jsonBool(r.output, "hookDllPresent");
            st.setupState = jsonString(r.output, "setupState");
            st.compatVerdict = jsonString(r.output, "verdict");
        }
    }
    catch (Exception) {}
    return st;
}

/// Install/enable the helper on behalf of DevCentr, like DevCentr's own setup step:
/// WinGet-install the DevCentr.ExplorerPathFix package when the CLI is missing, then
/// run explorer-path-fix install --apply (registers the per-user logon task and
/// applies the hook to the running Explorer). Does not edit the PATH variable itself.
string installExplorerPathFixHelper() @trusted
{
    import std.process : execute, Config;
    import std.conv : to;
    string exe = resolveExplorerPathFixExe();
    if (!exe.length)
    {
        try
        {
            auto wg = execute(["winget", "install", "--id", "DevCentr.ExplorerPathFix", "--exact",
                "--accept-package-agreements", "--accept-source-agreements"], null, Config.suppressConsole);
            exe = resolveExplorerPathFixExe();
            if (!exe.length)
                return "Explorer PATH Fix is not installed and WinGet could not install DevCentr.ExplorerPathFix: "
                    ~ wg.output.strip();
        }
        catch (Exception e)
        {
            return "Explorer PATH Fix is not installed and WinGet is unavailable: " ~ e.msg;
        }
    }
    try
    {
        auto r = execute([exe, "install", "--apply"], null, Config.suppressConsole);
        auto outp = r.output.strip();
        if (r.status == 0)
            return outp.length ? "Explorer PATH Fix installed: " ~ outp : "Explorer PATH Fix installed and applied.";
        return "Explorer PATH Fix install failed (exit " ~ r.status.to!string ~ "): " ~ outp;
    }
    catch (Exception e)
    {
        return "Explorer PATH Fix install failed: " ~ e.msg;
    }
}

version (Windows)
{
    private wchar* toW(string s) @trusted
    {
        import std.utf : toUTF16z;
        return cast(wchar*) toUTF16z(s);
    }

    private string readRegString(string subkey, string valueName, out bool found) @trusted
    {
        import core.sys.windows.windows;
        import std.utf : toUTF8;
        found = false;
        wchar[1024] buf;
        DWORD size = buf.sizeof;
        DWORD type;
        auto sk = toW(subkey);
        auto vn = valueName.length ? toW(valueName) : null;
        auto rc = RegGetValueW(HKEY_CURRENT_USER, sk, vn, RRF_RT_REG_SZ, &type, buf.ptr, &size);
        if (rc != ERROR_SUCCESS)
            rc = RegGetValueW(HKEY_LOCAL_MACHINE, sk, vn, RRF_RT_REG_SZ, &type, buf.ptr, &size);
        if (rc != ERROR_SUCCESS)
            return "";
        found = true;
        size_t n = size / wchar.sizeof;
        if (n > 0 && buf[n - 1] == 0) n--;
        return toUTF8(buf[0 .. n]);
    }
}

/// True when Windows knows how to open devcentr:// links.
bool devcentrSchemeRegistered() @trusted
{
    version (Windows)
    {
        bool found;
        readRegString("Software\\Classes\\devcentr\\shell\\open\\command", "", found);
        return found;
    }
    else
        return false;
}

/// Locate the DevCentr desktop executable (Vibrato): per-user install, registry, PATH.
string resolveDevCentrExe() @trusted
{
    auto local = environment.get("LOCALAPPDATA", "");
    if (local.length)
    {
        auto p = buildPath(local, "Programs", "Vibrato", "Vibrato.exe");
        if (isFileSafe(p)) return p;
    }
    version (Windows)
    {
        bool found;
        auto dir = readRegString("Software\\DevCentr\\DevCentr Vibrato", "InstallDir", found);
        if (found && dir.length)
        {
            auto p = buildPath(dir, "Vibrato.exe");
            if (isFileSafe(p)) return p;
        }
    }
    foreach (d; pathDirs())
    {
        // .local\bin\vibrato.exe is the harness CLI shim, not the desktop app; skip shims.
        import std.string : toLower;
        if (d.toLower().indexOf(".local\\bin") >= 0) continue;
        auto p = buildPath(d, "Vibrato.exe");
        if (isFileSafe(p)) return p;
    }
    return "";
}

/// Open DevCentr on Helpers -> Explorer PATH Fix.
/// Prefers the registered devcentr:// protocol; otherwise launches DevCentr directly
/// with the same deep-link URI as its argument (DevCentr forwards it to a running instance).
string openDevCentrHelperDeepLink() @trusted
{
    if (devcentrSchemeRegistered())
    {
        version (Windows)
        {
            import core.sys.windows.windows : ShellExecuteW, SW_SHOWNORMAL;
            auto rc = cast(size_t) ShellExecuteW(null, toW("open"), toW(devcentrHelperDeepLink), null, null, SW_SHOWNORMAL);
            if (rc > 32)
                return "Opened DevCentr via " ~ devcentrHelperDeepLink;
        }
    }
    auto exe = resolveDevCentrExe();
    if (!exe.length)
        return "DevCentr was not found. Install DevCentr, then use Helpers > Explorer PATH Fix.";
    try
    {
        import std.process : spawnProcess;
        spawnProcess([exe, devcentrHelperDeepLink]);
        return "Opened DevCentr Helpers for Explorer PATH Fix (" ~ devcentrHelperDeepLink ~ ").";
    }
    catch (Exception e)
    {
        return "Could not launch DevCentr: " ~ e.msg;
    }
}

unittest
{
    assert(jsonBool("{ \"hookActive\": true, \"logonTaskInstalled\": false }", "hookActive"));
    assert(!jsonBool("{ \"hookActive\": true, \"logonTaskInstalled\": false }", "logonTaskInstalled"));
    assert(jsonString("{ \"setupState\": \"not_installed\" }", "setupState") == "not_installed");
    assert(devcentrHelperDeepLink == "devcentr://helpers/explorer-path-fix");
}
