//! SharedSource: one source of bytes held by several, closed by the last of them. A stream
//! read by another format keeps its capture so: opened anew in its place, or read beside it.
module log_core.shared_source;

import core.sync.mutex : Mutex;
import log_core.byte_source : ByteSource, PolledSource, RingSource;

//! @brief A holder of a source others hold too: the source is closed when the last one is.
//! Each holder is an object of its own, closed once. Each one may poll it (the documents that
//! follow it, on one thread: a poll only takes in what came). The head of a ring (RingSource) goes
//! as far as every holder open let it go, each from the head the source had when it began (at a
//! release or a poll, on the thread that polls: not when a holder closes); the source stops taking
//! once every holder open asked it to. One that asked while others didn't follows them
//! (followPoint): what it keeps would grow the source with no limit. A source that keeps every
//! byte has a limit of 0
final class SharedSource : ByteSource, PolledSource, RingSource
{
    override bool isStream() const pure nothrow @nogc => _core.source.isStream;

    //! What the holders have in common
    private static final class Core
    {
        ByteSource source;
        Mutex lock; // of `holders` and of what each of them let go and asked
        SharedSource[] holders; // those open
        bool releaseDue; // one closed: the head may go further, at the next poll (under the lock)
    }

    private Core _core;
    private bool _closed; // this holder let the source go
    private size_t _released; // the head this holder let go up to (under the lock)
    private bool _stopAsked; // this holder asked the source to take no more (under the lock)

    //! @param source - owned from now on by the holders
    this(ByteSource source)
    {
        _core = new Core;
        _core.source = source;
        _core.lock = new Mutex;
        _core.holders = [this];
        _released = source.state.head;
    }

    private this(Core core)
    {
        _core = core;
    }

    //! Another holder of the same source: it reads from the head the source has now
    SharedSource another()
    {
        assert(!_closed, "a holder that let go gives no other");
        auto holder = new SharedSource(_core);
        _core.lock.lock_nothrow();
        scope (exit)
            _core.lock.unlock_nothrow();
        holder._released = _core.source.state.head;
        _core.holders ~= holder;
        return holder;
    }

    override const(ubyte)[] data() const pure nothrow @nogc
    {
        return _closed ? null : _core.source.data;
    }

    override State state() const nothrow @nogc
    {
        if (_closed) // as data(): nothing of it for this holder
            return State(0, Flow.ended, Link.disconnected);
        return _core.source.state;
    }

    override void poll()
    {
        if (_closed) // as data(): this holder let it go
            return;
        {
            // What a holder that closed held back goes on this thread, the one that grows the source
            _core.lock.lock_nothrow();
            scope (exit)
                _core.lock.unlock_nothrow();
            if (_core.releaseDue)
            {
                _core.releaseDue = false;
                releaseShared();
            }
        }
        if (auto polled = cast(PolledSource) _core.source)
            polled.poll();
    }

    override bool truncated() const nothrow @nogc
    {
        auto polled = cast(const PolledSource) _core.source;
        return polled !is null && polled.truncated;
    }

    override size_t limit() const nothrow @nogc
    {
        auto ring = cast(const RingSource) _core.source;
        return ring is null ? 0 : ring.limit;
    }

    //! This holder reads nothing before `head` from now on: the head of the source goes as far as
    //! every holder open let it go (another one, a document read beside this one or the one before
    //! it whose lease or file being saved outlived it, may read below: the holds of one store are
    //! not known to the other)
    override void release(size_t head) nothrow @nogc
    {
        if (_closed)
            return;
        _core.lock.lock_nothrow();
        scope (exit)
            _core.lock.unlock_nothrow();
        if (head > _released)
            _released = head;
        releaseShared();
    }

    //! @brief Where a holder that asked to stop (stopTaking) may let its head go to, so as not to
    //! keep the source from giving its bytes back: it holds the head back as any other holder
    //! (release), and reads nothing below what it let go itself. It lets go on its own thread
    //! @returns the least head let go by the holders that didn't ask to stop; 0: this one didn't
    //! ask, or there is nobody to follow
    size_t followPoint() nothrow @nogc
    {
        if (_closed)
            return 0;
        _core.lock.lock_nothrow();
        scope (exit)
            _core.lock.unlock_nothrow();
        if (!_stopAsked)
            return 0;
        size_t point = size_t.max;
        foreach (holder; _core.holders)
            if (!holder._stopAsked && holder._released < point)
                point = holder._released;
        return point == size_t.max ? 0 : point;
    }

