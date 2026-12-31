/// Pathman GUI application model and views built with D + `dui` + `dew`.
module pathman_gui.app_ui;

import app_essentials;
import app_essentials.versioning : isNewerVersion;
import dui;
import dui.display.meter : MeterBar;
import dui.updates_diagnostics;
import pathman.registry;
import pathman_gui.icons;
import pathman_gui.helper_bridge;
import pathman.shims;
import pathman.utils;
import pathman.where_patch;
import std.algorithm : canFind, filter, remove, sort;
import std.array : array, insertInPlace, join;
import std.file : dirEntries, exists, isDir, SpanMode;
import std.format : format;
import std.process : environment;
import std.string : strip, toLower;

/// Legacy Environment Variables dialog / shell32 enumeration ceiling for one PATH value.
enum size_t PATH_SCOPE_LIMIT = 2047;
/// Explorer `shell32!BuildEnvironmentPath` cliff for the joined Machine+User PATH.
enum size_t PATH_JOINED_LIMIT = 4094;
/// Standard horizontal left inset for main-pane content.
enum float PAGE_PAD_LEFT = 16.0f;
/// Always-reserved trailing scrollbar gutter on the right edge of the main pane:
/// 6px rimless resize-border clearance + 10px expanded scrollbar lane + 8px gap.
/// Reserved permanently so scrollbars never overlap content and never reflow layout.
enum float PAGE_PAD_RIGHT_GUTTER = 24.0f;
/// Standard vertical breathing margin at the top/bottom of page content.
enum float PAGE_PAD_Y = 12.0f;

float pathLimitFill(size_t length, size_t limit) pure @safe nothrow
{
    if (limit == 0)
        return 0f;
    return cast(float) length / cast(float) limit;
}

int pathLimitPercent(size_t length, size_t limit) pure @safe nothrow
{
    return cast(int)(pathLimitFill(length, limit) * 100f + 0.5f);
}

string pathLimitReading(size_t length, size_t limit, string limitText) @safe
{
    const pct = pathLimitPercent(length, limit);
    if (length > limit)
        return format("%d / %s chars (over, %d%%)", length, limitText, pct);
    return format("%d / %s chars (%d%%)", length, limitText, pct);
}

struct AutoShimItem
{
    string command;
    string realTarget;
    string owner;
    string sourcePath;
}

/// Pathman brand mark: 3-lane sliced priority chevron-rail (24x24 viewBox).
static immutable IconGlyph iconPathmanMark = IconGlyph("pathman-mark", 24f, [
    // Priority lane 1 (top / winning route; adapts cleanly with fg on light & dark themes)
    IconLayer(IconColorSlot.fg, true, 0f, false, ColorRgba.init, [
        IconPrim.moveTo(2.00f, 2.00f),
        IconPrim.lineTo(12.00f, 2.00f),
        IconPrim.lineTo(17.24f, 7.24f),
        IconPrim.lineTo(7.24f, 7.24f),
        IconPrim.close(),
    ]),
    // Priority lane 2 (center express route; primary sky cyan)
    IconLayer(IconColorSlot.custom, true, 0f, false, ColorRgba(56, 189, 248, 255), [
        IconPrim.moveTo(9.38f, 9.38f),
        IconPrim.lineTo(19.38f, 9.38f),
        IconPrim.lineTo(22.00f, 12.00f),
        IconPrim.lineTo(19.38f, 14.62f),
        IconPrim.lineTo(9.38f, 14.62f),
        IconPrim.lineTo(12.00f, 12.00f),
        IconPrim.close(),
    ]),
    // Priority lane 3 (base fallback route; deep sky blue)
    IconLayer(IconColorSlot.custom, true, 0f, false, ColorRgba(2, 132, 199, 255), [
        IconPrim.moveTo(7.24f, 16.76f),
        IconPrim.lineTo(17.24f, 16.76f),
        IconPrim.lineTo(12.00f, 22.00f),
        IconPrim.lineTo(2.00f, 22.00f),
        IconPrim.close(),
    ]),
]);

/// Complete reactive state model for the Pathman desktop GUI.
struct PathmanGuiModel
{
    State!size_t activePage = State!size_t(0); // 0=Home, 1=PATH, 2=Shims, 3=Conflicts, 4=Lookup, 5=Updates
    State!bool darkMode = State!bool(true);
    State!string statusMsg = State!string("Ready");
    State!int refreshTick = State!int(0);
    State!float homeScrollY = State!float(0);

    // Rimless chrome & meter presentation
    WindowControlActions windowControls;
    bool previewSquaredMeter;
    /// Headless/screenshot override of the meter fill (0..1); < 0 uses the live PATH length.
    float meterPreviewValue = -1f;
    string simulatedUpdateVersion;
    void delegate() @trusted nothrow onBackgroundStateChanged;

    // PATH Entries page
    State!size_t pathFilterTab = State!size_t(0); // 0=All, 1=System, 2=User, 3=Overflowed, 4=Missing
    State!string pathSearch = State!string("");
    State!size_t selectedPathRow = State!size_t(0);
    State!float pathScrollY = State!float(0);
    State!string addDirText = State!string("");
    State!bool addAsSystem = State!bool(false);

    // Overflow Shims page
    State!size_t extendModeIdx = State!size_t(0); // 0=Overflow Only, 1=All Non-System
    State!string extDirInput = State!string("");
    State!size_t selectedExtIdx = State!size_t(0);
    State!string shimSearch = State!string("");
    State!float shimScrollY = State!float(0);

    // Conflicts page
    State!size_t selectedConflictIdx = State!size_t(0);
    State!float conflictScrollY = State!float(0);

    // Command Lookup page
    State!string lookupQuery = State!string("");
    State!float lookupScrollY = State!float(0);

    // Settings / Updates & Diagnostics page
    State!bool autoCheckUpdates = State!bool(true);
    State!bool verboseLogs = State!bool(false);
    State!string diagFeedback = State!string("");
    State!float diagScrollY = State!float(0);
    AppEssentials essentials;

    // Explorer PATH Fix helper (standalone install on behalf of DevCentr)
    ExplorerFixStatus helperStatus;

    // Cached snapshots (reloaded via refreshAll)
    PathEntry[] rawEntries;
    ClassifiedPathDir[] classified;
    size_t machineLen;
    size_t userLen;
    size_t combinedLen;
    size_t processLen;
    size_t droppedCount;
    size_t duplicateDirCount;
    size_t missingDirCount;
    size_t overflowedDirCount;
    ptrdiff_t shimBaseIdx = -1;
    ptrdiff_t shimAutoIdx = -1;
    string baseShimDir;
    string autoShimDir;
    string[] extendedDirs;
    AutoShimItem[] autoShims;
    DuplicateEntry[] conflicts;
    WherePatchStatus whereStatus;
    CommandMatch[] lookupResults;
    string lastLookedUp;

