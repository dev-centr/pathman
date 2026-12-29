module pathman.term;

import std.process : environment;

version (Windows)
{
    import core.sys.windows.windows;
    private enum DWORD ENABLE_VIRTUAL_TERMINAL_PROCESSING_FLAG = 0x0004;
}

/// Pathman's signature aesthetic surface background (Deep Compass Umber).
enum string pathmanSurfaceBg = "#14120B";

/// Terminal color depth tiers. Background colors are emitted ONLY for >16 colors.
enum PathmanColorDepth
{
    none,
    ansi16,
    ansi256,
    truecolor,
}

private __gshared bool g_initialized = false;
private __gshared bool g_stdoutColor = false;
private __gshared bool g_stderrColor = false;
private __gshared bool g_stdoutTty = false;
private __gshared bool g_stderrTty = false;
private __gshared bool g_stdoutSurfaceEnabled = false;
private __gshared bool g_stdoutBgAtLineStart = true;
private __gshared PathmanColorDepth g_stdoutDepth = PathmanColorDepth.none;
private __gshared bool g_lightTheme = false;

private bool detectLightTheme()
{
    import std.array : split;
    import std.conv : to;
    import std.string : strip, toLower;

    auto explicit = environment.get("PATHMAN_THEME", "").strip().toLower();
    if (!explicit.length)
        explicit = environment.get("PROHELP_THEME", "").strip().toLower();
    if (explicit == "light") return true;
    if (explicit == "dark") return false;
    auto fgbg = environment.get("COLORFGBG", "").strip();
    if (fgbg.length)
    {
        foreach_reverse (part; fgbg.split(";"))
        {
            auto s = part.strip();
            if (!s.length) continue;
            try
            {
                int bg = s.to!int;
                if (bg == 7 || (bg >= 9 && bg <= 15)) return true;
                if ((bg >= 0 && bg <= 6) || bg == 8) return false;
            }
            catch (Exception) {}
            break;
        }
    }
    return false;
}

PathmanColorDepth detectPathmanColorDepth(bool colorEnabled)
{
    import std.algorithm : canFind, startsWith;
    import std.string : strip, toLower;

    if (!colorEnabled)
        return PathmanColorDepth.none;
    if (environment.get("NO_COLOR", "").length > 0 || environment.get("TERM", "") == "dumb")
        return PathmanColorDepth.none;

    auto mode = environment.get("PATHMAN_COLOR_MODE", "").strip().toLower();
    if (!mode.length)
        mode = environment.get("PROHELP_COLOR_MODE", "").strip().toLower();
    if (mode == "16" || mode == "ansi" || mode == "ansi16" || mode == "user16")
        return PathmanColorDepth.ansi16;
    if (mode == "256" || mode == "ansi256" || mode == "8bit")
        return PathmanColorDepth.ansi256;
    if (mode == "truecolor" || mode == "24bit" || mode == "24" || mode == "rgb" || mode == "themed")
        return PathmanColorDepth.truecolor;

    auto ct = environment.get("COLORTERM", "").toLower();
    if (ct.canFind("truecolor") || ct.canFind("24bit"))
        return PathmanColorDepth.truecolor;

    auto term = environment.get("TERM", "").toLower();
    if (term.length)
    {
        foreach (tok; ["direct", "truecolor", "kitty", "alacritty", "ghostty", "wezterm"])
            if (term.canFind(tok))
                return PathmanColorDepth.truecolor;
        if (term.canFind("256color") || term.canFind("256"))
            return PathmanColorDepth.ansi256;
        foreach (tok; ["16color", "vt100", "vt220", "linux", "ansi", "xterm", "screen", "tmux", "rxvt", "cons25"])
            if (term == tok || term.startsWith(tok ~ "-"))
                return PathmanColorDepth.ansi16;
    }

    foreach (v; ["WT_SESSION", "KITTY_WINDOW_ID", "WEZTERM_EXECUTABLE", "GHOSTTY_RESOURCES_DIR", "ALACRITTY_SOCKET", "KONSOLE_VERSION", "VTE_VERSION"])
        if (environment.get(v, "").length > 0)
            return PathmanColorDepth.truecolor;

    version (Windows)
        return PathmanColorDepth.truecolor;
    else
        return PathmanColorDepth.ansi16;
}

private ubyte pathmanClampByte(int v, int lo, int hi) @safe pure nothrow
{
    if (v < lo) return cast(ubyte) lo;
    if (v > hi) return cast(ubyte) hi;
    return cast(ubyte) v;
}

ubyte pathmanRgbToAnsi256Extended(ubyte r, ubyte g, ubyte b) @safe pure nothrow
{
    static immutable int[6] cubeLevels = [0, 95, 135, 175, 215, 255];
    int nearestCube(int v)
    {
        int best = 0, bestD = int.max;
        foreach (i, lvl; cubeLevels)
        {
            int d = (v - lvl) * (v - lvl);
            if (d < bestD) { bestD = d; best = cast(int) i; }
        }
        return best;
    }
    int ri = nearestCube(r), gi = nearestCube(g), bi = nearestCube(b);
    int cr = cubeLevels[ri], cg = cubeLevels[gi], cb = cubeLevels[bi];
    int cubeD = (r - cr) * (r - cr) + (g - cg) * (g - cg) + (b - cb) * (b - cb);
    ubyte cubeIdx = cast(ubyte)(16 + 36 * ri + 6 * gi + bi);

    int avg = (cast(int) r + cast(int) g + cast(int) b) / 3;
    int gs = (avg - 8 + 5) / 10;
    if (gs < 0) gs = 0;
    if (gs > 23) gs = 23;
    int gv = 8 + gs * 10;
    int grayD = (r - gv) * (r - gv) + (g - gv) * (g - gv) + (b - gv) * (b - gv);
    ubyte grayIdx = cast(ubyte)(232 + gs);

    ubyte chosen = (grayD <= cubeD) ? grayIdx : cubeIdx;
    if (chosen == 16 && (cast(int) r + cast(int) g + cast(int) b) > 12)
        chosen = (cast(int) r + cast(int) g + cast(int) b) >= 42 ? 233 : 232;
    return chosen < 16 ? 16 : chosen;
}

