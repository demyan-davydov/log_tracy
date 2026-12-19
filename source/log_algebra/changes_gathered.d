//! What the passes of changes (log_algebra/changes) gather of a set, the input of its rules (changes_news,
//! changes_changed, changes_quiet), and the constants of those rules (significance, pace): its programs with their
//! processes and the times of their records, its messages (a template of a program and a level) and the templates
//! of each program, its levels together. Gathered in four steps: the programs, filled by changes() from its pass by
//! program (their records, processes, times: Program.seen, Process.seen, Quiet.add), then over the positions of the
//! set tally (the records of each program and message), join (the templates of each program) and walk (each record
//! in turn, against the counts tallied); walkedAll tells the walk took what was tallied. The rules read it and
//! change nothing.
module log_algebra.changes_gathered;

import log_algebra.table : Cell;

package:

enum none = size_t.max; // no program, message or template: a place in none of them

// The rules of changes: the chance below which a lead is news (each test of its kind), and `pace`: how many gaps of
// its own a message reaches to the others near it (the one count of the trial ones left: the reach of a row, not a
// test; docs/stories/scripts.md)
enum significance = 0.01, pace = 3.0;

// The times of a program's records as they go, in the order of their numbers: how many have one, the first, the
// most time so far and its longest gap past it (a time going back makes no gap: the rule of gap_runs.gapRunsOf), so
// its life is from its first time to its most, the span its gaps are measured in
struct Quiet
{
    bool timed; // a record with a time seen
    size_t times; // its records with a time: the gaps are between them
    long firstNs; // of its first record with one
    long most; // the most time so far
    long longest; // the longest gap
    uint resumed; // the number of the first record after it

    void add(uint record, long ns) pure nothrow @nogc
    {
        ++times;
        if (!timed)
        {
            timed = true;
            firstNs = most = ns;
            return;
        }
        if (ns > most)
        {
            if (ns - most > longest)
            {
                longest = ns - most;
                resumed = record;
            }
            most = ns;
        }
    }
}

// A program: its records (`count`, of the grouping by program), the first and last of them by position in the set
// (`firstAt`, `lastAt`) and by number in the log (`first`, `last`), the gaps of their times, its processes in the
// order of their first records; `taken`: those of its records the walk of the messages takes (tallied), the whole of
// it for the test of changed
struct Program
{
    immutable(Cell)[] who;
    size_t count;
    size_t firstAt, lastAt;
    uint first, last;
    Quiet quiet;
    Process[] processes;
    bool any; // a record of it seen
    size_t taken;

    // the whole set as one program
    static Program whole(const imported!"log_algebra.numbers".RecordNumbers numbers)
    {
        const total = numbers.length;
        Program p;
        p.count = total;
        p.seen(0, numbers.at(0));
        p.seen(total - 1, numbers.at(total - 1));
        return p;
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

// A message: a template of a program and a level; its records in all (`total`, tallied before the walk) and walked
// so far (`walked`), the first and last of them by position in the set (`firstAt`, `lastAt`) and by number in the
// log (`first`, `last`); its template of its program (`programTemplate`), followed for changed
struct Message
{
    string template_;
    string level; // null without levels
    size_t total;
    size_t program = none; // its place in Gathered.programs: of its first record
    size_t programTemplate = none; // its place in Gathered.programTemplates
    size_t walked;
    size_t firstAt, lastAt;
    uint first, last;

    void seen(size_t pos, uint number) pure nothrow @nogc
    {
        if (walked++ == 0)
        {
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
    }
}

// A template of a program, its levels together, followed against the rest of its program by the two-sample test:
// its records in all (`total`) and walked so far (`walked`), the first and last of them as of Message; where it
// departs most from the rest so far: the distance of the shares, its record by position and number, its records by
// then, as many as the rest would give
struct ProgramTemplate
{
    string template_;
    size_t program;
    size_t total;
    size_t walked;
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
            const restShare = cast(double) (programBefore - walked) / rest;
            const size_t[2] by = [walked, walked + 1];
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
        if (walked++ == 0)
        {
            firstAt = pos;
            first = number;
        }
        lastAt = pos;
        last = number;
    }
}

// What the passes gathered of a set: tally, join, walk in that order (the module comment)
struct Gathered
{
    size_t total; // records of the set
    bool leveled; // the set has levels: a start is news if loud
    bool byProgram; // the programs are values of `per`; else one, the whole set, and no quiet ones
    Program[] programs;
    Message[] messages;
    ProgramTemplate[] programTemplates; // made by join
    bool timed; // a record of the set has a time: firstNs, lastNs and Program.quiet hold
    long firstNs, lastNs; // the time of the first record of the set with one, the most time of them
    size_t[] walkedOf; // of each program, its records walked so far

    // Tallies, before the walk, a record of the program `program` (a place in programs), of the message `message` (a
    // place in messages; none: of none), in the order of the set: the walk then takes the same records
    void tally(size_t program, size_t message) pure nothrow
    {
        ++programs[program].taken;
        if (message == none)
            return;
        auto m = &messages[message];
        if (m.program == none)
            m.program = program;
        ++m.total;
    }

    // Makes the templates of each program, of the messages tallied: a template of two levels is one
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
                m.programTemplate = *f;
            else
            {
                m.programTemplate = of[key] = programTemplates.length;
                programTemplates ~= ProgramTemplate(m.template_, m.program);
            }
            programTemplates[m.programTemplate].total += m.total;
        }
    }

