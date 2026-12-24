//! Transfers: the catalog of the files sent in a log (TransferringFormat), kept as the
//! offset index grows (RecordStore). It keeps numbers only: of each transfer, the record
//! that opened it and what it told; of each packet that came in turn, where its record
//! is and the transfer it is of (the count of packets a row of it shows: packetsOfTransferAt).
//! The name and the date are read from the record when asked for, the bytes of the file from
//! the packets when it is saved. Not thread-safe: its holder synchronizes.
module domain.index.transfers;

import log_core.log_format : TransferKind, TransferMessage;
import utils.chunked_array : ChunkedArray, lowerBoundBy;

//! What the catalog knows of a transfer
struct Transfer
{
    size_t record; // the record that opened it: FLST, else the first packet or the error
    size_t offset; // of that record in the data: its name and date are read there
    bool hasSerial; // all but an error of a file that could not be read
    uint serial;
    bool started; // opened by its start: the size and the packets are known
    ulong size;
    uint packets;
    bool ended; // the writer said the last packet was sent
    bool failed; // the writer said it can't send the file
    size_t received; // packets, in turn or not; not one that came again after its turn, nor past a complete file
    size_t inTurn; // packets 1 .. inTurn came in turn: the file up to there can be read
    size_t lastRecord; // the last message it took: its start, a packet (in turn or not), its end or its error
    int error, osError; // failed by an error while it was open: the codes it told
    private size_t firstPacket = Transfers.none, lastPacket = Transfers.none; // in turn
    private bool outOfTurn; // a packet came out of turn: no more are in turn

    //! Every packet its start told came in turn, and its writer told no error: no packet to come changes its bytes, its
    //! end neither. Of a start that told no packets, only a file of no bytes is complete. Its bytes may still be fewer
    //! than `size` (domain/attachments.missingBytesOf)
    bool complete() const pure nothrow @nogc @safe
    {
        return started && !failed && inTurn == packets && (packets != 0 || size == 0);
    }
}

//! A packet in turn of a transfer: where its record is, the next one of the transfer, the transfer it is of
private struct Packet
{
    size_t offset;
    uint next = Transfers.nonePacket; // an index of `_packets` in 32 bits, so its own none; the walk goes by `inTurn`, never to it
    uint transfer;
}

//! The packets in turn of a transfer at a time (Transfers.inTurnOf)
private struct InTurn
{
    private size_t first = Transfers.none;
    size_t count;
}

//! The transfers of a log, in the order of their first records, and their packets
struct Transfers
{
    //! No such index
    enum size_t none = size_t.max;
    //! No such packet: what a packet keeps of the next one (`Packet.next`, 32 bits: a packet is 16 bytes)
    enum uint nonePacket = uint.max;

    //! The most transfers open at once: past them the oldest one leaves the open ones
    enum size_t maxOpen = 64;

    private ChunkedArray!(Transfer, 10) _transfers;
    //! The transfers it numbers in a log's life
    enum size_t maxTransfers = typeof(_transfers).maxLength;
    // A chunk fewer than it could have: the index of any packet stays below nonePacket
    private ChunkedArray!(Packet, 16, (1 << 16) - 1) _packets;
    private size_t[maxOpen] _open; // the transfers whose next messages may come, oldest first
    private size_t _openCount;
    private bool _full; // the memory ran out: no more transfers or packets are kept
    private size_t _messages; // taken: see messages()

