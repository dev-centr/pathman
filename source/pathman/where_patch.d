module pathman.where_patch;

import pathman.registry;
import pathman.shims;
import std.algorithm : canFind, endsWith;
import std.array : replace;
import std.file : copy, exists, isFile, mkdirRecurse, readText, remove, rename, thisExePath, write;
import std.format : format;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.process : environment;
import std.string : indexOf, strip, toLower;

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16z, toUTF8;

    private enum string MARKER_BEGIN = "# >>> pathman where-patch >>>";
    private enum string MARKER_END   = "# <<< pathman where-patch <<<";
    private enum string MACHINE_WHERE_OWNER = "pathman-where";
    private enum string NOTICE_MUTEX_NAME = `Local\DevCentr.Pathman.WhereNoticeDialog`;

    // Win32 Activation Context & TaskDialogIndirect bindings (ComCtl32 v6 via shell32.dll resource #124)
    private enum DWORD ACTCTX_FLAG_RESOURCE_NAME_VALID_VAL = 0x008;
    private enum DWORD TDF_ALLOW_DIALOG_CANCELLATION_VAL = 0x0008;
    private enum DWORD CREATE_NO_WINDOW_VAL = 0x08000000;
    private enum DWORD DETACHED_PROCESS_VAL = 0x00000008;
    private enum int ID_COOL_BUTTON = 1001;

    private struct ACTCTXW_LOCAL
    {
        ULONG cbSize;
        DWORD dwFlags;
        LPCWSTR lpSource;
        USHORT wProcessorArchitecture;
        LANGID wLangId;
        LPCWSTR lpAssemblyDirectory;
        LPCWSTR lpResourceName;
        LPCWSTR lpApplicationName;
        HMODULE hModule;
    }

    private align(1) struct TASKDIALOG_BUTTON_LOCAL
    {
        int nButtonID;
        const(wchar)* pszButtonText;
    }

    private align(1) struct TASKDIALOGCONFIG_LOCAL
    {
        UINT cbSize;
        HWND hwndParent;
        HINSTANCE hInstance;
        DWORD dwFlags;
        DWORD dwCommonButtons;
        const(wchar)* pszWindowTitle;
        const(wchar)* pszMainIcon;
        const(wchar)* pszMainInstruction;
        const(wchar)* pszContent;
        UINT cButtons;
        const(TASKDIALOG_BUTTON_LOCAL)* pButtons;
        int nDefaultButton;
        UINT cRadioButtons;
        const(TASKDIALOG_BUTTON_LOCAL)* pRadioButtons;
        int nDefaultRadioButton;
        const(wchar)* pszVerificationText;
        const(wchar)* pszExpandedInformation;
        const(wchar)* pszExpandedControlText;
        const(wchar)* pszCollapsedControlText;
        const(wchar)* pszFooterIcon;
        const(wchar)* pszFooter;
        void* pfCallback;
        LONG_PTR lpCallbackData;
        UINT cxWidth;
    }

    private extern (Windows)
    {
        HANDLE CreateActCtxW(ACTCTXW_LOCAL* pActCtx);
        BOOL ActivateActCtx(HANDLE hActCtx, ULONG_PTR* lpCookie);
        BOOL DeactivateActCtx(DWORD dwFlags, ULONG_PTR ulCookie);
        void ReleaseActCtx(HANDLE hActCtx);
        BOOL ProcessIdToSessionId(DWORD dwProcessId, DWORD* pSessionId);
    }

    private alias TaskDialogIndirectFn = extern (Windows) HRESULT function(
        const(TASKDIALOGCONFIG_LOCAL)* pTaskConfig,
        int* pnButton,
        int* pnRadioButton,
        BOOL* pfVerificationFlagChecked
    );
}

struct WherePatchStatus
{
    bool ps51Patched;
    bool pwsh7Patched;
    bool machineWhereInstalled;
    bool noticeDismissed;
    string ps51ProfilePath;
    string pwsh7ProfilePath;
    string machineWherePath;
}

string whereNoticeDismissedFile()
{
    return buildPath(pathmanStateDir(), "where-notice-dismissed");
}

bool isWhereNoticeDismissed()
{
    return exists(whereNoticeDismissedFile());
}

