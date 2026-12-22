//! The rule of changed of changes (log_algebra/changes, its module comment the rule in words): of the templates of
//! each program Gathered, those whose records depart from the rest of their program past what chance gives, by the
//! two-sample test of Kolmogorov and Smirnov; those of a program departing near the same place one row.
module log_algebra.changes_changed;

import log_algebra.changes_beside : Beside;
import log_algebra.changes_gathered : Gathered;
import log_algebra.table : Cell;

//! A message (a template of a program, its levels together) whose records spread over the set otherwise than
//! the other records of its program
struct ChangedRow
{
    immutable(Cell)[] who; //!< as of NewsRow
    string template_;
    size_t count; //!< of its records
    uint at; //!< the number of the record where it departs most from its program
    size_t before; //!< its records by `at`, the split there
    double expected; //!< as many as the other records of its program by `at` would give
    size_t alike; //!< how many other messages of its program depart the same way near `at`, in this row
    size_t echoes; //!< how many depart the other way near `at`: the rest of the program thinned by this one
    uint first, last; //!< the numbers of its first and last records
    Beside beside; //!< the records of its app at `at`, of the strongest rows alone (changes)
}

package:

// changed: the templates of a program whose records depart from the rest of it past what chance gives, ranked
// by how far past (D less the most chance gives at its counts: an effect, not how sure, nor a few records all
// at one place); `stopIfCancelled` called as it goes (null: none), to stop it by its throw
ChangedRow[] changedRows(ref const Gathered gathered, size_t top, scope void delegate() stopIfCancelled = null)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import log_algebra.changes_gathered : pace, significance;
    import std.math : abs, log, sqrt;

    static struct Row
    {
        size_t f; // its template of a program, a place in programTemplates
        double margin; // `pace` gaps of its own, as positions
        bool ahead; // more of it by `at` than its program gives
        double past; // D past what chance gives at most at its counts: how far it departs for sure
    }

    // the bound of the statistic D sqrt(n r / (n + r)) (n its records, r the rest of its program) at
    // `significance` over all the templates tested at once (Bonferroni); its limit 2 exp(-2 x²)
    const tested = gathered.programTemplates.length;
    const bound = tested ? sqrt(-0.5 * log(significance / tested / 2)) : 0;
    Row[] changed;
    foreach (i, ref f; gathered.programTemplates)
    {
        const taken = gathered.programs[f.program].taken;
        const rest = taken > f.total ? taken - f.total : 0;
        if (rest == 0 || f.total < 3)
            continue;
        const chance = bound / sqrt(cast(double) f.total * rest / (f.total + rest)); // D chance gives at most
        if (f.shift > chance)
            changed ~= Row(i, pace * (f.lastAt - f.firstAt) / (f.total - 1.0), f.before > f.expected,
                f.shift - chance);
    }
    changed.sort!((x, y) => x.past > y.past, SwapStrategy.stable);
    // the templates of a program departing near the same place are one row, the strongest: alike the same way,
    // echoes the other way
    Row[] heads; // of each row of out_
    size_t[][size_t] headsOf; // of a program: its rows by their places in out_, in their order
    ChangedRow[] out_;
    foreach (n, ref r; changed)
    {
        if (stopIfCancelled !is null && n % 1024 == 0)
            stopIfCancelled();
        const f = &gathered.programTemplates[r.f];
        bool joined;
        foreach (k; headsOf.get(f.program, null))
        {
            const h = heads[k];
            const o = &gathered.programTemplates[h.f];
            if (abs(cast(double) f.atPos - o.atPos) < (r.margin > h.margin ? r.margin : h.margin))
            {
                if (r.ahead == h.ahead)
                    ++out_[k].alike;
                else
                    ++out_[k].echoes;
                joined = true;
                break;
            }
        }
        if (joined || out_.length == top)
            continue;
        headsOf[f.program] ~= out_.length;
        heads ~= r;
        ChangedRow row;
        row.who = gathered.programs[f.program].who;
        row.template_ = f.template_;
        row.count = f.total;
        row.at = f.at;
        row.before = f.before;
        row.expected = f.expected;
        row.first = f.first;
        row.last = f.last;
        out_ ~= row;
    }
    return out_;
}

version (unittest) import log_algebra.changes_gathered : walked;

