/*
 * bench_hook.c — Safe throwaway-host benchmark for explorer-path-fix-hook.dll.
 *
 * NEVER touches live explorer.exe, rustyfiles.exe, or arke.exe.
 * NEVER installs Windows hooks or modifies Registry / scheduled tasks.
 *
 * Measures:
 *   a) Initial LoadLibraryW + ExplorerPathFix_RepairNow latency (50 iterations)
 *   b) Repeated ExplorerPathFix_RepairNow refresh latency (200 iterations)
 *   c) Event-signaled Local\ExplorerPathFix_Refresh_<pid> round-trip (50 iterations)
 *   d) Idle overhead over 1000 ms (private working set delta, private commit delta, CPU ms)
 *   e) Folder-listing + SHGetFileInfoW icon-resolution over 500 temp files BEFORE vs AFTER
 *
 * License: MIT (DevCentr)
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <objbase.h>
#include <psapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>
#include <stdint.h>

#define ITER_LOAD_REPAIR    50
#define ITER_REFRESH        200
#define ITER_EVENT_RT       50
#define IDLE_WINDOW_MS      1000
#define BENCH_FILE_COUNT    500
#define BENCH_EXE_COUNT     50
#define FOLDER_PASSES       3
#define MAX_PATH_BUF        32768

typedef BOOL(WINAPI* PFN_RepairNow)(void);
typedef LRESULT(CALLBACK* PFN_CallWndProc)(int nCode, WPARAM wParam, LPARAM lParam);

typedef struct BenchProcessMemoryCountersEx2 {
    DWORD   cb;
    DWORD   PageFaultCount;
    SIZE_T  PeakWorkingSetSize;
    SIZE_T  WorkingSetSize;
    SIZE_T  QuotaPeakPagedPoolUsage;
    SIZE_T  QuotaPagedPoolUsage;
    SIZE_T  QuotaPeakNonPagedPoolUsage;
    SIZE_T  QuotaNonPagedPoolUsage;
    SIZE_T  PagefileUsage;
    SIZE_T  PeakPagefileUsage;
    SIZE_T  PrivateUsage;
    SIZE_T  PrivateWorkingSetSize;
    ULONG64 SharedCommitUsage;
} BenchProcessMemoryCountersEx2;

typedef struct LatencyStats {
    double minUs;
    double medianUs;
    double p95Us;
    double maxUs;
} LatencyStats;

static double g_qpcFreqToUs = 0.0;

static void InitTimer(void) {
    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    g_qpcFreqToUs = 1000000.0 / (double)freq.QuadPart;
}

static LARGE_INTEGER NowQpc(void) {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return t;
}

static double ElapsedUs(LARGE_INTEGER start, LARGE_INTEGER end) {
    return (double)(end.QuadPart - start.QuadPart) * g_qpcFreqToUs;
}

static int CompareDouble(const void* a, const void* b) {
    double da = *(const double*)a;
    double db = *(const double*)b;
    if (da < db) return -1;
    if (da > db) return 1;
    return 0;
}

static LatencyStats ComputeStats(double* samples, size_t n) {
    LatencyStats s = {0};
    if (n == 0) return s;
    qsort(samples, n, sizeof(double), CompareDouble);
    s.minUs = samples[0];
    if ((n & 1) == 1) {
        s.medianUs = samples[n / 2];
    } else {
        s.medianUs = (samples[n / 2 - 1] + samples[n / 2]) * 0.5;
    }
    size_t p95Idx = (size_t)((0.95 * (double)(n - 1)) + 0.5);
    if (p95Idx >= n) p95Idx = n - 1;
    s.p95Us = samples[p95Idx];
    s.maxUs = samples[n - 1];
    return s;
}

static uint64_t HashWideString64(const wchar_t* s, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    const unsigned char* p = (const unsigned char*)s;
    size_t bytes = len * sizeof(wchar_t);
    for (size_t i = 0; i < bytes; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static BOOL ReadMemoryMetrics(SIZE_T* outPrivWs, SIZE_T* outPrivUsage, BOOL* outUsedEx2) {
    BenchProcessMemoryCountersEx2 pmc2;
    ZeroMemory(&pmc2, sizeof(pmc2));
    pmc2.cb = sizeof(pmc2);
    if (GetProcessMemoryInfo(GetCurrentProcess(), (PPROCESS_MEMORY_COUNTERS)&pmc2, sizeof(pmc2))) {
        *outPrivWs = pmc2.PrivateWorkingSetSize;
        *outPrivUsage = pmc2.PrivateUsage;
        if (outUsedEx2) *outUsedEx2 = TRUE;
        return TRUE;
    }

    PROCESS_MEMORY_COUNTERS_EX pmcEx;
    ZeroMemory(&pmcEx, sizeof(pmcEx));
    pmcEx.cb = sizeof(pmcEx);
    if (GetProcessMemoryInfo(GetCurrentProcess(), (PPROCESS_MEMORY_COUNTERS)&pmcEx, sizeof(pmcEx))) {
        *outPrivWs = pmcEx.PrivateUsage;
        *outPrivUsage = pmcEx.PrivateUsage;
        if (outUsedEx2) *outUsedEx2 = FALSE;
        return TRUE;
    }
    return FALSE;
}

static double GetCpuTimeMs(void) {
    FILETIME ftCreate, ftExit, ftKernel, ftUser;
    if (!GetProcessTimes(GetCurrentProcess(), &ftCreate, &ftExit, &ftKernel, &ftUser)) {
        return 0.0;
    }
    ULARGE_INTEGER k, u;
    k.LowPart = ftKernel.dwLowDateTime;
    k.HighPart = ftKernel.dwHighDateTime;
    u.LowPart = ftUser.dwLowDateTime;
    u.HighPart = ftUser.dwHighDateTime;
    return (double)(k.QuadPart + u.QuadPart) / 10000.0;
}

static void GetExeDir(wchar_t* outDir, size_t cap) {
    DWORD n = GetModuleFileNameW(NULL, outDir, (DWORD)cap);
    if (n == 0 || n >= cap) {
        outDir[0] = L'.';
        outDir[1] = L'\0';
        return;
    }
    wchar_t* lastSlash = wcsrchr(outDir, L'\\');
    if (lastSlash) {
        *lastSlash = L'\0';
    }
}

static BOOL CreateTempBenchDir(const wchar_t* exeDir, wchar_t* outDir, size_t outCap) {
    wchar_t tempRoot[MAX_PATH];
    DWORD n = GetTempPathW(MAX_PATH, tempRoot);
    if (n == 0 || n >= MAX_PATH) return FALSE;

    DWORD pid = GetCurrentProcessId();
    swprintf_s(outDir, outCap, L"%lspathman_bench_%lu", tempRoot, pid);
    if (!CreateDirectoryW(outDir, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) {
        return FALSE;
    }

    /* Choose small .exe source to copy */
    wchar_t exeSrc[MAX_PATH];
    swprintf_s(exeSrc, MAX_PATH, L"%ls\\test_host.exe", exeDir);
    if (GetFileAttributesW(exeSrc) == INVALID_FILE_ATTRIBUTES) {
        if (GetModuleFileNameW(NULL, exeSrc, MAX_PATH) == 0) {
            return FALSE;
        }
    }

    const int txtCount = BENCH_FILE_COUNT - BENCH_EXE_COUNT;
    const char payload[] = "pathman-bench\r\n";
    wchar_t filePath[MAX_PATH];

    for (int i = 0; i < txtCount; i++) {
        swprintf_s(filePath, MAX_PATH, L"%ls\\file_%03d.txt", outDir, i);
        HANDLE h = CreateFileW(filePath, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h == INVALID_HANDLE_VALUE) return FALSE;
        DWORD written = 0;
        WriteFile(h, payload, (DWORD)(sizeof(payload) - 1), &written, NULL);
        CloseHandle(h);
    }

    for (int i = 0; i < BENCH_EXE_COUNT; i++) {
        swprintf_s(filePath, MAX_PATH, L"%ls\\app_%03d.exe", outDir, i);
        if (!CopyFileW(exeSrc, filePath, FALSE)) {
            return FALSE;
        }
    }
    return TRUE;
}

