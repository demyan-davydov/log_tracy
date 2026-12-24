//! NodeUses: how many nodes were built on each node of the trees of a run, each edge counted once. The engine
//! computes a node built on twice once for them all (log_algebra/tree_cache wantsWhole, log_algebra/node_scan); a
//! program counts its values in it as it makes them (log_script), a cache of no program the trees it is asked about.
module log_algebra.node_uses;

import log_algebra.record_node : RecordNode;

//! How many nodes were built on each node of the trees of a run, each edge counted once: a node built on twice is
//! computed once for them all (TreeCache.wantsWhole, log_algebra/node_scan). Of a program: every set it made a value
//! of (log_script), so a node two of its values are built on is shared before either is asked. Not thread-safe: the
//! thread of the run alone
final class NodeUses
{
    private uint[const(RecordNode)] _uses;
    private bool[const(RecordNode)] _seen; // whose sources are counted

    //! @brief Adds the tree of `root`, its edges not counted yet: a node seen before is not gone into again, so a
    //! tree counted twice, or a tree on a value counted already, counts each edge once
    //! @returns how many nodes of the tree were not seen before: kept from now on, as long as the uses
    size_t addTree(const RecordNode root)
    {
        if (root in _seen)
            return 0;
        _seen[root] = true;
        size_t added = 1;
        foreach (source; root.sources)
        {
            ++_uses[source];
            added += addTree(source);
        }
        return added;
    }

    //! @returns whether more than one node counted was built on `node`
    bool builtOnTwice(const RecordNode node) const => _uses.get(node, 0) > 1;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;
    import log_algebra.predicate : Predicate;

    private Predicate has(string text)
    {
        import utils.portable_regex : PortableRegex;

        return Predicate.matching(null, PortableRegex.parse(text, ""));
    }

    private enum log1 = LogRef(DocumentId(1), 1);
}

@("NodeUses: two sets made on one node share it; a chain of them shares none")
unittest
{
    auto uses = new NodeUses;
    const all = RecordNode.all(log1), s = RecordNode.where(all, has("a"));
    const t = RecordNode.where(s, has("b"));
    uses.addTree(s);
    uses.addTree(t);
    assert(!uses.builtOnTwice(s) && !uses.builtOnTwice(all), "a chain: each built on once");
    uses.addTree(RecordNode.where(s, has("c")));
    assert(uses.builtOnTwice(s), "two sets on it");
}

@("NodeUses: a tree counted again, or a value counted again, adds nothing")
unittest
{
    auto uses = new NodeUses;
    const s = RecordNode.where(RecordNode.all(log1), has("a"));
    const t = RecordNode.where(s, has("b"));
    assert(uses.addTree(t) == 3, "t, s and all");
    assert(uses.addTree(t) == 0 && uses.addTree(s) == 0);
    assert(!uses.builtOnTwice(s));
}

@("NodeUses: a node under a step that is no value is counted all the same: slice(where(s)) and where(s) share s")
unittest
{
    auto uses = new NodeUses;
    const s = RecordNode.where(RecordNode.all(log1), has("a"));
    uses.addTree(s);
    uses.addTree(RecordNode.sliceByCount(RecordNode.where(s, has("b")), 0, 5));
    assert(!uses.builtOnTwice(s));
    uses.addTree(RecordNode.where(s, has("c")));
    assert(uses.builtOnTwice(s));
}

@("NodeUses: a node two sides of one tree are built on is shared in it")
unittest
{
    auto uses = new NodeUses;
    const all = RecordNode.all(log1), a = RecordNode.where(all, has("a"));
    const tree = RecordNode.unite(RecordNode.intersect(a, RecordNode.where(all, has("b"))),
        RecordNode.intersect(a, RecordNode.where(all, has("c"))));
    uses.addTree(tree);
    assert(uses.builtOnTwice(a) && uses.builtOnTwice(all));
}
