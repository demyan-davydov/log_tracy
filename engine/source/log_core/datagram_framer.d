//! DatagramFramer: the datagrams of a UDP stream as bytes a StreamSource spools (text lines made whole).
module log_core.datagram_framer;

//! @brief Turns datagrams into the bytes of a stream, keeping what a byte stream loses of them.
//! An empty datagram is skipped: a transport's read of 0 would end the stream. Whether the
//! stream is text or binary is decided once, by its first datagram that has something in it
//! besides NULs (`looksLikeText` after its trailing NULs are cut). A text datagram loses its
//! trailing NULs and gets a "\n" if it has none, so that its last line is shown and the next
//! datagram doesn't glue to it; a binary one goes as it is. Of the thread that reads.
struct DatagramFramer
{
    //! The longest IPv4 datagram (65 507 bytes) and room for the "\n" added to it
    enum capacity = (64 << 10) + 1;

    private enum Mode
    {
        undecided,
        text,
        binary,
    }

    private ubyte[] _buffer;
    private size_t _from, _to; // what is still to be handed out: _buffer[_from .. _to]
    private Mode _mode;

    //! Where to receive the next datagram into: no shorter than a datagram can be. Nothing
    //! pending is overwritten: it is called only when `pending` is false
    ubyte[] receiveBuffer()
    {
        assert(!pending, "a datagram is received over one not handed out");
        if (_buffer is null)
            _buffer = new ubyte[capacity];
        return _buffer[0 .. $ - 1]; // the last byte is for the "\n"
    }

    //! The datagram of the first `length` bytes of `receiveBuffer` came
    void received(size_t length)
    {
        import log_core.text.text_format : looksLikeText;

        assert(length < _buffer.length, "longer than receiveBuffer");
        size_t end = length;
        if (_mode != Mode.binary)
            while (end > 0 && _buffer[end - 1] == 0)
                end--;
        if (_mode == Mode.undecided)
        {
            if (end == 0) // empty, or NULs only: nothing to decide by
                return;
            _mode = looksLikeText(_buffer[0 .. end]) ? Mode.text : Mode.binary;
            if (_mode == Mode.binary)
                end = length; // its zero bytes are its own
        }
        if (end == 0)
            return;
        if (_mode == Mode.text && _buffer[end - 1] != '\n')
            _buffer[end++] = '\n';
        _from = 0;
        _to = end;
    }

    //! Whether bytes of a datagram are still to be handed out
    bool pending() const nothrow @nogc
    {
        return _from < _to;
    }

    //! Hands out up to buffer.length of the pending bytes
    //! @return how many, 0 if none is pending
    size_t take(ubyte[] buffer) nothrow @nogc
    {
        const n = _to - _from < buffer.length ? _to - _from : buffer.length;
        buffer[0 .. n] = _buffer[_from .. _from + n];
        _from += n;
        return n;
    }
}

version (unittest)
{
    // Receives `datagram` into `framer`, as a transport does
    private void put(ref DatagramFramer framer, const(ubyte)[] datagram)
    {
        auto into = framer.receiveBuffer();
        into[0 .. datagram.length] = datagram;
        framer.received(datagram.length);
    }

    private void put(ref DatagramFramer framer, string datagram)
    {
        put(framer, cast(const(ubyte)[]) datagram);
    }

    // Everything pending, taken by pieces of `piece` bytes
    private ubyte[] takeAll(ref DatagramFramer framer, size_t piece = 64 << 10)
    {
        ubyte[] all;
        auto buffer = new ubyte[piece];
        while (framer.pending)
        {
            const n = framer.take(buffer);
            assert(n > 0 && n <= piece, "a pending framer hands out at least a byte, at most the buffer");
            all ~= buffer[0 .. n];
        }
        return all;
    }

    private string takeText(ref DatagramFramer framer, size_t piece = 64 << 10)
    {
        return cast(string) takeAll(framer, piece);
    }
}

@("DatagramFramer: a text datagram is a line, a \"\\n\" added only when it has none")
unittest
{
    DatagramFramer framer;
    put(framer, "one");
    assert(takeText(framer) == "one\n");
    put(framer, "two\n");
    assert(takeText(framer) == "two\n", "no second line break");
    put(framer, "three\nfour");
    assert(takeText(framer) == "three\nfour\n");
    assert(!framer.pending && framer.take(new ubyte[4]) == 0);
}

@("DatagramFramer: a datagram is handed out in pieces for any buffer")
unittest
{
    import std.conv : to;

    foreach (piece; [1, 3, 64 << 10])
    {
        DatagramFramer framer;
        put(framer, "hello world");
        assert(takeText(framer, piece) == "hello world\n", "pieces of " ~ piece.to!string);
    }
}

@("DatagramFramer: an empty datagram gives nothing")
unittest
{
    DatagramFramer framer;
    put(framer, "");
    assert(!framer.pending);
    put(framer, "a");
    assert(takeText(framer) == "a\n");
    put(framer, "");
    assert(!framer.pending, "nor after the mode is decided");
}

@("DatagramFramer: the trailing NULs of a text datagram are cut, the first one too decides text")
unittest
{
    DatagramFramer framer;
    put(framer, "a\0\0");
    assert(takeText(framer) == "a\n", "a C string sent with its NUL is text");
    put(framer, "b\n\0");
    assert(takeText(framer) == "b\n");
    put(framer, "\0\0");
    assert(!framer.pending, "a text datagram of NULs only is nothing");
}

@("DatagramFramer: datagrams of NULs only before the first meaningful one are dropped")
unittest
{
    DatagramFramer framer;
    put(framer, "\0\0\0");
    assert(!framer.pending);
    put(framer, "line");
    assert(takeText(framer) == "line\n", "the mode is decided by the datagram that has something");
}

@("DatagramFramer: a binary first datagram makes the stream binary for good, its bytes as they are")
unittest
{
    // A DLT storage header: "DLT\x01", seconds, microseconds (below a million: a zero byte at
    // the top), the ECU padded with NULs; then a record that ends in zero bytes
    const ubyte[] dlt = [0x44, 0x4C, 0x54, 0x01, 0x10, 0x20, 0x30, 0x6A, 0x40, 0x42, 0x0F, 0x00, 0x45, 0x43,
        0x55, 0x00, 0x35, 0x00, 0x00, 0x00];
    DatagramFramer framer;
    put(framer, dlt);
    assert(takeAll(framer) == dlt, "no NUL cut, no line break");
    put(framer, "looks like text");
    assert(takeText(framer) == "looks like text", "the mode is not decided again");
}

@("DatagramFramer: a text stream stays text, a later binary datagram gets no new mode")
unittest
{
    DatagramFramer framer;
    put(framer, "text");
    takeAll(framer);
    put(framer, cast(const(ubyte)[])[0x41, 0x00, 0x42]);
    assert(takeAll(framer) == cast(const(ubyte)[])[0x41, 0x00, 0x42, 0x0A], "inside NULs kept, a line break added");
}

@("DatagramFramer: the longest datagram fits with its line break")
unittest
{
    DatagramFramer framer;
    assert(framer.receiveBuffer().length >= 65_507);
    auto into = framer.receiveBuffer();
    into[] = 'x';
    framer.received(into.length);
    const all = takeAll(framer);
    assert(all.length == into.length + 1 && all[$ - 1] == '\n');
}
