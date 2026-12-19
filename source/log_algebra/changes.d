//! What changes in a record set over its course (changes), for a model looking for a fault in a log whose steady
//! messages are its background: the messages (templates of the texts of the records, apart for each value of the
//! columns `per`) that started, stopped or changed their count, and the values of `per` (the programs) that went
//! silent, paused or restarted. Leads, not verdicts: a steady message is in none. A message of fewer than 3 records
//! is no message here; a program of few records is judged for none of silent, paused, restarted.
//! - started: none long before it, then at its own pace (the mean gap of its records) to the end of the set, in a
//!   program that wrote before it; alone (no more than two other messages of its program start near it: many at
//!   once are a phase of the program); of the level warn or louder when the set has levels;
//! - stopped: at its own pace from the start of the set, then none far longer than its gap while its program goes
//!   on; alone likewise.
//! Both go by the first and last records of each message over the whole set, so a rare one counts (turnstone of
//! mcp-eval: 20 timeouts in 1.3 million records), and by its own pace, not by parts of the set: news near the end
//! of a set (a stream) counts. They are ranked by how unlikely so late a start (early a stop) is for a message
//! spread evenly: (1 - f)^c of its c records after the point f. A template a word apart from another (a host, a
//! name, a plural) is the same message again: no other message of a phase, and those of one program starting
//! (stopping) together are one row, its count and records theirs all (`similar`; redstart, wheatear of mcp-eval);
//! - changed: its records spread over the set otherwise than the other records of its program, by the two-sample
//!   test of Kolmogorov and Smirnov (the most distance D of the two shares so far, past what chance gives at 1 %
//!   over all the messages), its levels together, ranked by how far D is past that bound: no parts to cut a burst in two, and a program
//!   writing faster at a time (a boot, a busy phase) speeds its messages along with it, none of them changed for
//!   it. The messages of a program that depart from it near the same place are one row, the strongest: `alike`
//!   those the same way (a burst writes many), `echoes` the other way (while one bursts, the program's others are a
//!   smaller share of it). Near is the margin of started: 3 gaps of the message's own. The bound needs about 7
//!   records of a message at least (D is 1 at most): a rarer one is a lead of started or stopped alone;
//! - silent: a program whose last record is long before the end of the set; paused: one that writes often and goes
//!   quiet far longer than its usual gap, then goes on; restarted: one of more than one process (a column pid).
//! Three passes over the log: the groups by program and process (LogSource.group), the time of each record
//! (LogSource.timesOf), the groups by template, program and level; the rules are pure (Judged, Quiet). Memory: 4
//! bytes a record for each grouping and 16 for the times (each pass reports its own growth); the fields of each
//! message of 3 records or more and of each template of a program, a count of each program. (A library of JS in log_script until 2026-12-19: twelve passes, the 20000 most
//! frequent templates alone; changed by the counts of 8 parts of the set, a chi-square, until the same day: a burst
//! on a border of parts was cut in two, and a part written faster made its steady messages look changed;
//! docs/experiments/2026-12-18-mcp-assist.md.)
module log_algebra.changes;

import log_algebra.caveats : Caveated;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_source : LogSources;
import log_algebra.table : Cell;

//! A message that started or stopped (changes)
struct NewsRow
{
    immutable(Cell)[] who; //!< the values of the columns `per`, in their order (none without them)
    string level; //!< null for a set without levels
    string template_;
    size_t count; //!< of its records, and of those of its similar ones
    uint first, last; //!< the numbers of its first and last records (of its similar ones too)
    size_t alike; //!< how many other messages of its program start (stop) with it
    size_t similar; //!< how many messages a word apart from it start (stop) with it, in this row
    uint programFirst, programLast; //!< the numbers of the first and last records of its program
}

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
}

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
    long usualGapNs; //!< the span of the set by its count of records
    uint resumedAt; //!< the number of its first record after the pause
}

//! A program with a new process
struct RestartedRow
{
    immutable(Cell)[] who;
    Cell pid, wasPid; //!< of the new process, of its first one
    uint lastOfOld, firstOfNew; //!< the numbers of the last record of the first process, the first of the new
}

