//! RangeJoiner: follows the messages cut into byte ranges (RecordPart.isRange), many open at
//! once: the ranges of one may come far apart, those of many others between them. PartJoiner
//! hands it the ranges. It keeps the open messages only, in a block made at the first range.
module domain.index.range_joiner;

import core.memory : pureFree, pureMalloc;

import domain.index.join_step : noIndex, Step, StepKind;
import log_core.log_format : maxJoinedParts, RecordPart;

//! A message takes the ranges of its key in any order, its head the first to come. It closes
//! when as many bytes came as its last range says it has (repeated bytes counted: the format
//! checks what is whole), or at maxJoinedParts ranges, maxWait records after its head, maxGap
//! of the captures' time after it, more than maxOpen messages open, the end of the data, and,
//! for a key that repeats (RecordPart.rangeKeyRepeats), a second range at the start.
struct RangeJoiner
{
    //! The most messages open at once: past them the oldest one closes
    enum size_t maxOpen = 1024;

    //! The records after its head a message waits for the rest at most
    enum size_t maxWait = 4096;

    //! The time of the captures a message waits for the rest at most, in ns
    enum long maxGap = 100_000_000;

    @disable this(this);

    ~this() pure nothrow @nogc
    {
        pureFree(_store);
    }

    //! @brief Closes the messages that waited long enough, as of the record `record`,
    //! captured at `time` (RecordPart.noTime: not told)
    void expire(long time, size_t record) pure nothrow @nogc
    {
        // The oldest first: heads come in the order of the file
        while (_open != 0)
        {
            const node = &_store.nodes[_store.oldest];
            const late = time != RecordPart.noTime && node.time != RecordPart.noTime && time - node.time > maxGap;
            if (!late && record - node.record < maxWait)
                return;
            close(_store.oldest);
        }
    }

    //! @brief Takes a range, the parameters those of PartJoiner.add
    Step add(in RecordPart part, size_t record, size_t join, size_t fragment) pure nothrow @nogc
    {
        if (_store is null && !make())
            return Step(StepKind.record); // no memory: not joined
        const end = cast(ulong) part.rangeAt + part.rangeLength;
        ushort open = slotOf(part.sender);
        const atStart = part.rangeAt == 0;
        if (open != nowhere && atStart && part.rangeKeyRepeats && _store.nodes[open].started)
        {
            close(open); // the sender's next message
            open = nowhere;
        }
        if (open == nowhere)
        {
            if (_open == maxOpen)
                close(_store.oldest);
            const slot = take(Node(part.sender, record, join, noIndex, part.time, part.rangeLength,
                    part.rangeLast ? end : 0, 1, atStart));
            if (complete(_store.nodes[slot]))
                close(slot); // a message of one range: nothing to wait for
            return Step(StepKind.head);
        }
        auto node = &_store.nodes[open];
        const step = Step(StepKind.fragment, node.join, node.last);
        node.last = fragment;
        node.started |= atStart;
        ++node.ranges;
        node.received += part.rangeLength;
        if (part.rangeLast)
            node.total = end;
        if (complete(*node) || node.ranges >= maxJoinedParts)
            close(open);
        return step;
    }

    //! The data is over: every open message closes
    void flush() pure nothrow @nogc
    {
        pureFree(_store);
        _store = null;
        _open = 0;
    }

    //! @returns true if a message is open
    pragma(inline, true) bool holding() const pure nothrow @nogc
    {
        return _open != 0;
    }

    //! The record of the oldest open message's head, noIndex if no message is open
    size_t firstOpenRecord() const pure nothrow @nogc
    {
        return _open != 0 ? _store.nodes[_store.oldest].record : noIndex;
    }

    //! The join of the oldest open message, noIndex if no message is open
    size_t firstOpenJoin() const pure nothrow @nogc
    {
        return _open != 0 ? _store.nodes[_store.oldest].join : noIndex;
    }

private:
    enum ushort nowhere = ushort.max; // no slot
    enum uint bucketBits = 11; // twice as many buckets as messages

    //! An open message, or a free slot
    static struct Node
    {
        ubyte[16] sender;
        size_t record; // of its head
        size_t join; // of its head
        size_t last; // its last fragment, noIndex: none yet
        long time; // of its head
        ulong received; // the bytes that came
        ulong total; // the bytes of the message, 0 until its last range came
        uint ranges; // that came
        bool started; // the range at the start of the message came
        ushort older, newer; // by their heads; a free slot: `newer` is the next free one
        ushort sameBucket; // the next one of its bucket
    }

    static struct Store
    {
        Node[maxOpen] nodes;
        ushort[1 << bucketBits] buckets; // the first slot of each
        ushort oldest, newest, free;
    }

    Store* _store;
    size_t _open;

    //! Makes the block, every slot free
    bool make() pure nothrow @nogc
    {
        _store = cast(Store*) pureMalloc(Store.sizeof);
        if (_store is null)
            return false;
        _store.buckets[] = nowhere;
        _store.oldest = _store.newest = nowhere;
        _store.free = 0;
        foreach (i, ref node; _store.nodes)
            node.newer = i + 1 < maxOpen ? cast(ushort)(i + 1) : nowhere;
        return true;
    }

    static bool complete(const ref Node node) pure nothrow @nogc
    {
        return node.total != 0 && node.received >= node.total;
    }

    static size_t bucketOf(const ref ubyte[16] sender) pure nothrow @nogc
    {
        ulong low, high;
        foreach (i; 0 .. 8)
        {
            low |= ulong(sender[i]) << 8 * i;
            high |= ulong(sender[8 + i]) << 8 * i;
        }
        return cast(size_t)((low ^ high) * 0x9E3779B97F4A7C15UL >> (64 - bucketBits));
    }

    //! @returns the slot of the open message of the sender, nowhere if none
    ushort slotOf(const ref ubyte[16] sender) const pure nothrow @nogc
    {
        ushort slot = _store.buckets[bucketOf(sender)];
        while (slot != nowhere && _store.nodes[slot].sender != sender)
            slot = _store.nodes[slot].sameBucket;
        return slot;
    }

    //! Opens `message`, the newest one, in a free slot: there is one
    ushort take(Node message) pure nothrow @nogc
    {
        const slot = _store.free;
        _store.free = _store.nodes[slot].newer;
        const bucket = bucketOf(message.sender);
        message.older = _store.newest;
        message.newer = nowhere;
        message.sameBucket = _store.buckets[bucket];
        _store.nodes[slot] = message;
        _store.buckets[bucket] = slot;
        if (_store.newest == nowhere)
            _store.oldest = slot;
        else
            _store.nodes[_store.newest].newer = slot;
        _store.newest = slot;
        ++_open;
        return slot;
    }

    //! Closes the message of `slot`: the order of the others stays
    void close(ushort slot) pure nothrow @nogc
    {
        auto node = &_store.nodes[slot];
        if (node.older == nowhere)
            _store.oldest = node.newer;
        else
            _store.nodes[node.older].newer = node.newer;
        if (node.newer == nowhere)
            _store.newest = node.older;
        else
            _store.nodes[node.newer].older = node.older;

        ushort* link = &_store.buckets[bucketOf(node.sender)];
        while (*link != slot)
            link = &_store.nodes[*link].sameBucket;
        *link = node.sameBucket;

        node.newer = _store.free;
        _store.free = slot;
        --_open;
    }
}
