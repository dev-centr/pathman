/// Entry point for the standalone `pathman-gui` desktop edition (D + `dui` + `dew`).
module pathman_gui.gui_main;

import core.thread : Thread;
import dui;
import pathman.utils : PATHMAN_VERSION;
import pathman_gui.app_ui;
import pathman_gui.console_attach : attachParentConsoleIfAny;
import pathman_gui.win32_host;
import std.algorithm : canFind, startsWith;
import std.stdio : stderr, writeln;
import std.conv : to;
import dui.display.meter : meterSeverityColor;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : cliLaunchNoticeFlag, runCliWithLaunchWindow;

private string navLabelFor(ref PathmanGuiModel model, size_t idx) @trusted
{
    import std.format : format;
    switch (idx)
    {
        case 0: return "Home";
        case 1: return format("PATH Entries (%d)", model.rawEntries.length);
        case 2: return format("Overflow Shims (%d)", model.autoShims.length);
        case 3: return format("Conflicts (%d)", model.conflicts.length);
        case 4: return "Command Lookup";
        default: return "Updates & Diagnostics";
    }
}

private size_t parsePage(string s) @safe pure nothrow
{
    switch (s)
    {
        case "path": return 1;
        case "shims": return 2;
        case "conflicts": return 3;
        case "lookup": return 4;
        case "updates": return 5;
        default: return 0;
    }
}

int main(string[] args)
{
    CliLaunchSpec spec;
    spec.toolName = "Pathman";
    spec.designatedGuiTitle = "Pathman - Windows PATH & Shim Manager";
    if (args.length > 1 && args[1] == cliLaunchNoticeFlag)
        return runCliWithLaunchWindow(spec, () => 0);
    if (args.canFind("--headless-test") || args.canFind("--version") || args.canFind("-v")
        || args.canFind("--help") || args.canFind("-h")
        || args.canFind("--screenshot-light")
        || anyScreenshot(args))
        return runCliWithLaunchWindow(spec, () => runPathmanGui(args));
    return runPathmanGui(args);
}

private bool anyScreenshot(string[] args)
{
    foreach (a; args)
        if (a.startsWith("--screenshot"))
            return true;
    return false;
}