//! What changes: `top` rows of each kind at most, the strongest first (restarted: by its new process). Record
//! numbers are of the log of the set; `who` the values of `per` as given to changes
struct Changes
{
    size_t records; //!< of the set
    NewsRow[] started, stopped;
    ChangedRow[] changed;
    SilentRow[] silent;
    PausedRow[] paused;
    RestartedRow[] restarted;
}

//! @returns what changes in `a`: its messages apart for each value of the columns `per` (none: the set one
//!   program, none of silent, paused, restarted), `top` rows of each kind
//! @throws CoreException: badArgument for a log without a text column, a column of `per` not there or named
//!   twice, `top` of 0; logClosed; cancelled
Caveated!Changes changes(LogSources logs, const Caveated!ComputedRecords a, immutable(string)[] per,
    size_t top = 10)
{
    import log_algebra.caveats : caveatsBy;
    import log_algebra.core_error : badArgument;
    import log_algebra.grouping : compile, GroupMark, Grouping;
    import log_algebra.key : namedTwice;
    import log_algebra.log_source : GroupKeep, RecordGroup;
    import std.algorithm.searching : any, canFind;

    enum op = "changes";
    if (top == 0)
        throw badArgument(op, "no rows asked for", "ask for 1 row or more");
    if (auto twice = namedTwice(per))
        throw badArgument(op, "the column " ~ twice ~ " is named twice", "name each column of the program once");
    auto source = logs.of(a.value.reading.log.log, op);
    const caveats = caveatsBy(a, source.reading);
    const total = a.value.numbers.length;
    if (total == 0)
        return Caveated!Changes(Changes.init, caveats);
    const columns = source.columns;
    const leveled = columns.any!(c => c.id == "level");
    const byPid = per.length && !per.canFind("pid") && columns.any!(c => c.id == "pid");
    Judged judged;
    judged.total = total;
    judged.leveled = leveled;
    judged.byProgram = per.length > 0;

    // The programs: a group by program and process each, its program found by the values of `per` read back
    // (its first cells: the key of the program is a part of the key of the group); the program of each position
    immutable(uint)[] groupAt;
    size_t[] programOfGroup;
    if (per.length)
    {
        const compiled = compile(Grouping.byColumns(byPid ? per ~ "pid" : per), columns, source.reading.clock, op);
        const groups = source.group(a.value, compiled, GroupKeep.records, op);
        size_t[string] named;
        programOfGroup = new size_t[groups.groups.length];
        auto process = new size_t[groups.groups.length]; // its place among the processes of its program
        foreach (g, ref group; groups.groups)
        {
            const who = group.cells[0 .. per.length], key = cellsKey(who);
            auto found = key in named;
            const p = found ? *found : (named[key] = judged.programs.length);
            if (!found)
                judged.programs ~= Program(who);
            programOfGroup[g] = p;
            judged.programs[p].count += group.count;
            process[g] = judged.programs[p].processes.length;
            judged.programs[p].processes ~= Process(byPid ? group.cells[per.length] : Cell.init);
        }
        const times = source.timesOf(a.value, op); // in the order of the numbers, as the positions
        if (times.length)
        {
            judged.timed = true;
            judged.firstNs = times[0].ns;
            judged.lastNs = times[$ - 1].ns;
            foreach (ref p; judged.programs)
                p.quiet.gap = pauseGap(judged.lastNs - judged.firstNs, p.count);
        }
        size_t t;
        auto record = groups.numbers.cursor;
        foreach (pos, g; groups.groupAt)
        {
            const number = record.front;
            record.popFront();
            if (g >= GroupMark.undecoded)
                continue;
            auto program = &judged.programs[programOfGroup[g]];
            program.seen(pos, number);
            program.processes[process[g]].seen(number);
            while (t < times.length && times[t].record < number)
                ++t;
            if (t < times.length && times[t].record == number)
                program.quiet.add(number, times[t].ns);
        }
        groupAt = groups.groupAt;
    }
    else
        judged.programs ~= Program.whole(a.value.numbers);

    // The messages: by template, program and level; the key cells of those of 3 records or more alone are read
    // (`celled` of LogSource.group); each followed against its program
    const compiled = compile(Grouping.byTemplate((per ~ (leveled ? ["level"] : [])).idup), columns, source.reading.clock, op);
    const groups = source.group(a.value, compiled, GroupKeep.records, op, (const(RecordGroup)[] found) {
        uint[] kept;
        foreach (g, ref group; found)
            if (group.count >= 3)
                kept ~= cast(uint) g;
        return kept;
    });
    auto message = new size_t[groups.groups.length]; // a group: its message, or none (size_t.max)
    message[] = size_t.max;
    foreach (g, ref group; groups.groups)
    {
        if (group.count < 3)
            continue;
        message[g] = judged.messages.length;
        judged.messages ~= Message(cellText(group.cells[0]), leveled ? cellText(group.cells[$ - 1]) : null);
    }
    // the program of the record at `pos`: none for one the grouping by program did not decode
    size_t programAt(size_t pos)
    {
        if (!per.length)
            return 0;
        return groupAt[pos] < GroupMark.undecoded ? programOfGroup[groupAt[pos]] : none;
    }

    // twice over the positions: the counts of the records the walk takes first, then the walk itself
    foreach (pos, g; groups.groupAt)
        if (g < GroupMark.undecoded && programAt(pos) != none)
            judged.count(programAt(pos), message[g]);
    judged.join();
    auto record = groups.numbers.cursor;
    foreach (pos, g; groups.groupAt)
    {
        const number = record.front;
        record.popFront();
        if (g < GroupMark.undecoded && programAt(pos) != none)
            judged.step(pos, number, programAt(pos), message[g]);
    }
    assert(judged.walkedAll, "a program's records walked are those counted");
    return Caveated!Changes(judged.changes(top), caveats);
}

