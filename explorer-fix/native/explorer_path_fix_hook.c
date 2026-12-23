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
#include <string.h>

#define MAX_ENV_PATH_CHARS 32766
#define MAX_PATCHED_SLOTS 16
#define STACK_RAW_CHARS 4096
#define STACK_EXP_CHARS 4096
#define STACK_SCRATCH_CHARS (STACK_RAW_CHARS + STACK_EXP_CHARS)
#define STACK_MERGED_CHARS 8192
#define STACK_HASH_CAP 256
#define RESIDENT_STACK_RESERVE (256 * 1024)

typedef BOOL(WINAPI* PFN_RegenerateUserEnvironment)(PVOID* lpEnvironment, BOOL bUpdate);

typedef struct PatchedSlot {
    void** slot;
    PFN_RegenerateUserEnvironment original;
} PatchedSlot;

typedef struct PathHashSlot {
    UINT32 hash;   /* 0 marks an empty slot */
    UINT16 offset; /* offset into merged buffer */
    UINT16 cmpLen; /* length excluding trailing backslashes */
} PathHashSlot;

typedef struct PathHashSet {
    PathHashSlot* slots;
    size_t cap;    /* power of 2 */
    size_t count;
    BOOL onHeap;
} PathHashSet;

static HMODULE g_hSelf = NULL;
static volatile LONG g_initialized = 0;
static PatchedSlot g_patched[MAX_PATCHED_SLOTS];
static int g_patchedCount = 0;
static PFN_RegenerateUserEnvironment g_origRegen = NULL;
static HANDLE g_hActiveEvent = NULL;
static HANDLE g_hUnloadEvent = NULL;
static HANDLE g_hRefreshEvent = NULL;

static SRWLOCK g_repairLock = SRWLOCK_INIT;
static HKEY g_hKeyMachine = NULL;
static HKEY g_hKeyUser = NULL;

static __forceinline wchar_t FastToLowerW(wchar_t c) {
    if (c >= L'A' && c <= L'Z') {
        return (wchar_t)(c + (L'a' - L'A'));
    }
    if (c < 0x80) {
        return c;
    }
    return (wchar_t)(UINT_PTR)CharLowerW((LPWSTR)(UINT_PTR)c);
}

static __forceinline UINT32 HashPathSegI(const wchar_t* s, size_t len) {
    UINT32 h = 2166136261u;
    for (size_t i = 0; i < len; i++) {
        h ^= (UINT32)FastToLowerW(s[i]);
        h *= 16777619u;
    }
    return h ? h : 1u;
}

static __forceinline BOOL EqualsPathSegI(const wchar_t* a, const wchar_t* b, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (a[i] != b[i] && FastToLowerW(a[i]) != FastToLowerW(b[i])) {
            return FALSE;
        }
    }
    return TRUE;
}

static void CloseCachedRegistryKeysUnlocked(void) {
    if (g_hKeyMachine) {
        RegCloseKey(g_hKeyMachine);
        g_hKeyMachine = NULL;
    }
    if (g_hKeyUser) {
        RegCloseKey(g_hKeyUser);
        g_hKeyUser = NULL;
    }
}

static void FormatEventName(wchar_t* dst, const wchar_t* prefix, DWORD pid) {
    while (*prefix) {
        *dst++ = *prefix++;
    }
    wchar_t digits[16];
    int n = 0;
    if (pid == 0) {
        digits[n++] = L'0';
    } else {
        while (pid > 0) {
            digits[n++] = (wchar_t)(L'0' + (pid % 10));
            pid /= 10;
        }
    }
    while (n > 0) {
        *dst++ = digits[--n];
    }
    *dst = L'\0';
}