string pathmanBgSgr(string hex, PathmanColorDepth depth, bool lightTheme = false) @safe pure
{
    import std.conv : to;

    if (depth != PathmanColorDepth.ansi256 && depth != PathmanColorDepth.truecolor)
        return "";
    if (hex.length != 7 || hex[0] != '#')
        return "";
    ubyte r, g, b;
    try
    {
        r = cast(ubyte) to!int(hex[1 .. 3], 16);
        g = cast(ubyte) to!int(hex[3 .. 5], 16);
        b = cast(ubyte) to!int(hex[5 .. 7], 16);
    }
    catch (Exception)
    {
        return "";
    }
    int luma = (299 * r + 587 * g + 114 * b) / 1000;
    if (lightTheme && luma < 128)
    {
        int avg = (cast(int) r + cast(int) g + cast(int) b) / 3;
        r = pathmanClampByte(246 + (cast(int) r - avg), 232, 253);
        g = pathmanClampByte(246 + (cast(int) g - avg), 232, 253);
        b = pathmanClampByte(246 + (cast(int) b - avg), 232, 253);
    }
    if (depth == PathmanColorDepth.ansi256)
        return "\x1b[48;5;" ~ pathmanRgbToAnsi256Extended(r, g, b).to!string ~ "m";
    return "\x1b[48;2;" ~ r.to!string ~ ";" ~ g.to!string ~ ";" ~ b.to!string ~ "m";
}

/// Enable or disable Pathman's >16-color stdout surface background.
/// Always ignored for stderr, pipes, redirects, NO_COLOR, and 16-color terminals.
void setStdoutSurfaceEnabled(bool on)
{
    initTerm();
    g_stdoutSurfaceEnabled = on;
}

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
    g_stdoutDepth = detectPathmanColorDepth(g_stdoutColor);
    g_lightTheme = detectLightTheme();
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

/// Paints stdout text chunks with `bgSgr` while tracking line starts for clean BCE handback.
string paintSurfaceChunk(const(char)[] s, string bgSgr, ref bool atLineStart) @safe pure
{
    import std.array : appender;
    import std.string : indexOf, replace;

    if (!bgSgr.length || !s.length)
        return s.idup;
    auto sb = appender!string();
    size_t pos = 0;
    while (pos < s.length)
    {
        auto nl = s[pos .. $].indexOf('\n');
        size_t end = nl < 0 ? s.length : pos + cast(size_t) nl;
        auto seg = s[pos .. end].idup;
        if (atLineStart)
            sb.put(bgSgr);
        sb.put(seg.replace("\x1b[0m", "\x1b[0m" ~ bgSgr).replace("\x1b[m", "\x1b[m" ~ bgSgr));
        if (nl >= 0)
        {
            sb.put("\x1b[24m\x1b[K\x1b[0m\n");
            atLineStart = true;
            pos = end + 1;
        }
        else
        {
            atLineStart = false;
            pos = s.length;
        }
    }
    return sb.data;
}

/// Write UTF-8 text to f: WriteConsoleW when f is a Windows console, raw UTF-8 bytes otherwise.
void termPut(File f, const(char)[] s)
{
    if (s.length == 0) return;
    bool paintOut = g_stdoutSurfaceEnabled && f.isOpen && f == std.stdio.stdout
        && g_stdoutTty && (g_stdoutDepth == PathmanColorDepth.ansi256 || g_stdoutDepth == PathmanColorDepth.truecolor);
    if (paintOut)
    {
        auto bg = pathmanBgSgr(pathmanSurfaceBg, g_stdoutDepth, g_lightTheme);
        if (bg.length)
            s = paintSurfaceChunk(s, bg, g_stdoutBgAtLineStart);
    }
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

unittest
{
    import std.conv : to;
    import std.string : indexOf, startsWith;

    assert(pathmanRgbToAnsi256Extended(20, 18, 11) >= 232);
    assert(pathmanBgSgr(pathmanSurfaceBg, PathmanColorDepth.none) == "");
    assert(pathmanBgSgr(pathmanSurfaceBg, PathmanColorDepth.ansi16) == "");
    assert(pathmanBgSgr(pathmanSurfaceBg, PathmanColorDepth.truecolor, false) == "\x1b[48;2;20;18;11m");
    auto p256 = pathmanBgSgr(pathmanSurfaceBg, PathmanColorDepth.ansi256, false);
    assert(p256.startsWith("\x1b[48;5;") && p256[$ - 1] == 'm');
    assert(p256["\x1b[48;5;".length .. $ - 1].to!int >= 16);
    auto pLight = pathmanBgSgr(pathmanSurfaceBg, PathmanColorDepth.truecolor, true);
    assert(pLight.startsWith("\x1b[48;2;2"), pLight);

    bool atStart = true;
    auto chunk = paintSurfaceChunk("a\x1b[0mb\n", "\x1b[48;2;20;18;11m", atStart);
    assert(atStart);
    assert(chunk == "\x1b[48;2;20;18;11ma\x1b[0m\x1b[48;2;20;18;11mb\x1b[24m\x1b[K\x1b[0m\n", chunk);
}
