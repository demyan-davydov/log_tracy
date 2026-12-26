//! A line of a text cell as runs: a run is a word, or a gap of spaces or of tabs (a tab is as wide as a space, and drawn as one), or the part
//! of one in one style: a run ends where the word, the span of its style (ptable_text/textstyle) or the line does, whichever is first. A line is
//! drawn run by run, each by a layout of its own in the font of its style, and
//! placed by the widths of the runs before it: what is drawn and what a match, a selection or the caret under the mouse is placed by are
//! the same widths, measured by the same layouts, with the kerning inside a word; and no layout is ever made of the start of a long line,
//! only of its words (the host keeps their widths). Only the runs that cross the part of the line seen are drawn. Pure: the width of a
//! piece of text comes in as a delegate. A long line keeps marks of its runs in the memo of its cell (ptable/cellmemo): a walk begins at the
//! last mark before what it looks for.
module ptable_text.runs;

import ptable_text.graphemes : graphemeAround, lastGraphemeEnd, plainBoundary;
import ptable_text.utf16 : isLowSurrogate;
import ptable.cellmemo : CellMemo, MemoRef, PlaceMark;
import ptable_text.safetext : safeGlyph;
import ptable_text.textstyle : StyledText, TextStyle;
import ptable_text.wordpick : caretAt;

/// The width of a piece of a line in the font of the cell as `style` makes it (`TextMeasurer.width`)
alias PieceWidth = double delegate(const(wchar)[] piece, TextStyle style);

/// A run of a line in its place: [`start`, `end`) of the line, its x from the start of the line and its width, its style
struct Run
{
    size_t start, end;
    double x = 0, width = 0;
    TextStyle style;
}

/// A memo marks every so many runs of a line (`CellMemo`): a walk from a mark measures at most so many runs before what it looks for
enum size_t markEvery = 64;

/// A line shorter than this, in units, is walked from its start (a few hundred runs at most): no memo is kept for it
enum size_t memoFrom = 1024;

/// The memo of a cell (`CellInput.memo`) for the walks over the runs of its line that starts at `lineStart`, `length` units long, in
/// `font` (its id, less than 256): `use`d for that line and font; null for a short line, one that ends past 2^28 units, or a cell without a
/// memo. Its marks stand where the runs begin, so they hold while the line has the same styles: other ones come with columns, and a memo,
/// made anew. `length`: of the line as `TextCell.linesOf` gave it, the same in all the walks over it; of a line cut where it is seen it is that
/// of the part, whose last run may be cut
CellMemo* lineMemo(const MemoRef memo, size_t lineStart, size_t length, uint font)
in (font < 256)
{
    enum bits = 28; // of each of the two places in the key, the font over them
    if (length < memoFrom || lineStart + length >= 1UL << bits)
        return null; // before `get`: a short line takes no place of its row in the ring
    auto m = memo.get();
    if (m is null)
        return null;
    m.use((cast(ulong) font << 2 * bits) | (cast(ulong) lineStart << bits) | length);
    return m;
}

/// The longest run, in units: a word without spaces (a dump of hex, a payload of base64) is cut into runs of it, or one layout would
/// be made of all of it
enum size_t maxRun = 256;

/// Where the run that starts at `start` of `line` ends: a run is a word (no space, no tab in it) or a gap (spaces, or tabs) or the part of
/// one in one style; either ends at `maxRun` units at most, a long word at the end of a character as it is seen (a grapheme: a letter and its
/// marks, an emoji sequence, a flag), or at the bound if its first character is longer. `span` is the span of the run before it, or one
/// before that (`StyledText.spanAt`), and becomes its own. The one rule of where a line is cut: what draws, wraps, marks, selects and hits
/// goes by it
size_t runEnd(ref const StyledText line, size_t start, ref size_t span) pure nothrow @safe
{
    if (start >= line.length)
        return start;
    while (line.spanEnd(span) <= start)
        ++span;
    return wordEnd(line.text[0 .. line.spanEnd(span)], start);
}

