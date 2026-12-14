module pathman.term;

import std.process : environment;

version (Windows)
{
    import core.sys.windows.windows;
    private enum DWORD ENABLE_VIRTUAL_TERMINAL_PROCESSING_FLAG = 0x0004;
}

private __gshared bool g_initialized = false;
private __gshared bool g_stdoutColor = false;
private __gshared bool g_stderrColor = false;
private __gshared bool g_stdoutTty = false;
private __gshared bool g_stderrTty = false;

version (Windows)
{
    private __gshared UINT g_savedOutputCp = 0;

    /// Restore the console output code page changed by initTerm. Safe to call more than once.
    void restoreConsoleOutputCp()
    {
        if (g_savedOutputCp != 0)
        {
            SetConsoleOutputCP(g_savedOutputCp);
            g_savedOutputCp = 0;
        }
    }
}
else
{
    void restoreConsoleOutputCp() {}
}

void initTerm()
{
    if (g_initialized) return;
    g_initialized = true;

    version (Windows)
    {
        // Output is UTF-8 bytes. When stdout is a real console on a legacy code page (437/850),
        // switch it to UTF-8 for this process so non-ASCII text (such as Unicode paths) renders
        // correctly instead of as mojibake. Restored on exit. Redirected output is left alone.
        DWORD cpMode = 0;
        if (GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &cpMode))
        {
            UINT cp = GetConsoleOutputCP();
            if (cp != 65001 && SetConsoleOutputCP(65001))
                g_savedOutputCp = cp;
        }
    }

    bool noColor = environment.get("NO_COLOR", "").length > 0 ||
                   environment.get("CLICOLOR", "") == "0";
    bool forceColor = environment.get("CLICOLOR_FORCE", "") == "1" ||
                      environment.get("FORCE_COLOR", "") == "1";

    version (Windows)
    {
        bool probeHandle(DWORD stdId, out bool isTty)
        {
            isTty = false;
            HANDLE h = GetStdHandle(stdId);
            if (h is null || h == INVALID_HANDLE_VALUE) return false;
            DWORD mode = 0;
            if (!GetConsoleMode(h, &mode)) return false;
            isTty = true;
            if (noColor) return false;
            if ((mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING_FLAG) == 0)
            {
                if (!SetConsoleMode(h, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING_FLAG))
                    return false;
            }
            return true;
        }

        g_stdoutColor = probeHandle(STD_OUTPUT_HANDLE, g_stdoutTty) || (forceColor && !noColor);
        g_stderrColor = probeHandle(STD_ERROR_HANDLE, g_stderrTty) || (forceColor && !noColor);
    }
    else
    {
        import core.sys.posix.unistd : isatty;
        g_stdoutTty = isatty(1) != 0;
        g_stderrTty = isatty(2) != 0;
        g_stdoutColor = !noColor && (g_stdoutTty || forceColor);
        g_stderrColor = !noColor && (g_stderrTty || forceColor);
    }
}

bool stdoutIsTty() { initTerm(); return g_stdoutTty; }
bool stderrIsTty() { initTerm(); return g_stderrTty; }
bool useColor(bool forStderr = false) { initTerm(); return forStderr ? g_stderrColor : g_stdoutColor; }

private string wrap(string code, string text, bool forStderr = false)
{
    if (!useColor(forStderr) || text.length == 0) return text;
    return "\x1b[" ~ code ~ "m" ~ text ~ "\x1b[0m";
}

string bold(string s, bool err = false)      { return wrap("1", s, err); }
string dim(string s, bool err = false)       { return wrap("2", s, err); }
string cyan(string s, bool err = false)      { return wrap("36", s, err); }
string boldCyan(string s, bool err = false)  { return wrap("1;36", s, err); }
string green(string s, bool err = false)     { return wrap("32", s, err); }
string boldGreen(string s, bool err = false) { return wrap("1;32", s, err); }
string yellow(string s, bool err = false)    { return wrap("33", s, err); }
string boldYellow(string s, bool err = false){ return wrap("1;33", s, err); }
string red(string s, bool err = false)       { return wrap("31", s, err); }
string boldRed(string s, bool err = false)   { return wrap("1;31", s, err); }
string magenta(string s, bool err = false)   { return wrap("35", s, err); }
string boldWhite(string s, bool err = false) { return wrap("1;97", s, err); }
