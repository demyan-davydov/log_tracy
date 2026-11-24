//! Integer arithmetic saturated at the ends of long, not wrapped: what times and durations of logs
//! are added, subtracted and multiplied by (a time near an end of the axis stays there, a
//! difference keeps its sign). One rule for the steps of time (utils/time_steps), the clock of the
//! record sets (log_algebra/clock) and the times of keys (log_core/column_key).
module utils.saturated;

//! @returns `a + b`, saturated at the ends of long
long saturatedAdd(long a, long b) pure nothrow @nogc @safe
{
    import core.checkedint : adds;

    bool overflow;
    const sum = adds(a, b, overflow);
    return overflow ? (b > 0 ? long.max : long.min) : sum;
}

//! @returns `a - b`, saturated at the ends of long
long saturatedSub(long a, long b) pure nothrow @nogc @safe
{
    import core.checkedint : subs;

    bool overflow;
    const difference = subs(a, b, overflow);
    return overflow ? (b < 0 ? long.max : long.min) : difference;
}

//! @returns `a * b`, saturated at the ends of long
long saturatedMul(long a, long b) pure nothrow @nogc @safe
{
    import core.checkedint : muls;

    bool overflow;
    const product = muls(a, b, overflow);
    return overflow ? ((a < 0) != (b < 0) ? long.min : long.max) : product;
}

@("saturated: within long as is; past its ends, at them")
unittest
{
    assert(saturatedAdd(2, 3) == 5 && saturatedSub(2, 3) == -1 && saturatedMul(-4, 3) == -12);
    assert(saturatedAdd(long.max, 1) == long.max && saturatedAdd(long.min, -1) == long.min);
    assert(saturatedAdd(long.max, long.min) == -1, "no overflow: as is");
    assert(saturatedSub(long.min, 1) == long.min && saturatedSub(long.max, -1) == long.max);
    assert(saturatedSub(0, long.min) == long.max, "the negation of long.min");
    assert(saturatedMul(long.max, 2) == long.max && saturatedMul(long.min, 2) == long.min);
    assert(saturatedMul(long.min, -1) == long.max && saturatedMul(-3, long.max) == long.min);
}