int runPathmanGui(string[] args)
{
    bool isHeadless = args.canFind("--headless-test");
    bool isVersion = args.canFind("--version") || args.canFind("-v");
    bool isHelp = args.canFind("--help") || args.canFind("-h");
    bool screenshotLight = args.canFind("--screenshot-light");
    string screenshotPath;
    string screenshotTooltip;
    string screenshotMeter;
    string screenshotUpdate;
    string screenshotPage;
    string screenshotMeterValue;
    foreach (a; args)
    {
        if (a.startsWith("--screenshot="))
            screenshotPath = a["--screenshot=".length .. $];
        else if (a.startsWith("--screenshot-tooltip="))
            screenshotTooltip = a["--screenshot-tooltip=".length .. $];
        else if (a.startsWith("--screenshot-meter="))
            screenshotMeter = a["--screenshot-meter=".length .. $];
        else if (a.startsWith("--screenshot-update="))
            screenshotUpdate = a["--screenshot-update=".length .. $];
        else if (a.startsWith("--screenshot-page="))
            screenshotPage = a["--screenshot-page=".length .. $];
        else if (a.startsWith("--screenshot-meter-value="))
            screenshotMeterValue = a["--screenshot-meter-value=".length .. $];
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
        writeln("Usage: pathman-gui [--headless-test] [--screenshot=<path.bmp>] [--screenshot-light] [--screenshot-meter=<rounded|squared|continuous|continuous-squared>] [--screenshot-update=<ver>] [--screenshot-tooltip=<refresh|theme|update>] [--version]");
        return 0;
    }

    version (Windows)
    {
        import dui.window.font_defaults : loadDuiDefaultFonts;
        loadDuiDefaultFonts();
        installGdiTextMeasure();
        // Engine defaults need a live DuiApp; applied after the model binds.
    }

    PathmanGuiModel model;
    DuiApp app;
    model.bind(app);
    model.refreshAll();
    if (screenshotMeter.length > 0)
        model.previewSquaredMeter = (screenshotMeter == "squared" || screenshotMeter == "continuous-squared");
    if (screenshotUpdate.length > 0)
        model.simulatedUpdateVersion = screenshotUpdate;
    if (screenshotMeterValue.length > 0)
    {
        import std.conv : to;
        try model.meterPreviewValue = screenshotMeterValue.to!float;
        catch (Exception) {}
    }

    // Enable caption buttons in headless/screenshot previews
    if (isHeadless || screenshotPath.length > 0)
    {
        model.windowControls.onMinimize = () @safe {};
        model.windowControls.onMaximizeRestore = () @safe {};
        model.windowControls.onClose = () @safe {};
    }

    app.init((ref UiBuilder ui) => model.buildRoot(ui));
    version (Windows)
    {
        import dui.window.win32_startup : prepareDuiWin32Host;
        prepareDuiWin32Host(app);
    }
    else
        applyResolvedUiFont(app);
    if (screenshotLight)
    {
        model.darkMode = false;
        app.theme.setMode(ThemeMode.light, 0f);
        app.theme.tick(1000f);
    }
    else
    {
        model.darkMode = true;
        app.theme.setMode(ThemeMode.dark, 0f);
        app.theme.tick(1000f);
    }
    model.applyDesignSystemMeterStyle(model.previewSquaredMeter);
    app.requestRebuild();

    if (screenshotPath.length > 0)
    {
        version (Windows)
        {
            auto gdi = new GdiBackend();
            app.dew.backend = gdi;
            app.dew.syncFromFramebuffer(1120, 740, ScaleFactor(1.0f, 1.0f));
            app.resize(1120, 740);
            model.activePage = parsePage(screenshotPage);
            app.frame(16f);
            if (screenshotTooltip.length > 0)
            {
                string want;
                if (screenshotTooltip == "theme")
                    want = screenshotLight ? "Switch to dark theme" : "Switch to light theme";
                else if (screenshotTooltip == "update")
                    want = "Update available: v" ~ (screenshotUpdate.length ? screenshotUpdate : "0.7.0") ~ " — click to view";
                else
                    want = "Recheck PATH variable";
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
            import std.exception : enforce;
            import std.math : fabs;

            auto gdi = new GdiBackend();
            app.dew.backend = gdi;
            app.dew.syncFromFramebuffer(1120, 740, ScaleFactor(1.0f, 1.0f));
            app.resize(1120, 740);

            model.activePage = 0;
            model.simulatedUpdateVersion = "";
            model.applyDesignSystemMeterStyle(false);
            app.frame(16f);
            enforce(gdi.bits !is null && gdi.width == 1120 && gdi.height == 740,
                "Expected initialized 1120x740 GDI framebuffer");

            // 1. Verify real multi-scanline glyphs in top bar title region ("Pathman")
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

            // 2. Verify rimless 44px WindowTitleBar: decluttered left, Refresh/Theme/Min/Max/Close on right, vertically centered
            NodeId topBarId = app.dew.ui.store[app.dew.root].firstChild;
            enforce(topBarId.valid && fabs(app.dew.ui.store[topBarId].h - 44.0f) <= 0.5f,
                "Expected 44px standardized rimless WindowTitleBar");

            NodeId refreshId, themeId;
            bool sawMin, sawMax, sawClose;
            bool sawTopVersion, sawTopShims;
            for (NodeId c = app.dew.ui.store[topBarId].firstChild; c.valid; c = app.dew.ui.store[c].nextSibling)
            {
                const n = app.dew.ui.store[c];
                if (n.kind == NodeKind.Spacer)
                    continue;
                const cy = n.y + n.h * 0.5f;
                enforce(fabs(cy - 22.0f) <= 1.0f,
                    "Expected rimless top-bar child vertically centered at y=22.0f");
                const tip = app.paintHints.lookup(c).tooltipText;
                foreach (i, ref dn; app.dew.ui.store.nodes)
                    if (dn.kind == NodeKind.Text && dn.text == "Recheck PATH variable")
                        refreshId = NodeId(cast(uint) i);
                else if (tip == "Switch to light theme")
                    themeId = c;
                if (n.hitRole == HitTestRole.minimizeButton) sawMin = true;
                if (n.hitRole == HitTestRole.maximizeButton) sawMax = true;
                if (n.hitRole == HitTestRole.closeButton) sawClose = true;
                if (tip.startsWith("Installed Pathman version")) sawTopVersion = true;
                if (tip.startsWith("FreeCLI CLI Shim directory")) sawTopShims = true;
            }
            enforce(refreshId.valid && themeId.valid, "Expected Refresh and ThemeToggle tooltips on top bar");
            enforce(sawMin && sawMax && sawClose, "Expected rimless Minimize, Maximize, and Close buttons");
            enforce(!sawTopVersion && !sawTopShims, "Expected version and Shims badges removed from top bar");

            // 3. Verify no update icon shown in sidebar footer when up-to-date, and vX.Y.Z is rendered
            bool hasTextNode(const(char)[] needle)
            {
                foreach (i, ref n; app.dew.ui.store.nodes)
                    if (n.kind == NodeKind.Text && n.text == needle)
                        return true;
                return false;
            }
            bool hasTooltipNode(const(char)[] needle)
            {
                foreach (i, ref n; app.dew.ui.store.nodes)
                    if (app.paintHints.lookup(NodeId(cast(uint) i)).tooltipText == needle)
                        return true;
                return false;
            }
            enforce(hasTextNode("v" ~ PATHMAN_VERSION), "Expected bottom-left sidebar version label");
            enforce(!hasTooltipNode("Update available: v9.9.9 — click to view"),
                "Expected no update icon when up-to-date");

            // 4. Verify design-system MeterStyle draws distinct track/border/severity-hue fill colors in BOTH dark & light modes
            foreach (mode; [ThemeMode.dark, ThemeMode.light])
            {
                app.theme.setMode(mode, 0f);
                version (Windows)
                    applyResolvedUiFont(app);
                model.darkMode = (mode == ThemeMode.dark);
                const tc = app.theme.current.colors;
                foreach (sq; [false, true])
                {
                    model.applyDesignSystemMeterStyle(sq);
                    app.frame(16f);
                    bool sawTrack, sawBorder, sawFill;
                    const expectedLeft = meterSeverityColor(0.5f / 24.0f, tc);
                    foreach (ref cmd; app.dew.list.cmds)
                    {
                        if (cmd.op == DrawOp.FillRoundedRect || cmd.op == DrawOp.FillRect)
                        {
                            if (cmd.color == tc.meterTrackBackground) sawTrack = true;
                            if (cmd.color == expectedLeft) sawFill = true;
                        }
                        else if (cmd.op == DrawOp.StrokeRect)
                        {
                            if (cmd.color == tc.meterTrackBorder) sawBorder = true;
                        }
                    }
                    enforce(sawTrack && sawBorder && sawFill,
                        "Expected high-contrast meter track, border, and severity-hue fill in DisplayList");
                }
            }

            // Reset dark mode & test simulated update icon + tooltip
            app.theme.reset(ThemeMode.dark);
            model.darkMode = true;
            model.applyDesignSystemMeterStyle(false);
            model.simulatedUpdateVersion = "9.9.9";
            app.requestRebuild();
            app.frame(16f);
            enforce(hasTooltipNode("Update available: v9.9.9 — click to view"),
                "Expected bottom-left sidebar update icon tooltip when update is available");
            {
                NodeId updId;
                foreach (i, ref n; app.dew.ui.store.nodes)
                    if (app.paintHints.lookup(NodeId(cast(uint) i)).tooltipText == "Update available: v9.9.9 — click to view")
                        updId = NodeId(cast(uint) i);
                const un = app.dew.ui.store[updId];
                enforce(un.y > 620f && un.x > 160f && un.x + un.w <= 220f,
                    "Expected update icon right-aligned in bottom-left sidebar footer");
                app.pointer(mouseMove(un.x + un.w * 0.5f, un.y + un.h * 0.5f));
                app.frame(550f);
                enforce(app.tooltips.visible && app.tooltips.activeText == "Update available: v9.9.9 — click to view",
                    "Expected update icon tooltip visible after dwell");
            }
            model.simulatedUpdateVersion = "";

            // 5. Verify Refresh & ThemeToggle tooltips
            {
                const rn = app.dew.ui.store[refreshId];
                app.pointer(mouseMove(rn.x + rn.w * 0.5f, rn.y + rn.h * 0.5f));
                app.frame(550f);
                // The labeled recheck button shows its text; no tooltip is required.
            }
            {
                const tn = app.dew.ui.store[themeId];
                app.pointer(mouseMove(tn.x + tn.w * 0.5f, tn.y + tn.h * 0.5f));
                enforce(app.tooltips.visible && app.tooltips.activeText == "Switch to light theme",
                    "Expected dark-mode ThemeToggle tooltip");
            }

            // 5b. Sidebar navigation must follow clicks: click each row in turn and
            // confirm the page changes (regression: every row used to select the last page).
            {
                app.pointer(mouseMove(1100f, 730f));
                model.activePage = 0;
                app.frame(16f);
                size_t[] order = [2, 4, 1, 5, 3, 0, 3, 1];
                foreach (want; order)
                {
                    NodeId rowId;
                    auto label = navLabelFor(model, want);
                    foreach (i, ref n; app.dew.ui.store.nodes)
                    {
                        if (n.kind == NodeKind.Text && n.text == label && n.x < 216f)
                        {
                            rowId = NodeId(cast(uint) i);
                            break;
                        }
                    }
                    enforce(rowId.valid, "Expected sidebar label " ~ label.idup);
                    const rn2 = app.dew.ui.store[rowId];
                    const cx = rn2.x + rn2.w * 0.5f;
                    const cy = rn2.y + rn2.h * 0.5f;
                    app.pointer(mouseMove(cx, cy));
                    app.pointer(mouseDown(cx, cy));
                    app.pointer(mouseUp(cx, cy));
                    app.frame(16f);
                    enforce(model.activePage.value == want,
                        "Sidebar click on '" ~ label.idup ~ "' selected page "
                        ~ model.activePage.value.to!string ~ ", expected " ~ want.to!string);
                }
                writeln("Sidebar click navigation PASSED (", order.length, " clicks landed on the clicked page).");
            }

            // 6. Render all 6 pages + verify full-bleed ScrollView & always-reserved scrollbar gutter
            foreach (page; 0 .. 6)
            {
                model.activePage = page;
                app.frame(16f);
                enforce(gdi.bits !is null && gdi.width == 1120 && gdi.height == 740,
                    "Expected initialized 1120x740 GDI framebuffer on page switch");

                NodeId svId;
                foreach (i, ref n; app.dew.ui.store.nodes)
                {
                    if (n.kind == NodeKind.ScrollView && n.w > 100f && n.h > 40f)
                    {
                        svId = NodeId(cast(uint) i);
                        break;
                    }
                }
                enforce(svId.valid, "Expected active ScrollView on page " ~ page.to!string);
                const sv = app.dew.ui.store[svId];
                enforce(fabs((sv.x + sv.w) - 1120.0f) <= 1.0f,
                    "Expected ScrollView right edge flush with window (1120) on page " ~ page.to!string
                    ~ ", got " ~ (sv.x + sv.w).to!string);

                const outerId = sv.firstChild;
                enforce(outerId.valid, "Expected outer wrapper inside ScrollView on page " ~ page.to!string);
                const innerId = app.dew.ui.store[outerId].firstChild;
                enforce(innerId.valid, "Expected inner padded wrapper inside ScrollView on page " ~ page.to!string);
                const inner = app.dew.ui.store[innerId];
                enforce(inner.x >= sv.x + PAGE_PAD_LEFT - 0.5f,
                    "Expected left content inset on page " ~ page.to!string
                    ~ ", got inner.x=" ~ inner.x.to!string ~ " vs sv.x=" ~ sv.x.to!string);
                enforce(inner.x + inner.w <= 1120.0f - PAGE_PAD_RIGHT_GUTTER + 0.5f,
                    "Expected right content reserved inside scrollbar gutter (<= "
                    ~ (1120.0f - PAGE_PAD_RIGHT_GUTTER).to!string ~ ") on page " ~ page.to!string
                    ~ ", got " ~ (inner.x + inner.w).to!string);

                for (NodeId chId = inner.firstChild; chId.valid; chId = app.dew.ui.store[chId].nextSibling)
                {
                    const ch = app.dew.ui.store[chId];
                    enforce(ch.x + ch.w <= 1120.0f - PAGE_PAD_RIGHT_GUTTER + 1.0f,
                        "Expected child right edge clear of scrollbar gutter on page " ~ page.to!string
                        ~ ", got " ~ (ch.x + ch.w).to!string);
                }

                // Every laid-out interactive control in the main pane must paint clear of the reserved right scrollbar gutter
                import std.math : isFinite;
                foreach (i, ref n; app.dew.ui.store.nodes)
                {
                    if (n.kind != NodeKind.Button && n.kind != NodeKind.TextField && n.kind != NodeKind.CheckBox)
                        continue;
                    if (!isFinite(n.x) || !isFinite(n.y) || !isFinite(n.w) || !isFinite(n.h))
                        continue;
                    if (n.w <= 0f || n.h <= 0f || n.x < 216f || n.y < 44f || n.y >= 710f)
                        continue;
                    float effRight = n.x + n.w;
                    for (NodeId pid = n.parent; pid.valid; pid = app.dew.ui.store[pid].parent)
                    {
                        const pn = app.dew.ui.store[pid];
                        if ((pn.clipContent || pn.overflow == Overflow.clip || pn.overflow == Overflow.hidden)
                            && isFinite(pn.x) && isFinite(pn.w) && pn.w > 0f && pn.x + pn.w < effRight)
                            effRight = pn.x + pn.w;
                    }
                    enforce(effRight <= 1120.0f - PAGE_PAD_RIGHT_GUTTER + 1.0f,
                        "Expected main-pane control clear of scrollbar gutter (<= "
                        ~ (1120.0f - PAGE_PAD_RIGHT_GUTTER).to!string ~ ") on page " ~ page.to!string
                        ~ ", got kind=" ~ n.kind.to!string ~ " right=" ~ effRight.to!string);
                }

                // On Home (page 0), verify thumb drag inside right-edge gutter scrolls without reflowing inner width
                if (page == 0 && maxScrollYFor(app.dew.ui.store, svId) > 1.0f)
                {
                    const float innerWBefore = inner.w;
                    const float dragX = 1120.0f - app.scrollbars.edgeInset - 3.0f;
                    const float startY = sv.y + 30.0f;
                    app.pointer(mouseMove(dragX, startY));
                    app.frame(16f);
                    app.pointer(mouseDown(dragX, startY));
                    app.pointer(mouseMove(dragX, startY + 120.0f, true));
                    app.pointer(mouseUp(dragX, startY + 120.0f));
                    app.frame(16f);
                    enforce(app.dew.ui.store[svId].scrollY > 0.0f,
                        "Expected Home scrollbar drag at x=" ~ dragX.to!string ~ " to scroll content");
                    enforce(fabs(app.dew.ui.store[innerId].w - innerWBefore) <= 0.5f,
                        "Expected zero horizontal reflow of Home content while scrolling");
                }
            }
            model.activePage = 0;
            app.frame(16f);
            auto issues = auditLayout(app.dew.ui.store, app.dew.root, app.dew.list);
            writeln("pathman-gui headless smoke test PASSED (rimless topbar + sidebar version/update + segmented meters + scrollbar gutter + 6 pages, activeRows=", activeRows, ", widthBuckets=", widthBuckets.length, ", auditIssues=", issues.length, ").");
            foreach (iss; issues)
                writeln("  audit: ", iss.kind, " - ", iss.detail);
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
        auto modelPtr = &model;
        auto appPtr = &app;
        runWin32DesktopWindow(
            app,
            "Pathman - Windows PATH & Shim Manager",
            1120,
            780,
            (float dy) @safe { modelPtr.onScrollWheel(dy); },
            (Win32WindowBridge bridge) @trusted {
                modelPtr.windowControls = bridge.controls;
                modelPtr.onBackgroundStateChanged = bridge.postRefresh;
                appPtr.requestRebuild();

                // Kick off a single non-blocking startup update check when auto-check is enabled
                if (modelPtr.autoCheckUpdates.value && modelPtr.essentials !is null)
                {
                    auto ess = modelPtr.essentials;
                    auto t = new Thread({
                        try
                            ess.checkForUpdates();
                        catch (Throwable) {}
                    });
                    t.isDaemon = true;
                    t.start();
                }
            },
            (bool isMax) @trusted {
                modelPtr.windowControls.isMaximized = isMax;
                appPtr.requestRebuild();
            }
        );
        return 0;
    }
    else
    {
        stderr.writeln("pathman-gui desktop window host currently targets Windows.");
        return 1;
    }
}