    DuiApp* appRef;

    void bind(ref DuiApp app) @trusted
    {
        appRef = &app;
        app.bind(activePage);
        app.bind(darkMode);
        app.bind(statusMsg);
        app.bind(refreshTick);
        app.bind(homeScrollY);
        app.bind(pathFilterTab);
        app.bind(pathSearch);
        app.bind(selectedPathRow);
        app.bind(pathScrollY);
        app.bind(addDirText);
        app.bind(addAsSystem);
        app.bind(extendModeIdx);
        app.bind(extDirInput);
        app.bind(selectedExtIdx);
        app.bind(shimSearch);
        app.bind(shimScrollY);
        app.bind(selectedConflictIdx);
        app.bind(conflictScrollY);
        app.bind(lookupQuery);
        app.bind(lookupScrollY);
        app.bind(autoCheckUpdates);
        app.bind(verboseLogs);
        app.bind(diagFeedback);
        app.bind(diagScrollY);
        ensureEssentials();
    }

    void ensureEssentials() @trusted
    {
        if (essentials !is null)
            return;
        BuildInfo info;
        info.appId = "pathman-gui";
        info.appName = "Pathman GUI";
        info.appVersion = PATHMAN_VERSION;
        info.toolkit = "D + dui / dew (Win32 ClearType GDI)";
        info.repoSlug = "dev-centr/pathman";
        info.wingetId = "DevCentr.PathmanGui";
        info.issuesUrl = "https://github.com/dev-centr/pathman/issues";
        essentials = new AppEssentials(info, false);
        auto selfPtr = &this;
        essentials.daemonStatusProvider = () @trusted {
            return format("shimmed=%d, dropped=%d, conflicts=%d",
                selfPtr.autoShims.length, selfPtr.droppedCount, selfPtr.conflicts.length);
        };
        essentials.onBeforeApplyUpdate = () @trusted {
            essentials.logger.info("Preparing quit-first installer handoff for Pathman GUI.");
        };
        essentials.onRequestQuit = () @trusted {
            version (Windows)
            {
                import core.sys.windows.windows : PostQuitMessage;
                PostQuitMessage(0);
            }
        };
        essentials.onStateChanged = () @trusted {
            if (selfPtr.onBackgroundStateChanged !is null)
                selfPtr.onBackgroundStateChanged();
        };
    }

    bool hasUpdateAvailable(out string latestVer) @trusted
    {
        if (simulatedUpdateVersion.length > 0)
        {
            latestVer = simulatedUpdateVersion;
            return true;
        }
        if (essentials is null)
            return false;
        auto snap = essentials.snapshot();
        if (snap.latestVersion.length > 0
            && isNewerVersion(snap.latestVersion, snap.currentVersion)
            && (snap.updateStatus == "update_available"
                || snap.updateStatus == "ready_to_apply"
                || snap.updateStatus == "managed_externally"))
        {
            latestVer = snap.latestVersion;
            return true;
        }
        return false;
    }

    void onScrollWheel(float deltaY) @safe
    {
        void adjust(ref State!float s)
        {
            float next = s.value + deltaY;
            if (next < 0) next = 0;
            s = next;
        }
        switch (activePage.value)
        {
            case 0: adjust(homeScrollY); break;
            case 1: adjust(pathScrollY); break;
            case 2: adjust(shimScrollY); break;
            case 3: adjust(conflictScrollY); break;
            case 4: adjust(lookupScrollY); break;
            case 5: adjust(diagScrollY); break;
            default: break;
        }
    }

    void toggleTheme() @trusted
    {
        bool nextDark = !darkMode.value;
        darkMode = nextDark;
        if (appRef !is null)
        {
            appRef.theme.setMode(nextDark ? ThemeMode.dark : ThemeMode.light);
            version (Windows)
            {
                import pathman_gui.win32_host : applyResolvedUiFont;
                applyResolvedUiFont(*appRef);
            }
            appRef.requestRebuild();
        }
    }

    void refreshAll() @trusted
    {
        auto mRaw = readRawRegistryPath(true);
        auto uRaw = readRawRegistryPath(false);
        string mExp = expandEnvStrings(mRaw.value);
        string uExp = expandEnvStrings(uRaw.value);
        string pRaw = environment.get("PATH", "");

        machineLen = mExp.length;
        userLen = uExp.length;
        processLen = pRaw.length;
        rawEntries = getGlobalPath();
        baseShimDir = canonicalShimDir(ShimScope.user);
        autoShimDir = canonicalAutoShimDir(ShimScope.user);
        shimBaseIdx = indexOfDirInScopePath(baseShimDir, false);
        shimAutoIdx = indexOfDirInScopePath(autoShimDir, false);
        extendedDirs = loadExtendedDirs();
        whereStatus = getWherePatchStatus();

        size_t comb = 0;
        classified = classifyPathEntries(
            rawEntries, pRaw, extendedDirs, DEFAULT_OVERFLOW_THRESHOLD,
            baseShimDir, autoShimDir, comb
        );
        combinedLen = comb;

        // Compute health counters
        bool[string] procSet;
        foreach (seg; splitPathSegments(pRaw))
        {
            auto k = normalizePathKey(seg);
            if (k.length) procSet[k] = true;
        }
        droppedCount = 0;
        duplicateDirCount = 0;
        missingDirCount = 0;
        bool[string] seen;
        foreach (e; rawEntries)
        {
            auto exp = expandEnvStrings(e.path).strip();
            auto k = normalizePathKey(e.path);
            if (!k.length) continue;
            if (k in seen) duplicateDirCount++;
            else
            {
                seen[k] = true;
                if (!exists(exp) || !isDir(exp)) missingDirCount++;
            }
            if (!e.isSystem && (k !in procSet)) droppedCount++;
        }

        overflowedDirCount = 0;
        foreach (d; classified)
            if (d.isOverflowed && !d.isExtended && !d.isSystemRoot && !d.isShimDir)
                overflowedDirCount++;

        // Load active auto-shims
        autoShims = [];
        if (exists(autoShimDir) && isDir(autoShimDir))
        {
            try
            {
                foreach (entry; dirEntries(autoShimDir, "*.shim.kdl", SpanMode.shallow))
                {
                    if (!entry.isFile) continue;
                    auto m = parseShimManifestFile(entry.name);
                    autoShims ~= AutoShimItem(m.command, effectiveRealTarget(m), m.owner, m.sourcePath);
                }
                autoShims.sort!((a, b) => a.command.toLower() < b.command.toLower());
            }
            catch (Exception) {}
        }

        // Compute live conflicts (non-mutating dry-run)
        ExtendSyncOptions opts;
        opts.mode = (extendModeIdx.value == 1) ? ExtendMode.all : ExtendMode.overflow;
        opts.dryRun = true;
        opts.noPath = true;
        auto dryRep = syncAutoShimsWithInputs(rawEntries, pRaw, extendedDirs, opts, false);
        conflicts = dryRep.duplicates;

        helperStatus = probeExplorerPathFix();

        refreshTick = refreshTick.value + 1;
    }

