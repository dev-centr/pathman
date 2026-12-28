/// Native Win32 ClearType DIB/GDI desktop host for `dui` + `dew`.
/// Replaces `SoftwareBackend` (whose `TextRun` draws placeholder horizontal bars) with real
/// ClearType GDI glyph rendering, accurate `GetTextExtentExPointW` text measurement, Per-Monitor V2
/// DPI scaling, Unicode text/clipboard input, smooth resize, and Windows 11 dark titlebar sync.
module pathman_gui.win32_host;

import dui;
import std.stdio : stderr;

version (Windows)
{
    import dew.raster;
    import dui.window.win32_startup : applyDuiRasterPolicy, applyResolvedDuiUiFont,
        duiGdiFontQuality, prepareDuiWin32Host;
}

/// Paint with a face that is actually installed. The face and render defaults
/// come from DUI, so Pathman does not pick its own font or smoothing policy.
void applyResolvedUiFont(ref DuiApp app) @trusted
{
    version (Windows)
        applyResolvedDuiUiFont(app);
}

/// Window control and background-refresh bridge exposed by the Win32 rimless host.
struct Win32WindowBridge
{
    WindowControlActions controls;
    void delegate() @trusted nothrow postRefresh;
}

version (Windows)
{
    import core.sys.windows.windows;
    import std.algorithm : max, min;
    import std.math : floor, sqrt;
    import std.utf : toUTF16z;

    private enum UINT WM_DISPLAYCHANGE_ = 0x007E;
    private enum UINT WM_NCCALCSIZE_ = 0x0083;
    private enum UINT WM_NCHITTEST_ = 0x0084;
    private enum UINT WM_NCACTIVATE_ = 0x0086;
    private enum UINT WM_DPICHANGED_ = 0x02E0;
    private enum UINT WM_MOUSELEAVE_ = 0x02A3;
    private enum UINT WM_APP_REFRESH = WM_APP + 1;
    private enum DWORD TME_LEAVE_ = 0x00000002;
    private enum UINT WM_SETICON_ = 0x0080;
    private enum WPARAM ICON_SMALL_ = 0;
    private enum WPARAM ICON_BIG_ = 1;
    private enum UINT IMAGE_ICON_ = 1;
    private enum UINT LR_LOADFROMFILE_ = 0x0010;
    private enum UINT LR_DEFAULTSIZE_ = 0x0040;
    private enum DWORD MONITOR_DEFAULTTONEAREST_ = 2;
    private enum WPARAM VK_OEM_PLUS_ = 0xBB;
    private enum WPARAM VK_OEM_MINUS_ = 0xBD;
    private enum DWORD DWMWA_USE_IMMERSIVE_DARK_MODE_ATTR = 20;
    private enum DWORD DWMWA_WINDOW_CORNER_PREFERENCE_ = 33;
    private enum DWORD DWMWCP_ROUND_ = 2;
    private enum DWORD DWMWA_CAPTION_COLOR_ = 35;
    private enum int CLEARTYPE_NATURAL_QUALITY_ = 6;
    private enum int SW_MINIMIZE_ = 6;
    private enum int SW_MAXIMIZE_ = 3;
    private enum int SW_RESTORE_ = 9;
    private enum LRESULT HTCLIENT_ = 1;
    private enum LRESULT HTCAPTION_ = 2;
    private enum LRESULT HTLEFT_ = 10;
    private enum LRESULT HTRIGHT_ = 11;
    private enum LRESULT HTTOP_ = 12;
    private enum LRESULT HTTOPLEFT_ = 13;
    private enum LRESULT HTTOPRIGHT_ = 14;
    private enum LRESULT HTBOTTOM_ = 15;
    private enum LRESULT HTBOTTOMLEFT_ = 16;
    private enum LRESULT HTBOTTOMRIGHT_ = 17;

    private struct MARGINS_
    {
        int cxLeftWidth, cxRightWidth, cyTopHeight, cyBottomHeight;
    }

    private struct MONITORINFO_
    {
        DWORD cbSize;
        RECT rcMonitor;
        RECT rcWork;
        DWORD dwFlags;
    }

    private struct TRACKMOUSEEVENT_
    {
        DWORD cbSize;
        DWORD dwFlags;
        HWND hwndTrack;
        DWORD dwHoverTime;
    }

    pragma(lib, "user32");
    pragma(lib, "gdi32");
    pragma(lib, "dwmapi");

    private extern (Windows) nothrow @nogc
    {
        alias SetDpiCtxFn = BOOL function(HANDLE);
        alias GetDpiForWindowFn = UINT function(HWND);
        HRESULT DwmSetWindowAttribute(HWND hwnd, DWORD dwAttribute, const(void)* pvAttribute, DWORD cbAttribute);
        HRESULT DwmExtendFrameIntoClientArea(HWND hwnd, const(MARGINS_)* pMarInset);
        BOOL SetProcessDPIAware();
        BOOL IsZoomed(HWND);
        ulong GetTickCount64();
        BOOL GetTextExtentExPointW(HDC, LPCWSTR, int, int, LPINT, LPINT, LPSIZE);
        HMONITOR MonitorFromWindow(HWND, DWORD);
        BOOL GetMonitorInfoW(HMONITOR, MONITORINFO_*);
        BOOL TrackMouseEvent(TRACKMOUSEEVENT_*);
    }

    private struct NamedFontEntry
    {
        char[64] fam = 0;
        ubyte famLen;
        int px;
        bool bold;
        HFONT font;
    }

    private __gshared NamedFontEntry[64] gNamedFontCache;
    private __gshared size_t gNamedFontCount;
    private __gshared HFONT[2][257] gDefaultFontCache;
    private __gshared FontSmoothingMode gFontSmoothing = FontSmoothingMode.osDefault;
    private __gshared HDC gMeasureDc;
    private __gshared HBITMAP gMeasureDib;
    private __gshared HGDIOBJ gMeasureOldBmp;
    private __gshared float gMeasureScale = 1.0f;

    private struct GdiMeasureCacheEntry
    {
        ulong hash;
        uint len;
        int physPx;
        bool bold;
        ubyte fontLen;
        char[48] fontBuf;
        char[96] textBuf;
        int cx = 0;
    }

    private __gshared GdiMeasureCacheEntry[2048] gMeasureCache;

    private size_t utf8ToUtf16(const(char)[] s, wchar[] outBuf) @trusted @nogc nothrow
    {
        size_t o;
        size_t i;
        while (i < s.length && o + 2 < outBuf.length)
        {
            uint c = cast(ubyte) s[i];
            uint cp;
            size_t len = 1;
            if (c < 0x80)
                cp = c;
            else if ((c & 0xE0) == 0xC0 && i + 1 < s.length)
            {
                cp = ((c & 0x1F) << 6) | (s[i + 1] & 0x3F);
                len = 2;
            }
            else if ((c & 0xF0) == 0xE0 && i + 2 < s.length)
            {
                cp = ((c & 0x0F) << 12) | ((s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
                len = 3;
            }
            else if ((c & 0xF8) == 0xF0 && i + 3 < s.length)
            {
                cp = ((c & 0x07) << 18) | ((s[i + 1] & 0x3F) << 12) | ((s[i + 2] & 0x3F) << 6) | (s[i + 3] & 0x3F);
                len = 4;
            }
            else
                cp = 0xFFFD;
            i += len;
            if (cp >= 0x10000)
            {
                cp -= 0x10000;
                outBuf[o++] = cast(wchar)(0xD800 + (cp >> 10));
                outBuf[o++] = cast(wchar)(0xDC00 + (cp & 0x3FF));
            }
            else
                outBuf[o++] = cast(wchar) cp;
        }
        return o;
    }

    /// Face used when a text run or measure call leaves the family empty.
    /// Must match the family DUI paints, or layout widths clip the last glyph.
    const(char)[] defaultUiFace() @trusted @nogc nothrow
    {
        import dui.window.font_defaults : resolveDuiDefaultFontFamily;
        auto face = resolveDuiDefaultFontFamily();
        return face.length ? face : "Segoe UI";
    }

    private HFONT fontFor(int px, bool bold, const(char)[] family = null) @trusted @nogc nothrow
    {
        if (px < 1) px = 1;
        if (px > 512) px = 512;
        const face = family.length ? family : defaultUiFace();
        if (!family.length && px <= 256)
        {
            auto cached = gDefaultFontCache[px][bold ? 1 : 0];
            if (cached !is null)
                return cached;
            wchar[64] wbuf = 0;
            const wn = utf8ToUtf16(face, wbuf[0 .. $ - 1]);
            wbuf[wn] = 0;
            auto f = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, duiGdiFontQuality(gFontSmoothing), DEFAULT_PITCH | FF_SWISS,
                wbuf.ptr);
            gDefaultFontCache[px][bold ? 1 : 0] = f;
            return f;
        }
        const(char)[] fam = face;
        if (fam.length > 63) fam = fam[0 .. 63];
        foreach (i; 0 .. gNamedFontCount)
        {
            ref e = gNamedFontCache[i];
            if (e.px == px && e.bold == bold && e.famLen == fam.length && e.fam[0 .. e.famLen] == fam)
                return e.font;
        }
        wchar[64] wbuf = 0;
        const wn = utf8ToUtf16(fam, wbuf[0 .. $ - 1]);
        wbuf[wn] = 0;
        auto f = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, duiGdiFontQuality(gFontSmoothing), DEFAULT_PITCH | FF_DONTCARE,
            wbuf.ptr);
        if (gNamedFontCount < gNamedFontCache.length)
        {
            ref e = gNamedFontCache[gNamedFontCount++];
            e.famLen = cast(ubyte) fam.length;
            e.fam[0 .. fam.length] = fam[];
            e.px = px;
            e.bold = bold;
            e.font = f;
        }
        return f;
    }

    private ulong fnv1aMeasure(const(char)[] text, int physPx, bool bold, const(char)[] fontFamily) @trusted @nogc nothrow
    {
        ulong h = 14695981039346656037UL;
        foreach (c; text)
        {
            h ^= cast(ubyte) c;
            h *= 1099511628211UL;
        }
        h ^= 0xFF;
        h *= 1099511628211UL;
        foreach (c; fontFamily)
        {
            h ^= cast(ubyte) c;
            h *= 1099511628211UL;
        }
        h ^= cast(ulong) physPx * 1315423911UL + (bold ? 0x9E3779B97F4A7C15UL : 0UL);
        return h | 1UL;
    }

    float gdiTextMeasureWithFont(const(char)[] text, float fontSize, bool bold, const(char)[] fontFamily) @trusted @nogc nothrow
    {
        if (!text.length)
            return 0;
        if (gMeasureDc is null)
            return defaultTextMeasure(text, fontSize, bold);
        const s = gMeasureScale > 0 ? gMeasureScale : 1.0f;
        const physPx = max(1, cast(int)(fontSize * s + 0.5f));
        const bool cacheable = text.length <= 96 && fontFamily.length <= 48;
        ulong h = 0;
        size_t slot = 0;
        if (cacheable)
        {
            h = fnv1aMeasure(text, physPx, bold, fontFamily);
            slot = cast(size_t)(h & (gMeasureCache.length - 1));
            auto e = &gMeasureCache[slot];
            if (e.hash == h && e.len == text.length && e.physPx == physPx && e.bold == bold
                && e.fontLen == fontFamily.length
                && e.fontBuf[0 .. e.fontLen] == fontFamily
                && e.textBuf[0 .. e.len] == text)
                return (cast(float) e.cx) / s;
        }
        wchar[4096] buf = void;
        const n = utf8ToUtf16(text, buf[]);
        if (!n)
            return 0;
        SelectObject(gMeasureDc, fontFor(physPx, bold, fontFamily));
        SIZE sz;
        if (!GetTextExtentExPointW(gMeasureDc, buf.ptr, cast(int) n, 0, null, null, &sz))
            return defaultTextMeasure(text, fontSize, bold);
        const res = (cast(float) sz.cx) / s;
        if (cacheable)
        {
            auto e = &gMeasureCache[slot];
            e.hash = h;
            e.len = cast(uint) text.length;
            e.physPx = physPx;
            e.bold = bold;
            e.fontLen = cast(ubyte) fontFamily.length;
            if (fontFamily.length)
                e.fontBuf[0 .. fontFamily.length] = fontFamily[];
            e.textBuf[0 .. text.length] = text[];
            e.cx = sz.cx;
        }
        return res;
    }

    float gdiTextMeasure(const(char)[] text, float fontSize, bool bold) @trusted @nogc nothrow
    {
        return gdiTextMeasureWithFont(text, fontSize, bold, null);
    }

    /// Install GDI ClearType text metrics into `dew.layout` so layout widths match rendered glyphs.
    void installGdiTextMeasure() @trusted
    {
        if (gMeasureDc is null)
        {
            gMeasureDc = CreateCompatibleDC(null);
            if (gMeasureDc !is null && gMeasureDib is null)
            {
                BITMAPINFO bi;
                bi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
                bi.bmiHeader.biWidth = 1;
                bi.bmiHeader.biHeight = -1;
                bi.bmiHeader.biPlanes = 1;
                bi.bmiHeader.biBitCount = 32;
                bi.bmiHeader.biCompression = BI_RGB;
                void* p;
                gMeasureDib = CreateDIBSection(gMeasureDc, &bi, DIB_RGB_COLORS, &p, null, 0);
                if (gMeasureDib !is null)
                    gMeasureOldBmp = SelectObject(gMeasureDc, gMeasureDib);
            }
        }
        setTextMeasure(&gdiTextMeasure);
        setTextMeasureWithFont(&gdiTextMeasureWithFont);
    }

    /// Native Win32 ClearType DIB/GDI render backend for `dew` display lists.
    final class GdiBackend : RenderBackend
    {
        HDC target;
        ColorRgba clearColor = ColorRgba.rgb(24, 24, 28);

        HDC memDc;
        HBITMAP dib;
        HGDIOBJ oldBmp;
        uint* bits;
        uint width, height;

        private struct Clip
        {
            int x0, y0, x1, y1;
        }

        private Clip[32] clips;
        private int clipDepth;
        private int savedDcs;
        private bool gdiPending;
        private float rrX = float.nan, rrY, rrW, rrH, rrR;
        private POINT[512] pathPts;
        private float[512] pathFltX;
        private float[512] pathFltY;
        private bool[512] pathIsMove;
        private size_t pathLen;
        private float pathCurX = 0, pathCurY = 0;

        this() @trusted
        {
            memDc = CreateCompatibleDC(null);
        }

        ~this() @trusted
        {
            shutdown();
        }

        private static uint pack(ColorRgba c) @safe @nogc pure nothrow
        {
            return (cast(uint) c.r << 16) | (cast(uint) c.g << 8) | cast(uint) c.b;
        }

        override void resize(uint w, uint h) @trusted
        {
            if (w == 0 || h == 0 || (w == width && h == height && bits !is null))
                return;
            if (dib !is null)
            {
                SelectObject(memDc, oldBmp);
                DeleteObject(dib);
                dib = null;
            }
            BITMAPINFO bi;
            bi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
            bi.bmiHeader.biWidth = cast(int) w;
            bi.bmiHeader.biHeight = -cast(int) h; // top-down DIB
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            bi.bmiHeader.biCompression = BI_RGB;
            void* p;
            dib = CreateDIBSection(memDc, &bi, DIB_RGB_COLORS, &p, null, 0);
            bits = cast(uint*) p;
            oldBmp = SelectObject(memDc, dib);
            width = w;
            height = h;
        }

        override void shutdown() @trusted
        {
            if (dib !is null)
            {
                SelectObject(memDc, oldBmp);
                DeleteObject(dib);
                dib = null;
                bits = null;
            }
            if (memDc !is null)
            {
                DeleteDC(memDc);
                memDc = null;
            }
        }

        override void present(ref DisplayList list, uint w, uint h) @trusted
        {
            resize(w, h);
            if (bits is null)
                return;
            clipDepth = 0;
            clips[clipDepth++] = Clip(0, 0, cast(int) width, cast(int) height);
            auto bg = list.hasClearColor ? list.clearColor : clearColor;
            bits[0 .. cast(size_t) width * height] = pack(bg);
            applyDuiRasterPolicy(list.renderPolicy);
            gFontSmoothing = list.renderPolicy.fontSmoothing;
            SetBkMode(memDc, TRANSPARENT);
            SetTextAlign(memDc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
            rrX = float.nan;

            foreach (ref cmd; list.cmds)
            {
                final switch (cmd.op)
                {
                case DrawOp.FillRect:
                    flushGdi();
                    coverRect(cmd.x, cmd.y, cmd.w, cmd.h, 0, 0, cmd.color);
                    rrX = float.nan;
                    break;
                case DrawOp.FillRoundedRect:
                    flushGdi();
                    coverRect(cmd.x, cmd.y, cmd.w, cmd.h, cmd.param, 0, cmd.color);
                    rrX = cmd.x; rrY = cmd.y; rrW = cmd.w; rrH = cmd.h; rrR = cmd.param;
                    break;
                case DrawOp.StrokeRect:
                    {
                        flushGdi();
                        float r = cmd.cornerRadius > 0 ? cmd.cornerRadius : 0;
                        if (r <= 0 && rrX == rrX && near(rrX, cmd.x) && near(rrY, cmd.y) && near(rrW, cmd.w) && near(rrH, cmd.h))
                            r = rrR;
                        coverRect(cmd.x, cmd.y, cmd.w, cmd.h, r, cmd.param > 0 ? cmd.param : 1, cmd.color);
                    }
                    break;
                case DrawOp.FillCircle:
                    flushGdi();
                    coverRect(cmd.x - cmd.param, cmd.y - cmd.param, cmd.param * 2, cmd.param * 2, cmd.param, 0, cmd.color);
                    break;
                case DrawOp.StrokeCircle:
                    {
                        flushGdi();
                        const ring = cmd.param > 0 ? cmd.param : 1;
                        coverRect(cmd.x - cmd.w, cmd.y - cmd.w, cmd.w * 2, cmd.w * 2, cmd.w, ring, cmd.color);
                    }
                    break;
                case DrawOp.Line:
                    flushGdi();
                    drawLineAA(cmd.x, cmd.y, cmd.w, cmd.h, cmd.param > 0 ? cmd.param : 1.5f, cmd.color);
                    break;
                case DrawOp.TextRun:
                    drawText(cmd);
                    break;
                case DrawOp.ClipPush:
                    pushClip(cast(int) cmd.x, cast(int) cmd.y, cast(int)(cmd.x + cmd.w + 0.999f),
                        cast(int)(cmd.y + cmd.h + 0.999f));
                    break;
                case DrawOp.ClipPop:
                    popClip();
                    break;
                case DrawOp.PathBegin:
                    pathLen = 0;
                    pathCurX = 0;
                    pathCurY = 0;
                    break;
                case DrawOp.PathMoveTo:
                    if (pathLen < pathPts.length)
                    {
                        pathFltX[pathLen] = cmd.x;
                        pathFltY[pathLen] = cmd.y;
                        pathIsMove[pathLen] = true;
                        pathPts[pathLen++] = POINT(cast(int)(cmd.x + 0.5f), cast(int)(cmd.y + 0.5f));
                    }
                    pathCurX = cmd.x;
                    pathCurY = cmd.y;
                    break;
                case DrawOp.PathLineTo:
                    if (pathLen < pathPts.length)
                    {
                        pathFltX[pathLen] = cmd.x;
                        pathFltY[pathLen] = cmd.y;
                        pathIsMove[pathLen] = false;
                        pathPts[pathLen++] = POINT(cast(int)(cmd.x + 0.5f), cast(int)(cmd.y + 0.5f));
                    }
                    pathCurX = cmd.x;
                    pathCurY = cmd.y;
                    break;
                case DrawOp.PathQuadTo:
                    {
                        const x0 = pathCurX, y0 = pathCurY;
                        enum segs = 24;
                        foreach (s; 1 .. segs + 1)
                        {
                            const t = cast(float) s / segs;
                            const it = 1.0f - t;
                            const px = it * it * x0 + 2 * it * t * cmd.c1x + t * t * cmd.x;
                            const py = it * it * y0 + 2 * it * t * cmd.c1y + t * t * cmd.y;
                            if (pathLen < pathPts.length)
                            {
                                pathFltX[pathLen] = px;
                                pathFltY[pathLen] = py;
                                pathIsMove[pathLen] = false;
                                pathPts[pathLen++] = POINT(cast(int)(px + 0.5f), cast(int)(py + 0.5f));
                            }
                        }
                        pathCurX = cmd.x;
                        pathCurY = cmd.y;
                    }
                    break;
                case DrawOp.PathCubicTo:
                    {
                        const x0 = pathCurX, y0 = pathCurY;
                        enum segs = 28;
                        foreach (s; 1 .. segs + 1)
                        {
                            const t = cast(float) s / segs;
                            const it = 1.0f - t;
                            const px = it * it * it * x0 + 3 * it * it * t * cmd.c1x + 3 * it * t * t * cmd.c2x + t * t * t * cmd.x;
                            const py = it * it * it * y0 + 3 * it * it * t * cmd.c1y + 3 * it * t * t * cmd.c2y + t * t * t * cmd.y;
                            if (pathLen < pathPts.length)
                            {
                                pathFltX[pathLen] = px;
                                pathFltY[pathLen] = py;
                                pathIsMove[pathLen] = false;
                                pathPts[pathLen++] = POINT(cast(int)(px + 0.5f), cast(int)(py + 0.5f));
                            }
                        }
                        pathCurX = cmd.x;
                        pathCurY = cmd.y;
                    }
                    break;
                case DrawOp.PathClose:
                    if (pathLen > 1 && pathLen < pathPts.length)
                    {
                        size_t startIdx = pathLen - 1;
                        while (startIdx > 0 && !pathIsMove[startIdx])
                            startIdx--;
                        pathFltX[pathLen] = pathFltX[startIdx];
                        pathFltY[pathLen] = pathFltY[startIdx];
                        pathIsMove[pathLen] = false;
                        pathPts[pathLen++] = pathPts[startIdx];
                    }
                    break;
                case DrawOp.PathFill:
                    flushGdi();
                    paintRecordedPath(cmd, true);
                    break;
                case DrawOp.PathStroke:
                    flushGdi();
                    paintRecordedPath(cmd, false);
                    break;
                case DrawOp.ImageBlit:
                case DrawOp.GlassRegion:
                    break;
                }
            }
            while (clipDepth > 1)
                popClip();
            flushGdi();
            if (target !is null)
                BitBlt(target, 0, 0, cast(int) width, cast(int) height, memDc, 0, 0, SRCCOPY);
        }

        /// Save the current DIB framebuffer as a 32-bit top-down BMP file (for visual tests/screenshots).
        bool writeBmp(string path) @trusted
        {
            import std.stdio : File;
            if (bits is null || width == 0 || height == 0)
                return false;
            flushGdi();
            const uint pixelBytes = width * height * 4;
            const uint headerSize = 14 + 40;
            const uint fileSize = headerSize + pixelBytes;

            ubyte[54] hdr = 0;
            hdr[0] = 'B';
            hdr[1] = 'M';
            *cast(uint*)(hdr.ptr + 2) = fileSize;
            *cast(uint*)(hdr.ptr + 10) = headerSize;
            *cast(uint*)(hdr.ptr + 14) = 40; // BITMAPINFOHEADER
            *cast(int*)(hdr.ptr + 18) = cast(int) width;
            *cast(int*)(hdr.ptr + 22) = -cast(int) height; // top-down
            *cast(ushort*)(hdr.ptr + 26) = 1; // planes
            *cast(ushort*)(hdr.ptr + 28) = 32; // bpp
            *cast(uint*)(hdr.ptr + 30) = 0; // BI_RGB
            *cast(uint*)(hdr.ptr + 34) = pixelBytes;

            try
            {
                auto f = File(path, "wb");
                f.rawWrite(hdr[]);
                const auto count = cast(size_t) width * height;
                f.rawWrite(bits[0 .. count]);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        private static bool near(float a, float b) @safe @nogc pure nothrow
        {
            const d = a - b;
            return d < 0.6f && d > -0.6f;
        }

        private void flushGdi() @trusted @nogc nothrow
        {
            if (gdiPending)
            {
                GdiFlush();
                gdiPending = false;
            }
        }

        private void pushClip(int x0, int y0, int x1, int y1) @trusted @nogc nothrow
        {
            const prev = clips[clipDepth - 1];
            const next = Clip(max(prev.x0, x0), max(prev.y0, y0), min(prev.x1, x1), min(prev.y1, y1));
            if (clipDepth < clips.length)
                clips[clipDepth++] = next;
            SaveDC(memDc);
            savedDcs++;
            IntersectClipRect(memDc, next.x0, next.y0, next.x1, next.y1);
        }

        private void popClip() @trusted @nogc nothrow
        {
            if (clipDepth > 1)
                clipDepth--;
            if (savedDcs > 0)
            {
                RestoreDC(memDc, -1);
                savedDcs--;
                SetBkMode(memDc, TRANSPARENT);
                SetTextAlign(memDc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
            }
        }

        private void blend(size_t idx, ColorRgba c, float cov) @trusted @nogc nothrow
        {
            const a = cast(int)(c.a * cov + 0.5f);
            if (a <= 0)
                return;
            if (a >= 255)
            {
                bits[idx] = pack(c);
                return;
            }
            const d = bits[idx];
            const dr = (d >> 16) & 0xFF, dg = (d >> 8) & 0xFF, db = d & 0xFF;
            const r = (c.r * a + dr * (255 - a)) / 255;
            const g = (c.g * a + dg * (255 - a)) / 255;
            const b = (c.b * a + db * (255 - a)) / 255;
            bits[idx] = (r << 16) | (g << 8) | b;
        }

        private void coverRect(float x, float y, float w, float h, float r, float ring, ColorRgba c) @trusted @nogc nothrow
        {
            if (w <= 0 || h <= 0 || c.a == 0)
                return;
            r = max(0f, min(r, min(w, h) * 0.5f));
            const cl = clips[clipDepth - 1];
            const x0 = max(cl.x0, cast(int) x);
            const y0 = max(cl.y0, cast(int) y);
            const x1 = min(cl.x1, cast(int)(x + w + 0.999f));
            const y1 = min(cl.y1, cast(int)(y + h + 0.999f));
            if (x0 >= x1 || y0 >= y1)
                return;

            if (ring <= 0 && r <= 0.5f && c.a == 255)
            {
                const fx0 = max(x0, cast(int)(x + 0.5f));
                const fx1 = min(x1, cast(int)(x + w + 0.5f));
                const fy0 = max(y0, cast(int)(y + 0.5f));
                const fy1 = min(y1, cast(int)(y + h + 0.5f));
                if (fx0 < fx1 && fy0 < fy1)
                {
                    const packed = pack(c);
                    foreach (py; fy0 .. fy1)
                    {
                        const size_t row = cast(size_t) py * width;
                        bits[row + fx0 .. row + fx1] = packed;
                    }
                    return;
                }
            }
            const ir = max(0f, r - ring);
            foreach (py; y0 .. y1)
            {
                const fy = py + 0.5f;
                const size_t row = cast(size_t) py * width;
                foreach (px; x0 .. x1)
                {
                    const fx = px + 0.5f;
                    float cov = rrCoverage(fx, fy, x, y, w, h, r);
                    if (ring > 0)
                        cov -= rrCoverage(fx, fy, x + ring, y + ring, w - ring * 2, h - ring * 2, ir);
                    if (cov > 0.002f)
                        blend(row + px, c, cov > 1 ? 1 : cov);
                }
            }
        }

        private static float rrCoverage(float fx, float fy, float x, float y, float w, float h, float r) @safe @nogc pure nothrow
        {
            if (w <= 0 || h <= 0)
                return 0;
            float cx = clamp01(fx - x + 0.5f) * clamp01(x + w - fx + 0.5f);
            float cy = clamp01(fy - y + 0.5f) * clamp01(y + h - fy + 0.5f);
            float cov = cx * cy;
            if (r <= 0.5f || cov <= 0)
                return cov;
            const ccx = fx < x + r ? x + r : (fx > x + w - r ? x + w - r : fx);
            const ccy = fy < y + r ? y + r : (fy > y + h - r ? y + h - r : fy);
            if (ccx == fx || ccy == fy)
                return cov;
            const dx = fx - ccx, dy = fy - ccy;
            return min(cov, clamp01(r - sqrt(dx * dx + dy * dy) + 0.5f));
        }

        private void drawLineAA(float x0, float y0, float x1, float y1, float strokeW, ColorRgba c) @trusted @nogc nothrow
        {
            if (c.a == 0)
                return;
            const halfW = max(0.5f, strokeW * 0.5f);
            const pad = halfW + 1.5f;
            const cl = clips[clipDepth - 1];
            const bx0 = max(cl.x0, cast(int)(min(x0, x1) - pad));
            const by0 = max(cl.y0, cast(int)(min(y0, y1) - pad));
            const bx1 = min(cl.x1, cast(int)(max(x0, x1) + pad + 1));
            const by1 = min(cl.y1, cast(int)(max(y0, y1) + pad + 1));
            const dx = x1 - x0, dy = y1 - y0;
            const len2 = dx * dx + dy * dy;
            foreach (py; by0 .. by1)
            {
                const fy = py + 0.5f;
                const size_t row = cast(size_t) py * width;
                foreach (px; bx0 .. bx1)
                {
                    const fx = px + 0.5f;
                    const t = len2 > 0 ? clamp01(((fx - x0) * dx + (fy - y0) * dy) / len2) : 0f;
                    const cx = x0 + t * dx - fx, cy = y0 + t * dy - fy;
                    const cov = clamp01(halfW + 0.5f - sqrt(cx * cx + cy * cy));
                    if (cov > 0.002f)
                        blend(row + px, c, cov);
                }
            }
        }

        private void paintRecordedPath(ref DrawCmd cmd, bool fill) @trusted @nogc nothrow
        {
            if (pathLen < 2 || bits is null)
                return;
            const cl = clips[clipDepth - 1];
            PixelSurface surf = PixelSurface(cast(ubyte*) bits, width, height, width * 4, true,
                RasterClip(cl.x0, cl.y0, cl.x1, cl.y1));
            RasterPath rpath;
            rpath.begin();
            foreach (i; 0 .. pathLen)
            {
                if (pathIsMove[i])
                    rpath.moveTo(pathFltX[i], pathFltY[i]);
                else
                    rpath.lineTo(pathFltX[i], pathFltY[i]);
            }
            if (fill)
                rpath.fill(surf, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
            else
                rpath.stroke(surf, cmd.param > 0 ? cmd.param : 1.5f,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a, cmd.roundCap);
        }

        private void drawPathStrokeAA(float strokeW, ColorRgba c) @trusted @nogc nothrow
        {
            if (pathLen < 2)
                return;
            foreach (i; 1 .. pathLen)
            {
                if (pathIsMove[i])
                    continue;
                drawLineAA(pathFltX[i - 1], pathFltY[i - 1], pathFltX[i], pathFltY[i], strokeW, c);
            }
        }

        private static float clamp01(float v) @safe @nogc pure nothrow
        {
            return v < 0 ? 0 : (v > 1 ? 1 : v);
        }

        private void drawText(ref DrawCmd cmd) @trusted nothrow
        {
            if (!cmd.text.length)
                return;
            if (clipDepth > 0)
            {
                const cl = clips[clipDepth - 1];
                const bx = cast(int) floor(cmd.x + 0.5f);
                const baseline = cast(int) floor(cmd.y + 0.5f);
                const approxAscent = max(8, cast(int)(cmd.fontSize * 1.4f + 2));
                const approxDescent = max(4, cast(int)(cmd.fontSize * 0.5f + 2));
                if (bx >= cl.x1 || baseline + approxDescent < cl.y0 || baseline - approxAscent > cl.y1)
                    return;
            }
            wchar[4096] buf = void;
            const n = utf8ToUtf16(cmd.text, buf[]);
            const int px = cast(int)(cmd.fontSize + 0.5f);
            const int tx = cast(int) floor(cmd.x + 0.5f);
            const int ty = cast(int) floor(cmd.y + 0.5f);
            if (px >= Win32GdiVariableFontSmoothCutoffPx)
            {
                const fam = cmd.fontFamily.length ? cmd.fontFamily : defaultUiFace();
                int cx = 0, cy = 0, cw = 0, ch = 0;
                if (clipDepth > 0)
                {
                    const cl = clips[clipDepth - 1];
                    cx = cl.x0;
                    cy = cl.y0;
                    cw = cl.x1 - cl.x0;
                    ch = cl.y1 - cl.y0;
                }
                if (drawWin32SmoothTextW(memDc, tx, ty, buf[0 .. n], px, fam, cmd.bold,
                        cmd.color.r, cmd.color.g, cmd.color.b, true, false, cx, cy, cw, ch))
                {
                    gdiPending = true;
                    return;
                }
            }
            SelectObject(memDc, fontFor(px, cmd.bold, cmd.fontFamily));
            SetTextColor(memDc, RGB(cmd.color.r, cmd.color.g, cmd.color.b));
            TextOutW(memDc, tx, ty, buf.ptr, cast(int) n);
            gdiPending = true;
        }

        private void drawPath(ref DrawCmd cmd) @trusted @nogc nothrow
        {
            if (pathLen < 2)
                return;
            const col = RGB(cmd.color.r, cmd.color.g, cmd.color.b);
            auto pen = CreatePen(PS_SOLID, max(1, cast(int)(cmd.param + 0.5f)), col);
            auto oldPen = SelectObject(memDc, pen);
            auto br = CreateSolidBrush(col);
            auto oldBr = SelectObject(memDc, br);
            Polygon(memDc, pathPts.ptr, cast(int) pathLen);
            SelectObject(memDc, oldBr);
            DeleteObject(br);
            SelectObject(memDc, oldPen);
            DeleteObject(pen);
            gdiPending = true;
        }
    }

    private struct HostContext
    {
        DuiApp* app;
        GdiBackend backend;
        HWND hwnd;
        void delegate(float deltaY) @safe onWheel;
        void delegate(bool isMaximized) @trusted onMaximizedChanged;
        bool lastDarkTitlebar;
        bool lastMaximized;
        bool trackingMouseLeave;
        float scale = 1.0f;
        bool buttonHeld;
        wchar pendingHigh;
        ulong lastFrameTick;

        float effectiveScale() const @safe @nogc pure nothrow
        {
            const z = app !is null && app.dew.userZoom > 0 ? app.dew.userZoom : 1.0f;
            return scale * z;
        }
    }

    private __gshared HostContext* g_ctx = null;

    private float dpiFor(HWND h) @trusted nothrow
    {
        auto u32 = GetModuleHandleW("user32.dll"w.ptr);
        if (u32 !is null)
            if (auto fn = cast(GetDpiForWindowFn) GetProcAddress(u32, "GetDpiForWindow"))
                if (const d = fn(h))
                    return cast(float) d;
        return 96.0f;
    }

    private void enableRimlessChrome(HWND hwnd) @trusted nothrow
    {
        if (hwnd is null)
            return;
        MARGINS_ m = MARGINS_(0, 0, 0, 1);
        DwmExtendFrameIntoClientArea(hwnd, &m);
        DWORD roundPref = DWMWCP_ROUND_;
        DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE_, &roundPref, DWORD.sizeof);
    }

    private void syncTitlebarTheme(HostContext* ctx) @trusted
    {
        if (ctx is null || ctx.hwnd is null || ctx.app is null)
            return;
        bool isDark = (ctx.app.theme.mode == ThemeMode.dark);
        if (isDark == ctx.lastDarkTitlebar)
            return;
        ctx.lastDarkTitlebar = isDark;
        BOOL val = isDark ? TRUE : FALSE;
        DwmSetWindowAttribute(ctx.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_ATTR, &val, val.sizeof);
        const bg = ctx.app.theme.current.colors.windowBackground;
        DWORD cap = RGB(bg.r, bg.g, bg.b);
        DwmSetWindowAttribute(ctx.hwnd, DWMWA_CAPTION_COLOR_, &cap, DWORD.sizeof);
    }

    private LRESULT rimlessHitTest(HostContext* ctx, LPARAM lp) @trusted
    {
        POINT pt = POINT(cast(short) LOWORD(lp), cast(short) HIWORD(lp));
        RECT wr;
        GetWindowRect(ctx.hwnd, &wr);
        if (!IsZoomed(ctx.hwnd))
        {
            const border = max(5, cast(int)(6 * ctx.scale));
            const left = pt.x < wr.left + border;
            const right = pt.x >= wr.right - border;
            const top = pt.y < wr.top + border;
            const bottom = pt.y >= wr.bottom - border;
            if (top && left) return HTTOPLEFT_;
            if (top && right) return HTTOPRIGHT_;
            if (bottom && left) return HTBOTTOMLEFT_;
            if (bottom && right) return HTBOTTOMRIGHT_;
            if (left) return HTLEFT_;
            if (right) return HTRIGHT_;
            if (top) return HTTOP_;
            if (bottom) return HTBOTTOM_;
        }
        POINT cpt = pt;
        ScreenToClient(ctx.hwnd, &cpt);
        const eff = ctx.effectiveScale();
        const lx = cpt.x / eff;
        const ly = cpt.y / eff;
        const role = hitTestWindowRole(ctx.app.dew.ui.store, ctx.app.dew.root, lx, ly);
        if (role == HitTestRole.caption)
            return HTCAPTION_;
        return HTCLIENT_;
    }

    private void invalidateHost(HostContext* ctx) @trusted nothrow
    {
        if (ctx !is null && ctx.hwnd !is null)
            InvalidateRect(ctx.hwnd, null, FALSE);
    }

    private HICON loadPathmanIcon(HINSTANCE hInst) @trusted nothrow
    {
        import std.file : exists, thisExePath;
        import std.path : buildPath, dirName;

        try
        {
            const exeDir = dirName(thisExePath());
            foreach (cand; [
                buildPath(exeDir, "pathman.ico"),
                buildPath(exeDir, "assets", "icons", "pathman.ico"),
            ])
            {
                if (!exists(cand))
                    continue;
                auto h = cast(HICON) LoadImageW(null, cand.toUTF16z, IMAGE_ICON_, 0, 0,
                    LR_LOADFROMFILE_ | LR_DEFAULTSIZE_);
                if (h !is null)
                    return h;
            }
        }
        catch (Exception)
        {
        }
        auto res = LoadIconW(hInst, MAKEINTRESOURCEW(1));
        if (res !is null)
            return res;
        return LoadIconW(null, IDI_APPLICATION);
    }

    private void syncMonitorResolution(HostContext* ctx) @trusted nothrow
    {
        if (ctx is null || ctx.hwnd is null || ctx.app is null)
            return;
        auto mon = MonitorFromWindow(ctx.hwnd, MONITOR_DEFAULTTONEAREST_);
        if (mon is null)
            return;
        MONITORINFO_ mi;
        mi.cbSize = MONITORINFO_.sizeof;
        if (!GetMonitorInfoW(mon, &mi))
            return;
        const int mw = mi.rcMonitor.right - mi.rcMonitor.left;
        const int mh = mi.rcMonitor.bottom - mi.rcMonitor.top;
        if (mw > 0 && mh > 0)
            ctx.app.dew.setDisplayResolution(cast(uint) mw, cast(uint) mh);
    }

    private void syncClientSize(HostContext* ctx) @trusted
    {
        if (ctx is null || ctx.hwnd is null || ctx.app is null)
            return;
        RECT rc;
        if (!GetClientRect(ctx.hwnd, &rc))
            return;
        const int pw = max(1, rc.right - rc.left);
        const int ph = max(1, rc.bottom - rc.top);
        gMeasureScale = ctx.effectiveScale();
        ctx.app.dew.syncFromFramebuffer(pw, ph, ScaleFactor(ctx.scale, ctx.scale));
        ctx.app.requestRebuild();
    }

    private string mapVirtualKey(WPARAM wp) pure @safe @nogc nothrow
    {
        switch (wp)
        {
            case VK_BACK:   return "Backspace";
            case VK_TAB:    return "Tab";
            case VK_RETURN: return "Enter";
            case VK_ESCAPE: return "Escape";
            case VK_DELETE: return "Delete";
            case VK_LEFT:   return "ArrowLeft";
            case VK_RIGHT:  return "ArrowRight";
            case VK_UP:     return "ArrowUp";
            case VK_DOWN:   return "ArrowDown";
            case VK_HOME:   return "Home";
            case VK_END:    return "End";
            default:
                if (wp >= 'A' && wp <= 'Z')
                {
                    static immutable string[26] letters = [
                        "A","B","C","D","E","F","G","H","I","J","K","L","M",
                        "N","O","P","Q","R","S","T","U","V","W","X","Y","Z"
                    ];
                    return letters[wp - 'A'];
                }
                return null;
        }
    }

    private PointerEvent makePointerEvent(HostContext* ctx, LPARAM lp, PointerPhase phase, bool pressed) @safe @nogc nothrow
    {
        const eff = ctx.effectiveScale();
        const float x = cast(float) cast(short)(lp & 0xFFFF) / eff;
        const float y = cast(float) cast(short)((lp >> 16) & 0xFFFF) / eff;
        PointerEvent ev;
        ev.x = x;
        ev.y = y;
        ev.kind = PointerKind.Mouse;
        ev.phase = phase;
        ev.button = PointerButton.Left;
        ev.pressed = pressed;
        ev.primary = true;
        return ev;
    }

    private void pasteClipboard(HostContext* ctx) @trusted
    {
        import std.conv : to;
        import std.utf : toUTF8;

        if (!IsClipboardFormatAvailable(CF_UNICODETEXT) || !OpenClipboard(ctx.hwnd))
            return;
        string text;
        {
            scope (exit) CloseClipboard();
            auto h = GetClipboardData(CF_UNICODETEXT);
            if (h is null)
                return;
            auto p = cast(wchar*) GlobalLock(h);
            if (p is null)
                return;
            size_t n;
            while (p[n] != 0)
                n++;
            text = toUTF8(p[0 .. n]);
            GlobalUnlock(h);
        }
        foreach (dchar c; text)
        {
            if (c == '\r')
                continue;
            if (c == '\n')
                ctx.app.key(keyDown("Enter"));
            else if (c >= 32)
                ctx.app.textInput(textInput(to!string(c)));
        }
        ctx.app.requestRebuild();
        invalidateHost(ctx);
    }

    private extern (Windows) LRESULT wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow
    {
        auto ctx = g_ctx;
        try
        {
            if (ctx is null)
                return DefWindowProcW(hwnd, msg, wp, lp);

            switch (msg)
            {
                case WM_NCCALCSIZE_:
                    if (wp != 0)
                    {
                        if (IsZoomed(hwnd))
                        {
                            auto p = cast(NCCALCSIZE_PARAMS*) lp;
                            auto mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST_);
                            MONITORINFO_ mi;
                            mi.cbSize = MONITORINFO_.sizeof;
                            if (mon !is null && GetMonitorInfoW(mon, &mi))
                                p.rgrc[0] = mi.rcWork;
                        }
                        return 0;
                    }
                    break;

                case WM_NCACTIVATE_:
                    return TRUE;

                case WM_NCHITTEST_:
                    return rimlessHitTest(ctx, lp);

                case WM_APP_REFRESH:
                    ctx.app.requestRebuild();
                    invalidateHost(ctx);
                    return 0;

                case WM_SIZE:
                    if (wp != SIZE_MINIMIZED)
                    {
                        const bool isMax = IsZoomed(hwnd) != 0;
                        if (isMax != ctx.lastMaximized)
                        {
                            ctx.lastMaximized = isMax;
                            if (ctx.onMaximizedChanged !is null)
                                ctx.onMaximizedChanged(isMax);
                        }
                        syncClientSize(ctx);
                        invalidateHost(ctx);
                    }
                    return 0;

                case WM_DISPLAYCHANGE_:
                    syncMonitorResolution(ctx);
                    syncClientSize(ctx);
                    invalidateHost(ctx);
                    return 0;

                case WM_DPICHANGED_:
                    {
                        ctx.scale = HIWORD(wp) / 96.0f;
                        auto r = cast(RECT*) lp;
                        SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top,
                            SWP_NOZORDER | SWP_NOACTIVATE);
                        syncMonitorResolution(ctx);
                        syncClientSize(ctx);
                        invalidateHost(ctx);
                    }
                    return 0;

                case WM_ERASEBKGND:
                    return 1; // prevent white flicker during resize

                case WM_PAINT:
                {
                    PAINTSTRUCT ps;
                    HDC hdc = BeginPaint(hwnd, &ps);
                    scope (exit) EndPaint(hwnd, &ps);
                    syncTitlebarTheme(ctx);
                    const t = GetTickCount64();
                    const dt = ctx.lastFrameTick ? cast(float)(t - ctx.lastFrameTick) : 16f;
                    ctx.lastFrameTick = t;
                    gMeasureScale = ctx.effectiveScale();
                    ctx.backend.clearColor = ctx.app.theme.current.colors.windowBackground;
                    ctx.backend.target = hdc;
                    ctx.app.frame(ctx.app.theme.animating ? (dt > 64 ? 64 : dt) : 0);
                    ctx.backend.target = null;
                    return 0;
                }

                case WM_MOUSEMOVE:
                    if (!ctx.trackingMouseLeave)
                    {
                        TRACKMOUSEEVENT_ tme;
                        tme.cbSize = TRACKMOUSEEVENT_.sizeof;
                        tme.dwFlags = TME_LEAVE_;
                        tme.hwndTrack = hwnd;
                        if (TrackMouseEvent(&tme))
                            ctx.trackingMouseLeave = true;
                    }
                    ctx.app.pointer(makePointerEvent(ctx, lp, PointerPhase.Move, ctx.buttonHeld));
                    invalidateHost(ctx);
                    return 0;

                case WM_MOUSELEAVE_:
                    ctx.trackingMouseLeave = false;
                    {
                        PointerEvent ev;
                        ev.phase = PointerPhase.Cancel;
                        ev.kind = PointerKind.Mouse;
                        ev.x = -1;
                        ev.y = -1;
                        ctx.app.pointer(ev);
                    }
                    invalidateHost(ctx);
                    return 0;

                case WM_SETCURSOR:
                    if (LOWORD(lp) == 1)
                    {
                        const shape = ctx.app.hoveredCursor(ctx.app.lastPointerX, ctx.app.lastPointerY);
                        LPCWSTR cur = IDC_ARROW;
                        switch (shape)
                        {
                            case CursorShape.Pointer: cur = IDC_HAND; break;
                            case CursorShape.IBeam:   cur = IDC_IBEAM; break;
                            default:                  cur = IDC_ARROW; break;
                        }
                        SetCursor(LoadCursorW(null, cur));
                        return 1;
                    }
                    break;

                case WM_LBUTTONDOWN:
                case WM_LBUTTONDBLCLK:
                    SetCapture(hwnd);
                    ctx.buttonHeld = true;
                    ctx.app.pointer(makePointerEvent(ctx, lp, PointerPhase.Down, true));
                    invalidateHost(ctx);
                    return 0;

                case WM_LBUTTONUP:
                    ReleaseCapture();
                    ctx.buttonHeld = false;
                    ctx.app.pointer(makePointerEvent(ctx, lp, PointerPhase.Up, false));
                    invalidateHost(ctx);
                    return 0;

                case WM_MOUSEWHEEL:
                {
                    const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                    const delta = cast(short) HIWORD(wp);
                    if (ctrl)
                    {
                        if (delta > 0)
                            ctx.app.dew.zoomIn();
                        else
                            ctx.app.dew.zoomOut();
                        syncClientSize(ctx);
                        invalidateHost(ctx);
                        return 0;
                    }
                    if (ctx.onWheel !is null)
                    {
                        ctx.onWheel(cast(float)(-delta) * 0.4f);
                        invalidateHost(ctx);
                    }
                    return 0;
                }

                case WM_KEYDOWN:
                case WM_SYSKEYDOWN:
                {
                    const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                    const shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                    const alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                    if (ctrl && !alt && wp == 'V')
                    {
                        pasteClipboard(ctx);
                        return 0;
                    }
                    if (ctrl && !alt)
                    {
                        if (wp == VK_OEM_PLUS_ || wp == VK_ADD)
                        {
                            ctx.app.dew.zoomIn();
                            syncClientSize(ctx);
                            invalidateHost(ctx);
                            return 0;
                        }
                        if (wp == VK_OEM_MINUS_ || wp == VK_SUBTRACT)
                        {
                            ctx.app.dew.zoomOut();
                            syncClientSize(ctx);
                            invalidateHost(ctx);
                            return 0;
                        }
                        if (wp == '0' || wp == VK_NUMPAD0)
                        {
                            ctx.app.dew.resetZoom();
                            syncClientSize(ctx);
                            invalidateHost(ctx);
                            return 0;
                        }
                    }
                    auto name = mapVirtualKey(wp);
                    if (name.length > 0)
                    {
                        KeyEvent ev;
                        ev.phase = (lp & (1 << 30)) ? KeyPhase.Repeat : KeyPhase.Down;
                        ev.key = name;
                        ev.shift = shift;
                        ev.ctrl = ctrl;
                        ev.alt = alt;
                        if (ctx.app.key(ev))
                        {
                            ctx.app.requestRebuild();
                            invalidateHost(ctx);
                        }
                        return 0;
                    }
                    break;
                }

                case WM_CHAR:
                {
                    if ((GetKeyState(VK_CONTROL) & 0x8000) != 0)
                        return 0;
                    const wc = cast(wchar) wp;
                    if (wc >= 0xD800 && wc < 0xDC00)
                    {
                        ctx.pendingHigh = wc;
                        return 0;
                    }
                    dchar c = wc;
                    if (wc >= 0xDC00 && wc < 0xE000 && ctx.pendingHigh)
                    {
                        c = 0x10000 + ((ctx.pendingHigh - 0xD800) << 10) + (wc - 0xDC00);
                        ctx.pendingHigh = 0;
                    }
                    if (c < 32 || c == 127)
                        return 0;
                    import std.conv : to;
                    ctx.app.textInput(textInput(to!string(c)));
                    ctx.app.requestRebuild();
                    invalidateHost(ctx);
                    return 0;
                }

                case WM_TIMER:
                    if (ctx.app.hasActiveAnimations())
                    {
                        if (ctx.app.tickAnimations())
                            invalidateHost(ctx);
                    }
                    return 0;

                case WM_GETMINMAXINFO:
                {
                    auto mmi = cast(MINMAXINFO*) lp;
                    mmi.ptMinTrackSize.x = cast(int)(760 * ctx.scale);
                    mmi.ptMinTrackSize.y = cast(int)(520 * ctx.scale);
                    return 0;
                }

                case WM_DESTROY:
                    PostQuitMessage(0);
                    return 0;

                default:
                    break;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }
        catch (Throwable)
        {
            return 0;
        }
    }

    /// Launch a native rimless Win32 desktop window running `app` with ClearType GDI rendering.
    void runWin32DesktopWindow(
        ref DuiApp app,
        string title,
        uint winW = 1120,
        uint winH = 740,
        void delegate(float deltaY) @safe onWheel = null,
        void delegate(Win32WindowBridge bridge) @trusted onBridge = null,
        void delegate(bool isMaximized) @trusted onMaximizedChanged = null
    ) @trusted
    {
        auto u32 = LoadLibraryW("user32.dll"w.ptr);
        if (u32 !is null)
        {
            if (auto fn = cast(SetDpiCtxFn) GetProcAddress(u32, "SetProcessDpiAwarenessContext"))
                fn(cast(HANDLE) -4);
            else
                SetProcessDPIAware();
        }
        installGdiTextMeasure();
        prepareDuiWin32Host(app);

        HINSTANCE hInst = GetModuleHandleW(null);
        auto className = toUTF16z("DevCentrPathmanDuiWindow");

        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.style = CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS;
        wc.lpfnWndProc = &wndProc;
        wc.hInstance = hInst;
        wc.hCursor = LoadCursorW(null, cast(LPCWSTR) IDC_ARROW);
        HICON appIcon = loadPathmanIcon(hInst);
        wc.hIcon = appIcon;
        wc.hIconSm = appIcon;
        wc.lpszClassName = className;

        if (!RegisterClassExW(&wc))
        {
            stderr.writeln("pathman-gui: RegisterClassExW failed");
            return;
        }

        auto gdi = new GdiBackend();
        app.dew.backend = gdi;

        HostContext ctx;
        ctx.app = &app;
        ctx.backend = gdi;
        ctx.onWheel = onWheel;
        ctx.onMaximizedChanged = onMaximizedChanged;
        ctx.lastDarkTitlebar = false;
        g_ctx = &ctx;
        scope (exit) g_ctx = null;

        RECT wa;
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        const int ww = min(cast(int) winW, wa.right - wa.left);
        const int wh = min(cast(int) winH, wa.bottom - wa.top);
        const int x = wa.left + (wa.right - wa.left - ww) / 2;
        const int y = wa.top + (wa.bottom - wa.top - wh) / 2;

        HWND hwnd = CreateWindowExW(
            0,
            className,
            toUTF16z(title),
            WS_OVERLAPPEDWINDOW,
            x, y, ww, wh,
            null, null, hInst, null
        );
        if (hwnd is null)
        {
            stderr.writeln("pathman-gui: CreateWindowExW failed");
            return;
        }
        ctx.hwnd = hwnd;
        enableRimlessChrome(hwnd);
        SetWindowPos(hwnd, null, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);

        if (appIcon !is null)
        {
            SendMessageW(hwnd, WM_SETICON_, ICON_BIG_, cast(LPARAM) appIcon);
            SendMessageW(hwnd, WM_SETICON_, ICON_SMALL_, cast(LPARAM) appIcon);
        }
        ctx.scale = dpiFor(hwnd) / 96.0f;
        syncMonitorResolution(&ctx);
        gMeasureScale = ctx.effectiveScale();

        if (onBridge !is null)
        {
            Win32WindowBridge bridge;
            bridge.controls.onMinimize = () @trusted {
                if (hwnd !is null) ShowWindow(hwnd, SW_MINIMIZE_);
            };
            bridge.controls.onMaximizeRestore = () @trusted {
                if (hwnd !is null) ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE_ : SW_MAXIMIZE_);
            };
            bridge.controls.onClose = () @trusted {
                if (hwnd !is null) PostMessageW(hwnd, WM_CLOSE, 0, 0);
            };
            bridge.controls.isMaximized = IsZoomed(hwnd) != 0;
            bridge.postRefresh = () @trusted nothrow {
                if (hwnd !is null) PostMessageW(hwnd, WM_APP_REFRESH, 0, 0);
            };
            onBridge(bridge);
        }

        SetTimer(hwnd, 1, 16, null);
        scope (exit) KillTimer(hwnd, 1);

        syncClientSize(&ctx);
        syncTitlebarTheme(&ctx);
        ShowWindow(hwnd, SW_SHOWNORMAL);
        UpdateWindow(hwnd);

        MSG msg;
        while (GetMessageW(&msg, null, 0, 0) > 0)
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}
