module pathfix.injector;

import std.exception : enforce;
import std.file : exists, thisExePath;
import std.array : replace;
import std.format : format;
import std.path : absolutePath, buildNormalizedPath, buildPath, dirName;
import std.process : execute;
import std.string : strip;

private enum string TASK_NAME_USER = `Desktop-Tooling\ExplorerPathFix`;

/// Locate `explorer-path-fix-hook.dll` next to the CLI executable (or explicit override).
string findHookDll(string explicitOverride = "")
{
    if (explicitOverride.length > 0 && exists(explicitOverride))
        return buildNormalizedPath(absolutePath(explicitOverride));

    string selfDir = dirName(thisExePath());
    string[] candidates = [
        buildPath(selfDir, "explorer-path-fix-hook.dll"),
        buildPath(selfDir, "bin", "explorer-path-fix-hook.dll"),
    ];
    foreach (c; candidates)
    {
        if (exists(c))
            return c;
    }
    return "";
}

/// Escape text for an XML element body.
private string xmlEscape(string s)
{
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;");
}

/// Task Scheduler XML for a per-user logon task. "schtasks /Create /SC ONLOGON" is refused for a
/// non-elevated user (Access is denied), but a task imported from XML whose LogonTrigger names
/// the current user and which runs with that user limited token needs no elevation.
/// The action runs the watcher through "conhost.exe --headless" so no console window appears.
string buildLogonTaskXml(string user, string conhostExe, string watcherExe)
{
    string args = "--headless \"" ~ watcherExe ~ "\" watch --shells";
    return "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n"
        ~ "<Task version=\"1.2\" xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\">\n"
        ~ "  <RegistrationInfo><Description>Keeps the full Registry PATH in Explorer, rustyfiles and Arke at logon (Explorer PATH Fix).</Description></RegistrationInfo>\n"
        ~ "  <Triggers><LogonTrigger><Enabled>true</Enabled><UserId>" ~ xmlEscape(user) ~ "</UserId></LogonTrigger></Triggers>\n"
        ~ "  <Principals><Principal id=\"Author\"><UserId>" ~ xmlEscape(user) ~ "</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>\n"
        ~ "  <Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><StartWhenAvailable>true</StartWhenAvailable><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><Enabled>true</Enabled></Settings>\n"
        ~ "  <Actions Context=\"Author\"><Exec><Command>" ~ xmlEscape(conhostExe) ~ "</Command><Arguments>" ~ xmlEscape(args) ~ "</Arguments></Exec></Actions>\n"
        ~ "</Task>\n";
}

unittest
{
    import std.algorithm : canFind;
    auto x = buildLogonTaskXml("PC\\me&co", "C:\\Windows\\System32\\conhost.exe", "C:\\Apps\\explorer-path-fix.exe");
    assert(x.canFind("<UserId>PC\\me&amp;co</UserId>"));
    assert(x.canFind("<LogonTrigger>"));
    assert(x.canFind("<RunLevel>LeastPrivilege</RunLevel>"));
    assert(x.canFind("--headless &quot;C:\\Apps\\explorer-path-fix.exe&quot; watch --shells"));
}