// Where the word or the gap that starts at `start` of `line` ends, `maxRun` units at most
private size_t wordEnd(const(wchar)[] line, size_t start) pure nothrow @safe
{
    if (start >= line.length)
        return start;
    size_t i = start;
    const c = line[start];
    if (isGap(c))
    {
        while (i < line.length && line[i] == c && i - start < maxRun)
            ++i;
        return i;
    }
    while (i < line.length && !isGap(line[i]) && i - start < maxRun)
        ++i;
    if (i - start < maxRun || i == line.length || isGap(line[i]))
        return i;
    // a grapheme surely ends between two plain neighbours (hex, base64, Han, most letters): the walk over the graphemes of the run is
    // spared, it would be on every walk over a line of such words
    if (plainBoundary(line[i - 1], line[i]))
        return i;
    const cut = lastGraphemeEnd(line[start .. $], maxRun);
    if (cut > 0)
        return start + cut;
    return isLowSurrogate(line[i]) ? i + 1 : i; // one character longer than a run: at the bound, not inside a pair
}

private bool isGap(wchar c) pure nothrow @nogc @safe
{
    return c == ' ' || c == '\t';
}

/// The x of the place `at` of `line` from the start of the line: the widths of the runs before it, and of the part of its own run before it.
/// With a `memo` (`use`d for this line), from the last mark before it. With a `bound`, a place past it is not walked up to: the x of the
/// first run past the bound is given (more than `bound`)
double xAt(const StyledText line, size_t at, scope PieceWidth width, CellMemo* memo = null, double bound = double.infinity)
{
    auto w = fromPlace(line, memo, at);
    while (w.start < at)
    {
        if (w.x > bound)
            return w.x;
        const end = runEnd(line, w.start, w.span);
        const style = line.styleOf(w.span);
        if (end > at)
            return w.x + measure(line.text[w.start .. at], style, width);
        step(w, end, measure(line.text[w.start .. end], style, width), memo);
    }
    return w.x;
}

/// The width of `line` as it is drawn: the sum of the widths of its runs (a tab as a space, each word as its own layout makes it)
double lineWidth(const StyledText line, scope PieceWidth width)
{
    return lineWidth(line, line.spanAt(0), width);
}

/// ditto; `span`: the span of its start, or one before it (`StyledText.spanAt`): a wrap, which asks of each word and gap, knows it
double lineWidth(const StyledText line, size_t span, scope PieceWidth width)
{
    double x = 0;
    for (size_t at = 0; at < line.length;)
    {
        const end = runEnd(line, at, span);
        x += measure(line.text[at .. end], line.styleOf(span), width);
        at = end;
    }
    return x;
}

/// Calls `visit` for each run of `line` that crosses [`left`, `right`) (from the start of the line), in order; the runs
/// past `right` are not measured. With a `memo` (`use`d for this line), from the last mark left of `left`
void eachRun(const StyledText line, double left, double right, scope PieceWidth width, scope void delegate(ref const Run run) visit,
    CellMemo* memo = null)
{
    for (auto w = fromX(line, memo, left); w.start < line.length && w.x < right;)
    {
        const end = runEnd(line, w.start, w.span);
        const style = line.styleOf(w.span);
        const rw = measure(line.text[w.start .. end], style, width);
        if (w.x + rw > left)
        {
            const run = Run(w.start, end, w.x, rw, style);
            visit(run);
        }
        step(w, end, rw, memo);
    }
}

/// The place of `line` nearest to `dx` from its start, between two characters as they are seen (graphemes: what is selected and copied has no
/// half of an emoji): right of the middle of one is after it. With a `memo` (`use`d for this
/// line), from the last mark left of `dx`
size_t placeAt(const StyledText line, double dx, scope PieceWidth width, CellMemo* memo = null)
{
    if (dx <= 0)
        return 0;
    for (auto w = fromX(line, memo, dx); w.start < line.length;)
    {
        const start = w.start, end = runEnd(line, start, w.span);
        const style = line.styleOf(w.span);
        double widthTo(size_t at) { return measure(line.text[start .. at], style, width); }
        const rw = widthTo(end);
        if (dx < w.x + rw)
        {
            const at = start + caretAt(dx - w.x, end - start, (size_t n) => widthTo(start + n));
            const around = graphemeAround(line.text, start, end, at);
            if (around[0] == around[1])
                return at;
            const middle = (widthTo(around[0]) + widthTo(around[1])) / 2;
            return dx - w.x < middle ? around[0] : around[1];
        }
        step(w, end, rw, memo);
    }
    return line.length;
}

