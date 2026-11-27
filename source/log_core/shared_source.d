//! SharedSource: one source of bytes held by several, closed by the last of them. A stream
//! opened anew by another format keeps its capture so.
module log_core.shared_source;

import core.atomic : atomicOp;
import log_core.byte_source : ByteSource, PolledSource;

//! @brief A holder of a source others hold too: the source is closed when the last one is.
//! Each holder is an object of its own, closed once. Only one of them polls at a time (the
//! document that follows the source)
final class SharedSource : ByteSource, PolledSource
{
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

    override void close() nothrow
    {
        if (_closed)
            return;
        _closed = true;
        if (atomicOp!"-="(_core.holders, 1) == 0)
            _core.source.close();
    }
}

@("SharedSource: the source is closed by the last holder, each closes once, all see its bytes")
unittest
{
    static final class Counting : ByteSource, PolledSource
    {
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
