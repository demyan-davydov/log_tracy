//! A tree of record sets bound to a log (BoundNode, by log_algebra/node_bind; span tells the stretch of each node's
//! numbers as it is bound), and how its records are found: the plan made of
//! it once (planOf), which is the candidates, the numbers the tree can have by its sets alone, and the check of a
//! candidate, one formula of the tree's filters and of membership of its sets. Joins of one kind are one term and
//! their sets one set; a node built on twice is told once. Pure of records: it reads none (log_algebra/node_block
//! runs the plan on them)
module log_algebra.node_plan;

import log_algebra.log_ref : LogReading;
import log_algebra.numbers : RecordNumbers;
import log_algebra.record_node : NodeKind;
import log_core.log_filter : LogFilter;

import std.typecons : rebindable, Rebindable;

//! A tree bound to a reading of its log and the columns of the log: the filters compiled, the numbers cut to the
//! reading. Read-only once made: its blocks use it from many threads at once
final class BoundNode
{
    NodeKind kind;
    LogReading reading; //!< of the tree: of the log now, cut by its frozen sets (every node has it)
    RecordNumbers numbers; //!< numbers
    LogFilter!wchar filter; //!< where
    BoundNode[] sources;
    ulong from; //!< range
    ulong to; //!< range
    bool filtered; //!< some node of the tree has a filter: its records have to be read
    size_t lo, hi; //!< the numbers of the tree are in [lo, hi): a set of a few numbers is run over their stretch only
}

//! @brief Sets the stretch the numbers of `node` are in, by those of its sources (bound first) and `reading`
void span(BoundNode node, in LogReading reading)
{
    import std.algorithm.comparison : max, min;

    final switch (node.kind)
    {
    case NodeKind.slice:
        assert(false, "bound trees have no slice");
    case NodeKind.all:
        node.lo = reading.first;
        node.hi = reading.snapshot;
        break;
    case NodeKind.numbers:
        node.lo = node.numbers.empty ? 0 : node.numbers.at(0);
        node.hi = node.numbers.empty ? 0 : ulong(node.numbers.at(node.numbers.length - 1)) + 1;
        break;
    case NodeKind.where:
    case NodeKind.minus:
        node.lo = node.sources[0].lo;
        node.hi = node.sources[0].hi;
        break;
    case NodeKind.range:
        node.lo = cast(size_t) max(ulong(node.sources[0].lo), node.from);
        node.hi = cast(size_t) min(ulong(node.sources[0].hi), node.to);
        break;
    case NodeKind.and:
        node.lo = max(node.sources[0].lo, node.sources[1].lo);
        node.hi = min(node.sources[0].hi, node.sources[1].hi);
        break;
    case NodeKind.or:
        const a = node.sources[0], b = node.sources[1];
        node.lo = a.lo >= a.hi ? b.lo : b.lo >= b.hi ? a.lo : min(a.lo, b.lo);
        node.hi = a.lo >= a.hi ? b.hi : b.lo >= b.hi ? a.hi : max(a.hi, b.hi);
        break;
    }
    if (node.hi < node.lo)
        node.hi = node.lo;
}

// How the records of a bound tree are found, made once for all its blocks and only read by them: the candidates,
// which are the numbers the tree can have by its sets alone (`sets`: steps over the sets of the tree), and the check
// of a candidate (`terms`: a formula of filters and of membership of those sets). The tree is the candidates for
// which the check holds; a node built on twice is a step and a term of its own, once
package struct Plan
{
    SetStep[] sets; // each of those before it
    Term[] terms; // each of those before it; the first two say yes and no
    size_t candidates; // the step that tells them
    size_t root; // the term that checks them
    // some filter may read the payload of a record: a record is decoded once for them all, so with it then
    bool needsPayload;
    // true: the check reads the record of every candidate, in whatever order its parts are told, so their bytes are
    // read ahead (BlockRun). False is not certain: the sets alone may tell some, and what is read of them would be for
    // nobody, or every one is read and planOf can't see it (surelyReads)
    bool readsEveryCandidate;
}