    // ---- Actions ----

    void actionInstallHelper() @trusted
    {
        statusMsg = installExplorerPathFixHelper();
        refreshAll();
    }

    void actionManageInDevCentr() @trusted
    {
        statusMsg = openDevCentrHelperDeepLink();
        refreshTick = refreshTick.value + 1;
    }

    /// Sidebar click handler factory. Each call gets its own idx parameter, so the
    /// returned delegate captures that copy. Capturing the foreach variable directly
    /// aliases one shared loop variable in D, which left every row selecting the last
    /// page. Same fix DevCentr uses (makeSidebarClickHandler).
    private ClickHandler makeNavClickHandler(size_t idx) @trusted
    {
        return () @trusted {
            activePage = idx;
        };
    }

    private const(IconGlyph)* navIcon(size_t idx) @trusted
    {
        switch (idx)
        {
            case 0: return iconNavHome();
            case 1: return iconNavPathEntries();
            case 2: return iconNavOverflowShims();
            case 3: return iconNavConflicts();
            case 4: return iconNavLookup();
            default: return iconNavUpdates();
        }
    }

    private Widget navRow(size_t idx, const(char)[] label) @trusted
    {
        const isSelected = activePage.value == idx;
        Widget[] kids = [
            VectorIcon(navIcon(idx), 16),
            Label(label, isSelected ? LabelStyle.headline : LabelStyle.secondary).flexGrow(1),
        ];
        auto row = HStack(kids)
            .spacing(8)
            .paddingXY(10, 6)
            .height(30)
            .width(Length.percent(100))
            .alignItems(AlignItems.Center)
            .focusable(true)
            .touchFriendly(true)
            .onClick(makeNavClickHandler(idx));
        return hintSurface(row, isSelected ? SurfaceRole.listRowSelected : SurfaceRole.listRow, false, 6);
    }

    void actionFixShimPriority() @trusted
    {
        auto res = ensureShimDirsAtTop(baseShimDir, autoShimDir, false, false);
        statusMsg = res.message;
        refreshAll();
    }

    void actionExtendSync() @trusted
    {
        try
        {
            ExtendSyncOptions opts;
            opts.mode = (extendModeIdx.value == 1) ? ExtendMode.all : ExtendMode.overflow;
            auto rep = syncAutoShims(opts);
            statusMsg = format("Sync complete: %d active shims (+%d created, ~%d updated, -%d removed, %d duplicates skipped).",
                rep.plannedCount, rep.created, rep.updated, rep.removed, rep.duplicates.length);
            refreshAll();
        }
        catch (Exception e)
        {
            statusMsg = "Extend sync failed: " ~ e.msg;
        }
    }

    void actionClearAutoShims() @trusted
    {
        auto removed = clearAutoShims(ShimScope.user, "", false);
        statusMsg = format("Removed %d pathman-auto shim(s) from %s.", removed, autoShimDir);
        refreshAll();
    }

    void actionInstallWherePatch() @trusted
    {
        try
        {
            auto r = installWherePatch(false);
            statusMsg = format("Patched %d PowerShell profile(s) (PS 5.1 & pwsh 7). Open a new shell to use `where`!", r.updatedProfiles.length);
            refreshAll();
        }
        catch (Exception e)
        {
            statusMsg = "where-patcher patch failed: " ~ e.msg;
        }
    }

    void actionUninstallWherePatch() @trusted
    {
        auto notes = uninstallWherePatch(false);
        statusMsg = notes.length ? notes[0] : "No PowerShell where-patcher block found.";
        refreshAll();
    }

    void actionTestWhereNotice() @trusted
    {
        showWhereNoticeDialog(true);
        whereStatus = getWherePatchStatus();
        statusMsg = whereStatus.noticeDismissed
            ? "Notice dialog dismissed with 'Never show me this again'."
            : "Notice dialog shown (still active).";
        refreshTick = refreshTick.value + 1;
    }

    private size_t[] filteredPathIndices() const @safe
    {
        size_t[] idxs;
        string q = pathSearch.value.strip().toLower();
        foreach (i, e; rawEntries)
        {
            if (pathFilterTab.value == 1 && !e.isSystem) continue;
            if (pathFilterTab.value == 2 && e.isSystem) continue;
            if (pathFilterTab.value == 3)
            {
                bool isOver = false;
                foreach (d; classified)
                {
                    if (d.priority == i + 1 && d.isOverflowed) { isOver = true; break; }
                }
                if (!isOver) continue;
            }
            if (pathFilterTab.value == 4)
            {
                bool isMiss = isPathMissing(e.path);
                if (!isMiss) continue;
            }
            if (q.length > 0 && !e.path.toLower().canFind(q)) continue;
            idxs ~= i;
        }
        return idxs;
    }

    private bool isPathMissing(string rawPath) const @trusted
    {
        auto exp = expandEnvStrings(rawPath).strip();
        return !exists(exp) || !isDir(exp);
    }

    private bool isPriorityOverflowed(size_t prio) const @safe
    {
        foreach (d; classified)
            if (d.priority == prio) return d.isOverflowed;
        return false;
    }

    void actionAddPathEntry() @trusted
    {
        string p = addDirText.value.strip();
        if (!p.length) { statusMsg = "Enter a directory path to add."; return; }
        auto entries = getGlobalPath();
        auto key = normalizePathKey(p);
        if (entries.canFind!(e => normalizePathKey(e.path) == key))
        {
            statusMsg = "Already in PATH: " ~ p;
            return;
        }
        PathEntry entry = PathEntry(p, addAsSystem.value);
        if (addAsSystem.value)
        {
            size_t sysEnd = entries.filter!(e => e.isSystem).array.length;
            entries.insertInPlace(sysEnd, entry);
        }
        else
        {
            entries ~= entry;
        }
        if (setGlobalPath(entries))
        {
            addDirText = "";
            statusMsg = "Added to " ~ (addAsSystem.value ? "System" : "User") ~ " PATH: " ~ p;
            refreshAll();
        }
        else
        {
            statusMsg = "Failed to update Registry (elevation required for System PATH).";
        }
    }