    //! @brief Takes the message of a transfer of a record, in the order of the file
    //! @param record - the number of the record in the offset index
    //! @param offset - of the record in the data
    void add(ref const TransferMessage message, size_t record, size_t offset) nothrow @nogc
    {
        if (_full)
            return;
        final switch (message.kind)
        {
        case TransferKind.none:
            return;
        case TransferKind.start:
            ++_messages;
            const open = openOf(message.serial);
            if (open != none)
                leave(open); // sent again before its end: that one stays as it is
            Transfer t = opened(message, record, offset);
            t.started = true;
            t.size = message.size;
            t.packets = message.packets;
            begin(t);
            return;
        case TransferKind.data:
            size_t open = openOf(message.serial);
            if (open == none)
            {
                // The log began during the transfer, or its transfer was pushed out of the open
                // ones. While all are taken it opens none: a transfer without its start would push
                // out the next oldest, whose next packet would push out the next, all of them in turn
                if (_openCount == maxOpen)
                    return;
                if (!begin(opened(message, record, offset)))
                    return;
                open = _openCount - 1;
            }
            ++_messages;
            addPacket(_open[open], message.packet, record, offset);
            return;
        case TransferKind.end:
            const open = openOf(message.serial);
            if (open == none)
                return;
            ++_messages;
            Transfer t = _transfers[_open[open]];
            t.ended = true;
            t.lastRecord = record;
            _transfers[_open[open]] = t;
            leave(open);
            return;
        case TransferKind.error:
            ++_messages;
            const open = message.hasSerial ? openOf(message.serial) : none;
            if (open == none)
            {
                // Never open: it pushes none out
                Transfer t = opened(message, record, offset);
                t.failed = true;
                append(t);
                return;
            }
            Transfer t = _transfers[_open[open]];
            t.failed = true;
            t.lastRecord = record;
            t.error = clampToInt(message.error);
            t.osError = clampToInt(message.osError);
            _transfers[_open[open]] = t;
            leave(open);
            return;
        }
    }

    //! A transfer opened by the message of `record`
    private static Transfer opened(ref const TransferMessage message, size_t record, size_t offset) pure nothrow @nogc
    {
        Transfer t;
        t.record = record;
        t.lastRecord = record;
        t.offset = offset;
        t.hasSerial = message.hasSerial;
        t.serial = message.serial;
        return t;
    }

    //! @returns the index in _open of the open transfer of `serial`, the newest one; none
    private size_t openOf(uint serial) const pure nothrow @nogc
    {
        foreach_reverse (i; 0 .. _openCount)
            if (_transfers[_open[i]].serial == serial)
                return i;
        return none;
    }

    //! Appends the transfer `t`, not open
    //! @returns false if there is no memory for it: no more transfers are kept
    private bool append(Transfer t) nothrow @nogc
    {
        if (_transfers.append(t))
            return true;
        _full = true;
        return false;
    }

    //! The codes of an error as the catalog keeps them: they come as 16 or 32 bits
    private static int clampToInt(long code) pure nothrow @nogc
    {
        return code < int.min ? int.min : code > int.max ? int.max : cast(int) code;
    }

    //! Appends the transfer `t` and opens it, the newest one: past maxOpen the oldest open one
    //! is no longer open
    //! @returns false if there is no memory for it: no more transfers are kept
    private bool begin(Transfer t) nothrow @nogc
    {
        if (!append(t))
            return false;
        if (_openCount == maxOpen)
            leave(0);
        _open[_openCount++] = _transfers.length - 1;
        return true;
    }

    //! The transfer _open[i] is not open any more: no message goes to it from now on
    private void leave(size_t i) pure nothrow @nogc
    {
        foreach (j; i + 1 .. _openCount)
            _open[j - 1] = _open[j];
        --_openCount;
    }

    //! Adds the packet `number` (from 1) of the record `record` at `offset` to the transfer `i`. One whose bytes are
    //! here (it came again), or past those its start told, moves only the last record of the transfer
    private void addPacket(size_t i, uint number, size_t record, size_t offset) nothrow @nogc
    {
        Transfer t = _transfers[i];
        t.lastRecord = record;
        if (t.complete || (number != 0 && number <= t.inTurn))
        {
            // Past the packets told: an empty one read at the end of the file, or a damaged one
            _transfers[i] = t;
            return;
        }
        ++t.received;
        if (!t.outOfTurn && number == t.inTurn + 1)
        {
            if (!_packets.append(Packet(offset, nonePacket, cast(uint) i)))
            {
                _full = true;
                return;
            }
            const packet = _packets.length - 1;
            if (t.lastPacket == none)
                t.firstPacket = packet;
            else
            {
                Packet last = _packets[t.lastPacket];
                last.next = cast(uint) packet;
                _packets[t.lastPacket] = last;
            }
            t.lastPacket = packet;
            ++t.inTurn;
        }
        else
            t.outOfTurn = true;
        _transfers[i] = t;
    }