package enum SetOp
{
    all, // every number of the block
    leaf, // numbers of the tree
    cut, // those of `a` in [from, to)
    intersect,
    unite,
    subtract,
}

package struct SetStep
{
    SetOp op;
    size_t a, b;
    RecordNumbers numbers; // leaf
    ulong from, to; // cut
}

package enum TermKind
{
    yes,
    no,
    member, // the candidate is of the set `a`
    filter, // the filter of `node` matches the record
    both,
    either,
    negation, // not `a`
}

package struct Term
{
    TermKind kind;
    size_t a; // member: its set; negation: the term negated
    const(size_t)[] of; // both, either: the terms joined, those that read nothing first
    Rebindable!(const BoundNode) node; // filter
    bool mayRead; // it has a filter: telling it may read the record
    bool shared_; // of a node built on more than once: told once a record, so not taken apart
}

package enum size_t yes = 0, no = 1; // the terms every plan has

package Plan planOf(const BoundNode root)
{
    auto planner = Planner();
    planner.uses(root);
    planner.plan.terms = [Term(TermKind.yes), Term(TermKind.no)];
    planner.plan.candidates = planner.setOf(root);
    planner.plan.root = planner.termOf(root, true);
    planner.plan.readsEveryCandidate = surelyReads(planner.plan.terms, planner.plan.root);
    return planner.plan;
}

// Whether telling the term `root` of `terms` reads the record for sure, in whatever order the parts of a join are told
// (Term.mayRead says only that it may). A join is settled by one part (both: by one that doesn't hold), which may be
// told first, or else all of them are told. The parts are judged apart, so false is not certain: `(set and a) or (b and
// not set)` reads every record, by one filter or the other, and is told false
private bool surelyReads(in Term[] terms, size_t root)
{
    import std.algorithm.searching : all, any;

    // Whether telling a term reads the record for sure, by what the term comes to
    static struct ReadsWhen
    {
        bool holds, not;
    }

    auto reads = new ReadsWhen[terms.length];
    foreach (i, ref term; terms) // each is of those before it
        final switch (term.kind)
        {
        case TermKind.yes:
        case TermKind.no:
        case TermKind.member:
            break;
        case TermKind.filter:
            reads[i] = ReadsWhen(true, true);
            break;
        case TermKind.negation:
            reads[i] = ReadsWhen(reads[term.a].not, reads[term.a].holds);
            break;
        case TermKind.both:
            reads[i] = ReadsWhen(term.of.any!(part => reads[part].holds), term.of.all!(part => reads[part].not));
            break;
        case TermKind.either:
            reads[i] = ReadsWhen(term.of.all!(part => reads[part].holds), term.of.any!(part => reads[part].not));
            break;
        }
    return reads[root].holds && reads[root].not;
}

private struct Planner
{
    Plan plan;
    private size_t[const(BoundNode)] _sets; // the step of the numbers a node can have
    private size_t[const(BoundNode)] _held, _asked; // the term of a node: its sets ruled out already, or not
    private size_t[const(BoundNode)] _filters; // the term of the filter of a `where`, the same however it is reached
    private size_t[size_t] _members; // the term of membership of a step
    private size_t[size_t[3]] _joins; // the step of an operation of two steps
    private size_t _all = size_t.max;
    private uint[const(BoundNode)] _uses; // how many times each node of the tree is built on

    void uses(const BoundNode node)
    {
        if (auto seen = node in _uses)
        {
            ++*seen;
            return;
        }
        _uses[node] = 1;
        foreach (source; node.sources)
            uses(source);
    }

    private size_t step(SetStep one)
    {
        plan.sets ~= one;
        return plan.sets.length - 1;
    }

    private size_t all()
    {
        if (_all == size_t.max)
            _all = step(SetStep(SetOp.all));
        return _all;
    }

