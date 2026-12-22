//! The policy of the ring of a stream (RingSource): when its document trims the head of the log,
//! to where, and when a pass is stopped for it. Pure, of no thread.
module domain.ring_trim;

//! What the ring of a stream is decided by (LogIndex.ringRoom)
struct RingRoom
{
    size_t head; // the offset of the first live record
    size_t bound; // where the head may go now: 0, nowhere
    size_t boundUnleased; // where it might if no lease held the log
    size_t tail; // where the bytes counted end
}

//! What ringCut tells
struct RingCut
{
    size_t upTo; // the head goes before this offset (LogIndex.trim); 0: nothing goes
    bool stopPass; // the running pass is stopped for it: the bytes outgrew the limit by much
}

//! The portions past the limit the bytes may grow by while a pass runs, before it is stopped for
//! a trim. A trial value, not a decision
enum size_t stopPortions = 4;

//! @brief Where the head of the log goes now. The bytes go back to `limit` once they reached
//! `limit + portion`, not past `bound`, and only if a portion goes at least: a trim is a call of
//! the system, a cut of the indexes and of the rows, not done on every poll for a little
//! @param limit - the bytes the source keeps (RingSource.limit): 0, every one
//! @param head - the first byte of the live ones (ByteSource.State.head)
//! @param bound - where the index may cut now (RecordStore.trimBound): 0, nowhere
//! @param tail - where the bytes end (ByteSource.State.tail)
//! @param portion - the bytes over the limit a trim waits for
RingCut ringCut(size_t limit, size_t head, size_t bound, size_t tail, size_t portion) pure nothrow @nogc @safe
{
    assert(head <= tail && portion > 0);
    if (limit == 0 || tail - head < limit + portion)
        return RingCut.init;
    const wanted = tail - limit;
    const upTo = bound < wanted ? bound : wanted;
    if (upTo <= head || upTo - head < portion)
        return RingCut.init; // the index holds what would go: nothing to stop a pass for either
    return RingCut(upTo, tail - head > limit + stopPortions * portion);
}

//! @brief The room the leases of the log are asked to give (RecordStore.askRoom): the bytes outgrew
//! the limit by much (as for RingCut.stopPass), past what can be cut now, and only the leases
//! keep the head: a file being saved can't give its room, so for one that holds it they aren't
//! asked
//! @returns the offset the head should go to: a lease of records before it is asked; 0: none is
size_t roomWanted(size_t limit, in RingRoom room, size_t portion) pure nothrow @nogc @safe
{
    const free = ringCut(limit, room.head, room.boundUnleased, room.tail, portion).upTo;
    const now = ringCut(limit, room.head, room.bound, room.tail, portion).upTo;
    if (free <= now || room.tail - (now ? now : room.head) <= limit + stopPortions * portion)
        return 0;
    return free;
}

@("roomWanted: the leases are asked once the bytes outgrew the limit by much and only they keep the head")
unittest
{
    enum limit = 1000, portion = 100;
    const much = limit + stopPortions * portion + 1; // the least bytes held that are over the limit by much
    assert(roomWanted(limit, RingRoom(0, 0, 5000, much), portion) == much - limit);
    assert(roomWanted(limit, RingRoom(0, 0, 5000, much - 1), portion) == 0, "not by that much yet");
    assert(roomWanted(0, RingRoom(0, 0, 9000, 9000), portion) == 0, "a file keeps every byte");
    assert(roomWanted(limit, RingRoom(0, much, much, much), portion) == 0, "nobody holds it");
    assert(roomWanted(limit, RingRoom(0, 50, 50, much), portion) == 0, "a file being saved holds it");
    const held = much - limit - portion; // the cut up to there is a portion at least, not all of it
    assert(roomWanted(limit, RingRoom(0, 50, held, much), portion) == held, "a file holds what is after the lease: up to it");
}

@("roomWanted: what can be cut now is counted as cut first")
unittest
{
    enum limit = 1000, portion = 100;
    enum now = 2 * portion; // what can be cut now
    const most = limit + stopPortions * portion; // left after that cut, the bytes are not over it by much
    assert(roomWanted(limit, RingRoom(0, now, 5000, now + most), portion) == 0, "back under that much by the cut");
    assert(roomWanted(limit, RingRoom(0, now, 5000, now + most + 1), portion) == now + most + 1 - limit);
}

@("ringCut: back to the limit once the bytes are a portion over it, nothing for a source that keeps all")
unittest
{
    enum limit = 1000, portion = 100;
    assert(ringCut(0, 0, 5000, 5000, portion) == RingCut.init, "a file keeps every byte");
    assert(ringCut(limit, 0, 1099, 1099, portion) == RingCut.init, "under a portion over the limit");
    assert(ringCut(limit, 0, 1100, 1100, portion) == RingCut(100, false));
    assert(ringCut(limit, 200, 1300, 1300, portion) == RingCut(300, false), "from the head left");
}

@("ringCut: never past where the index may cut, nothing if that frees less than a portion")
unittest
{
    enum limit = 1000, portion = 100;
    assert(ringCut(limit, 0, 150, 1300, portion) == RingCut(150, false), "not past the bound");
    assert(ringCut(limit, 0, 50, 1300, portion) == RingCut.init, "less than a portion would go");
    assert(ringCut(limit, 0, 0, 1300, portion) == RingCut.init, "leased: nowhere");
}

@("ringCut: a pass is stopped once the bytes outgrew the limit by much, and only if the trim frees a portion")
unittest
{
    enum limit = 1000, portion = 100;
    const over = limit + stopPortions * portion;
    assert(!ringCut(limit, 0, over, over, portion).stopPass, "at that much: not yet");
    assert(ringCut(limit, 0, over + 1, over + 1, portion) == RingCut(stopPortions * portion + 1, true));
    assert(ringCut(limit, 0, 50, over + 1, portion) == RingCut.init,
        "the index holds the bytes: stopping the pass frees nothing");
}
