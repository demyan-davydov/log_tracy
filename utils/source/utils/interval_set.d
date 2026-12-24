//! IntervalSet: a set of numbers kept as disjoint intervals, adjacent ones joined; the same made of intervals that come
//! in order, with no set (addJoined); and the text of such a set (`[1200, 1211), 1300`: an interval [from, to), to excluded) both ways. Made for record numbers: what a
//! search finds or what is asked for comes in runs, and a run is written as one interval.
module utils.interval_set;

import std.container.rbtree : RedBlackTree;

//! The numbers first to last, both included
struct Interval
{
    size_t first;
    size_t last;

    //! @returns how many numbers it has (0 for the whole range of size_t, which doesn't fit)
    size_t length() const pure nothrow @nogc @safe
    {
        return last - first + 1;
    }
}

//! Thrown by IntervalSet.parse for a text that is not a list of numbers and intervals; its
//! message says what is wrong, for whoever wrote the text (a model, not the user)
class IntervalTextException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! @brief A set of numbers, as disjoint intervals in ascending order. Adding a number or an
//! interval joins it with those it overlaps or touches, so the intervals of a set are
//! always the fewest that hold its numbers.
struct IntervalSet
{
    // Ordered by their first number; disjoint and not adjacent, so also by their last one
    private alias Tree = RedBlackTree!(Interval, "a.first < b.first");
    private Tree _intervals;
    private size_t _count;

    // The tree is a class: a copy would share it, and adding to one would change both
    @disable this(this);

    //! @returns a copy of the set, apart from it
    IntervalSet dup() const
    {
        IntervalSet copy;
        copy.add(this);
        return copy;
    }

    //! @brief Adds the number `n`
    void add(size_t n)
    {
        add(n, n);
    }

    //! @brief Adds the numbers `first` to `last`, both included (first <= last)
    void add(size_t first, size_t last)
    {
        import std.algorithm.comparison : max, min;

        assert(first <= last);
        if (_intervals is null)
            _intervals = new Tree;
        // The intervals it joins: those that start at or before the number after `last` and
        // end at or after the number before `first`, the edges of size_t kept
        if (!_intervals.empty && first >= _intervals.back.first)
            return addAtEnd(first, last);
        if (!_intervals.empty && first < _intervals.front.first && addAtFront(first, last))
            return;
        const after = last == size_t.max ? last : last + 1;
        const before = first == 0 ? 0 : first - 1;
        Interval[] joined;
        foreach (i; _intervals.equalRange(Interval(after)))
            joined ~= i;
        for (auto r = _intervals.lowerBound(Interval(after)); !r.empty && r.back.last >= before; r.popBack())
            joined ~= r.back;
        auto merged = Interval(first, last);
        foreach (i; joined)
        {
            merged = Interval(min(merged.first, i.first), max(merged.last, i.last));
            _intervals.removeKey(i);
            _count -= i.length;
        }
        _intervals.insert(merged);
        _count += merged.length;
    }

    // Adds numbers that start at or after the last interval: they can join only it, since
    // those before it end before it starts. The common case: numbers found in ascending order,
    // each widening the last interval in place: the tree is ordered by `first`, which stays
    private void addAtEnd(size_t first, size_t last)
    {
        const back = _intervals.back;
        if (back.last != size_t.max && first > back.last + 1)
        {
            _intervals.insert(Interval(first, last));
            _count += Interval(first, last).length;
            return;
        }
        if (last <= back.last)
            return; // inside it
        _count += last - back.last;
        _intervals.back.last = last; // in its node: no node made, none dropped
    }

    // Adds numbers that start before the first interval, if they can join only it (or none):
    // numbers found in descending order, each widening the first interval in place, its
    // smaller `first` keeping it the first of the tree. False if they reach past its end,
    // where they may join others: the general path
    private bool addAtFront(size_t first, size_t last)
    {
        const front = _intervals.front; // front.first > first >= 0
        if (last < front.first - 1)
        {
            _intervals.insert(Interval(first, last));
            _count += Interval(first, last).length;
            return true;
        }
        if (last > front.last)
            return false;
        _count += front.first - first;
        _intervals.front.first = first; // in its node: no node made, none dropped
        return true;
    }