    //! This holder will follow the source no more: it takes no more bytes once every holder open
    //! asked the same
    override void stopTaking() nothrow
    {
        if (_closed)
            return;
        _core.lock.lock_nothrow();
        scope (exit)
            _core.lock.unlock_nothrow();
        _stopAsked = true;
        stopIfAllAsked();
    }

    override void close() nothrow
    {
        import std.algorithm.mutation : remove, SwapStrategy;
        import std.algorithm.searching : countUntil;

        if (_closed)
            return;
        _closed = true;
        bool last;
        {
            _core.lock.lock_nothrow();
            scope (exit)
                _core.lock.unlock_nothrow();
            const at = _core.holders.countUntil!(h => h is this);
            _core.holders = _core.holders.remove!(SwapStrategy.unstable)(at);
            last = _core.holders.length == 0;
            // What the others asked is done. What this one held back goes at the next poll or
            // release of one left: a holder closes on any thread (the store of a document, as its
            // last lease goes), the head is let go on the thread that grows the source
            if (!last)
            {
                _core.releaseDue = true;
                stopIfAllAsked();
            }
        }
        if (last)
            _core.source.close();
    }

    // The head of the source to where every holder open let it go; under the lock
    private void releaseShared() nothrow @nogc
    {
        auto ring = cast(RingSource) _core.source;
        if (ring is null)
            return;
        size_t head = size_t.max;
        foreach (holder; _core.holders)
            if (holder._released < head)
                head = holder._released;
        if (head != size_t.max)
            ring.release(head); // one before its last is ignored
    }

    // The source takes no more once every holder open asked; under the lock
    private void stopIfAllAsked() nothrow
    {
        auto ring = cast(RingSource) _core.source;
        if (ring is null)
            return;
        foreach (holder; _core.holders)
            if (!holder._stopAsked)
                return;
        ring.stopTaking();
    }
}

@("SharedSource: the ring of a source is its own, none for a source that keeps every byte")
unittest
{
    static final class Ring : ByteSource, PolledSource, RingSource
    {
        override bool isStream() const pure nothrow @nogc => true;

        size_t head;
        bool stopped;

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            return null;
        }

        override State state() const nothrow @nogc
        {
            auto state = State(10, Flow.expectsMore, Link.online);
            state.head = head;
            return state;
        }

        override void poll()
        {
        }

        override bool truncated() const nothrow @nogc
        {
            return false;
        }

        override void close() nothrow
        {
        }

        override size_t limit() const nothrow @nogc
        {
            return 100;
        }

        override void release(size_t head) nothrow @nogc
        {
            this.head = head;
        }

        override void stopTaking() nothrow
        {
            stopped = true;
        }
    }

    auto ring = new Ring;
    auto shared_ = new SharedSource(ring);
    assert(shared_.limit == 100);
    shared_.release(7);
    assert(ring.head == 7 && shared_.state.head == 7);
    shared_.stopTaking();
    assert(ring.stopped);

    // A holder that let go releases nothing and stops nothing: the other follows the source
    auto other = shared_.another();
    other.close(); // the one left asked to stop already: stopped again
    ring.stopped = false;
    other.release(9);
    other.stopTaking();
    assert(ring.head == 7 && !ring.stopped);

    auto second = shared_.another();
    second.release(9);
    shared_.release(9);
    assert(ring.head == 9, "released once both let it go");
    second.close();
    shared_.release(10);
    assert(ring.head == 10);

    static final class Plain : ByteSource
    {
        override bool isStream() const pure nothrow @nogc => false;

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            return null;
        }

        override State state() const nothrow @nogc
        {
            return State(0, Flow.idle, Link.online);
        }

        override void close() nothrow
        {
        }
    }

    auto plain = new SharedSource(new Plain);
    assert(plain.limit == 0, "it keeps every byte");
    plain.release(5); // nothing to give back
    plain.stopTaking();
    assert(plain.state.head == 0);
}

version (unittest)
{
    // A ring whose head is the last released, its taking stopped or not
    private final class TestRing : ByteSource, PolledSource, RingSource
    {
        override bool isStream() const pure nothrow @nogc => true;

        size_t head;
        bool stopped;
        int polls;

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            return null;
        }

        override State state() const nothrow @nogc
        {
            auto state = State(100, Flow.expectsMore, Link.online);
            state.head = head;
            return state;
        }

        override void poll()
        {
            ++polls;
        }

        override bool truncated() const nothrow @nogc
        {
            return false;
        }

        override void close() nothrow
        {
        }

        override size_t limit() const nothrow @nogc
        {
            return 50;
        }

        override void release(size_t head) nothrow @nogc
        {
            this.head = head;
        }

        override void stopTaking() nothrow
        {
            stopped = true;
        }
    }
}

