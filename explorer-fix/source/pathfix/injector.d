module pathfix.injector;

import std.exception : enforce;
import std.file : exists, thisExePath;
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

version (Windows)
{
    import core.sys.windows.windows;
    import core.thread : Thread;
    import core.time : msecs;
    import std.utf : toUTF16z;

    /// Find the PID of the desktop Shell_TrayWnd (explorer.exe).
    uint findExplorerTrayPid()
    {
        HWND hwnd = FindWindowW(toUTF16z("Shell_TrayWnd"), null);
        if (hwnd is null)
            return 0;
        DWORD pid = 0;
        GetWindowThreadProcessId(hwnd, &pid);
        return cast(uint) pid;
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

        HWND hwnd = FindWindowW(toUTF16z("Shell_TrayWnd"), null);
        enforce(hwnd !is null, "Windows Explorer taskbar window (Shell_TrayWnd) not found.");

        DWORD pid = 0;
        DWORD tid = GetWindowThreadProcessId(hwnd, &pid);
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

    /// Register idempotent logon Scheduled Task (per-user by default, or highest-privilege with --machine).
    string installLogonTask(bool machineScope, bool applyNow, string explicitDllPath = "")
    {
        string exe = buildNormalizedPath(absolutePath(thisExePath()));
        string taskCmd = `"` ~ exe ~ `" watch`;
        string[] args = [
            "schtasks", "/Create", "/F",
            "/TN", TASK_NAME_USER,
            "/TR", taskCmd,
            "/SC", "ONLOGON",
        ];
        if (machineScope)
        {
            args ~= ["/RL", "HIGHEST"];
        }

        auto res = execute(args);
        enforce(res.status == 0,
            format("Failed to register logon task (exit %d — %s). If elevation was declined, you can retry anytime with `explorer-path-fix install`.",
                res.status, res.output.strip()));

        string msg = format("Installed logon task '%s' -> %s", TASK_NAME_USER, taskCmd);
        if (applyNow)
        {
            msg ~= "\n" ~ applyToRunningExplorer(explicitDllPath);
        }
        return msg;
    }

    /// Uninstall logon Scheduled Task and detach active hook.
    string uninstallLogonTask()
    {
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
