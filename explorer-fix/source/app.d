module app;

import std.algorithm : startsWith;
import std.format : format;
import std.stdio : writeln, writefln, stderr;
import std.string : strip, toLower;

import prohelp.intercept : intercept, interceptHelp;
import prohelp.config : InterceptConfig;

import pathfix;
import pathfix.compat : compatToJson = toJson;
import pathfix.health : statusToJson = toJson;
import pathfix.verify : verifyToJson = toJson;
import std.conv : to;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;
import tgc.gcobj;

private immutable string embeddedHelpKdl = import("help.kdl");

int main(string[] args)
    {
    CliLaunchSpec spec;
    spec.toolName = "Explorer PATH fix";
    bool watching = args.length >= 2 && (args[1] == "watch" || args[1] == "watch-shells");
    if (watching)
    {
        import dui.window.cli_launch_window : runServiceWithLaunchWindow;
        return runServiceWithLaunchWindow(spec, () => runExplorerFixCli(args));
    }
    return runCliWithLaunchWindow(spec, () => runExplorerFixCli(args));
    }

int runExplorerFixCli(string[] args)
    {
    auto helpCfg = InterceptConfig.fromContent(embeddedHelpKdl, "help.kdl");
    auto helpResult = interceptHelp(args, helpCfg);
    if (helpResult.consumed)
        return helpResult.exitCode;

    string cmd = args[1].strip().toLower();
    string[] rest = args.length > 2 ? args[2 .. $] : [];

    try
    {
        switch (cmd)
        {
        case "status":
            return cmdStatus(rest);
        case "compat":
            return cmdCompat(rest);
        case "verify":
            return cmdVerify(rest);
        case "--verify-worker":
            return cmdVerifyWorker(rest);
        case "apply":
            return cmdApply(rest);
        case "watch":
            return cmdWatch(rest);
        case "install":
            return cmdInstall(rest);
        case "uninstall":
            writeln(uninstallLogonTask());
            try writeln(removeFromShells("", 0));
            catch (Exception) {}
            return 0;
        case "shells":
            return cmdShells(rest);
        case "apply-shell":
            return cmdShellOp("apply", rest);
        case "refresh-shell":
            return cmdShellOp("refresh", rest);
        case "remove-shell":
            return cmdShellOp("remove", rest);
        case "watch-shells":
            return cmdShellOp("watch", rest);
        case "remove-hook":
            writeln(removeHookFromRunningExplorer());
            return 0;
        default:
            stderr.writefln("Unknown command '%s'. Run `explorer-path-fix ?` for usage.", cmd);
            return 2;
        }
    }
    catch (Exception e)
    {
        stderr.writefln("explorer-path-fix error: %s", e.msg);
        return 1;
    }
}

private int cmdStatus(string[] args)
{
    bool asJson = false;
    string dllPath;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--json" || args[i] == "-json") asJson = true;
        else if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
    }

    auto st = collectLiveStatus(dllPath);
    if (asJson)
    {
        writeln(statusToJson(st).toPrettyString());
        return 0;
    }

    writefln("Explorer PATH Fix Status (%s)", st.platform);
    writefln("  Setup State   : %s", cast(string) st.setupState);
    writefln("  Explorer PID  : %u | Hook Active: %s | Logon Task: %s",
        st.explorerPid, st.hookActive ? "YES" : "NO", st.logonTaskInstalled ? "installed" : "not installed");
    writefln("  Hook DLL      : %s", st.hookDllPresent ? st.hookDllPath : "MISSING");
    writefln("  Compatibility : [%s] %s", cast(string) st.compatibility.verdict, st.compatibility.summary);
    writefln("  Registry PATH : Machine %d + User %d = %d chars (Process: %d chars)",
        st.machineLength, st.userLength, st.combinedRegistryLength, st.processLength);
    writefln("  Health Counts : %d dropped User entries | %d duplicates | %d missing dirs",
        st.droppedUserEntries, st.duplicateCount, st.missingDirCount);

    if (st.warnings.length > 0)
    {
        writeln("\nWarnings & Edge Cases:");
        foreach (w; st.warnings)
        {
            writefln("  [%s] %s (%s)", w.severity, w.title, w.code);
            writefln("      %s", w.detail);
            writefln("      Action: %s", w.action);
        }
    }
    else
    {
        writeln("\nNo PATH truncation edge cases detected.");
    }
    return 0;
}

private int cmdCompat(string[] args)
{
    bool asJson = false;
    string dllPath;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--json" || args[i] == "-json") asJson = true;
        else if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
    }

    auto rep = runCompatibilityCheck(dllPath);
    if (asJson)
    {
        writeln(compatToJson(rep).toPrettyString());
        return rep.verdict == CompatVerdict.incompatible ? 3 : 0;
    }

    writefln("Explorer PATH Fix Compatibility Check: [%s]", cast(string) rep.verdict);
    writefln("  Summary: %s", rep.summary);
    foreach (c; rep.checks)
    {
        writefln("  [%s] %-22s  %s", c.passed ? "PASS" : (c.blocking ? "FAIL" : "WARN"), c.id, c.detail);
    }
    return rep.verdict == CompatVerdict.incompatible ? 3 : 0;
}

