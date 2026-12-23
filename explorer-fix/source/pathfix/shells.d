
/// PATH-fix integration for alternative Windows shells and file managers
/// (rustyfiles' shell/dock and Arke).
///
/// Neither program offers in-process plugins: Arke documents that it will not run
/// plugins inside its process, and rustyfiles has no plugin API. Both start programs
/// through ShellExecuteExW / CreateProcess, which hand the new process the launching
/// process's own environment. So the equivalent of the Explorer hook is to load the
/// same hook DLL into the shell process itself (via a thread-specific WH_CALLWNDPROC
/// hook on one of its windows, the same mechanism used for Explorer) and keep that
/// process's PATH equal to the Registry PATH. Programs the shell starts then inherit
/// the full PATH.
///
/// Unlike Explorer, these shells never call shell32!RegenerateUserEnvironment, so the
/// DLL's IAT hook never fires there. The DLL therefore also listens on
/// Local\ExplorerPathFix_Refresh_<pid>; the refresh command signals it after PATH changes.
module pathfix.shells;

import std.json : JSONValue;

/// A shell integration target.
struct ShellTarget
{
    string id;          /// "rustyfiles" or "arke"
    string exeName;     /// lower-case executable name
    string description;
}

immutable ShellTarget[] knownShellTargets = [
    ShellTarget("rustyfiles", "rustyfiles.exe",
        "rustyfiles file manager and its dock/shell (runs beside Explorer)"),
    ShellTarget("arke", "arke.exe",
        "Arke file manager (main process and its --shell-host menu process)"),
];

/// One running process of a target shell.
struct ShellProcessStatus
{
    string target;
    uint pid;
    uint parentPid;
    string commandLine;
    bool hookLoaded;     /// Local\ExplorerPathFix_Active_<pid> is signaled
    long pathLength = -1; /// length of the process PATH, -1 when unreadable
    long registryPathLength = -1;
    bool pathMatchesRegistry;
}