    // Walks the record `number` at `pos` as tallied
    void walk(size_t pos, uint number, size_t program, size_t message) pure nothrow
    {
        if (walkedOf.length < programs.length)
            walkedOf.length = programs.length;
        const before = walkedOf[program]++;
        if (message == none)
            return;
        auto m = &messages[message];
        m.seen(pos, number);
        programTemplates[m.programTemplate].seen(pos, number, before, programs[program].taken);
    }

    // Whether the walk took each program's records as tallied
    bool walkedAll() const pure nothrow
    {
        foreach (p, ref program; programs)
            if ((p < walkedOf.length ? walkedOf[p] : 0) != program.taken)
                return false;
        return true;
    }
}

version (unittest)
{
    // A set walked as changes walks it: the program and the message (none) of each position, the programs named
    // `programs`, the messages of the templates `templates` (of no level), each of the program of its first record
    Gathered walked(string[] programs, string[] templates, size_t[] programOf, size_t[] messageOf)
    {
        Gathered g;
        g.total = programOf.length;
        g.byProgram = true;
        foreach (name; programs)
            g.programs ~= Program([immutable Cell(name)]);
        foreach (text; templates)
            g.messages ~= Message(text);
        foreach (pos, p; programOf)
        {
            ++g.programs[p].count;
            g.tally(p, messageOf[pos]);
        }
        g.join();
        foreach (pos, p; programOf)
        {
            g.programs[p].seen(pos, cast(uint) pos);
            g.walk(pos, cast(uint) pos, p, messageOf[pos]);
        }
        assert(g.walkedAll);
        return g;
    }

    // A set of `total` records of the programs named `names`, each from its first to its last record by position
    Gathered setOf(size_t total, string[] names, size_t[2][] spans, bool leveled = true)
    {
        Gathered g;
        g.total = total;
        g.leveled = leveled;
        g.byProgram = true;
        foreach (i, name; names)
        {
            auto p = Program([immutable Cell(name)]);
            p.count = spans[i][1] - spans[i][0] + 1;
            p.seen(spans[i][0], cast(uint) spans[i][0]);
            p.seen(spans[i][1], cast(uint) spans[i][1]);
            p.taken = p.count;
            g.programs ~= p;
        }
        return g;
    }

    // A message of the program `program` every `step` records from `from` to `to`, seen for started and stopped
    // alone (no template followed for changed)
    Message every(size_t program, string level, string text, size_t from, size_t to, size_t step)
    {
        Message m;
        m.template_ = text;
        m.level = level;
        m.total = (to - from) / step + 1;
        m.program = program;
        for (size_t pos = from; pos <= to; pos += step)
            m.seen(pos, cast(uint) pos);
        return m;
    }
}
