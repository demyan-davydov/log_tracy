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
//! - changed: its count per part (the set cut into parts of as many records) far from even (chi-square); the
//!   messages of a program present in the same parts (a burst writes many) are one row, with how many are `alike`;
//! - silent: a program whose last record is long before the end of the set; paused: one that writes often and goes
//!   quiet far longer than its usual gap, then goes on; restarted: one of more than one process (a column pid).
//! Three passes over the log: the groups by program and process (LogSource.group), the time of each record
//! (LogSource.timesOf), the groups by template, program and level; the rules are pure (Judged, Quiet). Memory: 4
//! bytes a record for each grouping and 16 for the times (each pass reports its own growth), the counts by part of
//! each message of 3 records or more. (A library of JS in log_script until 2026-12-19: twelve passes, the 20000
//! most frequent templates alone, the counts of a part estimated past its 4000 most frequent; moved here as one,
//! exact; docs/experiments/2026-12-18-mcp-assist.md.)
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

//! A message whose count changed over the parts of the set
struct ChangedRow
{
    immutable(Cell)[] who; //!< as of NewsRow
    string template_;
    size_t count; //!< of its records, of every level
    immutable(size_t)[] byPart; //!< its count in each part, Changes.parts of them
    size_t alike; //!< how many other messages of its program are in the same parts, in this row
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
    size_t parts; //!< the set was cut into, for changed
    NewsRow[] started, stopped;
    ChangedRow[] changed;
    SilentRow[] silent;
    PausedRow[] paused;
    RestartedRow[] restarted;
}

//! @returns what changes in `a`: its messages apart for each value of the columns `per` (none: the set one
//!   program, none of silent, paused, restarted), `top` rows of each kind; for changed the set is cut into parts of
//!   ceil(count / `parts`) records each (as many as that makes, Changes.parts, `parts` at most)
//! @throws CoreException: badArgument for a log without a text column, a column of `per` not there or named
//!   twice, `parts` or `top` of 0; logClosed; cancelled
Caveated!Changes changes(LogSources logs, const Caveated!ComputedRecords a, immutable(string)[] per,
    size_t parts = 8, size_t top = 10)
{
    import log_algebra.caveats : caveatsBy;
    import log_algebra.core_error : badArgument;
    import log_algebra.grouping : compile, GroupMark, Grouping;
    import log_algebra.key : namedTwice;
    import log_algebra.log_source : GroupKeep, RecordGroup;
    import std.algorithm.searching : any, canFind;

    enum op = "changes";
    if (parts == 0 || top == 0)
        throw badArgument(op, "no parts or no rows asked for", "ask for 1 part or more and 1 row or more");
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
    const size = (total + parts - 1) / parts;
    Judged judged;
    judged.total = total;
    judged.parts = (total + size - 1) / size;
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
    // (`celled` of LogSource.group), their counts by part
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
        judged.messages ~= Message(cellText(group.cells[0]), size_t.max, leveled ? cellText(group.cells[$ - 1]) : null,
            0, 0, 0, 0, 0, new size_t[judged.parts]);
    }
    auto record = groups.numbers.cursor;
    foreach (pos, g; groups.groupAt)
    {
        const number = record.front;
        record.popFront();
        if (g >= GroupMark.undecoded || message[g] == size_t.max)
            continue;
        auto m = &judged.messages[message[g]];
        if (m.count == 0) // its program: that of its first record, by the program of its position
            m.program = per.length ? programOfGroup[groupAt[pos]] : 0;
        m.seen(pos, number, pos / size);
    }
    return Caveated!Changes(judged.changes(top), caveats);
}

private:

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

// A message: a template of a program and a level, how many records, the first and last of them by position in the
// set (`firstAt`, `lastAt`) and by number in the log (`first`, `last`), its count in each part
struct Message
{
    string template_;
    size_t program; // its place in Judged.programs
    string level; // null without levels
    size_t count;
    size_t firstAt, lastAt;
    uint first, last;
    size_t[] byPart;

    void seen(size_t pos, uint number, size_t part)
    {
        if (count++ == 0)
        {
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
        ++byPart[part];
    }
}

// What the passes gathered, judged by the rules of changes: pure
struct Judged
{
    size_t total; // records of the set
    size_t parts; // the set was cut into: each Message.byPart as long
    bool leveled; // the set has levels: a start is news if loud
    bool byProgram; // the programs are values of `per`; else one, the whole set, and no quiet ones
    Program[] programs;
    Message[] messages;
    bool timed; // a record of the set has a time: firstNs, lastNs and Program.quiet hold
    long firstNs, lastNs; // the times of the first and last records of the set with one