static void CleanupTempBenchDir(const wchar_t* dir) {
    wchar_t pattern[MAX_PATH];
    swprintf_s(pattern, MAX_PATH, L"%ls\\*", dir);

    WIN32_FIND_DATAW fd;
    HANDLE hFind = FindFirstFileW(pattern, &fd);
    if (hFind != INVALID_HANDLE_VALUE) {
        wchar_t fullPath[MAX_PATH];
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) {
                continue;
            }
            swprintf_s(fullPath, MAX_PATH, L"%ls\\%ls", dir, fd.cFileName);
            DeleteFileW(fullPath);
        } while (FindNextFileW(hFind, &fd));
        FindClose(hFind);
    }
    RemoveDirectoryW(dir);
}

static double TimeFolderListingAndIcons(const wchar_t* dir, int* outCount) {
    wchar_t pattern[MAX_PATH];
    swprintf_s(pattern, MAX_PATH, L"%ls\\*", dir);

    int count = 0;
    wchar_t fullPath[MAX_PATH];
    WIN32_FIND_DATAW fd;
    SHFILEINFOW sfi;

    LARGE_INTEGER t0 = NowQpc();
    HANDLE hFind = FindFirstFileW(pattern, &fd);
    if (hFind != INVALID_HANDLE_VALUE) {
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) {
                continue;
            }
            swprintf_s(fullPath, MAX_PATH, L"%ls\\%ls", dir, fd.cFileName);
            ZeroMemory(&sfi, sizeof(sfi));
            if (SHGetFileInfoW(fullPath, 0, &sfi, sizeof(sfi), SHGFI_ICON | SHGFI_SMALLICON)) {
                if (sfi.hIcon) {
                    DestroyIcon(sfi.hIcon);
                }
            }
            count++;
        } while (FindNextFileW(hFind, &fd));
        FindClose(hFind);
    }
    LARGE_INTEGER t1 = NowQpc();

    if (outCount) *outCount = count;
    return ElapsedUs(t0, t1) / 1000.0;
}

