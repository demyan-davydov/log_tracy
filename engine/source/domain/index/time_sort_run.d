//! The change of the order the views show the records in (the order of the file, or by time), a pass of its
//! own: the order asked for, its cancel and progress, how the last change ended (OrderRun), the change as the document
//! asks it and waits for its pass (OrderRequest; it also remembers a sort that found no time until the log has more
//! records: noTimeIn), and its work
//! (orderViews): the order built (sortByTime), the indexes of the views translated into its ranks. What it
//! builds no reader reads yet: its holder (LogIndex) publishes it (ViewIndexes.exchange), under its lock.
//! How a sorted order grows as records are added is domain/index/order_growth.
module domain.index.time_sort_run;

import core.exception : onOutOfMemoryError;

import domain.index.block_loop : ScanProgress;
import domain.index.record_store : Records;
import domain.index.time_sort : sortByTime, TimesOfRecords, TimeSortEnd;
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
    tooBig, //!< the order would take more than its limit
    noTimes, //!< no record has a time: nothing to sort by (TimeSortUnavailable.noTimeRead from then on)
    inOrder, //!< not sorted: the records go by time already, the views stay in the order of the file (told to the user)
}

//! Where a change of the order asked for is (TimeSortState)
enum OrderChangePhase : ubyte
{
    none, //!< none asked: the views show the order asked for last (a pass of a change cancelled may still run: it
          //!< ends with OrderChangeEnded(cancelled))
    waitsForViews, //!< it waits for the pass running to end: the filter, the search, the file read further, the time
                   //!< summary (OrderWait)
    runs, //!< its pass runs
}

//! The pass of the index running, as its document sees it from the UI thread (LogDocument, OrderRequest)
enum PassNow : ubyte
{
    none, //!< cleared when its PassFinished is dispatched (the slot is idle by then)
    views, //!< of the load, the views and the time summary: the operations of the user, or none (a summary alone)
    sort, //!< of the order of the views only (LogIndex.buildsOrderOnly): what is asked meanwhile waits for it
}

//! What the document is to do of a step of OrderRequest
struct OrderStep
{
    enum Kind : ubyte
    {
        nothing,
        tell, //!< tell the index the order `order` (LogIndex.wantOrder), then start a pass if it is behind
        cancelSort, //!< cancel the pass of the order running (LogIndex.cancelOrder): its end tells what is shown
    }

    Kind kind;
    ViewOrder order; //!< of `tell`
}

//! @brief The change of the order of its views a document asks of its index (startTimeSort, showFileOrder,
//! cancelTimeSort), as a small state machine: the document tells it what happens and does the steps it answers.
//! The index is told while no pass runs; a change asked while one runs waits for its end.
//!
//! | state   | ask (another order)                       | cancel                    | the pass ends   | drop             |
//! |---------|-------------------------------------------|---------------------------|-----------------|------------------|
//! | none    | no pass: told (tell); a pass: pending     | -                         | -               | -             |
//! | pending | the same                                  | none, or pending to shown | (tellPending)   | pending to shown |
//! | told    | the same; back to shown in a sort: cancel | none (tell shown, or cancelSort) | of the order: none | pending to shown |
//!
//! A sort waits for the time summary as for any pass (LogIndex.wantOrder: the pass of the views builds it); asking back for the order shown
//! while the pass of the order runs cancels it (cancelSort), as cancel does.
struct OrderRequest
{
    private enum State : ubyte
    {
        none, // the views show the order asked for last
        pending, // asked while a pass ran: told to the index once none runs (tellPending)
        told, // told to the index: a pass of it runs once the views have nothing left
    }

    private State _state;
    private ViewOrder _asked; // of a change (not none)
    private OrderChangeEnd _end;
    private size_t _timelessUpTo = size_t.max; // the records a sort found no time in (noTimeIn), size_t.max if none did

    //! @brief The views are to show `order`; `shown` is what they show, `pass` the pass running
    OrderStep ask(ViewOrder order, ViewOrder shown, PassNow pass) pure nothrow @nogc
    {
        if (order == asked(shown))
            return OrderStep.init;
        if (pass == PassNow.sort && order == shown)
            return cancel(shown, pass); // back while the other order is built: it is of no use
        _asked = order;
        if (pass != PassNow.none)
        {
            _state = State.pending;
            return OrderStep.init;
        }
        _state = State.told;
        return OrderStep(OrderStep.Kind.tell, order);
    }

