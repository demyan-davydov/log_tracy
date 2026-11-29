//! Regular expressions over UTF-16 texts: the one module that uses the regex
//! engine (PCRE2 through the `pcre2` package of DUB, its 16-bit library with
//! the JIT). The rest of the code sees TextRegex (one expression) and RegexSet
//! (any of several), so the engine can be replaced here alone
//! (docs/experiments/2026-11-25-pcre2-d.md, docs/experiments/2026-11-10-regex-matcher-cache.md).
//! The meaning of an expression is PCRE2's with these settings: UTF mode,
//! `\d \w \s \b` by the properties of Unicode (UCP: a letter of any script is of a
//! word), `.` any character but `\n`, `$` only at the very end of a text (a line
//! under `(?m)`), case by simple case folding of Unicode.
//! A text that is not UTF-16 (a lone surrogate: a text cut, a log that is not
//! what it says) is matched as if each lone surrogate were U+FFFD: of the same
//! length, places in it hold.
module utils.text_regex;

import pcre2 : CompileError, Flags, getErrorMessage, MatchData, MatchStatus, Regex;

//! A regular expression that is not valid; its message says why
class RegexError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! A compiled expression
private struct Compiled
{
    Regex regex;
}

//! @brief One regular expression, compiled once for many texts.
//! Matching only reads it: one may be used from many threads at once, its
//! copies too (they share the compiled expression).
struct TextRegex
{
    private Compiled _compiled;
    private immutable(wchar)[] _pattern;
    private bool _ignoreCase;

    //! @throws RegexError if `pattern` is not a valid regular expression
    this(const(wchar)[] pattern, bool ignoreCase)
    {
        _pattern = pattern.idup;
        _ignoreCase = ignoreCase;
        _compiled = compile(_pattern, ignoreCase);
    }

    //! @returns the expression that finds `text` as it is, every character standing for itself
    //! @throws RegexError if the engine doesn't compile it: a text longer than some 30 thousand units
    static TextRegex literal(const(wchar)[] text, bool ignoreCase)
    {
        wchar[] pattern;
        pattern.reserve(text.length);
        foreach (wchar unit; text)
        {
            switch (unit)
            {
            case '\\', '^', '$', '.', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}':
                pattern ~= '\\';
                break;
            default:
                break;
            }
            pattern ~= unit;
        }
        return TextRegex(pattern, ignoreCase);
    }

    //! @return true if the expression matches somewhere in `text`
    bool foundIn(const(wchar)[] text) const
    {
        return found(_compiled, text);
    }

    //! @brief Calls `sink(start, end)` for each match in `text`, in order and
    //! not overlapping, empty ones too, until it returns false.
    void forEachMatch(const(wchar)[] text, scope bool delegate(size_t start, size_t end) sink) const
    {
        auto scratch = Scratch(_compiled);
        // A lone surrogate is read as U+FFFD: of the same length, the offsets are those of `text`
        for (auto matches = scratch.data.matchesLossy(_compiled.regex, text); !matches.empty; matches.popFront())
        {
            const one = matches.front;
            if (!sink(one.begin, one.end))
                return;
        }
    }
}

//! @brief Tells whether any of several expressions matches a text, in one
//! pass where it can: they are joined into one alternation, each with its own
//! case; the ones that can't be joined (inline flags, back-references, a join
//! that doesn't compile) are tried apart. For literals (`TextRegex.literal`) one
//! pass is much faster than tries by turns; for other expressions it is faster or
//! slower by what they are (docs/experiments/2026-11-29-joined-text-chips.md). Matching only reads it: one may be
//! used from many threads at once, its copies too.
struct RegexSet
{
    private Compiled _join; // the joined expressions, if _joined
    private bool _joined;
    private const(TextRegex)[] _apart; // tried one by one

    //! @param all - the expressions; none: the set matches nothing
    this(const(TextRegex)[] all)
    {
        import std.array : appender;

        const(TextRegex)[] joinable;
        foreach (ref one; all)
        {
            if (canJoin(one._pattern))
                joinable ~= one;
            else
                _apart ~= one;
        }
        if (joinable.length < 2)
        {
            _apart ~= joinable;
            return;
        }
        // An inline flag holds to the end of its group: each alternative sets its case
        auto text = appender!(wchar[]);
        foreach (i, ref one; joinable)
        {
            if (i > 0)
                text ~= "|";
            text ~= one._ignoreCase ? "(?:(?i)"w : "(?:(?-i)"w;
            text ~= one._pattern;
            text ~= ")";
        }
        try
        {
            _join = compile(text[].idup, false);
            _joined = true;
        }
        catch (RegexError) // e.g. a group name used twice
            _apart ~= joinable;
    }

