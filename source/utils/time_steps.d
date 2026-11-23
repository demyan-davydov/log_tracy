//! Steps of time: the number of the step of a time, steps of a length counted from an origin
//! (stepOf), and the start of a step (stepStart), with the division rounded down (floorDiv,
//! floorMod) so that times before the origin or the epoch fall in steps of their own. What a
//! histogram of the record sets and a count by time of the MCP server put records in. Times
//! and origins may be anything a log or a script gives: what they add up to saturates at the
//! ends of long, never wraps.
module utils.time_steps;

//! @returns `a / b` rounded down (for times before the epoch, steps of time); `b` above 0
long floorDiv(long a, long b) pure nothrow @nogc @safe
in (b > 0)
{
    return a / b - (a % b < 0 ? 1 : 0);
}

//! @returns the remainder of `a / b` rounded down: from 0 to `b` less 1; `b` above 0
long floorMod(long a, long b) pure nothrow @nogc @safe
in (b > 0)
{
    const r = a % b;
    return r < 0 ? r + b : r;
}

//! @returns the number of the step of `t` among steps `step` long from `origin` (0: the one
//!   starting there; below it, those before); `step` above 0
long stepOf(long t, long origin, long step) pure nothrow @nogc @safe
in (step > 0)
{
    return floorDiv(saturated!"-"(t, origin), step);
}

//! @returns the start of the step `n` of steps `step` long from `origin`; `step` above 0
long stepStart(long n, long origin, long step) pure nothrow @nogc @safe
in (step > 0)
{
    return saturated!"+"(saturated!"*"(n, step), origin);
}

// `a op b` saturated at the ends of long
private long saturated(string op)(long a, long b) pure nothrow @nogc @safe
{
    import core.checkedint : adds, muls, subs;

    bool overflow;
    static if (op == "+")
    {
        const result = adds(a, b, overflow);
        return overflow ? (b > 0 ? long.max : long.min) : result;
    }
    else static if (op == "-")
    {
        const result = subs(a, b, overflow);
        return overflow ? (b < 0 ? long.max : long.min) : result;
    }
    else
    {
        const result = muls(a, b, overflow);
        return overflow ? ((a < 0) != (b < 0) ? long.min : long.max) : result;
    }
}

@("floorDiv, floorMod: rounded down, below zero too")
unittest
{
    assert(floorDiv(7, 2) == 3 && floorDiv(-7, 2) == -4 && floorDiv(-8, 2) == -4 && floorDiv(0, 5) == 0);
    assert(floorMod(7, 2) == 1 && floorMod(-7, 2) == 1 && floorMod(-8, 2) == 0);
    assert(floorDiv(long.min, 1) == long.min && floorMod(long.min, 10) == 2);
}

@("stepOf, stepStart: steps of a length from an origin; a time before it in a step of its own")
unittest
{
    assert(stepOf(25, 0, 10) == 2 && stepStart(2, 0, 10) == 20);
    assert(stepOf(20, 0, 10) == 2, "a step starts at its start");
    assert(stepOf(19, 0, 10) == 1);
    assert(stepOf(-1, 0, 10) == -1 && stepStart(-1, 0, 10) == -10, "before the origin");
    assert(stepOf(25, 3, 10) == 2 && stepStart(2, 3, 10) == 23, "from an origin");
    assert(stepOf(2, 3, 10) == -1 && stepStart(-1, 3, 10) == -7);
}

@("stepOf, stepStart: saturated at the ends of long, not wrapped")
unittest
{
    assert(stepOf(long.max, -10, 1) == long.max, "a time far past the origin: the last step");
    assert(stepOf(long.min, 10, 1) == long.min, "far before it: the first one");
    assert(stepStart(long.max, 0, 10) == long.max && stepStart(long.min, 0, 10) == long.min);
    assert(stepStart(long.max / 10, 100, 10) == long.max, "the start past the end of the axis");
}
