//! The numbers of some records of one log, in order and each once: what a computed record set
//! holds. Two forms behind one interface: the numbers written out (a sorted array), or runs of
//! them (every record of a log is one run; the records within blocks a run each), counted so
//! that the number at a position and the position of a number are found by a binary search.
//! The algebra of sets merges either form in one pass and gives the lighter one; an
//! intersection leaps by the cursor's advance. Chunks of their own form may come later
//! (docs/backlog.md). A number is a uint: the log that gives them (its LogSource) checks it has
//! no more records than that. Immutable.
module log_algebra.numbers;

import std.exception : assumeUnique;

//! A run of record numbers, first to last, both included
struct Run
{
    uint first;
    uint last;

    //! @returns how many numbers it has
    size_t length() const pure nothrow @nogc
    {
        return cast(size_t) last - first + 1;
    }
}

//! @brief Record numbers in ascending order, each once, written out or as runs. Immutable:
//! copies share the arrays
struct RecordNumbers
{
    private immutable(uint)[] _numbers; // written out, if not _byRuns
    private immutable(Run)[] _runs; // apart and not adjacent, if _byRuns
    private immutable(size_t)[] _before; // how many numbers the runs before each have
    private bool _byRuns;
    private bool _part; // written out as a slice of a longer array (isPart)

    //! @returns the numbers of `numbers`, in any order and maybe repeated, sorted and each once
    static RecordNumbers of(const(uint)[] numbers) pure nothrow
    {
        import std.algorithm.sorting : sort;

        auto sorted = numbers.dup;
        if (!strictlyAscending(sorted))
        {
            sorted.sort();
            size_t n = 0; // each once, in place
            foreach (i, v; sorted)
                if (i == 0 || v != sorted[n - 1])
                    sorted[n++] = v;
            sorted = sorted[0 .. n];
        }
        return written(sorted);
    }

    //! @returns `numbers`, which are in ascending order and each once already
    static RecordNumbers ofSorted(immutable(uint)[] numbers) pure nothrow @nogc
    in
    {
        foreach (i; 1 .. numbers.length)
            assert(numbers[i - 1] < numbers[i], "in ascending order, each once");
    }
    do
    {
        RecordNumbers n;
        n._numbers = numbers;
        return n;
    }

    //! @returns the numbers of the runs `runs`, in order, apart or adjacent
    static RecordNumbers ofRuns(const(Run)[] runs) pure nothrow
    {
        RunsBuilder builder;
        foreach (run; runs)
            builder.add(run);
        return builder.runsForm();
    }

    //! @returns how many numbers there are
    size_t length() const pure nothrow @nogc
    {
        if (!_byRuns)
            return _numbers.length;
        return _runs.length == 0 ? 0 : _before[$ - 1] + _runs[$ - 1].length;
    }

    //! @returns true if there is none
    bool empty() const pure nothrow @nogc
    {
        return length == 0;
    }

    //! @returns the number at position `k` < length
    uint at(size_t k) const pure nothrow @nogc
    {
        if (!_byRuns)
            return _numbers[k];
        const i = runAt(k);
        return cast(uint)(_runs[i].first + (k - _before[i]));
    }

    //! @returns true and its position in `position` if `n` is one of the numbers; else false,
    //!   and in `position` the position it would have
    bool rank(uint n, out size_t position) const pure nothrow @nogc
    {
        if (!_byRuns)
        {
            position = lowerBound(_numbers, 0, n);
            return position < _numbers.length && _numbers[position] == n;
        }
        const i = runEndingAtOrAfter(_runs, 0, n);
        if (i == _runs.length)
        {
            position = length;
            return false;
        }
        const inside = n >= _runs[i].first;
        position = _before[i] + (inside ? n - _runs[i].first : 0);
        return inside;
    }

    //! @returns true if `n` is one of the numbers
    bool contains(uint n) const pure nothrow @nogc
    {
        size_t position;
        return rank(n, position);
    }

    //! @returns the numbers, in order: written out if they are runs, which costs 4 bytes a number
    immutable(uint)[] array() const pure nothrow
    {
        if (!_byRuns)
            return _numbers;
        auto all = new uint[](length);
        size_t n;
        foreach (run; _runs)
            for (ulong v = run.first; v <= run.last; ++v)
                all[n++] = cast(uint) v;
        return assumeUnique(all);
    }