    void actionMoveSelected(int delta) @trusted
    {
        auto visible = filteredPathIndices();
        if (selectedPathRow.value >= visible.length) return;
        size_t origIdx = visible[selectedPathRow.value];
        if (delta < 0 && origIdx == 0) return;
        if (delta > 0 && origIdx + 1 >= rawEntries.length) return;

        size_t targetIdx = (delta == -9999) ? 0 : cast(size_t)(cast(ptrdiff_t) origIdx + delta);
        auto entries = getGlobalPath();
        if (origIdx >= entries.length || targetIdx >= entries.length) return;

        size_t sysCount = entries.filter!(e => e.isSystem).array.length;
        auto item = entries[origIdx];
        entries = entries.remove(origIdx);
        entries.insertInPlace(targetIdx, item);
        foreach (i, ref e; entries) e.isSystem = (i < sysCount);

        if (setGlobalPath(entries))
        {
            if (delta == -9999) selectedPathRow = 0;
            else if (delta < 0 && selectedPathRow.value > 0) selectedPathRow = selectedPathRow.value - 1;
            else if (delta > 0 && selectedPathRow.value + 1 < visible.length) selectedPathRow = selectedPathRow.value + 1;
            statusMsg = format("Moved '%s' to position #%d.", item.path, targetIdx + 1);
            refreshAll();
        }
        else
        {
            statusMsg = "Failed to move entry (System PATH edits require elevation).";
        }
    }

    void actionRemoveSelectedPath() @trusted
    {
        auto visible = filteredPathIndices();
        if (selectedPathRow.value >= visible.length) return;
        size_t origIdx = visible[selectedPathRow.value];
        auto entries = getGlobalPath();
        if (origIdx >= entries.length) return;
        string removedPath = entries[origIdx].path;
        entries = entries.remove(origIdx);
        if (setGlobalPath(entries))
        {
            if (selectedPathRow.value > 0) selectedPathRow = selectedPathRow.value - 1;
            statusMsg = "Removed from PATH: " ~ removedPath;
            refreshAll();
        }
        else
        {
            statusMsg = "Failed to remove entry (System PATH edits require elevation).";
        }
    }

    void actionAddExtendedDir() @trusted
    {
        string d = extDirInput.value.strip();
        if (!d.length) { statusMsg = "Enter a directory to register as extended."; return; }
        statusMsg = addExtendedDir(d);
        extDirInput = "";
        refreshAll();
    }

    void actionRemoveSelectedExtended() @trusted
    {
        if (selectedExtIdx.value >= extendedDirs.length) return;
        statusMsg = removeExtendedDir(extendedDirs[selectedExtIdx.value]);
        if (selectedExtIdx.value > 0) selectedExtIdx = selectedExtIdx.value - 1;
        refreshAll();
    }

    void actionPinSelectedConflict() @trusted
    {
        if (selectedConflictIdx.value >= conflicts.length) return;
        auto c = conflicts[selectedConflictIdx.value];
        try
        {
            statusMsg = pinManualShim(c.command, c.skippedPath, ShimScope.user, "", "", true);
            refreshAll();
        }
        catch (Exception e)
        {
            statusMsg = "Pin failed: " ~ e.msg;
        }
    }

    void actionRunLookup() @trusted
    {
        string q = lookupQuery.value.strip();
        if (!q.length) { statusMsg = "Enter a command name to look up."; return; }
        lastLookedUp = q;
        lookupResults = findCommand(q);
        statusMsg = lookupResults.length > 0
            ? format("Found %d match(es) for '%s'.", lookupResults.length, q)
            : format("No executable found for '%s'.", q);
        refreshTick = refreshTick.value + 1;
    }

    // ---- Views ----

    private Widget buildSidebar(const(char)[][] items) @trusted
    {
        Widget[] navRows;
        navRows.reserve(items.length);
        foreach (idx, item; items)
            navRows ~= navRow(idx, item);

        string latestVer;
        const bool updateAvail = hasUpdateAvailable(latestVer);
        Widget[] footerKids = [
            Tooltip(Label("v" ~ PATHMAN_VERSION, LabelStyle.tertiary),
                "Pathman GUI v" ~ PATHMAN_VERSION),
            Spacer(),
        ];
        if (updateAvail)
        {
            footerKids ~= VectorIconButton(
                lucideCircleArrowUp(),
                () @trusted {
                    activePage = 5;
                    statusMsg = format("Update v%s available — review in Updates & Diagnostics.", latestVer);
                },
                ButtonVariant.accent,
                false,
                26,
                15,
                SurfaceRole.badgeAccent,
                format("Update available: v%s — click to view", latestVer)
            );
        }

        auto navStack = VStack(navRows)
            .spacing(4)
            .padding(8)
            .width(Length.percent(100))
            .flexGrow(1)
            .alignItems(AlignItems.Stretch);

        auto footerBar = HStack(footerKids)
            .height(42)
            .paddingXY(12, 6)
            .width(Length.percent(100))
            .alignItems(AlignItems.Center);

        return hintSurface(
            VStack(navStack, Separator(false), footerBar)
                .width(216)
                .height(Length.percent(100))
                .alignItems(AlignItems.Stretch),
            SurfaceRole.sidebar,
            false
        );
    }