/// A run (or a piece of one) as it is drawn and measured: a gap of tabs as as many spaces. A tab is drawn as a space: a text engine
/// would lay it out to the next stop of its own layout, a run's, not the line's
const(wchar)[] drawnRun(const(wchar)[] run) pure nothrow @nogc @safe
{
    static immutable wchar[maxRun] spaces = ' ';
    return run.length && run[0] == '\t' ? spaces[0 .. run.length] : run;
}

/// A glyph as it is drawn (`drawnRun`): a tab as a space, a unit the host does not hand to its engine (`safeText`) as its replacement.
/// A host that cleans what it draws and measures (Sciter's) makes the same of it; the rule is here for the measurers that do not (the
/// tests', a host that is told nothing), so that the width of a glyph is the one of what is drawn whatever the host
dchar drawnGlyph(dchar glyph) pure nothrow @nogc @safe
{
    return glyph == '\t' ? ' ' : safeGlyph(glyph);
}

// The width of a piece of a run as it is drawn
private double measure(const(wchar)[] piece, TextStyle style, scope PieceWidth width)
{
    return width(drawnRun(piece), style);
}

// Where a walk over the runs of a line stands: the start of a run, its x, how many runs are before it, the span of its style or one before it
private struct Walk
{
    size_t start;
    double x = 0;
    size_t run;
    size_t span;
}

// The walk past the run that ends at `end`, `runWidth` wide; the start of every `markEvery`th run not marked yet is marked (the marks
// of a memo are those of runs `markEvery`, 2 `markEvery`... in order: a walk begins at one of them, or at the start)
private void step(ref Walk w, size_t end, double runWidth, CellMemo* memo)
{
    w.x += runWidth;
    w.start = end;
    w.run++;
    if (memo !is null && w.run % markEvery == 0 && w.run / markEvery == memo.marks.length + 1)
        memo.put(PlaceMark(w.start, w.x));
}

// The walk from the last mark at or before the place `at`; from the start without one
private Walk fromPlace(ref const StyledText line, const(CellMemo)* memo, size_t at)
{
    return walkFrom(line, memo, memo is null ? 0 : lastMark(memo.marks, (ref const PlaceMark m) => m.at <= at));
}

// The walk from the last mark at or left of `x`; from the start without one
private Walk fromX(ref const StyledText line, const(CellMemo)* memo, double x)
{
    return walkFrom(line, memo, memo is null ? 0 : lastMark(memo.marks, (ref const PlaceMark m) => m.x <= x));
}

// The walk from the `k`th mark, from the start for 0
private Walk walkFrom(ref const StyledText line, const(CellMemo)* memo, size_t k)
{
    if (k == 0)
        return Walk(0, 0, 0, line.spanAt(0));
    const mark = memo.marks[k - 1];
    return Walk(mark.at, mark.x, k * markEvery, line.spanAt(mark.at));
}

