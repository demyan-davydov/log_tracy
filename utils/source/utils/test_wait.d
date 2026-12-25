//! The wait of the tests for what another thread brings: it fails when that doesn't come, at the line of
//! the test that waited, so a wait that ran out never goes on as if its thing came.
//! Compiled for the unittests only.
module utils.test_wait;

version (unittest):

import core.time : Duration, seconds;

//! How long a test waits for what must come. No measure of how fast it comes: the machine may be busy
//! with other tests, and a runner of CI stalls for seconds at times
enum Duration testWaitLimit = 30.seconds;

//! @brief Waits until `done`, which is not asked again once true
//! @param what - what is waited for, told when it doesn't come
//! @param step - done between the looks: what makes it come (the events dispatched)
void waitUntil(scope bool delegate() done, string what = "what the test waits for", scope void delegate() step = null,
    string file = __FILE__, size_t line = __LINE__)
{
    waitUntil(testWaitLimit, done, what, step, file, line);
}

// The same with a limit of its own
private void waitUntil(Duration limit, scope bool delegate() done, string what, scope void delegate() step,
    string file, size_t line)
{
    import core.exception : AssertError;
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import std.conv : text;

    const deadline = MonoTime.currTime + limit;
    while (!done())
    {
        if (MonoTime.currTime >= deadline)
            throw new AssertError(text("didn't come in ", limit, ": ", what), file, line);
        if (step !is null)
            step();
        Thread.sleep(1.msecs);
    }
}

@("waitUntil: looks until it is done, the step done between the looks; a true one is not asked again")
unittest
{
    int looks, steps;
    waitUntil(() { ++looks; return steps == 3; }, "three steps", () { ++steps; });
    assert(looks == 4 && steps == 3);
}

@("waitUntil: what doesn't come fails the test at its own line, telling what it was")
unittest
{
    import core.exception : AssertError;
    import core.time : msecs;
    import std.algorithm : canFind;
    import std.exception : collectException;

    const e = collectException!AssertError(waitUntil(5.msecs, () => false, "the end of the pass", null, "a.d", 7));
    assert(e !is null && e.msg.canFind("the end of the pass") && e.file == "a.d" && e.line == 7);
}
