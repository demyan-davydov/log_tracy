//! The dashes of a dashed line (`LineStyle.dashed`): where a canvas that has no dashed lines of its own fills them. Pure, for any canvas.
module ptable.lines;

import ptable.ports : Rect;

import std.algorithm.comparison : max, min;
import std.math : floor;

/// The length of a dash and of a gap of a dashed line, in dips
enum double dashLength = 3, dashGap = 3;

/// Gives `put` the dashes of a dashed line that fills `area` along its longer side (its thickness is the shorter one). The dashes stand on a
/// grid from 0 of the coordinates (the left or the top edge of the table), not from the start of the line: the dashes of lines one under
/// the other stand one under the other; a dash cut by the ends of the line is given in part
void eachDash(Rect area, scope void delegate(Rect dash) nothrow @safe put) nothrow @safe
{
    enum period = dashLength + dashGap;
    if (area.w <= 0 || area.h <= 0)
        return;
    const across = area.w >= area.h;
    const start = across ? area.x : area.y, end = across ? area.x + area.w : area.y + area.h;
    for (double at = floor(start / period) * period; at < end; at += period)
    {
        const from = max(at, start), to = min(at + dashLength, end);
        if (to <= from)
            continue;
        put(across ? Rect(from, area.y, to - from, area.h) : Rect(area.x, from, area.w, to - from));
    }
}

@("eachDash: dashes and gaps on a grid from 0, cut at the ends; along the longer side; nothing for an empty area")
@safe unittest
{
    enum period = dashLength + dashGap;
    Rect[] dashes;
    void put(Rect r) nothrow @safe { dashes ~= r; }
    eachDash(Rect(1, 10, 2 * period, 1), &put);
    assert(dashes == [Rect(1, 10, dashLength - 1, 1), Rect(period, 10, dashLength, 1), Rect(2 * period, 10, 1, 1)],
        "from 1 to a pixel into the third dash of the grid: the first and the last cut");
    dashes = null;
    eachDash(Rect(5, 0, 2, period + dashLength), &put);
    assert(dashes == [Rect(5, 0, 2, dashLength), Rect(5, period, 2, dashLength)], "a vertical line: down");
    dashes = null;
    eachDash(Rect(0, 0, 0, 1), &put);
    assert(dashes.length == 0);
}
