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

private immutable string embeddedHelpSdl = import("help.sdl");

int main(string[] args)
{
    auto helpCfg = InterceptConfig.fromContent(embeddedHelpSdl, "help.sdl");
    if (args.length < 2)
    {
        intercept([args[0], "-help"], helpCfg);
        return 0;
    }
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
            return 0;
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
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i] == "--dll" && i + 1 < args.length) dllPath = args[++i];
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