    //! @returns a cursor at the first number
    NumberCursor cursor() const pure nothrow @nogc
    {
        return NumberCursor(this, 0, _byRuns && _runs.length ? _runs[0].first : 0);
    }

    //! @returns its numbers from `low` to `high` (excluded): itself, sharing its arrays, when they are all of them
    RecordNumbers cut(ulong low, ulong high) const pure nothrow
    {
        if (high <= low)
            return RecordNumbers.init;
        if (!_byRuns)
        {
            const from = positionOf(low), to = positionOf(high);
            auto some = ofSorted(_numbers[from .. to]);
            some._part = _part || some._numbers.length < _numbers.length;
            return some;
        }
        if (low > uint.max)
            return RecordNumbers.init;
        if (_runs.length == 0 || (low <= _runs[0].first && high > _runs[$ - 1].last))
            return this; // all of them: the runs as they are, not built anew on every read of a set
        // From the first run that reaches `low`, found by a binary search: a block of a scan cuts a set of many runs
        RunsBuilder builder;
        foreach (run; _runs[runEndingAtOrAfter(_runs, 0, cast(uint) low) .. $])
        {
            if (run.first >= high)
                break;
            const first = run.first < low ? low : run.first;
            const last = run.last < high - 1 ? run.last : high - 1;
            if (first <= last)
                builder.add(Run(cast(uint) first, cast(uint) last));
        }
        return builder.runsForm();
    }

    //! @returns what tells it from other numbers without keeping them (NumbersDigest), the same whatever its form:
    //!   one go over its runs, or its numbers written out
    NumbersDigest digest() const pure nothrow @nogc
    {
        NumbersDigest d;
        d.length = length;
        if (d.length == 0)
            return d;
        d.first = at(0);
        d.last = at(d.length - 1);
        void add(ulong first, ulong last) // a run: its ends mixed in (splitmix64)
        {
            ulong z = d.hash ^ (first << 32 | last);
            z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL;
            z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL;
            d.hash = (z ^ (z >> 31)) + 0x9e3779b97f4a7c15UL;
        }

        if (_byRuns)
            foreach (run; _runs) // apart and not adjacent: the one way to write them
                add(run.first, run.last);
        else
        {
            uint first = _numbers[0], last = first;
            foreach (n; _numbers[1 .. $])
            {
                if (n == last + 1)
                    last = n;
                else
                {
                    add(first, last);
                    first = last = n;
                }
            }
            add(first, last);
        }
        return d;
    }

    //! @returns how many bytes of memory the numbers take
    size_t bytes() const pure nothrow @nogc
    {
        return _byRuns ? _runs.length * Run.sizeof + _before.length * size_t.sizeof : _numbers.length * uint.sizeof;
    }

    //! @returns true if they are a slice of a longer array, which they keep alive (a cut of numbers written out)
    bool isPart() const pure nothrow @nogc
    {
        return _part;
    }

    //! @returns the same numbers in arrays of their own: a cut of numbers written out shares the
    //!   array of the whole, which a copy of the cut would keep alive
    RecordNumbers compacted() const pure nothrow
    {
        RecordNumbers own = this;
        own._numbers = _numbers.idup;
        own._runs = _runs.idup;
        own._before = _before.idup;
        own._part = false;
        return own;
    }

    // true if it is held as runs (a test of the form; a reader of the runs)
    package bool byRuns() const pure nothrow @nogc
    {
        return _byRuns;
    }

    // The runs, if it is held as them (byRuns): what reads a set by runs, not by numbers
    package immutable(Run)[] runs() const pure nothrow @nogc
    {
        return _runs;
    }

    // The position of the first written number at or after `n`
    private size_t positionOf(ulong n) const pure nothrow @nogc
    {
        return n > uint.max ? _numbers.length : lowerBound(_numbers, 0, cast(uint) n);
    }

    // The run of the position `k` < length
    private size_t runAt(size_t k) const pure nothrow @nogc
    {
        size_t low = 0, high = _runs.length;
        while (high - low > 1)
        {
            const middle = low + (high - low) / 2;
            if (_before[middle] <= k)
                low = middle;
            else
                high = middle;
        }
        return low;
    }

