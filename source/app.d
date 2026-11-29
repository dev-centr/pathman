import std.stdio;
import std.string;
import std.algorithm;
import std.conv : to;
import pathman.cli;
import pathman.health;

void main(string[] args)
{
    if (args.length < 2) {
        showHelp();
        return;
    }

    // Check for help anywhere in args
    if (args.canFind!(a => a == "?" || a == "help" || a == "--help")) {
        string sub = (args.length > 1 && args[1] != "?" && args[1] != "help") ? args[1] : "";
        showHelp(sub);
        return;
    }

    string command = args[1];

    switch (command.toLower) {
        case "view":
            viewPath();
            break;
        case "status":
            showPathStatus(args.canFind("--json") || args.canFind("-json"));
            break;
        case "add":
            if (args.length < 3) {
                 writeln("Usage: path add <path> [--system]");
                 return;
            }
            bool sys = args.canFind("--system");
            addPath(args[2], sys);
            break;
        case "remove":
            if (args.length < 3) {
                 writeln("Usage: path remove <path_or_idx>");
                 return;
            }
            removePath(args[2]);
            break;
        case "move":
            if (args.length < 4) {
                 writeln("Usage: path move <target_or_idx> <new_priority>");
                 return;
            }
            try {
                movePath(args[2], args[3].to!size_t);
            } catch (Exception) {
                writeln("Error: priority must be a number.");
            }
            break;
        case "--":
            if (args.length < 3) {
                writeln("Usage: path -- <cmd>");
                return;
            }
            checkCommand(args[2]);
            break;
        case "help":
        case "?":
            showHelp();
            break;
        default:
            // Check for command query as alias
            checkCommand(command);
            break;
    }
}