version (Windows)
{
    import core.sys.windows.windows;
    import core.thread : Thread;
    import core.time : msecs;
    import std.conv : to;
    import std.exception : enforce;
    import std.format : format;
    import std.string : toLower, indexOf;
    import std.utf : toUTF16z;

    import pathfix.injector : findHookDll, isHookActiveForPid, processImageName;

    private struct PROCESSENTRY32W_
    {
        DWORD dwSize;
        DWORD cntUsage;
        DWORD th32ProcessID;
        ULONG_PTR th32DefaultHeapID;
        DWORD th32ModuleID;
        DWORD cntThreads;
        DWORD th32ParentProcessID;
        LONG pcPriClassBase;
        DWORD dwFlags;
        WCHAR[MAX_PATH] szExeFile;
    }
    private extern (Windows) HANDLE CreateToolhelp32Snapshot(DWORD, DWORD) nothrow @nogc;
    private extern (Windows) BOOL Process32FirstW(HANDLE, PROCESSENTRY32W_*) nothrow @nogc;
    private extern (Windows) BOOL Process32NextW(HANDLE, PROCESSENTRY32W_*) nothrow @nogc;
    private enum DWORD TH32CS_SNAPPROCESS_ = 0x2;

    private struct PROCESS_BASIC_INFORMATION_
    {
        PVOID Reserved1;
        PVOID PebBaseAddress;
        PVOID[2] Reserved2;
        ULONG_PTR UniqueProcessId;
        PVOID Reserved3;
    }
    private extern (Windows) int NtQueryInformationProcess(HANDLE, int, PVOID, ULONG, ULONG*) nothrow @nogc;

    private struct FoundProcess
    {
        uint pid;
        uint parentPid;
        string exe;
    }

    private FoundProcess[] listProcesses()
    {
        import std.path : baseName;
        FoundProcess[] result;
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS_, 0);
        if (snap == INVALID_HANDLE_VALUE)
            return result;
        scope (exit) CloseHandle(snap);
        PROCESSENTRY32W_ pe;
        pe.dwSize = PROCESSENTRY32W_.sizeof;
        if (!Process32FirstW(snap, &pe))
            return result;
        do
        {
            size_t n = 0;
            while (n < MAX_PATH && pe.szExeFile[n] != 0) n++;
            FoundProcess f;
            f.pid = pe.th32ProcessID;
            f.parentPid = pe.th32ParentProcessID;
            f.exe = baseName(pe.szExeFile[0 .. n].to!string).toLower();
            result ~= f;
        }
        while (Process32NextW(snap, &pe));
        return result;
    }

    private bool readRemote(HANDLE h, size_t addr, void* dst, size_t len)
    {
        SIZE_T got = 0;
        return ReadProcessMemory(h, cast(LPCVOID) addr, dst, len, &got) && got == len;
    }

    private size_t readRemotePtr(HANDLE h, size_t addr, bool* ok)
    {
        version (Win64)
        {
            ulong v = 0;
            *ok = readRemote(h, addr, &v, 8);
            return cast(size_t) v;
        }
        else
        {
            uint v = 0;
            *ok = readRemote(h, addr, &v, 4);
            return cast(size_t) v;
        }
    }

    private HANDLE openForRead(uint pid)
    {
        return OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, FALSE, pid);
    }

    private bool locateParams(HANDLE h, out size_t params)
    {
        version (Win64) enum size_t offParams = 0x20;
        else enum size_t offParams = 0x10;
        PROCESS_BASIC_INFORMATION_ pbi;
        if (NtQueryInformationProcess(h, 0, &pbi, PROCESS_BASIC_INFORMATION_.sizeof, null) != 0)
            return false;
        bool ok;
        params = readRemotePtr(h, cast(size_t) pbi.PebBaseAddress + offParams, &ok);
        return ok && params != 0;
    }

    /// Read the environment block of another process of the same user (read-only).
    string[] readProcessEnvironment(uint pid)
    {
        string[] result;
        version (Win64)
        {
            enum size_t offEnv = 0x80;
            enum size_t offEnvSize = 0x3F0;
        }
        else
        {
            enum size_t offEnv = 0x48;
            enum size_t offEnvSize = 0x29C;
        }
        HANDLE h = openForRead(pid);
        if (h is null)
            return result;
        scope (exit) CloseHandle(h);
        size_t params;
        if (!locateParams(h, params)) return result;
        bool ok;
        size_t env = readRemotePtr(h, params + offEnv, &ok);
        if (!ok || env == 0) return result;
        size_t size = readRemotePtr(h, params + offEnvSize, &ok);
        if (!ok || size == 0 || size > 4 * 1024 * 1024) size = 256 * 1024;
        auto buf = new wchar[size / 2 + 1];
        SIZE_T got = 0;
        ReadProcessMemory(h, cast(LPCVOID) env, buf.ptr, size, &got);
        size_t units = got / 2;
        size_t start = 0;
        for (size_t i = 0; i < units; i++)
        {
            if (buf[i] == 0)
            {
                if (i == start) break;
                result ~= buf[start .. i].to!string;
                start = i + 1;
            }
        }
        return result;
    }

    private string envValue(string[] entries, string name)
    {
        foreach (e; entries)
        {
            auto eq = e.indexOf('=', 1);
            if (eq > 0 && e[0 .. eq].toLower() == name.toLower())
                return e[eq + 1 .. $];
        }
        return null;
    }

    /// Read a process's command line from its PEB (read-only). Best effort.
    private string readProcessCommandLine(uint pid)
    {
        version (Win64)
        {
            enum size_t offCmd = 0x70;
            enum size_t ptrSize = 8;
        }
        else
        {
            enum size_t offCmd = 0x40;
            enum size_t ptrSize = 4;
        }
        HANDLE h = openForRead(pid);
        if (h is null) return "";
        scope (exit) CloseHandle(h);
        size_t params;
        if (!locateParams(h, params)) return "";
        ushort len = 0;
        if (!readRemote(h, params + offCmd, &len, 2) || len == 0 || len > 32768) return "";
        bool ok;
        size_t bufPtr = readRemotePtr(h, params + offCmd + ptrSize, &ok);
        if (!ok || bufPtr == 0) return "";
        auto buf = new wchar[len / 2];
        if (!readRemote(h, bufPtr, buf.ptr, len)) return "";
        return buf.to!string;
    }

    /// Machine PATH + ";" + User PATH from the Registry, expanded.
    string registryCombinedPath()
    {
        import std.windows.registry;
        string read(bool machine)
        {
            try
            {
                auto k = machine
                    ? Registry.localMachine.getKey("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment", REGSAM.KEY_READ)
                    : Registry.currentUser.getKey("Environment", REGSAM.KEY_READ);
                auto v = k.getValue("Path");
                string raw = v.value_SZ();
                if (v.type == REG_VALUE_TYPE.REG_EXPAND_SZ && raw.length)
                {
                    auto w = to!wstring(raw ~ "\0");
                    DWORD need = ExpandEnvironmentStringsW(w.ptr, null, 0);
                    if (need > 0 && need <= 32_767)
                    {
                        auto buf = new wchar[need + 1];
                        ExpandEnvironmentStringsW(w.ptr, buf.ptr, need);
                        size_t n = need;
                        while (n > 0 && buf[n - 1] == 0) n--;
                        return buf[0 .. n].to!string;
                    }
                }
                return raw;
            }
            catch (Exception)
            {
                return "";
            }
        }
        string m = read(true);
        string u = read(false);
        return (m.length && u.length) ? m ~ ";" ~ u : m ~ u;
    }

    private string[] splitOnSemi(string s)
    {
        import std.string : strip;
        string[] r;
        size_t start = 0;
        foreach (i, char c; s)
            if (c == ';')
            {
                if (s[start .. i].strip().length) r ~= s[start .. i].strip().toLower();
                start = i + 1;
            }
        if (s[start .. $].strip().length) r ~= s[start .. $].strip().toLower();
        return r;
    }

    private string[] splitOnSemiRaw(string s) pure @safe nothrow
    {
        string[] r;
        size_t start = 0;
        foreach (i, char c; s)
            if (c == ';') { r ~= s[start .. i]; start = i + 1; }
        r ~= s[start .. $];
        return r;
    }

    /// True when both PATHs list the same entries in the same order (case, trailing slash and
    /// duplicate entries ignored: the PATH fix removes duplicates when it rebuilds PATH).
    bool samePathEntries(string a, string b) pure @safe
    {
        import std.string : strip;
        static string norm(string s) pure @safe
        {
            string t = s.strip().toLower();
            while (t.length > 1 && t[$ - 1] == '\\') t = t[0 .. $ - 1];
            return t;
        }
        string[] sa, sb;
        bool[string] seenA, seenB;
        foreach (p; splitOnSemiRaw(a))
            if (p.strip().length && norm(p) !in seenA) { seenA[norm(p)] = true; sa ~= p; }
        foreach (p; splitOnSemiRaw(b))
            if (p.strip().length && norm(p) !in seenB) { seenB[norm(p)] = true; sb ~= p; }
        if (sa.length != sb.length) return false;
        foreach (i; 0 .. sa.length)
            if (norm(sa[i]) != norm(sb[i])) return false;
        return true;
    }

    unittest
    {
        assert(samePathEntries("C:\\A;C:\\B\\", "c:\\a\\;C:\\b"));
        assert(!samePathEntries("C:\\A;C:\\B", "C:\\B;C:\\A"));
        assert(!samePathEntries("C:\\A", "C:\\A;C:\\B"));
        assert(samePathEntries("C:\\A;C:\\B;c:\\a\\", "C:\\A;C:\\B"));
    }

    /// Running processes of the known shell targets (or one target), with hook state and PATH comparison.
    ShellProcessStatus[] collectShellStatuses(string targetFilter = "")
    {
        ShellProcessStatus[] result;
        string registry = registryCombinedPath();
        foreach (p; listProcesses())
        {
            foreach (t; knownShellTargets)
            {
                if (p.exe != t.exeName) continue;
                if (targetFilter.length && targetFilter != t.id) continue;
                ShellProcessStatus s;
                s.target = t.id;
                s.pid = p.pid;
                s.parentPid = p.parentPid;
                s.commandLine = readProcessCommandLine(p.pid);
                s.hookLoaded = isHookActiveForPid(p.pid);
                auto path = envValue(readProcessEnvironment(p.pid), "PATH");
                if (path !is null)
                {
                    s.pathLength = cast(long) path.length;
                    s.pathMatchesRegistry = samePathEntries(path, registry);
                }
                s.registryPathLength = cast(long) registry.length;
                result ~= s;
            }
        }
        return result;
    }

    JSONValue shellStatusesToJson(const ShellProcessStatus[] list)
    {
        JSONValue j = JSONValue.emptyObject;
        j["schemaVersion"] = "1.0.0";
        JSONValue[] targets;
        foreach (t; knownShellTargets)
        {
            JSONValue o = JSONValue.emptyObject;
            o["id"] = t.id;
            o["exe"] = t.exeName;
            o["description"] = t.description;
            targets ~= o;
        }
        j["targets"] = JSONValue(targets);
        JSONValue[] procs;
        foreach (s; list)
        {
            JSONValue o = JSONValue.emptyObject;
            o["target"] = s.target;
            o["pid"] = cast(long) s.pid;
            o["parentPid"] = cast(long) s.parentPid;
            o["commandLine"] = s.commandLine;
            o["hookLoaded"] = s.hookLoaded;
            o["pathLength"] = s.pathLength;
            o["registryPathLength"] = s.registryPathLength;
            o["pathMatchesRegistry"] = s.pathMatchesRegistry;
            procs ~= o;
        }
        j["processes"] = JSONValue(procs);
        return j;
    }

    private struct WindowSearch
    {
        uint pid;
        HWND hwnd;
        DWORD tid;
    }

    private extern (Windows) BOOL enumProc(HWND h, LPARAM lp) nothrow
    {
        auto ws = cast(WindowSearch*) lp;
        DWORD pid = 0;
        DWORD tid = GetWindowThreadProcessId(h, &pid);
        if (pid == ws.pid)
        {
            ws.hwnd = h;
            ws.tid = tid;
            return FALSE;
        }
        return TRUE;
    }

    /// Load the hook DLL into one process through a thread hook on one of its windows.
    string applyHookToPid(uint pid, string explicitDllPath = "")
    {
        if (isHookActiveForPid(pid))
            return format("PID %u: PATH fix already loaded.", pid);
        string dllPath = findHookDll(explicitDllPath);
        enforce(dllPath.length > 0, "explorer-path-fix-hook.dll not found next to explorer-path-fix.exe.");
        WindowSearch ws;
        ws.pid = pid;
        EnumWindows(&enumProc, cast(LPARAM) &ws);
        enforce(ws.hwnd !is null, format("PID %u: no top-level window found to deliver the hook.", pid));

        HMODULE hDll = LoadLibraryExW(toUTF16z(dllPath), null, DONT_RESOLVE_DLL_REFERENCES);
        enforce(hDll !is null, format("LoadLibraryExW failed for '%s' (Win32 error %u).", dllPath, GetLastError()));
        scope (exit) FreeLibrary(hDll);
        HOOKPROC proc = cast(HOOKPROC) GetProcAddress(hDll, "ExplorerPathFix_CallWndProc");
        enforce(proc !is null, "Export 'ExplorerPathFix_CallWndProc' not found in hook DLL.");
        HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, proc, hDll, ws.tid);
        enforce(hook !is null, format("SetWindowsHookExW failed (Win32 error %u).", GetLastError()));
        scope (exit) UnhookWindowsHookEx(hook);
        DWORD res = 0;
        SendMessageTimeoutW(ws.hwnd, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 2000, &res);
        foreach (_; 0 .. 40)
        {
            if (isHookActiveForPid(pid))
                return format("PID %u: PATH fix loaded; process PATH rebuilt from the Registry.", pid);
            Thread.sleep(50.msecs);
        }
        throw new Exception(format("PID %u: timed out waiting for the PATH fix to activate.", pid));
    }

    private bool signalEvent(uint pid, string prefix)
    {
        string name = format("Local\\ExplorerPathFix_%s_%u", prefix, pid);
        HANDLE h = OpenEventW(EVENT_MODIFY_STATE, FALSE, toUTF16z(name));
        if (h is null) return false;
        scope (exit) CloseHandle(h);
        return SetEvent(h) != 0;
    }

    /// Resolve which PIDs an operation applies to. onlyPid must belong to a known target.
    private uint[] resolvePids(string targetFilter, uint onlyPid)
    {
        if (onlyPid != 0)
        {
            string exe = processImageName(onlyPid);
            foreach (t; knownShellTargets)
                if (exe == t.exeName && (targetFilter.length == 0 || targetFilter == t.id))
                    return [onlyPid];
            throw new Exception(format("PID %u is not a running rustyfiles or Arke process; refusing to touch it.", onlyPid));
        }
        uint[] pids;
        foreach (s; collectShellStatuses(targetFilter))
            pids ~= s.pid;
        return pids;
    }

    string applyToShells(string targetFilter, uint onlyPid, string dll = "")
    {
        auto pids = resolvePids(targetFilter, onlyPid);
        if (pids.length == 0) return "No matching rustyfiles or Arke process is running.";
        string msg;
        foreach (pid; pids)
        {
            try msg ~= applyHookToPid(pid, dll) ~ "\n";
            catch (Exception e) msg ~= format("PID %u: %s\n", pid, e.msg);
        }
        return msg[0 .. $ - 1];
    }

    string refreshShells(string targetFilter, uint onlyPid)
    {
        auto pids = resolvePids(targetFilter, onlyPid);
        if (pids.length == 0) return "No matching rustyfiles or Arke process is running.";
        string msg;
        foreach (pid; pids)
        {
            if (!isHookActiveForPid(pid))
                msg ~= format("PID %u: PATH fix is not loaded.\n", pid);
            else if (signalEvent(pid, "Refresh"))
                msg ~= format("PID %u: asked the loaded PATH fix to rebuild PATH from the Registry.\n", pid);
            else
                msg ~= format("PID %u: refresh event not available (hook DLL without refresh support?).\n", pid);
        }
        return msg[0 .. $ - 1];
    }

    string removeFromShells(string targetFilter, uint onlyPid)
    {
        auto pids = resolvePids(targetFilter, onlyPid);
        if (pids.length == 0) return "No matching rustyfiles or Arke process is running.";
        string msg;
        foreach (pid; pids)
        {
            if (!isHookActiveForPid(pid))
            {
                msg ~= format("PID %u: PATH fix is not loaded.\n", pid);
                continue;
            }
            signalEvent(pid, "Unload");
            bool gone = false;
            foreach (_; 0 .. 40)
            {
                if (!isHookActiveForPid(pid)) { gone = true; break; }
                Thread.sleep(50.msecs);
            }
            msg ~= gone
                ? format("PID %u: PATH fix unloaded.\n", pid)
                : format("PID %u: unload signaled but still active.\n", pid);
        }
        return msg[0 .. $ - 1];
    }

    /// Keep the PATH fix loaded in the selected shells and refresh it when the Registry PATH changes.
    /// Never touches Explorer. Runs until stopped.
    int watchShells(string targetFilter, string dll = "")
    {
        import std.stdio : writeln;
        HKEY hkcu, hklm;
        RegOpenKeyExW(HKEY_CURRENT_USER, toUTF16z("Environment"), 0, KEY_NOTIFY, &hkcu);
        RegOpenKeyExW(HKEY_LOCAL_MACHINE,
            toUTF16z("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment"), 0, KEY_NOTIFY, &hklm);
        HANDLE[2] events = [CreateEventW(null, FALSE, FALSE, null), CreateEventW(null, FALSE, FALSE, null)];
        void arm()
        {
            enum DWORD filter = REG_NOTIFY_CHANGE_LAST_SET | REG_NOTIFY_CHANGE_NAME;
            if (hkcu) RegNotifyChangeKeyValue(hkcu, TRUE, filter, events[0], TRUE);
            if (hklm) RegNotifyChangeKeyValue(hklm, TRUE, filter, events[1], TRUE);
        }
        arm();
        writeln("Watching rustyfiles/Arke processes and Registry PATH changes. Press Ctrl+C to stop.");
        for (;;)
        {
            foreach (s; collectShellStatuses(targetFilter))
            {
                if (!s.hookLoaded)
                {
                    try writeln(applyHookToPid(s.pid, dll));
                    catch (Exception e) writeln("PID ", s.pid, ": ", e.msg);
                }
            }
            DWORD w = WaitForMultipleObjects(2, events.ptr, FALSE, 5000);
            if (w == WAIT_OBJECT_0 || w == WAIT_OBJECT_0 + 1)
            {
                Thread.sleep(500.msecs);
                foreach (s; collectShellStatuses(targetFilter))
                    if (s.hookLoaded) signalEvent(s.pid, "Refresh");
                writeln("Registry PATH changed; refreshed loaded shells.");
                arm();
            }
        }
    }
}
else
{
    ShellProcessStatus[] collectShellStatuses(string = "") { return null; }
    JSONValue shellStatusesToJson(const ShellProcessStatus[]) { return JSONValue.emptyObject; }
    string applyToShells(string, uint, string = "") { throw new Exception("Windows only."); }
    string refreshShells(string, uint) { return "Windows only."; }
    string removeFromShells(string, uint) { return "Windows only."; }
    int watchShells(string, string = "") { return 1; }
}
