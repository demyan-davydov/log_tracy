//! The change of the order the views show the records in (the order of the file, or by time), a pass of its
//! own: the order asked for, its cancel and progress, how the last change ended (OrderRun), and its work
//! (orderViews): the order built (sortByTime), the indexes of the views translated into its ranks. What it
//! builds no reader reads yet: its holder (LogIndex) publishes it (ViewIndexes.exchange), under its lock.
//! How a sorted order grows as records are added is domain/index/order_growth; the change as the document asks it,
//! domain/order_request.
module domain.index.time_sort_run;

import core.exception : onOutOfMemoryError;

import domain.index.block_loop : ScanProgress;
import domain.index.record_store : Records;
import domain.index.time_sort : sortByTime, SortedTimes, TimesOfRecords, TimeSortEnd;
import domain.index.views : OrderedIndexes, ViewIndexes;

//! The order the views show the records in
enum ViewOrder : ubyte
{
    file, //!< the order of the file
    byTime, //!< by time (sortByTime)
}

//! How a change of the order ended (OrderChangeEnded)
enum OrderChangeEnd : ubyte
{
    none, //!< no change has ended yet
    shown, //!< the views show the order asked for
    cancelled, //!< given up: cancelled, the file lost or closing
    noTimes, //!< no record has a time: nothing to sort by (OrderUnavailable.noTimeRead from then on)
    inOrder, //!< not sorted: the records go by time already, the views stay in the order of the file (told to the user)
}

//! The order `views` show the records in
ViewOrder orderOf(ref const ViewIndexes views) pure nothrow @nogc
{
    return views.sorted ? ViewOrder.byTime : ViewOrder.file;
}

//! @brief The change of the order of its holder's views: the order asked for (want), a pass of its own that
//! builds it (build), its cancel, progress and end. Its holder runs the pass while no other runs and publishes
//! what it built; the cancel is told from another thread
struct OrderRun
{
    import core.atomic : atomicLoad, atomicStore;

    private shared ViewOrder _wanted; // written by the pass (a change given up), read by the window (done)
    private bool _ordersOnly; // the pass running (or the last one) was started to change the order only
    private bool _rowsMoved; // the last change shown moved the rows: not of rows in the order of the file both ways
    private shared bool _cancelled;
    private OrderChangeEnd _end;
    private ScanProgress _progress; // the records the sort of the running pass went through

    //! The views are to show `order`: a pass changes it when it isn't the one shown (behind)
    void want(ViewOrder order) nothrow @nogc
    {
        atomicStore(_wanted, order);
        atomicStore(_cancelled, false);
    }

    //! The order asked for last (want), or the one shown once a change was given up
    ViewOrder wanted() const pure nothrow @nogc
    {
        return atomicLoad(_wanted);
    }

    //! The pass of the order gives up: the views stay as they were. Told from any thread while it runs
    void cancel() nothrow @nogc
    {
        atomicStore(_cancelled, true);
    }

    //! The order asked for is not the one `views` show
    bool behind(ref const ViewIndexes views) const pure nothrow @nogc
    {
        return atomicLoad(_wanted) != orderOf(views);
    }

    //! A pass starts: it changes the order only (`ordersOnly`), or does other things
    void passStarts(bool ordersOnly) nothrow
    {
        _ordersOnly = ordersOnly;
        _progress = ordersOnly ? new ScanProgress : null;
    }

    //! @returns true if the last change shown moved the rows of the views: false for rows in the order of the file
    //!   before and after (OrderedIndexes.rowsInFileOrder)
    bool rowsMoved() const pure nothrow @nogc
    {
        return _rowsMoved;
    }

    //! The pass running (or the last one) was started to change the order only (passStarts)
    bool ordersOnly() const pure nothrow @nogc
    {
        return _ordersOnly;
    }

    //! How the last pass of the order ended
    OrderChangeEnd end() const pure nothrow @nogc
    {
        return _end;
    }

    //! @brief How far the sort of the pass running has got, of `records` records, 0 to 1: sortByTime goes through
    //! each record twice (its runs, then the merge). 0 for no such pass, and for a change to the order of the
    //! file (no sort)
    double done(size_t records) const nothrow @nogc
    {
        if (_progress is null || atomicLoad(_wanted) != ViewOrder.byTime || records == 0)
            return 0;
        const share = _progress.positions / (2.0 * records);
        return share < 1 ? share : 1;
    }