void markWhereNoticeDismissed()
{
    auto p = whereNoticeDismissedFile();
    auto parent = dirName(p);
    if (!exists(parent)) mkdirRecurse(parent);
    write(p, "dismissed=true\n");
}

void resetWhereNoticeDismissed()
{
    auto p = whereNoticeDismissedFile();
    if (exists(p)) remove(p);
}

string userDocumentsDir()
{
    string home = environment.get("USERPROFILE", "");
    if (!home.length) return ".";
    return buildNormalizedPath(buildPath(home, "Documents"));
}

string ps51ProfilePath()
{
    return buildNormalizedPath(buildPath(userDocumentsDir(), "WindowsPowerShell", "profile.ps1"));
}

string pwsh7ProfilePath()
{
    return buildNormalizedPath(buildPath(userDocumentsDir(), "PowerShell", "profile.ps1"));
}

string machineWhereExePath()
{
    return buildNormalizedPath(buildPath(canonicalShimDir(ShimScope.machine), "where.exe"));
}

string machineWhereManifestPath()
{
    return buildNormalizedPath(buildPath(canonicalShimDir(ShimScope.machine), "where.shim.kdl"));
}

private bool profileHasPatch(string profilePath)
{
    if (!exists(profilePath) || !isFile(profilePath))
        return false;
    try
    {
        return readText(profilePath).canFind("# >>> pathman where-patch >>>");
    }
    catch (Exception)
    {
        return false;
    }
}

WherePatchStatus getWherePatchStatus()
{
    WherePatchStatus st;
    st.ps51ProfilePath = ps51ProfilePath();
    st.pwsh7ProfilePath = pwsh7ProfilePath();
    st.machineWherePath = machineWhereExePath();
    st.ps51Patched = profileHasPatch(st.ps51ProfilePath);
    st.pwsh7Patched = profileHasPatch(st.pwsh7ProfilePath);
    st.noticeDismissed = isWhereNoticeDismissed();

    string mf = machineWhereManifestPath();
    if (exists(mf) && exists(st.machineWherePath))
    {
        try
        {
            auto parsed = parseShimManifestFile(mf);
            st.machineWhereInstalled = (parsed.owner == "pathman-where");
        }
        catch (Exception) {}
    }
    return st;
}

