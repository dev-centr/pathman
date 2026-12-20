/// Entry point for the standalone `pathman-gui` desktop edition (D + `dui` + `dew`).
module pathman_gui.gui_main;

import dui;
import pathman.utils : PATHMAN_VERSION;
import pathman_gui.app_ui;
import pathman_gui.console_attach : attachParentConsoleIfAny;
import pathman_gui.win32_host;
import std.algorithm : canFind, startsWith;
import std.stdio : stderr, writeln;

int main(string[] args)
{
    bool isHeadless = args.canFind("--headless-test");
    bool isVersion = args.canFind("--version") || args.canFind("-v");
    bool isHelp = args.canFind("--help") || args.canFind("-h");
    string screenshotPath;
    foreach (a; args)
    {
        if (a.startsWith("--screenshot="))
            screenshotPath = a["--screenshot=".length .. $];
    }

    if (isHeadless || isVersion || isHelp || screenshotPath.length > 0)
        attachParentConsoleIfAny();

    if (isVersion)
    {
        writeln("pathman-gui ", PATHMAN_VERSION);
        return 0;
    }

    if (isHelp)
    {
        writeln("pathman-gui ", PATHMAN_VERSION, " - Windows PATH & FreeCLI CLI Shim Manager");
        writeln("Usage: pathman-gui [--headless-test] [--screenshot=<path.bmp>] [--version]");
        return 0;
    }

    version (Windows)
        installGdiTextMeasure();

    PathmanGuiModel model;
    DuiApp app;
    model.bind(app);
    model.refreshAll();

    app.init((ref UiBuilder ui) => model.buildRoot(ui));
    app.theme.reset(ThemeMode.dark);

    if (screenshotPath.length > 0)
    {
        version (Windows)
        {
            auto gdi = new GdiBackend();
            app.dew.backend = gdi;
            app.dew.syncFromFramebuffer(1120, 740, ScaleFactor(1.0f, 1.0f));
            app.resize(1120, 740);
            model.activePage = 0;
            app.frame(16f);
            if (!gdi.writeBmp(screenshotPath))
            {
                stderr.writeln("Failed to write screenshot: ", screenshotPath);
                return 1;
            }
            writeln("Saved screenshot to ", screenshotPath);
            return 0;
        }
        else
        {
            stderr.writeln("--screenshot currently requires Windows GdiBackend.");
            return 1;
        }
    }

    if (isHeadless)
    {
        version (Windows)
        {
            // Automated headless render & real-glyph verification through Win32 ClearType GdiBackend
            auto gdi = new GdiBackend();
            app.dew.backend = gdi;
            app.dew.syncFromFramebuffer(1120, 740, ScaleFactor(1.0f, 1.0f));
            app.resize(1120, 740);

            import std.exception : enforce;
            model.activePage = 0;
            app.frame(16f);
            enforce(gdi.bits !is null && gdi.width == 1120 && gdi.height == 740,
                "Expected initialized 1120x740 GDI framebuffer");

            // Verify real multi-scanline glyphs were drawn in the toolbar title region ("Pathman")
            // rather than flat placeholder horizontal bars from SoftwareBackend.
            // Sample background from a known empty spot inside the toolbar (x=8, y=6).
            const uint bg = gdi.bits[cast(size_t) 6 * gdi.width + 8] & 0x00FFFFFF;
            size_t activeRows = 0;
            bool[size_t] widthBuckets;
            foreach (y; 10 .. 34)
            {
                size_t rowHits = 0;
                const size_t rowBase = cast(size_t) y * gdi.width;
                foreach (x; 12 .. 92)
                {
                    if ((gdi.bits[rowBase + x] & 0x00FFFFFF) != bg)
                        rowHits++;
                }
                if (rowHits > 0)
                {
                    activeRows++;
                    widthBuckets[rowHits] = true;
                }
            }
            enforce(activeRows >= 6, "Expected real multi-scanline text glyphs in toolbar (activeRows >= 6)");
            enforce(widthBuckets.length >= 3, "Expected varied glyph scanline widths (not flat horizontal bars)");

            foreach (page; 1 .. 6)
            {
                model.activePage = page;
                app.frame(16f);
                enforce(gdi.bits !is null && gdi.width == 1120 && gdi.height == 740,
                    "Expected initialized 1120x740 GDI framebuffer on page switch");
            }
            model.toggleTheme();
            app.frame(16f);
            writeln("pathman-gui headless smoke test PASSED (GDI ClearType: 6 pages + light/dark, activeRows=", activeRows, ", distinctWidths=", widthBuckets.length, ").");
            return 0;
        }
        else
        {
            auto sw = new SoftwareBackend(1120, 740);
            app.dew.backend = sw;
            app.resize(1120, 740);
            foreach (page; 0 .. 6)
            {
                model.activePage = page;
                app.frame(16f);
                assert(sw.pixels.length == 1120 * 740 * 4);
            }
            model.toggleTheme();
            app.frame(16f);
            writeln("pathman-gui headless smoke test PASSED (6 pages + light/dark theme rendered).");
            return 0;
        }
    }

    version (Windows)
    {
        runWin32DesktopWindow(app, "Pathman - Windows PATH & Shim Manager", 1120, 740,
            (float dy) @safe { model.onScrollWheel(dy); });
        return 0;
    }
    else
    {
        stderr.writeln("pathman-gui desktop window host currently targets Windows.");
        return 1;
    }
}
