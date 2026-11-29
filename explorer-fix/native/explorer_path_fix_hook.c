/*
 * explorer_path_fix_hook.c
 *
 * Standalone, zero-dependency Win32 DLL that repairs Windows Explorer's silent
 * 4,094-character User PATH drop inside shell32!BuildEnvironmentPath.
 *
 * Mechanism:
 *   1. Loaded into explorer.exe via SetWindowsHookExW(WH_CALLWNDPROC) on Shell_TrayWnd
 *      (same user session, no kernel driver, no Windhawk dependency).
 *   2. Hooks exported shell32!RegenerateUserEnvironment via explorer.exe's IAT
 *      (no fragile internal instruction offsets or symbol PDB downloads).
 *   3. Immediately rebuilds the host process's Path from Registry HKLM + HKCU
 *      (expanding REG_EXPAND_SZ tokens, deduplicating, up to 32,766 WCHARs) via
 *      SetEnvironmentVariableW.
 *   4. Signals Local\ExplorerPathFix_Active_<pid> so CLI / DevCentr can verify live
 *      protection, and listens on Local\ExplorerPathFix_Unload_<pid> for clean live
 *      IAT restoration and DLL unload without rebooting.
 *
 * License: MIT (Desktop-Tooling)
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winreg.h>
#include <wchar.h>
#include <stdlib.h>

#define MAX_ENV_PATH_CHARS 32766

typedef BOOL(WINAPI* PFN_RegenerateUserEnvironment)(PVOID* lpEnvironment, BOOL bUpdate);

static HMODULE g_hSelf = NULL;
static volatile LONG g_initialized = 0;
static PFN_RegenerateUserEnvironment g_origRegen = NULL;
static void** g_iatSlot = NULL;
static HANDLE g_hActiveEvent = NULL;
static HANDLE g_hUnloadEvent = NULL;

/* Read HKLM or HKCU Environment\Path and expand REG_EXPAND_SZ tokens if needed. */
static wchar_t* ReadRegistryPath(HKEY root, const wchar_t* subKey) {
    HKEY hKey = NULL;
    if (RegOpenKeyExW(root, subKey, 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return NULL;
    }

    DWORD type = 0;
    DWORD byteLen = 0;
    LONG rc = RegQueryValueExW(hKey, L"Path", NULL, &type, NULL, &byteLen);
    if (rc != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ) || byteLen == 0) {
        RegCloseKey(hKey);
        return NULL;
    }

    size_t wcharCount = (byteLen / sizeof(wchar_t)) + 2;
    wchar_t* raw = (wchar_t*)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, wcharCount * sizeof(wchar_t));
    if (!raw) {
        RegCloseKey(hKey);
        return NULL;
    }

    rc = RegQueryValueExW(hKey, L"Path", NULL, &type, (LPBYTE)raw, &byteLen);
    RegCloseKey(hKey);
    if (rc != ERROR_SUCCESS) {
        HeapFree(GetProcessHeap(), 0, raw);
        return NULL;
    }

    if (type == REG_EXPAND_SZ) {
        DWORD needed = ExpandEnvironmentStringsW(raw, NULL, 0);
        if (needed > 0 && needed <= MAX_ENV_PATH_CHARS) {
            wchar_t* expanded = (wchar_t*)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, (needed + 2) * sizeof(wchar_t));
            if (expanded) {
                if (ExpandEnvironmentStringsW(raw, expanded, needed) > 0) {
                    HeapFree(GetProcessHeap(), 0, raw);
                    return expanded;
                }
                HeapFree(GetProcessHeap(), 0, expanded);
            }
        }
    }
    return raw;
}

static BOOL SegmentAlreadyPresent(const wchar_t* merged, const wchar_t* seg, size_t segLen) {
    if (!merged || segLen == 0) return FALSE;
    const wchar_t* p = merged;
    while (*p) {
        const wchar_t* semi = wcschr(p, L';');
        size_t len = semi ? (size_t)(semi - p) : wcslen(p);
        while (len > 0 && p[len - 1] == L'\\') len--;
        size_t cmpLen = segLen;
        while (cmpLen > 0 && seg[cmpLen - 1] == L'\\') cmpLen--;
        if (len == cmpLen && _wcsnicmp(p, seg, len) == 0) {
            return TRUE;
        }
        if (!semi) break;
        p = semi + 1;
    }
    return FALSE;
}

static void AppendSegments(wchar_t* dst, size_t dstCap, size_t* dstLen, const wchar_t* src) {
    if (!src) return;
    const wchar_t* p = src;
    while (*p) {
        while (*p == L';' || *p == L' ') p++;
        if (!*p) break;
        const wchar_t* semi = wcschr(p, L';');
        size_t len = semi ? (size_t)(semi - p) : wcslen(p);
        while (len > 0 && p[len - 1] == L' ') len--;

        if (len > 0 && !SegmentAlreadyPresent(dst, p, len)) {
            size_t needed = (*dstLen > 0 ? 1 : 0) + len;
            if (*dstLen + needed < dstCap) {
                if (*dstLen > 0) {
                    dst[(*dstLen)++] = L';';
                }
                wmemcpy(dst + *dstLen, p, len);
                *dstLen += len;
                dst[*dstLen] = L'\0';
            }
        }
        if (!semi) break;
        p = semi + 1;
    }
}