// How many marks are before or at what is looked for (`before` holds for a first part of them): a binary search
private size_t lastMark(const(PlaceMark)[] marks, scope bool delegate(ref const PlaceMark) before)
{
    size_t lo = 0, hi = marks.length;
    while (lo < hi)
    {
        const mid = (lo + hi) / 2;
        if (before(marks[mid]))
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

version (unittest)
{
    // Ten a unit, and the widths asked of it (what was measured)
    private final class Ruler
    {
        size_t longest;
        size_t asked;

        double width(const(wchar)[] piece, TextStyle)
        {
            ++asked;
            if (piece.length > longest)
                longest = piece.length;
            return piece.length * 10.0;
        }
    }

    // The end of a run of a text in the usual style
    private size_t runEnd(const(wchar)[] line, size_t start)
    {
        const text = StyledText(line);
        size_t span;
        return .runEnd(text, start, span);
    }
}

@("runEnd: a run is a word or a gap of spaces or of tabs, apart")
unittest
{
    const line = "ab  cd e"w;
    size_t[] ends;
    for (size_t at = 0; at < line.length; at = runEnd(line, at))
        ends ~= runEnd(line, at);
    assert(ends == [2, 4, 6, 7, 8], "ab, two spaces, cd, a space, e");
    assert(runEnd("   "w, 0) == 3, "spaces only");
    assert(runEnd(""w, 0) == 0);
    assert(runEnd("a\t\tb"w, 1) == 3, "two tabs, one gap");
    assert(runEnd("a \tb"w, 1) == 2 && runEnd("a \tb"w, 2) == 3, "a space and a tab: two gaps");
}

@("runEnd: a word or a gap longer than `maxRun` is cut into runs of `maxRun` at most")
unittest
{
    import std.array : replicate;

    const word = "x"w.replicate(3 * maxRun);
    assert(runEnd(word, 0) == maxRun && runEnd(word, maxRun) == 2 * maxRun);
    const gap = " "w.replicate(maxRun + 3);
    assert(runEnd(gap, 0) == maxRun && runEnd(gap, maxRun) == maxRun + 3);
}

@("runEnd: a long word is cut between two characters: not inside a surrogate pair, not before a combining mark, a variation selector or a skin tone, not inside an emoji sequence, a script's cluster or a flag")
unittest
{
    import std.array : replicate;

    const head = "x"w.replicate(maxRun - 1);
    assert(runEnd(head ~ "\U0001F600"w ~ "y"w, 0) == maxRun - 1, "the pair that crosses the cut goes to the next run");
    assert(runEnd(head ~ "e\u0301"w ~ "y"w, 0) == maxRun - 1, "e and its accent stay together");
    assert(runEnd(head ~ "\u2764\uFE0F"w ~ "y"w, 0) == maxRun - 1, "a heart and its selector");
    assert(runEnd("x"w.replicate(maxRun - 2) ~ "\U0001F44D\U0001F3FD"w, 0) == maxRun - 2, "a thumb and its tone");
    assert(runEnd("x"w.replicate(maxRun - 2) ~ "\U0001F468\u200D\U0001F469"w, 0) == maxRun - 2, "an emoji joined to another stays whole");
    assert(runEnd(head ~ "\u0E01\u0E31"w ~ "y"w, 0) == maxRun - 1, "a Thai letter and its vowel sign");
    assert(runEnd(head ~ "\u0915\u094D"w ~ "y"w, 0) == maxRun - 1, "a Devanagari letter and its virama");
    assert(runEnd("x"w.replicate(maxRun - 3) ~ "\U0001F1E9\U0001F1EA"w, 0) == maxRun - 3, "a flag, two regional indicators");
    assert(runEnd("\u4E2D"w.replicate(3 * maxRun), 0) == maxRun, "Han: a grapheme each, cut at the bound");
    assert(runEnd("\u0E01"w.replicate(maxRun) ~ "\u0E33"w, 0) == maxRun - 1, "Thai SARA AM stays with its letter");
    assert(runEnd("\uAC00"w.replicate(maxRun - 1) ~ "\u1100\u1161"w, 0) == maxRun - 1, "a syllable of jamo not split");
    const marks = "\u0301"w.replicate(3 * maxRun);
    assert(runEnd(marks, 0) == maxRun, "marks only: cut at the bound all the same");
}

@("drawnGlyph: a tab is a space, a unit the host does not hand to its engine is its replacement, the rest is itself")
unittest
{
    assert(drawnGlyph('\t') == ' ');
    assert(drawnGlyph('\0') == 0x2400 && drawnGlyph('\v') == 0x240B && drawnGlyph(0x85) == 0xFFFD);
    assert(drawnGlyph(0xD83D) == 0xFFFD && drawnGlyph(0xDE00) == 0xFFFD, "a lone surrogate as safeText makes it");
    assert(drawnGlyph('\n') == '\n' && drawnGlyph('a') == 'a' && drawnGlyph(0x1F600) == 0x1F600);
}

@("drawnRun: a tab is as wide as a space: placed, measured and walked so, whatever the measurer makes of a tab")
unittest
{
    // a tab as a text engine lays it out, to the next stop of eight: never asked for
    double width(const(wchar)[] piece, TextStyle)
    {
        double w = 0;
        foreach (c; piece)
            w += c == '\t' ? 80 : 10;
        return w;
    }

    const line = StyledText("a\t\tb"w);
    assert(xAt(line, 3, &width) == 30 && xAt(line, 2, &width) == 20);
    assert(placeAt(line, 24, &width) == 2 && placeAt(line, 31, &width) == 3);
    double[] xs;
    eachRun(line, 0, 100, &width, (ref const Run run) { xs ~= run.x; });
    assert(xs == [0, 10, 30]);
}

@("xAt: the widths of the runs before a place and the part of its run before it")
unittest
{
    auto ruler = new Ruler;
    const line = StyledText("ab  cd e"w);
    assert(xAt(line, 0, &ruler.width) == 0);
    assert(xAt(line, 5, &ruler.width) == 50, "\"ab  \" then \"c\"");
    assert(xAt(line, 8, &ruler.width) == 80, "the end");
}

@("xAt: a place far into a long line measures its words, never the start of the line")
unittest
{
    import std.array : replicate;

    auto ruler = new Ruler;
    const line = StyledText("word "w.replicate(12_000)); // 60 000 units
    assert(xAt(line, 59_002, &ruler.width) == 590_020);
    assert(ruler.longest <= 5, "a run at most");
}

@("eachRun: the runs that cross the part seen, with their x; those past it are not measured")
unittest
{
    auto ruler = new Ruler;
    const line = StyledText("ab cd ef gh"w); // runs of 20, 10, 20, 10, 20, 10, 20
    size_t[] starts;
    double[] xs;
    eachRun(line, 35, 65, &ruler.width, (ref const Run run) { starts ~= run.start; xs ~= run.x; });
    assert(starts == [3, 5, 6] && xs == [30, 50, 60], "\"cd\", \" \", \"ef\"");
    assert(ruler.asked == 5, "the two runs before, the three seen; not the last one");
}

@("placeAt: the run under the point, then the place in it nearest to the point; the ends outside the line")
unittest
{
    auto ruler = new Ruler;
    const line = StyledText("ab cd"w);
    assert(placeAt(line, 34, &ruler.width) == 3, "left of the middle of the c: before it");
    assert(placeAt(line, 36, &ruler.width) == 4, "right of it: after it");
    assert(placeAt(line, -5, &ruler.width) == 0 && placeAt(line, 500, &ruler.width) == 5);
}

@("placeAt: never inside a character as it is seen: a pair, a letter and its mark, an emoji sequence; the nearer end of it")
unittest
{
    // a glyph of ten for a plain letter, twenty for a pair, none for a mark or a joiner; a half of a pair is twelve, as its replacement
    double width(const(wchar)[] piece, TextStyle)
    {
        import ptable_text.utf16 : decodeUtf16;

        double w = 0;
        for (size_t at = 0; at < piece.length;)
        {
            const c = decodeUtf16(piece, at);
            w += c > 0xFFFF ? 20 : c == 0xFFFD ? 12 : c == 0x301 || c == 0x200D ? 0 : 10;
        }
        return w;
    }

    size_t[] places(const(wchar)[] line)
    {
        import std.algorithm.iteration : uniq;
        import std.array : array;

        size_t[] all;
        foreach (x; 0 .. 100)
            all ~= placeAt(StyledText(line), x + 0.5, &width);
        return all.uniq.array;
    }

    assert(places("ab\U0001F600cd"w) == [0, 1, 2, 4, 5, 6]);
    assert(placeAt(StyledText("ab\U0001F600cd"w), 29, &width) == 2 && placeAt(StyledText("ab\U0001F600cd"w), 31, &width) == 4, "by the middle of the whole of it");
    assert(places("e\u0301x"w) == [0, 2, 3]);
    assert(places("a\U0001F468\u200D\U0001F469b"w) == [0, 1, 6, 7], "a couple is one");
    const wchar[] broken = ['a', cast(wchar) 0xD83D, 'b', cast(wchar) 0xD83D, cast(wchar) 0xDE00];
    assert(places(broken) == [0, 1, 2, 3, 5], "text that is not valid: still no half of a pair");
}

version (unittest)
{
    import ptable.memory : mallocAllocator;

    // A long line of 6000 words and their gaps (\"word \" at ten a unit): 12 000 runs, 300 000 wide
    private StyledText longLine()
    {
        import std.array : replicate;

        return StyledText("word "w.replicate(6000));
    }

    private void walkAll(const StyledText line, Ruler ruler, CellMemo* memo, double right = double.infinity)
    {
        eachRun(line, 0, right, &ruler.width, (ref const Run run) {}, memo);
    }
}

@("lineMemo: the marks are of one line in one font, all of it: another start, length or font finds none; a short line has no memo")
unittest
{
    import ptable.memory : mallocAllocator;

    auto memo = CellMemo(mallocAllocator());
    const of = MemoRef(&memo);
    bool kept(size_t start, size_t length, uint font) // whether a mark made for the line of 5000 units from 100 in the font 2 is there
    {
        lineMemo(of, 100, 5000, 2).put(PlaceMark(300, 1));
        const there = lineMemo(of, start, length, font).marks.length > 0;
        memo.use(0);
        return there;
    }

    assert(kept(100, 5000, 2));
    assert(!kept(101, 5000, 2) && !kept(100, 8192, 2) && !kept(100, 5000, 3));
    assert(lineMemo(of, 0, memoFrom - 1, 2) is null && lineMemo(MemoRef.init, 0, 5000, 2) is null);
}

@("eachRun: with a memo, a frame at the right end of a long line measures the runs seen and at most `markEvery` before them")
unittest
{
    auto ruler = new Ruler;
    auto memo = CellMemo(mallocAllocator());
    const line = longLine();
    size_t[] first, second;
    eachRun(line, 299_000, 300_000, &ruler.width, (ref const Run run) { first ~= run.start; }, &memo);
    ruler.asked = 0;
    eachRun(line, 299_000, 300_000, &ruler.width, (ref const Run run) { second ~= run.start; }, &memo);
    assert(second == first && first.length == 40, "20 words and their gaps");
    assert(ruler.asked <= markEvery + 40, "summed from the start again");
}

@("xAt: with the marks of a memo, it, placeAt and eachRun answer as from the start, measuring at most `markEvery` runs before")
unittest
{
    auto ruler = new Ruler;
    auto memo = CellMemo(mallocAllocator());
    const line = longLine();
    walkAll(line, ruler, &memo);
    assert(memo.marks.length > 0);
    foreach (at; [0, 3, 5, 63 * 5, 64 * 5, 64 * 5 + 2, 64 * 5 * 7 - 1, 29_998, 30_000])
    {
        const plain = xAt(line, at, &ruler.width);
        ruler.asked = 0;
        assert(xAt(line, at, &ruler.width, &memo) == plain);
        assert(ruler.asked <= markEvery + 1);
    }
    foreach (dx; [-5.0, 0, 24, 26, 3_199, 3_200, 3_226, 299_990, 400_000])
    {
        const plain = placeAt(line, dx, &ruler.width);
        ruler.asked = 0;
        assert(placeAt(line, dx, &ruler.width, &memo) == plain);
        assert(ruler.asked <= markEvery + 10);
    }
    foreach (left; [0.0, 3_190, 3_200, 150_013])
    {
        size_t[] plain, marked;
        double[] plainX, markedX;
        eachRun(line, left, left + 500, &ruler.width, (ref const Run run) { plain ~= run.start; plainX ~= run.x; });
        eachRun(line, left, left + 500, &ruler.width, (ref const Run run) { marked ~= run.start; markedX ~= run.x; }, &memo);
        assert(marked == plain && markedX == plainX);
    }
}

@("eachRun: the marks of a memo go as far as a walk went, and a walk further only adds to them")
unittest
{
    auto ruler = new Ruler;
    auto memo = CellMemo(mallocAllocator());
    const line = longLine();
    walkAll(line, ruler, &memo, 150_000); // half: 3000 words and their gaps, 6000 runs
    const half = memo.marks.dup;
    assert(half.length >= 6000 / markEvery - 1 && half.length <= 6000 / markEvery + 1);
    ruler.asked = 0;
    eachRun(line, 299_000, 300_000, &ruler.width, (ref const Run run) {}, &memo); // a frame at the right end
    assert(memo.marks.length >= 12_000 / markEvery - 1 && memo.marks[0 .. half.length] == half);
    assert(ruler.asked <= 6000 + markEvery, "the first half measured again");
}

@("eachRun: a line of fewer than `markEvery` runs has no marks")
unittest
{
    auto ruler = new Ruler;
    auto memo = CellMemo(mallocAllocator());
    import std.array : replicate;

    walkAll(StyledText("word "w.replicate(markEvery / 2 - 1)), ruler, &memo); // a word and a gap each
    assert(memo.marks.length == 0);
}

@("xAt: with a bound, a place past it measures the runs up to the bound only, and is past it")
unittest
{
    auto ruler = new Ruler;
    const line = longLine(); // runs of 40 and 10
    assert(xAt(line, 59_000, &ruler.width, null, 1000) > 1000);
    assert(ruler.asked <= 1000 / 40 * 2 + 2, "walked past the bound");
    ruler.asked = 0;
    assert(xAt(line, 52, &ruler.width, null, 1000) == xAt(line, 52, &ruler.width), "a place before the bound as without one");
}

version (unittest)
{
    import ptable_text.textstyle : Emphasis, StyleSpan;

    private enum bold = TextStyle(1, Emphasis.bold), colored = TextStyle(2), usual = TextStyle.init;

    // A bold glyph is wider, and the width of each piece is rounded up, as a text engine does: the width of a run is not that of its parts
    private double uneven(const(wchar)[] piece, TextStyle style)
    {
        import std.math : ceil;

        return ceil(piece.length * (style.has(Emphasis.bold) ? 7.3 : 6.4));
    }
}

@("runEnd: a run ends where its word, its style or the line does, whichever is first; a style that goes over words cuts none of them")
unittest
{
    const line = StyledText("ab=cd ef gh"w, [StyleSpan(2, bold), StyleSpan(3, usual), StyleSpan(8, colored), StyleSpan(11, usual)]);
    size_t[] ends;
    TextStyle[] styles;
    size_t span;
    for (size_t at = 0; at < line.length; at = ends[$ - 1])
    {
        ends ~= runEnd(line, at, span);
        styles ~= line.styleOf(span);
    }
    assert(ends == [2, 3, 5, 6, 8, 9, 11], "ab, =, cd, a space, ef, a space, gh");
    assert(styles == [bold, usual, colored, colored, colored, usual, usual]);
}

@("eachRun: a run is measured in its own style and stands at the end of the one before it; xAt and placeAt go by the same places")
unittest
{
    import std.functional : toDelegate;

    auto width = toDelegate(&uneven);
    const line = StyledText("ab=cd ef gh"w, [StyleSpan(2, bold), StyleSpan(3, usual), StyleSpan(8, colored), StyleSpan(11, bold)]);
    Run[] runs;
    eachRun(line, 0, double.infinity, width, (ref const Run run) { runs ~= run; });
    double x = 0;
    foreach (run; runs)
    {
        assert(run.x == x && run.width == uneven(line.text[run.start .. run.end], run.style), "not where the one before it ends");
        assert(xAt(line, run.start, width) == x);
        assert(placeAt(line, x + 0.1, width) == run.start);
        foreach (at; run.start + 1 .. run.end)
            assert(xAt(line, at, width) == x + uneven(line.text[run.start .. at], run.style), "a place inside a run");
        x += run.width;
    }
    assert(runs[$ - 1].end == line.length && lineWidth(line, width) == x);
    assert(runs[0].style == bold && runs[$ - 1].style == bold && runs[1].style == usual);
}

@("eachRun: the marks of a memo hold for a line of many styles: a walk from any of them is the walk from the start")
unittest
{
    import std.functional : toDelegate;

    auto width = toDelegate(&uneven);
    wchar[] text;
    StyleSpan[] spans;
    foreach (i; 0 .. 2000)
    {
        text ~= "key=12 "w;
        spans ~= [StyleSpan(cast(uint)(text.length - 4), bold), StyleSpan(cast(uint)(text.length - 3), usual),
            StyleSpan(cast(uint)(text.length - 1), colored), StyleSpan(cast(uint) text.length, usual)];
    }
    const line = StyledText(text, spans);
    auto memo = CellMemo(mallocAllocator());
    eachRun(line, 0, double.infinity, width, (ref const Run run) {}, &memo);
    assert(memo.marks.length > 100);
    foreach (at; [0, 5, 3500, 7001, 13_998, 14_000])
        assert(xAt(line, at, width, &memo) == xAt(line, at, width));
    foreach (dx; [3.0, 20_000, 50_001.5, 80_000])
    {
        assert(placeAt(line, dx, width, &memo) == placeAt(line, dx, width));
        Run[] plain, marked;
        eachRun(line, dx, dx + 300, width, (ref const Run run) { plain ~= run; });
        eachRun(line, dx, dx + 300, width, (ref const Run run) { marked ~= run; }, &memo);
        assert(plain == marked && plain.length > 0);
    }
}
