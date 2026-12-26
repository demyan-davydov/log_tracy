//! The change of the order of its views a document asks of its index, from the UI thread (OrderRequest): asked,
//! cancelled, waiting for the pass running, told to the index once none runs; how the last change ended, and a sort
//! that found no time, or the records in order, remembered until the log has more records (noTimeIn, inOrderIn). The pass of the index that does it is
//! domain/index/time_sort_run. Also where a change asked is (OrderChangePhase, of OrderState) and the pass of the index
//! running as the document sees it (PassNow: of the order, or any other: of the views, the time summary, the statistics of File Info).
module domain.order_request;

import domain.index.time_sort_run : OrderChangeEnd, ViewOrder;

//! Where a change of the order asked for is (OrderState)
enum OrderChangePhase : ubyte
{
    none, //!< none asked: the views show the order asked for last (a pass of a change cancelled may still run: it
          //!< ends with OrderChangeEnded(cancelled), or shown if it was past its last look at the cancel)
    waitsForPass, //!< it waits for the pass running to end: the filter, the search, the file read further, the time
                  //!< summary (OrderWait)
    runs, //!< its pass runs
}

//! The pass of the index running, as its document sees it from the UI thread (LogDocument, OrderRequest)
enum PassNow : ubyte
{
    none, //!< cleared when its PassFinished is dispatched (the slot is idle by then)
    views, //!< of the load, the views, the time summary and the count for File Info: the operations of the user, or none
           //!< (a summary or a count alone)
    order, //!< of the order of the views only, a sort by time or the way back to the order of the file
           //!< (LogIndex.buildsOrderOnly): what is asked meanwhile waits for it
}

//! What the document is to do of a step of OrderRequest
struct OrderStep
{
    enum Kind : ubyte
    {
        nothing,
        tell, //!< tell the index the order `order` (LogIndex.wantOrder), then start a pass if it is behind
        cancelOrderPass, //!< cancel the pass of the order running (LogIndex.cancelOrder): its end tells what is shown
    }

    Kind kind;
    ViewOrder order; //!< of `tell`
}

//! @brief The change of the order of its views a document asks of its index (startTimeSort, showFileOrder,
//! cancelOrderChange), as a small state machine: the document tells it what happens and does the steps it answers.
//! The index is told while no pass runs; a change asked while one runs waits for its end.
//!
//! | state   | ask (another order)                       | cancel                    | the pass ends   | drop             |
//! |---------|-------------------------------------------|---------------------------|-----------------|------------------|
//! | none    | no pass: told (tell); a pass: pending     | -                         | -               | -             |
//! | pending | as none; back to shown in a sort: cancelOrderPass, pending | none, or pending to shown | (tellPending)   | pending to shown |
//! | told    | as pending | none (tell shown, or cancelOrderPass) | of the order: none | pending to shown |
//!
//! A sort waits for the time summary as for any pass (LogIndex.wantOrder: the pass of the views builds it); asking back for the order shown
//! while the pass of the order runs cancels it (cancelOrderPass), as cancel does; but that order stays asked: shown by the
//! pass at the last moment, the other one goes back, while after cancel it stays.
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
    private size_t _inOrderUpTo = size_t.max; // the records a sort found in time order (inOrderIn), size_t.max if none did

    //! @brief The views are to show `order`; `shown` is what they show, `pass` the pass running
    //! @returns tell it to the index, cancel the pass of the order that runs (the order shown is asked back), or nothing:
    //!   it is asked already, or waits for the pass (tellPending)
    OrderStep ask(ViewOrder order, ViewOrder shown, PassNow pass) pure nothrow @nogc
    {
        if (order == asked(shown))
            return OrderStep.init;
        _asked = order;
        if (pass == PassNow.order && order == shown)
        {
            // Back while the other order is built: it is of no use. The pass may be past its last look at the cancel
            // and show it all the same: the order asked is told once it ended (tellPending)
            _state = State.pending;
            return OrderStep(OrderStep.Kind.cancelOrderPass);
        }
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
        if (pass == PassNow.order)
        {
            _state = State.none;
            return OrderStep(OrderStep.Kind.cancelOrderPass);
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
        if (end == OrderChangeEnd.inOrder)
            _inOrderUpTo = records;
        if (_state == State.told)
            _state = State.none; // the change that ran; one asked meanwhile is pending
    }

    //! @brief A change asked of no pass ends at once as `end` (the document knew it would: the records the time summary
    //! tells go by time already, or have no time: inOrder, noTimes); nothing asked waits on. While none is asked (idle)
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
    //! @return whether a change to another order was asked: it ended cancelled (lastEnd), to be told so
    bool drop(ViewOrder shown) pure nothrow @nogc
    {
        const dropped = asked(shown) != shown;
        if (dropped)
            _end = OrderChangeEnd.cancelled;
        _asked = shown;
        _state = State.pending;
        return dropped;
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
        return pass == PassNow.order ? OrderChangePhase.runs : OrderChangePhase.waitsForPass;
    }

    //! How the last change of the order ended
    OrderChangeEnd lastEnd() const pure nothrow @nogc
    {
        return _end;
    }

    //! A sort found no time in the records of the log, and it has no more than `records` now: it can't be sorted
    //! (OrderUnavailable.noTimeRead); more records may have times
    bool noTimeIn(size_t records) const pure nothrow @nogc
    {
        return _timelessUpTo != size_t.max && records <= _timelessUpTo;
    }

    //! A sort found the records of the log in time order, and it has no more than `records` now: they go by time
    //! (OrderUnavailable.alreadyByTime) though the time summary may not tell it; one of more records may go back
    bool inOrderIn(size_t records) const pure nothrow @nogc
    {
        return _inOrderUpTo != size_t.max && records <= _inOrderUpTo;
    }
}

