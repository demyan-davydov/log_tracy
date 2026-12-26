//! A block of a scan: the plan of a tree (log_algebra/node_plan) run on the records of a stretch of numbers by one
//! thread. The block computes its candidates and tells the check on each (BlockRun): a record is read only if no set
//! rules it out, decoded once for all the filters (BlockContext), and of the filters of a join the one that settles it
//! more often is run first. The bytes of the candidates are read ahead of them (domain/index/read_ahead) if the check
//! reads each of them (Plan.readsEveryCandidate)
module log_algebra.node_block;

import domain.index.block_loop : stopCheckRecords;
import domain.index.record_store : Records;
import log_algebra.node_plan : BoundNode, no, Plan, SetOp, TermKind, yes;
import log_algebra.numbers : NumberCursor, RecordNumbers, Run;
import log_core.log_message : LogMessage;
import utils.parallel_scan : ScanStop;

// The records of a block (a stretch of numbers a thread scans): the record decoded last, which the filters of the
// tree share, and how many were decoded; their bytes read ahead
package struct BlockContext
{
    import domain.index.read_ahead : ReadAhead;

    Records records;
    LogMessage!wchar message;
    uint decoded = uint.max;
    bool decodedOk;
    size_t decodes;
    size_t checks; // filters run on records
    private bool delegate() _cancelled;
    private ScanStop _stop;
    private ReadAhead _ahead;
    bool stopped; // the block gave up: nothing it found is delivered, its filters match no more

    @disable this(this);

    // `needsPayload`: of the messages its filters are given (Plan.needsPayload)
    this(Records records, bool delegate() cancelled, ScanStop stop, bool needsPayload)
    {
        this.records = records;
        _cancelled = cancelled;
        _stop = stop;
        _ahead = ReadAhead(records);
        message.needsPayload = needsPayload;
    }

    // Whether the block is to give up: a cancel, the records lost or asked for back, the scan stopped (its limit
    // reached). What block_loop.eachDecoded asks
    bool givesUp()
    {
        return records.givesUp(_cancelled) || _stop();
    }

    // Reads the bytes of the records `upcoming`, the next ones to be decoded, ahead of them (ReadAhead.before)
    // @param left - the records the block is yet to decode, `upcoming` included
    // @return false: the block gave up meanwhile, `stopped` is set
    bool readAhead(scope const(size_t)[] upcoming, size_t left)
    {
        if (!_ahead.before(upcoming, left, &givesUp))
            stopped = true;
        return !stopped;
    }

    // The message of the record `n`, decoded if it is not the one in the slot; false if it can't be decoded
    bool decode(uint n)
    {
        if (stopped)
            return false;
        if (decoded != n)
        {
            if (decodes % stopCheckRecords == stopCheckRecords - 1 && givesUp)
            {
                stopped = true;
                return false;
            }
            decoded = n;
            decodedOk = records.decode(n, message);
            ++decodes;
        }
        return decodedOk;
    }
}