static double MeasureFolderMedianMs(const wchar_t* dir, int* outCount) {
    double passes[FOLDER_PASSES];
    int count = 0;
    for (int i = 0; i < FOLDER_PASSES; i++) {
        int c = 0;
        passes[i] = TimeFolderListingAndIcons(dir, &c);
        count = c;
    }
    qsort(passes, FOLDER_PASSES, sizeof(double), CompareDouble);
    if (outCount) *outCount = count;
    return passes[FOLDER_PASSES / 2];
}

int wmain(int argc, wchar_t** argv) {
    InitTimer();

    wchar_t exeDir[MAX_PATH];
    GetExeDir(exeDir, MAX_PATH);

    wchar_t dllPath[MAX_PATH];
    if (argc >= 2) {
        if (!GetFullPathNameW(argv[1], MAX_PATH, dllPath, NULL)) {
            wcsncpy_s(dllPath, MAX_PATH, argv[1], _TRUNCATE);
        }
    } else {
        swprintf_s(dllPath, MAX_PATH, L"%ls\\explorer-path-fix-hook.dll", exeDir);
    }

    if (GetFileAttributesW(dllPath) == INVALID_FILE_ATTRIBUTES) {
        wprintf(L"[bench_hook] FAIL: hook DLL not found: %ls\n", dllPath);
        return 1;
    }

    HRESULT hrCom = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hrCom)) {
        wprintf(L"[bench_hook] FAIL: CoInitializeEx failed (0x%08lx)\n", (unsigned long)hrCom);
        return 1;
    }

    wprintf(L"[bench_hook] DLL: %ls\n", dllPath);

    wchar_t tempDir[MAX_PATH];
    if (!CreateTempBenchDir(exeDir, tempDir, MAX_PATH)) {
        wprintf(L"[bench_hook] FAIL: failed to create %d-file temp directory\n", BENCH_FILE_COUNT);
        CoUninitialize();
        return 1;
    }

    int exitCode = 0;
    wchar_t* pathBuf = (wchar_t*)malloc(MAX_PATH_BUF * sizeof(wchar_t));
    if (!pathBuf) {
        wprintf(L"[bench_hook] FAIL: out of memory\n");
        CleanupTempBenchDir(tempDir);
        CoUninitialize();
        return 1;
    }

    /* Warmup + (e)-BEFORE: folder listing + icon resolution before loading hook DLL */
    int beforeCount = 0;
    (void)TimeFolderListingAndIcons(tempDir, &beforeCount);
    double folderBeforeMs = MeasureFolderMedianMs(tempDir, &beforeCount);
    if (beforeCount != BENCH_FILE_COUNT) {
        wprintf(L"[bench_hook] FAIL: expected %d temp files, saw %d\n", BENCH_FILE_COUNT, beforeCount);
        exitCode = 2;
        goto cleanup;
    }

    /* (a) Initial LoadLibraryW + ExplorerPathFix_RepairNow (50 iterations) */
    double loadSamples[ITER_LOAD_REPAIR];
    DWORD handlesBeforeLoad = 0;
    DWORD handlesAfterLoad = 0;
    DWORD restoredPathLen = 0;
    uint64_t restoredPathHash = 0;

    GetProcessHandleCount(GetCurrentProcess(), &handlesBeforeLoad);
    for (int i = 0; i < ITER_LOAD_REPAIR; i++) {
        SetEnvironmentVariableW(L"Path", L"C:\\Windows\\System32");

        LARGE_INTEGER t0 = NowQpc();
        HMODULE hMod = LoadLibraryW(dllPath);
        if (!hMod) {
            wprintf(L"[bench_hook] FAIL: LoadLibraryW failed at iter %d (err %lu)\n", i, GetLastError());
            exitCode = 3;
            goto cleanup;
        }
        PFN_RepairNow repair = (PFN_RepairNow)GetProcAddress(hMod, "ExplorerPathFix_RepairNow");
        if (!repair) {
            wprintf(L"[bench_hook] FAIL: missing ExplorerPathFix_RepairNow\n");
            FreeLibrary(hMod);
            exitCode = 3;
            goto cleanup;
        }
        BOOL ok = repair();
        LARGE_INTEGER t1 = NowQpc();

        DWORD curLen = GetEnvironmentVariableW(L"Path", pathBuf, MAX_PATH_BUF);
        if (!ok || curLen <= 25) {
            wprintf(L"[bench_hook] FAIL: RepairNow failed at iter %d (ok=%d, len=%lu)\n", i, (int)ok, curLen);
            FreeLibrary(hMod);
            exitCode = 3;
            goto cleanup;
        }
        if (i == 0) {
            restoredPathLen = curLen;
            restoredPathHash = HashWideString64(pathBuf, curLen);
        }
        FreeLibrary(hMod);
        loadSamples[i] = ElapsedUs(t0, t1);
    }
    GetProcessHandleCount(GetCurrentProcess(), &handlesAfterLoad);
    LatencyStats loadStats = ComputeStats(loadSamples, ITER_LOAD_REPAIR);

    /* (b) Repeated ExplorerPathFix_RepairNow refresh latency (200 iterations) */
    double refreshSamples[ITER_REFRESH];
    HMODULE hRefreshMod = LoadLibraryW(dllPath);
    if (!hRefreshMod) {
        wprintf(L"[bench_hook] FAIL: LoadLibraryW failed for refresh bench (err %lu)\n", GetLastError());
        exitCode = 4;
        goto cleanup;
    }
    PFN_RepairNow repairFn = (PFN_RepairNow)GetProcAddress(hRefreshMod, "ExplorerPathFix_RepairNow");
    if (!repairFn) {
        wprintf(L"[bench_hook] FAIL: missing ExplorerPathFix_RepairNow\n");
        FreeLibrary(hRefreshMod);
        exitCode = 4;
        goto cleanup;
    }
    for (int i = 0; i < ITER_REFRESH; i++) {
        LARGE_INTEGER t0 = NowQpc();
        BOOL ok = repairFn();
        LARGE_INTEGER t1 = NowQpc();
        if (!ok) {
            wprintf(L"[bench_hook] FAIL: repeated RepairNow returned FALSE at iter %d\n", i);
            FreeLibrary(hRefreshMod);
            exitCode = 4;
            goto cleanup;
        }
        refreshSamples[i] = ElapsedUs(t0, t1);
    }
    FreeLibrary(hRefreshMod);
    LatencyStats refreshStats = ComputeStats(refreshSamples, ITER_REFRESH);

    /* (d) Idle overhead over 1000 ms window (with hook DLL loaded and waiter thread running) */
    SIZE_T privWsBeforeLoad = 0, privUsageBeforeLoad = 0;
    BOOL usedEx2 = FALSE;
    ReadMemoryMetrics(&privWsBeforeLoad, &privUsageBeforeLoad, &usedEx2);

    HMODULE hResident = LoadLibraryW(dllPath);
    if (!hResident) {
        wprintf(L"[bench_hook] FAIL: LoadLibraryW failed for resident bench (err %lu)\n", GetLastError());
        exitCode = 5;
        goto cleanup;
    }
    PFN_CallWndProc callWnd = (PFN_CallWndProc)GetProcAddress(hResident, "ExplorerPathFix_CallWndProc");
    if (!callWnd) {
        wprintf(L"[bench_hook] FAIL: missing ExplorerPathFix_CallWndProc\n");
        FreeLibrary(hResident);
        exitCode = 5;
        goto cleanup;
    }

    /* Call directly in this throwaway process — never installs a global/external hook */
    callWnd(HC_ACTION, 0, 0);

    DWORD pid = GetCurrentProcessId();
    wchar_t activeName[128], unloadName[128], refreshName[128];
    swprintf_s(activeName, 128, L"Local\\ExplorerPathFix_Active_%lu", pid);
    swprintf_s(unloadName, 128, L"Local\\ExplorerPathFix_Unload_%lu", pid);
    swprintf_s(refreshName, 128, L"Local\\ExplorerPathFix_Refresh_%lu", pid);

    BOOL active = FALSE;
    for (int i = 0; i < 200; i++) {
        HANDLE hAct = OpenEventW(SYNCHRONIZE, FALSE, activeName);
        if (hAct) {
            DWORD w = WaitForSingleObject(hAct, 0);
            CloseHandle(hAct);
            if (w == WAIT_OBJECT_0) {
                active = TRUE;
                break;
            }
        }
        Sleep(10);
    }
    if (!active) {
        wprintf(L"[bench_hook] FAIL: ResidentThread did not signal Active event\n");
        FreeLibrary(hResident);
        exitCode = 5;
        goto cleanup;
    }

    SIZE_T privWsIdleStart = 0, privUsageIdleStart = 0;
    SIZE_T privWsIdleEnd = 0, privUsageIdleEnd = 0;
    ReadMemoryMetrics(&privWsIdleStart, &privUsageIdleStart, NULL);
    double cpuStartMs = GetCpuTimeMs();
    Sleep(IDLE_WINDOW_MS);
    double cpuEndMs = GetCpuTimeMs();
    ReadMemoryMetrics(&privWsIdleEnd, &privUsageIdleEnd, NULL);

    double privWsLoadDeltaKb = (double)((int64_t)privWsIdleEnd - (int64_t)privWsBeforeLoad) / 1024.0;
    double privWsIdleDeltaKb = (double)((int64_t)privWsIdleEnd - (int64_t)privWsIdleStart) / 1024.0;
    double privCommitLoadDeltaKb = (double)((int64_t)privUsageIdleEnd - (int64_t)privUsageBeforeLoad) / 1024.0;
    double idleCpuMs = cpuEndMs - cpuStartMs;

    LatencyStats eventStats = {0};
    double folderAfterMs = 0.0;
    double folderDeltaMs = 0.0;
    double folderDeltaPct = 0.0;

    /* (c) Event-signaled Local\ExplorerPathFix_Refresh_<pid> round-trip (50 iterations) */
    double eventSamples[ITER_EVENT_RT];
    HANDLE hRefreshEv = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, refreshName);
    if (!hRefreshEv) {
        wprintf(L"[bench_hook] FAIL: could not open refresh event (err %lu)\n", GetLastError());
        exitCode = 6;
        goto unload;
    }
    for (int i = 0; i < ITER_EVENT_RT; i++) {
        SetEnvironmentVariableW(L"Path", L"C:\\Windows\\System32");

        LARGE_INTEGER t0 = NowQpc();
        if (!SetEvent(hRefreshEv)) {
            wprintf(L"[bench_hook] FAIL: SetEvent(refresh) failed at iter %d\n", i);
            CloseHandle(hRefreshEv);
            exitCode = 6;
            goto unload;
        }
        BOOL done = FALSE;
        LARGE_INTEGER cur;
        for (;;) {
            if (WaitForSingleObject(hRefreshEv, 0) != WAIT_OBJECT_0) {
                done = TRUE;
                break;
            }
            cur = NowQpc();
            if (ElapsedUs(t0, cur) > 2000000.0) {
                break;
            }
            SwitchToThread();
        }
        LARGE_INTEGER t1 = NowQpc();

        DWORD curLen = GetEnvironmentVariableW(L"Path", NULL, 0);
        if (!done || curLen <= 25) {
            wprintf(L"[bench_hook] FAIL: Refresh event round-trip failed at iter %d (done=%d, len=%lu)\n",
                    i, (int)done, curLen);
            CloseHandle(hRefreshEv);
            exitCode = 6;
            goto unload;
        }
        eventSamples[i] = ElapsedUs(t0, t1);
    }
    CloseHandle(hRefreshEv);
    eventStats = ComputeStats(eventSamples, ITER_EVENT_RT);

    /* (e)-AFTER: folder listing + icon resolution WITH hook DLL loaded and active */
    int afterCount = 0;
    folderAfterMs = MeasureFolderMedianMs(tempDir, &afterCount);
    if (afterCount != BENCH_FILE_COUNT) {
        wprintf(L"[bench_hook] FAIL: expected %d temp files after load, saw %d\n", BENCH_FILE_COUNT, afterCount);
        exitCode = 7;
        goto unload;
    }
    folderDeltaMs = folderAfterMs - folderBeforeMs;
    folderDeltaPct = (folderBeforeMs > 0.0) ? (folderDeltaMs / folderBeforeMs) * 100.0 : 0.0;