    // The numbers written out, taken as they are or copied to their size if much smaller
    private static RecordNumbers written(uint[] numbers, size_t capacity = 0) pure nothrow
    {
        return ofSorted(capacity > 2 * numbers.length ? numbers.idup : assumeUnique(numbers));
    }
}

//! @returns `limit` numbers of `numbers` from the position `offset`, counted from its start or, `backward`, from its
//!   end: a slice of the set by positions, as `numbers` itself when it takes them all
RecordNumbers positions(const RecordNumbers numbers, size_t offset, size_t limit, bool backward) pure nothrow
{
    const length = numbers.length;
    if (offset >= length || limit == 0)
        return RecordNumbers.init;
    const taken = limit < length - offset ? limit : length - offset;
    if (taken == length)
        return numbers;
    const from = backward ? length - offset - taken : offset;
    return numbers.cut(numbers.at(from), ulong(numbers.at(from + taken - 1)) + 1);
}

@("RecordNumbers.digest: the same numbers in either form the same; one more, one other, not")
unittest
{
    const runs = RecordNumbers.ofRuns([Run(2, 4), Run(8, 9)]), written = RecordNumbers.of([2, 3, 4, 8, 9]);
    assert(runs.digest == written.digest && written.digest == RecordNumbers.of([9, 8, 4, 3, 2]).digest);
    assert(written.digest.length == 5 && written.digest.first == 2 && written.digest.last == 9);
    assert(written.digest != RecordNumbers.of([2, 3, 4, 8]).digest && runs.digest != RecordNumbers.of([2, 3, 4, 8, 10]).digest);
    assert(runs.digest != RecordNumbers.of([2, 4, 5, 8, 9]).digest, "the same length and ends, other numbers");
    assert(RecordNumbers.init.digest == RecordNumbers.of([]).digest, "none in either form");
}

@("RecordNumbers.bytes: what the numbers take, written out or as runs")
unittest
{
    assert(RecordNumbers.of([5, 1, 9]).bytes == 3 * uint.sizeof);
    assert(RecordNumbers.ofRuns([Run(0, 1_000_000)]).bytes == Run.sizeof + size_t.sizeof);
    assert(RecordNumbers.init.bytes == 0);
}

@("RecordNumbers.isPart: a cut shorter than the numbers written out, and a cut of it; no whole, copy or run")
unittest
{
    const big = RecordNumbers.of([1, 2, 3, 4, 5]);
    assert(!big.isPart && !big.cut(0, ulong.max).isPart, "the whole");
    const some = big.cut(2, 4);
    assert(some.isPart && some.cut(0, ulong.max).isPart && big.cut(6, 9).isPart, "an empty slice holds it too");
    assert(!some.compacted.isPart);
    assert(!RecordNumbers.ofRuns([Run(0, 99)]).cut(5, 9).isPart, "runs are built anew");
}

@("RecordNumbers.compacted: the same numbers in arrays of their own, not a slice of a bigger one")
unittest
{
    const big = RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]);
    const slice = big.cut(2, 5);
    assert(slice.array.ptr is big.array.ptr + 1, "a cut shares the array of the whole");
    const own = slice.compacted;
    assert(own.array == [2, 3, 4] && own.array.ptr !is slice.array.ptr, "written out: a copy");

    const runs = RecordNumbers.ofRuns([Run(0, 9), Run(20, 29)]);
    const copy = runs.compacted;
    assert(copy.byRuns && copy.array == runs.array && copy.length == 20 && copy.bytes == runs.bytes);
    assert(copy.runs.ptr !is runs.runs.ptr, "as runs: a copy");
    assert(copy.at(10) == 20 && copy.contains(25) && !copy.contains(15), "it reads as before");
    assert(RecordNumbers.init.compacted.empty);
}

//! What tells a set of record numbers from another without keeping them (RecordNumbers.digest): how many, the first
//! and the last, and a hash of its runs. Two sets of one digest are taken for the same: of other numbers they would
//! have to hash alike, of one length and ends
struct NumbersDigest
{
    size_t length;
    uint first;
    uint last;
    ulong hash;
}

//! @brief Goes over record numbers in order; `advance` leaps to the first number at or after
//! one, by an exponential search from where it stands
struct NumberCursor
{
    private RecordNumbers _of;
    private size_t _at; // written: the position; runs: the run
    private uint _value; // runs: the number in the run

