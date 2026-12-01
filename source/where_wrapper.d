/// Cross-shell `where.exe` wrapper for Machine-scope `%ProgramData%\osh\bin\where.exe`.
///
/// Always forwards verbatim to `%SystemRoot%\System32\where.exe` (preserving exact stdout,
/// stderr, stdin, pipes, raw arguments, and exit code).
/// - When called bare (`where.exe`) or with `/?`: prints the Pathman banner noting that
///   PowerShell / pwsh `where` has been patched (not cmd.exe, which already worked natively).
/// - When called with a search token: if the PowerShell patch is installed and the user has
///   not checked "Never show me this again", spawns `pathman.exe --show-where-notice`
///   detached (non-blocking, zero stdout interruption) to display the modal dialog.
module where_wrapper;

import std.algorithm : canFind;
import std.file : exists, isFile, readText;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.process : environment;
import std.stdio : stderr, writeln;
import std.string : lineSplitter, strip, toLower;

version (Windows)
{
    import core.sys.windows.windows;
    import std.utf : toUTF16z, toUTF8;

    private enum DWORD CREATE_NO_WINDOW_VAL = 0x08000000;
    private enum DWORD DETACHED_PROCESS_VAL = 0x00000008;

    private string getSelfPath()
    {
        wchar[32768] buf;
        DWORD len = GetModuleFileNameW(null, buf.ptr, cast(DWORD) buf.length);
        return len > 0 ? toUTF8(buf[0 .. len]) : "";
    }

    private string extractRawTailArgs()
    {
        const(wchar)* raw = GetCommandLineW();
        if (raw is null) return "";
        size_t n = 0;
        while (raw[n] != 0) n++;
        string cmdLine = toUTF8(raw[0 .. n]);

        size_t i = 0;
        while (i < cmdLine.length && (cmdLine[i] == ' ' || cmdLine[i] == '\t')) i++;
        if (i < cmdLine.length && cmdLine[i] == '"')
        {
            i++;
            while (i < cmdLine.length && cmdLine[i] != '"') i++;
            if (i < cmdLine.length && cmdLine[i] == '"') i++;
        }
        else
        {
            while (i < cmdLine.length && cmdLine[i] != ' ' && cmdLine[i] != '\t') i++;
        }
        while (i < cmdLine.length && (cmdLine[i] == ' ' || cmdLine[i] == '\t')) i++;
        return i < cmdLine.length ? cmdLine[i .. $] : "";
    }

    private string findPathmanExe(string selfExe)
    {
        // Check sibling where.shim.kdl source-path first
        if (selfExe.length > 4)
        {
            string mf = selfExe[0 .. $ - 4] ~ ".shim.kdl";
            if (exists(mf) && isFile(mf))
            {
                try
                {
                    foreach (raw; readText(mf).lineSplitter)
                    {
                        auto line = raw.strip();
                        if (line.length > 13 && line[0 .. 12] == "source-path ")
                        {
                            auto s = line[12 .. $].strip();
                            if (s.length >= 2 && s[0] == '"' && s[$ - 1] == '"')
                            {
                                // Unescape \\ -> \
                                char[] buf;
                                bool esc = false;
                                foreach (char c; s[1 .. $ - 1])
                                {
                                    if (esc) { buf ~= c; esc = false; }
                                    else if (c == '\\') esc = true;
                                    else buf ~= c;
                                }
                                auto cand = buf.idup;
                                if (exists(cand) && isFile(cand)) return cand;
                            }
                        }
                    }
                }
                catch (Exception) {}
            }
        }

        string home = environment.get("USERPROFILE", "");
        string local = environment.get("LOCALAPPDATA", "");
        string[] cands;
        if (home.length) cands ~= buildPath(home, ".local", "bin", "pathman.exe");
        if (local.length) cands ~= buildPath(local, "Programs", "DevCentr", "Pathman", "pathman.exe");
        foreach (c; cands)
        {
            if (exists(c) && isFile(c))
                return buildNormalizedPath(c);
        }
        return "";
    }

    private bool isPowerShellPatchInstalled()
    {
        string home = environment.get("USERPROFILE", "");
        if (!home.length) return false;
        foreach (rel; [`Documents\WindowsPowerShell\profile.ps1`, `Documents\PowerShell\profile.ps1`])
        {
            string p = buildPath(home, rel);
            if (exists(p) && isFile(p))
            {
                try
                {
                    if (readText(p).canFind("# >>> pathman where-patch >>>"))
                        return true;
                }
                catch (Exception) {}
            }
        }
        return false;
    }

    private void triggerDetachedNotice(string selfExe)
    {
        if (environment.get("CI", "").toLower() == "true" || environment.get("PATHMAN_NO_WHERE_NOTICE", "") == "1")
            return;

        string local = environment.get("LOCALAPPDATA", "");
        if (local.length && exists(buildPath(local, "pathman", "where-notice-dismissed")))
            return;

        if (!isPowerShellPatchInstalled())
            return;

        string pm = findPathmanExe(selfExe);
        if (!pm.length) return;

        string cmd = `"` ~ pm ~ `" --show-where-notice`;
        auto cmdW = toUTF16z(cmd);
        size_t wlen = 0;
        while (cmdW[wlen] != 0) wlen++;
        auto mutCmd = new wchar[wlen + 1];
        mutCmd[0 .. wlen] = cmdW[0 .. wlen];
        mutCmd[wlen] = 0;

        STARTUPINFOW si;
        si.cb = STARTUPINFOW.sizeof;
        PROCESS_INFORMATION pi;
        if (CreateProcessW(
            toUTF16z(pm),
            mutCmd.ptr,
            null,
            null,
            FALSE,
            CREATE_NO_WINDOW_VAL | DETACHED_PROCESS_VAL,
            null,
            null,
            &si,
            &pi
        ))
        {
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
        }
    }
}