private:

enum none = size_t.max; // no program, message or template: a place in none of them

// The longest a program writing `count` records over `spanNs` may be quiet without a pause: far past its usual gap
long pauseGap(long spanNs, size_t count) pure nothrow @nogc
{
    enum leastNs = 3_000_000_000L;
    const usual = count ? spanNs / cast(long) count : spanNs;
    return 20 * usual > leastNs ? 20 * usual : leastNs;
}

// The runs of the times of a program's records, in the order of their numbers, where none comes more than `gap`
// after the most time of its run so far: the rule of gap_runs.gapRunsOf (a time going back makes no gap), kept
// here as it goes because the gap of each program is its own; and its last time
struct Quiet
{
    long gap;
    bool timed; // a record with a time seen
    long lastNs; // of its last record with one
    long most; // the most time of the run going
    size_t runs;
    long longest; // the longest gap between two runs
    uint resumed; // the number of the first record after it

    void add(uint record, long ns) pure nothrow @nogc
    {
        lastNs = ns;
        if (!timed)
        {
            timed = true;
            most = ns;
            runs = 1;
            return;
        }
        if (ns > most + gap)
        {
            ++runs;
            if (ns - most > longest)
            {
                longest = ns - most;
                resumed = record;
            }
        }
        if (ns > most)
            most = ns;
    }
}

// A program: how many records, the first and last of them by position in the set (`firstAt`, `lastAt`) and by
// number in the log (`first`, `last`), the runs of their times, its processes in the order of their first records
struct Program
{
    immutable(Cell)[] who;
    size_t count;
    size_t firstAt, lastAt;
    uint first, last;
    Quiet quiet;
    Process[] processes;
    bool any; // a record of it seen
    size_t stepped; // its records the walk of the messages takes (Judged.count), its whole for the test of changed

    // the whole set as one program
    static Program whole(const imported!"log_algebra.numbers".RecordNumbers numbers)
    {
        const total = numbers.length;
        return Program(null, total, 0, total - 1, numbers.at(0), numbers.at(total - 1), Quiet.init, null, true);
    }

    void seen(size_t pos, uint number)
    {
        if (!any)
        {
            any = true;
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
    }
}

// A process of a program: its pid, the numbers of its first and last records
struct Process
{
    Cell pid;
    bool any; // a record of it seen
    uint first, last;

    void seen(uint number)
    {
        if (!any)
            first = number;
        any = true;
        last = number;
    }
}

// A message: a template of a program and a level; how many records in all (`total`, counted before the walk) and
// seen so far (`count`), the first and last of them by position in the set (`firstAt`, `lastAt`) and by number in
// the log (`first`, `last`); its template of its program (`follow`), followed for changed
struct Message
{
    string template_;
    string level; // null without levels
    size_t total;
    size_t program = none; // its place in Judged.programs: of its first record
    size_t follow = none; // its place in Judged.follows
    size_t count;
    size_t firstAt, lastAt;
    uint first, last;