    //! @brief The work of the pass: builds into `next` the order asked for and the indexes of `views` in it
    //! (orderViews), giving up as `records` does (Records.givesUp) or for cancel. If not to be shown (records in
    //! order already too), the order asked for falls back to the one `views` show: a change given up is not asked
    //! again
    //! @return true if `next` is to be shown (ViewIndexes.exchange)
    bool build(Records records, ref const ViewIndexes views, ref OrderedIndexes next)
    {
        bool cancelled() nothrow @nogc => atomicLoad(_cancelled) || records.givenUp;
        _end = orderViews(atomicLoad(_wanted), timesOfRecords(records), views, &cancelled, _progress, next);
        const shown = _end == OrderChangeEnd.shown;
        _rowsMoved = shown && !(views.rowsInFileOrder && next.rowsInFileOrder);
        if (!shown)
            atomicStore(_wanted, orderOf(views));
        return shown;
    }
}

//! The records of `records` to sort by time: their times by Records.timeOf (the first Time column), the time
//! summary (timeBlocks) letting the sort skip the blocks it knows are in order
TimesOfRecords timesOfRecords(Records records)
{
    return TimesOfRecords(records.length, records.timeBlocks,
        (size_t record, out long ns) => records.timeOf(record, ns), records.timesDecided);
}

//! @brief Builds into `next` the order `order` and the indexes of `views` in its ranks: what
//! ViewIndexes.exchange takes. Read off the lock: nothing changes `views` while it runs.
//! @param times - the records to sort (timesOfRecords): those of the indexes of `views`, and maybe more
//! @param cancelled - asked as the sort goes (sortByTime), before the translation, as it goes and after it: true stops it, and
//!   stays true
//! @param progress - counts the records the sort goes through (sortByTime); null: none
//! @param next - OrderedIndexes.init; left of no use unless the end is `shown`
//! @return `shown` once `next` is built (the order of the file too); `inOrder` for records sorted in the order of
//!   the file (nothing is translated: the views stay as they are); else why not. Memory not taken: an
//!   `OutOfMemoryError` (the app ends, utils/fatal)
OrderChangeEnd orderViews(ViewOrder order, TimesOfRecords times, ref const ViewIndexes views,
    scope bool delegate() nothrow @nogc cancelled, ScanProgress progress, ref OrderedIndexes next)
{
    if (order == ViewOrder.byTime)
    {
        const end = sortByTime(times, cancelled, progress, next.order);
        if (end != TimeSortEnd.sorted)
            return changeEndOf(end);
        if (next.order.isIdentity)
        {
            next = OrderedIndexes.init; // its order of no use, let go with it
            return OrderChangeEnd.inOrder;
        }
    }
    next.sorted = order == ViewOrder.byTime;
    if (next.sorted)
        next.times = SortedTimes(times);
    if (cancelled())
        return OrderChangeEnd.cancelled;
    if (!views.translateInto(next, cancelled) && !cancelled())
        onOutOfMemoryError(); // off the lock: `next` is read by no one yet
    return cancelled() ? OrderChangeEnd.cancelled : OrderChangeEnd.shown; // told while it translated: not shown
}

private OrderChangeEnd changeEndOf(TimeSortEnd end) pure nothrow @nogc
{
    final switch (end)
    {
    case TimeSortEnd.sorted:
        return OrderChangeEnd.shown;
    case TimeSortEnd.cancelled:
        return OrderChangeEnd.cancelled;
    case TimeSortEnd.noTimes:
        return OrderChangeEnd.noTimes;
    }
}

version (unittest)
{
    // The views of 6 records: the filter shows 1, 2, 4; the search, 2 and 4
    private void filteredViews(ref ViewIndexes views)
    {
        views.filterMain(true);
        assert(views.appendMain([1u, 2, 4]) && views.appendSearch([2u, 4]));
    }

    private size_t[] rows(ref ViewIndexes views)
    {
        size_t[] r;
        foreach (p; views.mainFirst .. views.mainLength(6))
            r ~= views.mainRecordAt(p);
        return r;
    }
}

@("orderViews: sorted by time, the filter and the search translated; then back to the order of the file")
unittest
{
    import domain.index.time_summary : TimeBlocks;

    static immutable long[] times = [50, 40, 30, 20, 10, 60]; // by time: 4 3 2 1 0 5
    auto ofRecords = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    ViewIndexes views;
    filteredViews(views);
    OrderedIndexes next;
    assert(orderViews(ViewOrder.byTime, ofRecords, views, () => false, null, next) == OrderChangeEnd.shown);
    views.exchange(next);
    assert(views.sorted && rows(views) == [4, 2, 1]);
    assert(views.searchRecordAt(0) == 4 && views.searchRecordAt(1) == 2);

    OrderedIndexes back;
    assert(orderViews(ViewOrder.file, ofRecords, views, () => false, null, back) == OrderChangeEnd.shown);
    views.exchange(back);
    assert(!views.sorted && rows(views) == [1, 2, 4]);
    assert(views.searchRecordAt(0) == 2 && views.searchRecordAt(1) == 4);
}