    //! The change asked for is given up: the views stay as they show
    OrderStep cancel(ViewOrder shown, PassNow pass) pure nothrow @nogc
    {
        if (_state == State.none)
            return OrderStep.init;
        if (pass == PassNow.sort)
        {
            _state = State.none;
            return OrderStep(OrderStep.Kind.cancelSort);
        }
        if (pass != PassNow.none)
        {
            _asked = shown; // the index may want the change told before: told the order shown once the pass ends
            _state = State.pending;
            return OrderStep.init;
        }
        _state = State.none;
        return OrderStep(OrderStep.Kind.tell, shown);
    }

    //! A pass ended (not one no pass comes after: drop); `ofOrder`: the pass of the order, ended as `end` with the
    //! log of `records` records (a sort that found no time in them: noTimeIn)
    void passEnded(bool ofOrder, OrderChangeEnd end, size_t records) pure nothrow @nogc
    {
        if (!ofOrder)
            return;
        _end = end;
        if (end == OrderChangeEnd.noTimes)
            _timelessUpTo = records;
        if (_state == State.told)
            _state = State.none; // the change that ran; one asked meanwhile is pending
    }

    //! @brief A change asked of no pass ends at once as `end` (the document knew it would: records the time summary tells
    //! go by time already); nothing asked waits on. While none is asked (idle)
    void endedAtOnce(OrderChangeEnd end) pure nothrow @nogc
    {
        assert(idle, "a change is asked");
        _end = end;
    }

    //! No change is asked: the views show the order asked for last
    bool idle() const pure nothrow @nogc
    {
        return _state == State.none;
    }

    //! No pass runs: a change asked while one ran is told now
    OrderStep tellPending(ViewOrder shown) pure nothrow @nogc
    {
        if (_state != State.pending)
            return OrderStep.init;
        _state = _asked == shown ? State.none : State.told;
        return OrderStep(OrderStep.Kind.tell, _asked);
    }

    //! @brief No pass is to come after the one running, or one ended without the change (the document failed,
    //! its source is lost, the pass of the order failed): the change asked is dropped, and the index is to be told
    //! the order `shown` once no pass runs (tellPending), so that it asks for no pass of the order
    void drop(ViewOrder shown) pure nothrow @nogc
    {
        _asked = shown;
        _state = State.pending;
    }

    //! The order the views are to show once the change asked is done: `shown` if none is asked
    ViewOrder asked(ViewOrder shown) const pure nothrow @nogc
    {
        return _state == State.none ? shown : _asked;
    }

    //! Where the change asked is, `pass` running
    OrderChangePhase phase(ViewOrder shown, PassNow pass) const pure nothrow @nogc
    {
        if (asked(shown) == shown)
            return OrderChangePhase.none;
        return pass == PassNow.sort ? OrderChangePhase.runs : OrderChangePhase.waitsForViews;
    }

    //! How the last change of the order ended
    OrderChangeEnd lastEnd() const pure nothrow @nogc
    {
        return _end;
    }

    //! A sort found no time in the records of the log, and it has no more than `records` now: it can't be sorted
    //! (TimeSortUnavailable.noTimeRead); more records may have times
    bool noTimeIn(size_t records) const pure nothrow @nogc
    {
        return _timelessUpTo != size_t.max && records <= _timelessUpTo;
    }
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
        bool cancelled() => records.givesUp(() => atomicLoad(_cancelled));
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
        (size_t record, out long ns) => records.timeOf(record, ns));
}

//! @brief Builds into `next` the order `order` and the indexes of `views` in its ranks: what
//! ViewIndexes.exchange takes. Read off the lock: nothing changes `views` while it runs.
//! @param times - the records to sort (timesOfRecords): those of the indexes of `views`, and maybe more
//! @param cancelled - asked as the sort goes (sortByTime), before the translation and after it: true stops it
//! @param progress - counts the records the sort goes through (sortByTime); null: none
//! @param next - OrderedIndexes.init; left of no use unless the end is `shown`
//! @return `shown` once `next` is built (the order of the file too); `inOrder` for records sorted in the order of
//!   the file (nothing is translated: the views stay as they are); else why not. Memory not taken: an
//!   `OutOfMemoryError` (the app ends, utils/fatal)
OrderChangeEnd orderViews(ViewOrder order, TimesOfRecords times, ref const ViewIndexes views,
    scope bool delegate() cancelled, ScanProgress progress, ref OrderedIndexes next)
{
    if (order == ViewOrder.byTime)
    {
        const end = sortByTime(times, size_t.max, cancelled, progress, next.order);
        if (end != TimeSortEnd.sorted)
            return changeEndOf(end);
        if (next.order.isIdentity)
        {
            next = OrderedIndexes.init; // its order of no use, let go with it
            return OrderChangeEnd.inOrder;
        }
    }
    next.sorted = order == ViewOrder.byTime;
    if (cancelled())
        return OrderChangeEnd.cancelled;
    if (!views.translateInto(next))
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
    case TimeSortEnd.tooBig:
        return OrderChangeEnd.tooBig;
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

@("OrderRequest: asked with no pass running the index is told; the pass of the order ends it")
unittest
{
    OrderRequest request;
    const step = request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.byTime);
    assert(request.asked(ViewOrder.file) == ViewOrder.byTime);
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.waitsForViews);
    assert(request.phase(ViewOrder.file, PassNow.sort) == OrderChangePhase.runs);
    assert(request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.sort).kind == OrderStep.Kind.nothing, "asked already");
    request.passEnded(true, OrderChangeEnd.shown, 10);
    assert(request.phase(ViewOrder.byTime, PassNow.none) == OrderChangePhase.none);
    assert(request.lastEnd == OrderChangeEnd.shown);
}