    //! @returns true past the last number
    bool empty() const pure nothrow @nogc
    {
        return _at >= (_of._byRuns ? _of._runs.length : _of._numbers.length);
    }

    //! @returns the number it stands at; not empty
    uint front() const pure nothrow @nogc
    {
        return _of._byRuns ? _value : _of._numbers[_at];
    }

    //! @brief Goes to the next number
    void popFront() pure nothrow @nogc
    {
        if (!_of._byRuns)
            ++_at;
        else if (_value < _of._runs[_at].last)
            ++_value;
        else if (++_at < _of._runs.length)
            _value = _of._runs[_at].first;
    }

    //! @returns the position of the number it stands at
    size_t position() const pure nothrow @nogc
    {
        if (!_of._byRuns)
            return _at;
        return empty ? _of.length : _of._before[_at] + (_value - _of._runs[_at].first);
    }

    //! @brief Goes to the first number >= `n` from where it stands; past the end if none
    void advance(uint n) pure nothrow @nogc
    {
        if (empty || front >= n)
            return;
        if (_of._byRuns)
        {
            if (n > _of._runs[_at].last)
            {
                _at = runEndingAtOrAfter(_of._runs, _at + 1, n);
                if (empty)
                    return;
            }
            _value = n > _of._runs[_at].first ? n : _of._runs[_at].first;
            return;
        }
        auto numbers = _of._numbers;
        // Leaps of 1, 2, 4... past the number, then a binary search in the last leap
        size_t low = _at, step = 1;
        while (low + step < numbers.length && numbers[low + step] < n)
        {
            low += step;
            step *= 2;
        }
        const high = low + step < numbers.length ? low + step + 1 : numbers.length;
        _at = lowerBound(numbers[0 .. high], low + 1, n);
    }
}

//! @returns the numbers of `a` or `b`
RecordNumbers unite(const RecordNumbers a, const RecordNumbers b) pure nothrow
{
    if (b.empty)
        return a;
    if (a.empty)
        return b;
    if (!a._byRuns && !b._byRuns)
    {
        auto x = a._numbers, y = b._numbers;
        auto result = new uint[](x.length + y.length);
        size_t i, j, n;
        while (i < x.length && j < y.length)
        {
            if (x[i] < y[j])
                result[n++] = x[i++];
            else if (y[j] < x[i])
                result[n++] = y[j++];
            else
            {
                result[n++] = x[i++];
                ++j;
            }
        }
        foreach (v; x[i .. $])
            result[n++] = v;
        foreach (v; y[j .. $])
            result[n++] = v;
        return RecordNumbers.written(result[0 .. n], result.length);
    }
    RunsBuilder builder;
    auto x = RunRange(a), y = RunRange(b);
    while (!x.empty || !y.empty)
    {
        if (y.empty || (!x.empty && x.front.first <= y.front.first))
        {
            builder.add(x.front);
            x.popFront();
        }
        else
        {
            builder.add(y.front);
            y.popFront();
        }
    }
    return builder.lighter();
}

//! @returns the numbers of both `a` and `b`
RecordNumbers intersect(const RecordNumbers a, const RecordNumbers b) pure nothrow
{
    if (!a._byRuns || !b._byRuns)
    {
        // The written one leads (the smaller if both are), the other leaps to each of its numbers
        const leadA = !a._byRuns && (b._byRuns || a.length <= b.length);
        const lead = leadA ? a : b, other = leadA ? b : a;
        auto result = new uint[](lead.length);
        size_t count;
        auto c = other.cursor;
        foreach (n; lead._numbers)
        {
            c.advance(n);
            if (c.empty)
                break;
            if (c.front == n)
                result[count++] = n;
        }
        return RecordNumbers.written(result[0 .. count], result.length);
    }
    RunsBuilder builder;
    auto x = RunRange(a), y = RunRange(b);
    while (!x.empty && !y.empty)
    {
        const first = x.front.first > y.front.first ? x.front.first : y.front.first;
        const last = x.front.last < y.front.last ? x.front.last : y.front.last;
        if (first <= last)
            builder.add(Run(first, last));
        if (x.front.last < y.front.last)
            x.popFront();
        else
            y.popFront();
    }
    return builder.lighter();
}