    // The step of `op` over the steps `a` and `b`, each made once
    private size_t combined(SetOp op, size_t a, size_t b)
    {
        if (a == b && op != SetOp.subtract)
            return a;
        if (op == SetOp.intersect && (a == _all || b == _all))
            return a == _all ? b : a;
        if (op == SetOp.unite && (a == _all || b == _all))
            return _all;
        const size_t[3] key = [op, a, b];
        if (auto made = key in _joins)
            return *made;
        return _joins[key] = step(SetStep(op, a, b));
    }

    // The step that tells the numbers `node` can have: its own, if it reads nothing
    size_t setOf(const BoundNode node)
    {
        if (auto made = node in _sets)
            return *made;
        size_t result;
        final switch (node.kind)
        {
        case NodeKind.slice:
            assert(false, "bound trees have no slice");
        case NodeKind.all:
            result = all;
            break;
        case NodeKind.numbers:
            result = step(SetStep(SetOp.leaf, 0, 0, node.numbers));
            break;
        case NodeKind.where:
            result = setOf(node.sources[0]);
            break;
        case NodeKind.range:
            result = step(SetStep(SetOp.cut, setOf(node.sources[0]), 0, RecordNumbers.init, node.from, node.to));
            break;
        case NodeKind.and:
            const a = setOf(node.sources[0]);
            result = combined(SetOp.intersect, a, setOf(node.sources[1]));
            break;
        case NodeKind.or:
            const a = setOf(node.sources[0]);
            result = combined(SetOp.unite, a, setOf(node.sources[1]));
            break;
        case NodeKind.minus:
            const a = setOf(node.sources[0]);
            result = node.sources[1].filtered ? a : combined(SetOp.subtract, a, setOf(node.sources[1]));
            break;
        }
        _sets[node] = result;
        return result;
    }

    // The term that tells whether a number is of `node`. `ruledOut`: only the numbers `node` can have are asked
    // about (it is reached from the root by `and`s), so what its sets say needs no telling again
    size_t termOf(const BoundNode node, bool ruledOut)
    {
        if (!node.filtered)
            return ruledOut ? yes : member(setOf(node));
        auto known = ruledOut ? &_held : &_asked;
        if (auto made = node in *known)
            return *made;
        size_t result;
        switch (node.kind)
        {
        case NodeKind.where:
            const source = termOf(node.sources[0], ruledOut);
            result = both(source, filterOf(node));
            break;
        case NodeKind.range:
            const within = ruledOut ? yes
                : member(step(SetStep(SetOp.cut, all, 0, RecordNumbers.init, node.from, node.to)));
            result = both(within, termOf(node.sources[0], ruledOut));
            break;
        case NodeKind.and:
            const a = termOf(node.sources[0], ruledOut);
            result = both(a, termOf(node.sources[1], ruledOut));
            break;
        case NodeKind.or:
            const a = termOf(node.sources[0], false);
            result = either(a, termOf(node.sources[1], false));
            break;
        case NodeKind.minus:
            const a = termOf(node.sources[0], ruledOut);
            const taken = ruledOut && !node.sources[1].filtered ? no : termOf(node.sources[1], false);
            result = both(a, negation(taken));
            break;
        default:
            assert(false, "a leaf reads nothing");
        }
        if (_uses[node] > 1 && result > no)
            plan.terms[result].shared_ = true;
        (*known)[node] = result;
        return result;
    }

    private size_t filterOf(const BoundNode node)
    {
        if (auto made = node in _filters)
            return *made;
        plan.terms ~= Term(TermKind.filter, 0, null, rebindable(node), true);
        plan.needsPayload = plan.needsPayload || node.filter.needsPayload;
        return _filters[node] = plan.terms.length - 1;
    }

