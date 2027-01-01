import pathman.cli;
import pathman.health;
import pathman.shims : renderShellHook;
import pathman.term : initTerm, setStdoutSurfaceEnabled, stderr, writeln;
import pathman.utils : PATHMAN_VERSION;
import pathman.where_patch : showWhereNoticeDialog;
import std.algorithm : canFind, endsWith;
import std.conv : to;
import std.path : baseName;

import std.string : toLower;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;
import tgc.gcobj;

int main(string[] args)
{
    // The where.exe helper already opens its own dialog.
    if (args.length >= 2 && args[1] == "--show-where-notice")
        return runPathmanCli(args);
    CliLaunchSpec spec;
    spec.toolName = "Pathman";
    spec.designatedGuiTitle = "Pathman - Windows PATH & Shim Manager";
    return runCliWithLaunchWindow(spec, () => runPathmanCli(args));
}

int runPathmanCli(string[] args)
{
    initTerm();

    // Detect whether user invoked `pathman` vs `path`
    string exeBase = (args.length > 0) ? baseName(args[0]).toLower() : "pathman";
    if (exeBase.endsWith(".exe")) exeBase = exeBase[0 .. $ - 4];
    bool invokedAsPathman = (exeBase == "pathman");

    // Internal detached dialog helper triggered by where.exe wrapper / PS hook
    if (args.length >= 2 && args[1] == "--show-where-notice")
    {
        return showWhereNoticeDialog(args.canFind("--force"));
    }

    if (args.length < 2)
    {
        setStdoutSurfaceEnabled(true);
        if (invokedAsPathman)
            showWelcomeScreen();
        else
            showHelp("", invokedAsPathman);
        return 0;
    }

    if (args[1] == "help")
    {
        setStdoutSurfaceEnabled(true);
        string sub = (args.length > 2) ? args[2] : "";
        showHelp(sub, invokedAsPathman);
        return 0;
    }

    if (args.canFind!(a => a == "--help" || a == "-h"))
    {
        setStdoutSurfaceEnabled(true);
        string sub = (args[1] != "--help" && args[1] != "-h") ? args[1] : "";
        showHelp(sub, invokedAsPathman);
        return 0;
    }

    string command = args[1];
    bool machineOutput = args.canFind("--json") || args.canFind("-json") || args.canFind("--resolve") || args.canFind("-r");
    string cmdLow = command.toLower();
    setStdoutSurfaceEnabled(!machineOutput && cmdLow != "shell-hook" && cmdLow != "--version" && cmdLow != "-v" && cmdLow != "version");

    try
    {
        switch (command.toLower)
        {
            case "--version":
            case "-v":
            case "version":
                writeln("pathman ", PATHMAN_VERSION);
                return 0;
            case "welcome":
                showWelcomeScreen();
                return 0;
            case "view":
                viewPath();
                maybeShowPathAliasTip(invokedAsPathman, "view", machineOutput);
                return 0;
            case "status":
                showPathStatus(args.canFind("--json") || args.canFind("-json"));
                maybeShowPathAliasTip(invokedAsPathman, "status", machineOutput);
                return 0;
            case "add":
                if (args.length < 3)
                {
                    writeln("Usage: path add <path> [--system]");
                    return 2;
                }
                addPath(args[2], args.canFind("--system"));
                maybeShowPathAliasTip(invokedAsPathman, "add", machineOutput);
                return 0;
            case "remove":
                if (args.length < 3)
                {
                    writeln("Usage: path remove <path_or_idx>");
                    return 2;
                }
                removePath(args[2]);
                maybeShowPathAliasTip(invokedAsPathman, "remove", machineOutput);
                return 0;
            case "move":
                if (args.length < 4)
                {
                    writeln("Usage: path move <target_or_idx> <new_priority>");
                    return 2;
                }
                try
                {
                    movePath(args[2], args[3].to!size_t);
                    maybeShowPathAliasTip(invokedAsPathman, "move", machineOutput);
                    return 0;
                }
                catch (Exception)
                {
                    writeln("Error: priority must be a number.");
                    return 2;
                }
            case "extend":
            {
                int rc = cmdExtend(args[2 .. $]);
                maybeShowPathAliasTip(invokedAsPathman, "extend", machineOutput);
                return rc;
            }
            case "shim":
            {
                int rc = cmdShim(args[2 .. $]);
                maybeShowPathAliasTip(invokedAsPathman, "shim", machineOutput);
                return rc;
            }
            case "where-patch":
                // The 0.3.x name keeps working with a notice until a later release.
                stderr.writeln("warning: 'where-patch' is now 'where-patcher'; the old name will be removed in a later release");
                goto case "where-patcher";
            case "where-patcher":
            {
                int rc = cmdWherePatch(args[2 .. $]);
                maybeShowPathAliasTip(invokedAsPathman, "where-patcher", machineOutput);
                return rc;
            }
            case "shell-hook":
                if (args.length < 3)
                {
                    writeln("Usage: path shell-hook <pwsh|bash|nushell>");
                    return 2;
                }
                writeln(renderShellHook(args[2]));
                return 0;
            case "which":
            case "where":
            case "--":
            {
                int rc = runLookup(args[2 .. $]);
                maybeShowPathAliasTip(invokedAsPathman, "which", machineOutput);
                return rc;
            }
            case "help":
            case "?":
                showHelp("", invokedAsPathman);
                return 0;
            default:
            {
                int rc = runLookup(args[1 .. $]);
                maybeShowPathAliasTip(invokedAsPathman, command, machineOutput);
                return rc;
            }
        }
    }
    catch (Exception e)
    {
        stderr.writeln("Error: ", e.msg);
        return 1;
    }
}

private int runLookup(string[] args)
{
    bool showAll = false;
    bool resolveOnly = false;
    bool asJson = false;
    string target = "";

    foreach (a; args)
    {
        if (a == "--all" || a == "-a") showAll = true;
        else if (a == "--resolve" || a == "-r") resolveOnly = true;
        else if (a == "--json" || a == "-json") asJson = true;
        else if (target.length == 0) target = a;
    }
    if (target.length == 0)
    {
        writeln("Usage: path which <cmd> [--all] [--resolve] [--json]");
        return 2;
    }
    bool effectiveAll = resolveOnly ? showAll : true;
    return checkCommand(target, effectiveAll, resolveOnly, asJson);
}