//! @returns the numbers of `a` not in `b`
RecordNumbers subtract(const RecordNumbers a, const RecordNumbers b) pure nothrow
{
    if (a.empty || b.empty)
        return a;
    if (!a._byRuns)
    {
        auto result = new uint[](a.length);
        size_t count;
        auto c = b.cursor;
        foreach (n; a._numbers)
        {
            c.advance(n);
            if (c.empty || c.front != n)
                result[count++] = n;
        }
        return RecordNumbers.written(result[0 .. count], result.length);
    }
    RunsBuilder builder;
    auto y = RunRange(b);
    foreach (run; a._runs)
    {
        ulong next = run.first; // the first number of the run not taken or dropped yet
        while (!y.empty && y.front.last < next)
            y.popFront();
        while (!y.empty && y.front.first <= run.last)
        {
            if (y.front.first > next)
                builder.add(Run(cast(uint) next, y.front.first - 1));
            next = ulong(y.front.last) + 1;
            if (y.front.last > run.last)
                break;
            y.popFront();
        }
        if (next <= run.last)
            builder.add(Run(cast(uint) next, run.last));
    }
    return builder.lighter();
}

//! @returns the numbers of `base` not in `a`
RecordNumbers complement(const RecordNumbers a, const RecordNumbers base) pure nothrow
{
    return subtract(base, a);
}

// The maximal runs of record numbers of either form, in order
private struct RunRange
{
    private RecordNumbers _of;
    private size_t _at; // the run, or the first written number of the next run
    private Run _front;
    private bool _empty;

    this(const RecordNumbers of) pure nothrow @nogc
    {
        _of = of;
        popFront();
    }

    bool empty() const pure nothrow @nogc => _empty;

    Run front() const pure nothrow @nogc => _front;

    void popFront() pure nothrow @nogc
    {
        if (_of._byRuns)
        {
            _empty = _at >= _of._runs.length;
            if (!_empty)
                _front = _of._runs[_at++];
            return;
        }
        auto numbers = _of._numbers;
        _empty = _at >= numbers.length;
        if (_empty)
            return;
        _front = Run(numbers[_at], numbers[_at]);
        while (++_at < numbers.length && numbers[_at] == _front.last + 1)
            _front.last = numbers[_at];
    }
}

// Runs added in order of their first number, overlapping and adjacent ones joined
private struct RunsBuilder
{
    private Run[] _runs;

    void add(Run run) pure nothrow
    {
        if (_runs.length && (_runs[$ - 1].last == uint.max || run.first <= _runs[$ - 1].last + 1))
        {
            if (run.last > _runs[$ - 1].last)
                _runs[$ - 1].last = run.last;
        }
        else
            _runs ~= run;
    }

    // The numbers as runs
    RecordNumbers runsForm() pure nothrow
    {
        auto before = new size_t[](_runs.length);
        size_t count;
        foreach (i, run; _runs)
        {
            before[i] = count;
            count += run.length;
        }
        RecordNumbers n;
        n._runs = assumeUnique(_runs);
        n._before = assumeUnique(before);
        n._byRuns = true;
        _runs = null;
        return n;
    }

    // The numbers in the lighter form: written out if their runs are short (2 numbers or less)
    RecordNumbers lighter() pure nothrow
    {
        size_t count;
        foreach (run; _runs)
            count += run.length;
        if (_runs.length * 2 < count)
            return runsForm();
        auto all = new uint[](count);
        size_t n;
        foreach (run; _runs)
            for (ulong v = run.first; v <= run.last; ++v)
                all[n++] = cast(uint) v;
        _runs = null;
        return RecordNumbers.ofSorted(assumeUnique(all));
    }
}

//! @returns true if each number is above the one before
private bool strictlyAscending(const(uint)[] numbers) pure nothrow @nogc
{
    foreach (i; 1 .. numbers.length)
        if (numbers[i - 1] >= numbers[i])
            return false;
    return true;
}

//! @returns the first position from `from` of `numbers` whose number is >= `n`
private size_t lowerBound(const(uint)[] numbers, size_t from, uint n) pure nothrow @nogc
{
    size_t low = from, high = numbers.length;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        if (numbers[middle] < n)
            low = middle + 1;
        else
            high = middle;
    }
    return low;
}