    //! @brief Adds every number of `other`
    void add(ref const IntervalSet other)
    {
        foreach (i; other.byInterval)
            add(i.first, i.last);
    }

    //! @returns the numbers of the set not below `first`, a set of their own
    IntervalSet from(size_t first) const
    {
        IntervalSet kept;
        foreach (interval; byInterval)
            if (interval.last >= first)
                kept.add(interval.first < first ? first : interval.first, interval.last);
        return kept;
    }

    //! @returns the intervals in ascending order, as a range over the set: valid until it changes
    auto byInterval() const
    {
        return _intervals is null ? Tree.Range.init : (cast(Tree) _intervals)[];
    }

    //! @returns true if the set has `n`
    bool contains(size_t n) const
    {
        if (_intervals is null)
            return false;
        auto tree = cast(Tree) _intervals; // its searches are not const; they change nothing
        if (!tree.equalRange(Interval(n)).empty)
            return true;
        auto before = tree.lowerBound(Interval(n));
        return !before.empty && before.back.last >= n;
    }

    //! @returns true if the set has no numbers
    bool empty() const
    {
        return intervalCount == 0;
    }

    //! @returns how many intervals the set has
    size_t intervalCount() const
    {
        return _intervals is null ? 0 : _intervals.length;
    }

    //! @returns how many numbers the set has (wraps for the whole range of size_t)
    size_t count() const
    {
        return _count;
    }

    //! @returns the intervals, in ascending order
    Interval[] intervals() const
    {
        import std.array : array;

        return _intervals is null ? null : (cast(Tree) _intervals)[].array;
    }

    //! @returns the set as text: intervals `[from, to)` (to excluded) and single numbers,
    //!   ascending, separated by ", " (`[1200, 1211), 1300`); empty for an empty set
    string toString() const
    {
        return intervalsText(byInterval);
    }

    //! @brief Reads a set from text: numbers and intervals `[from, to)` (to excluded) separated by
    //! commas, spaces around them ignored; an empty interval `[5, 5)` adds no number. Also takes
    //! a `#` before a number, as a model may copy it from a text of records. They may overlap and
    //! come in any order.
    //! @throws IntervalTextException if the text is anything else (a range with a dash or both
    //!   ends in, `[a, b]`, told in [from, to); a list in brackets, `[a, b, c]`), an interval is
    //!   reversed or a number doesn't fit
    static IntervalSet parse(const(char)[] text)
    {
        import std.format : format;
        import std.string : indexOf, indexOfAny, strip;

        IntervalSet set;
        auto rest = text.strip;
        while (rest.length)
        {
            const(char)[] item;
            if (rest[0] == '[')
            {
                const end = rest.indexOfAny(")]");
                if (end < 0)
                    throw new IntervalTextException(format!"the interval in \"%s\" has no end: write [from, to), to excluded, like %s"(
                        text, example));
                item = rest[0 .. end + 1];
                rest = rest[end + 1 .. $].strip;
            }
            else
            {
                const comma = rest.indexOf(',');
                item = (comma < 0 ? rest : rest[0 .. comma]).strip;
                rest = comma < 0 ? null : rest[comma .. $];
            }
            addItem(set, item, text);
            if (rest.length == 0)
                break;
            if (rest[0] != ',')
                throw new IntervalTextException(format!"no comma after \"%s\" in \"%s\": separate numbers and intervals by commas, like %s"(
                    item, text, example));
            rest = rest[1 .. $].strip;
            if (rest.length == 0)
                throw new IntervalTextException(format!"an empty item at the end of \"%s\": write numbers or intervals [from, to) separated by commas, like %s"(
                    text, example));
        }
        return set;
    }

