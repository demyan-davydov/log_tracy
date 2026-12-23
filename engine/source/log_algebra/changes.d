//! What changes in a record set over its course (changes), for a model looking for a fault in a log whose steady
//! messages are its background: the messages (templates of the texts of the records, apart for each value of the
//! columns `per`) that started, stopped or changed their count, and the values of `per` (the programs) that went
//! silent, paused or restarted. Leads, not verdicts: a steady message is in none. A message of fewer than 3 records
//! is no message here. Each kind is a test against the steady way, a message (program) writing evenly at its own
//! rate, past a chance of 1 % (`significance`), so no count of records, gaps or parts is set by hand; `pace`, how
//! many of its own gaps a message reaches to the others near it, is the one count left, the reach of a row:
//! - started: its first record later than chance gives its records spread evenly from its program's first record
//!   to the end of the set, and no gap after its last past what its own pace gives (a burst is changed); of the
//!   level warn or louder when the set has levels. Stopped: likewise its last record earlier than chance gives,
//!   and no such gap before its first. By the first and last records of each message over the whole set (a rare one
//!   counts) and by the set's clock (a hang quiets its program as it stops the message); its kin (a template a word
//!   apart: a host, a name, a plural) near it are tested with it; the bound of each message on its own. The
//!   messages of one program near each other are one row: its kin with their records (`similar`), the others
//!   counted (`alike`: a phase, a boot, a mode); ranked by -ln of its chance shared among them (changes_news);
//! - changed: its records spread over the set otherwise than the rest of its program, by the two-sample test of
//!   Kolmogorov and Smirnov over all the messages (Bonferroni), its levels together, ranked by how far past the
//!   bound: no parts to cut a burst in two, and a program writing faster at a time speeds its messages with it.
//!   Those of a program departing near the same place are one row: `alike` the same way, `echoes` the other
//!   (changes_changed);
//! - silent: a program whose last record is earlier than chance gives one writing evenly over its life to the end
//!   of the set; paused: one of 2 gaps or more whose longest is longer than chance gives one of its gaps over its own
//!   life, then goes on; both with the bound over all the programs; restarted: one of more than one process (a column
//!   pid) (changes_quiet). Silent and paused are of times: none in a log without a Time column, the rest as ever.
//! Three passes over the log: the groups by program and process (LogSource.group), the time of each record
//! (LogSource.timesOf), the groups by template, program and level; what they gather (changes_gathered) the rules
//! read, pure. Memory: 4 bytes a record for each grouping and 16 for the times (each pass reports its own growth);
//! the fields of each message of 3 records or more and of each template of a program, 28 bytes a word of each such
//! message for its kin (changes_news), a count of each program.
//! (Until 2026-12-19 a library of JS in log_script, twelve passes; changed by the counts of 8 parts of the set and
//! trial counts for the other kinds: docs/stories/scripts.md, docs/experiments/2026-12-18-mcp-assist.md.)
module log_algebra.changes;

import log_algebra.caveats : Caveated;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_source : LogSources;
import log_algebra.table : Cell;