//! @returns the first run from `from` of `runs` that ends at `n` or after it, or runs.length
private size_t runEndingAtOrAfter(const(Run)[] runs, size_t from, uint n) pure nothrow @nogc
{
    size_t low = from, high = runs.length;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        if (runs[middle].last < n)
            low = middle + 1;
        else
            high = middle;
    }
    return low;
}

version (unittest)
{
    private RecordNumbers nums(immutable(uint)[] numbers...)
    {
        return RecordNumbers.of(numbers.dup);
    }
}

@("RecordNumbers.of: sorted, each once")
unittest
{
    assert(nums(5, 1, 3, 1, 5).array == [1, 3, 5]);
    assert(nums().empty);
    assert(nums(7).length == 1);
}

@("RecordNumbers.ofSorted: numbers in order taken as they are")
unittest
{
    immutable uint[] sorted = [1, 4, 9];
    const n = RecordNumbers.ofSorted(sorted);
    assert(n.array is sorted, "shared, not copied");
    assert(RecordNumbers.of(sorted).array == sorted, "of: in order already");
}

@("RecordNumbers: the number at a position, the position of a number")
unittest
{
    const n = nums(10, 20, 30);
    assert(n.at(0) == 10 && n.at(2) == 30);
    size_t position;
    assert(n.rank(20, position) && position == 1);
    assert(!n.rank(25, position));
    assert(n.contains(30) && !n.contains(0) && !n.contains(31));
    assert(!nums().contains(0));
}

@("NumberCursor.advance: to the first number at or after one, from where it stands")
unittest
{
    import std.range : iota;
    import std.array : array;

    auto all = RecordNumbers.of(iota(0u, 1000u, 10u).array); // 0, 10, ..., 990
    auto c = all.cursor;
    c.advance(0);
    assert(!c.empty && c.front == 0, "at itself");
    c.advance(15);
    assert(c.front == 20 && c.position == 2);
    c.advance(20);
    assert(c.front == 20, "never back, never past a number at it");
    c.advance(5);
    assert(c.front == 20, "a number before it leaves it");
    c.advance(985);
    assert(c.front == 990);
    c.advance(991);
    assert(c.empty, "past the last");
    auto e = nums().cursor;
    e.advance(3);
    assert(e.empty);
}

@("NumberCursor: every number in order")
unittest
{
    uint[] seen;
    for (auto c = nums(3, 1, 2).cursor; !c.empty; c.popFront)
        seen ~= c.front;
    assert(seen == [1, 2, 3]);
}

@("unite, intersect, subtract, complement: the sets of numbers")
unittest
{
    const a = nums(1, 2, 3, 7, 9), b = nums(2, 3, 4, 9, 100);
    assert(unite(a, b).array == [1, 2, 3, 4, 7, 9, 100]);
    assert(intersect(a, b).array == [2, 3, 9]);
    assert(subtract(a, b).array == [1, 7]);
    assert(subtract(b, a).array == [4, 100]);
    assert(complement(a, nums(0, 1, 2, 5, 7, 8)).array == [0, 5, 8]);
    assert(unite(a, nums()).array == a.array && intersect(a, nums()).empty && subtract(a, nums()).array == a.array);
    assert(intersect(nums(5), nums(1, 2, 3, 4, 5, 6)).array == [5], "a small one leaps in a big one");
    assert(intersect(nums(1, 3, 5), nums(2, 4, 6)).empty, "interleaved, none in common");
}

version (unittest)
{
    private RecordNumbers runs(immutable(uint)[] bounds...) // first, last, first, last...
    {
        Run[] all;
        for (size_t i = 0; i + 1 < bounds.length; i += 2)
            all ~= Run(bounds[i], bounds[i + 1]);
        return RecordNumbers.ofRuns(all);
    }
}