    //! @return true if any of the expressions matches somewhere in `text`
    bool foundIn(const(wchar)[] text) const
    {
        if (_joined && found(_join, text))
            return true;
        foreach (ref one; _apart)
            if (one.foundIn(text))
                return true;
        return false;
    }
}

//! @throws RegexError if `pattern` is not valid
private Compiled compile(immutable(wchar)[] pattern, bool ignoreCase)
{
    CompileError error;
    // `$` is the very end of a text, not before a last `\n`; UCP: `\w` takes the letters of any script
    auto regex = Regex.compile(pattern,
        Flags.utf | Flags.ucp | Flags.dollarEndOnly | (ignoreCase ? Flags.caseless : Flags.none), error);
    if (!regex.valid)
    {
        import std.conv : to;

        char[256] buffer;
        throw new RegexError(getErrorMessage(error.code, buffer[]).idup ~ " at " ~ error.offset.to!string);
    }
    return Compiled(regex);
}

//! @return true if the expression matches somewhere in `text`. An expression
//!   that runs out of its limits (a runaway one, `Limits` of the binding) matches nothing.
//!   A lone surrogate is read as U+FFFD (a text cut, a log that is not what it says); a text
//!   with no surrogate at all is not checked by the engine (`matchLossy` of the binding)
private bool found(ref const Compiled compiled, const(wchar)[] text)
{
    auto scratch = Scratch(compiled);
    return scratch.data.matchLossy(compiled.regex, text) == MatchStatus.match;
}

// The scratch of matching (`MatchData`) is of one thread and fits any expression (the binding
// applies the limits of the expression at each call and grows the groups): a thread makes one at
// its first match and frees it when it ends. A call made while the scratch of the thread is in use
// (a `sink` of `forEachMatch` that matches again) gets one made for that call alone: the range of
// the outer call reads the groups of the scratch
private MatchData* threadScratch; // of the thread
private bool threadScratchBusy; // of the thread

static ~this()
{
    if (threadScratch !is null)
        dispose(threadScratch);
    threadScratch = null;
}

//! The scratch for the time of one call
private struct Scratch
{
    MatchData* data;
    private bool shared_; // the scratch of the thread, not made for this call alone

    @disable this(this);

    this(ref const Compiled) @trusted
    {
        if (!threadScratchBusy)
        {
            if (threadScratch is null)
                threadScratch = make();
            threadScratchBusy = true;
            shared_ = true;
            data = threadScratch;
        }
        else
            data = make();
    }

    ~this() @trusted
    {
        if (shared_)
            threadScratchBusy = false;
        else
            dispose(data);
    }
}

private MatchData* make() @trusted
{
    import core.lifetime : moveEmplace;
    import core.stdc.stdlib : free, malloc;

    bool ok;
    auto made = MatchData.create(ok);
    auto place = cast(MatchData*) malloc(MatchData.sizeof);
    if (!ok || place is null)
    {
        free(place);
        throw new RegexError("out of memory for matching");
    }
    moveEmplace(made, *place);
    return place;
}

private void dispose(MatchData* data) @trusted
{
    import core.stdc.stdlib : free;

    destroy(*data);
    free(data);
}

//! @return false if `pattern` changes its flags inline (they would hold for
//!   the expressions after it), refers to its groups by number or by name of
//!   another place (the numbers change in a join), or works at a place of the
//!   whole expression (`\Q` runs to the end of it, `(*VERB)`)
private bool canJoin(const(wchar)[] pattern) pure nothrow @nogc
{
    for (size_t i = 0; i + 1 < pattern.length; ++i)
    {
        const next = pattern[i + 1];
        if (pattern[i] == '\\')
        {
            if ((next >= '1' && next <= '9') || next == 'k' || next == 'g' || next == 'Q')
                return false;
            ++i; // the escaped unit
        }
        else if (pattern[i] == '(' && next == '*')
        {
            return false;
        }
        else if (pattern[i] == '(' && next == '?' && i + 2 < pattern.length)
        {
            const flag = pattern[i + 2];
            // flags, and the calls of groups: (?1) (?-1) (?+1) (?R) (?&n) (?P>n) (?P=n)
            if (flag == 'i' || flag == 'm' || flag == 's' || flag == 'x' || flag == '-' || flag == 'J'
                || flag == 'n' || flag == 'U' || flag == '^' || flag == '+' || flag == 'R' || flag == '&'
                || (flag >= '0' && flag <= '9')
                || (flag == 'P' && i + 3 < pattern.length && (pattern[i + 3] == '=' || pattern[i + 3] == '>')))
                return false;
        }
    }
    return true;
}

