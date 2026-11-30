//! SharedSource: one source of bytes held by several, closed by the last of them. A stream
//! opened anew by another format keeps its capture so.
module log_core.shared_source;

import core.atomic : atomicLoad, atomicOp;
import log_core.byte_source : ByteSource, PolledSource, RingSource;

//! @brief A holder of a source others hold too: the source is closed when the last one is.
//! Each holder is an object of its own, closed once. Only one of them polls at a time (the
//! document that follows the source), and only that one releases its head (RingSource), only
//! while no other holds it: a source that keeps every byte has a limit of 0
final class SharedSource : ByteSource, PolledSource, RingSource
{
    override bool isStream() const pure nothrow @nogc => _core.source.isStream;

    //! What the holders have in common
    private static final class Core
    {
        ByteSource source;
        shared size_t holders;
    }

    private Core _core;
    private bool _closed; // this holder let the source go

    //! @param source - owned from now on by the holders
    this(ByteSource source)
    {
        _core = new Core;
        _core.source = source;
        _core.holders = 1;
    }

    private this(Core core)
    {
        _core = core;
    }

    //! Another holder of the same source
    SharedSource another()
    {
        assert(!_closed, "a holder that let go gives no other");
        atomicOp!"+="(_core.holders, 1);
        return new SharedSource(_core);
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

    //! Released by the one holder only: while another holds it too (a document opened anew over the
    //! capture, a lease or a file being saved of the one before that outlived it), it may read
    //! below the new head: the holds of one store are not known to the other
    override void release(size_t head) nothrow @nogc
    {
        if (_closed || atomicLoad(_core.holders) > 1)
            return;
        if (auto ring = cast(RingSource) _core.source)
            ring.release(head);
    }

    override void stopTaking() nothrow
    {
        if (_closed)
            return;
        if (auto ring = cast(RingSource) _core.source)
            ring.stopTaking();
    }

    override void close() nothrow
    {
        if (_closed)
            return;
        _closed = true;
        if (atomicOp!"-="(_core.holders, 1) == 0)
            _core.source.close();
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
    other.close();
    ring.stopped = false;
    other.release(9);
    other.stopTaking();
    assert(ring.head == 7 && !ring.stopped);

    // While two hold it, neither releases: the other may read below the new head
    auto second = shared_.another();
    shared_.release(9);
    second.release(9);
    assert(ring.head == 7, "released by the one holder only");
    second.close();
    shared_.release(9);
    assert(ring.head == 9);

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
