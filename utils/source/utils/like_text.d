//! A text like another: the same whole text but for its variable values (utils/text_template: numbers, hex,
//! base64). White space is not told apart, however much of it: a line break is a space, none counts at the ends of the
//! text. So a text shown in one line (a chip of the search) is like the text of many lines it was made from.
//! Letters are told apart by their case. Compared unit by unit as the text is read, up to the first unit that
//! differs, nothing allocated: it is tried on every record of a log.
module utils.like_text;

import utils.text_template : templateUnits;

//! The sample the texts are compared with
struct LikeText
{
    private immutable(wchar)[] _template; // of the sample: one space for each run of white space, none at the ends

    this(scope const(wchar)[] sample) pure nothrow @safe
    {
        Folding folding;
        templateUnits!((wchar unit) {
            foreach (kept; folding.of(unit)[])
                _template ~= kept;
        })(sample);
    }

    //! @returns whether `text` is like the sample
    bool foundIn(scope const(wchar)[] text) const pure nothrow @nogc @safe
    {
        Folding folding;
        size_t at;
        bool same = true;
        templateUnits!((wchar unit) {
            foreach (kept; folding.of(unit)[])
            {
                same = same && at < _template.length && _template[at] == kept;
                ++at;
            }
            return same;
        })(text);
        return same && at == _template.length;
    }
}

//! @returns `text` in one line: each run of white space one space, none at the ends. A text and its line are alike
wstring lineOf(scope const(wchar)[] text) pure nothrow @safe
{
    Folding folding;
    wstring line;
    foreach (unit; text)
        foreach (kept; folding.of(unit)[])
            line ~= kept;
    return line;
}

// White space of a text given unit by unit folded: each run one space, none at the ends
private struct Folding
{
    // The units to keep for one given: none, itself, or the space before it and itself
    static struct Kept
    {
        wchar[2] units;
        ubyte count;

        const(wchar)[] opSlice() const return pure nothrow @nogc @safe => units[0 .. count];
    }

    bool any, space; // a unit was kept; white space came after it

    Kept of(wchar unit) pure nothrow @nogc @safe
    {
        if (unit <= ' ') // the control characters too: a chip shows none of them
        {
            space = any;
            return Kept.init;
        }
        const Kept kept = space ? Kept([' ', unit], 2) : Kept([unit, 0], 1);
        space = false;
        any = true;
        return kept;
    }
}

//! @brief Gives `sink` each variable value of `text`, [start, end) in its units, in order, until it returns false
void forEachValue(scope const(wchar)[] text, scope bool delegate(size_t start, size_t end) @safe sink) @safe
{
    bool more = true;
    templateUnits!((wchar) => more, (size_t start, size_t end) { more = sink(start, end); })(text);
}

@("LikeText: the whole text the same but for its values")
unittest
{
    const like = LikeText("Retry 3 of 5 for id=48716"w);
    assert(like.foundIn("Retry 3 of 5 for id=48716"w) && like.foundIn("Retry 14 of 500 for id=0xFF"w));
    assert(!like.foundIn("Retry 3 of 5 for id=48716 again"w), "longer");
    assert(!like.foundIn("Retry 3 of 5"w), "shorter");
    assert(!like.foundIn("retry 3 of 5 for id=48716"w), "another case");
    assert(!like.foundIn("Retry three of 5 for id=1"w), "a word is no value");
    assert(!like.foundIn(""w));
}

@("LikeText: a text without values is like itself alone")
unittest
{
    const like = LikeText("Service started"w);
    assert(like.foundIn("Service started"w) && !like.foundIn("Service stopped"w) && !like.foundIn("Service started 1"w));
}

@("LikeText: any run of white space and control characters is one space, none at the ends counts")
unittest
{
    const like = LikeText(" a 1  b "w);
    foreach (text; ["a 1 b"w, "a\r\n2\t\tb"w, "\n a 3 b\n"w, "a\0 4 b"w])
        assert(like.foundIn(text));
    assert(!like.foundIn("a 1b"w) && !like.foundIn("a1 b"w));
    assert(LikeText("a\n1\nb"w).foundIn("a 2 b"w));
}

@("lineOf: the runs of white space one space, none at the ends, the rest as it is; like its text")
unittest
{
    assert(lineOf("\n a 1\r\n\tb\0"w) == "a 1 b"w);
    assert(lineOf("Retry 3"w) == "Retry 3"w && lineOf(" \n"w).length == 0);
    assert(LikeText(lineOf("a 1\n  b"w)).foundIn("a 2\n  b"w));
}

@("LikeText: a sample of white space alone is like the texts with nothing else")
unittest
{
    const like = LikeText("  "w);
    assert(like.foundIn(""w) && like.foundIn("\n"w) && !like.foundIn("a"w));
}

@("LikeText: comparing allocates nothing")
unittest
{
    import core.memory : GC;

    const like = LikeText("Retry 3 of 5"w);
    const before = GC.stats().allocatedInCurrentThread;
    const found = like.foundIn("Retry 4 of 5"w);
    assert(GC.stats().allocatedInCurrentThread == before && found);
}

@("forEachValue: the values by their places, until told to stop")
unittest
{
    size_t[2][] seen;
    forEachValue("id48 at 3.14"w, (start, end) { seen ~= [start, end]; return true; });
    assert(seen == [[2, 4], [8, 9], [10, 12]]);
    seen = null;
    forEachValue("1 2 3"w, (start, end) { seen ~= [start, end]; return seen.length < 2; });
    assert(seen == [[0, 1], [2, 3]]);
}