    Widget buildRoot(ref UiBuilder ui) @trusted
    {
        Widget[] leftKids = [
            VectorIcon(&iconPathmanMark, 20),
            Label("Pathman", LabelStyle.title3),
        ];
        Widget[] rightKids = [
            IconLabelButton(iconRecheckPath(), "Recheck PATH variable",
                () { refreshAll(); statusMsg = "Rechecked live Registry PATH."; },
                ButtonVariant.plain, false, 16f),
            ThemeToggleButton(darkMode.value, () { toggleTheme(); }),
        ];
        auto topBar = WindowTitleBar(WindowChromeMode.rimless, leftKids, rightKids, windowControls);

        const(char)[][] navItems = [
            "Home",
            format("PATH Entries (%d)", rawEntries.length),
            format("Overflow Shims (%d)", autoShims.length),
            format("Conflicts (%d)", conflicts.length),
            "Command Lookup",
            "Updates & Diagnostics",
        ];

        auto sidebar = buildSidebar(navItems);

        Widget activeContent = PageStack(
            activePage.value,
            buildOverviewPage(),
            buildPathEntriesPage(),
            buildOverflowShimsPage(),
            buildConflictsPage(),
            buildLookupPage(),
            buildUpdatesDiagnosticsPage()
        );

        auto bodySplit = SplitView(
            sidebar,
            Container(activeContent).padding(0).width(Length.percent(100)).height(Length.percent(100))
        );

        auto footer = StatusBar(
            Label(statusMsg.value, LabelStyle.secondary),
            Label(format("System %d/2,047 · User %d/2,047 · joined %d/4,094 | %d shims | %d conflicts",
                machineLen, userLen, combinedLen, autoShims.length, conflicts.length), LabelStyle.tertiary)
        );

        return hintSurface(
            VStack(topBar, Separator(false), bodySplit, Separator(false), footer)
                .width(Length.percent(100))
                .height(Length.percent(100))
                .alignItems(AlignItems.Stretch),
            SurfaceRole.window
        );
    }

    static MeterStyle pathmanMeterStyle(bool squared = false) pure @safe @nogc nothrow
    {
        MeterStyle s;
        s.kind = MeterTrackKind.segmented;
        s.corners = squared ? MeterCornerStyle.squared : MeterCornerStyle.rounded;
        s.height = 18f;
        s.segments = 24;
        s.segmentGap = 3.5f;
        s.segmentSeverityHue = true;
        return s;
    }

    void applyDesignSystemMeterStyle(bool squared = false) @trusted
    {
        previewSquaredMeter = squared;
        if (appRef !is null)
            appRef.theme.setMeterStyle(pathmanMeterStyle(squared));
    }

    private Widget buildHelperCard() @trusted
    {
        Widget[] body_ = [
            HStack(
                VectorIcon(iconHelperShield(), 20),
                CardHeader("Explorer PATH Fix Helper",
                    "Keeps Windows Explorer from dropping PATH folders past the 4,094-character limit.")
            ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
        ];
        string stateText;
        if (!helperStatus.cliFound)
            stateText = "Not installed. Pathman can install it for you, without opening DevCentr.";
        else if (helperStatus.hookActive)
            stateText = "Enabled: the helper is active in the current Explorer session.";
        else if (helperStatus.logonTaskInstalled)
            stateText = "Installed: starts at logon, but the hook is not active in the current Explorer session.";
        else
            stateText = "Available on this PC but not enabled yet. Install it here to register it for logon and apply it now.";
        body_ ~= Label(stateText, LabelStyle.secondary).wrap(true).width(Length.percent(100));

        const bool active = helperStatus.hookActive;
        Widget[] actions = [
            IconLabelButton(iconInstallHelper(),
                active ? "Reinstall Helper" : (helperStatus.cliFound ? "Install Helper" : "Download & Install Helper"),
                () { actionInstallHelper(); },
                active ? ButtonVariant.bordered : ButtonVariant.accent),
            IconLabelButton(iconManageInDevCentr(), "Manage in DevCentr",
                () { actionManageInDevCentr(); }, ButtonVariant.bordered),
            Spacer(),
        ];
        body_ ~= HStack(actions).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);
        return Card(body_);
    }

