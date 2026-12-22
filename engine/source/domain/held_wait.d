//! HeldWait: tells when a message of byte ranges has held the rows of a file long enough to be
//! given up. A file never says its bytes are over (ByteSource.Flow.idle), the records after the
//! head of an open message are not shown, and the index closes one by the time of the records
//! that follow, of which there may be none or few.
module domain.held_wait;

import core.time : MonoTime, msecs, seconds;

struct HeldWait
{
    //! How long the rows are held at one message at most
    enum most = 1.seconds;

    //! @brief Asked while messages hold rows back, `head` the first record held
    //! @returns true once it has been the same for `most`
    bool due(size_t head, MonoTime now) pure nothrow @nogc @safe
    {
        if (head != _head)
        {
            _head = head;
            _since = now;
            return false;
        }
        return now - _since >= most;
    }

    private size_t _head = size_t.max;
    private MonoTime _since; // when it was first seen
}

@("HeldWait.due: once the first record held has been the same for most, counted anew for another")
unittest
{
    HeldWait wait;
    const start = MonoTime.currTime;
    assert(!wait.due(100, start), "just seen");
    assert(!wait.due(100, start + HeldWait.most - 1.msecs));
    assert(wait.due(100, start + HeldWait.most));

    assert(!wait.due(200, start + HeldWait.most), "another message");
    assert(!wait.due(200, start + 2 * HeldWait.most - 1.msecs));
    assert(wait.due(200, start + 2 * HeldWait.most));
}
