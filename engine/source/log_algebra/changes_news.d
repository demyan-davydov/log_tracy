//! The rule of started and stopped of changes (log_algebra/changes, its module comment the rule in words): of the
//! messages Gathered, those whose start (stop) is less likely than `significance` for one of its records spread
//! evenly, its kin near it tested with it; the messages of a program starting (stopping) near each other one row.
//! Near is `pace` gaps of a message's own; kin are near by the pace of the sparser of the two. The others of its
//! program near a message are counted in their sorted edges (SortedEdges), its kin worked out once for all in its
//! groups of templates a word apart at one place: one sorted array of a hole a word of each message, a group a run
//! of it, a large group by its sorted edges too. The cost is h log h for h words of the messages, none of it the
//! square of a group (many names in one place of a template); `stopIfCancelled` stops it between groups and between
//! messages. Memory: 28 bytes a word of each message (its number, its hole while the kin are gathered) and about
//! 150 a message, the words once, told before (newsBytes).
module log_algebra.changes_news;

import log_algebra.changes_beside : Beside;
import log_algebra.changes_gathered : Gathered;
import log_algebra.table : Cell;

//! A message that started or stopped (changes)
struct NewsRow
{
    immutable(Cell)[] who; //!< the values of the columns `per`, in their order (none without them)
    string level; //!< null for a set without levels
    string template_; //!< of all its messages: * in place of a word its similar ones differ in
    size_t count; //!< of its records, and of those of its similar ones
    uint first, last; //!< the numbers of its first and last records (of its similar ones too)
    size_t alike; //!< how many other messages of its program start (stop) with it
    size_t similar; //!< how many messages a word apart from it start (stop) with it, in this row
    uint appFirst, appLast; //!< the numbers of the first and last records of its app (what writes it: the values of per); programFirst and programLast until 2026-12-20, renamed: "program" was the program of JS too
    Beside beside; //!< the records of its app at its start (stop), of the strongest rows alone (changes)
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
    const near = Near(gathered, stopIfCancelled);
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
        const atStart = near.around(i, End.start), atStop = near.around(i, End.stop);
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
    return News(rows(gathered, near, started, End.start, top, stopIfCancelled),
        rows(gathered, near, stopped, End.stop, top, stopIfCancelled));
}

// The room news(gathered) builds, roughly, to tell before it (LogSource.willBuild)
size_t newsBytes(ref const Gathered gathered) pure nothrow @nogc => Near.bytesOf(gathered);

private:

// The end of a message a rule looks at: its first record (a start) or its last (a stop)
enum End
{
    start,
    stop
}

// A message news: its place in messages, -ln of its chance, how many others of its program start (stop) near it
struct Lead
{
    size_t m;
    double score;
    size_t alike;
}

// Where a message starts (f0) and stops (f1) as parts of the set, and how near it reaches (margin, a part too)
struct Edge
{
    double f0, f1, margin;

    double at(End end) const pure nothrow @nogc => end == End.start ? f0 : f1;
}

// The open span (lo, hi) of a part of the set
struct Window
{
    double lo, hi;

    bool holds(double x) const pure nothrow @nogc => x > lo && x < hi;
}