// A block of a plan: the candidates of the block, and what its check has learnt of the terms
package struct BlockRun
{
    private const(Plan)* _plan;
    private BlockContext* _block;
    private uint _lo, _hi;
    private RecordNumbers[] _sets; // of the steps of the plan, each computed when first asked for (set)
    private bool[] _computed;
    private NumberCursor _candidates;
    private size_t _candidateCount; // in the block, those taken included
    private size_t _aheadTo; // the candidates before it were given to read ahead, whatever batches `fill` takes them in
    private State[] _states; // of the terms, if the check is more than one filter and a set
    private NumberCursor _among; // the set of a check that is a set or a filter (setOrFilter)

    // What is known of a term: for the number it was told last
    private static struct State
    {
        NumberCursor members; // member, once it is asked
        bool begun; // the cursor of `members` stands
        size_t[] order; // both, either: its parts in the order they are told, as the block has found best
        uint told = uint.max;
        bool value;
    }

    @disable this(this);

    this(return ref const Plan plan, BlockContext* block, uint lo, uint hi)
    {
        _plan = &plan;
        _block = block;
        _lo = lo;
        _hi = hi;
        _sets = new RecordNumbers[plan.sets.length];
        _computed = new bool[plan.sets.length];
        const candidates = set(plan.candidates);
        _candidates = candidates.cursor;
        _candidateCount = candidates.length;
        const root = &plan.terms[plan.root];
        const plain = root.kind <= TermKind.no || root.kind == TermKind.filter
            || (root.kind == TermKind.negation && plan.terms[root.a].kind == TermKind.filter);
        if (setOrFilter(plan))
            _among = membersOf(plan.terms[root.of[0]].a).cursor;
        else if (!plain)
            _states = new State[plan.terms.length];
    }

    // The numbers of the step `i` of the plan in the block
    private RecordNumbers set(size_t i)
    {
        import N = log_algebra.numbers;

        if (_computed[i])
            return _sets[i];
        const step = &_plan.sets[i];
        RecordNumbers result;
        final switch (step.op)
        {
        case SetOp.all:
            result = _hi > _lo ? RecordNumbers.ofRuns([Run(_lo, _hi - 1)]) : RecordNumbers.init;
            break;
        case SetOp.leaf:
            result = step.numbers.cut(_lo, _hi);
            break;
        case SetOp.cut:
            result = set(step.a).cut(step.from, step.to);
            break;
        case SetOp.intersect:
            const swap = manyRuns(step.a);
            const lead = set(swap ? step.b : step.a);
            result = N.intersect(lead, otherThan(lead, swap ? step.a : step.b));
            break;
        case SetOp.unite:
            result = N.unite(set(step.a), set(step.b));
            break;
        case SetOp.subtract:
            const from = set(step.a);
            result = N.subtract(from, otherThan(from, step.b));
            break;
        }
        _computed[i] = true;
        return _sets[i] = result;
    }

    // The step `i` to be joined with `lead`, numbers of the block: numbers written out find their places in a set of
    // many runs as it is, so nothing of it is copied for a block they are few in
    private RecordNumbers otherThan(const RecordNumbers lead, size_t i)
    {
        return !lead.byRuns && manyRuns(i) ? _plan.sets[i].numbers : set(i);
    }

    private bool manyRuns(size_t i) const => _plan.sets[i].op == SetOp.leaf && _plan.sets[i].numbers.byRuns;

    // What tells the membership of the step `i`: a set of the tree as it is, which a cursor leaps in
    private RecordNumbers membersOf(size_t i)
    {
        return _plan.sets[i].op == SetOp.leaf ? _plan.sets[i].numbers : set(i);
    }

    // Puts the next numbers of the tree in `room`, ascending; returns how many: fewer than `room.length` only at the
    // end (or for a block that gave up)
    size_t fill(uint[] room)
    {
        // The checks of one filter, as it is or negated, and of none are loops of their own: a plain `where` is tight
        const root = &_plan.terms[_plan.root];
        final switch (root.kind)
        {
        case TermKind.yes:
            return take!"true"(room);
        case TermKind.no:
            return 0;
        case TermKind.filter:
            return take!"matches(node, x)"(room, root.node);
        case TermKind.negation:
            if (_plan.terms[root.a].kind == TermKind.filter)
                return take!"!matches(node, x)"(room, _plan.terms[root.a].node);
            goto case;
        case TermKind.either:
            if (setOrFilter(*_plan))
                return take!"among(x) || matches(node, x)"(room, _plan.terms[root.of[1]].node);
            goto case;
        case TermKind.member:
        case TermKind.both:
            return take!"holds(_plan.root, x)"(room);
        }
    }

    // True if the check is a set or one filter (`known.union(where)`): often asked, so a loop of its own too
    private static bool setOrFilter(in Plan plan)
    {
        const root = &plan.terms[plan.root];
        return root.kind == TermKind.either && root.of.length == 2
            && plan.terms[root.of[0]].kind == TermKind.member && plan.terms[root.of[1]].kind == TermKind.filter;
    }

    private bool among(uint n)
    {
        _among.advance(n);
        return !_among.empty && _among.front == n;
    }

    // The candidates for which `wanted` holds (an expression of the number `x`, and of `node`)
    private size_t take(string wanted)(uint[] room, const BoundNode node = null)
    {
        size_t n;
        while (n < room.length && !_candidates.empty && !_block.stopped)
        {
            const x = _candidates.front;
            if (_plan.readsEveryCandidate && x >= _aheadTo && !readAhead())
                break;
            _candidates.popFront();
            if (mixin(wanted))
                room[n++] = x;
        }
        return n;
    }

    // Has the bytes of the next candidates read, from the one at the front on, as many as eachDecoded gives at a time.
    // False: the block gave up
    private bool readAhead()
    {
        size_t[stopCheckRecords] room = void;
        size_t count;
        for (auto next = _candidates; count < room.length && !next.empty; next.popFront())
            room[count++] = next.front;
        _aheadTo = room[count - 1] + 1;
        return _block.readAhead(room[0 .. count], _candidateCount - _candidates.position);
    }

    private bool matches(const BoundNode node, uint n)
    {
        if (!_block.decode(n))
            return false;
        ++_block.checks;
        return node.filter.matches(_block.message);
    }

    // Tells the term `t` for the number `n`; the numbers asked about only grow
    private bool holds(size_t t, uint n)
    {
        if (t <= no)
            return t == yes;
        auto state = &_states[t];
        if (state.told == n)
            return state.value;
        const term = &_plan.terms[t];
        bool value;
        final switch (term.kind)
        {
        case TermKind.yes:
        case TermKind.no:
            assert(false);
        case TermKind.member:
            if (!state.begun)
            {
                state.members = membersOf(term.a).cursor;
                state.begun = true;
            }
            state.members.advance(n);
            value = !state.members.empty && state.members.front == n;
            break;
        case TermKind.filter:
            value = matches(term.node, n);
            break;
        case TermKind.negation:
            value = !holds(term.a, n);
            break;
        case TermKind.both:
        case TermKind.either:
            // The first part that settles the join moves up a place: soon those that settle it most are told first
            const any = term.kind == TermKind.either;
            value = !any;
            if (state.order is null)
                state.order = term.of.dup;
            auto order = state.order;
            foreach (i, part; order)
            {
                if (holds(part, n) != any)
                    continue;
                value = any;
                if (i > 0 && _plan.terms[part].reads && _plan.terms[order[i - 1]].reads)
                {
                    order[i] = order[i - 1];
                    order[i - 1] = part;
                }
                break;
            }
            break;
        }
        state.told = n;
        state.value = value;
        return value;
    }
}