@("changes, changed: a burst is changed where it departs most from its program; another of the program there one row")
unittest
{
    // fan writes a tick every 10 records; a warning every 2 records in 2000..2999 and a retry every 4 there
    size_t[] programOf, messageOf;
    foreach (pos; 0 .. 8000)
    {
        programOf ~= 0;
        messageOf ~= pos % 10 == 0 ? 0 : pos >= 2000 && pos < 3000 && pos % 2 ? 1 : pos >= 2000 && pos < 3000
            && pos % 4 == 2 ? 2 : size_t.max;
    }
    auto j = walked(["fan"], ["tick #", "fan # rpm low", "fan # rpm retry"], programOf, messageOf);
    const c = j.changedRows(10);
    assert(c.length == 1 && c[0].template_ == "fan # rpm low" && c[0].alike == 1,
        "the retry departs the same way there");
    assert(c[0].at >= 2000 && c[0].at <= 3000 && c[0].before > c[0].expected,
        "all of it came by the end of the burst, far more than its share of its program");
}

@("changes, changed: a message that keeps to its program is no change though the program writes twice as fast later")
unittest
{
    // up to position 4000 the program writes every other record, then every record: its every message with it,
    // a share of it the same (by parts of the set, twice as dense later)
    size_t[] programOf, messageOf;
    size_t k; // the records of the program so far
    foreach (pos; 0 .. 12_000)
    {
        const mine = pos >= 4000 || pos % 2 == 0;
        programOf ~= mine ? 0 : 1;
        messageOf ~= !mine ? size_t.max : k % 5 == 0 ? 0 : k % 5 == 1 ? 1 : size_t.max;
        if (mine)
            ++k;
    }
    auto j = walked(["app", "other"], ["poll #", "tick #"], programOf, messageOf);
    assert(j.changedRows(10).length == 0);
}

@("changes, changed: the steady messages of a program thinned while another bursts are its echoes, no rows of their own")
unittest
{
    // fan writes a tick and a load every 4 records each, other programs the rest; in 4000..4999 a warning every 2
    size_t[] programOf, messageOf;
    foreach (pos; 0 .. 10_000)
    {
        const burst = pos >= 4000 && pos < 5000 && pos % 2;
        programOf ~= pos % 2 == 0 || burst ? 0 : 1;
        messageOf ~= pos % 4 == 0 ? 0 : pos % 4 == 2 ? 1 : burst ? 2 : size_t.max;
    }
    auto g = walked(["fan", "disk"], ["tick #", "load #", "fan # rpm low"], programOf, messageOf);
    const c = g.changedRows(10);
    assert(c.length == 1 && c[0].template_ == "fan # rpm low", c.length ? c[0]
        .template_ : "none");
    assert(c[0].echoes == 2 && c[0].alike == 0, "the tick and the load thinned by it");
}

@("changes, changed: two bursts of a program far apart are two rows; a template of two levels one, counted whole")
unittest
{
    // a tick every 10 records; "low" bursts at 1000..1499, "hot" at 7000..7499 (every 5 records each); "retry #"
    // is written as two messages (two levels) of one template, every 50 records up to 2000
    size_t[] programOf, messageOf;
    foreach (pos; 0 .. 10_000)
    {
        programOf ~= 0;
        messageOf ~= pos % 10 == 0 ? 0 : pos >= 1000 && pos < 1500 && pos % 5 == 1 ? 1 : pos >= 7000 && pos < 7500
            && pos % 5 == 1 ? 2 : pos < 2000 && pos % 50 == 3 ? 3 : pos < 2000 && pos % 50 == 4 ? 4 : size_t.max;
    }
    auto j = walked(["fan"], ["tick #", "low #", "hot #", "retry #", "retry #"], programOf, messageOf);
    assert(j.programTemplates.length == 4, "the two levels of retry one template");
    const c = j.changedRows(10);
    import std.algorithm.searching : canFind, countUntil;
    import std.algorithm.iteration : map;

    auto names = c.map!(r => r.template_);
    assert(names.canFind("low #") && names.canFind("hot #"), "far apart: rows of their own");
    const retry = names.countUntil("retry #");
    assert(retry >= 0, "a row of the two levels");
    assert(c[retry].count == 80, "both levels counted");
}

@("changes, changed: a burst ranks above a few records all at one place, sure as both are to depart")
unittest
{
    // a tick every 2 records; a dump of 9 at the start; a warning every 4 records in 2000..2999
    size_t[] programOf, messageOf;
    foreach (pos; 0 .. 10_000)
    {
        programOf ~= 0;
        messageOf ~= pos % 2 == 0 ? 0 : pos < 18 ? 1 : pos >= 2000 && pos < 3000 && pos % 4 == 1 ? 2 : size_t.max;
    }
    auto g = walked(["fan"], ["tick #", "dump # # #", "fan # rpm low"], programOf, messageOf);
    const c = g.changedRows(10);
    assert(c.length == 2 && c[0].template_ == "fan # rpm low" && c[1].template_ == "dump # # #");
}