// The rows of the leads `leads` (not changed), the strongest first; another of its program starting (stopping)
// near one is in its row: its kin with their records (similar), the others counted (alike, near it whether news or
// not); past `top` rows a message only joins one of them. `stopIfCancelled` as for news
NewsRow[] rows(ref const Gathered gathered, ref const Near near, const(Lead)[] leads, End end, size_t top,
    scope void delegate() stopIfCancelled = null)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;

    // by its chance shared among the messages of its row: many of a program at once are a phase of it (a boot, a
    // mode), each of them less news than one alone; a few at once (the requests of a hang) stay up
    auto ranked = leads.dup;
    ranked.sort!((x, y) => x.score / (1 + x.alike) > y.score / (1 + y.alike), SwapStrategy.stable);
    Headed[] out_;
    size_t[][size_t] headsOf; // of a program: its rows by their places in out_, in their order
    foreach (n, ref r; ranked)
    {
        if (stopIfCancelled !is null && n % 1024 == 0)
            stopIfCancelled();
        const m = &gathered.messages[r.m];
        bool joined;
        foreach (k; headsOf.get(m.program, null))
        {
            const h = out_[k].head;
            // its kin near it (as they were counted with it) in its row; another template near the head by the
            // head's own pace, counted in its alike already
            const kin = near.kin(r.m, h);
            if (kin ? !near.kinNear(r.m, h, end) : !near.marginOf(h, end).holds(near.edge[r.m].at(end)))
                continue;
            joined = true;
            if (kin)
            {
                // the row counts the records of all its kin, from the first to the last of them: ten hosts that stop
                // answering are as many answers as they gave
                auto o = &out_[k].row;
                ++o.similar;
                o.template_ = sharedTemplate(o.template_, m.template_);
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
        headsOf[m.program] ~= out_.length;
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
        row.appFirst = program.first;
        row.appLast = program.last;
        out_ ~= Headed(r.m, row);
    }
    NewsRow[] shown;
    foreach (ref o; out_)
        shown ~= o.row;
    return shown;
}

// The template of two messages of as many words: * in place of a word they differ in. A row named by one of its
// messages alone was read as a change of that one (docs/experiments/2026-12-22-no-log-tracy.md)
string sharedTemplate(string shared_, string other) pure
{
    import std.algorithm.iteration : splitter;

    // An empty template is one word, empty, as Near counts it: splitter gives none for it
    if (shared_.length == 0 || other.length == 0)
        return shared_ == other ? shared_ : "*";
    string starred;
    size_t at; // of the word in shared_
    size_t copied; // of shared_, up to it in starred
    auto others = other.splitter(' ');
    foreach (word; shared_.splitter(' '))
    {
        if (word != others.front && word != "*")
        {
            starred ~= shared_[copied .. at] ~ "*";
            copied = at + word.length;
        }
        at += word.length + 1;
        others.popFront();
    }
    return starred.length ? starred ~ shared_[copied .. $] : shared_;
}

// A row and the message at its head
struct Headed
{
    size_t head;
    NewsRow row;
}

// The messages tested (3 records walked or more: a pace) by their edges, and what is near each, at either end: the
// others of its program by their sorted edges (SortedEdges), its kin worked out once for all (gatherKin). Its kin
// are the messages of its program a word apart at one place, as long as it (and its template at another level): a
// group of each place of a template, the messages of its words but there. Near by `pace` gaps of a message's own;
// kin near by the pace of the sparser of the two (kinNear)
struct Near
{
    const(Gathered)* gathered;
    bool[] tested; // of each message
    Edge[] edge; // of each message tested
    uint[][] words; // of each message tested: its words as numbers, a number a word
    SortedEdges[] ofProgram; // of each program: its messages tested
    Kin[][2] kinAt; // of each end, of each message tested: its kin near it

    // The kin of a message near it at one end: their records, it among them, the first start (the last stop) of
    // them, and how many of them are within its own margin (of its program near it, not alike)
    static struct Kin
    {
        ulong records;
        double edge;
        size_t own;
    }

    // A message in its kin group of the place `place` of its words: the hash of its words but there (hashBut)
    static struct Hole
    {
        ulong hash;
        uint program, place, message;
    }

    this(ref const Gathered gathered, scope void delegate() stopIfCancelled = null)
    {
        import log_algebra.changes_gathered : pace;
        import std.algorithm.iteration : splitter;
        import std.algorithm.searching : count;

        this.gathered = &gathered;
        const t = cast(double) gathered.total;
        const n = gathered.messages.length;
        tested = new bool[n];
        edge = new Edge[n];
        words = new uint[][n];
        auto programs = new size_t[][gathered.programs.length];
        uint[const(char)[]] wordIds; // the words are slices of the templates: kept by them
        foreach (i, ref m; gathered.messages)
        {
            if (m.walked < 3) // none of it walked (of no program), or fewer than 3: no pace
                continue;
            assert(m.programTemplate != imported!"log_algebra.changes_gathered".none, "joined");
            tested[i] = true;
            const f0 = m.firstAt / t, f1 = m.lastAt / t;
            // its own pace: the mean gap of its records, as a part of the set; near is `pace` gaps (3 records at
            // least over as many positions: a margin above 0, well above the rounding of a part)
            edge[i] = Edge(f0, f1, pace * (f1 - f0) / (m.walked - 1));
            words[i] = new uint[m.template_.count(' ') + 1];
            size_t k;
            foreach (word; m.template_.splitter(' '))
                words[i][k++] = wordIds.require(word, cast(uint) wordIds.length);
            programs[m.program] ~= i;
        }
        ofProgram = new SortedEdges[gathered.programs.length];
        foreach (p, list; programs)
            ofProgram[p] = SortedEdges(edge, list);
        gatherKin(stopIfCancelled);
    }

    // The room Near(gathered) takes, roughly: 28 bytes a word of each message tested (its number, its hole while
    // the kin are gathered), about 150 more each (its edge, its kin at both ends, its place in the sorted edges)
    static size_t bytesOf(ref const Gathered gathered) pure nothrow @nogc
    {
        size_t bytes;
        foreach (ref m; gathered.messages)
        {
            if (m.walked < 3)
                continue;
            size_t words = 1;
            foreach (c; m.template_)
                words += c == ' ';
            bytes += words * (uint.sizeof + Hole.sizeof) + 150;
        }
        return bytes;
    }

    // The margin of the message `m` at `end`: within it is near it by its own pace (as SortedEdges.within counts the
    // others of its program: the same doubles)
    Window marginOf(size_t m, End end) const pure nothrow @nogc
    {
        const a = edge[m].at(end), w = edge[m].margin;
        return Window(a - w, a + w);
    }

    // Whether the messages `x` and `y` are near at `end` as kin are: either within the margin of the other, a rare
    // one near a frequent one as the frequent one near it
    bool kinNear(size_t x, size_t y, End end) const pure nothrow @nogc =>
        marginOf(y, end).holds(edge[x].at(end)) || marginOf(x, end).holds(edge[y].at(end));

    // Whether two messages are kin: as long, a word apart at most
    bool kin(size_t x, size_t y) const pure nothrow @nogc
    {
        if (words[x].length != words[y].length)
            return false;
        size_t apart;
        foreach (k; 0 .. words[x].length)
            if (words[x][k] != words[y][k] && ++apart > 1)
                return false;
        return true;
    }

    static struct Around
    {
        double kinRecords = 0; // the records of it and its kin near it
        double kinEdge; // the first start (the last stop) of them
        size_t alike; // the others of its program near it by its own pace, not its kin
    }

    // What starts (stops) near the message `m`: its kin (kinNear), and the others of its program
    Around around(size_t m, End end) const
    {
        const k = kinAt[end][m];
        const all = ofProgram[gathered.messages[m].program].within(end, marginOf(m, end));
        assert(all >= k.own, "its kin within its margin are of its program within it");
        return Around(k.records, k.edge, all - k.own);
    }

    // A hash of the words `words` but the one at `place` (none past them), and of how many there are
    static ulong hashBut(const(uint)[] words, size_t place) pure nothrow @nogc
    {
        ulong h = 0xcbf29ce484222325UL ^ words.length; // FNV-1a over the numbers of the words
        foreach (k, w; words)
            h = (h ^ (k == place ? uint.max : w)) * 0x100000001b3UL;
        return h;
    }

    // Works out the kin of each message tested near it (kinAt) from its edges: a hole of each place of its words
    // (one without words), sorted by its program, its place, the hash of its other words and those words, so a kin
    // group is a run of them, strangers of a hash apart. A group of a few by each pair, a larger one by its sorted
    // edges (gatherSorted), the same counts. `hashOf` and `pairsUpTo`: of a test, to give every hole one hash and
    // to take each way
    void gatherKin(scope void delegate() stopIfCancelled = null,
        ulong function(const(uint)[], size_t) pure nothrow @nogc hashOf = &hashBut, size_t pairsUpTo = 32)
    {
        import std.algorithm.sorting : sort;

        size_t places;
        foreach (i; 0 .. gathered.messages.length)
            places += tested[i] ? (words[i].length ? words[i].length : 1) : 0;
        Hole[] holes;
        holes.reserve(places);
        foreach (i, ref m; gathered.messages)
        {
            if (!tested[i])
                continue;
            foreach (k; 0 .. words[i].length ? words[i].length : 1)
                holes ~= Hole(hashOf(words[i], k), cast(uint) m.program, cast(uint) k, cast(uint) i);
        }
        if (stopIfCancelled !is null)
            stopIfCancelled();
        // the same key and the same words but at its place: one group
        int order(ref const Hole x, ref const Hole y)
        {
            if (x.program != y.program)
                return x.program < y.program ? -1 : 1;
            if (x.place != y.place)
                return x.place < y.place ? -1 : 1;
            if (x.hash != y.hash)
                return x.hash < y.hash ? -1 : 1;
            const a = words[x.message], b = words[y.message];
            if (a.length != b.length)
                return a.length < b.length ? -1 : 1;
            foreach (k; 0 .. a.length)
                if (k != x.place && a[k] != b[k])
                    return a[k] < b[k] ? -1 : 1;
            return 0;
        }

        holes.sort!((x, y) => order(x, y) < 0);
        foreach (end; [End.start, End.stop])
        {
            kinAt[end] = new Kin[gathered.messages.length];
            foreach (i; 0 .. gathered.messages.length)
                if (tested[i])
                    kinAt[end][i] = Kin(0, edge[i].at(end), 0);
        }
        size_t[] members;
        for (size_t from = 0, to; from < holes.length; from = to)
        {
            to = from + 1;
            while (to < holes.length && order(holes[from], holes[to]) == 0)
                ++to;
            const place = holes[from].place;
            if (to - from == 1) // alone: itself near itself, in its first group only
            {
                const m = holes[from].message;
                if (place == 0)
                    foreach (end; [End.start, End.stop])
                    {
                        kinAt[end][m].records += gathered.messages[m].walked;
                        ++kinAt[end][m].own;
                    }
                continue;
            }
            if (stopIfCancelled !is null)
                stopIfCancelled();
            members.length = 0;
            foreach (ref h; holes[from .. to])
                members ~= h.message;
            foreach (end; [End.start, End.stop])
                if (members.length <= pairsUpTo)
                    gatherPairs(members, end);
                else
                    gatherSorted(members, end);
            if (place > 0)
                uncountTemplates(members);
        }
    }

    // Takes back of a kin group of a place past the first what it counted of the messages of one template (a
    // message and its template at another level): they are in each group of it, counted in its first
    void uncountTemplates(size_t[] members)
    {
        import std.algorithm.sorting : sort;

        members.sort!((x, y) => gathered.messages[x].programTemplate < gathered.messages[y].programTemplate);
        for (size_t from = 0, to; from < members.length; from = to)
        {
            to = from + 1;
            while (to < members.length && sameTemplate(members[from], members[to]))
                ++to;
            foreach (m; members[from .. to])
                foreach (x; members[from .. to])
                    foreach (end; [End.start, End.stop])
                    {
                        if (kinNear(x, m, end))
                            kinAt[end][m].records -= gathered.messages[x].walked;
                        if (marginOf(m, end).holds(edge[x].at(end)))
                            --kinAt[end][m].own;
                    }
        }
    }

    bool sameTemplate(size_t x, size_t y) const pure nothrow @nogc =>
        gathered.messages[x].programTemplate == gathered.messages[y].programTemplate;

    // The kin of the group `members` near each other at `end`, pair by pair: a few
    void gatherPairs(const(size_t)[] members, End end)
    {
        foreach (m; members)
        {
            auto k = &kinAt[end][m];
            const margin = marginOf(m, end);
            foreach (x; members)
            {
                const at = edge[x].at(end);
                if (margin.holds(at))
                    ++k.own;
                if (!kinNear(x, m, end))
                    continue;
                k.records += gathered.messages[x].walked;
                if (end == End.start ? at < k.edge : at > k.edge)
                    k.edge = at;
            }
        }
    }

    // The kin of the group `members` near each other at `end`, by their edges sorted, as gatherPairs counts them: of
    // a message `m` those within its margin (a span of the sorted edges), and those whose margin holds it beyond its
    // own, before it (their reach past it, the edges up to its margin's start) and after it, each walked once in the
    // order of the messages' edges with a tree of sums of the records by edge (Sums)
    void gatherSorted(const(size_t)[] members, End end)
    {
        import std.algorithm.sorting : sort;
        import std.range : assumeSorted;

        const g = members.length;
        // the members by edge: their edges sorted, the records of each, its place among them
        auto byEdge = members.dup;
        byEdge.sort!((x, y) => edge[x].at(end) < edge[y].at(end));
        auto at = new double[g];
        auto prefix = new ulong[g + 1];
        foreach (r, x; byEdge)
        {
            at[r] = edge[x].at(end);
            prefix[r + 1] = prefix[r] + gathered.messages[x].walked;
        }
        auto reach = new double[g], from = new double[g]; // of each by its rank: the end of its margin, the start
        foreach (r, x; byEdge)
        {
            const w = marginOf(x, end);
            from[r] = w.lo;
            reach[r] = w.hi;
        }
        size_t[] ranks = new size_t[g];
        foreach (r; 0 .. g)
            ranks[r] = r;
        auto sorted = at.assumeSorted;
        // within its own margin: a span (lo, hi) of the edges
        foreach (r, m; byEdge)
        {
            const w = marginOf(m, end);
            const lo = g - sorted.upperBound(w.lo).length, hi = sorted.lowerBound(w.hi).length;
            auto k = &kinAt[end][m];
            if (hi > lo)
            {
                k.own += hi - lo;
                k.records += prefix[hi] - prefix[lo];
                if (end == End.start ? at[lo] < k.edge : at[hi - 1] > k.edge)
                    k.edge = end == End.start ? at[lo] : at[hi - 1];
            }
        }
        // before it, up to its margin: those reaching past it. By the messages' edges from the last, the members
        // by their reach from the farthest, each counted once its reach is past the edge
        auto byReach = ranks.dup;
        byReach.sort!((x, y) => reach[x] > reach[y]);
        auto sums = Sums(g);
        double least = double.infinity; // the first edge of those counted
        size_t next;
        foreach_reverse (r; 0 .. g)
        {
            while (next < g && reach[byReach[next]] > at[r])
            {
                sums.add(byReach[next], gathered.messages[byEdge[byReach[next]]].walked);
                if (at[byReach[next]] < least)
                    least = at[byReach[next]];
                ++next;
            }
            const m = byEdge[r];
            const upTo = g - sorted.upperBound(marginOf(m, end).lo).length; // the edges at its margin's start or before
            auto k = &kinAt[end][m];
            k.records += sums.upTo(upTo);
            if (end == End.start && upTo > 0 && least <= at[upTo - 1] && least < k.edge)
                k.edge = least;
        }
        // after it, from its margin: those whose margin starts before it. By the edges from the first, the members
        // by the start of their margins
        auto byFrom = ranks.dup;
        byFrom.sort!((x, y) => from[x] < from[y]);
        sums = Sums(g);
        double most = -double.infinity; // the last edge of those counted
        next = 0;
        foreach (r; 0 .. g)
        {
            while (next < g && from[byFrom[next]] < at[r])
            {
                sums.add(byFrom[next], gathered.messages[byEdge[byFrom[next]]].walked);
                if (at[byFrom[next]] > most)
                    most = at[byFrom[next]];
                ++next;
            }
            const m = byEdge[r];
            const since = sorted.lowerBound(marginOf(m, end).hi).length; // the edges at its margin's end or after
            auto k = &kinAt[end][m];
            k.records += sums.total - sums.upTo(since);
            if (end == End.stop && since < g && most >= at[since] && most > k.edge)
                k.edge = most;
        }
    }
}

// Sums of counts by place, a Fenwick tree: a count added at a place, the sum of the places below one
struct Sums
{
    ulong[] tree;
    ulong total;

    this(size_t n)
    {
        tree = new ulong[n + 1];
    }

    void add(size_t place, ulong count) pure nothrow @nogc
    {
        total += count;
        for (auto i = place + 1; i < tree.length; i += i & -i)
            tree[i] += count;
    }

    // The sum of the places below `place`
    ulong upTo(size_t place) const pure nothrow @nogc
    {
        ulong s;
        for (auto i = place; i > 0; i -= i & -i)
            s += tree[i];
        return s;
    }
}

// Messages by their starts and by their stops, sorted: how many start (stop) within a span
struct SortedEdges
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

    // How many start (stop) at `end` within `window`
    size_t within(End end, Window window) const
    {
        import std.range : assumeSorted;

        auto sorted = (end == End.start ? starts : stops).assumeSorted;
        const from = sorted.length - sorted.upperBound(window.lo).length, to = sorted.lowerBound(window.hi).length;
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
    j.join(); // the templates of the programs, as changes() makes them
    const c = j.news(10);
    assert(c.started.length == 2, "the request; the phase of gps one row");
    foreach (ref r; c.started)
        if (r.template_ == "request # timed out")
            assert(r.first == 6000 && r.appFirst == 0 && r.alike == 1, "the quiet one starts with it: not news, "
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
    j.join(); // the templates of the programs, as changes() makes them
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
    j.join(); // the templates of the programs, as changes() makes them
    const c = j.news(10);
    assert(c.stopped.length == 1, "one row for the four hosts");
    assert(c.stopped[0].similar == 3 && c.stopped[0].count == 4 * 31 && c.stopped[0].first == 0
        && c.stopped[0].last == 3003 && c.stopped[0].appLast == 9999);
    assert(c.started.length == 0);
}

@("changes, news: a message stopped as its program stops too is no news")
unittest
{
    auto j = setOf(10_000, ["disk"], [[0, 3100]]);
    j.messages ~= every(0, "info", "answer # done", 0, 3000, 100);
    j.join(); // the templates of the programs, as changes() makes them
    assert(j.news(10).stopped.length == 0);
}

@("changes, news: stops by the throw of the check of a cancel, as it goes")
unittest
{
    import std.exception : assertThrown;

    auto j = setOf(10_000, ["net"], [[0, 9999]]);
    j.messages ~= every(0, "info", "poll id=#", 0, 9999, 10);
    size_t calls;
    j.join(); // the templates of the programs, as changes() makes them
    j.news(10, () { ++calls; });
    assert(calls > 0);
    assertThrown(j.news(10, () { throw new Exception("cancelled"); }));
}

@("changes, news: a kin at the very edge of a message's margin is counted once, as near or not, never alike below 0")
unittest
{
    auto j = setOf(10_000, ["dns"], [[0, 9999]]);
    j.messages ~= every(0, "debug", "answer a.net A #", 0, 3000, 10);
    j.messages ~= every(0, "debug", "answer b.net A #", 0, 3000, 10);
    j.join(); // the templates of the programs, as changes() makes them
    auto near = Near(j);
    // a + w as doubles: |x - a| < w holds of x, x < a + w does not (found by a search of doubles)
    const a = 0.13436424411240122, w = 0.08474337369372327;
    near.edge[0] = Edge(0, a, w);
    near.edge[1] = Edge(0, a + w, w);
    near.ofProgram[0] = SortedEdges(near.edge, [0, 1]);
    near.gatherKin();
    assert(near.around(0, End.stop).alike == 0);
}

@("changes, news: the template of a row is of all its messages, * where they differ")
unittest
{
    assert(sharedTemplate("answer a.com A #", "answer b.com A #") == "answer * A #");
    assert(sharedTemplate("answer * A #", "answer c.com A #") == "answer * A #");
    assert(sharedTemplate("answer * A #", "answer a.com MX #") == "answer * * #", "each a word apart from the head");
    assert(sharedTemplate(" up", "eth0 up") == "* up", "a word may be empty: two spaces");
    assert(sharedTemplate("ready", "") == "*" && sharedTemplate("", "ready") == "*", "an empty message is a word, empty");
    assert(sharedTemplate("*", "") == "*" && sharedTemplate("", "") == "");
    const same = "link down";
    assert(sharedTemplate(same, "link down") is same, "the same message at another level");
}

@("changes, news: a message at the very edge of a head's margin is in its row exactly when it is in its alike")
unittest
{
    auto j = setOf(10_000, ["dns"], [[0, 9999]]);
    j.messages ~= every(0, "warn", "link down", 0, 3000, 10);
    j.messages ~= every(0, "warn", "cache flushed to disk", 0, 3000, 10); // not kin: other words, as many
    j.join(); // the templates of the programs, as changes() makes them
    auto near = Near(j);
    // a + w as doubles: |x - a| < w holds of x, x < a + w does not (found by a search of doubles)
    const a = 0.13436424411240122, w = 0.08474337369372327;
    near.edge[0] = Edge(0, a, w);
    near.edge[1] = Edge(0, a + w, w);
    near.ofProgram[0] = SortedEdges(near.edge, [0, 1]);
    near.gatherKin();
    const alike = near.around(0, End.stop).alike;
    const shown = rows(j, near, [Lead(0, 10, alike), Lead(1, 5, near.around(1, End.stop).alike)], End.stop, 10);
    assert((shown.length == 1) == (alike == 1), "joined if and only if counted");
}

@("changes, news: the kin of a large group by sorted edges are those pair by pair; strangers of one hash apart")
unittest
{
    import std.conv : text;
    import std.random : Random, uniform;

    auto random = Random(7);
    auto j = setOf(100_000, ["dns", "ntp"], [[0, 99_999], [0, 99_999]]);
    foreach (k; 0 .. 300) // one place of many names, of spans and paces of their own
    {
        const from = uniform(0, 90_000, random), step = uniform(1, 2000, random);
        const to = from + step * uniform(2, 40, random);
        j.messages ~= every(0, k % 7 ? "debug" : "warn", text("answer host", k % 250, " A #"), from,
            to < 99_999 ? to : 99_999, step);
    }
    foreach (k; 0 .. 40) // strangers: two places apart, other programs
        j.messages ~= every(k % 2, "info", text("lease ", k, " of ", k), 1000 * k, 1000 * k + 900, 100);
    j.join();
    auto near = Near(j);
    const sorted = [near.kinAt[0].dup, near.kinAt[1].dup];
    near.gatherKin(null, &Near.hashBut, size_t.max);
    assert(near.kinAt[0] == sorted[0] && near.kinAt[1] == sorted[1], "by pairs as by sorted edges");
    near.gatherKin(null, function(const(uint)[], size_t) pure nothrow @nogc => 0UL);
    assert(near.kinAt[0] == sorted[0] && near.kinAt[1] == sorted[1], "one hash for all: the groups as they were");
    size_t kinNearOthers;
    foreach (m, ref k; near.kinAt[0])
        if (near.tested[m] && k.records > j.messages[m].walked)
            ++kinNearOthers;
    assert(kinNearOthers > 100, "the group is large and near: what is compared is not nothing");
}
