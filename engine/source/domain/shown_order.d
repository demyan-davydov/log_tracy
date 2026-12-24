//! ShownOrder: the order of its views as a document tells it, on the UI thread, whatever the index does meanwhile: the
//! order shown (another one only once the rows are told replaced), whether the times of the records never go back, read
//! as the log grows, and whether what is told of them is another thing than was told last. What is asked of the order:
//! domain/order_request; how it is told: Document.orderState, OrderStateChanged.
module domain.shown_order;

import domain.document : OrderUnavailable;
import domain.index.record_store : RecordsLease;
import domain.index.time_sort_run : ViewOrder;
import domain.time_search : TimeOrder, TimeOrderReader;

//! ditto; made anew with the document
struct ShownOrder
{
    // What of OrderState its change is told of (OrderStateChanged)
    private struct Facts
    {
        ViewOrder shown, asked;
        OrderUnavailable unavailable;
    }

    private ViewOrder _shown;
    private Facts _told; // the last ones told
    private TimeOrder _times = TimeOrder.unknown; // of the first _timesOf records
    private size_t _timesOf;
    private bool _passEnded; // since _times was read: the summary may tell more of the same records
    private TimeOrderReader _reader;

    //! The order the views show. The index switches to another on its thread, before the end of its pass is dispatched:
    //! this one follows with the rows (replaced)
    ViewOrder shown() const pure nothrow @nogc @safe
    {
        return _shown;
    }

    //! The rows of the views are told replaced by those in the order `order`, or that is what they showed
    void replaced(ViewOrder order) pure nothrow @nogc @safe
    {
        _shown = order;
    }

    //! A pass of the index ended
    void passEnded() pure nothrow @nogc @safe
    {
        _passEnded = true;
    }

    //! @brief Whether the times of the records never go back (TimeOrderReader). Asked in every round of the document: read
    //! again only if a pass ended or added records since, those not read yet
    //! @param length - the records of the log now, those a pass running added too
    //! @param lease - gives them to read: they stay while they are read
    TimeOrder times(size_t length, scope RecordsLease delegate() lease)
    {
        if (_passEnded || length != _timesOf)
        {
            _passEnded = false;
            _timesOf = length;
            auto held = lease();
            _times = _reader.orderOf(held.records);
        }
        return _times;
    }

    //! @brief Remembers what is told of the order now
    //! @returns whether it is another thing than was told last: to be told (OrderStateChanged)
    bool tells(ViewOrder asked, OrderUnavailable unavailable) pure nothrow @nogc @safe
    {
        const now = Facts(_shown, asked, unavailable);
        if (now == _told)
            return false;
        _told = now;
        return true;
    }
}

@("ShownOrder.tells: once for each change of the order shown, the one asked, or why none is offered")
unittest
{
    ShownOrder order;
    assert(order.tells(ViewOrder.file, OrderUnavailable.loading));
    assert(!order.tells(ViewOrder.file, OrderUnavailable.loading));
    assert(order.tells(ViewOrder.file, OrderUnavailable.none));
    assert(order.tells(ViewOrder.byTime, OrderUnavailable.none), "asked");
    order.replaced(ViewOrder.byTime);
    assert(order.shown == ViewOrder.byTime && order.tells(ViewOrder.byTime, OrderUnavailable.none));
    assert(!order.tells(ViewOrder.byTime, OrderUnavailable.none));
}

@("ShownOrder.times: read again once the log has more records or a pass ended, not otherwise")
unittest
{
    import domain.index.test_store : canLines, scanRest, storeOf, summarizeTimes, TestSource;
    import domain.index.time_summary : TimeSummaryOptions;
    import formats.can.candump : CandumpFormat;

    auto source = new TestSource(canLines([1, 2]));
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    size_t reads;
    ShownOrder order;
    TimeOrder now() => order.times(store.length, () { ++reads; return store.lease; });

    assert(now == TimeOrder.inOrder && now == TimeOrder.inOrder && reads == 1);
    source.write(canLines([4, 3]));
    scanRest(store);
    assert(now == TimeOrder.notInOrder && reads == 2, "no pass ended yet");
    order.passEnded();
    assert(now == TimeOrder.notInOrder && now == TimeOrder.notInOrder && reads == 3);
}
