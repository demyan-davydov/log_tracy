//! The rule of started and stopped of changes (log_algebra/changes, its module comment the rule in words): of the
//! messages Gathered, those whose start (stop) is less likely than `significance` for one of its records spread
//! evenly, its kin near it tested with it; the messages of a program starting (stopping) near each other one row.
//! Near is `pace` gaps of a message's own; kin are near by the pace of the sparser of the two. The others of its
//! program near a message are counted in their sorted edges (Edges) and its kin are looked for in its groups of
//! templates a word apart at one place, so the cost is m log m for m messages plus the square of each such group
//! (many names in one place of a template); `stopIfCancelled` stops it between messages.
module log_algebra.changes_news;

import log_algebra.changes_gathered : Gathered;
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

package:

struct News
{
    NewsRow[] started, stopped;
}

// started and stopped of `gathered`, `top` rows of each at most; `stopIfCancelled` called as it goes (null: none),
// to stop it by its throw
News news(ref const Gathered gathered, size_t top, scope void delegate() stopIfCancelled = null)
{
    import log_algebra.changes_gathered : significance;
    import std.algorithm.searching : canFind;
    import std.math : log;

    static immutable loudLevels = ["fatal", "error", "warn"];
    const near = Near(gathered);
    // the bound of -ln of the chance at `significance`, of each message on its own: the rows are ranked by it and cut
    // at `top` (over all the messages at once, Bonferroni, a rare message's start was past reach)
    const bound = log(1 / significance);
    Lead[] started, stopped;
    foreach (i, ref m; gathered.messages)
    {
        if (!near.tested[i])
            continue;
        if (stopIfCancelled !is null)
            stopIfCancelled();
        const edge = near.edge[i];
        const p = &gathered.programs[m.program];
        const t = cast(double) gathered.total;
        const p0 = p.firstAt / t, p1 = p.lastAt / t;
        // with its kin starting (stopping) near it: a template a word apart is the same message again, so a hang's
        // timeouts split over the names of a slot are judged as one
        const atStart = near.around(i, true), atStop = near.around(i, false);
        // by the set's clock, not its program's: a hang quiets its program as it stops the message. -ln of the chance
        // that its c records, spread evenly from its program's first record to the end of the set, come none before
        // its first, (1 - g0)^c; spread from the start of the set to its program's last, none after its last, g1^c
        const g0 = p0 < 1 ? (atStart.kinEdge - p0) / (1 - p0) : 0, g1 = p1 > 0 ? atStop.kinEdge / p1 : 1;
        const start = g0 <= 0 ? 0 : g0 >= 1 ? double.infinity : -atStart.kinRecords * log(1 - g0);
        const stop = g1 >= 1 ? 0 : g1 <= 0 ? double.infinity : -atStop.kinRecords * log(g1);
        // the other end as its own pace gives it: -ln of the chance of so long a gap after its last record (before
        // its first) for one writing at the rate of its own records, e^(-(c - 1) gap / span); a burst (all at once,
        // then none) is neither a start nor a stop, but changed
        const c = cast(double) m.walked;
        const own = edge.f1 > edge.f0 ? (c - 1) / (edge.f1 - edge.f0) : double.infinity;
        const headOwn = edge.f0 > 0 ? own * edge.f0 : 0, tailOwn = edge.f1 < 1 ? own * (1 - edge.f1) : 0;
        if (start > bound && tailOwn <= bound && (!gathered.leveled || loudLevels.canFind(m.level)))
            started ~= Lead(i, start, atStart.alike);
        if (stop > bound && headOwn <= bound)
            stopped ~= Lead(i, stop, atStop.alike);
    }
    return News(rows(gathered, near, started, true, top), rows(gathered, near, stopped, false, top));
}

private:

// A message news: its place in messages, -ln of its chance, how many others of its program start (stop) near it
struct Lead
{
    size_t m;
    double score;
    size_t alike;
}

// Where a message starts and stops as parts of the set, and how near it reaches
struct Edge
{
    double f0, f1, margin;
}