@("orderViews: records in order by time already end inOrder: nothing translated, the views stay in the order of the file")
unittest
{
    import domain.index.time_summary : TimeBlocks;

    static immutable long[] times = [10, 20, 20, 30, 40, 50];
    auto ofRecords = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    ViewIndexes views;
    filteredViews(views);
    OrderedIndexes next;
    assert(orderViews(ViewOrder.byTime, ofRecords, views, () => false, null, next) == OrderChangeEnd.inOrder);
    assert(!next.sorted && next.filter.length == 0, "nothing to show");
}

@("OrderRun: records in order already are not shown sorted: the order asked falls back to the file's")
unittest
{
    import domain.index.test_store : canStore;

    auto store = canStore([1, 2, 3, 4, 5]);
    ViewIndexes views;
    OrderRun run;
    run.want(ViewOrder.byTime);
    run.passStarts(true);
    OrderedIndexes next;
    assert(!run.build(store.records, views, next) && run.end == OrderChangeEnd.inOrder);
    assert(!run.behind(views) && !run.rowsMoved, "asked for no more: no pass of the order without end");
}

@("orderViews: a cancel during the translation is told: the order is not to be shown")
unittest
{
    import domain.index.time_summary : TimeBlocks;

    auto ofRecords = TimesOfRecords(6, TimeBlocks.init, (size_t record, out long ns) => false);
    ViewIndexes views;
    filteredViews(views);
    OrderedIndexes next;
    size_t asked;
    // Asked before the translation (false) and after it (true): as if told while it ran
    assert(orderViews(ViewOrder.file, ofRecords, views, () => asked++ > 0, null, next) == OrderChangeEnd.cancelled);
}

@("orderViews: a cancel told as the order is built or the indexes translated stops it there, not at their end")
unittest
{
    import domain.index.time_summary : TimeBlocks;

    static immutable long[] times = [50, 40, 30, 20, 10, 5];
    auto ofRecords = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    ViewIndexes views;
    filteredViews(views);
    size_t asks;
    {
        OrderedIndexes next;
        assert(orderViews(ViewOrder.byTime, ofRecords, views, () { ++asks; return false; }, null, next)
            == OrderChangeEnd.shown);
    }
    assert(asks > 6, "asked by its steps too");
    foreach (stopAt; 1 .. asks + 1)
    {
        size_t asked;
        OrderedIndexes next;
        assert(orderViews(ViewOrder.byTime, ofRecords, views, () => ++asked >= stopAt, null, next)
            == OrderChangeEnd.cancelled);
        assert(asked <= stopAt + 2, "no step goes on after it");
    }
}

@("OrderRun: a change that ends otherwise than shown (an empty log) is asked for no more; done starts at 0")
unittest
{
    import domain.index.record_store : Records;

    ViewIndexes views;
    OrderRun run;
    run.want(ViewOrder.byTime);
    assert(run.behind(views));
    run.passStarts(true);
    assert(run.ordersOnly && run.done(10) == 0);
    OrderedIndexes next;
    assert(!run.build(Records.init, views, next) && run.end == OrderChangeEnd.noTimes, "no records: nothing to sort by");
    assert(!run.behind(views), "given up: the order shown is the one asked for");
}

@("orderViews: a cancel before the translation leaves the views as they were")
unittest
{
    import domain.index.time_summary : TimeBlocks;

    auto ofRecords = TimesOfRecords(6, TimeBlocks.init, (size_t record, out long ns) => false);
    ViewIndexes views;
    filteredViews(views);
    OrderedIndexes next;
    // To the order of the file: no sort, the cancel is asked before the translation only
    assert(orderViews(ViewOrder.file, ofRecords, views, () => true, null, next) == OrderChangeEnd.cancelled);
    assert(next.filter.length == 0 && rows(views) == [1, 2, 4]);
}

@("orderViews: memory not taken by the translation is an OutOfMemoryError: the app ends (utils/fatal)")
unittest
{
    import core.exception : OutOfMemoryError;
    import domain.index.time_summary : TimeBlocks;
    import std.exception : assertThrown;
    import utils.big_memory : withAllocationsFailing;

    auto ofRecords = TimesOfRecords(6, TimeBlocks.init, (size_t record, out long ns) => false);
    ViewIndexes views;
    filteredViews(views);
    OrderedIndexes next;
    withAllocationsFailing({
        assertThrown!OutOfMemoryError(orderViews(ViewOrder.file, ofRecords, views, () => false, null, next));
    });
}
