import pathman.cli;
import pathman.health;
import pathman.shims : renderShellHook;
import std.algorithm : canFind;
import std.conv : to;
import std.stdio : stderr, writeln;
import std.string : toLower;

int main(string[] args)
{
    if (args.length < 2) {
        showHelp();
        return 0;
    }

    if (args.canFind!(a => a == "?" || a == "help" || a == "--help" || a == "-h")) {
        string sub = (args.length > 1 && args[1] != "?" && args[1] != "help" && args[1] != "--help" && args[1] != "-h")
            ? args[1] : "";
        showHelp(sub);
        return 0;
    }

    string command = args[1];

    try {
        switch (command.toLower) {
            case "view":
                viewPath();
                return 0;
            case "status":
                showPathStatus(args.canFind("--json") || args.canFind("-json"));
                return 0;
            case "add":
                if (args.length < 3) {
                    writeln("Usage: pathman add <path> [--system]");
                    return 2;
                }
                bool sys = args.canFind("--system");
                addPath(args[2], sys);
                return 0;
            case "remove":
                if (args.length < 3) {
                    writeln("Usage: pathman remove <path_or_idx>");
                    return 2;
                }
                removePath(args[2]);
                return 0;
            case "move":
                if (args.length < 4) {
                    writeln("Usage: pathman move <target_or_idx> <new_priority>");
                    return 2;
                }
                try {
                    movePath(args[2], args[3].to!size_t);
                    return 0;
                } catch (Exception) {
                    writeln("Error: priority must be a number.");
                    return 2;
                }
            case "extend":
                return cmdExtend(args[2 .. $]);
            case "shim":
                return cmdShim(args[2 .. $]);
            case "shell-hook":
                if (args.length < 3) {
                    writeln("Usage: pathman shell-hook <pwsh|bash|nushell>");
                    return 2;
                }
                writeln(renderShellHook(args[2]));
                return 0;
            case "which":
            case "where":
            case "--":
                return runLookup(args[2 .. $]);
            case "help":
            case "?":
                showHelp();
                return 0;
            default:
                return runLookup(args[1 .. $]);
        }
    } catch (Exception e) {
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

    foreach (a; args) {
        if (a == "--all" || a == "-a") showAll = true;
        else if (a == "--resolve" || a == "-r") resolveOnly = true;
        else if (a == "--json" || a == "-json") asJson = true;
        else if (target.length == 0) target = a;
    }
    if (target.length == 0) {
        writeln("Usage: pathman which <cmd> [--all] [--resolve] [--json]");
        return 2;
    }
    // For human table view (non-resolve), default to showing all matches unless user asked for resolve-only single hit
    bool effectiveAll = resolveOnly ? showAll : true;
    return checkCommand(target, effectiveAll, resolveOnly, asJson);
}