    //! The messages of transfers taken so far: it changes whenever the catalog does
    size_t messages() const pure nothrow @nogc
    {
        return _messages;
    }

    //! The transfers found so far
    size_t length() const pure nothrow @nogc
    {
        return _transfers.length;
    }

    //! The transfer `i` < length
    Transfer opIndex(size_t i) const pure nothrow @nogc
    {
        return _transfers[i];
    }

    //! The packets 1 .. inTurn of the transfer `i` as they are now
    private InTurn inTurnOf(size_t i) const pure nothrow @nogc
    {
        const t = _transfers[i];
        return InTurn(t.firstPacket, t.inTurn);
    }

    //! The offsets of the records of the packets `packets`, in order. Those packets and their
    //! links don't change any more (the writer only appends after them), but a trim lets the head
    //! of the packets go: read under the holder's lock, as inTurnOffsets is
    private size_t[] offsetsOf(InTurn packets) const pure nothrow
    {
        auto offsets = new size_t[packets.count];
        size_t packet = packets.first;
        foreach (ref offset; offsets)
        {
            const p = _packets[packet];
            offset = p.offset;
            packet = p.next;
        }
        return offsets;
    }

    //! The offsets of the records of the packets 1 .. inTurn of the transfer `i`, in order. By the
    //! holder, under its lock: a trim lets the head of the packets go
    size_t[] inTurnOffsets(size_t i) const pure nothrow
    {
        return offsetsOf(inTurnOf(i));
    }

    //! The offset of the record of the first packet in turn of the transfer `i` (its type is told
    //! by its bytes), none if it didn't come. By the holder, under its lock
    size_t firstPacketOffset(size_t i) const pure nothrow @nogc
    {
        const t = _transfers[i];
        return t.firstPacket == none ? none : _packets[t.firstPacket].offset;
    }

    //! @brief The packets the start of the transfer of the packet in turn whose record is at `offset` told, by a binary search
    //!   of the packets in turn: one at that offset only. By the holder, under its lock
    //! @returns 0 if not known: no packet in turn is there, its transfer has no start, or it went with the head of the log
    uint packetsOfTransferAt(size_t offset) const pure nothrow @nogc
    {
        const at = lowerBoundBy!((const Packet p) => p.offset)(_packets, _packets.first, _packets.length, offset);
        if (at == _packets.length)
            return 0;
        const p = _packets[at];
        if (p.offset != offset || p.transfer < _transfers.first)
            return 0;
        const t = _transfers[p.transfer];
        return t.started ? t.packets : 0;
    }

    //! The first transfer left (trim): those before it are gone, the numbers of the others stay
    size_t first() const pure nothrow @nogc
    {
        return _transfers.first;
    }

    //! @brief The head of the log before the record `record` (at `offset`) goes: the transfers it
    //! opened go, open ones too (their next packets open a transfer of their own, as for a log
    //! begun during the transfer), and the packets before `offset`. Nobody reads what went
    //! from now on. By the holder, under its lock: the catalog is read under it (a file opened to
    //! be read takes its packets there)
    //! @return true if a transfer went
    bool trim(size_t record, size_t offset) nothrow @nogc
    {
        // Both in the order of the file: the transfers by the records that opened them, the
        // packets by their offsets. A transfer left opened at `record` or after, so its packets
        // are at `offset` or after
        const bound = lowerBoundBy!((const Transfer t) => t.record)(_transfers, _transfers.first,
            _transfers.length, record);
        size_t open = 0;
        foreach (i; 0 .. _openCount)
            if (_open[i] >= bound)
                _open[open++] = _open[i];
        _openCount = open;
        _packets.releaseBefore(lowerBoundBy!((const Packet p) => p.offset)(_packets, _packets.first,
            _packets.length, offset));
        const gone = bound != _transfers.first;
        _transfers.releaseBefore(bound);
        return gone;
    }