    void seen(size_t pos, uint number) pure nothrow @nogc
    {
        if (count++ == 0)
        {
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
    }
}

// A template of a program, its levels together, followed against the rest of its program by the two-sample test:
// its records in all (`total`) and seen so far (`count`), the first and last of them as of Message; where it
// departs most from the rest so far: the distance of the shares, its record by position and number, its records by
// then, as many as the rest would give
struct Follow
{
    string template_;
    size_t program;
    size_t total;
    size_t count;
    size_t firstAt, lastAt;
    uint first, last;
    double shift = 0; // D: the most distance of its share of records so far from that of the rest of its program
    size_t atPos;
    uint at;
    size_t before;
    double expected = 0;

    // its record `number` at `pos`, after `programBefore` records of its program (its own among them; the
    // program's `programTotal` in all, `total` of them its own, both known before)
    void seen(size_t pos, uint number, size_t programBefore, size_t programTotal) pure nothrow @nogc
    {
        import std.math : abs;

        // the two shares just before this record and just after it: between two records of it the rest's share
        // only grows, so the farthest is at one of them
        const rest = programTotal > total ? programTotal - total : 0;
        if (rest > 0)
        {
            const restShare = cast(double) (programBefore - count) / rest;
            const size_t[2] by = [count, count + 1];
            foreach (mine; by)
            {
                const d = abs(cast(double) mine / total - restShare);
                if (d > shift)
                {
                    shift = d;
                    atPos = pos;
                    at = number;
                    before = mine;
                    expected = restShare * total;
                }
            }
        }
        if (count++ == 0)
        {
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
    }
}

// What the passes gathered, judged by the rules of changes: pure
struct Judged
{
    size_t total; // records of the set
    bool leveled; // the set has levels: a start is news if loud
    bool byProgram; // the programs are values of `per`; else one, the whole set, and no quiet ones
    Program[] programs;
    Message[] messages;
    Follow[] follows; // the templates of each program, made by join
    bool timed; // a record of the set has a time: firstNs, lastNs and Program.quiet hold
    long firstNs, lastNs; // the times of the first and last records of the set with one
    size_t[] programSeen; // of each program, its records walked so far (step)

    // Counts, before the walk, a record of the program `program` (a place in programs), of the message `message` (a
    // place in messages; none: of none), in the order of the set: the walk then takes the same records
    void count(size_t program, size_t message) pure nothrow
    {
        ++programs[program].stepped;
        if (message == none)
            return;
        auto m = &messages[message];
        if (m.program == none)
            m.program = program;
        ++m.total;
    }

    // Makes the templates of each program, of the messages counted: a template of two levels is one
    void join() pure
    {
        static struct Of
        {
            size_t program;
            string template_;
        }

        size_t[Of] of;
        foreach (ref m; messages)
        {
            if (m.program == none)
                continue;
            const key = Of(m.program, m.template_);
            if (auto f = key in of)
                m.follow = *f;
            else
            {
                m.follow = of[key] = follows.length;
                follows ~= Follow(m.template_, m.program);
            }
            follows[m.follow].total += m.total;
        }
    }

    // Walks the record `number` at `pos` as counted (count, then join)
    void step(size_t pos, uint number, size_t program, size_t message) pure nothrow
    {
        if (programSeen.length < programs.length)
            programSeen.length = programs.length;
        const before = programSeen[program]++;
        if (message == none)
            return;
        auto m = &messages[message];
        m.seen(pos, number);
        follows[m.follow].seen(pos, number, before, programs[program].stepped);
    }

    // Whether the walk took each program's records as counted
    bool walkedAll() const pure nothrow
    {
        foreach (p, ref program; programs)
            if ((p < programSeen.length ? programSeen[p] : 0) != program.stepped)
                return false;
        return true;
    }

    Changes changes(size_t top) const
    {
        Changes c;
        c.records = total;
        auto n = news(top);
        c.started = n.started;
        c.stopped = n.stopped;
        c.changed = changedRows(top);
        auto q = quietRows(top);
        c.silent = q.silent;
        c.paused = q.paused;
        c.restarted = q.restarted;
        return c;
    }