    private Widget buildLimitMeter(string title, size_t length, size_t limit, string limitText,
        float preview = -1f) @trusted
    {
        const float fill = preview >= 0f ? preview : pathLimitFill(length, limit);
        const string reading = preview >= 0f
            ? format("%d%% preview", cast(int)(fill * 100f + 0.5f))
            : pathLimitReading(length, limit, limitText);
        return VStack(
            WideRow(
                Label(title, LabelStyle.headline),
                Spacer(),
                Label(reading, LabelStyle.secondary)
            ),
            MeterBar(fill, MeterTone.autoThreshold)
        ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget paddedHeaderBlock(Widget[] kids...) @trusted
    {
        return VStack(kids)
            .spacing(10)
            .alignItems(AlignItems.Stretch)
            .marginLeft(PAGE_PAD_LEFT)
            .marginRight(PAGE_PAD_RIGHT_GUTTER)
            .marginTop(PAGE_PAD_Y);
    }

    private Widget paddedScrollArea(ref State!float scrollY, Length heightLen,
        float contentSpacing, float padTop, float padBottom, Widget[] kids...) @trusted
    {
        auto inner = VStack(kids)
            .spacing(contentSpacing)
            .alignItems(AlignItems.Stretch)
            .marginLeft(PAGE_PAD_LEFT)
            .marginRight(PAGE_PAD_RIGHT_GUTTER)
            .marginTop(padTop)
            .marginBottom(padBottom)
            .clipContent(true);
        auto outer = VStack(inner)
            .width(Length.percent(100))
            .alignItems(AlignItems.Stretch);
        auto sv = ScrollView(outer)
            .width(Length.percent(100))
            .height(heightLen)
            .scrollOffset(0, scrollY.value)
            .padding(0)
            .alignItems(AlignItems.Stretch);
        return hintSurface(sv, SurfaceRole.none);
    }

    private Widget buildOverviewPage() @trusted
    {
        bool shimTopOk = (shimBaseIdx == 0 && shimAutoIdx == 1);
        bool psPatched = whereStatus.ps51Patched || whereStatus.pwsh7Patched;

        auto intro = VStack(
            Label("Welcome to Pathman", LabelStyle.title1),
            Label("Windows keeps System PATH and User PATH as two separate lists, then joins them when a program starts. The old 2,047-character limit is counted on each list. Explorer can drop the User list when the joined length reaches 4,094.",
                LabelStyle.secondary).wrap(true).width(Length.percent(100))
        ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch);

        string[] notes;
        if (machineLen > PATH_SCOPE_LIMIT)
            notes ~= format("System PATH is %d characters, over the 2,047-character limit for that list.", machineLen);
        else
            notes ~= format("System PATH is %d / 2,047.", machineLen);
        if (userLen > PATH_SCOPE_LIMIT)
            notes ~= format("User PATH is %d characters, over the 2,047-character limit for that list.", userLen);
        else
            notes ~= format("User PATH is %d / 2,047.", userLen);
        if (combinedLen > PATH_JOINED_LIMIT)
            notes ~= format("Joined PATH is %d characters, over Explorer's 4,094-character cliff. Use Overflow Shims or remove unused entries so commands stop getting dropped.",
                combinedLen);
        else if (combinedLen >= 3070)
            notes ~= format("Joined PATH is %d / 4,094, getting close to Explorer's cliff (live process %d chars).",
                combinedLen, processLen);
        else
            notes ~= format("Joined PATH is %d / 4,094 (live process %d chars).",
                combinedLen, processLen);
        string headroomNote = notes.join(" ");

        Widget[] statPills = [
            Badge(format("%d %s", rawEntries.length, rawEntries.length == 1 ? "folder" : "folders"), BadgeVariant.secondary),
        ];
        if (droppedCount > 0)
            statPills ~= Badge(format("%d dropped", droppedCount), BadgeVariant.destructive);
        if (overflowedDirCount > 0)
            statPills ~= Badge(format("%d past cutoff", overflowedDirCount), BadgeVariant.accent);
        if (duplicateDirCount > 0)
            statPills ~= Badge(format("%d %s", duplicateDirCount, duplicateDirCount == 1 ? "duplicate" : "duplicates"), BadgeVariant.outline);
        if (missingDirCount > 0)
            statPills ~= Badge(format("%d missing", missingDirCount), BadgeVariant.outline);
        statPills ~= Spacer();
        statPills ~= StyledButton("Manage PATH Entries", ButtonVariant.bordered, () { activePage = 1; });

        auto healthCard = Card(
            Label("Windows PATH Headroom", LabelStyle.title3),
            buildLimitMeter("System PATH", machineLen, PATH_SCOPE_LIMIT, "2,047"),
            buildLimitMeter("User PATH", userLen, PATH_SCOPE_LIMIT, "2,047"),
            buildLimitMeter("Joined for Explorer", combinedLen, PATH_JOINED_LIMIT, "4,094", meterPreviewValue),
            Label(headroomNote, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
            HStack(statPills).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center)
        );

        Widget[] shimBody = [
            CardHeader("Overflow Shims", "Automatic shortcuts that rescue tools when PATH gets too long."),
            Label("When PATH passes Windows' cutoff, folders near the end can disappear from new terminals. Pathman puts tiny shims inside one top-priority folder so those commands still run everywhere.",
                LabelStyle.secondary).wrap(true).width(Length.percent(100)),
        ];
        Widget[] shimActions;
        if (shimTopOk)
        {
            shimBody ~= Label(format("Active — %d %s protecting %d overflowed %s and %d extended %s.",
                autoShims.length, autoShims.length == 1 ? "shim" : "shims",
                overflowedDirCount, overflowedDirCount == 1 ? "folder" : "folders",
                extendedDirs.length, extendedDirs.length == 1 ? "folder" : "folders"), LabelStyle.caption);
        }
        else
        {
            shimBody ~= Alert("Shim folder isn't at the front of User PATH yet",
                format("Currently at position #%d (auto #%d). Moving it to the front ensures Windows never drops your shims.",
                    shimBaseIdx + 1, shimAutoIdx + 1),
                AlertVariant.warning);
            shimActions ~= StyledButton("Move Shims to Top", ButtonVariant.accent, () { actionFixShimPriority(); });
        }
        shimActions ~= StyledButton("Sync Overflow Shims", shimTopOk ? ButtonVariant.accent : ButtonVariant.bordered, () { actionExtendSync(); });
        shimActions ~= StyledButton("Browse Shims", ButtonVariant.bordered, () { activePage = 2; });
        if (conflicts.length > 0)
            shimActions ~= StyledButton(format("Review Conflicts (%d)", conflicts.length), ButtonVariant.plain, () { activePage = 3; });
        shimActions ~= Spacer();
        shimBody ~= HStack(shimActions).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);
        auto shimsCard = Card(shimBody);

        Widget[] whereBody = [
            CardHeader("PowerShell where Fix", "Make 'where <tool>' actually find executables in PowerShell."),
            Label("Unlike Command Prompt, PowerShell aliases 'where' to Where-Object, so running 'where git' returns nothing. Pathman patches your PowerShell profile while keeping '| where { ... }' pipelines intact.",
                LabelStyle.secondary).wrap(true).width(Length.percent(100)),
        ];
        if (psPatched)
        {
            whereBody ~= Label(format("Active — PS 5.1: %s, PowerShell 7: %s, machine where.exe: %s.",
                whereStatus.ps51Patched ? "patched" : "not patched",
                whereStatus.pwsh7Patched ? "patched" : "not patched",
                whereStatus.machineWhereInstalled ? "installed" : "not installed"), LabelStyle.caption);
        }
        else
        {
            whereBody ~= Alert("Not patched yet",
                "Apply the profile patch so 'where <command>' works seamlessly in both PowerShell 5.1 and PowerShell 7.",
                AlertVariant.info);
        }
        Widget[] whereActions = [
            StyledButton(psPatched ? "Reapply Patch" : "Patch PowerShell where", ButtonVariant.accent, () { actionInstallWherePatch(); }),
        ];
        if (psPatched)
            whereActions ~= StyledButton("Uninstall Patch", ButtonVariant.bordered, () { actionUninstallWherePatch(); });
        whereActions ~= StyledButton("Preview Notice", ButtonVariant.plain, () { actionTestWhereNotice(); });
        whereActions ~= Spacer();
        whereBody ~= HStack(whereActions).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);
        auto whereCard = Card(whereBody);

        auto lookupCallout = Card(
            WideRow(
                Label("Not sure which copy of a command runs first?", LabelStyle.headline),
                Label("Check shadowed binaries and resolution order.", LabelStyle.secondary),
                Spacer(),
                StyledButton("Open Command Lookup", ButtonVariant.bordered, () { activePage = 4; })
            )
        );

        auto sectionTitle = Label("How Pathman Keeps Your Tools Working", LabelStyle.title3);

        return paddedScrollArea(
            homeScrollY,
            Length.percent(100),
            10,
            PAGE_PAD_Y,
            PAGE_PAD_Y,
            intro,
            healthCard,
            buildHelperCard(),
            sectionTitle,
            shimsCard,
            whereCard,
            lookupCallout
        );
    }