    //! The catalog has room for the transfers and the packets of `messages` messages more:
    //! past its room it keeps none (a limit of a log's life, the numbers are never reused)
    bool fits(size_t messages) const pure nothrow @nogc
    {
        return messages <= maxTransfers - _transfers.length && messages <= typeof(_packets).maxLength - _packets.length;
    }

    //! Forgets every transfer
    void clear() nothrow @nogc
    {
        _transfers.clear();
        _packets.clear();
        _openCount = 0;
        _full = false;
        _messages = 0;
    }
}

version (unittest)
{
    private TransferMessage start(uint serial, uint packets = 3)
    {
        TransferMessage m;
        m.kind = TransferKind.start;
        m.hasSerial = true;
        m.serial = serial;
        m.size = packets * 10;
        m.packets = packets;
        return m;
    }

    private TransferMessage data(uint serial, uint packet)
    {
        TransferMessage m;
        m.kind = TransferKind.data;
        m.hasSerial = true;
        m.serial = serial;
        m.packet = packet;
        return m;
    }

    private TransferMessage end(uint serial)
    {
        TransferMessage m;
        m.kind = TransferKind.end;
        m.hasSerial = true;
        m.serial = serial;
        return m;
    }

    private TransferMessage error(uint serial)
    {
        TransferMessage m;
        m.kind = TransferKind.error;
        m.hasSerial = true;
        m.serial = serial;
        return m;
    }

    //! The records of a log, numbered from 0, at the offsets 100, 200, ...
    private struct Log
    {
        Transfers t;
        size_t records;

        void add(TransferMessage[] messages...)
        {
            foreach (m; messages)
            {
                t.add(m, records, (records + 1) * 100);
                ++records;
            }
        }

        void skip(size_t count) // records of no transfer
        {
            records += count;
        }
    }
}

@("Transfers: a start, its packets in turn and its end make one transfer that can be read whole")
unittest
{
    Log log;
    log.add(start(7), data(7, 1), data(7, 2), data(7, 3), end(7));
    auto t = &log.t;
    assert(t.length == 1);
    const x = (*t)[0];
    assert(x.record == 0 && x.offset == 100 && x.hasSerial && x.serial == 7);
    assert(x.started && x.size == 30 && x.packets == 3);
    assert(x.ended && !x.failed && x.received == 3 && x.inTurn == 3);
    assert(t.inTurnOffsets(0) == [200, 300, 400]);
}

@("Transfers: lastRecord is the last message the transfer took: a packet in turn or not, its end, its error")
unittest
{
    Log log;
    log.add(start(1, 5), start(2));
    auto t = &log.t;
    assert((*t)[0].lastRecord == 0 && (*t)[1].lastRecord == 1, "its start");
    log.add(data(1, 1), data(2, 1));
    log.skip(3);
    log.add(data(1, 3)); // out of turn
    assert((*t)[0].lastRecord == 7 && (*t)[1].lastRecord == 3);
    log.add(end(1), error(2));
    assert((*t)[0].lastRecord == 8 && (*t)[1].lastRecord == 9);
    log.add(data(1, 4), end(2));
    assert((*t)[0].lastRecord == 8 && (*t)[1].lastRecord == 9, "a closed transfer takes nothing more");
}

@("Transfers: the packets of transfers sent at once go each to its own, by serial")
unittest
{
    Log log;
    log.add(start(1), start(2), data(2, 1), data(1, 1));
    log.skip(5);
    log.add(data(1, 2), data(2, 2), end(2));
    auto t = &log.t;
    assert(t.length == 2 && (*t)[0].serial == 1 && (*t)[1].serial == 2);
    assert(t.inTurnOffsets(0) == [400, 1000] && t.inTurnOffsets(1) == [300, 1100]);
    assert(!(*t)[0].ended && (*t)[1].ended);
}

@("Transfers: a file sent again with the same serial is another transfer")
unittest
{
    Log log;
    log.add(start(7, 1), data(7, 1), end(7), start(7, 1), data(7, 1));
    auto t = &log.t;
    assert(t.length == 2 && (*t)[1].record == 3);
    assert(t.inTurnOffsets(0) == [200] && t.inTurnOffsets(1) == [500]);
    assert((*t)[0].ended && !(*t)[1].ended);
}