    static struct News
    {
        NewsRow[] started, stopped;
    }

    // started and stopped
    News news(size_t top) const
    {
        import std.algorithm.mutation : SwapStrategy;
        import std.algorithm.searching : canFind;
        import std.algorithm.sorting : sort;
        import std.array : split;
        import std.math : abs, log;

        enum pace = 3.0;
        static immutable loudLevels = ["fatal", "error", "warn"];
        static struct Row
        {
            size_t m; // its message
            double f0, f1, margin, score; // its first and last records as parts of the set, its margin
            size_t alike;
        }

        const t = cast(double) total;
        auto rows = new Row[messages.length];
        auto walked = new bool[messages.length];
        auto ofProgram = new size_t[][programs.length];
        foreach (i, ref m; messages)
        {
            if (m.count < 3) // none of it walked (of no program), or fewer than 3: no pace
                continue;
            const f0 = m.firstAt / t, f1 = m.lastAt / t;
            // its own pace: the mean gap of its records, as a part of the set; every margin below is `pace` gaps
            rows[i] = Row(i, f0, f1, pace * (f1 - f0) / (m.count - 1));
            walked[i] = true;
            ofProgram[m.program] ~= i;
        }
        auto words = new string[][messages.length];
        foreach (i, ref m; messages)
            words[i] = m.template_.split(" ");
        bool kin(size_t x, size_t y)
        {
            if (words[x].length != words[y].length)
                return false;
            size_t apart;
            foreach (k; 0 .. words[x].length)
                if (words[x][k] != words[y][k] && ++apart > 1)
                    return false;
            return true;
        }

        double at(ref const Row r, bool start) => start ? r.f0 : r.f1;
        // how many other messages of its program start (stop) within its margin, counted up to 3: many at once are
        // a phase (a row of more is not shown)
        size_t alike(ref const Row r, bool start)
        {
            size_t found;
            foreach (x; ofProgram[messages[r.m].program])
                if (x != r.m && abs(at(rows[x], start) - at(r, start)) < r.margin && !kin(x, r.m) && ++found > 2)
                    break;
            return found;
        }

        double programAt(size_t p, bool start) => (start ? programs[p].firstAt : programs[p].lastAt) / t;
        Row[] started, stopped;
        foreach (i, ref r; rows)
        {
            if (!walked[i])
                continue;
            const m = &messages[r.m];
            if (r.f0 > r.margin && 1 - r.f1 <= r.margin && programAt(m.program, true) < r.f0 - r.margin
                && (!leveled || loudLevels.canFind(m.level)))
            {
                auto s = r;
                s.alike = alike(r, true);
                s.score = -cast(double) m.count * log(1 - r.f0);
                started ~= s;
            }
            if (r.f0 <= r.margin && 1 - r.f1 > r.margin && programAt(m.program, false) > r.f1 + r.margin)
            {
                auto s = r;
                s.alike = alike(r, false);
                s.score = -cast(double) m.count * log(r.f1 > 1e-9 ? r.f1 : 1e-9);
                stopped ~= s;
            }
        }
        // the rows alone, the strongest first; the kin of one starting (stopping) with it are in its row; past `top`
        // rows a message only joins one of them
        NewsRow[] shown(Row[] list, bool start)
        {
            Row[] alone;
            foreach (ref r; list)
                if (r.alike <= 2)
                    alone ~= r;
            alone.sort!((x, y) => x.score > y.score, SwapStrategy.stable);
            NewsRow[] out_;
            Row[] heads;
            foreach (ref r; alone)
            {
                const m = &messages[r.m];
                bool joined;
                foreach (k, ref h; heads)
                    if (messages[h.m].program == m.program && kin(r.m, h.m)
                        && abs(at(r, start) - at(h, start)) < (r.margin > h.margin ? r.margin : h.margin))
                    {
                        // the row counts the records of all its kin, from the first to the last of them: ten hosts
                        // that stop answering are as many answers as they gave (redstart: 9 of ~90 read as a trifle)
                        auto o = &out_[k];
                        ++o.similar;
                        o.count += m.count;
                        if (m.first < o.first)
                            o.first = m.first;
                        if (m.last > o.last)
                            o.last = m.last;
                        joined = true;
                        break;
                    }
                if (joined || out_.length == top)
                    continue;
                heads ~= r;
                // what makes it news: its program wrote long before a start, writes on long after a stop (redstart,
                // wheatear of mcp-eval: a stop with no such record was passed over as the background)
                const program = &programs[m.program];
                out_ ~= NewsRow(program.who, m.level, m.template_, m.count, m.first, m.last, r.alike, 0,
                    program.first, program.last);
            }
            return out_;
        }

        return News(shown(started, true), shown(stopped, false));
    }