// The rows of the leads `leads`, the strongest first; another of its program starting (stopping) near one is in its
// row: its kin with their records (similar), the others counted (alike, near it whether news or not); past `top`
// rows a message only joins one of them
NewsRow[] rows(ref const Gathered gathered, ref const Near near, Lead[] leads, bool start, size_t top)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import std.math : abs;

    // by its chance shared among the messages of its row: many of a program at once are a phase of it (a boot, a
    // mode), each of them less news than one alone; a few at once (the requests of a hang) stay up
    leads.sort!((x, y) => x.score / (1 + x.alike) > y.score / (1 + y.alike), SwapStrategy.stable);
    NewsRow[] out_;
    Lead[] heads;
    foreach (ref r; leads)
    {
        const m = &gathered.messages[r.m];
        const at = near.at(r.m, start);
        bool joined;
        foreach (k, ref h; heads)
        {
            if (gathered.messages[h.m].program != m.program)
                continue;
            // its kin near it (as they were counted with it) in its row; another template near the head by the
            // head's own pace, counted in its alike already
            const kin = near.kin(r.m, h.m);
            if (kin ? !near.kinNear(r.m, h.m, start) : abs(at - near.at(h.m, start)) >= near.edge[h.m].margin)
                continue;
            joined = true;
            if (kin)
            {
                // the row counts the records of all its kin, from the first to the last of them: ten hosts that stop
                // answering are as many answers as they gave
                auto o = &out_[k];
                ++o.similar;
                o.count += m.walked;
                if (m.first < o.first)
                    o.first = m.first;
                if (m.last > o.last)
                    o.last = m.last;
            }
            break;
        }
        if (joined || out_.length == top)
            continue;
        heads ~= r;
        // what makes it news: its program wrote long before a start, writes on long after a stop (a stop with no such
        // record was passed over as the background)
        const program = &gathered.programs[m.program];
        NewsRow row;
        row.who = program.who;
        row.level = m.level;
        row.template_ = m.template_;
        row.count = m.walked;
        row.first = m.first;
        row.last = m.last;
        row.alike = r.alike;
        row.programFirst = program.first;
        row.programLast = program.last;
        out_ ~= row;
    }
    return out_;
}

// The messages tested (3 records walked or more: a pace) by their edges, and those near each: the others of its
// program by their sorted edges (Edges), its kin in the groups of its program's templates as long as it, a word
// apart at one place (a group of each place of its words: a kin shares one with it, one of its template at another
// level all of them)
struct Near
{
    bool[] tested;
    Edge[] edge;
    size_t[] programOf; // of each message
    string[][] words;
    size_t[] templateOf; // of each message: its template of its program, the same at another level
    Edges[] ofProgram; // of each program
    size_t[][] groups; // the kin groups: messages a word apart at one place
    size_t[][] groupsOf; // of each message: its kin groups, the first of them of its first place
    double[] records; // of each message: its records walked

    this(ref const Gathered gathered)
    {
        import log_algebra.changes_gathered : pace;
        import std.array : join, split;
        import std.conv : text;

        const t = cast(double) gathered.total;
        const n = gathered.messages.length;
        tested = new bool[n];
        programOf = new size_t[n];
        edge = new Edge[n];
        words = new string[][n];
        templateOf = new size_t[n];
        groupsOf = new size_t[][n];
        records = new double[n];
        auto programs = new size_t[][gathered.programs.length];
        size_t[string] groupOf, templateIds;
        foreach (i, ref m; gathered.messages)
        {
            if (m.walked < 3) // none of it walked (of no program), or fewer than 3: no pace
                continue;
            tested[i] = true;
            programOf[i] = m.program;
            records[i] = m.walked;
            const f0 = m.firstAt / t, f1 = m.lastAt / t;
            // its own pace: the mean gap of its records, as a part of the set; near is `pace` gaps
            edge[i] = Edge(f0, f1, pace * (f1 - f0) / (m.walked - 1));
            words[i] = m.template_.split(" ");
            programs[m.program] ~= i;
            templateOf[i] = templateIds.require(text(m.program, "\x01", m.template_), templateIds.length);
            // its words with the k-th one a hole (none without words: its template): the messages a word apart
            // there share the key
            foreach (k; 0 .. words[i].length ? words[i].length : 1)
            {
                auto hole = words[i].dup;
                if (hole.length)
                    hole[k] = "\x02";
                const key = text(m.program, "\x01", k, "\x01", hole.join("\x01"));
                const g = groupOf.require(key, groups.length);
                if (g == groups.length)
                    groups ~= null;
                groups[g] ~= i;
                groupsOf[i] ~= g;
            }
        }
        ofProgram = new Edges[gathered.programs.length];
        foreach (p, list; programs)
            ofProgram[p] = Edges(edge, list);
    }

    double at(size_t m, bool start) const => start ? edge[m].f0 : edge[m].f1;

    // Whether two messages are kin: as long, a word apart at most
    bool kin(size_t x, size_t y) const
    {
        if (words[x].length != words[y].length)
            return false;
        size_t apart;
        foreach (k; 0 .. words[x].length)
            if (words[x][k] != words[y][k] && ++apart > 1)
                return false;
        return true;
    }

    // Whether the message `x` starts (stops) near `y`, as kin are: by the pace of the sparser of the two, a rare one
    // near a frequent one as the frequent one near it
    bool kinNear(size_t x, size_t y, bool start) const
    {
        import std.math : abs;

        const w = edge[x].margin > edge[y].margin ? edge[x].margin : edge[y].margin;
        return abs(at(x, start) - at(y, start)) < w;
    }

    static struct Around
    {
        double kinRecords = 0; // the records of it and its kin near it
        double kinEdge; // the first start (the last stop) of them
        size_t alike; // the others of its program near it by its own pace, not its kin
    }