int main(string[] args)
{
    version (Windows)
    {
        string selfExe = getSelfPath();
        string sysWhere = buildNormalizedPath(buildPath(environment.get("SystemRoot", `C:\Windows`), "System32", "where.exe"));
        string tail = extractRawTailArgs();

        bool isBareOrHelp = (args.length <= 1) ||
            (args.length == 2 && (args[1] == "/?" || args[1].toLower() == "--help" || args[1].toLower() == "-h"));

        if (!isBareOrHelp)
        {
            triggerDetachedNotice(selfExe);
        }

        string fullCmd = `"` ~ sysWhere ~ `"`;
        if (tail.length > 0)
            fullCmd ~= " " ~ tail;

        auto cmdW = toUTF16z(fullCmd);
        size_t wlen = 0;
        while (cmdW[wlen] != 0) wlen++;
        auto mutCmd = new wchar[wlen + 1];
        mutCmd[0 .. wlen] = cmdW[0 .. wlen];
        mutCmd[wlen] = 0;

        STARTUPINFOW si;
        si.cb = STARTUPINFOW.sizeof;
        PROCESS_INFORMATION pi;
        if (!CreateProcessW(
            toUTF16z(sysWhere),
            mutCmd.ptr,
            null,
            null,
            TRUE,
            0,
            null,
            null,
            &si,
            &pi
        ))
        {
            stderr.writeln("pathman-where: failed to launch ", sysWhere);
            return 126;
        }

        WaitForSingleObject(pi.hProcess, INFINITE);
        DWORD exitCode = 1;
        GetExitCodeProcess(pi.hProcess, &exitCode);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);

        if (isBareOrHelp)
        {
            writeln();
            writeln("[Pathman] PowerShell / pwsh `where` is patched to find executables natively!");
            writeln("          - Applies to PowerShell, pwsh, etc. (cmd.exe already handled `where` natively)");
            writeln("          - Pipeline calls (`<items> | where { ... }`) still forward to Where-Object");
            writeln("          - Run `path which <cmd>` for OpenShellOrg shim-aware resolution");
        }

        return cast(int) exitCode;
    }
    else
    {
        stderr.writeln("pathman-where is Windows-only.");
        return 2;
    }
}