    // changed: the templates of a program whose records depart from the rest of it past what chance gives, ranked
    // by how far past (D less the most chance gives at its counts: an effect, not how sure, nor a few records all
    // at one place)
    ChangedRow[] changedRows(size_t top) const
    {
        import std.algorithm.mutation : SwapStrategy;
        import std.algorithm.sorting : sort;
        import std.math : abs, log, sqrt;

        enum significance = 0.01, pace = 3.0; // pace: the margin of started and stopped (news)
        static struct Row
        {
            size_t f; // its template of a program, a place in follows
            double margin; // `pace` gaps of its own, as positions
            bool ahead; // more of it by `at` than its program gives
            double past; // D past what chance gives at most at its counts: how far it departs for sure
        }

        // the bound of the statistic D sqrt(n r / (n + r)) (n its records, r the rest of its program) at
        // `significance` over all the templates tested at once (Bonferroni); its limit 2 exp(-2 x²)
        const bound = follows.length ? sqrt(-0.5 * log(significance / follows.length / 2)) : 0;
        Row[] changed;
        foreach (i, ref f; follows)
        {
            const stepped = programs[f.program].stepped;
            const rest = stepped > f.total ? stepped - f.total : 0;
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
        Row[] heads;
        ChangedRow[] out_;
        foreach (ref r; changed)
        {
            const f = &follows[r.f];
            bool joined;
            foreach (k, ref h; heads)
                if (follows[h.f].program == f.program && abs(cast(double) f.atPos - follows[h.f].atPos)
                    < (r.margin > h.margin ? r.margin : h.margin))
                {
                    if (r.ahead == h.ahead)
                        ++out_[k].alike;
                    else
                        ++out_[k].echoes;
                    joined = true;
                    break;
                }
            if (joined || out_.length == top)
                continue;
            heads ~= r;
            out_ ~= ChangedRow(programs[f.program].who, f.template_, f.total, f.at, f.before, f.expected, 0, 0,
                f.first, f.last);
        }
        return out_;
    }

    static struct QuietRows
    {
        SilentRow[] silent;
        PausedRow[] paused;
        RestartedRow[] restarted;
    }

    // silent, paused, restarted: of the programs, by the times of their records
    QuietRows quietRows(size_t top) const
    {
        import std.algorithm.mutation : SwapStrategy;
        import std.algorithm.sorting : sort;

        QuietRows q;
        if (!byProgram || !timed)
            return q;
        const span = lastNs - firstNs;
        foreach (ref p; programs)
        {
            if (p.count < 20 || !p.quiet.timed)
                continue;
            if (lastNs - p.quiet.lastNs > span / 10)
            {
                q.silent ~= SilentRow(p.who, p.count, lastNs - p.quiet.lastNs, p.last);
                continue;
            }
            // a pause: a program that writes often goes quiet far longer than its usual gap, then goes on
            if (p.count < 100 || p.quiet.runs < 2 || p.quiet.runs > 6)
                continue;
            q.paused ~= PausedRow(p.who, p.count, p.quiet.longest, span / cast(long) p.count, p.quiet.resumed);
        }
        q.silent.sort!((x, y) => x.silentForNs > y.silentForNs, SwapStrategy.stable);
        q.paused.sort!((x, y) => cast(double) x.pausedForNs / x.usualGapNs > cast(double) y.pausedForNs / y.usualGapNs,
            SwapStrategy.stable);
        // a restart: a program of more than one process, in the order of their first records
        foreach (ref p; programs)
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
}

// The values of the cells of `cells` as bytes they are told apart by: the key of a program among the groups by
// program and process
string cellsKey(const(Cell)[] cells)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.table : NoValue;
    import std.conv : to;
    import std.sumtype : match;

    string key;
    foreach (ref c; cells)
        key ~= c.match!((NoValue _) => "\x01", (long n) => "\x01#" ~ n.to!string, (string s) => "\x01'" ~ s,
            (ref const ComputedRecords _) => "\x01@");
    return key;
}

// The text of a cell of text (a template, a level); a number written out; null for no value
string cellText(ref const Cell c)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.table : NoValue;
    import std.conv : to;
    import std.sumtype : match;

