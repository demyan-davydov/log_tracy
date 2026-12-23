//! The sort marks of the titles of a log table by the order its document shows (`OrderShown`, ui/view_listeners): which of
//! the Index and the column a sort by time goes by is marked sorted, or is being sorted by (`orderMarksOf`). The menu of a
//! tab checks its two items by the same rule (resources/time-sort.js `orderMenuItems`). Free of Sciter.
module ui.log_table.order_marks;

import domain.document : OrderChangePhase, OrderUnavailable, ViewOrder;
import ui.log_table.sort_mark : SortMark;
import ui.view_listeners : OrderShown;

/// The marks of the Index and of the column a sort by time goes by (`Document.timeSortColumnId`)
struct OrderMarks
{
    SortMark index;
    SortMark time;
}

/// @brief The marks of the order `order`. A change under way (phase not none: the views are to show the other order)
/// marks the column of the order to come `sorting`, from the moment it is asked; the rows stay in the order shown till
/// it is done, so its column stays `sorted`. Records that go by time already (OrderUnavailable.alreadyByTime, only
/// while the file order is shown) are sorted by both
OrderMarks orderMarksOf(in OrderShown order) pure nothrow @nogc @safe
{
    const changing = order.phase != OrderChangePhase.none;
    const byTime = order.shown == ViewOrder.byTime;
    OrderMarks marks;
    marks.index = !byTime ? SortMark.sorted : changing ? SortMark.sorting : SortMark.none;
    marks.time = byTime ? SortMark.sorted : changing ? SortMark.sorting
        : order.unavailable == OrderUnavailable.alreadyByTime ? SortMark.sorted : SortMark.none;
    return marks;
}

@("orderMarksOf: the order of the file marks the Index, by time the Time column; records by time already both")
unittest
{
    assert(orderMarksOf(OrderShown(ViewOrder.file)) == OrderMarks(SortMark.sorted, SortMark.none));
    assert(orderMarksOf(OrderShown(ViewOrder.byTime)) == OrderMarks(SortMark.none, SortMark.sorted));
    assert(orderMarksOf(OrderShown(ViewOrder.file, OrderChangePhase.none, OrderUnavailable.alreadyByTime))
        == OrderMarks(SortMark.sorted, SortMark.sorted));
    foreach (other; [OrderUnavailable.none, OrderUnavailable.loading, OrderUnavailable.stream, OrderUnavailable.noTimeColumn,
            OrderUnavailable.noTimeRead, OrderUnavailable.lost])
        assert(orderMarksOf(OrderShown(ViewOrder.file, OrderChangePhase.none, other)) == OrderMarks(SortMark.sorted, SortMark.none));
    assert(orderMarksOf(OrderShown(ViewOrder.byTime, OrderChangePhase.none, OrderUnavailable.lost))
        == OrderMarks(SortMark.none, SortMark.sorted), "a sorted log lost stays as it shows");
}

@("orderMarksOf: a change under way marks the column of the order to come sorting, waiting or running; the rows keep theirs")
unittest
{
    foreach (phase; [OrderChangePhase.waitsForPass, OrderChangePhase.runs])
    {
        assert(orderMarksOf(OrderShown(ViewOrder.file, phase)) == OrderMarks(SortMark.sorted, SortMark.sorting));
        assert(orderMarksOf(OrderShown(ViewOrder.byTime, phase)) == OrderMarks(SortMark.sorting, SortMark.sorted));
    }
}