unload:
    /* Clean unload of ResidentThread and DLL */
    BOOL activeGone = FALSE;
    HANDLE hUnload = OpenEventW(EVENT_MODIFY_STATE, FALSE, unloadName);
    if (hUnload) {
        SetEvent(hUnload);
        CloseHandle(hUnload);
        for (int i = 0; i < 200; i++) {
            HANDLE hAct = OpenEventW(SYNCHRONIZE, FALSE, activeName);
            if (!hAct) {
                activeGone = TRUE;
                break;
            }
            CloseHandle(hAct);
            Sleep(10);
        }
    }
    FreeLibrary(hResident);

    BOOL cleanUnloaded = FALSE;
    for (int i = 0; i < 200; i++) {
        if (GetModuleHandleW(dllPath) == NULL) {
            cleanUnloaded = TRUE;
            break;
        }
        Sleep(5);
    }

    if (exitCode == 0) {
        long handleDelta = (long)handlesAfterLoad - (long)handlesBeforeLoad;
        wprintf(L"\n=== explorer-path-fix-hook.dll Benchmark Results ===\n");
        wprintf(L"Restored Path check     : len=%lu fnv1a64=0x%016llx\n",
                restoredPathLen, (unsigned long long)restoredPathHash);
        wprintf(L"(a) Load + RepairNow    : n=%d  min=%.2f us  median=%.2f us  p95=%.2f us  max=%.2f us  (handle_delta=%ld)\n",
                ITER_LOAD_REPAIR, loadStats.minUs, loadStats.medianUs, loadStats.p95Us, loadStats.maxUs, handleDelta);
        wprintf(L"(b) Repeated RepairNow  : n=%d  min=%.2f us  median=%.2f us  p95=%.2f us  max=%.2f us\n",
                ITER_REFRESH, refreshStats.minUs, refreshStats.medianUs, refreshStats.p95Us, refreshStats.maxUs);
        wprintf(L"(c) Refresh event RT    : n=%d  min=%.2f us  median=%.2f us  p95=%.2f us  max=%.2f us\n",
                ITER_EVENT_RT, eventStats.minUs, eventStats.medianUs, eventStats.p95Us, eventStats.maxUs);
        wprintf(L"(d) Idle (%d ms)      : priv_ws_delta_vs_preload=%.2f KB (%ls)  priv_ws_delta_idle=%.2f KB  priv_commit_delta=%.2f KB  cpu=%.3f ms\n",
                IDLE_WINDOW_MS, privWsLoadDeltaKb, usedEx2 ? L"PrivateWorkingSetSize" : L"PrivateUsage-fallback",
                privWsIdleDeltaKb, privCommitLoadDeltaKb, idleCpuMs);
        wprintf(L"(e) Folder+Icons (%d)   : before=%.3f ms  after=%.3f ms  delta=%+.3f ms (%+.2f%%)\n",
                BENCH_FILE_COUNT, folderBeforeMs, folderAfterMs, folderDeltaMs, folderDeltaPct);
        wprintf(L"Clean unload            : active_gone=%d  module_unloaded=%d\n",
                (int)activeGone, (int)cleanUnloaded);
        if (!activeGone || !cleanUnloaded) {
            wprintf(L"[bench_hook] WARN: DLL did not report full clean unload\n");
            exitCode = 8;
        }
    }

cleanup:
    free(pathBuf);
    CleanupTempBenchDir(tempDir);
    CoUninitialize();
    return exitCode;
}
