/// Pathman-local segmented headroom meter whose segment colors encode severity by hue.
///
/// Unlike dui's MeterBar (pinned dui v0.1.22 paints every filled segment with one
/// tone color, so the whole bar turns red at critical), each segment here owns a
/// hue based on its position: the left-most segment is least severe (green) and the
/// right-most is most severe (red), passing through yellow and orange. The
/// fine-grained partial fill of the boundary segment is kept.
///
/// When the shared DUI meter gains a per-segment severity-hue mode, Pathman should
/// switch to it and drop this module.
module pathman_gui.severity_meter;

import dew;
import dui.theme;
import dui.theme_paint : hintCustomPaint;
import std.algorithm : max, min;
import std.math : floor;

/// Hue (degrees) for the segment at index of count: 130 (green) at the left
/// down to 0 (red) at the right.
float severityHueForSegment(size_t index, size_t count) @safe @nogc pure nothrow
{
    if (count <= 1)
        return 0f;
    const t = cast(float) min(index, count - 1) / cast(float)(count - 1);
    return 130f * (1f - t);
}

private ubyte toByte(float v) @safe @nogc pure nothrow
{
    const x = v * 255f + 0.5f;
    if (x <= 0f) return 0;
    if (x >= 255f) return 255;
    return cast(ubyte) x;
}

/// HSL -> RGB with h in degrees.
ColorRgba hslColor(float h, float s, float l) @safe @nogc pure nothrow
{
    import std.math : abs;
    while (h < 0f) h += 360f;
    while (h >= 360f) h -= 360f;
    const c = (1f - abs(2f * l - 1f)) * s;
    const hp = h / 60f;
    const x = c * (1f - abs(hp % 2f - 1f));
    float r, g, b;
    if (hp < 1f)      { r = c; g = x; b = 0f; }
    else if (hp < 2f) { r = x; g = c; b = 0f; }
    else if (hp < 3f) { r = 0f; g = c; b = x; }
    else if (hp < 4f) { r = 0f; g = x; b = c; }
    else if (hp < 5f) { r = x; g = 0f; b = c; }
    else              { r = c; g = 0f; b = x; }
    const m = l - c * 0.5f;
    return ColorRgba(toByte(r + m), toByte(g + m), toByte(b + m), 255);
}

/// Severity color for segment index of count, tuned for the active theme.
ColorRgba severitySegmentColor(size_t index, size_t count, bool dark) @safe @nogc pure nothrow
{
    const h = severityHueForSegment(index, count);
    return dark ? hslColor(h, 0.72f, 0.55f) : hslColor(h, 0.70f, 0.42f);
}

struct SeverityMeterOptions
{
    float height = 18f;
    size_t segments = 24;
    float segmentGap = 3.5f;
    bool squared = false;
    /// Keep the proportional partial fill on the boundary segment (fine-grained percentage).
    bool partialLastSegment = true;
}

/// Full-width segmented meter with position-based severity hues.
Widget SeveritySegmentedMeter(float value01, SeverityMeterOptions opts = SeverityMeterOptions.init,
    bool dark = true) @safe
{
    float pct = value01;
    if (pct != pct || pct < 0f) pct = 0f;
    if (pct > 1f) pct = 1f;
    const effH = opts.height > 2f ? opts.height : 18f;
    const cfg = opts;
    const isDark = dark;

    auto w = Container()
        .width(Length.percent(100))
        .height(effH);

    return hintCustomPaint(w, (ref DisplayList list, const ref ThemeTokens tokens,
        float x, float y, float bw, float bh) @safe
    {
        if (bw <= 0f || bh <= 0f)
            return;
        const c = tokens.colors;
        const float gap = cfg.segmentGap >= 0f ? cfg.segmentGap : 3.5f;
        size_t segCount = max(cast(size_t) 2, cfg.segments);
        const maxSegs = bw > 4f ? cast(size_t)((bw + gap) / (4f + gap)) : cast(size_t) 2;
        if (maxSegs >= 2 && segCount > maxSegs)
            segCount = maxSegs;

        const totalGaps = gap * cast(float)(segCount - 1);
        const segW = (bw - totalGaps) / cast(float) segCount;
        if (segW <= 0.5f)
            return;

        const float segR = cfg.squared ? 0f : min(5f, min(segW * 0.35f, bh * 0.38f));
        const float scaled = pct * cast(float) segCount;
        const size_t fullCount = cfg.partialLastSegment
            ? cast(size_t) floor(scaled)
            : cast(size_t)(scaled + 0.5f);
        const float frac = cfg.partialLastSegment ? (scaled - floor(scaled)) : 0f;

        foreach (i; 0 .. segCount)
        {
            const sx = x + cast(float) i * (segW + gap);
            const segColor = severitySegmentColor(i, segCount, isDark);
            if (i < fullCount)
            {
                list.fillRoundedRect(sx, y, segW, bh, segR, segColor);
            }
            else if (cfg.partialLastSegment && i == fullCount && frac > 0.01f)
            {
                list.fillRoundedRect(sx, y, segW, bh, segR, c.meterTrackBackground);
                list.strokeRect(sx, y, segW, bh, c.meterTrackBorder, 1f, segR);
                const partW = max(2f, segW * frac);
                list.clipPush(sx, y, partW, bh);
                list.fillRoundedRect(sx, y, segW, bh, segR, segColor);
                list.clipPop();
            }
            else
            {
                list.fillRoundedRect(sx, y, segW, bh, segR, c.meterTrackBackground);
                list.strokeRect(sx, y, segW, bh, c.meterTrackBorder, 1f, segR);
            }
        }
    });
}

unittest
{
    assert(severityHueForSegment(0, 24) == 130f);
    assert(severityHueForSegment(23, 24) == 0f);
    // Monotonic: further right is never less severe (higher hue = greener = less severe).
    foreach (i; 1 .. 24)
        assert(severityHueForSegment(i, 24) < severityHueForSegment(i - 1, 24));
    auto left = severitySegmentColor(0, 24, true);
    auto right = severitySegmentColor(23, 24, true);
    assert(left.g > left.r, "left segment should be green");
    assert(right.r > right.g, "right segment should be red");
}