    return c.match!((NoValue _) => null, (long n) => n.to!string, (string s) => s, (ref const ComputedRecords _) => null);
}

version (unittest)
{
    // A set walked as changes walks it: the program and the message (size_t.max: none) of each position, the
    // programs named `programs`, the messages of the templates `templates` (of no level), each of the program of
    // its first record
    Judged walked(string[] programs, string[] templates, size_t[] programOf, size_t[] messageOf)
    {
        Judged j;
        j.total = programOf.length;
        j.byProgram = true;
        foreach (name; programs)
            j.programs ~= Program([immutable Cell(name)]);
        foreach (text; templates)
            j.messages ~= Message(text);
        foreach (pos, p; programOf)
        {
            ++j.programs[p].count;
            j.count(p, messageOf[pos]);
        }
        j.join();
        foreach (pos, p; programOf)
        {
            j.programs[p].seen(pos, cast(uint) pos);
            j.step(pos, cast(uint) pos, p, messageOf[pos]);
        }
        assert(j.walkedAll);
        return j;
    }

    // A set of `total` records of the programs named `names`, each from its first to its last record by position
    Judged setOf(size_t total, string[] names, size_t[2][] spans, bool leveled = true)
    {
        Judged j;
        j.total = total;
        j.leveled = leveled;
        j.byProgram = true;
        foreach (i, name; names)
        {
            auto p = Program([immutable Cell(name)]);
            p.count = spans[i][1] - spans[i][0] + 1;
            p.seen(spans[i][0], cast(uint) spans[i][0]);
            p.seen(spans[i][1], cast(uint) spans[i][1]);
            j.programs ~= p;
        }
        return j;
    }

    // A message of the program `program` every `step` records from `from` to `to`, seen for started and stopped
    // alone (no template followed for changed)
    Message every(size_t program, string level, string text, size_t from, size_t to, size_t step)
    {
        auto m = Message(text, level, (to - from) / step + 1, program);
        for (size_t pos = from; pos <= to; pos += step)
            m.seen(pos, cast(uint) pos);
        return m;
    }
}

@("changes, judged: a message started late at its pace is news, alone and loud; a quiet one and a phase are not")
unittest
{
    auto j = setOf(10_000, ["net", "gps"], [[0, 9999], [0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10);
    j.messages ~= every(0, "warn", "request # timed out", 6000, 9990, 100);
    j.messages ~= every(0, "info", "cache warm", 6000, 9990, 100); // quiet: not news
    foreach (text; ["fix acquired", "satellites # seen", "almanac loaded from #", "ephemeris age # s now"])
        j.messages ~= every(1, "warn", text, 5000, 9990, 50); // a phase of gps: four messages at once
    const c = j.changes(10);
    assert(c.started.length == 1 && c.started[0].template_ == "request # timed out", c.started[0].template_);
    assert(c.started[0].first == 6000 && c.started[0].programFirst == 0);
    assert(c.started[0].alike == 1, "the quiet one starts with it: not news, but another message of its program");
}

@("changes, judged: messages a word apart stopping together are one row of their records all; the program goes on")
unittest
{
    auto j = setOf(10_000, ["dns"], [[0, 9999]]);
    j.messages ~= every(0, "info", "query id=#", 0, 9999, 50);
    foreach (k, host; ["a.net", "b.net", "c.net", "d.net"])
        j.messages ~= every(0, "debug", "answer " ~ host ~ " A #", k, 3000 + k, 100);
    const c = j.changes(10);
    assert(c.stopped.length == 1, "one row for the four hosts");
    assert(c.stopped[0].similar == 3 && c.stopped[0].count == 4 * 31 && c.stopped[0].first == 0
        && c.stopped[0].last == 3003 && c.stopped[0].programLast == 9999);
    assert(c.started.length == 0);
}

@("changes, judged: a message stopped as its program stops too is no news")
unittest
{
    auto j = setOf(10_000, ["disk"], [[0, 3100]]);
    j.messages ~= every(0, "info", "answer # done", 0, 3000, 100);
    assert(j.changes(10).stopped.length == 0);
}

@("changes, judged: a burst is changed where it departs most from its program; another of the program there one row")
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
    const c = j.changes(10);
    assert(c.changed.length == 1 && c.changed[0].template_ == "fan # rpm low" && c.changed[0].alike == 1,
        "the retry departs the same way there");
    assert(c.changed[0].at >= 2000 && c.changed[0].at <= 3000 && c.changed[0].before > c.changed[0].expected,
        "all of it came by the end of the burst, far more than its share of its program");
}

@("changes, judged: a message that keeps to its program is no change though the program writes twice as fast later")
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
    assert(j.changes(10).changed.length == 0);
}

@("changes, judged: the steady messages of a program thinned while another bursts are its echoes, no rows of their own")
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
    const c = walked(["fan", "disk"], ["tick #", "load #", "fan # rpm low"], programOf, messageOf).changes(10);
    assert(c.changed.length == 1 && c.changed[0].template_ == "fan # rpm low", c.changed.length ? c.changed[0]
        .template_ : "none");
    assert(c.changed[0].echoes == 2 && c.changed[0].alike == 0, "the tick and the load thinned by it");
}

@("changes, judged: two bursts of a program far apart are two rows; a template of two levels one, counted whole")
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
    assert(j.follows.length == 4, "the two levels of retry one template");
    const c = j.changes(10);
    import std.algorithm.searching : canFind;
    import std.algorithm.iteration : map;

