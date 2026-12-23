//! The rule of silent, paused and restarted of changes (log_algebra/changes, its module comment the rule in words):
//! of the programs Gathered, by the times of their records (Quiet) and their processes.
module log_algebra.changes_quiet;

import log_algebra.changes_gathered : Gathered;
import log_algebra.table : Cell;

//! A program silent before the end of the set
struct SilentRow
{
    immutable(Cell)[] who;
    size_t count; //!< of its records
    long silentForNs; //!< from its last time to the last time of the set
    uint last; //!< the number of its last record
}

//! A program that paused and went on
struct PausedRow
{
    immutable(Cell)[] who;
    size_t count;
    long pausedForNs; //!< its longest pause
    long usualGapNs; //!< its mean gap: the span of its own records by their count of gaps
    uint resumedAt; //!< the number of its first record after the pause
}

//! A program with a new process
struct RestartedRow
{
    immutable(Cell)[] who;
    Cell pid, wasPid; //!< of the new process, of its first one
    uint lastOfOld, firstOfNew; //!< the numbers of the last record of the first process, the first of the new
}

package:

struct QuietRows
{
    SilentRow[] silent;
    PausedRow[] paused;
    RestartedRow[] restarted;
}

// silent, paused, restarted: of the programs, by the times of their records
QuietRows quietRows(ref const Gathered gathered, size_t top)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import log_algebra.changes_gathered : significance;
    import std.math : log;

    QuietRows q;
    if (!gathered.byProgram)
        return q;
    // Of a set without times no program has one (Quiet.timed): none silent, none paused. A restart is told by pid
    size_t tested;
    foreach (ref p; gathered.programs)
        if (p.count >= 2 && p.quiet.timed)
            ++tested;
    // the bound of -ln of the chance at `significance` over the silences and the pauses of all the programs
    const bound = tested ? log(2.0 * tested / significance) : 0;
    static struct Ranked(T)
    {
        T row;
        double rank;
    }

    Ranked!SilentRow[] silent;
    Ranked!PausedRow[] paused;
    foreach (ref p; gathered.programs)
    {
        if (p.quiet.times < 2)
            continue;
        // its records after its first spread evenly over its life to the end of the set: the chance that none
        // comes in its silence at the end, (1 - g)^(c - 1); the chattiest first (a tool writing a few records at
        // once and no more is silent too, after them)
        const c = cast(double) p.quiet.times - 1; // its timed records after the first: a record without one tells no time
        const life = gathered.lastNs - p.quiet.firstNs;
        const silentNs = gathered.lastNs - p.quiet.most;
        if (life > 0)
        {
            const g = cast(double) silentNs / life;
            if ((g >= 1 ? double.infinity : -c * log(1 - g)) > bound)
            {
                silent ~= Ranked!SilentRow(SilentRow(p.who, p.count, silentNs, p.last), p.count);
                continue;
            }
        }
        // a pause: over its own life, the chance that one of its c gaps is as long, c (1 - L / T)^c at most;
        // the longest in its usual gaps first
        // one gap is the whole of its own life: no other to call it a pause against
        const own = p.quiet.most - p.quiet.firstNs;
        if (c < 2 || own <= 0 || p.quiet.longest <= 0)
            continue;
        const l = cast(double) p.quiet.longest / own;
        if ((l >= 1 ? double.infinity : -c * log(1 - l) - log(c)) > bound)
            paused ~= Ranked!PausedRow(PausedRow(p.who, p.count, p.quiet.longest, cast(long)(own / c),
                p.quiet.resumed), l * c);
    }
    silent.sort!((x, y) => x.rank > y.rank, SwapStrategy.stable);
    paused.sort!((x, y) => x.rank > y.rank, SwapStrategy.stable);
    foreach (ref r; silent)
        q.silent ~= r.row;
    foreach (ref r; paused)
        q.paused ~= r.row;
    // a restart: a program of more than one process, in the order of their first records
    foreach (ref p; gathered.programs)
        foreach (ref process; p.processes.length > 1 ? p.processes[1 .. $] : null)
            q.restarted ~= RestartedRow(p.who, process.pid, p.processes[0].pid, p.processes[0].last, process.first);
    q.restarted.sort!((x, y) => x.firstOfNew < y.firstOfNew, SwapStrategy.stable);
    if (q.silent.length > top)
        q.silent = q.silent[0 .. top];
    if (q.paused.length > top)
        q.paused = q.paused[0 .. top];
    if (q.restarted.length > top)
        q.restarted = q.restarted[0 .. top];
    return q;
}

