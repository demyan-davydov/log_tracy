//! How the content of a version of a view is that of the version before, reordered (OrderReplaced): what the tables
//! of the views hear of it (ReadyView, SearchResultsView, ViewVersion), so as to keep their place and what is picked.
module ui.reordering;

import domain.document : OrderReplaced;

/// How the content is that of the version before
enum Reorder : ubyte
{
    none, /// it is not: another content
    sameRows, /// the same rows in another order (a sort by time): a table keeps the row it showed first
    tailMerged, /// the rows there were and more, those from `Reordering.from` on replaced (records merged into a
    /// sorted log as it grew): a table keeps its scroll, and what is picked if it is all above `from`
}

/// Reorder, and of tailMerged the first position replaced
struct Reordering
{
    Reorder how;
    size_t from; /// of tailMerged: the first position replaced, those before it stay
}

/// How the content after `e` is that of the version before; of a tail merged, `from` is the first position of the view
/// replaced (OrderReplaced.mainFrom or searchFrom)
Reordering reorderingOf(in OrderReplaced e, size_t from)
{
    return e.tailMerged ? Reordering(Reorder.tailMerged, from) : Reordering(Reorder.sameRows);
}