    // What starts (stops) near the message `m`: its kin (kinNear), and the others of its program
    Around around(size_t m, bool start) const
    {
        import std.math : abs;

        const a = at(m, start), w = edge[m].margin;
        auto r = Around(0, a, 0);
        size_t kinOwn; // its kin and it within its own margin: of the others near it, not alike
        foreach (k, g; groupsOf[m])
            foreach (x; groups[g])
            {
                if (k > 0 && templateOf[x] == templateOf[m])
                    continue; // its template at another level: in each of its groups, counted in the first
                if (abs(at(x, start) - a) < w)
                    ++kinOwn;
                if (!kinNear(x, m, start))
                    continue;
                r.kinRecords += records[x];
                if (start ? at(x, start) < r.kinEdge : at(x, start) > r.kinEdge)
                    r.kinEdge = at(x, start);
            }
        r.alike = ofProgram[programOf[m]].within(start, a - w, a + w) - kinOwn;
        return r;
    }
}

// Messages by their starts and by their stops, sorted: how many start (stop) within a span
struct Edges
{
    double[] starts, stops; // sorted

    this(const(Edge)[] edge, const(size_t)[] list)
    {
        import std.algorithm.sorting : sort;

        foreach (x; list)
        {
            starts ~= edge[x].f0;
            stops ~= edge[x].f1;
        }
        starts.sort();
        stops.sort();
    }

    // How many start (`start`; else stop) in (lo, hi)
    size_t within(bool start, double lo, double hi) const
    {
        import std.range : assumeSorted;

        auto sorted = (start ? starts : stops).assumeSorted;
        const from = sorted.length - sorted.upperBound(lo).length, to = sorted.lowerBound(hi).length;
        return to > from ? to - from : 0;
    }
}

version (unittest) import log_algebra.changes_gathered : every, setOf;

@("changes, news: a message started late is news if loud; a phase of its program starting together is one row")
unittest
{
    auto j = setOf(10_000, ["net", "gps"], [[0, 9999], [0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10);
    j.messages ~= every(0, "warn", "request # timed out", 6000, 9990, 100);
    j.messages ~= every(0, "info", "cache warm", 6000, 9990, 100); // quiet: not news
    foreach (text; ["fix acquired", "satellites # seen", "almanac loaded from #", "ephemeris age # s now"])
        j.messages ~= every(1, "warn", text, 5000, 9990, 50); // a phase of gps: four messages at once
    const c = j.news(10);
    assert(c.started.length == 2, "the request; the phase of gps one row");
    foreach (ref r; c.started)
        if (r.template_ == "request # timed out")
            assert(r.first == 6000 && r.programFirst == 0 && r.alike == 1, "the quiet one starts with it: not news, "
                ~ "but another message of its program");
        else
            assert(r.who[0] == Cell("gps") && r.alike == 3, r.template_);
}

@("changes, news: a start or a stop is news past what chance gives a message of its records spread evenly")
unittest
{
    auto j = setOf(10_000, ["net"], [[0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10);
    j.messages ~= every(0, "warn", "rare # late", 5000, 9000, 1000); // 5 records after half of its program: chance
    j.messages ~= every(0, "warn", "link # down", 9000, 9990, 30); // 34 in the last tenth: news
    j.messages ~= every(0, "info", "lease # held", 0, 5000, 1250); // 5 records, none after half: chance
    const c = j.news(10);
    assert(c.started.length == 1 && c.started[0].template_ == "link # down");
    assert(c.stopped.length == 0);
}

@("changes, news: messages a word apart stopping together are one row of their records all; the program goes on")
unittest
{
    auto j = setOf(10_000, ["dns"], [[0, 9999]]);
    j.messages ~= every(0, "info", "query id=#", 0, 9999, 50);
    foreach (k, host; ["a.net", "b.net", "c.net", "d.net"])
        j.messages ~= every(0, "debug", "answer " ~ host ~ " A #", k, 3000 + k, 100);
    const c = j.news(10);
    assert(c.stopped.length == 1, "one row for the four hosts");
    assert(c.stopped[0].similar == 3 && c.stopped[0].count == 4 * 31 && c.stopped[0].first == 0
        && c.stopped[0].last == 3003 && c.stopped[0].programLast == 9999);
    assert(c.started.length == 0);
}

@("changes, news: a message stopped as its program stops too is no news")
unittest
{
    auto j = setOf(10_000, ["disk"], [[0, 3100]]);
    j.messages ~= every(0, "info", "answer # done", 0, 3000, 100);
    assert(j.news(10).stopped.length == 0);
}

@("changes, news: stops by the throw of the check of a cancel, as it goes")
unittest
{
    import std.exception : assertThrown;

    auto j = setOf(10_000, ["net"], [[0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10);
    size_t calls;
    j.news(10, () { ++calls; });
    assert(calls > 0);
    assertThrown(j.news(10, () { throw new Exception("cancelled"); }));
}
