/// Pathman GUI icons: open-licensed Lucide SVGs (ISC) vendored under assets/icons/lucide,
/// parsed at runtime through dew.svg into themed vector glyphs.
module pathman_gui.icons;

import dew.icon : IconGlyph, IconColorSlot;
import dew.svg : parseSvgIcon;

private __gshared const(IconGlyph)*[string] gCache;

private const(IconGlyph)* getCached(string name, string svgXml) @trusted
{
    if (auto p = name in gCache)
        return *p;
    immutable g = parseSvgIcon(svgXml, name, IconColorSlot.fg);
    auto parsed = new IconGlyph[1];
    parsed[0] = IconGlyph(g.name, g.viewBox, g.layers);
    const(IconGlyph)* slot = &parsed[0];
    gCache[name] = slot;
    return slot;
}

// Sidebar / pages
const(IconGlyph)* iconNavHome() @safe { return getCached("house", import("lucide/house.svg")); }
const(IconGlyph)* iconNavPathEntries() @safe { return getCached("list", import("lucide/list.svg")); }
const(IconGlyph)* iconNavOverflowShims() @safe { return getCached("layers", import("lucide/layers.svg")); }
const(IconGlyph)* iconNavConflicts() @safe { return getCached("git-compare", import("lucide/git-compare.svg")); }
const(IconGlyph)* iconNavLookup() @safe { return getCached("search", import("lucide/search.svg")); }
const(IconGlyph)* iconNavUpdates() @safe { return getCached("download", import("lucide/download.svg")); }

// Core actions
const(IconGlyph)* iconRecheckPath() @safe { return getCached("refresh-cw", import("lucide/refresh-cw.svg")); }
const(IconGlyph)* iconAdd() @safe { return getCached("plus", import("lucide/plus.svg")); }
const(IconGlyph)* iconMoveTop() @safe { return getCached("arrow-up-to-line", import("lucide/arrow-up-to-line.svg")); }
const(IconGlyph)* iconMoveUp() @safe { return getCached("arrow-up", import("lucide/arrow-up.svg")); }
const(IconGlyph)* iconMoveDown() @safe { return getCached("arrow-down", import("lucide/arrow-down.svg")); }
const(IconGlyph)* iconRemove() @safe { return getCached("trash", import("lucide/trash.svg")); }
const(IconGlyph)* iconLookup() @safe { return iconNavLookup(); }
const(IconGlyph)* iconPin() @safe { return getCached("pin", import("lucide/pin.svg")); }
const(IconGlyph)* iconHelperShield() @safe { return getCached("shield-check", import("lucide/shield-check.svg")); }
const(IconGlyph)* iconInstallHelper() @safe { return getCached("shield-plus", import("lucide/shield-plus.svg")); }
const(IconGlyph)* iconManageInDevCentr() @safe { return getCached("external-link", import("lucide/external-link.svg")); }
const(IconGlyph)* iconExtendedDir() @safe { return getCached("folder-plus", import("lucide/folder-plus.svg")); }

unittest
{
    assert(iconNavHome().layers.length > 0);
    assert(iconNavPathEntries().layers.length > 0);
    assert(iconNavOverflowShims().layers.length > 0);
    assert(iconNavConflicts().layers.length > 0);
    assert(iconNavLookup().layers.length > 0);
    assert(iconNavUpdates().layers.length > 0);
    assert(iconRecheckPath().layers.length > 0);
    assert(iconInstallHelper().layers.length > 0);
    assert(iconManageInDevCentr().layers.length > 0);
}