@("SharedSource: the head goes as far as every holder let it go, a holder that closed holds nothing back")
unittest
{
    auto ring = new TestRing;
    auto first = new SharedSource(ring);
    auto second = first.another();

    first.release(9);
    assert(ring.head == 0, "the second reads from the start still");
    second.release(5);
    assert(ring.head == 5, "as far as both let it go");
    second.release(12);
    assert(ring.head == 9);
    first.release(4); // before its last: nothing
    assert(ring.head == 9);
    first.release(15);
    assert(ring.head == 12);
    second.close();
    assert(ring.head == 12, "a holder closes on any thread: the head goes on the thread of those left");
    first.poll();
    assert(ring.head == 15, "at the next poll of the one left, which may trim no more");

    // Another holder reads from the head as it is: it holds back what is after it only
    auto third = first.another();
    first.release(20);
    assert(ring.head == 15);
    third.release(18);
    assert(ring.head == 18);
    third.close();
    first.poll();
    assert(ring.head == 20);
}

@("SharedSource: each holder polls its source, the source stops taking once every holder asked")
unittest
{
    auto ring = new TestRing;
    auto first = new SharedSource(ring);
    auto second = first.another();
    first.poll();
    second.poll();
    assert(ring.polls == 2, "two documents follow it, each polls");

    first.stopTaking();
    assert(!ring.stopped, "the second follows it still");
    second.stopTaking();
    assert(ring.stopped);

    auto other = new TestRing;
    auto a = new SharedSource(other);
    auto b = a.another();
    a.stopTaking();
    b.close();
    assert(other.stopped, "the one left asked already");
}

@("SharedSource.followPoint: a holder that asked to stop follows the least released by those that didn't")
unittest
{
    auto ring = new TestRing;
    auto first = new SharedSource(ring);
    auto second = first.another();
    auto third = first.another();
    second.release(9);
    third.release(5);
    assert(first.followPoint == 0, "it didn't ask: it trims by its own policy");

    first.stopTaking();
    assert(first.followPoint == 5, "the least of those that follow the source still");
    assert(second.followPoint == 0, "it didn't ask");

    third.stopTaking();
    assert(first.followPoint == 9 && third.followPoint == 9, "one that asked is followed no more");

    second.stopTaking();
    assert(first.followPoint == 0, "nobody to follow: the source takes no more");
}

@("SharedSource.followPoint: a holder that closed is not followed, a closed one follows none")
unittest
{
    auto ring = new TestRing;
    auto first = new SharedSource(ring);
    auto second = first.another();
    second.release(9);
    first.stopTaking();
    assert(first.followPoint == 9);
    second.close();
    assert(first.followPoint == 0);
    first.close();
    assert(first.followPoint == 0);
}

@("SharedSource: the source is closed by the last holder, each closes once, all see its bytes")
unittest
{
    static final class Counting : ByteSource, PolledSource
    {
        override bool isStream() const pure nothrow @nogc => false;

        int closes, polls;

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            static immutable ubyte[] bytes = [1, 2, 3];
            return bytes;
        }

        override State state() const nothrow @nogc
        {
            return State(3, Flow.expectsMore, Link.online);
        }

        override void poll()
        {
            ++polls;
        }

        override bool truncated() const nothrow @nogc
        {
            return false;
        }

        override void close() nothrow
        {
            ++closes;
        }
    }

    auto counting = new Counting;
    auto first = new SharedSource(counting);
    auto second = first.another();
    assert(second !is null && second !is first);
    assert(first.data == [1, 2, 3] && second.state.tail == 3 && second.state.expectsMore);
    second.poll();
    assert(counting.polls == 1);

    first.close();
    first.close(); // a holder closes once
    first.poll();
    assert(counting.polls == 1, "a holder that let go polls nothing");
    assert(counting.closes == 0, "the other holds it");
    assert(second.data == [1, 2, 3]);
    assert(first.data.length == 0, "closed for this holder");
    assert(first.state.tail == 0 && first.state.ended, "and nothing of it to take");
    assert(second.state.expectsMore, "the other still follows it");
    second.close();
    assert(counting.closes == 1);
}
