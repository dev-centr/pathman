/*
 * test_host.c — Safe disposable host process to verify explorer-path-fix-hook.dll
 * without touching the user's live desktop explorer.exe.
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

typedef BOOL(WINAPI* PFN_RepairNow)(void);

int wmain(int argc, wchar_t** argv) {
    const wchar_t* dllPath = (argc >= 2) ? argv[1] : L"explorer-path-fix-hook.dll";

    /* Deliberately truncate our own process Path to simulate shell32!BuildEnvironmentPath failure */
    SetEnvironmentVariableW(L"Path", L"C:\\Windows\\System32");
    DWORD beforeLen = GetEnvironmentVariableW(L"Path", NULL, 0);
    wprintf(L"[test_host] Simulated truncated Path length: %lu\n", beforeLen);

    HMODULE hMod = LoadLibraryW(dllPath);
    if (!hMod) {
        wprintf(L"[test_host] FAIL: LoadLibraryW('%ls') error %lu\n", dllPath, GetLastError());
        return 1;
    }

    PFN_RepairNow repair = (PFN_RepairNow)GetProcAddress(hMod, "ExplorerPathFix_RepairNow");
    if (!repair) {
        wprintf(L"[test_host] FAIL: missing ExplorerPathFix_RepairNow export\n");
        FreeLibrary(hMod);
        return 2;
    }

    BOOL ok = repair();
    DWORD afterLen = GetEnvironmentVariableW(L"Path", NULL, 0);
    wprintf(L"[test_host] RepairNow returned %d; restored Path length: %lu\n", (int)ok, afterLen);

    FreeLibrary(hMod);

    if (!ok || afterLen <= beforeLen) {
        wprintf(L"[test_host] FAIL: Path was not restored from Registry\n");
        return 3;
    }

    wprintf(L"[test_host] PASS: DLL loaded, expanded HKLM+HKCU Path cleanly, and unloaded.\n");
    return 0;
}
