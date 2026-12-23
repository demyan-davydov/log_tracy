//! How the content of a version of a view is that of the version before, reordered (OrderReplaced): what the tables
//! of the views hear of it (ReadyView, SearchResultsView, ViewVersion), so as to keep their place and what is picked.
//! A tail merged (OrderReplaced.tailMerged) reaches the table as ModelChange.Kind.tailReplaced (ui/log_table/view_events).
module ui.reordering;

/// How the content is that of the version before
enum Reorder : ubyte
{
    none, /// it is not: another content
    sameRows, /// the same rows in another order (a sort by time, or back to the order of the file), and maybe more of a log
    /// that grows: a table keeps the row it showed first
    tailMerged, /// the rows there were and more (a table told of fewer takes them for a new list), those from `Reordering.from` on replaced (records merged into a
    /// sorted log as it grew): a table keeps its scroll, and what is picked if it is all above `from`
}

/// Reorder, and of tailMerged the first position replaced
struct Reordering
{
    Reorder how;
    size_t from; /// of tailMerged: the first position replaced, those before it stay
}

/// How the content after an OrderReplaced is that of the version before: of a tail merged (`tailMerged`), `from` is the
/// first position of the view replaced (OrderReplaced.mainFrom or searchFrom)
Reordering reorderingOf(bool tailMerged, size_t from) pure nothrow @nogc @safe
{
    return tailMerged ? Reordering(Reorder.tailMerged, from) : Reordering(Reorder.sameRows);
}

/// How the content after two reorderings, `first` then `second`, is that before both: the tail from the first position either
/// replaced, or any row in another place if one of them moved any
Reordering joined(Reordering first, Reordering second) pure nothrow @nogc @safe
in (first.how != Reorder.none && second.how != Reorder.none)
{
    if (first.how == Reorder.sameRows || second.how == Reorder.sameRows)
        return Reordering(Reorder.sameRows);
    return Reordering(Reorder.tailMerged, first.from < second.from ? first.from : second.from);
}