@("Transfers: a new start of an open serial leaves the transfer before as it is")
unittest
{
    Log log;
    log.add(start(7), data(7, 1), start(7), data(7, 1));
    auto t = &log.t;
    assert(t.length == 2 && (*t)[0].received == 1 && (*t)[1].received == 1);
}

@("Transfers: packets without a start (the log began during the transfer) open one")
unittest
{
    Log log;
    log.skip(2);
    log.add(data(7, 41), data(7, 42), end(7));
    auto t = &log.t;
    assert(t.length == 1);
    const x = (*t)[0];
    assert(x.record == 2 && x.offset == 300 && x.hasSerial && x.serial == 7 && !x.started);
    assert(x.ended && x.received == 2 && x.inTurn == 0, "its first packets are missing");
    assert(t.inTurnOffsets(0).length == 0);
}

@("Transfers: a packet missing or out of turn ends the packets in turn; all are counted")
unittest
{
    Log log;
    log.add(start(7, 5), data(7, 1), data(7, 2), data(7, 4), data(7, 3), data(7, 5));
    auto t = &log.t;
    assert((*t)[0].received == 5 && (*t)[0].inTurn == 2);
    assert(t.inTurnOffsets(0) == [200, 300]);
}

@("Transfers: a packet that came again changes nothing of its file, which goes on in turn")
unittest
{
    Log log;
    log.add(start(7, 3), data(7, 1), data(7, 2), data(7, 2), data(7, 1));
    auto t = &log.t;
    assert((*t)[0].received == 2 && (*t)[0].inTurn == 2 && !(*t)[0].complete);
    assert((*t)[0].lastRecord == 4, "a message of it all the same");
    log.add(data(7, 3));
    assert((*t)[0].complete && (*t)[0].received == 3 && t.inTurnOffsets(0) == [200, 300, 600]);

    Log none;
    none.add(start(7, 3), data(7, 0), data(7, 1)); // packets are numbered from 1: a damaged one
    assert(none.t[0].inTurn == 0);
}

@("Transfers: a packet past those its start told changes nothing of a complete file")
unittest
{
    Log log;
    log.add(start(7, 2), data(7, 1), data(7, 2), data(7, 3)); // one more than told: empty, or damaged
    auto t = &log.t;
    assert((*t)[0].complete && (*t)[0].inTurn == 2 && (*t)[0].received == 2 && t.inTurnOffsets(0) == [200, 300]);
    assert((*t)[0].lastRecord == 3, "a message of it all the same");

    Log empty;
    empty.add(start(7, 0), data(7, 1)); // a file of no bytes, sent with an empty packet
    assert(empty.t[0].complete && empty.t[0].inTurn == 0);

    Log headless; // its start is not in the log: how many come is not known
    headless.add(data(7, 1), data(7, 2));
    assert(!headless.t[0].complete && headless.t[0].inTurn == 2);
}

@("Transfer.complete: every packet told came in turn and no error; of none told, only a file of no bytes")
unittest
{
    Log log;
    log.add(start(7, 2), data(7, 1));
    assert(!log.t[0].complete);
    log.add(data(7, 2));
    assert(log.t[0].complete, "without its end too");

    Log empty;
    empty.add(start(7, 0));
    assert(empty.t[0].complete);

    Log refused;
    refused.add(start(7, 0), error(7));
    assert(refused.t[0].failed && !refused.t[0].complete, "nothing came of it, not a file of no bytes");

    TransferMessage damaged = start(7, 0);
    damaged.size = 1000; // bytes, and no packet to bring them
    Log none;
    none.add(damaged);
    assert(!none.t[0].complete);
}

@("Transfers: an error fails the open transfer of its serial and closes it")
unittest
{
    Log log;
    log.add(start(7), data(7, 1), error(7), data(7, 2));
    auto t = &log.t;
    assert(t.length == 2, "a packet after the error opens a transfer");
    assert((*t)[0].failed && (*t)[0].received == 1 && !(*t)[1].started);
}

