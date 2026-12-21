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
    string screenshotTooltip;
    foreach (a; args)
    {
        if (a.startsWith("--screenshot="))
            screenshotPath = a["--screenshot=".length .. $];
        else if (a.startsWith("--screenshot-tooltip="))
            screenshotTooltip = a["--screenshot-tooltip=".length .. $];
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
        writeln("Usage: pathman-gui [--headless-test] [--screenshot=<path.bmp>] [--screenshot-tooltip=<refresh|theme>] [--version]");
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
            if (screenshotTooltip.length > 0)
            {
                string want = screenshotTooltip == "theme" ? "Switch to light theme" : "Refresh live Registry PATH";
                NodeId targetId;
                foreach (i, ref n; app.dew.ui.store.nodes)
                {
                    if (app.paintHints.lookup(NodeId(cast(uint) i)).tooltipText == want)
                    {
                        targetId = NodeId(cast(uint) i);
                        break;
                    }
                }
                if (targetId.valid)
                {
                    const tn = app.dew.ui.store[targetId];
                    app.pointer(mouseMove(tn.x + tn.w * 0.5f, tn.y + tn.h * 0.5f));
                    app.frame(550f);
                }
            }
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

            // Verify every child inside the 44px top bar is vertically centered around y=22.0f
            // and verify floating hover tooltips on Refresh & ThemeToggle buttons.
            import std.math : fabs;
            NodeId topBarId = app.dew.ui.store[app.dew.root].firstChild;
            enforce(topBarId.valid && fabs(app.dew.ui.store[topBarId].h - 44.0f) <= 0.5f,
                "Expected 44px standardized WindowTitleBar");
            NodeId refreshId, themeId;
            for (NodeId c = app.dew.ui.store[topBarId].firstChild; c.valid; c = app.dew.ui.store[c].nextSibling)
            {
                const n = app.dew.ui.store[c];
                if (n.kind == NodeKind.Spacer)
                    continue;
                const cy = n.y + n.h * 0.5f;
                enforce(fabs(cy - 22.0f) <= 1.0f,
                    "Expected top-bar child vertically centered at y=22.0f");
                const tip = app.paintHints.lookup(c).tooltipText;
                if (tip == "Refresh live Registry PATH")
                    refreshId = c;
                else if (tip == "Switch to light theme")
                    themeId = c;
            }
            enforce(refreshId.valid && themeId.valid, "Expected Refresh and ThemeToggle tooltips on top bar");

            // Test Refresh tooltip dwell + right-edge clamping
            {
                const rn = app.dew.ui.store[refreshId];
                app.pointer(mouseMove(rn.x + rn.w * 0.5f, rn.y + rn.h * 0.5f));
                app.frame(550f);
                enforce(app.tooltips.visible && app.tooltips.activeText == "Refresh live Registry PATH",
                    "Expected Refresh tooltip visible after hover dwell");
                float tx, ty, tw, th;
                app.tooltips.computeRect(1120, 740, tx, ty, tw, th);
                enforce(tx >= 8.0f && tx + tw <= 1112.0f, "Expected Refresh tooltip clamped horizontally");
                enforce(ty >= rn.y + rn.h, "Expected Refresh tooltip below top bar");
            }

            // Test ThemeToggle tooltip in dark mode
            {
                const tn = app.dew.ui.store[themeId];
                app.pointer(mouseMove(tn.x + tn.w * 0.5f, tn.y + tn.h * 0.5f));
                enforce(app.tooltips.visible && app.tooltips.activeText == "Switch to light theme",
                    "Expected dark-mode ThemeToggle tooltip");
                float tx, ty, tw, th;
                app.tooltips.computeRect(1120, 740, tx, ty, tw, th);
                enforce(tx >= 8.0f && tx + tw <= 1112.0f, "Expected ThemeToggle tooltip clamped horizontally");
            }

            foreach (page; 1 .. 6)
            {
                model.activePage = page;
                app.frame(16f);
                enforce(gdi.bits !is null && gdi.width == 1120 && gdi.height == 740,
                    "Expected initialized 1120x740 GDI framebuffer on page switch");
            }
            model.toggleTheme();
            app.frame(16f);
            // Verify ThemeToggle tooltip switches to "Switch to dark theme" in light mode
            {
                NodeId lightThemeId;
                foreach (i, ref n; app.dew.ui.store.nodes)
                {
                    if (app.paintHints.lookup(NodeId(cast(uint) i)).tooltipText == "Switch to dark theme")
                    {
                        lightThemeId = NodeId(cast(uint) i);
                        break;
                    }
                }
                enforce(lightThemeId.valid, "Expected 'Switch to dark theme' tooltip in light mode");
                const ln = app.dew.ui.store[lightThemeId];
                app.pointer(mouseMove(ln.x + ln.w * 0.5f, ln.y + ln.h * 0.5f));
                app.frame(550f);
                enforce(app.tooltips.visible && app.tooltips.activeText == "Switch to dark theme",
                    "Expected light-mode ThemeToggle tooltip visible");
            }
            writeln("pathman-gui headless smoke test PASSED (GDI ClearType: 6 pages + light/dark + top-bar align + tooltips, activeRows=", activeRows, ", distinctWidths=", widthBuckets.length, ").");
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