@("RecordNumbers.ofRuns: the numbers of runs without writing them out; adjacent runs joined")
unittest
{
    const r = runs(2, 4, 10, 10, 20, 22);
    assert(r.byRuns && r.length == 7);
    assert(r.array == [2, 3, 4, 10, 20, 21, 22]);
    assert(r.at(0) == 2 && r.at(3) == 10 && r.at(6) == 22);
    size_t position;
    assert(r.rank(21, position) && position == 5);
    assert(!r.rank(5, position) && position == 3, "where it would be");
    assert(!r.rank(23, position) && position == 7);
    assert(r.contains(10) && !r.contains(11));
    assert(runs(1, 3, 4, 6).array == [1, 2, 3, 4, 5, 6] && runs(1, 3, 4, 6).length == 6);
    assert(runs(0, uint.max).length == 1UL << 32, "the whole range");
    assert(RecordNumbers.ofRuns(null).empty);
}

@("NumberCursor: over runs, in order, advance within a run and across runs")
unittest
{
    uint[] seen;
    for (auto c = runs(1, 2, 5, 6).cursor; !c.empty; c.popFront)
        seen ~= c.front;
    assert(seen == [1, 2, 5, 6]);
    auto c = runs(10, 20, 100, 200, 1000, 1000).cursor;
    c.advance(15);
    assert(c.front == 15 && c.position == 5);
    c.advance(50);
    assert(c.front == 100 && c.position == 11);
    c.advance(999);
    assert(c.front == 1000 && c.position == 11 + 101);
    c.advance(1001);
    assert(c.empty);
}

@("unite, intersect, subtract: runs and written numbers alike, the result in the lighter form")
unittest
{
    const all = runs(0, 99), some = nums(5, 6, 50), other = runs(40, 59);
    assert(subtract(all, some).byRuns && subtract(all, some).array == runs(0, 4, 7, 49, 51, 99).array);
    assert(intersect(all, some).array == [5, 6, 50] && !intersect(all, some).byRuns, "few numbers: written out");
    assert(intersect(all, other).byRuns && intersect(all, other).array == runs(40, 59).array);
    assert(unite(other, some).byRuns && unite(other, some).array == runs(5, 6, 40, 59).array);
    assert(subtract(some, other).array == [5, 6]);
    assert(complement(some, all).length == 97);
    assert(subtract(runs(0, uint.max), runs(1, uint.max)).array == [0], "at the end of the range");
    assert(unite(runs(0, 3), runs(4, 9)).array == runs(0, 9).array && unite(runs(0, 3), runs(4, 9)).byRuns);
}

@("RecordNumbers.cut: of many runs, the same numbers as of them written out, wherever it starts and ends")
unittest
{
    import std.conv : to;

    Run[] many;
    foreach (i; 0 .. 100)
        many ~= Run(i * 10 + 2, i * 10 + 5);
    const byRuns = RecordNumbers.ofRuns(many);
    const written = RecordNumbers.of(byRuns.array);
    foreach (low; [0, 2, 5, 6, 12, 497, 992, 995, 996, 2000])
        foreach (length; [0, 1, 3, 4, 10, 37, 5000])
            assert(byRuns.cut(low, low + length).array == written.cut(low, low + length).array,
                low.to!string ~ " " ~ length.to!string);
    assert(byRuns.cut(ulong(uint.max) + 1, ulong.max).empty && byRuns.cut(992, ulong.max).length == 4);
}

@("RecordNumbers.cut: of runs it covers, the same numbers, nothing copied")
unittest
{
    const byRuns = runs(2, 4, 10, 12);
    const all = byRuns.cut(0, ulong.max);
    assert(all._runs.ptr is byRuns._runs.ptr && all._before.ptr is byRuns._before.ptr && all.array == byRuns.array);
    assert(byRuns.cut(2, 13)._runs.ptr is byRuns._runs.ptr, "exactly its bounds");
    assert(byRuns.cut(3, 13).array == [3, 4, 10, 11, 12] && byRuns.cut(2, 12).array == [2, 3, 4, 10, 11],
        "one cut is cut");
}

@("RecordNumbers.cut: its numbers from one to another, runs and written numbers alike")
unittest
{
    foreach (n; [runs(2, 4, 10, 12), nums(2, 3, 4, 10, 11, 12)])
    {
        assert(n.cut(0, 11).array == [2, 3, 4, 10]);
        assert(n.cut(4, ulong.max).array == [4, 10, 11, 12]);
        assert(n.cut(5, 10).empty && n.cut(13, 20).empty && n.cut(0, 0).empty);
        assert(n.cut(3, 12).array == [3, 4, 10, 11]);
    }
}
