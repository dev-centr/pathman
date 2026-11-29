module pathman.utils;

import std.file;
import std.path;
import std.process;
import std.array;
import std.algorithm;
import std.string;
import std.stdio;
import sdlang;
import pathman.registry;
import core.sys.windows.windows;
import std.utf : toUTF16z, toUTF8;

struct CommandMatch {
    string filePath;
    size_t priority;
    bool isSystem;
}

struct Profile {
    string name;
    string queryCommand;
    string description;
    string runAdvice;
}

string expandEnvironmentStrings(string input) {
    auto wInput = input.toUTF16z;
    uint size = ExpandEnvironmentStringsW(wInput, null, 0);
    if (size == 0) return input;
    
    wchar[] buffer = new wchar[size];
    if (ExpandEnvironmentStringsW(wInput, buffer.ptr, size) == 0) return input;
    
    // Size includes null terminator
    return buffer[0..$-1].toUTF8;
}

Profile[] loadProfiles() {
    if (!exists("profiles.sdl")) return [];
    
    try {
        string content = readText("profiles.sdl");
        Tag root = parseSource(content);
        Profile[] profiles;
        
        foreach (profilesTag; root.tags) {
            if (profilesTag.name == "profiles") {
                foreach (pTag; profilesTag.tags) {
                    if (pTag.name == "profile") {
                        Profile p;
                        if (pTag.values.length > 0) p.name = pTag.values[0].get!string;
                        
                        p.queryCommand = pTag.getTagValue!string("query_command", "");
                        p.description = pTag.getTagValue!string("description", "");
                        p.runAdvice = pTag.getTagValue!string("run_advice", "");
                        
                        profiles ~= p;
                    }
                }
            }
        }
        return profiles;
    } catch (Exception e) {
        writeln("Note: Using default behavior (profiles.sdl not found or invalid: ", e.msg, ")");
        return [];
    }
}

CommandMatch[] findCommand(string cmd) {
    auto entries = getGlobalPath();
    CommandMatch[] matches;
    
    string[] extensions = ["", ".exe", ".cmd", ".bat", ".com", ".ps1"];
    
    foreach (i, entry; entries) {
        string expandedDir = expandEnvironmentStrings(entry.path);
        if (!exists(expandedDir) || !isDir(expandedDir)) continue;
        
        foreach (ext; extensions) {
            string fullPath = buildPath(expandedDir, cmd ~ ext);
            if (exists(fullPath) && isFile(fullPath)) {
                matches ~= CommandMatch(fullPath, i + 1, entry.isSystem);
                break; 
            }
        }
    }
    
    return matches;
}