version (unittest)
{
    import domain.index.test_store : numberedLines, Reads, storeOf;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading;
    import log_algebra.node_bind : bind;
    import log_algebra.node_plan : planOf;
    import log_algebra.node_scan : has, log1, naive;
    import log_algebra.record_node : RecordNode;
    import utils.parallel_scan : parallelFold;

    // `block` as the one block of a scan: it is given what only a scan makes, the stop
    private void inABlock(scope void delegate(ScanStop stop) block)
    {
        parallelFold!size_t(1, 1, (size_t lo, size_t hi, ScanStop stop) {
            block(stop);
            return size_t(0);
        }, (size_t done, ref size_t part) => true);
    }

    private bool never() => false;

    // The records of `node` in [lo, hi), found by one block over `records`
    private uint[] found(Records records, const RecordNode node, uint lo, uint hi)
    {
        const plan = planOf(bind(node, LogReading(log1, records.length), records.columns, "test"));
        auto room = new uint[hi - lo];
        size_t count;
        inABlock((ScanStop stop) {
            import std.functional : toDelegate;

            auto block = BlockContext(records, toDelegate(&never), stop, plan.needsPayload);
            auto run = BlockRun(plan, &block, lo, hi);
            count = run.fill(room);
        });
        return room[0 .. count];
    }

    private Reads source(size_t lines)
    {
        return new Reads(cast(const(ubyte)[]) numberedLines(0, lines));
    }
}