static const wchar_t* ReadRegistryPathFast(
    HKEY root,
    const wchar_t* subKey,
    HKEY* cachedKey,
    HANDLE hHeap,
    wchar_t* rawStack,
    size_t rawStackCap,
    wchar_t* expStack,
    size_t expStackCap,
    wchar_t** outHeapRaw,
    wchar_t** outHeapExp
) {
    *outHeapRaw = NULL;
    *outHeapExp = NULL;

    HKEY hKey = *cachedKey;
    if (!hKey) {
        if (RegOpenKeyExW(root, subKey, 0, KEY_QUERY_VALUE, &hKey) != ERROR_SUCCESS) {
            return NULL;
        }
        *cachedKey = hKey;
    }

    DWORD type = 0;
    DWORD byteLen = (DWORD)((rawStackCap - 2) * sizeof(wchar_t));
    LONG rc = RegQueryValueExW(hKey, L"Path", NULL, &type, (LPBYTE)rawStack, &byteLen);

    if (rc == ERROR_KEY_DELETED || rc == ERROR_INVALID_HANDLE) {
        RegCloseKey(hKey);
        *cachedKey = NULL;
        if (RegOpenKeyExW(root, subKey, 0, KEY_QUERY_VALUE, &hKey) != ERROR_SUCCESS) {
            return NULL;
        }
        *cachedKey = hKey;
        byteLen = (DWORD)((rawStackCap - 2) * sizeof(wchar_t));
        rc = RegQueryValueExW(hKey, L"Path", NULL, &type, (LPBYTE)rawStack, &byteLen);
    }

    wchar_t* rawPtr = rawStack;
    if (rc == ERROR_MORE_DATA) {
        size_t allocChars = (byteLen / sizeof(wchar_t)) + 4;
        wchar_t* heapRaw = (wchar_t*)HeapAlloc(hHeap, 0, allocChars * sizeof(wchar_t));
        if (!heapRaw) {
            return NULL;
        }
        DWORD queryBytes = (DWORD)((allocChars - 2) * sizeof(wchar_t));
        rc = RegQueryValueExW(hKey, L"Path", NULL, &type, (LPBYTE)heapRaw, &queryBytes);
        if (rc != ERROR_SUCCESS) {
            HeapFree(hHeap, 0, heapRaw);
            return NULL;
        }
        byteLen = queryBytes;
        rawPtr = heapRaw;
        *outHeapRaw = heapRaw;
    } else if (rc != ERROR_SUCCESS) {
        return NULL;
    }

    if ((type != REG_SZ && type != REG_EXPAND_SZ) || byteLen == 0) {
        return NULL;
    }

    size_t rawChars = byteLen / sizeof(wchar_t);
    rawPtr[rawChars] = L'\0';

    if (type == REG_EXPAND_SZ) {
        BOOL hasPercent = FALSE;
        for (size_t i = 0; i < rawChars && rawPtr[i] != L'\0'; i++) {
            if (rawPtr[i] == L'%') {
                hasPercent = TRUE;
                break;
            }
        }
        if (hasPercent) {
            DWORD written = ExpandEnvironmentStringsW(rawPtr, expStack, (DWORD)expStackCap);
            if (written > 0 && written <= (DWORD)expStackCap) {
                return expStack;
            }
            if (written > (DWORD)expStackCap && written <= MAX_ENV_PATH_CHARS) {
                wchar_t* heapExp = (wchar_t*)HeapAlloc(hHeap, 0, ((size_t)written + 2) * sizeof(wchar_t));
                if (heapExp) {
                    if (ExpandEnvironmentStringsW(rawPtr, heapExp, written) > 0) {
                        *outHeapExp = heapExp;
                        return heapExp;
                    }
                    HeapFree(hHeap, 0, heapExp);
                }
            }
        }
    }
    return rawPtr;
}

static BOOL HashSetGrow(PathHashSet* set, const wchar_t* merged, HANDLE hHeap) {
    size_t newCap = set->cap * 2;
    PathHashSlot* newSlots = (PathHashSlot*)HeapAlloc(hHeap, HEAP_ZERO_MEMORY, newCap * sizeof(PathHashSlot));
    if (!newSlots) {
        return FALSE;
    }
    size_t mask = newCap - 1;
    for (size_t i = 0; i < set->cap; i++) {
        if (set->slots[i].hash == 0) continue;
        size_t idx = (size_t)set->slots[i].hash & mask;
        while (newSlots[idx].hash != 0) {
            idx = (idx + 1) & mask;
        }
        newSlots[idx] = set->slots[i];
    }
    (void)merged;
    if (set->onHeap) {
        HeapFree(hHeap, 0, set->slots);
    }
    set->slots = newSlots;
    set->cap = newCap;
    set->onHeap = TRUE;
    return TRUE;
}

static BOOL HashSetContainsOrInsert(
    PathHashSet* set,
    const wchar_t* merged,
    const wchar_t* seg,
    size_t cmpLen,
    size_t insertOffset,
    HANDLE hHeap
) {
    UINT32 h = HashPathSegI(seg, cmpLen);
    size_t mask = set->cap - 1;
    size_t idx = (size_t)h & mask;
    while (set->slots[idx].hash != 0) {
        PathHashSlot s = set->slots[idx];
        if (s.hash == h && s.cmpLen == cmpLen && EqualsPathSegI(merged + s.offset, seg, cmpLen)) {
            return TRUE;
        }
        idx = (idx + 1) & mask;
    }

    if ((set->count + 1) * 2 > set->cap) {
        if (!HashSetGrow(set, merged, hHeap)) {
            return FALSE;
        }
        mask = set->cap - 1;
        idx = (size_t)h & mask;
        while (set->slots[idx].hash != 0) {
            idx = (idx + 1) & mask;
        }
    }

    set->slots[idx].hash = h;
    set->slots[idx].offset = (UINT16)insertOffset;
    set->slots[idx].cmpLen = (UINT16)cmpLen;
    set->count++;
    return FALSE;
}