@("OrderRequest: asked while a pass runs it waits for its end, either order")
unittest
{
    OrderRequest request;
    assert(request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.views).kind == OrderStep.Kind.nothing);
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.waitsForViews);
    request.passEnded(false, OrderChangeEnd.none, 10);
    const step = request.tellPending(ViewOrder.file);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.byTime);
    assert(request.tellPending(ViewOrder.file).kind == OrderStep.Kind.nothing, "told once");

    OrderRequest back;
    assert(back.ask(ViewOrder.file, ViewOrder.byTime, PassNow.views).kind == OrderStep.Kind.nothing);
    assert(back.phase(ViewOrder.byTime, PassNow.views) == OrderChangePhase.waitsForViews);
}

@("OrderRequest: cancel drops a change waiting, cancels the pass of the order running, or tells the order shown")
unittest
{
    OrderRequest waiting;
    waiting.ask(ViewOrder.byTime, ViewOrder.file, PassNow.views);
    assert(waiting.cancel(ViewOrder.file, PassNow.views).kind == OrderStep.Kind.nothing);
    assert(waiting.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.none);
    const back = waiting.tellPending(ViewOrder.file);
    assert(back.kind == OrderStep.Kind.tell && back.order == ViewOrder.file, "the index may want the sort: told no");
    assert(waiting.phase(ViewOrder.file, PassNow.none) == OrderChangePhase.none);

    OrderRequest told;
    told.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    const shown = told.cancel(ViewOrder.file, PassNow.none);
    assert(shown.kind == OrderStep.Kind.tell && shown.order == ViewOrder.file);
    assert(told.phase(ViewOrder.file, PassNow.none) == OrderChangePhase.none);

    OrderRequest running;
    running.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(running.cancel(ViewOrder.file, PassNow.sort).kind == OrderStep.Kind.cancelSort);
    running.passEnded(true, OrderChangeEnd.cancelled, 10);
    assert(running.lastEnd == OrderChangeEnd.cancelled && running.asked(ViewOrder.file) == ViewOrder.file);
    assert(running.cancel(ViewOrder.file, PassNow.none).kind == OrderStep.Kind.nothing, "nothing asked");
}

@("OrderRequest: a sort that found no time is remembered until the log has more records")
unittest
{
    OrderRequest request;
    assert(!request.noTimeIn(0), "no sort yet");
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    request.passEnded(true, OrderChangeEnd.noTimes, 5);
    assert(request.noTimeIn(5) && !request.noTimeIn(6), "more records: they may have times");
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    request.passEnded(true, OrderChangeEnd.cancelled, 6);
    assert(request.noTimeIn(5), "another end tells nothing of the times");
}

@("OrderRequest: asking back for the order shown while the sort runs cancels it")
unittest
{
    OrderRequest request;
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(request.ask(ViewOrder.file, ViewOrder.file, PassNow.sort).kind == OrderStep.Kind.cancelSort);
    assert(request.phase(ViewOrder.file, PassNow.sort) == OrderChangePhase.none);
}

@("OrderRequest: dropped, a change told waits no more and the index is told the order shown")
unittest
{
    OrderRequest request;
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    request.drop(ViewOrder.file);
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.none);
    assert(request.asked(ViewOrder.file) == ViewOrder.file);
    const step = request.tellPending(ViewOrder.file);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.file);
    assert(request.tellPending(ViewOrder.file).kind == OrderStep.Kind.nothing);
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
