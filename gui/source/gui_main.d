/// Entry point for the standalone `pathman-gui` desktop edition (D + `dui` + `dew`).
module pathman_gui.gui_main;

import dui;
import pathman_gui.app_ui;
import pathman_gui.win32_host;
import std.algorithm : canFind;
import std.stdio : stderr, writeln;

int main(string[] args)
{
    PathmanGuiModel model;
    DuiApp app;
    model.bind(app);
    model.refreshAll();

    app.init((ref UiBuilder ui) => model.buildRoot(ui));
    app.theme.reset(ThemeMode.dark);

    if (args.canFind("--headless-test"))
    {
        // Automated headless render & page-switch smoke test for CI
        auto sw = new SoftwareBackend(1120, 740);
        app.dew.backend = sw;
        app.resize(1120, 740);
        foreach (page; 0 .. 5)
        {
            model.activePage = page;
            app.frame(16f);
            assert(sw.pixels.length == 1120 * 740 * 4);
        }
        model.toggleTheme();
        app.frame(16f);
        writeln("pathman-gui headless smoke test PASSED (5 pages + light/dark theme rendered).");
        return 0;
    }

    version (Windows)
    {
        runWin32DesktopWindow(app, "Pathman — Windows PATH & Shim Manager", 1120, 740,
            (float dy) @safe { model.onScrollWheel(dy); });
        return 0;
    }
    else
    {
        stderr.writeln("pathman-gui desktop window host currently targets Windows.");
        return 1;
    }
}