@("BlockRun: the bytes of the candidates are read ahead of them, once, and none past the block or their last one")
unittest
{
    auto bytes = source(3000);
    auto records = storeOf(bytes).records;
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const plan = planOf(bind(sevens, reading, records.columns, "test"));
    bytes.calls = bytes.total = 0;
    inABlock((ScanStop stop) {
        import std.functional : toDelegate;

        auto block = BlockContext(records, toDelegate(&never), stop, plan.needsPayload);
        auto run = BlockRun(plan, &block, 0, 3000);
        uint[1] one;
        assert(run.fill(one) == 1 && block.decodes == 1);
        assert(bytes.total == records.offsetOf(stopCheckRecords), "the next candidates, before the first is decoded");
    });

    bytes.calls = bytes.total = 0;
    assert(found(records, sevens, 1000, 2000).length == 143);
    assert(bytes.total == records.offsetOf(2000) - records.offsetOf(1000), "the block, each byte once");

    const early = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, 1023)])));
    bytes.calls = bytes.total = 0;
    assert(found(records, RecordNode.intersect(early, sevens), 0, 3000).length == 147);
    assert(bytes.total == records.offsetOf(1024), "the set ends amid the block: nothing after it");
}

@("BlockRun: nothing is read ahead of candidates far apart, nor of those a set may tell")
unittest
{
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.range : iota;

    auto bytes = source(3000);
    auto records = storeOf(bytes).records;
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const known = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, 2800)])));
    const sparse = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofSorted(iota(0u, 3000u, 10u).array.idup)));
    foreach (node; [RecordNode.unite(known, sevens), RecordNode.intersect(sparse, sevens)])
    {
        bytes.calls = 0;
        assert(found(records, node, 0, 3000) == naive(node, records, reading));
        assert(bytes.calls == 0);
    }
}

@("BlockRun: a record that can't be decoded is matched by no filter, so a negated one keeps it, read ahead or not")
unittest
{
    import domain.index.test_store : UnreadableLines;

    string text;
    foreach (i; 0 .. 1000)
        text ~= i % 10 == 3 ? "unreadable\n" : numberedLines(i, i + 1);
    auto bytes = new Reads(cast(const(ubyte)[]) text);
    auto records = storeOf(bytes, new UnreadableLines).records;
    const everything = RecordNode.all(log1);
    const node = RecordNode.subtract(everything, RecordNode.where(everything, has("line")));
    bytes.calls = 0;
    const kept = found(records, node, 0, 1000);
    assert(kept.length == 100 && kept[0] == 3 && bytes.calls > 0);
}

@("BlockRun: a cancel, or the stop of the scan, while bytes are read ahead gives the block up, no record decoded")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime;
    import std.functional : toDelegate;
    import std.parallelism : TaskPool;
    import utils.test_wait : testWaitLimit;

    auto bytes = source(3000);
    auto records = storeOf(bytes).records;
    const node = RecordNode.where(RecordNode.all(log1), has("seven"));
    const plan = planOf(bind(node, LogReading(log1, records.length), records.columns, "test"));
    uint[3000] room;

    void gaveUp(bool delegate() cancelled, ScanStop stop)
    {
        auto block = BlockContext(records, cancelled, stop, plan.needsPayload);
        auto run = BlockRun(plan, &block, 0, 3000);
        assert(run.fill(room) == 0 && block.stopped && block.decodes == 0);
    }

    inABlock((ScanStop stop) { gaveUp(() => true, stop); });

    // The first block is refused by its merge, which stops the scan; the second reads after that
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    parallelFold!size_t(2, 1, (size_t lo, size_t hi, ScanStop stop) {
        if (lo == 0)
            return size_t(0);
        const deadline = MonoTime.currTime + testWaitLimit;
        while (!stop() && MonoTime.currTime < deadline)
            Thread.yield();
        gaveUp(toDelegate(&never), stop);
        return size_t(0);
    }, (size_t done, ref size_t part) => false, pool);
}