version (Windows)
{
    import core.sys.windows.windows;
    private enum DWORD PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private extern (Windows) BOOL QueryFullProcessImageNameW(HANDLE, DWORD, LPWSTR, PDWORD) nothrow @nogc;
    import core.thread : Thread;
    import core.time : msecs;
    import std.utf : toUTF16z;

    /// One top-level Shell_TrayWnd window and the process that owns it.
    struct TrayWindow
    {
        HWND hwnd;
        DWORD tid;
        uint pid;
        string processName; /// lower-case executable file name, e.g. "explorer.exe"
    }

    /// Lower-case executable file name of pid, or "" when it cannot be read.
    string processImageName(uint pid)
    {
        import std.path : baseName;
        import std.string : toLower;
        import std.conv : to;
        HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        if (h is null)
            return "";
        scope (exit) CloseHandle(h);
        wchar[1024] buf;
        DWORD len = cast(DWORD) buf.length;
        if (!QueryFullProcessImageNameW(h, 0, buf.ptr, &len) || len == 0)
            return "";
        return baseName(buf[0 .. len].to!string).toLower();
    }

    /// Every top-level window of class Shell_TrayWnd, in Z-order.
    /// An alternative shell can create its own Shell_TrayWnd: rustyfiles runs its dock
    /// "beside" Explorer, hides Explorer's taskbar, and owns a Shell_TrayWnd of its own,
    /// which FindWindowW returns first.
    TrayWindow[] listTrayWindows()
    {
        TrayWindow[] result;
        HWND after = null;
        foreach (_; 0 .. 64)
        {
            HWND h = FindWindowExW(null, after, toUTF16z("Shell_TrayWnd"), null);
            if (h is null)
                break;
            TrayWindow tw;
            tw.hwnd = h;
            DWORD pid = 0;
            tw.tid = GetWindowThreadProcessId(h, &pid);
            tw.pid = cast(uint) pid;
            tw.processName = processImageName(tw.pid);
            result ~= tw;
            after = h;
        }
        return result;
    }

    /// Index of the tray window owned by explorer.exe, or -1 when there is none.
    ptrdiff_t indexOfExplorerTray(const TrayWindow[] trays) pure nothrow @safe
    {
        foreach (i, ref t; trays)
            if (t.processName == "explorer.exe")
                return cast(ptrdiff_t) i;
        return -1;
    }

    /// The tray window FindWindowW("Shell_TrayWnd") would return (first in Z-order).
    TrayWindow firstTrayWindow()
    {
        auto trays = listTrayWindows();
        return trays.length ? trays[0] : TrayWindow.init;
    }

    /// Find the PID of the desktop taskbar (Shell_TrayWnd) owned by explorer.exe.
    /// Unlike FindWindowW, this skips a Shell_TrayWnd created by an alternative shell.
    uint findExplorerTrayPid()
    {
        auto trays = listTrayWindows();
        auto i = indexOfExplorerTray(trays);
        return i < 0 ? 0 : trays[i].pid;
    }

    private HWND findExplorerTrayHwnd(out DWORD tid, out DWORD pid)
    {
        auto trays = listTrayWindows();
        auto i = indexOfExplorerTray(trays);
        if (i < 0)
            return null;
        tid = trays[i].tid;
        pid = trays[i].pid;
        return trays[i].hwnd;
    }

    unittest
    {
        TrayWindow[] trays = [
            TrayWindow(null, 1, 1900400, "rustyfiles.exe"),
            TrayWindow(null, 2, 13772, "explorer.exe"),
        ];
        assert(indexOfExplorerTray(trays) == 1);
        TrayWindow[] onlyAlt = [TrayWindow(null, 1, 42, "rustyfiles.exe")];
        assert(indexOfExplorerTray(onlyAlt) == -1);
        TrayWindow[] none;
        assert(indexOfExplorerTray(none) == -1);
    }

    /// Check if `Local\ExplorerPathFix_Active_<pid>` event is currently signaled.
    bool isHookActiveForPid(uint pid)
    {
        if (pid == 0)
            return false;
        string evName = format(`Local\ExplorerPathFix_Active_%u`, pid);
        HANDLE h = OpenEventW(SYNCHRONIZE, FALSE, toUTF16z(evName));
        if (h is null)
            return false;
        scope (exit) CloseHandle(h);
        return WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
    }

    /// Load `explorer-path-fix-hook.dll` into running explorer.exe via WH_CALLWNDPROC on Shell_TrayWnd.
    string applyToRunningExplorer(string explicitDllPath = "")
    {
        string dllPath = findHookDll(explicitDllPath);
        enforce(dllPath.length > 0,
            "explorer-path-fix-hook.dll not found next to explorer-path-fix.exe. Run `native\\build.ps1` or pass --dll <path>.");

        DWORD pid = 0;
        DWORD tid = 0;
        HWND hwnd = findExplorerTrayHwnd(tid, pid);
        enforce(hwnd !is null, "Windows Explorer taskbar window (Shell_TrayWnd owned by explorer.exe) not found.");
        enforce(tid != 0 && pid != 0, "Could not resolve explorer.exe thread/process ID.");

        if (isHookActiveForPid(cast(uint) pid))
        {
            return format("Explorer PATH fix is already active inside explorer.exe (PID %u).", pid);
        }

        HMODULE hDll = LoadLibraryExW(toUTF16z(dllPath), null, DONT_RESOLVE_DLL_REFERENCES);
        enforce(hDll !is null, format("LoadLibraryExW failed for '%s' (Win32 error %u).", dllPath, GetLastError()));
        scope (exit) FreeLibrary(hDll);

        HOOKPROC proc = cast(HOOKPROC) GetProcAddress(hDll, "ExplorerPathFix_CallWndProc");
        enforce(proc !is null, "Export 'ExplorerPathFix_CallWndProc' not found in hook DLL.");

        HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, proc, hDll, tid);
        enforce(hook !is null, format("SetWindowsHookExW failed (Win32 error %u).", GetLastError()));
        scope (exit) UnhookWindowsHookEx(hook);

        // Nudge Shell_TrayWnd with WM_NULL so Explorer invokes the callback immediately
        DWORD res = 0;
        SendMessageTimeoutW(hwnd, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 2000, &res);

        // Wait up to 2 seconds for ResidentThread to finish IAT hook + PEB repair and signal Active event
        foreach (_; 0 .. 40)
        {
            if (isHookActiveForPid(cast(uint) pid))
            {
                return format("Applied Explorer PATH fix to explorer.exe (PID %u). New processes launched from Explorer will inherit full Registry PATH.", pid);
            }
            Thread.sleep(50.msecs);
        }

        throw new Exception(format("Timed out waiting for hook activation in explorer.exe (PID %u).", pid));
    }

    /// Signal the resident thread inside explorer.exe to restore IAT and detach cleanly.
    string removeHookFromRunningExplorer()
    {
        uint pid = findExplorerTrayPid();
        if (pid == 0)
            return "Explorer taskbar window not found.";
        if (!isHookActiveForPid(pid))
            return format("Hook is not currently active in explorer.exe (PID %u).", pid);

        string evName = format(`Local\ExplorerPathFix_Unload_%u`, pid);
        HANDLE h = OpenEventW(EVENT_MODIFY_STATE, FALSE, toUTF16z(evName));
        enforce(h !is null, format("Could not open unload event '%s' (Win32 error %u).", evName, GetLastError()));
        scope (exit) CloseHandle(h);

        SetEvent(h);
        foreach (_; 0 .. 20)
        {
            if (!isHookActiveForPid(pid))
                return format("Detached hook and restored IAT inside explorer.exe (PID %u).", pid);
            Thread.sleep(50.msecs);
        }
        return format("Signaled unload for explorer.exe (PID %u).", pid);
    }

    /// Check if the logon Scheduled Task is installed.
    bool isLogonTaskInstalled()
    {
        try
        {
            auto r = execute(["schtasks", "/Query", "/TN", TASK_NAME_USER]);
            return r.status == 0;
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// Register idempotent logon Scheduled Task. Per-user (default) imports an XML task that needs no
    /// elevation; --machine keeps the elevated "schtasks /SC ONLOGON /RL HIGHEST" form.
    /// The task runs "watch --shells", so Explorer, rustyfiles and Arke are all covered at logon.
    string installLogonTask(bool machineScope, bool applyNow, string explicitDllPath = "")
    {
        import std.file : remove, tempDir, write;
        import std.process : environment;
        import std.utf : toUTF16;
        import std.uuid : randomUUID;

        string exe = buildNormalizedPath(absolutePath(thisExePath()));
        string conhost = buildPath(environment.get("SystemRoot", "C:\\Windows"), "System32", "conhost.exe");
        string taskCmd = "\"" ~ conhost ~ "\" --headless \"" ~ exe ~ "\" watch --shells";
        string[] args;
        string xmlPath;
        scope (exit)
        {
            if (xmlPath.length > 0 && exists(xmlPath))
                remove(xmlPath);
        }
        if (machineScope)
        {
            args = ["schtasks", "/Create", "/F", "/TN", TASK_NAME_USER, "/TR", taskCmd, "/SC", "ONLOGON", "/RL", "HIGHEST"];
        }
        else
        {
            string user = environment.get("USERDOMAIN", "") ~ "\\" ~ environment.get("USERNAME", "");
            enforce(environment.get("USERNAME", "").length > 0, "USERNAME is not set; cannot register a per-user logon task.");
            xmlPath = buildPath(tempDir(), "explorer-path-fix-task-" ~ randomUUID().toString() ~ ".xml");
            ubyte[] bytes = [0xFF, 0xFE];
            bytes ~= cast(const(ubyte)[]) toUTF16(buildLogonTaskXml(user, conhost, exe));
            write(xmlPath, bytes);
            args = ["schtasks", "/Create", "/F", "/TN", TASK_NAME_USER, "/XML", xmlPath];
        }

        auto res = execute(args);
        enforce(res.status == 0,
            format("Failed to register logon task (exit %d - %s). If elevation was declined, you can retry anytime with explorer-path-fix install.",
                res.status, res.output.strip()));

        string msg = format("Installed logon task %s -> %s", TASK_NAME_USER, taskCmd);
        if (applyNow)
        {
            msg ~= "\n" ~ applyToRunningExplorer(explicitDllPath);
            // Start the watcher now (a no-op if it is already running) so the shells are covered
            // without waiting for the next logon.
            auto run = execute(["schtasks", "/Run", "/TN", TASK_NAME_USER]);
            msg ~= run.status == 0 ? "\nStarted the logon watcher now." : "\nCould not start the logon watcher now: " ~ run.output.strip();
        }
        return msg;
    }

    /// Uninstall logon Scheduled Task and detach active hook.
    string uninstallLogonTask()
    {
        execute(["schtasks", "/End", "/TN", TASK_NAME_USER]);
        string detachMsg = removeHookFromRunningExplorer();
        auto res = execute(["schtasks", "/Delete", "/F", "/TN", TASK_NAME_USER]);
        if (res.status == 0)
            return detachMsg ~ "\nRemoved logon task '" ~ TASK_NAME_USER ~ "'.";
        return detachMsg ~ "\nLogon task '" ~ TASK_NAME_USER ~ "' was not registered.";
    }

    /// Lightweight zero-polling watcher listening for Explorer restarts (`TaskbarCreated`).
    int runTaskbarWatcher(string explicitDllPath = "")
    {
        // Initial apply on startup
        try
        {
            applyToRunningExplorer(explicitDllPath);
        }
        catch (Exception)
        {
            // Explorer might still be starting; poll briefly once
        }

        static string gWatchDll;
        static UINT gTaskbarCreatedMsg;
        gWatchDll = explicitDllPath;
        gTaskbarCreatedMsg = RegisterWindowMessageW(toUTF16z("TaskbarCreated"));

        extern (Windows) static LRESULT wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow
        {
            if (msg != 0 && msg == gTaskbarCreatedMsg)
            {
                try
                {
                    applyToRunningExplorer(gWatchDll);
                }
                catch (Exception)
                {
                }
                return 0;
            }
            if (msg == WM_DESTROY)
            {
                PostQuitMessage(0);
                return 0;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.lpfnWndProc = &wndProc;
        wc.hInstance = GetModuleHandleW(null);
        wc.lpszClassName = toUTF16z("ExplorerPathFixWatcherWnd");
        RegisterClassExW(&wc);

        HWND hwnd = CreateWindowExW(
            0, wc.lpszClassName, toUTF16z("ExplorerPathFixWatcher"),
            0, 0, 0, 0, 0, null, null, wc.hInstance, null
        );
        if (hwnd is null)
            return 1;

        MSG m;
        while (GetMessageW(&m, null, 0, 0) > 0)
        {
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
        return 0;
    }
}
else
{
    uint findExplorerTrayPid() { return 0; }
    bool isHookActiveForPid(uint) { return false; }
    bool isLogonTaskInstalled() { return false; }
    string applyToRunningExplorer(string = "") { throw new Exception("Windows only."); }
    string removeHookFromRunningExplorer() { return "Windows only."; }
    string installLogonTask(bool, bool, string = "") { throw new Exception("Windows only."); }
    string uninstallLogonTask() { return "Windows only."; }
    int runTaskbarWatcher(string = "") { return 1; }
}