    // How the text of a set is written, told in a refusal
    private enum example = "[1200, 1211), 1300";

    // Adds the number or the interval `item` of `text` to `set`
    private static void addItem(ref IntervalSet set, const(char)[] item, const(char)[] text)
    {
        import std.algorithm.searching : canFind;
        import std.array : replace;
        import std.format : format;
        import std.string : indexOf;

        if (item.length == 0)
            throw new IntervalTextException(format!"an empty item in \"%s\": write numbers or intervals [from, to) separated by commas, like %s"(
                text, example));
        if (item[0] == '[')
        {
            const inner = item[1 .. $ - 1];
            const comma = inner.indexOf(',');
            if (comma >= 0 && inner[comma + 1 .. $].canFind(','))
                throw new IntervalTextException(format!"\"%s\" is a list, not an interval: write numbers without brackets and an interval as [from, to), like 1300, 1310, [1200, 1211)"(
                    item));
            if (comma < 0)
                throw new IntervalTextException(format!"\"%s\" is not an interval [from, to): write one number without brackets, like 1300, an interval like [1200, 1211)"(
                    item));
            const from = numberOf(inner[0 .. comma], item), to = numberOf(inner[comma + 1 .. $], item);
            if (item[$ - 1] == ']')
                throw new IntervalTextException(format!"\"%s\" takes in its end: write [from, to), to excluded: %s"(item,
                    halfOpenText(from, to)));
            if (to < from)
                throw new IntervalTextException(format!"the interval \"%s\" is reversed: write it as [%s, %s)"(item, to, from));
            if (from < to)
                set.add(from, to - 1);
            return;
        }
        const dashed = item.replace("–", "-");
        const dash = dashed.indexOf('-');
        if (dash >= 0)
        {
            string hint = "[from, to), to excluded, like [1200, 1211)";
            try
                hint = halfOpenText(numberOf(dashed[0 .. dash], item), numberOf(dashed[dash + 1 .. $], item));
            catch (IntervalTextException)
            {
            }
            throw new IntervalTextException(format!"\"%s\" is a range with a dash: write it as %s"(item, hint));
        }
        set.add(numberOf(item, item));
    }

    // `[first, last + 1)`: the numbers between two ends, both in, as an interval [from, to), for a
    // refusal; ends given reversed in order
    private static string halfOpenText(size_t a, size_t b)
    {
        import std.format : format;

        return a <= b ? format!"[%s, %s)"(a, endText(b)) : format!"[%s, %s)"(b, endText(a));
    }

    private static size_t numberOf(const(char)[] text, const(char)[] item)
    {
        import std.ascii : isDigit;
        import std.algorithm.searching : all;
        import std.conv : ConvOverflowException, to;
        import std.format : format;
        import std.string : strip;

        auto digits = text.strip;
        if (digits.length && digits[0] == '#')
            digits = digits[1 .. $];
        if (digits.length == 0 || !digits.all!isDigit)
            throw new IntervalTextException(format!"\"%s\" is not a number or an interval [from, to)"(item));
        try
            return digits.to!size_t;
        catch (ConvOverflowException)
            throw new IntervalTextException(format!"the number %s is too large"(digits));
    }
}

//! @brief Adds `next` to `joined`, intervals ascending, disjoint and not adjacent: joined with the last one if it
//! overlaps or touches it. Of intervals in the order of their first numbers it makes the fewest that hold them all, with no
//! set of them (IntervalSet)
//! @param next - begins no earlier than the last one added
void addJoined(ref Interval[] joined, Interval next) pure nothrow @safe
{
    assert(joined.length == 0 || next.first >= joined[$ - 1].first, "in the order of their first numbers");
    if (joined.length == 0 || (joined[$ - 1].last != size_t.max && next.first > joined[$ - 1].last + 1))
        joined ~= next;
    else if (next.last > joined[$ - 1].last)
        joined[$ - 1].last = next.last;
}