@("Transfers: an error of a file that could not be read, or of no open transfer, is a failed transfer of its own")
unittest
{
    TransferMessage unread;
    unread.kind = TransferKind.error;
    Log log;
    log.skip(1);
    log.add(unread, error(9));
    auto t = &log.t;
    assert(t.length == 2);
    assert((*t)[0].failed && (*t)[0].record == 1 && !(*t)[0].hasSerial && (*t)[0].received == 0);
    assert((*t)[1].failed && (*t)[1].record == 2 && (*t)[1].serial == 9);
}

@("Transfers: an end of no open transfer is not one; a record of no transfer neither")
unittest
{
    Log log;
    log.add(end(7), TransferMessage.init);
    assert(log.t.length == 0);
}

@("Transfers: past maxOpen open transfers the oldest one is no longer open; while all are taken its packets open none")
unittest
{
    Log log;
    foreach (uint serial; 0 .. Transfers.maxOpen + 1)
        log.add(start(serial));
    log.add(data(1, 1), data(0, 1));
    auto t = &log.t;
    assert(t.length == Transfers.maxOpen + 1, "a transfer without its start pushes none out");
    assert((*t)[0].received == 0 && (*t)[1].received == 1);
}

@("Transfers: more transfers at once than maxOpen spoil only the ones pushed out, not all of them in turn")
unittest
{
    Log log;
    enum count = Transfers.maxOpen + 1;
    foreach (uint serial; 0 .. count)
        log.add(start(serial, 2));
    foreach (uint packet; 1 .. 3)
        foreach (uint serial; 0 .. count)
            log.add(data(serial, packet));
    foreach (uint serial; 0 .. count)
        log.add(end(serial));
    auto t = &log.t;
    assert(t.length == count);
    assert((*t)[0].received == 0 && !(*t)[0].ended, "pushed out by the last start");
    foreach (i; 1 .. count)
        assert((*t)[i].inTurn == 2 && (*t)[i].ended, "the others whole");
}

@("Transfers: an error of no open transfer pushes none out")
unittest
{
    TransferMessage unread;
    unread.kind = TransferKind.error;
    Log log;
    foreach (uint serial; 0 .. Transfers.maxOpen)
        log.add(start(serial));
    log.add(unread, data(0, 1));
    auto t = &log.t;
    assert(t.length == Transfers.maxOpen + 1 && (*t)[Transfers.maxOpen].failed);
    assert((*t)[0].received == 1, "the oldest is still open");
}

@("Transfers: the codes of the error that failed an open transfer")
unittest
{
    Log log;
    auto e = error(7);
    e.error = -400;
    e.osError = 5;
    log.add(start(7), data(7, 1), e);
    auto t = &log.t;
    assert((*t)[0].failed && (*t)[0].error == -400 && (*t)[0].osError == 5);
}

@("Transfers: messages counts the messages taken: it changes whenever the catalog does")
unittest
{
    Log log;
    log.add(TransferMessage.init);
    assert(log.t.messages == 0);
    log.add(start(7), data(7, 1), data(7, 3), end(7));
    assert(log.t.messages == 4, "a packet out of turn changes what is received");
    log.add(end(7));
    assert(log.t.messages == 4, "an end of no open transfer changes nothing");
}

@("Transfers.firstPacketOffset: the offset of the first packet in turn of a transfer; none without one")
unittest
{
    Log log;
    log.add(start(7), data(7, 1), data(7, 2));
    log.skip(1);
    log.add(start(8));
    log.add(data(9, 3)); // no start, packet 3
    auto t = &log.t;
    assert(t.firstPacketOffset(0) == 200);
    assert(t.firstPacketOffset(1) == Transfers.none, "no packet came yet");
    assert(t.firstPacketOffset(2) == Transfers.none, "its first packet is not in the log");
}

@("Transfers: clear forgets every transfer")
unittest
{
    Log log;
    log.add(start(7), data(7, 1));
    log.t.clear();
    assert(log.t.length == 0);
    log.add(data(7, 1));
    assert(log.t.length == 1 && !log.t[0].started, "nothing open is left");
}

