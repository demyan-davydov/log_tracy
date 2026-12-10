//! Turns of a scan for the tests of what scans in portions (utils/parallel_scan): counted, and kept from nesting.
//! Compiled for the unittests only.
module utils.test_scan_turns;

version (unittest):

import core.time : Duration;
import std.parallelism : TaskPool;
import utils.parallel_scan : ScanTurns;

//! Turns of one scan, counted: `slice` is how long a portion runs; refuses the takes from `refuseFrom` on
final class CountedTurns : ScanTurns
{
    TaskPool pool;
    Duration slice;
    size_t takes, gives;
    size_t refuseFrom = size_t.max;
    bool honorCancel; //!< a take asks `cancelled` and gives no pool once it is true (a wait that was cancelled)
    bool held;

    this(TaskPool pool, Duration slice)
    {
        this.pool = pool;
        this.slice = slice;
    }

    override TaskPool take(scope bool delegate() cancelled)
    {
        assert(!held, "a turn taken while one is held");
        if (honorCancel && cancelled())
            return null;
        if (takes >= refuseFrom)
            return null;
        ++takes;
        held = true;
        return pool;
    }

    override void give() nothrow
    {
        assert(held, "a turn given that was not taken");
        held = false;
        ++gives;
    }

    override Duration portion() const nothrow @nogc => slice;
}