@("addJoined: overlapping, nested and adjacent intervals become one, up to the last number too; one apart is kept apart")
unittest
{
    Interval[] joined;
    foreach (next; [Interval(1, 5), Interval(2, 3), Interval(4, 6), Interval(7, 7), Interval(9, 9)])
        joined.addJoined(next);
    assert(joined == [Interval(1, 7), Interval(9, 9)]);
    foreach (next; [Interval(20, size_t.max), Interval(30, 40), Interval(size_t.max, size_t.max)])
        joined.addJoined(next);
    assert(joined == [Interval(1, 7), Interval(9, 9), Interval(20, size_t.max)]);
}

// The number after `last`, as text: past size_t at its end
private string endText(size_t last)
{
    import std.conv : to;

    static assert(size_t.sizeof == 8);
    return last == size_t.max ? "18446744073709551616" : (last + 1).to!string;
}

//! @returns intervals as IntervalSet.toString writes them, `[1200, 1211), 1300`: for those kept
//!   apart from a set (Interval[])
string intervalsText(R)(R intervals)
{
    import std.array : appender;
    import std.format : formattedWrite;

    auto text = appender!string;
    foreach (i; intervals)
    {
        if (text.data.length)
            text ~= ", ";
        if (i.first == i.last)
            text.formattedWrite("%s", i.first);
        else
            text.formattedWrite("[%s, %s)", i.first, endText(i.last));
    }
    return text.data;
}

@("IntervalSet: numbers and intervals are kept as the fewest intervals, ascending")
unittest
{
    IntervalSet set;
    assert(set.empty && set.intervalCount == 0 && set.count == 0 && set.toString == "");
    set.add(1300);
    set.add(1200, 1210);
    set.add(5);
    assert(set.intervals == [Interval(5, 5), Interval(1200, 1210), Interval(1300, 1300)]);
    assert(set.count == 13 && set.intervalCount == 3 && !set.empty);
    assert(set.toString == "5, [1200, 1211), 1300");
    assert(intervalsText(set.intervals) == "5, [1200, 1211), 1300", "kept apart from the set");
}

@("IntervalSet: an added interval joins those it overlaps or touches")
unittest
{
    IntervalSet set;
    set.add(10, 20);
    set.add(30, 40);
    set.add(50, 60);
    set.add(21); // touches 10-20 only
    assert(set.intervals == [Interval(10, 21), Interval(30, 40), Interval(50, 60)]);
    set.add(22, 29); // touches both sides: one interval
    assert(set.intervals == [Interval(10, 40), Interval(50, 60)]);
    set.add(5, 70); // covers everything
    assert(set.intervals == [Interval(5, 70)]);
    set.add(6, 7); // inside: no change
    assert(set.intervals == [Interval(5, 70)]);
    set.add(0, 4);
    assert(set.intervals == [Interval(0, 70)]);
}

@("IntervalSet: contains, at the edges of the intervals")
unittest
{
    IntervalSet set;
    set.add(10, 20);
    set.add(30);
    foreach (n; [10, 15, 20, 30])
        assert(set.contains(n));
    foreach (n; [0, 9, 21, 29, 31])
        assert(!set.contains(n));
}

@("IntervalSet: the edges of size_t don't overflow")
unittest
{
    IntervalSet set;
    set.add(size_t.max);
    set.add(0);
    set.add(size_t.max - 1);
    assert(set.intervals == [Interval(0, 0), Interval(size_t.max - 1, size_t.max)]);
    assert(set.contains(size_t.max) && !set.contains(1));
}

@("IntervalSet: the union of two sets; a copy is apart from its set")
unittest
{
    IntervalSet a, b;
    a.add(1, 3);
    a.add(10);
    b.add(4, 9);
    b.add(20);
    a.add(b);
    assert(a.intervals == [Interval(1, 10), Interval(20, 20)]);
    assert(b.intervals == [Interval(4, 9), Interval(20, 20)]);
    auto c = b.dup;
    c.add(100);
    assert(b.intervalCount == 2 && c.intervalCount == 3);
}

