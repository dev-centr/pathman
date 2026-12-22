/*
 * explorer_path_fix_hook.c
 *
 * Standalone, zero-dependency Win32 DLL that repairs Windows Explorer's silent
 * 4,094-character User PATH drop inside shell32!BuildEnvironmentPath.
 *
 * Verified against Windows 11 26H2 (Build 26300, shell32.dll 10.0.26100.9549):
 *   - shell32.dll exports RegenerateUserEnvironment and SHELL32_RegenerateUserEnvironment
 *   - explorerframe.dll (loaded inside explorer.exe) imports RegenerateUserEnvironment
 *   - Patches IAT across explorer.exe, explorerframe.dll, and twinui.pcshell.dll,
 *     restoring every patched slot cleanly on detach.
 *
 * License: MIT (DevCentr)
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winreg.h>
#include <wchar.h>
#include <stdlib.h>

#define MAX_ENV_PATH_CHARS 32766
#define MAX_PATCHED_SLOTS 16

typedef BOOL(WINAPI* PFN_RegenerateUserEnvironment)(PVOID* lpEnvironment, BOOL bUpdate);

typedef struct PatchedSlot {
    void** slot;
    PFN_RegenerateUserEnvironment original;
} PatchedSlot;

static HMODULE g_hSelf = NULL;
static volatile LONG g_initialized = 0;
static PatchedSlot g_patched[MAX_PATCHED_SLOTS];
static int g_patchedCount = 0;
static PFN_RegenerateUserEnvironment g_origRegen = NULL;
static HANDLE g_hActiveEvent = NULL;
static HANDLE g_hUnloadEvent = NULL;
static HANDLE g_hRefreshEvent = NULL;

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

static void PatchModuleIat(HMODULE hMod, FARPROC targetA, FARPROC targetB) {
    if (!hMod || (!targetA && !targetB)) return;

    BYTE* base = (BYTE*)hMod;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return;

    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return;

    DWORD importRva = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT].VirtualAddress;
    if (importRva == 0) return;

    IMAGE_IMPORT_DESCRIPTOR* imp = (IMAGE_IMPORT_DESCRIPTOR*)(base + importRva);
    for (; imp->Name != 0; imp++) {
        IMAGE_THUNK_DATA* thunk = (IMAGE_THUNK_DATA*)(base + imp->FirstThunk);
        for (; thunk->u1.Function != 0; thunk++) {
            void** slot = (void**)&thunk->u1.Function;
            if ((*slot == (void*)targetA || (targetB && *slot == (void*)targetB)) && g_patchedCount < MAX_PATCHED_SLOTS) {
                DWORD oldProt = 0;
                if (VirtualProtect(slot, sizeof(void*), PAGE_READWRITE, &oldProt)) {
                    PFN_RegenerateUserEnvironment orig = (PFN_RegenerateUserEnvironment)(*slot);
                    if (!g_origRegen) g_origRegen = orig;
                    g_patched[g_patchedCount].slot = slot;
                    g_patched[g_patchedCount].original = orig;
                    g_patchedCount++;
                    *slot = (void*)&Hooked_RegenerateUserEnvironment;
                    VirtualProtect(slot, sizeof(void*), oldProt, &oldProt);
                }
            }
        }
    }
}

static int InstallIatHooks(void) {
    HMODULE hShell32 = GetModuleHandleW(L"shell32.dll");
    if (!hShell32) return 0;

    FARPROC procA = GetProcAddress(hShell32, "RegenerateUserEnvironment");
    FARPROC procB = GetProcAddress(hShell32, "SHELL32_RegenerateUserEnvironment");

    /* Patch explorer.exe AND explorerframe.dll (actual Windows 11 26H2 importer) AND twinui.pcshell.dll */
    PatchModuleIat(GetModuleHandleW(NULL), procA, procB);
    PatchModuleIat(GetModuleHandleW(L"explorerframe.dll"), procA, procB);
    PatchModuleIat(GetModuleHandleW(L"twinui.pcshell.dll"), procA, procB);
    return g_patchedCount;
}

static void RemoveIatHooks(void) {
    for (int i = 0; i < g_patchedCount; i++) {
        if (g_patched[i].slot && g_patched[i].original) {
            DWORD oldProt = 0;
            if (VirtualProtect(g_patched[i].slot, sizeof(void*), PAGE_READWRITE, &oldProt)) {
                *(g_patched[i].slot) = (void*)g_patched[i].original;
                VirtualProtect(g_patched[i].slot, sizeof(void*), oldProt, &oldProt);
            }
        }
    }
    g_patchedCount = 0;
    g_origRegen = NULL;
}

static DWORD WINAPI ResidentThread(LPVOID param) {
    (void)param;

    wchar_t selfPath[MAX_PATH] = {0};
    HMODULE hPin = NULL;
    if (GetModuleFileNameW(g_hSelf, selfPath, MAX_PATH) > 0) {
        hPin = LoadLibraryW(selfPath);
    }

    InstallIatHooks();
    ExplorerPathFix_RepairNow();

    DWORD pid = GetCurrentProcessId();
    wchar_t activeName[128];
    wchar_t unloadName[128];
    wsprintfW(activeName, L"Local\\ExplorerPathFix_Active_%lu", pid);
    wsprintfW(unloadName, L"Local\\ExplorerPathFix_Unload_%lu", pid);

    g_hActiveEvent = CreateEventW(NULL, TRUE, TRUE, activeName);
    g_hUnloadEvent = CreateEventW(NULL, TRUE, FALSE, unloadName);

    /* Refresh: re-run the Registry PATH repair on request. Shells that do not call
     * RegenerateUserEnvironment (alternative shells such as rustyfiles) never trigger the
     * IAT hook, so an outside watcher asks for a repair through this event instead. */
    wchar_t refreshName[128];
    wsprintfW(refreshName, L"Local\\ExplorerPathFix_Refresh_%lu", pid);
    g_hRefreshEvent = CreateEventW(NULL, TRUE, FALSE, refreshName);

    if (g_hUnloadEvent && g_hRefreshEvent) {
        HANDLE waits[2] = { g_hUnloadEvent, g_hRefreshEvent };
        for (;;) {
            DWORD w = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
            if (w == WAIT_OBJECT_0 + 1) {
                ExplorerPathFix_RepairNow();
                ResetEvent(g_hRefreshEvent);
                continue;
            }
            break;
        }
    } else if (g_hUnloadEvent) {
        WaitForSingleObject(g_hUnloadEvent, INFINITE);
    }

    if (g_hRefreshEvent) {
        CloseHandle(g_hRefreshEvent);
        g_hRefreshEvent = NULL;
    }

    RemoveIatHooks();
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