private int cmdVerify(string[] args)
{
    bool asJson = false;
    string dllPath;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--json" || args[i] == "-json") asJson = true;
        else if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
    }

    auto rep = runBehavioralVerify(dllPath);
    if (asJson)
    {
        writeln(verifyToJson(rep).toPrettyString());
        return rep.verdict == VerifyVerdict.verified ? 0 : (rep.verdict == VerifyVerdict.incompatible ? 3 : 1);
    }

    writefln("Explorer PATH Fix Behavioral Self-Test: [%s] (tier=%s, os=%s)",
        cast(string) rep.verdict, rep.evidenceTier, rep.osBuildSignature);
    writefln("  Summary: %s", rep.summary);
    foreach (c; rep.checks)
    {
        writefln("  [%s] %-28s  %s", c.passed ? "PASS" : (c.blocking ? "FAIL" : "WARN"), c.id, c.detail);
    }
    return rep.verdict == VerifyVerdict.verified ? 0 : (rep.verdict == VerifyVerdict.incompatible ? 3 : 1);
}

private int cmdVerifyWorker(string[] args)
{
    string dllPath;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
    }
    return runVerifyWorker(dllPath);
}

private int cmdApply(string[] args)
{
    string dllPath;
    bool force = false;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
        else if (args[i] == "--force" || args[i] == "-force") force = true;
    }
    auto compat = runCompatibilityCheck(dllPath);
    if (compat.verdict == CompatVerdict.incompatible && !force)
    {
        stderr.writefln("Compatibility check FAILED: %s", compat.summary);
        stderr.writeln("Refusing to hook explorer.exe (exit 3). Run `explorer-path-fix compat` for details or pass --force.");
        return 3;
    }
    writeln(applyToRunningExplorer(dllPath));
    return 0;
}

private int cmdWatch(string[] args)
{
    string dllPath;
    bool withShells = false;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
        else if (args[i] == "--shells") withShells = true;
    }
    if (withShells)
    {
        // Also keep rustyfiles and Arke covered: a daemon thread runs the shell watcher while the
        // main thread runs the Explorer (TaskbarCreated) message loop.
        import core.thread : Thread;
        import core.time : seconds;
        auto shellWatcher = new Thread({
            for (;;)
            {
                try watchShells("", dllPath);
                catch (Exception) {}
                Thread.sleep(5.seconds);
            }
        });
        shellWatcher.isDaemon = true;
        shellWatcher.start();
    }
    return runTaskbarWatcher(dllPath);
}

private int cmdInstall(string[] args)
{
    bool machine = false;
    bool applyNow = false;
    bool force = false;
    string dllPath;
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--machine") machine = true;
        else if (args[i] == "--apply") applyNow = true;
        else if (args[i] == "--force" || args[i] == "-force") force = true;
        else if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
    }
    auto compat = runCompatibilityCheck(dllPath);
    if (compat.verdict == CompatVerdict.incompatible && !force)
    {
        stderr.writefln("Compatibility check FAILED: %s", compat.summary);
        stderr.writeln("Refusing to install logon hook (exit 3). Run `explorer-path-fix compat` for details or pass --force.");
        return 3;
    }
    writeln(installLogonTask(machine, applyNow, dllPath));
    return 0;
}

private void parseShellArgs(string[] args, out string target, out uint pid, out string dll, out bool asJson)
{
    for (size_t i = 0; i < args.length; i++)
    {
        if ((args[i] == "--target" || args[i] == "-target") && i + 1 < args.length) target = args[++i].strip().toLower();
        else if (args[i] == "--pid" && i + 1 < args.length) pid = args[++i].to!uint;
        else if (args[i] == "--dll" && i + 1 < args.length) dll = args[++i];
        else if (args[i] == "--json" || args[i] == "-json") asJson = true;
    }
    if (target.length && target != "rustyfiles" && target != "arke")
        throw new Exception("Unknown --target '" ~ target ~ "'. Use rustyfiles or arke.");
}

/// Read-only report of running rustyfiles / Arke processes: hook loaded, PATH length vs Registry.
private int cmdShells(string[] args)
{
    string target, dll; uint pid; bool asJson;
    parseShellArgs(args, target, pid, dll, asJson);
    auto list = collectShellStatuses(target);
    if (asJson)
    {
        writeln(shellStatusesToJson(list).toPrettyString());
        return 0;
    }
    if (list.length == 0)
    {
        writeln("No rustyfiles or Arke process is running.");
        return 0;
    }
    writeln("Alternative shell processes (PATH fix integration):");
    foreach (s; list)
    {
        writefln("  %-10s PID %-8u parent %-8u hook loaded: %-3s PATH %s chars (Registry %s) matches Registry: %s",
            s.target, s.pid, s.parentPid, s.hookLoaded ? "yes" : "no",
            s.pathLength < 0 ? "?" : s.pathLength.to!string,
            s.registryPathLength.to!string, s.pathMatchesRegistry ? "yes" : "no");
        if (s.commandLine.length)
            writefln("             %s", s.commandLine);
    }
    return 0;
}

private int cmdShellOp(string op, string[] args)
{
    string target, dll; uint pid; bool asJson;
    parseShellArgs(args, target, pid, dll, asJson);
    final switch (op)
    {
    case "apply": writeln(applyToShells(target, pid, dll)); return 0;
    case "refresh": writeln(refreshShells(target, pid)); return 0;
    case "remove": writeln(removeFromShells(target, pid)); return 0;
    case "watch": return watchShells(target, dll);
    }
}