    auto names = c.changed.map!(r => r.template_);
    assert(names.canFind("low #") && names.canFind("hot #"), "far apart: rows of their own");
    foreach (ref r; c.changed)
        if (r.template_ == "retry #")
            assert(r.count == 80, "both levels counted");
}

@("changes, judged: a burst ranks above a few records all at one place, sure as both are to depart")
unittest
{
    // a tick every 2 records; a dump of 9 at the start; a warning every 4 records in 2000..2999
    size_t[] programOf, messageOf;
    foreach (pos; 0 .. 10_000)
    {
        programOf ~= 0;
        messageOf ~= pos % 2 == 0 ? 0 : pos < 18 ? 1 : pos >= 2000 && pos < 3000 && pos % 4 == 1 ? 2 : size_t.max;
    }
    const c = walked(["fan"], ["tick #", "dump # # #", "fan # rpm low"], programOf, messageOf).changes(10);
    assert(c.changed.length == 2 && c.changed[0].template_ == "fan # rpm low" && c.changed[1].template_ == "dump # # #");
}

@("changes, judged: a program silent long before the end, one paused and going on, one of a new process")
unittest
{
    enum second = 1_000_000_000L;
    auto j = setOf(1000, ["a", "b", "c"], [[0, 999], [0, 999], [0, 999]]);
    j.timed = true;
    j.firstNs = 0;
    j.lastNs = 1000 * second;
    j.programs[0].count = 50;
    j.programs[1].count = 900;
    foreach (ref p; j.programs)
        p.quiet.gap = pauseGap(j.lastNs - j.firstNs, p.count);
    foreach (k; 0 .. 50) // a: silent from 200 s
        j.programs[0].quiet.add(cast(uint) k, k * 4 * second);
    foreach (k; 0 .. 1000) // b: every second but for 400..499 s
        if (k < 400 || k >= 500)
            j.programs[1].quiet.add(cast(uint) k, k * second);
    j.programs[2].count = 10;
    j.programs[2].processes = [Process(Cell(1L), true, 0, 400), Process(Cell(2L), true, 500, 999)];
    const c = j.changes(10);
    assert(c.silent.length == 1 && c.silent[0].who[0] == Cell("a") && c.silent[0].silentForNs == 804 * second);
    assert(c.paused.length == 1 && c.paused[0].who[0] == Cell("b") && c.paused[0].pausedForNs == 101 * second
        && c.paused[0].resumedAt == 500);
    assert(c.restarted.length == 1 && c.restarted[0].pid == Cell(2L) && c.restarted[0].wasPid == Cell(1L)
        && c.restarted[0].lastOfOld == 400 && c.restarted[0].firstOfNew == 500);
}