    Changes changes(size_t top) const
    {
        Changes c;
        c.records = total;
        c.parts = parts;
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
        auto ofProgram = new size_t[][programs.length];
        foreach (i, ref m; messages)
        {
            const f0 = m.firstAt / t, f1 = m.lastAt / t;
            // its own pace: the mean gap of its records, as a part of the set; every margin below is `pace` gaps
            rows[i] = Row(i, f0, f1, pace * (f1 - f0) / (m.count - 1));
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
        foreach (ref r; rows)
        {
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

    // changed: the counts of a message (its levels together) by part far from even
    ChangedRow[] changedRows(size_t top) const
    {
        import std.algorithm.mutation : SwapStrategy;
        import std.algorithm.sorting : sort;

        static struct Row
        {
            size_t program;
            string template_;
            size_t count;
            size_t[] byPart;
            uint first, last;
            double score;
        }

        static struct Of
        {
            size_t program;
            string template_;
        }

        size_t[Of] of;
        Row[] rows;
        foreach (ref m; messages)
        {
            if (auto r = Of(m.program, m.template_) in of)
            {
                auto row = &rows[*r];
                row.count += m.count;
                row.byPart[] += m.byPart[];
                if (m.first < row.first)
                    row.first = m.first;
                if (m.last > row.last)
                    row.last = m.last;
                continue;
            }
            of[Of(m.program, m.template_)] = rows.length;
            rows ~= Row(m.program, m.template_, m.count, m.byPart.dup, m.first, m.last);
        }
        Row[] changed;
        foreach (ref row; rows)
        {
            const e = cast(double) row.count / parts;
            double chi = 0;
            foreach (x; row.byPart)
                chi += (x - e) * (x - e) / e;
            // even counts give a chi-square near parts - 1; keep the ones far past it
            if (chi > 4.0 * parts + 10)
            {
                row.score = chi;
                changed ~= row;
            }
        }
        changed.sort!((x, y) => x.score > y.score, SwapStrategy.stable);
        // the messages of a program in the same parts (a burst writes many) are one row: the strongest, how many alike
        static struct Same
        {
            size_t program;
            string present; // a part with records '1', one without '0'
        }

        size_t[Same] shownAt;
        ChangedRow[] out_;
        foreach (ref row; changed)
        {
            auto present = new char[row.byPart.length];
            foreach (k, x; row.byPart)
                present[k] = x > 0 ? '1' : '0';
            const same = Same(row.program, present.idup);
            if (auto k = same in shownAt)
            {
                ++out_[*k].alike;
                continue;
            }
            if (out_.length == top)
                continue;
            shownAt[same] = out_.length;
            out_ ~= ChangedRow(programs[row.program].who, row.template_, row.count, row.byPart.idup, 0, row.first,
                row.last);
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
    // A set of `total` records of the programs named `names`, each from its first to its last record by position
    Judged setOf(size_t total, size_t parts, string[] names, size_t[2][] spans, bool leveled = true)
    {
        Judged j;
        j.total = total;
        j.parts = parts;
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

    // A message of the program `program` every `step` records from `from` to `to`, counted by `parts` parts of `total`
    Message every(size_t program, string level, string text, size_t from, size_t to, size_t step, size_t total,
        size_t parts)
    {
        auto m = Message(text, program, level);
        m.byPart = new size_t[parts];
        const size = (total + parts - 1) / parts;
        for (size_t pos = from; pos <= to; pos += step)
            m.seen(pos, cast(uint) pos, pos / size);
        return m;
    }
}

@("changes, judged: a message started late at its pace is news, alone and loud; a quiet one and a phase are not")
unittest
{
    auto j = setOf(10_000, 8, ["net", "gps"], [[0, 9999], [0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10, 10_000, 8);
    j.messages ~= every(0, "warn", "request # timed out", 6000, 9990, 100, 10_000, 8);
    j.messages ~= every(0, "info", "cache warm", 6000, 9990, 100, 10_000, 8); // quiet: not news
    foreach (text; ["fix acquired", "satellites # seen", "almanac loaded from #", "ephemeris age # s now"])
        j.messages ~= every(1, "warn", text, 5000, 9990, 50, 10_000, 8); // a phase of gps: four messages at once
    const c = j.changes(10);
    assert(c.started.length == 1 && c.started[0].template_ == "request # timed out", c.started[0].template_);
    assert(c.started[0].first == 6000 && c.started[0].programFirst == 0);
    assert(c.started[0].alike == 1, "the quiet one starts with it: not news, but another message of its program");
}

@("changes, judged: messages a word apart stopping together are one row of their records all; the program goes on")
unittest
{
    auto j = setOf(10_000, 8, ["dns"], [[0, 9999]]);
    j.messages ~= every(0, "info", "query id=#", 0, 9999, 50, 10_000, 8);
    foreach (k, host; ["a.net", "b.net", "c.net", "d.net"])
        j.messages ~= every(0, "debug", "answer " ~ host ~ " A #", k, 3000 + k, 100, 10_000, 8);
    const c = j.changes(10);
    assert(c.stopped.length == 1, "one row for the four hosts");
    assert(c.stopped[0].similar == 3 && c.stopped[0].count == 4 * 31 && c.stopped[0].first == 0
        && c.stopped[0].last == 3003 && c.stopped[0].programLast == 9999);
    assert(c.started.length == 0);
}

@("changes, judged: a message stopped as its program stops too is no news")
unittest
{
    auto j = setOf(10_000, 8, ["disk"], [[0, 3100]]);
    j.messages ~= every(0, "info", "answer # done", 0, 3000, 100, 10_000, 8);
    assert(j.changes(10).stopped.length == 0);
}

@("changes, judged: a count far from even over the parts is changed; messages of a program in the same parts one row")
unittest
{
    auto j = setOf(8000, 8, ["fan"], [[0, 7999]]);
    j.messages ~= every(0, "info", "tick #", 0, 7999, 10, 8000, 8); // even: no change
    j.messages ~= every(0, "warn", "fan # rpm low", 2000, 2999, 2, 8000, 8); // a burst in part 2
    j.messages ~= every(0, "warn", "fan # rpm retry", 2001, 2999, 4, 8000, 8); // the same parts
    const c = j.changes(10);
    assert(c.changed.length == 1 && c.changed[0].template_ == "fan # rpm low" && c.changed[0].alike == 1);
    assert(c.changed[0].byPart == [0, 0, 500, 0, 0, 0, 0, 0]);
}

@("changes, judged: a program silent long before the end, one paused and going on, one of a new process")
unittest
{
    enum second = 1_000_000_000L;
    auto j = setOf(1000, 8, ["a", "b", "c"], [[0, 999], [0, 999], [0, 999]]);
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