@("IntervalSet.parse: the text of toString, [from, to) and numbers, and what a model may copy")
unittest
{
    assert(IntervalSet.parse("[1200, 1211), 1300").toString == "[1200, 1211), 1300");
    assert(IntervalSet.parse(" #1300 ,[ #1200 ,1211 ),#5").toString == "5, [1200, 1211), 1300");
    assert(IntervalSet.parse("[3, 6), [4, 9), 9").toString == "[3, 10)", "overlaps joined");
    assert(IntervalSet.parse("[7, 8)").toString == "7");
    assert(IntervalSet.parse("[7, 7), 9").toString == "9", "an empty interval: no number");
    assert(IntervalSet.parse("").empty);
    assert(IntervalSet.parse("  ").empty);
}

@("IntervalSet.parse: anything else is refused with a reason, a range of another notation with it in [from, to)")
unittest
{
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    foreach (text; ["abc", "1,,2", "[1, 2", "[1)", "[1, 2, 3)", "[5, 3)", "1.5", "99999999999999999999999", "1, ", "#",
        "1200-1210", "[1200, 1210]", "[1, 2) 3", "[1, 2, 3]"])
    {
        auto e = collectException!IntervalTextException(IntervalSet.parse(text));
        assert(e !is null, text);
        assert(e.msg.length, text);
    }

    string refusal(string text) => collectException!IntervalTextException(IntervalSet.parse(text)).msg;
    assert(refusal("1200-1210").canFind("[1200, 1211)"), refusal("1200-1210"));
    assert(refusal("1200–1210").canFind("[1200, 1211)"), "an en dash: " ~ refusal("1200–1210"));
    assert(refusal("[1200, 1210]").canFind("[1200, 1211)"), refusal("[1200, 1210]"));
    assert(refusal("[5, 3)").canFind("[3, 5)"), refusal("[5, 3)"));
    assert(refusal("5-3").canFind("[3, 6)"), "reversed with a dash, its hint in order: " ~ refusal("5-3"));
    assert(refusal("[5, 3]").canFind("[3, 6)"), "reversed with both ends in, its hint in order: " ~ refusal("[5, 3]"));
    // A list in brackets is not an interval, nor one interval over its numbers; a lone number in brackets is a number
    const list = refusal("[479840, 479841, 480674]");
    // "1300, 1310" is the example of the hint: how numbers are written
    assert(list.canFind("479840") && list.canFind("1300, 1310") && !list.canFind("[479840, 480675)"), list);
    const lone = refusal("[77]");
    assert(lone.canFind(`"[77]"`) && lone.canFind("without brackets"), "told to write it without them: " ~ lone);
}

@("IntervalSet: numbers added in ascending order extend the last interval")
unittest
{
    IntervalSet set;
    foreach (n; 0 .. 1000)
        if (n % 100 != 99)
            set.add(n);
    assert(set.intervalCount == 10 && set.count == 990);
    assert(set.intervals[0] == Interval(0, 98) && set.intervals[9] == Interval(900, 998));
    set.add(998, 1500); // overlaps the last one
    assert(set.intervals[9] == Interval(900, 1500));
    size_t seen;
    foreach (i; set.byInterval)
        seen++;
    assert(seen == 10);
}