/// Build the idempotent PowerShell profile snippet that fixes `where` while preserving `| where { ... }` pipelines.
string buildPowerShellWhereBlock(string pathmanExeHint = "")
{
    string exeLine = pathmanExeHint.length
        ? format(`    $__pm = '%s'`, pathmanExeHint.replace("'", "''"))
        : `    $__pm = ''`;

    return format(q"PS1
# >>> pathman where-patch >>>
# Patched by DevCentr Pathman: makes `where <cmd>` resolve executables in PowerShell/pwsh
# (just like cmd.exe already did natively) while preserving `<items> | where { ... }` pipeline filtering.
Remove-Item Alias:where -Force -ErrorAction SilentlyContinue

function global:__Pathman-InvokeWhereNotice {
    if ($env:CI -eq 'true' -or $env:PATHMAN_NO_WHERE_NOTICE -eq '1') { return }
    $__flag = Join-Path $env:LOCALAPPDATA 'pathman\where-notice-dismissed'
    if (Test-Path -LiteralPath $__flag) { return }
%s
    if (-not $__pm -or -not (Test-Path -LiteralPath $__pm)) {
        $__cmd = Get-Command pathman.exe -ErrorAction SilentlyContinue
        if ($__cmd) { $__pm = $__cmd.Source }
    }
    if ($__pm -and (Test-Path -LiteralPath $__pm)) {
        try {
            $__psi = New-Object System.Diagnostics.ProcessStartInfo
            $__psi.FileName = $__pm
            $__psi.Arguments = '--show-where-notice'
            $__psi.UseShellExecute = $false
            $__psi.CreateNoWindow = $true
            [void][System.Diagnostics.Process]::Start($__psi)
        } catch { }
    }
}

function global:__Pathman-ShowWhereBanner {
    Write-Host ''
    Write-Host '[Pathman] PowerShell / pwsh `where` is patched to find executables!' -ForegroundColor Cyan
    Write-Host '          - Direct lookup : where <pattern>  (applies to PowerShell/pwsh; cmd.exe already worked natively)' -ForegroundColor Gray
    Write-Host '          - Pipeline safe : <items> | where { ... }  still forwards to Where-Object automatically' -ForegroundColor Gray
    Write-Host '          - Shim-aware    : path which <cmd>  shows .shim.kdl real targets and truncated entries' -ForegroundColor Gray
    Write-Host ''
}

function global:where {
    if ($MyInvocation.ExpectingInput) {
        $input | Microsoft.PowerShell.Core\Where-Object @args
        return
    }
    $__sysWhere = Join-Path $env:SystemRoot 'System32\where.exe'
    if ($args.Count -eq 0 -or ($args.Count -eq 1 -and ($args[0] -eq '/?' -or $args[0] -eq '--help' -or $args[0] -eq '-h'))) {
        __Pathman-ShowWhereBanner
        & $__sysWhere '/?'
        return
    }
    & $__sysWhere @args
}

function global:where.exe {
    $__sysWhere = Join-Path $env:SystemRoot 'System32\where.exe'
    if ($args.Count -eq 0 -or ($args.Count -eq 1 -and ($args[0] -eq '/?' -or $args[0] -eq '--help' -or $args[0] -eq '-h'))) {
        __Pathman-ShowWhereBanner
        & $__sysWhere @args
        return
    }
    __Pathman-InvokeWhereNotice
    & $__sysWhere @args
}
# <<< pathman where-patch <<<
PS1", exeLine);
}

private void upsertMarkedBlock(string filePath, string block)
{
    auto parent = dirName(filePath);
    if (!exists(parent))
        mkdirRecurse(parent);

    string existing = exists(filePath) ? readText(filePath) : "";
    auto startIdx = existing.indexOf("# >>> pathman where-patch >>>");
    auto endIdx = existing.indexOf("# <<< pathman where-patch <<<");

    string updated;
    if (startIdx >= 0 && endIdx > startIdx)
    {
        size_t afterEnd = cast(size_t) endIdx + "# <<< pathman where-patch <<<".length;
        while (afterEnd < existing.length && (existing[afterEnd] == '\r' || existing[afterEnd] == '\n'))
            afterEnd++;
        updated = existing[0 .. cast(size_t) startIdx] ~ block ~ "\n" ~ existing[afterEnd .. $];
    }
    else
    {
        if (existing.length > 0 && existing[$ - 1] != '\n')
            existing ~= "\n";
        updated = existing ~ (existing.length > 0 ? "\n" : "") ~ block ~ "\n";
    }

    string tmp = filePath ~ ".tmp";
    write(tmp, updated);
    rename(tmp, filePath);
}

private bool removeMarkedBlock(string filePath)
{
    if (!exists(filePath) || !isFile(filePath))
        return false;
    string existing = readText(filePath);
    auto startIdx = existing.indexOf("# >>> pathman where-patch >>>");
    auto endIdx = existing.indexOf("# <<< pathman where-patch <<<");
    if (startIdx < 0 || endIdx <= startIdx)
        return false;

    size_t afterEnd = cast(size_t) endIdx + "# <<< pathman where-patch <<<".length;
    while (afterEnd < existing.length && (existing[afterEnd] == '\r' || existing[afterEnd] == '\n'))
        afterEnd++;
    string before = existing[0 .. cast(size_t) startIdx].strip();
    string after = existing[afterEnd .. $].strip();
    string updated;
    if (before.length && after.length) updated = before ~ "\n\n" ~ after ~ "\n";
    else if (before.length) updated = before ~ "\n";
    else if (after.length) updated = after ~ "\n";
    else updated = "";

    string tmp = filePath ~ ".tmp";
    write(tmp, updated);
    rename(tmp, filePath);
    return true;
}

string findWhereWrapperExe()
{
    string selfDir = dirName(thisExePath());
    string localAppData = environment.get("LOCALAPPDATA", "");
    string[] candidates = [
        buildPath(selfDir, "pathman-where.exe"),
        buildPath(selfDir, "bin", "pathman-where.exe"),
    ];
    if (localAppData.length > 0)
        candidates ~= buildPath(localAppData, "Programs", "DevCentr", "Pathman", "pathman-where.exe");
    foreach (c; candidates)
    {
        if (exists(c) && isFile(c))
            return buildNormalizedPath(c);
    }
    return "";
}

struct WherePatchInstallResult
{
    string[] updatedProfiles;
    bool machineInstalled;
    string machineMessage;
}

WherePatchInstallResult installWherePatch(bool includeMachine = false)
{
    WherePatchInstallResult res;
    string selfExe = buildNormalizedPath(thisExePath());
    // Prefer canonical shim or installed pathman.exe if current exe is path.exe
    string pmHint = selfExe;
    if (pmHint.toLower().endsWith(`\path.exe`))
    {
        string sibling = buildPath(dirName(pmHint), "pathman.exe");
        if (exists(sibling)) pmHint = sibling;
    }

    string block = buildPowerShellWhereBlock(pmHint);
    foreach (prof; [ps51ProfilePath(), pwsh7ProfilePath()])
    {
        upsertMarkedBlock(prof, block);
        res.updatedProfiles ~= prof;
    }

    if (includeMachine)
    {
        string wrapperSrc = findWhereWrapperExe();
        if (!wrapperSrc.length)
        {
            res.machineMessage = "pathman-where.exe not found next to pathman.exe. Build with `dub build -c where-wrapper`.";
            return res;
        }
        string machBase = canonicalShimDir(ShimScope.machine);
        string machAuto = canonicalAutoShimDir(ShimScope.machine);
        string destExe = machineWhereExePath();
        string destMf = machineWhereManifestPath();

        try
        {
            if (!exists(machBase)) mkdirRecurse(machBase);
            if (!exists(machAuto)) mkdirRecurse(machAuto);
            if (exists(destExe)) remove(destExe);
            copy(wrapperSrc, destExe);

            ShimManifest m;
            m.command = "where";
            m.target = buildNormalizedPath(buildPath(environment.get("SystemRoot", `C:\Windows`), "System32", "where.exe"));
            m.owner = "pathman-where";
            m.pkg = "DevCentr.Pathman";
            m.pkgVersion = "1.0.0";
            m.workingDir = "inherit";
            m.sourcePath = pmHint;
            string tmp = destMf ~ ".tmp";
            write(tmp, formatShimManifest(m));
            rename(tmp, destMf);

            auto topRes = ensureShimDirsAtTop(machBase, machAuto, true, false);
            res.machineInstalled = topRes.ok;
            res.machineMessage = topRes.ok
                ? "Installed cross-shell Machine where.exe wrapper at " ~ destExe ~ " (" ~ topRes.message ~ ")"
                : topRes.message;
        }
        catch (Exception e)
        {
            res.machineInstalled = false;
            res.machineMessage = "Failed to install Machine where.exe wrapper (run elevated as Administrator): " ~ e.msg;
        }
    }

    return res;
}

string[] uninstallWherePatch(bool includeMachine = false)
{
    string[] notes;
    foreach (prof; [ps51ProfilePath(), pwsh7ProfilePath()])
    {
        if (removeMarkedBlock(prof))
            notes ~= "Removed PowerShell where-patch from " ~ prof;
    }

    if (includeMachine)
    {
        string destExe = machineWhereExePath();
        string destMf = machineWhereManifestPath();
        if (exists(destMf))
        {
            auto parsed = parseShimManifestFile(destMf);
            if (parsed.owner == "pathman-where")
            {
                remove(destMf);
                if (exists(destExe)) remove(destExe);
                notes ~= "Removed Machine where.exe wrapper from " ~ destExe;
            }
            else
            {
                notes ~= "Skipped " ~ destExe ~ " (owned by '" ~ parsed.owner ~ "', not pathman-where).";
            }
        }
    }
    return notes;
}

/// Display the native Windows modal TaskDialog informing the user that PowerShell/pwsh `where` is patched.
/// Includes a "Never show me this again" checkbox and a "That's so cool!" dismiss button.
int showWhereNoticeDialog(bool forceShow = false)
{
    version (Windows)
    {
        if (!forceShow)
        {
            if (isWhereNoticeDismissed()) return 0;
            if (environment.get("CI", "").toLower() == "true" || environment.get("PATHMAN_NO_WHERE_NOTICE", "") == "1")
                return 0;

            DWORD sessId = 0;
            if (ProcessIdToSessionId(GetCurrentProcessId(), &sessId) && sessId == 0)
                return 0; // Non-interactive service session
        }

        // Single-instance guard so rapid calls to where.exe never spawn a popup storm
        HANDLE hMutex = CreateMutexW(null, TRUE, toUTF16z(NOTICE_MUTEX_NAME));
        if (hMutex is null) return 0;
        scope(exit)
        {
            ReleaseMutex(hMutex);
            CloseHandle(hMutex);
        }
        if (GetLastError() == ERROR_ALREADY_EXISTS)
            return 0;

        // Activate ComCtl32 v6 via shell32.dll resource #124 so TaskDialogIndirect is available without a manifest file
        ACTCTXW_LOCAL act;
        act.cbSize = ACTCTXW_LOCAL.sizeof;
        act.dwFlags = ACTCTX_FLAG_RESOURCE_NAME_VALID_VAL;
        act.lpSource = toUTF16z("shell32.dll");
        act.lpResourceName = cast(LPCWSTR) cast(size_t) 124;

        HANDLE hAct = CreateActCtxW(&act);
        ULONG_PTR cookie = 0;
        bool activated = false;
        if (hAct != INVALID_HANDLE_VALUE && hAct !is null)
        {
            activated = (ActivateActCtx(hAct, &cookie) != 0);
        }
        scope(exit)
        {
            if (activated) DeactivateActCtx(0, cookie);
            if (hAct != INVALID_HANDLE_VALUE && hAct !is null) ReleaseActCtx(hAct);
        }

        HMODULE hComCtl = LoadLibraryW(toUTF16z("comctl32.dll"));
        if (hComCtl !is null)
        {
            scope(exit) FreeLibrary(hComCtl);
            auto fn = cast(TaskDialogIndirectFn) GetProcAddress(hComCtl, "TaskDialogIndirect");
            if (fn !is null)
            {
                TASKDIALOG_BUTTON_LOCAL[1] btns;
                btns[0].nButtonID = ID_COOL_BUTTON;
                btns[0].pszButtonText = toUTF16z("That's so cool!");

                TASKDIALOGCONFIG_LOCAL cfg;
                cfg.cbSize = TASKDIALOGCONFIG_LOCAL.sizeof;
                cfg.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION_VAL;
                cfg.pszWindowTitle = toUTF16z("Pathman — PowerShell 'where' Patch Active");
                cfg.pszMainIcon = cast(const(wchar)*) cast(size_t) cast(ushort)(-3); // TD_INFORMATION_ICON
                cfg.pszMainInstruction = toUTF16z("You don't need to type where.exe in PowerShell anymore!");
                cfg.pszContent = toUTF16z(
                    "Pathman has patched the 'where' command in PowerShell and pwsh so typing 'where <command>' " ~
                    "resolves executables directly (while '<items> | where { ... }' pipeline filtering still works normally).\n\n" ~
                    "Note: This patch applies to PowerShell, pwsh, etc. — cmd.exe already handled 'where' natively without '.exe'.\n\n" ~
                    "Tip: Use 'path which <cmd>' (or 'pathman which <cmd>') for shim-aware target resolution."
                );
                cfg.cButtons = 1;
                cfg.pButtons = btns.ptr;
                cfg.nDefaultButton = ID_COOL_BUTTON;
                cfg.pszVerificationText = toUTF16z("Never show me this again");

                int clickedBtn = 0;
                BOOL verified = FALSE;
                HRESULT hr = fn(&cfg, &clickedBtn, null, &verified);
                if (hr >= 0)
                {
                    if (verified != FALSE)
                        markWhereNoticeDismissed();
                    return 0;
                }
            }
        }
        return 0;
    }
    else
    {
        return 0;
    }
}

unittest
{
    auto blk = buildPowerShellWhereBlock(`C:\Tools\pathman.exe`);
    assert(blk.canFind("# >>> pathman where-patch >>>"));
    assert(blk.canFind("# <<< pathman where-patch <<<"));
    assert(blk.canFind("Remove-Item Alias:where"));
    assert(blk.canFind("ExpectingInput"));
    assert(blk.canFind("Where-Object"));
    assert(blk.canFind("function global:where.exe"));
    assert(blk.canFind("cmd.exe already worked natively"));
}