@("Transfers.trim: the transfers opened before the cut go, open ones too; their next packets open one of their own")
unittest
{
    Log log;
    log.add(start(1, 1), data(1, 1), end(1)); // records 0 .. 2: closed
    log.add(start(2, 3), data(2, 1)); // 3, 4: open
    log.add(start(3, 1)); // 5, at 600
    auto t = &log.t;
    assert(t.trim(5, 600));
    assert(t.first == 2 && t.length == 3, "the numbers stay");
    assert(t._packets.first == 2, "the packets before the cut go");

    log.add(data(3, 1), data(2, 2), end(2)); // 6 .. 8
    assert(t.length == 4, "a packet of a transfer gone opens one");
    const x = (*t)[3];
    assert(x.serial == 2 && !x.started && x.record == 7 && x.received == 1 && x.inTurn == 0 && x.ended,
        "incomplete: its start is not in the log");
    assert(t.inTurnOffsets(2) == [700], "a transfer after the cut is whole");
    assert(!t.trim(5, 600), "nothing more goes");
}

@("Transfers.trim: a transfer the cut doesn't reach stays as it was, open and taking its packets")
unittest
{
    Log log;
    log.add(start(1, 1), data(1, 1)); // 0, 1
    log.add(start(2, 2), data(2, 1)); // 2, 3: from 300
    auto t = &log.t;
    assert(t.trim(2, 300));
    log.add(data(2, 2), end(2));
    assert(t.length == 2 && (*t)[1].ended && t.inTurnOffsets(1) == [400, 500]);
}

@("Transfers.trim: a cut past every record lets every transfer and packet go, again with none left")
unittest
{
    Log log;
    log.add(start(1, 1), data(1, 1), end(1), start(2, 3), data(2, 1)); // records 0 .. 4, the last open
    auto t = &log.t;
    assert(t.trim(9, 5000));
    assert(t.first == 2 && t.length == 2 && t._packets.first == t._packets.length);
    assert(!t.trim(9, 6000));
    log.add(data(2, 2));
    assert(t.length == 3 && !(*t)[2].started, "nothing open is left");
}

@("Transfers.fits: room for the transfers of the messages asked for")
unittest
{
    Transfers t;
    assert(t.fits(32));
    assert(!t.fits(Transfers.maxTransfers + 1), "past the transfers it can number");
}

@("Transfers.packetsOfTransferAt: the packets the start of the transfer of a packet in turn told, by the offset of its record")
unittest
{
    Log log;
    log.add(start(1, 5), start(2, 4), data(2, 1), data(1, 1)); // at 100 .. 400
    log.skip(2);
    log.add(data(1, 2), data(1, 4)); // 700 in turn, 800 out of turn
    auto t = &log.t;
    assert(t.packetsOfTransferAt(300) == 4 && t.packetsOfTransferAt(400) == 5 && t.packetsOfTransferAt(700) == 5);
    assert(t.packetsOfTransferAt(100) == 0, "a start is no packet");
    assert(t.packetsOfTransferAt(800) == 0, "out of turn: not in the catalog");
    assert(t.packetsOfTransferAt(350) == 0 && t.packetsOfTransferAt(5000) == 0, "no record of a packet there");
    assert(Transfers.init.packetsOfTransferAt(100) == 0, "an empty catalog");
}

@("Transfers.packetsOfTransferAt: none told for a transfer without its start, or whose start went with the head of the log")
unittest
{
    Log log;
    log.add(data(3, 1), data(3, 2)); // the log began during the transfer: no packet is in turn
    log.add(start(4, 9), data(4, 1)); // 300, 400
    log.add(start(5, 2), data(4, 2)); // 500, 600
    auto t = &log.t;
    assert(t.packetsOfTransferAt(100) == 0 && t.packetsOfTransferAt(200) == 0);
    assert(t.packetsOfTransferAt(600) == 9);
    t.trim(4, 500); // the transfer of serial 4 goes, its second packet stays
    assert(t.packetsOfTransferAt(600) == 0, "its start went");
}

@("Transfers: a packet in turn keeps the index of its transfer in as few bytes as its offset and link took")
unittest
{
    static assert(Packet.sizeof == 16);
    static assert(typeof(Transfers._packets).maxLength <= Transfers.nonePacket && Transfers.maxTransfers <= uint.max);
}