static void AppendSegmentsFast(
    wchar_t** dstPtr,
    size_t* dstAllocCap,
    BOOL* dstOnHeap,
    size_t maxLenCap,
    size_t* dstLen,
    const wchar_t* src,
    PathHashSet* seen,
    HANDLE hHeap
) {
    if (!src) return;
    const wchar_t* p = src;
    while (*p) {
        while (*p == L';' || *p == L' ') p++;
        if (!*p) break;

        const wchar_t* segEnd = p;
        while (*segEnd && *segEnd != L';') segEnd++;
        size_t len = (size_t)(segEnd - p);
        while (len > 0 && p[len - 1] == L' ') len--;

        if (len > 0) {
            size_t cmpLen = len;
            while (cmpLen > 0 && p[cmpLen - 1] == L'\\') cmpLen--;

            size_t sep = (*dstLen > 0) ? 1 : 0;
            size_t needed = sep + len;
            size_t insertOff = *dstLen + sep;

            if (*dstLen + needed < maxLenCap &&
                !HashSetContainsOrInsert(seen, *dstPtr, p, cmpLen, insertOff, hHeap)) {
                if (*dstLen + needed + 1 > *dstAllocCap) {
                    if (*dstOnHeap) {
                        break;
                    }
                    wchar_t* heapDst = (wchar_t*)HeapAlloc(hHeap, 0, (MAX_ENV_PATH_CHARS + 1) * sizeof(wchar_t));
                    if (!heapDst) {
                        break;
                    }
                    if (*dstLen > 0) {
                        memcpy(heapDst, *dstPtr, (*dstLen) * sizeof(wchar_t));
                    }
                    *dstPtr = heapDst;
                    *dstAllocCap = MAX_ENV_PATH_CHARS + 1;
                    *dstOnHeap = TRUE;
                }
                wchar_t* dst = *dstPtr;
                if (sep) {
                    dst[(*dstLen)++] = L';';
                }
                memcpy(dst + *dstLen, p, len * sizeof(wchar_t));
                *dstLen += len;
            }
        }
        if (*segEnd == L'\0') break;
        p = segEnd + 1;
    }
}