/* Rebuild current process's Path from HKLM + HKCU up to 32,766 WCHARs. */
__declspec(dllexport) BOOL WINAPI ExplorerPathFix_RepairNow(void) {
    wchar_t* machinePath = ReadRegistryPath(
        HKEY_LOCAL_MACHINE,
        L"SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment"
    );
    wchar_t* userPath = ReadRegistryPath(HKEY_CURRENT_USER, L"Environment");

    if (!machinePath && !userPath) {
        return FALSE;
    }

    wchar_t* merged = (wchar_t*)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, (MAX_ENV_PATH_CHARS + 1) * sizeof(wchar_t));
    BOOL ok = FALSE;
    if (merged) {
        size_t len = 0;
        AppendSegments(merged, MAX_ENV_PATH_CHARS, &len, machinePath);
        AppendSegments(merged, MAX_ENV_PATH_CHARS, &len, userPath);
        if (len > 0) {
            ok = SetEnvironmentVariableW(L"Path", merged);
        }
        HeapFree(GetProcessHeap(), 0, merged);
    }

    if (machinePath) HeapFree(GetProcessHeap(), 0, machinePath);
    if (userPath) HeapFree(GetProcessHeap(), 0, userPath);
    return ok;
}

static BOOL WINAPI Hooked_RegenerateUserEnvironment(PVOID* lpEnvironment, BOOL bUpdate) {
    BOOL res = FALSE;
    if (g_origRegen) {
        res = g_origRegen(lpEnvironment, bUpdate);
    }
    if (bUpdate) {
        ExplorerPathFix_RepairNow();
    }
    return res;
}

/* Locate and patch shell32!RegenerateUserEnvironment in the main executable's IAT. */
static BOOL InstallIatHook(void) {
    HMODULE hExe = GetModuleHandleW(NULL);
    HMODULE hShell32 = GetModuleHandleW(L"shell32.dll");
    if (!hExe || !hShell32) return FALSE;

    FARPROC targetProc = GetProcAddress(hShell32, "RegenerateUserEnvironment");
    if (!targetProc) return FALSE;

    BYTE* base = (BYTE*)hExe;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return FALSE;

    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return FALSE;

    DWORD importRva = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT].VirtualAddress;
    if (importRva == 0) return FALSE;

    IMAGE_IMPORT_DESCRIPTOR* imp = (IMAGE_IMPORT_DESCRIPTOR*)(base + importRva);
    for (; imp->Name != 0; imp++) {
        IMAGE_THUNK_DATA* thunk = (IMAGE_THUNK_DATA*)(base + imp->FirstThunk);
        for (; thunk->u1.Function != 0; thunk++) {
            void** slot = (void**)&thunk->u1.Function;
            if (*slot == (void*)targetProc) {
                DWORD oldProt = 0;
                if (VirtualProtect(slot, sizeof(void*), PAGE_READWRITE, &oldProt)) {
                    g_origRegen = (PFN_RegenerateUserEnvironment)(*slot);
                    g_iatSlot = slot;
                    *slot = (void*)&Hooked_RegenerateUserEnvironment;
                    VirtualProtect(slot, sizeof(void*), oldProt, &oldProt);
                    return TRUE;
                }
            }
        }
    }
    return FALSE;
}

static void RemoveIatHook(void) {
    if (g_iatSlot && g_origRegen) {
        DWORD oldProt = 0;
        if (VirtualProtect(g_iatSlot, sizeof(void*), PAGE_READWRITE, &oldProt)) {
            *g_iatSlot = (void*)g_origRegen;
            VirtualProtect(g_iatSlot, sizeof(void*), oldProt, &oldProt);
        }
        g_iatSlot = NULL;
        g_origRegen = NULL;
    }
}

static DWORD WINAPI ResidentThread(LPVOID param) {
    (void)param;

    /* Hold an extra refcount so DLL stays loaded after SetWindowsHookExW unhooks. */
    wchar_t selfPath[MAX_PATH] = {0};
    HMODULE hPin = NULL;
    if (GetModuleFileNameW(g_hSelf, selfPath, MAX_PATH) > 0) {
        hPin = LoadLibraryW(selfPath);
    }

    InstallIatHook();
    ExplorerPathFix_RepairNow();

    DWORD pid = GetCurrentProcessId();
    wchar_t activeName[128];
    wchar_t unloadName[128];
    wsprintfW(activeName, L"Local\\ExplorerPathFix_Active_%lu", pid);
    wsprintfW(unloadName, L"Local\\ExplorerPathFix_Unload_%lu", pid);

    g_hActiveEvent = CreateEventW(NULL, TRUE, TRUE, activeName);
    g_hUnloadEvent = CreateEventW(NULL, TRUE, FALSE, unloadName);

    if (g_hUnloadEvent) {
        WaitForSingleObject(g_hUnloadEvent, INFINITE);
    }

    RemoveIatHook();
    if (g_hActiveEvent) {
        CloseHandle(g_hActiveEvent);
        g_hActiveEvent = NULL;
    }
    if (g_hUnloadEvent) {
        CloseHandle(g_hUnloadEvent);
        g_hUnloadEvent = NULL;
    }
    InterlockedExchange(&g_initialized, 0);

    if (hPin) {
        FreeLibraryAndExitThread(hPin, 0);
    }
    return 0;
}

/* Exported WH_CALLWNDPROC hook callback used by explorer-path-fix.exe apply. */
__declspec(dllexport) LRESULT CALLBACK ExplorerPathFix_CallWndProc(int nCode, WPARAM wParam, LPARAM lParam) {
    if (InterlockedCompareExchange(&g_initialized, 1, 0) == 0) {
        HANDLE hThread = CreateThread(NULL, 0, ResidentThread, NULL, 0, NULL);
        if (hThread) {
            CloseHandle(hThread);
        }
    }
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        g_hSelf = hModule;
        DisableThreadLibraryCalls(hModule);
    }
    return TRUE;
}