    private Widget buildPathEntriesPage() @trusted
    {
        const(char)[][] filters = ["All", "System", "User", "Overflowed", "Missing"];
        auto visible = filteredPathIndices();

        const(char)[][] rows;
        rows.reserve(visible.length);
        foreach (origIdx; visible)
        {
            auto e = rawEntries[origIdx];
            string scopeTag = e.isSystem ? "[SYS]" : "[USR]";
            string flags = "";
            if (isPriorityOverflowed(origIdx + 1)) flags ~= "[OVERFLOW] ";
            if (isPathMissing(e.path)) flags ~= "[MISSING] ";
            rows ~= format("#%02d %s %s%s", origIdx + 1, scopeTag, flags, e.path);
        }

        auto addBar = HStack(
            boundTextField(addDirText, `Add directory to PATH (e.g. C:\Tools\bin)...`).width(Length.auto_()).flexGrow(1),
            SwitchControl(addAsSystem, "System"),
            IconLabelButton(iconAdd(), "Add", () { actionAddPathEntry(); }, ButtonVariant.accent)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);

        auto filterBar = HStack(
            SegmentedControl(filters, pathFilterTab),
            boundTextField(pathSearch, "Filter entries...").width(Length.auto_()).flexGrow(1)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);

        bool hasSel = selectedPathRow.value < visible.length;
        auto actionBar = HStack(
            IconLabelButton(iconMoveTop(), "Move Top", () { actionMoveSelected(-9999); }, ButtonVariant.bordered, !hasSel),
            IconLabelButton(iconMoveUp(), "Move Up", () { actionMoveSelected(-1); }, ButtonVariant.bordered, !hasSel),
            IconLabelButton(iconMoveDown(), "Move Down", () { actionMoveSelected(1); }, ButtonVariant.bordered, !hasSel),
            IconLabelButton(iconRemove(), "Remove", () { actionRemoveSelectedPath(); }, ButtonVariant.destructive, !hasSel),
            Spacer(),
            Label(format("Showing %d of %d entries", visible.length, rawEntries.length), LabelStyle.secondary)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);

        Widget listContent = rows.length > 0
            ? ListView(rows, selectedPathRow, 26).clipContent(true)
            : Label("No PATH entries match the current filter.", LabelStyle.secondary);

        return VStack(
            paddedHeaderBlock(
                Label("Registry PATH Entries", LabelStyle.title2),
                addBar,
                filterBar,
                actionBar
            ),
            paddedScrollArea(pathScrollY, Length.px(120), 6, 0, PAGE_PAD_Y, listContent).flexGrow(1)
        ).spacing(10).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildOverflowShimsPage() @trusted
    {
        const(char)[][] modes = ["Overflow Only (>2,047)", "All Non-System PATH"];

        bool shimTopOk = (shimBaseIdx == 0 && shimAutoIdx == 1);
        auto controls = Card(
            CardHeader("Auto-Shim Sync Engine (<shim-dir>\\auto)",
                format("Base idx #%d: %s  |  Auto idx #%d: %s",
                    shimBaseIdx + 1, baseShimDir, shimAutoIdx + 1, autoShimDir)),
            HStack(
                SegmentedControl(modes, extendModeIdx),
                Spacer(),
                StyledButton("Fix Shim Priority", shimTopOk ? ButtonVariant.bordered : ButtonVariant.accent, () { actionFixShimPriority(); }),
                IconLabelButton(iconRecheckPath(), "Sync Now", () { actionExtendSync(); }, ButtonVariant.accent),
                IconLabelButton(iconRemove(), "Clear Auto Shims", () { actionClearAutoShims(); }, ButtonVariant.destructive, autoShims.length == 0)
            ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center)
        );

        const(char)[][] extRows;
        foreach (d; extendedDirs) extRows ~= d;

        auto extCard = Card(
            CardHeader("Extended Directories (Zero Registry PATH Cost)",
                "Directories registered here are auto-shimmed into <shim-dir>\\auto without adding them to Registry PATH."),
            HStack(
                boundTextField(extDirInput, `Add extended bin folder (e.g. D:\PortableTools\bin)...`).width(Length.auto_()).flexGrow(1),
                IconLabelButton(iconExtendedDir(), "Add Extended Dir", () { actionAddExtendedDir(); }, ButtonVariant.accent),
                IconLabelButton(iconRemove(), "Remove Selected", () { actionRemoveSelectedExtended(); }, ButtonVariant.destructive, selectedExtIdx.value >= extendedDirs.length)
            ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
            extRows.length > 0
                ? ListView(extRows, selectedExtIdx, 24)
                : Label("(No extra extended directories configured yet.)", LabelStyle.secondary)
        );

        string q = shimSearch.value.strip().toLower();
        Widget[] shimRows;
        foreach (s; autoShims)
        {
            if (q.length > 0 && !s.command.toLower().canFind(q) && !s.realTarget.toLower().canFind(q))
                continue;
            shimRows ~= HStack(
                Label(s.command, LabelStyle.headline).width(170),
                Label("-> " ~ s.realTarget, LabelStyle.secondary).width(Length.auto_()).flexGrow(1).clipContent(true)
            ).spacing(6).width(Length.percent(100));
        }
        if (shimRows.length == 0)
            shimRows ~= Label("No auto-shims match your filter.", LabelStyle.secondary);

        return VStack(
            paddedHeaderBlock(
                controls,
                extCard,
                HStack(
                    Label(format("Active Auto-Shims (%d)", autoShims.length), LabelStyle.title3),
                    Spacer(),
                    boundTextField(shimSearch, "Filter auto-shims...").width(260)
                ).width(Length.percent(100)).alignItems(AlignItems.Center)
            ),
            paddedScrollArea(shimScrollY, Length.px(120), 6, 0, PAGE_PAD_Y, shimRows).flexGrow(1)
        ).spacing(10).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildConflictsPage() @trusted
    {
        const(char)[][] conflictRows;
        conflictRows.reserve(conflicts.length);
        foreach (c; conflicts)
        {
            conflictRows ~= format("%-16s [%s]  kept: %s  |  skipped: %s",
                c.command, c.reason, c.winnerPath, c.skippedPath);
        }

        bool hasSel = selectedConflictIdx.value < conflicts.length;
        auto header = HStack(
            VStack(
                Label(format("Duplicate / Shadowed Binaries (%d)", conflicts.length), LabelStyle.title2),
                Label("Blocked from hijacking higher-priority commands. Pin a skipped target explicitly into base <shim-dir> if you want it to win.", LabelStyle.secondary)
            ).spacing(2).flexGrow(1),
            IconLabelButton(iconPin(), "Pin Skipped to Base Shim", () { actionPinSelectedConflict(); }, ButtonVariant.accent, !hasSel)
        ).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center);

        Widget listContent = conflictRows.length > 0
            ? ListView(conflictRows, selectedConflictIdx, 28).clipContent(true)
            : Alert("Zero Duplicate Conflicts", "Every discovered overflow binary resolved cleanly without shadowing higher-priority commands.", AlertVariant.success);

        return VStack(
            paddedHeaderBlock(header),
            paddedScrollArea(conflictScrollY, Length.px(120), 6, 0, PAGE_PAD_Y, listContent).flexGrow(1)
        ).spacing(10).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildLookupPage() @trusted
    {
        auto queryField = boundTextField(lookupQuery, "Enter command name (e.g. tofu, git, rg, pathman)...").width(Length.auto_()).flexGrow(1)
            .onKey((KeyEvent ev) {
                if (ev.phase == KeyPhase.Down && ev.key == "Enter")
                    actionRunLookup();
            });

        Widget[] resultWidgets;
        if (lastLookedUp.length == 0)
        {
            resultWidgets ~= Label("Type any command name and press Enter (or click Lookup) to resolve across Registry PATH, Extended Dirs, and .shim.kdl manifests.", LabelStyle.secondary);
        }
        else if (lookupResults.length == 0)
        {
            resultWidgets ~= Alert("Not Found", format("No executable matched '%s' in Machine PATH, User PATH, or Extended Directories.", lastLookedUp), AlertVariant.warning);
        }
        else
        {
            foreach (idx, m; lookupResults)
            {
                string scopeTxt = m.isExtended ? "Extended" : (m.isSystem ? "System" : "User");
                Widget[] cardKids = [
                    HStack(
                        Badge(format("#%d", m.priority), idx == 0 ? BadgeVariant.accent : BadgeVariant.secondary),
                        Badge(scopeTxt, BadgeVariant.outline),
                        Badge(m.truncated ? "TRUNCATED" : "LIVE", m.truncated ? BadgeVariant.destructive : BadgeVariant.secondary),
                        m.isShim ? Badge("SHIM (" ~ m.shimOwner ~ ")", BadgeVariant.accent) : Badge("DIRECT", BadgeVariant.outline),
                        Spacer()
                    ).spacing(6),
                    Label(m.filePath, LabelStyle.headline)
                ];
                if (m.isShim)
                {
                    cardKids ~= Label("Real Target -> " ~ m.shimTarget, LabelStyle.body);
                    foreach (st; m.shadowedTargets)
                        cardKids ~= Label("Shadowed    -> " ~ st, LabelStyle.tertiary);
                }
                resultWidgets ~= Card(cardKids);
            }
        }

        return VStack(
            paddedHeaderBlock(
                Label("Shim-Aware Command Lookup (path which)", LabelStyle.title2),
                HStack(
                    queryField,
                    IconLabelButton(iconLookup(), "Lookup", () { actionRunLookup(); }, ButtonVariant.accent)
                ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center)
            ),
            paddedScrollArea(lookupScrollY, Length.px(120), 10, 0, PAGE_PAD_Y, resultWidgets).flexGrow(1)
        ).spacing(10).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildUpdatesDiagnosticsPage() @trusted
    {
        ensureEssentials();
        auto snap = essentials.snapshot();
        if (snap.autoCheckEnabled != autoCheckUpdates.value)
            essentials.setAutoCheck(autoCheckUpdates.value);
        if (snap.verboseLogging != verboseLogs.value)
            essentials.setVerboseLogging(verboseLogs.value);

        UpdatesDiagnosticsModel m;
        m.appName = snap.appName;
        m.currentVersion = snap.currentVersion;
        m.buildId = snap.buildId;
        m.installChannel = snap.installChannel;
        m.updatePolicy = snap.updatePolicy;
        m.updateStatus = snap.updateStatus;
        m.statusMessage = snap.statusMessage;
        m.latestVersion = snap.latestVersion;
        m.managedCommand = snap.managedCommand;
        m.releaseNotesUrl = snap.releaseNotesUrl;
        m.canApply = snap.canApply;
        m.busy = snap.busy;
        m.osVersion = snap.osVersion;
        m.toolkit = snap.toolkit;
        m.daemonStatus = snap.daemonStatus;
        m.configDir = snap.configDir;
        m.dataDir = snap.dataDir;
        m.executablePath = snap.executablePath;
        m.logFilePath = snap.logFilePath;
        m.logsDir = snap.logsDir;
        m.feedbackMessage = diagFeedback.value;

        auto selfPtr = &this;
        UpdatesDiagnosticsActions acts;
        acts.onCheckForUpdates = () @trusted {
            selfPtr.essentials.checkForUpdates();
            selfPtr.refreshTick = selfPtr.refreshTick.value + 1;
        };
        acts.onInstallUpdate = () @trusted {
            selfPtr.essentials.installUpdate();
            selfPtr.refreshTick = selfPtr.refreshTick.value + 1;
        };
        acts.onOpenReleaseNotes = () @trusted {
            auto s2 = selfPtr.essentials.snapshot();
            if (s2.releaseNotesUrl.length)
                openUrlExternal(s2.releaseNotesUrl);
        };
        acts.onCopyDebugInfo = () @trusted {
            const ok = selfPtr.essentials.copyDebugInfo();
            selfPtr.diagFeedback = ok
                ? "Copied redacted debug information to clipboard."
                : "Clipboard copy unavailable on this host.";
        };
        acts.onExportDebugDump = () @trusted {
            auto p = selfPtr.essentials.exportDebugDumpFile();
            selfPtr.diagFeedback = "Exported debug dump to " ~ p;
        };
        acts.onOpenLogFile = () @trusted {
            selfPtr.essentials.openLogFile();
        };
        acts.onOpenLogsFolder = () @trusted {
            selfPtr.essentials.openLogsFolder();
        };
        acts.onSendFeedback = () @trusted {
            openUrlExternal("https://github.com/dev-centr/pathman/issues");
        };

        auto section = UpdatesDiagnosticsSection(m, acts, autoCheckUpdates, verboseLogs);
        return paddedScrollArea(diagScrollY, Length.percent(100), 10, PAGE_PAD_Y, PAGE_PAD_Y, section);
    }

    private static void openUrlExternal(string url) @trusted
    {
        import std.process : browse;
        if (url.length)
            browse(url);
    }
}

unittest
{
    assert(pathLimitPercent(1279, PATH_SCOPE_LIMIT) == 62);
    assert(pathLimitPercent(2606, PATH_SCOPE_LIMIT) == 127);
    assert(pathLimitPercent(3886, PATH_JOINED_LIMIT) == 95);
    assert(pathLimitReading(1279, PATH_SCOPE_LIMIT, "2,047") == "1279 / 2,047 chars (62%)");
    assert(pathLimitReading(2606, PATH_SCOPE_LIMIT, "2,047") == "2606 / 2,047 chars (over, 127%)");
}