version (unittest)
{
    private TextRegex re(wstring pattern, bool ignoreCase = false)
    {
        return TextRegex(pattern, ignoreCase);
    }
}

@("TextRegex: found with and without case")
unittest
{
    assert(re(`time\w+ \d+`).foundIn("a timeout 30s"w));
    assert(!re(`^timeout`).foundIn("a timeout"w), "anchors work");
    assert(!re(`Timeout`).foundIn("a timeout"w), "in its case by default");
    assert(re(`Timeout`, true).foundIn("a TIMEOUT"w));
    assert(re(`ошибка`, true).foundIn("ОШИБКА"w), "beyond ASCII");
}

@("TextRegex.literal: every character stands for itself, in its case or in any")
unittest
{
    foreach (wchar unit; 0 .. 128)
    {
        const wchar[1] one = [unit];
        const found = TextRegex.literal(one[], false);
        assert(found.foundIn(one[]) && !found.foundIn("ы"w), "the character itself and no other");
    }
    const expression = TextRegex.literal(`(?i)a.c*[d]{2}|^$\`w, false);
    assert(expression.foundIn(`x(?i)a.c*[d]{2}|^$\y`w));
    assert(!expression.foundIn("abcdd"w));
    assert(!TextRegex.literal("Ошибка"w, false).foundIn("ОШИБКА"w));
    assert(TextRegex.literal("Ошибка"w, true).foundIn("ОШИБКА"w));
    assert(TextRegex.literal("😀+"w, false).foundIn("a😀+"w) && !TextRegex.literal("😀+"w, false).foundIn("a😀😀"w));
}

@("TextRegex.literal: a text longer than the engine compiles is refused")
unittest
{
    import std.array : replicate;
    import std.exception : assertThrown;

    assertThrown!RegexError(TextRegex.literal("a"w.replicate(40_000), false));
}

@("RegexSet: literals are joined whatever they are made of, and tried apart when too long together")
unittest
{
    import std.array : replicate;

    const texts = [`\1`w, `(*SKIP)`w, `\Q`w, `(?R)`w, `(?i)x`w, `a|b`w];
    TextRegex[] literals;
    foreach (text; texts)
        literals ~= TextRegex.literal(text, false);
    const set = RegexSet(literals);
    assert(set._joined && set._apart.length == 0);
    foreach (text; texts)
        assert(set.foundIn("<"w ~ text ~ ">"w));
    assert(!set.foundIn("a b x"w));

    const first = "a"w.replicate(20_000), second = "b"w.replicate(20_000);
    const long_ = RegexSet([TextRegex.literal(first, false), TextRegex.literal(second, false)]);
    assert(!long_._joined && long_._apart.length == 2);
    assert(long_.foundIn(first) && long_.foundIn(second) && !long_.foundIn("ab"w));
}

@("TextRegex: an invalid expression is an error that says why")
unittest
{
    import std.exception : collectException;

    auto e = collectException!RegexError(re(`(unclosed`));
    assert(e !is null && e.msg.length > 0);
    assert(collectException!RegexError(re(`[a-`, true)) !is null);
}

@("TextRegex: every match, in order, until the sink stops")
unittest
{
    size_t[2][] all;
    re(`a+`).forEachMatch("xaayax"w, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[1, 3], [4, 5]]);

    all = null;
    re(`a`).forEachMatch("aaa"w, (size_t start, size_t end) { all ~= [start, end]; return all.length < 2; });
    assert(all == [[0, 1], [1, 2]], "stops when the sink says so");
}

@("RegexSet: found if any expression is, each in its own case")
unittest
{
    // Expressions that can be joined, ones that can't, and texts to try them on
    const patterns = [
        re(`err\w+ \d`), re(`FAIL`, true), re(`^start`), re(`end$`, true), re(`(?=.*a)(?!.*b)x`),
        re(`a|b`), re(`(?i)mixed`), re(`(a)\1`), re(`(?P<n>q)`), re(`(?P<n>z)`), re(`Case`),
        re(`ж+`, true),
    ];
    const texts = ["error 1"w, "a fail"w, "fail"w, "the start"w, "start"w, "THE END"w, "end x"w,
        "xa"w, "xab"w, "b"w, "MIXED"w, "aa"w, "q"w, "z"w, "case"w, "Case"w, "ЖЖ"w, ""w, "nothing"w];

    // Every subset of up to three expressions: the set is found as one of them is
    foreach (i; 0 .. patterns.length)
        foreach (j; i .. patterns.length)
            foreach (k; j .. patterns.length)
            {
                const chosen = [patterns[i], patterns[j], patterns[k]];
                const set = RegexSet(chosen);
                foreach (text; texts)
                {
                    bool any = false;
                    foreach (ref one; chosen)
                        any = any || one.foundIn(text);
                    assert(set.foundIn(text) == any);
                }
            }
    assert(!RegexSet(null).foundIn("anything"w), "no expression matches nothing");
}

@("RegexSet: expressions without inline flags or back-references are tried as one")
unittest
{
    const set = RegexSet([re(`err\w+`), re(`FAIL`, true), re(`(?i)x`), re(`(a)\1`), re(`b`)]);
    assert(set._joined, "the plain ones are joined");
    assert(set._apart.length == 2, "the others are tried apart");
}

@("TextRegex: \\d \\w \\s \\b mean Unicode: letters, digits and spaces of any script")
unittest
{
    assert(re(`\w`).foundIn("ж"w) && !re(`\W`).foundIn("ж"w), "a Cyrillic letter is a word character");
    assert(re(`\d`).foundIn("٣"w), "an Arabic-Indic digit is a digit");
    assert(re(`\w+`).foundIn("ab_9"w));
    assert(re(`\s`).foundIn("a\tb"w) && re(`\s`).foundIn("a\vb"w) && re(`\s`).foundIn("a\u00A0b"w), "a no-break space too");
    assert(re(`\bошибка\b`).foundIn("есть ошибка."w));
    assert(!re(`\bок\b`).foundIn("срок"w), "a Cyrillic letter before is a part of the word");
    assert(!re(`a\b`).foundIn("aж"w));
    assert(RegexSet([re(`\bсбой\b`), re(`x\d`)]).foundIn("был сбой"w), "joined expressions too");
}

@("TextRegex: dot, anchors and the end of a line")
unittest
{
    assert(re(`a.b`).foundIn("a\rb"w), "a dot matches any character but \\n");
    assert(!re(`a.b`).foundIn("a\nb"w));
    assert(!re(`end$`).foundIn("end\n"w), "$ is the very end of the text, not before a last \\n");
    assert(re(`end$`).foundIn("the end"w));
    assert(re(`^a`).foundIn("ab"w) && !re(`^b`).foundIn("ab"w));
}

@("TextRegex: offsets are UTF-16 code units, a pair of surrogates is one character")
unittest
{
    size_t[2][] all;
    re(`😀+`).forEachMatch("a😀😀b"w, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[1, 5]]);

    all = null;
    re(`.`).forEachMatch("😀"w, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[0, 2]], "a dot takes the whole pair");
}

@("TextRegex: empty matches are given, and one after a non-empty match")
unittest
{
    size_t[2][] all;
    re(`a*`).forEachMatch("baac"w, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[0, 0], [1, 3], [3, 3], [4, 4]], "the places are those of Perl and JS");
}

@("TextRegex: a lone surrogate is a text like any other, with its places in it")
unittest
{
    immutable wchar high = 0xD800, low = 0xDC00;
    immutable text = "ok "w ~ high ~ " ok "w ~ low ~ " end"w;
    assert(re(`end`).foundIn(text));
    assert(!re(`nope`).foundIn(text));
    size_t[2][] all;
    re(`ok`).forEachMatch(text, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[0, 2], [5, 7]], "offsets count the surrogate as one unit");
    assert(RegexSet([re(`end`), re(`x`)]).foundIn(text));
}

@("TextRegex: one expression matched from many threads at once")
unittest
{
    import std.parallelism : parallel;
    import std.range : iota;

    const one = re(`id=(\d+) \bfailed\b`);
    const set = RegexSet([re(`timeout`), re(`id=7`, true)]);
    shared size_t found, foundSet;
    foreach (i; parallel(iota(2000)))
    {
        import core.atomic : atomicOp;

        const text = i % 2 ? "x id=42 failed"w : "x id=42 passed"w;
        if (one.foundIn(text))
            atomicOp!"+="(found, 1);
        if (set.foundIn(i % 4 == 0 ? "ID=7"w : "other"w))
            atomicOp!"+="(foundSet, 1);
    }
    assert(found == 1000 && foundSet == 500);
}

@("RegexSet: a call of a group, a quoted run or a verb is not joined")
unittest
{
    const set = RegexSet([re(`(a)(?1)`), re(`(b)\g{1}`), re(`\Qa.b`), re(`(*SKIP)x`), re(`(?R)?y`), re(`(?<n>q)(?&n)`), re(`ok`), re(`fine`)]);
    assert(set._joined, "the plain ones are joined");
    assert(set._apart.length == 6, "the others are tried apart");
    assert(RegexSet([re(`\Qa.b`), re(`fine`)]).foundIn("a.b"w) && !RegexSet([re(`\Qa.b`), re(`fine`)]).foundIn("axb"w));
}

@("TextRegex: more expressions than a thread keeps, and a sink that matches another")
unittest
{
    TextRegex[] many;
    foreach (i; 0 .. 40)
    {
        import std.conv : to;

        many ~= re(("k" ~ i.to!string ~ "x").to!wstring);
    }
    foreach (round; 0 .. 3)
        foreach (i, ref one; many)
        {
            import std.conv : to;

            assert(one.foundIn(("..k" ~ i.to!string ~ "x..").to!wstring) && !one.foundIn("none"w));
        }

    // The sink matches every expression in turn, as the scratch of the one that gives matches is in use
    size_t seen;
    re(`a`).forEachMatch("aaa"w, (size_t start, size_t end) {
        foreach (ref one; many)
            assert(!one.foundIn("none"w));
        ++seen;
        return true;
    });
    assert(seen == 3);

    // The same expression inside its own sink: a scratch of its own, the outer range goes on
    const same = re(`a`);
    size_t[2][] all;
    same.forEachMatch("aaa"w, (size_t start, size_t end) {
        assert(same.foundIn("a"w));
        all ~= [start, end];
        return true;
    });
    assert(all == [[0, 1], [1, 2], [2, 3]]);
}

@("TextRegex: a runaway expression ends, as no match")
unittest
{
    import std.array : replicate;
    import std.conv : to;

    const text = "a".replicate(5000) ~ "!";
    assert(!re(`(a+)+b`).foundIn(text.to!wstring), "it gives up at the limit of the engine instead of hanging");
}

@("TextRegex: anchors and the end of a line under (?m)")
unittest
{
    assert(re(`(?m)^b$`).foundIn("a\nb\nc"w));
    assert(!re(`(?m)^b$`).foundIn("a\r\nb\r\nc"w), "\\r is no end of a line: the line is `b\\r`");
    assert(re(`(?s)a.b`).foundIn("a\nb"w));
    assert(re(`(?i)ж`).foundIn("Ж"w));
}

@("TextRegex: a text with surrogates and one without, the same expression, the same answers")
unittest
{
    immutable wchar high = 0xD83D, low = 0xDE00, lone = 0xDC00;
    const pair = "x "w ~ high ~ low ~ " end"w; // a valid pair
    const broken = "x "w ~ lone ~ " end"w;
    foreach (text; ["x end"w, pair, broken, ""w, "x "w ~ high])
    {
        assert(re(`x`).foundIn(text) == (text.length > 0), "found by the same rule on every text");
        assert(re(`end$`).foundIn(text) == (text.length > 4 && text[$ - 4 .. $] == " end"w));
    }
    size_t[2][] all;
    re(`end`).forEachMatch(pair, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[5, 8]], "after a pair of two units");
    all = null;
    re(`\x{1F600}`).forEachMatch(pair, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[2, 4]], "a pair is one character");
}

@("TextRegex: an expression that was never compiled finds nothing")
unittest
{
    assert(!TextRegex.init.foundIn("x"w));
    size_t seen;
    TextRegex.init.forEachMatch("x"w, (size_t start, size_t end) { ++seen; return true; });
    assert(seen == 0);
}

@("TextRegex: a thread that ends frees its scratch, the next one makes its own")
unittest
{
    import core.thread : Thread;

    const one = re(`b+`);
    shared size_t found;
    foreach (_; 0 .. 20)
    {
        auto thread = new Thread({
            import core.atomic : atomicOp;

            if (one.foundIn("abbc"w))
                atomicOp!"+="(found, 1);
        });
        thread.start();
        thread.join();
    }
    assert(found == 20);
}
