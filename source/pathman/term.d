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

void initTerm()
{
    if (g_initialized) return;
    g_initialized = true;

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

// ---------------------------------------------------------------------------
// Console-safe text output (FreeCLI CLI Output CO-21..CO-24).
//
// Per output handle: a Windows console gets UTF-16 through WriteConsoleW (correct
// on any code page, including the default 437); a file, pipe or NUL gets raw UTF-8
// bytes with no BOM; other systems get UTF-8. The console code page is never
// changed: the console is shared with the parent shell and a killed process
// cannot restore it.
//
// TODO: pathman does not depend on prohelp yet. When it does, replace this block
// with prohelp.termout (same API: write, writeln, writef, writefln, stdout, stderr).
// ---------------------------------------------------------------------------

import std.conv : text;
import std.format : format;
static import std.stdio;
import std.stdio : File;

private bool isConsoleHandleW(File f)
{
    version (Windows)
    {
        if (!f.isOpen) return false;
        HANDLE h = f.windowsHandle;
        if (h is null || h == INVALID_HANDLE_VALUE) return false;
        DWORD mode;
        return GetConsoleMode(h, &mode) != 0;
    }
    else
        return false;
}

/// End of the next chunk of at most max bytes that does not cut a UTF-8 sequence.
private size_t chunkEnd(const(char)[] s, size_t start, size_t max)
{
    size_t end = start + max;
    if (end >= s.length) return s.length;
    while (end > start + 1 && (s[end] & 0xC0) == 0x80) --end;
    return end;
}

/// Write UTF-8 text to f: WriteConsoleW when f is a Windows console, raw UTF-8 bytes otherwise.
void termPut(File f, const(char)[] s)
{
    if (s.length == 0) return;
    version (Windows)
    {
        if (isConsoleHandleW(f))
        {
            f.flush(); // keep order with anything already buffered
            HANDLE h = f.windowsHandle;
            wchar[4096] buf;
            size_t i = 0;
            while (i < s.length)
            {
                size_t end = chunkEnd(s, i, 4000);
                int n = MultiByteToWideChar(CP_UTF8, 0, s.ptr + i, cast(int)(end - i),
                    buf.ptr, cast(int) buf.length);
                i = end;
                size_t off = 0;
                while (n > 0 && off < cast(size_t) n)
                {
                    DWORD written = 0;
                    if (!WriteConsoleW(h, buf.ptr + off, cast(DWORD)(n - off), &written, null) || written == 0)
                        return;
                    off += written;
                }
            }
            return;
        }
    }
    f.rawWrite(s);
}

/// A stdout or stderr that routes every write through termPut.
struct TermStream
{
    bool err;
    private File target() const { return err ? std.stdio.stderr : std.stdio.stdout; }
    void put(const(char)[] s) { termPut(target(), s); }
    void write(T...)(T args) { termPut(target(), text(args)); }
    void writeln(T...)(T args) { termPut(target(), text(args, "\n")); }
    void writef(Char, A...)(in Char[] fmt, A args) { termPut(target(), format(fmt, args)); }
    void writefln(Char, A...)(in Char[] fmt, A args) { termPut(target(), format(fmt, args) ~ "\n"); }
    void flush() { target().flush(); }
}

/// Drop-in replacements for std.stdio's stdout and stderr.
enum stdout = TermStream(false);
/// ditto
enum stderr = TermStream(true);
/// Drop-in replacements for std.stdio.write, writeln, writef, writefln (stdout).
void write(T...)(T args) { stdout.write(args); }
/// ditto
void writeln(T...)(T args) { stdout.writeln(args); }
/// ditto
void writef(Char, A...)(in Char[] fmt, A args) { stdout.writef(fmt, args); }
/// ditto
void writefln(Char, A...)(in Char[] fmt, A args) { stdout.writefln(fmt, args); }