    private size_t member(size_t set)
    {
        if (set == _all)
            return yes;
        if (auto made = set in _members)
            return *made;
        plan.terms ~= Term(TermKind.member, set);
        return _members[set] = plan.terms.length - 1;
    }

    private size_t both(size_t a, size_t b) => joined(TermKind.both, a, b);

    private size_t either(size_t a, size_t b) => joined(TermKind.either, a, b);

    private size_t negation(size_t a)
    {
        if (a == yes || a == no)
            return a == yes ? no : yes;
        plan.terms ~= Term(TermKind.negation, a, null, Rebindable!(const BoundNode).init, plan.terms[a].mayRead);
        return plan.terms.length - 1;
    }

    // `a` and `b` joined by `kind` (both, either): a chain of one kind is one term of all its parts, and the parts
    // that are memberships one membership (negated ones one negated), so that sets joined many times cost a record
    // as one set does
    private size_t joined(TermKind kind, size_t a, size_t b)
    {
        import std.algorithm.searching : canFind;

        const every = kind == TermKind.both;
        const settles = every ? no : yes; // one such part tells the join
        const drops = every ? yes : no; // one such part tells nothing
        if (a == settles || b == settles)
            return settles;
        if (a == drops || a == b)
            return b;
        if (b == drops)
            return a;
        size_t[] parts;
        void add(size_t t)
        {
            if (plan.terms[t].kind == kind && !plan.terms[t].shared_)
                foreach (part; plan.terms[t].of)
                    add(part);
            else if (!parts.canFind(t))
                parts ~= t;
        }

        add(a);
        add(b);

        enum size_t none = size_t.max;
        size_t held = none, left = none; // the sets of the memberships, and of the negated ones
        size_t[] others;
        foreach (t; parts)
        {
            const term = plan.terms[t];
            if (t == settles)
                return settles;
            else if (t == drops)
                continue;
            else if (term.kind == TermKind.member)
                held = held == none ? term.a : combined(every ? SetOp.intersect : SetOp.unite, held, term.a);
            else if (term.kind == TermKind.negation && plan.terms[term.a].kind == TermKind.member)
            {
                const set = plan.terms[term.a].a;
                left = left == none ? set : combined(every ? SetOp.unite : SetOp.intersect, left, set);
            }
            else
                others ~= t;
        }
        size_t[] of;
        const first = held == none ? drops : member(held);
        const second = left == none ? drops : negation(member(left));
        foreach (t; [first, second])
        {
            if (t == settles)
                return settles;
            if (t != drops)
                of ~= t;
        }
        foreach (t; others)
            if (!plan.terms[t].mayRead)
                of ~= t;
        bool mayRead;
        foreach (t; others)
            if (plan.terms[t].mayRead)
            {
                of ~= t;
                mayRead = true;
            }
        if (of.length < 2)
            return of.length ? of[0] : drops;
        plan.terms ~= Term(kind, 0, of, Rebindable!(const BoundNode).init, mayRead);
        return plan.terms.length - 1;
    }
}

version (unittest)
{
    import domain.index.test_store : storeOf;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading;
    import log_algebra.node_bind : bind;
    import log_algebra.node_scan : bigLog, Env, has, log1, naive;
    import log_algebra.numbers : Run;
    import log_algebra.record_node : RecordNode;
    import std.conv : to;
}