public import log_algebra.changes_beside : Beside;
public import log_algebra.changes_changed : ChangedRow;
public import log_algebra.changes_news : NewsRow;
public import log_algebra.changes_quiet : PausedRow, RestartedRow, SilentRow;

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
//!   program, none of silent, paused, restarted), `top` rows of each kind; of a log without a Time column none of silent
//!   and paused
//! @throws CoreException: badArgument for a log without a text column, a column of `per` not there or named
//!   twice, `top` of 0; logClosed; cancelled
Caveated!Changes changes(LogSources logs, const Caveated!ComputedRecords a, immutable(string)[] per,
    size_t top = 10)
{
    import log_algebra.caveats : caveatsBy;
    import log_algebra.changes_beside : BesideWalk;
    import log_algebra.changes_changed : changedRows;
    import log_algebra.changes_gathered : Gathered, Message, none, Process, Program;
    import log_algebra.changes_news : news, newsBytes;
    import log_algebra.changes_quiet : quietRows;
    import log_algebra.core_error : badArgument;
    import log_algebra.grouping : compile, GroupMark, Grouping;
    import log_algebra.key : namedTwice;
    import log_algebra.log_source : GroupKeep, RecordGroup;
    import log_core.column_lookup : firstTimeColumn;
    import std.algorithm.comparison : min;
    import std.algorithm.iteration : map;
    import std.algorithm.searching : any, canFind, countUntil, maxElement;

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
    Gathered gathered;
    gathered.total = total;
    gathered.leveled = leveled;
    gathered.byProgram = per.length > 0;

    // The programs: a group by program and process each, its program found by the values of `per` read back
    // (its first cells: the key of the program is a part of the key of the group); the program of each position
    immutable(uint)[] groupAt;
    size_t[] programOfGroup;
    size_t[string] named; // the programs by their values of `per` (cellsKey)
    if (per.length)
    {
        const compiled = compile(Grouping.byColumns(byPid ? per ~ "pid" : per), columns, source.reading.clock, op);
        const groups = source.group(a.value, compiled, GroupKeep.records, op);
        programOfGroup = new size_t[groups.groups.length];
        auto process = new size_t[groups.groups.length]; // its place among the processes of its program
        foreach (g, ref group; groups.groups)
        {
            const who = group.cells[0 .. per.length], key = cellsKey(who);
            auto found = key in named;
            const p = found ? *found : (named[key] = gathered.programs.length);
            if (!found)
            {
                Program program;
                program.who = who;
                gathered.programs ~= program;
            }
            programOfGroup[g] = p;
            gathered.programs[p].count += group.count;
            process[g] = gathered.programs[p].processes.length;
            Process proc;
            proc.pid = byPid ? group.cells[per.length] : Cell.init;
            gathered.programs[p].processes ~= proc;
        }
        // in the order of the numbers, as the positions; none of a log without a Time column: silent and paused alone
        // are of times
        const times = firstTimeColumn(columns) < 0 ? null : source.timesOf(a.value, op);
        if (times.length)
        {
            gathered.firstNs = times[0].ns;
            gathered.lastNs = times.map!(t => t.ns).maxElement; // the end of the set: its most time, as a program's
        }
        size_t t;
        auto record = groups.numbers.cursor;
        foreach (pos, g; groups.groupAt)
        {
            const number = record.front;
            record.popFront();
            if (g >= GroupMark.undecoded)
                continue;
            auto program = &gathered.programs[programOfGroup[g]];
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
        gathered.programs ~= Program.whole(a.value.numbers);

    // The messages: by template, program and level; the key cells of those of 3 records or more alone are read
    // (`celled` of LogSource.group); each followed against its program
    const levelOfPer = per.countUntil("level"); // apart for each level by `per` already: not a column twice
    const compiled = compile(Grouping.byTemplate(leveled && levelOfPer < 0 ? per ~ "level" : per), columns,
        source.reading.clock, op);
    const levelCell = 1 + (levelOfPer < 0 ? per.length : levelOfPer); // after the template
    const groups = source.group(a.value, compiled, GroupKeep.records, op, (const(RecordGroup)[] found) {
        uint[] kept;
        foreach (g, ref group; found)
            if (group.count >= 3)
                kept ~= cast(uint) g;
        return kept;
    });
    auto message = new size_t[groups.groups.length]; // a group: its message, or none
    message[] = none;
    foreach (g, ref group; groups.groups)
    {
        if (group.count < 3)
            continue;
        message[g] = gathered.messages.length;
        Message m;
        m.template_ = cellText(group.cells[0]);
        m.level = leveled ? cellText(group.cells[levelCell]) : null;
        gathered.messages ~= m;
    }
    // the program of the record at `pos`: none for one the grouping by program did not decode
    size_t programAt(size_t pos)
    {
        if (!per.length)
            return 0;
        return groupAt[pos] < GroupMark.undecoded ? programOfGroup[groupAt[pos]] : none;
    }

    // twice over the positions: the tally of the records the walk takes first, then the walk itself
    foreach (pos, g; groups.groupAt)
        if (g < GroupMark.undecoded && programAt(pos) != none)
            gathered.tally(programAt(pos), message[g]);
    gathered.join();
    auto record = groups.numbers.cursor;
    foreach (pos, g; groups.groupAt)
    {
        const number = record.front;
        record.popFront();
        if (g < GroupMark.undecoded && programAt(pos) != none)
            gathered.walk(pos, number, programAt(pos), message[g]);
    }
    assert(gathered.walkedAll, "a program's records walked are those tallied");
    Changes c;
    c.records = total;
    source.willBuild(op, newsBytes(gathered)); // the kin of the messages, past the passes
    const stopIfCancelled = () => source.stopIfCancelled(op);
    auto n = news(gathered, top, stopIfCancelled);
    c.started = n.started;
    c.stopped = n.stopped;
    c.changed = changedRows(gathered, top, stopIfCancelled);
    auto q = quietRows(gathered, top);
    c.silent = q.silent;
    c.paused = q.paused;
    c.restarted = q.restarted;
    // the strongest rows with the records of their app beside the change: one more walk over the positions
    BesideWalk beside;
    size_t programOf(const(Cell)[] who) => per.length ? named[cellsKey(who)] : 0;
    foreach (ref r; c.started[0 .. min($, besideRows)])
        beside.watch(programOf(r.who), r.first, &r.beside);
    foreach (ref r; c.stopped[0 .. min($, besideRows)])
        beside.watch(programOf(r.who), r.last + 1, &r.beside);
    foreach (ref r; c.changed[0 .. min($, besideRows)])
        beside.watch(programOf(r.who), r.at + 1, &r.beside);
    auto shown = groups.numbers.cursor;
    foreach (pos, g; groups.groupAt)
    {
        const number = shown.front;
        shown.popFront();
        if (g < GroupMark.undecoded && programAt(pos) != none)
            beside.seen(programAt(pos), number);
    }
    return Caveated!Changes(c, caveats);
}

private:

// The rows of started, stopped and changed each shown with the records of their app beside them (Beside): the
// others are counts alone, for the answer to stay short
enum size_t besideRows = 3;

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