@("OrderRequest: asked with no pass running the index is told; the pass of the order ends it")
unittest
{
    OrderRequest request;
    const step = request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.byTime);
    assert(request.asked(ViewOrder.file) == ViewOrder.byTime);
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.waitsForPass);
    assert(request.phase(ViewOrder.file, PassNow.order) == OrderChangePhase.runs);
    assert(request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.order).kind == OrderStep.Kind.nothing, "asked already");
    request.passEnded(true, OrderChangeEnd.shown, 10);
    assert(request.phase(ViewOrder.byTime, PassNow.none) == OrderChangePhase.none);
    assert(request.lastEnd == OrderChangeEnd.shown);
}

@("OrderRequest: asked while a pass runs it waits for its end, either order")
unittest
{
    OrderRequest request;
    assert(request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.views).kind == OrderStep.Kind.nothing);
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.waitsForPass);
    request.passEnded(false, OrderChangeEnd.none, 10);
    const step = request.tellPending(ViewOrder.file);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.byTime);
    assert(request.tellPending(ViewOrder.file).kind == OrderStep.Kind.nothing, "told once");

    OrderRequest back;
    assert(back.ask(ViewOrder.file, ViewOrder.byTime, PassNow.views).kind == OrderStep.Kind.nothing);
    assert(back.phase(ViewOrder.byTime, PassNow.views) == OrderChangePhase.waitsForPass);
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
    assert(running.cancel(ViewOrder.file, PassNow.order).kind == OrderStep.Kind.cancelOrderPass);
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

@("OrderRequest: a sort that found the records in order is remembered until the log has more records")
unittest
{
    OrderRequest request;
    assert(!request.inOrderIn(0), "no sort yet");
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    request.passEnded(true, OrderChangeEnd.inOrder, 5);
    assert(request.inOrderIn(5) && !request.inOrderIn(6), "more records: one may go back");
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    request.passEnded(true, OrderChangeEnd.cancelled, 6);
    assert(request.inOrderIn(5), "another end tells nothing of the order");
}

@("OrderRequest: asking back for the order shown while the sort runs cancels it")
unittest
{
    OrderRequest request;
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(request.ask(ViewOrder.file, ViewOrder.file, PassNow.order).kind == OrderStep.Kind.cancelOrderPass);
    assert(request.phase(ViewOrder.file, PassNow.order) == OrderChangePhase.none);
}

@("OrderRequest: asked back as the sort was about to be shown, the order asked for last is told once its pass ended")
unittest
{
    OrderRequest late;
    late.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    late.ask(ViewOrder.file, ViewOrder.file, PassNow.order);
    late.passEnded(true, OrderChangeEnd.shown, 10); // the pass was past its last look at the cancel
    const back = late.tellPending(ViewOrder.byTime);
    assert(back.kind == OrderStep.Kind.tell && back.order == ViewOrder.file, "not left by time");
    assert(late.asked(ViewOrder.byTime) == ViewOrder.file);

    OrderRequest inTime;
    inTime.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    inTime.ask(ViewOrder.file, ViewOrder.file, PassNow.order);
    inTime.passEnded(true, OrderChangeEnd.cancelled, 10);
    inTime.tellPending(ViewOrder.file);
    assert(inTime.idle && inTime.lastEnd == OrderChangeEnd.cancelled, "the usual end: nothing waits");
}

@("OrderRequest: dropped, a change told waits no more and the index is told the order shown")
unittest
{
    OrderRequest request;
    request.ask(ViewOrder.byTime, ViewOrder.file, PassNow.none);
    assert(request.drop(ViewOrder.file) && request.lastEnd == OrderChangeEnd.cancelled);
    assert(!request.drop(ViewOrder.file), "dropped already");
    assert(request.phase(ViewOrder.file, PassNow.views) == OrderChangePhase.none);
    assert(request.asked(ViewOrder.file) == ViewOrder.file);
    const step = request.tellPending(ViewOrder.file);
    assert(step.kind == OrderStep.Kind.tell && step.order == ViewOrder.file);
    assert(request.tellPending(ViewOrder.file).kind == OrderStep.Kind.nothing);
}