@("planOf: sets joined with filters are the candidates' business: what is checked on a record is its filters")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const ones = RecordNode.where(everything, has("line 1"));
    const some = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(100, 30_000)])));
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20, 40_123])));

    TermKind checkOf(const RecordNode node)
    {
        const plan = planOf(bind(node, reading, records.columns, "test"));
        assert(env.scan(node, reading) == naive(node, records, reading));
        return plan.terms[plan.root].kind;
    }

    foreach (node; [
            RecordNode.intersect(some, sevens), RecordNode.subtract(sevens, few),
            RecordNode.range(RecordNode.intersect(sevens, some), 50, 40_000),
            RecordNode.subtract(RecordNode.intersect(sevens, some), few),
            RecordNode.intersect(RecordNode.subtract(RecordNode.range(sevens, 5, 45_000), few), some),
        ])
        assert(checkOf(node) == TermKind.filter);
    assert(checkOf(RecordNode.subtract(some, sevens)) == TermKind.negation);
    assert(checkOf(RecordNode.unite(sevens, everything)) == TermKind.yes);
    assert(checkOf(RecordNode.subtract(few, everything)) == TermKind.yes, "no record read: told by its sets");

    // Sets taken from two filters, many times over, add nothing to the check of a record
    Rebindable!(const RecordNode) deep = RecordNode.intersect(sevens, ones);
    foreach (i; 0 .. 50)
        deep = RecordNode.subtract(deep, few);
    const plan = planOf(bind(deep, reading, records.columns, "test"));
    assert(plan.terms.length == 5, "yes, no, the two filters and their `and`");
    assert(env.scan(deep, reading) == naive(deep, records, reading));
}

@("planOf: a chain of one operation is one check, its sets that read nothing one set")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const rare = RecordNode.where(everything, has("40123"));

    RecordNode few(uint n) => RecordNode.of(ComputedRecords(reading, RecordNumbers.of([n, n + 20_000])));

    foreach (kind; [NodeKind.or, NodeKind.and, NodeKind.minus])
    {
        Rebindable!(const RecordNode) tree = kind == NodeKind.minus ? RecordNode.unite(rare, few(3)) : rare;
        foreach (i; 0 .. 60)
        {
            const set = kind == NodeKind.and ? RecordNode.of(ComputedRecords(reading,
                    RecordNumbers.ofRuns([Run(i, 45_000)]))) : few(i);
            tree = kind == NodeKind.or ? RecordNode.unite(tree, set)
                : kind == NodeKind.minus ? RecordNode.subtract(tree, set)
                : RecordNode.intersect(RecordNode.unite(tree, few(i)), set);
        }
        assert(env.scan(tree, reading) == naive(tree, records, reading), kind.to!string);
        if (kind == NodeKind.and)
            continue; // alternatives and requirements by turns stay as deep as written: no shape to check
        const plan = planOf(bind(tree, reading, records.columns, "test"));
        const root = plan.terms[plan.root];
        assert(root.kind == TermKind.filter || root.of.length <= 3, kind.to!string ~ " " ~ root.of.length.to!string);
    }
}

@("planOf: every candidate is read if no part of the check may be told by a set alone and settle it, whatever is told first")
unittest
{
    auto records = storeOf(1000).records;
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const ones = RecordNode.where(everything, has("line 1"));
    const some = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(100, 300)])));
    const late = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(200, 600)])));

    bool reads(const RecordNode node) => planOf(bind(node, reading, records.columns, "test")).readsEveryCandidate;

    foreach (i, node; [
            sevens, RecordNode.intersect(some, sevens), RecordNode.subtract(some, sevens),
            RecordNode.unite(sevens, ones), RecordNode.intersect(sevens, ones), RecordNode.subtract(sevens, ones),
            RecordNode.subtract(everything, RecordNode.unite(sevens, ones)),
            // The set rules out a filter, never both
            RecordNode.subtract(ones, RecordNode.intersect(some, sevens)),
            RecordNode.intersect(ones, RecordNode.unite(some, sevens)),
        ])
        assert(reads(node), i.to!string);
    foreach (i, node; [
            everything, some, RecordNode.unite(some, sevens),
            RecordNode.intersect(RecordNode.unite(some, ones), RecordNode.unite(late, sevens)),
            RecordNode.subtract(everything, RecordNode.intersect(some, sevens)),
            // Each is read, by one filter or the other: not seen
            RecordNode.unite(RecordNode.intersect(some, ones), RecordNode.subtract(sevens, some)),
        ])
        assert(!reads(node), i.to!string);
}