version (unittest) import log_algebra.changes_gathered : Process, setOf;

@("changes, quiet: silent and paused past what chance gives a program writing evenly, the chattiest first")
unittest
{
    enum second = 1_000_000_000L;
    auto j = setOf(1000, ["few", "tool", "steady", "napper", "pair"], [[0, 999], [0, 999], [0, 999], [0, 999],
        [0, 999]]);
    j.firstNs = 0;
    j.lastNs = 1000 * second;
    void program(size_t p, long[] seconds)
    {
        j.programs[p].count = seconds.length;
        foreach (k, t; seconds)
            j.programs[p].quiet.add(cast(uint) k, t * second);
    }

    long[] every(long from, long to, long step)
    {
        long[] t;
        for (long x = from; x < to; x += step)
            t ~= x;
        return t;
    }

    program(0, every(0, 300, 30)); // 10 records, none after 300 s: silent
    program(1, [500, 500, 500, 500]); // a tool: 4 records at once, then none: silent, after the chattier one
    program(2, every(0, 1000, 25)); // 40 records to the end: neither
    program(3, every(0, 400, 10) ~ every(700, 1000, 10)); // 70 records, none in 400..700 s: paused
    program(4, [900, 990]); // two records: one gap, its whole life, nothing to call it a pause against
    const c = j.quietRows(10);
    assert(c.silent.length == 2 && c.silent[0].who[0] == Cell("few") && c.silent[1].who[0] == Cell("tool"));
    assert(c.paused.length == 1 && c.paused[0].who[0] == Cell("napper") && c.paused[0].pausedForNs == 310 * second
        && c.paused[0].resumedAt == 40);
}

@("changes, quiet: a program silent long before the end, one paused and going on, one of a new process")
unittest
{
    enum second = 1_000_000_000L;
    auto j = setOf(1000, ["a", "b", "c"], [[0, 999], [0, 999], [0, 999]]);
    j.firstNs = 0;
    j.lastNs = 1000 * second;
    j.programs[0].count = 50;
    j.programs[1].count = 900;
    foreach (k; 0 .. 50) // a: silent from 200 s
        j.programs[0].quiet.add(cast(uint) k, k * 4 * second);
    foreach (k; 0 .. 1000) // b: every second but for 400..499 s
        if (k < 400 || k >= 500)
            j.programs[1].quiet.add(cast(uint) k, k * second);
    j.programs[2].count = 10;
    j.programs[2].processes = [Process(Cell(1L), true, 0, 400), Process(Cell(2L), true, 500, 999)];
    const c = j.quietRows(10);
    assert(c.silent.length == 1 && c.silent[0].who[0] == Cell("a") && c.silent[0].silentForNs == 804 * second);
    assert(c.paused.length == 1 && c.paused[0].who[0] == Cell("b") && c.paused[0].pausedForNs == 101 * second
        && c.paused[0].resumedAt == 500);
    assert(c.restarted.length == 1 && c.restarted[0].pid == Cell(2L) && c.restarted[0].wasPid == Cell(1L)
        && c.restarted[0].lastOfOld == 400 && c.restarted[0].firstOfNew == 500);
}

@("changes, quiet: the gaps of a program are those of its timed records, its life up to the most time it reached")
unittest
{
    enum second = 1_000_000_000L;
    auto j = setOf(1000, ["sparse", "reset", "steady"], [[0, 999], [0, 999], [0, 999]]);
    j.firstNs = 0;
    j.lastNs = 1010 * second;
    j.programs[0].count = 100; // 98 lines without a time, two with one a second apart: no gaps to tell a pause by
    j.programs[0].quiet.add(0, 990 * second);
    j.programs[0].quiet.add(99, 991 * second);
    j.programs[1].count = 1000; // every second to the end, one gap of 10 s, its last record set back to 5 s
    foreach (k; 0 .. 999)
        j.programs[1].quiet.add(cast(uint) k, (k < 500 ? k : k + 10) * second);
    j.programs[1].quiet.add(999, 5 * second);
    j.programs[2].count = 1000;
    foreach (k; 0 .. 1000)
        j.programs[2].quiet.add(cast(uint) k, k * 1010 / 1000 * second);
    const c = j.quietRows(10);
    assert(c.paused.length == 0, "neither paused");
    assert(c.silent.length == 0, "neither silent: the set back one reached the end");
}
