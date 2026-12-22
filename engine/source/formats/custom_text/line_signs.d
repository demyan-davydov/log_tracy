//! The signs of the lines of a text log: spaces, letters, and the signs that part two fields. One
//! place for both who splits a line by a template and who guesses the template.
//!
//! A sign that parts fields is hard or soft. A hard one (`|`, `;`, `,`, a tab) ends a field wherever it
//! stands, so two in a row have an empty field between them. A soft one (`-`, `:`, `=`, `>` ...) is in
//! names too (`my-app`, `a::b`): it parts two fields only next to a space.
module formats.custom_text.line_signs;

bool isBlank(char c) pure nothrow @nogc @safe
{
    return c == ' ' || c == '\t';
}

bool isDigit(char c) pure nothrow @nogc @safe
{
    return c >= '0' && c <= '9';
}

bool isLetter(char c) pure nothrow @nogc @safe
{
    return (c | 0x20) >= 'a' && (c | 0x20) <= 'z';
}

bool isHardSign(char c) pure nothrow @nogc @safe
{
    return c == '|' || c == ';' || c == ',' || c == '\t';
}

//! @returns true for a soft sign: any but those a value begins with or is made of (`/`, `"`, `#`, a bracket),
//!   and `\`, `{`, `}`, which mean something in a template
bool isSoftSign(char c) pure nothrow @nogc @safe
{
    if (c <= ' ' || c >= 0x7F || isDigit(c) || isLetter(c) || isHardSign(c))
        return false;
    foreach (other; `[](){}<"'\_/.#$@+%&!?`)
        if (c == other)
            return false;
    return true;
}

//! @returns the spaces and tabs at the front of `s`
size_t blankRun(const(char)[] s) pure nothrow @nogc @safe
{
    size_t n;
    while (n < s.length && isBlank(s[n]))
        ++n;
    return n;
}

//! @returns the bytes at the front of `s` up to a space or a tab
size_t wordLength(const(char)[] s) pure nothrow @nogc @safe
{
    size_t n;
    while (n < s.length && !isBlank(s[n]))
        ++n;
    return n;
}

//! @returns `s` without the spaces and tabs at its ends
const(char)[] trimmed(return scope const(char)[] s) pure nothrow @nogc @safe
{
    s = s[blankRun(s) .. $];
    while (s.length && isBlank(s[$ - 1]))
        s = s[0 .. $ - 1];
    return s;
}

//! @returns true if `s` begins with `start`, by bytes: no decoding, so any bytes will do
bool beginsWith(const(char)[] s, const(char)[] start) pure nothrow @nogc @safe
{
    return s.length >= start.length && s[0 .. start.length] == start;
}

//! @returns the signs that part a field from the next one at the front of `s`, spaces before them or not: soft
//!   ones, or one hard sign (the next stands about an empty field); null if there are none or they begin a
//!   value (" -5", " --all")
const(char)[] signsAt(return scope const(char)[] s) pure nothrow @nogc @safe
{
    const blank = blankRun(s);
    s = s[blank .. $];
    if (s.length && isHardSign(s[0]))
        return s[0 .. 1];
    size_t n;
    while (n < s.length && isSoftSign(s[n]))
        ++n;
    if (n == 0 || (blank && n < s.length && !isBlank(s[n])))
        return null;
    return s[0 .. n];
}

@("signsAt: soft signs together, a hard one alone, none that begin a value")
unittest
{
    assert(signsAt(" - x") == "-" && signsAt(":: x") == "::" && signsAt("->") == "->" && signsAt(":x") == ":");
    assert(signsAt("||x") == "|" && signsAt(" , x") == ",");
    foreach (none; ["", " ", " x", " -5", " --all", " [x]", " /a", "\xE9"])
        assert(signsAt(none) is null, none);
}
