//! fixedDecimal: a floating point number as text with 8 digits after the point, as "%.8f" of the C
//! library writes it, without the library: that of macOS takes a lock of the whole process for every
//! number, so threads that decode records with numbers in them waited for each other. withPoint: what that library
//! does write, with a point in any locale.
module utils.fixed_decimal;

//! The length of a buffer that takes any number: -double.max has 309 digits before the point
enum size_t fixedDecimalLength = 512;

//! @return `value` with 8 digits after the point, the last one rounded to nearest, a tie to the even
//! one: the bytes of `buffer` it was written into
const(char)[] fixedDecimal(double value, return ref char[fixedDecimalLength] buffer) nothrow @nogc @trusted
{
    import core.int128 : add, Cent, mul, shl, shr;
    import core.stdc.stdio : snprintf;
    import std.math : fabs, signbit;

    enum ulong scale = 100_000_000;
    const magnitude = fabs(value);
    if (!(magnitude < 0x1p63)) // whole numbers no record has but by mistake, infinity, nan
    {
        const n = snprintf(buffer.ptr, buffer.length, "%.8f", value);
        return n > 0 && n < buffer.length ? withPoint(buffer[0 .. n]) : null;
    }
    auto whole = cast(ulong) magnitude;
    ulong digits; // the 8 after the point
    const fraction = magnitude - whole; // exact
    const bits = *cast(const(ulong)*) &fraction;
    // fraction = mantissa / 2^^shift, the shift 53 at least; past 80 it is less than half of the last digit
    const shift = 1075 - cast(int) (bits >> 52);
    if (shift <= 80)
    {
        const mantissa = bits & ((1UL << 52) - 1) | 1UL << 52;
        const rounded = add(mul(Cent(mantissa), Cent(scale)), shl(Cent(1), shift - 1));
        digits = shr(rounded, shift).lo;
        if (shl(rounded, 128 - shift) == Cent(0))
            digits &= ~1UL; // a tie: to the even digit
        if (digits == scale)
        {
            digits = 0;
            ++whole;
        }
    }

    size_t at = 40; // a sign, 19 digits, the point and 8 digits fit before
    const end = at;
    foreach (_; 0 .. 8)
    {
        buffer[--at] = cast(char) ('0' + digits % 10);
        digits /= 10;
    }
    buffer[--at] = '.';
    do
    {
        buffer[--at] = cast(char) ('0' + whole % 10);
        whole /= 10;
    }
    while (whole);
    if (signbit(value))
        buffer[--at] = '-';
    return buffer[at .. end];
}

//! @brief A number written by snprintf with a point: it writes the sign of the locale of the process there, which the
//! toolkit of the window may have set to the user's: a comma, or several bytes
//! @param number - changed in place
//! @returns the part of `number` that holds the text now: shorter if the sign was of several bytes
char[] withPoint(return scope char[] number) pure nothrow @nogc @safe
{
    static bool isPlain(char c)
    {
        return c < 0x80 && c != ',';
    }

    foreach (i, c; number)
    {
        if (isPlain(c))
            continue;
        size_t end = i + 1;
        while (end < number.length && !isPlain(number[end]))
            ++end;
        number[i] = '.';
        foreach (at; end .. number.length)
            number[i + 1 + at - end] = number[at];
        return number[0 .. number.length - (end - i - 1)];
    }
    return number;
}

@("withPoint: a comma and a sign of several bytes are a point, the rest stays")
unittest
{
    assert(withPoint("-1,5".dup) == "-1.5");
    assert(withPoint("1\u066B25e+30".dup) == "1.25e+30");
    foreach (same; ["1.5", "-12", "inf", "nan", "1e+30", ""])
        assert(withPoint(same.dup) == same);
}

@("fixedDecimal: 8 digits after the point, rounded to nearest, a tie to even")
nothrow @nogc @safe unittest
{
    char[fixedDecimalLength] b;
    assert(fixedDecimal(0, b) == "0.00000000");
    assert(fixedDecimal(-0.0, b) == "-0.00000000");
    assert(fixedDecimal(21.5, b) == "21.50000000");
    assert(fixedDecimal(-1234.0625, b) == "-1234.06250000");
    assert(fixedDecimal(0.1f, b) == "0.10000000");
    assert(fixedDecimal(3.14159274f, b) == "3.14159274");
    // Exact ties: 2^-9 and three of it
    assert(fixedDecimal(0.001953125, b) == "0.00195312");
    assert(fixedDecimal(0.005859375, b) == "0.00585938");
    assert(fixedDecimal(0.999999999, b) == "1.00000000", "carried into the whole part");
    assert(fixedDecimal(5e-9, b) == "0.00000001", "the double is a bit over the tie");
    assert(fixedDecimal(4.9e-9, b) == "0.00000000");
    assert(fixedDecimal(-double.min_normal, b) == "-0.00000000");
    assert(fixedDecimal(9_007_199_254_740_993.0, b) == "9007199254740992.00000000");
    assert(fixedDecimal(9_223_372_036_854_774_784.0, b) == "9223372036854774784.00000000");
}

@("fixedDecimal: as the C library writes it, whatever the number")
unittest
{
    import core.stdc.stdio : snprintf;
    import std.conv : to;
    import std.math : ldexp;
    import std.random : Random, uniform;

    void check(double value)
    {
        char[fixedDecimalLength] ours, theirs;
        const n = snprintf(theirs.ptr, theirs.length, "%.8f", value);
        assert(fixedDecimal(value, ours) == theirs[0 .. n], value.to!string);
    }

    foreach (value; [1e18, 9.3e18, 1e19, 1e300, double.max, double.infinity, double.nan])
    {
        check(value);
        check(-value);
    }
    // Of magnitudes where a tie, which an old C library of Windows rounds up, is next to impossible
    auto random = Random(11);
    foreach (_; 0 .. 50_000)
        check(ldexp(uniform(-1.0, 1.0, random), uniform(-40, 20, random)));
}