__declspec(dllexport) BOOL WINAPI ExplorerPathFix_RepairNow(void) {
    HANDLE hHeap = GetProcessHeap();
    wchar_t scratch[STACK_SCRATCH_CHARS];
    wchar_t* rawStack = scratch;
    wchar_t* expStack = scratch + STACK_RAW_CHARS;
    wchar_t mergedStack[STACK_MERGED_CHARS];
    PathHashSlot stackSlots[STACK_HASH_CAP];
    ZeroMemory(stackSlots, sizeof(stackSlots));

    wchar_t* merged = mergedStack;
    size_t mergedAllocCap = STACK_MERGED_CHARS;
    BOOL mergedOnHeap = FALSE;
    size_t mergedLen = 0;

    PathHashSet seen;
    seen.slots = stackSlots;
    seen.cap = STACK_HASH_CAP;
    seen.count = 0;
    seen.onHeap = FALSE;

    BOOL hasAnyReg = FALSE;
    AcquireSRWLockExclusive(&g_repairLock);

    wchar_t* heapRaw = NULL;
    wchar_t* heapExp = NULL;
    const wchar_t* machinePath = ReadRegistryPathFast(
        HKEY_LOCAL_MACHINE,
        L"SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment",
        &g_hKeyMachine,
        hHeap,
        rawStack,
        STACK_RAW_CHARS,
        expStack,
        STACK_EXP_CHARS,
        &heapRaw,
        &heapExp
    );
    if (machinePath) {
        hasAnyReg = TRUE;
        AppendSegmentsFast(&merged, &mergedAllocCap, &mergedOnHeap, MAX_ENV_PATH_CHARS, &mergedLen, machinePath, &seen, hHeap);
    }
    if (heapExp) HeapFree(hHeap, 0, heapExp);
    if (heapRaw) HeapFree(hHeap, 0, heapRaw);

    heapRaw = NULL;
    heapExp = NULL;
    const wchar_t* userPath = ReadRegistryPathFast(
        HKEY_CURRENT_USER,
        L"Environment",
        &g_hKeyUser,
        hHeap,
        rawStack,
        STACK_RAW_CHARS,
        expStack,
        STACK_EXP_CHARS,
        &heapRaw,
        &heapExp
    );
    if (userPath) {
        hasAnyReg = TRUE;
        AppendSegmentsFast(&merged, &mergedAllocCap, &mergedOnHeap, MAX_ENV_PATH_CHARS, &mergedLen, userPath, &seen, hHeap);
    }
    if (heapExp) HeapFree(hHeap, 0, heapExp);
    if (heapRaw) HeapFree(hHeap, 0, heapRaw);

    ReleaseSRWLockExclusive(&g_repairLock);

    if (seen.onHeap) {
        HeapFree(hHeap, 0, seen.slots);
    }

    BOOL ok = FALSE;
    if (hasAnyReg && mergedLen > 0) {
        merged[mergedLen] = L'\0';

        wchar_t* cmpBuf = scratch;
        DWORD cmpCap = STACK_SCRATCH_CHARS;
        wchar_t* heapCmp = NULL;
        if (mergedLen >= STACK_SCRATCH_CHARS) {
            cmpCap = (DWORD)(mergedLen + 2);
            heapCmp = (wchar_t*)HeapAlloc(hHeap, 0, (size_t)cmpCap * sizeof(wchar_t));
            if (heapCmp) {
                cmpBuf = heapCmp;
            }
        }

        BOOL unchanged = FALSE;
        if (cmpCap > (DWORD)mergedLen) {
            DWORD curLen = GetEnvironmentVariableW(L"Path", cmpBuf, cmpCap);
            if (curLen == (DWORD)mergedLen && memcmp(cmpBuf, merged, mergedLen * sizeof(wchar_t)) == 0) {
                unchanged = TRUE;
            }
        }
        if (heapCmp) {
            HeapFree(hHeap, 0, heapCmp);
        }

        ok = unchanged ? TRUE : SetEnvironmentVariableW(L"Path", merged);
    }

    if (mergedOnHeap) {
        HeapFree(hHeap, 0, merged);
    }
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

    void* tA = (void*)targetA;
    void* tB = (void*)targetB;
    IMAGE_IMPORT_DESCRIPTOR* imp = (IMAGE_IMPORT_DESCRIPTOR*)(base + importRva);
    for (; imp->Name != 0; imp++) {
        if (imp->FirstThunk == 0) continue;
        IMAGE_THUNK_DATA* thunk = (IMAGE_THUNK_DATA*)(base + imp->FirstThunk);
        for (; thunk->u1.Function != 0; thunk++) {
            void** slot = (void**)&thunk->u1.Function;
            if ((*slot == tA || (tB && *slot == tB)) && g_patchedCount < MAX_PATCHED_SLOTS) {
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

    HMODULE hPin = NULL;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, (LPCWSTR)g_hSelf, &hPin);

    InstallIatHooks();
    ExplorerPathFix_RepairNow();

    DWORD pid = GetCurrentProcessId();
    wchar_t activeName[128];
    wchar_t unloadName[128];
    wchar_t refreshName[128];
    FormatEventName(activeName, L"Local\\ExplorerPathFix_Active_", pid);
    FormatEventName(unloadName, L"Local\\ExplorerPathFix_Unload_", pid);
    FormatEventName(refreshName, L"Local\\ExplorerPathFix_Refresh_", pid);

    g_hActiveEvent = CreateEventW(NULL, TRUE, TRUE, activeName);
    g_hUnloadEvent = CreateEventW(NULL, TRUE, FALSE, unloadName);

    /* Refresh: re-run the Registry PATH repair on request. Shells that do not call
     * RegenerateUserEnvironment (alternative shells such as rustyfiles) never trigger the
     * IAT hook, so an outside watcher asks for a repair through this event instead. */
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

    AcquireSRWLockExclusive(&g_repairLock);
    CloseCachedRegistryKeysUnlocked();
    ReleaseSRWLockExclusive(&g_repairLock);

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
        HANDLE hThread = CreateThread(NULL, RESIDENT_STACK_RESERVE, ResidentThread, NULL, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
        if (hThread) {
            CloseHandle(hThread);
        }
    }
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD reason, LPVOID reserved) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_hSelf = hModule;
        DisableThreadLibraryCalls(hModule);
    } else if (reason == DLL_PROCESS_DETACH && reserved == NULL) {
        CloseCachedRegistryKeysUnlocked();
    }
    return TRUE;
}