@("IntervalSet: a number next to the first or the last interval widens it in place, allocating nothing")
unittest
{
    import core.memory : GC;

    IntervalSet forward;
    forward.add(100);
    forward.add(200); // the last interval: what widens
    const beforeForward = GC.allocatedInCurrentThread;
    foreach (n; 201 .. 10_000)
        forward.add(n);
    assert(GC.allocatedInCurrentThread == beforeForward, "an allocation for each number found in order");
    assert(forward.toString == "100, [200, 10000)" && forward.count == 9801);

    IntervalSet backward;
    backward.add(20_000);
    backward.add(10_000); // the first interval: what widens
    const beforeBackward = GC.allocatedInCurrentThread;
    foreach_reverse (n; 100 .. 10_000)
        backward.add(n);
    assert(GC.allocatedInCurrentThread == beforeBackward, "an allocation for each number found backward");
    assert(backward.toString == "[100, 10001), 20000" && backward.count == 9902);

    // A number inside the edge intervals or joining them takes the general path, still right
    backward.add(10_001, 19_999);
    assert(backward.toString == "[100, 20001)" && backward.intervalCount == 1 && backward.count == 19_901);
    backward.add(50, 30_000);
    assert(backward.toString == "[50, 30001)" && backward.count == 29_951);
    backward.add(10, 40);
    assert(backward.toString == "[10, 41), [50, 30001)" && backward.count == 29_982);
    backward.add(5, 45);
    assert(backward.toString == "[5, 46), [50, 30001)", "wider than the first interval on both sides");
}

@("IntervalSet: an interval overlapping the start of the first one widens it in place")
unittest
{
    IntervalSet set;
    set.add(100, 200);
    set.add(300, 400);
    set.add(90, 150); // starts before the first interval, ends inside it
    assert(set.toString == "[90, 201), [300, 401)" && set.count == 212);
    set.add(80, 90); // ends at its first number
    assert(set.toString == "[80, 201), [300, 401)" && set.count == 222);
    assert(set.contains(80) && !set.contains(79) && set.contains(200) && !set.contains(201));
}

@("IntervalSet: an edge interval widened in place is still found by the searches of the tree")
unittest
{
    IntervalSet set;
    set.add(100);
    set.add(200);
    foreach (n; 201 .. 1000)
        set.add(n); // the last interval widened in place
    foreach_reverse (n; 50 .. 100)
        set.add(n); // the first one too
    foreach (n; [50, 75, 100, 200, 500, 999])
        assert(set.contains(n), "a number of a widened interval not found");
    foreach (n; [49, 101, 199, 1000])
        assert(!set.contains(n));
    set.add(101, 199); // the general path finds both widened intervals and joins them
    assert(set.toString == "[50, 1000)" && set.intervalCount == 1 && set.count == 950);
}

@("IntervalSet: random adds agree with a plain array of flags, the intervals stay the fewest")
unittest
{
    import std.random : Mt19937, uniform;

    import std.algorithm.comparison : min;

    // Many short sets of few numbers: their ends meet the edges of the first and the last
    // interval often, where the tree is changed in place
    enum size = 40;
    foreach (seed; 0 .. 500)
    {
        auto rnd = Mt19937(seed); // a fixed seed: every run the same
        bool[size] model;
        IntervalSet set;
        foreach (step; 0 .. 25)
        {
            const first = uniform(0, size, rnd);
            const last = first + uniform!"[]"(0, min(size - 1 - first, 6), rnd);
            set.add(first, last);
            model[first .. last + 1] = true;

            size_t count;
            Interval previous;
            bool hasPrevious;
            foreach (i; set.byInterval)
            {
                assert(i.first <= i.last);
                assert(!hasPrevious || i.first > previous.last + 1, "intervals not ascending, overlapping or adjacent");
                previous = i;
                hasPrevious = true;
                count += i.length;
            }
            assert(count == set.count, "count differs from the intervals");
            foreach (n; 0 .. size)
                assert(set.contains(n) == model[n], "the set differs from the flags");
        }
    }
}

@("IntervalSet.from: the numbers not below a number, an interval over it cut")
unittest
{
    auto set = IntervalSet.parse("[0, 3), [4, 7), 9");
    assert(set.from(0).toString == set.toString);
    assert(set.from(5).toString == "[5, 7), 9" && set.from(5).count == 3);
    assert(set.from(10).empty);
}
