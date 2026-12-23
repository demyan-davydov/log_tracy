//! Regular expressions over UTF-16 texts: the one module that uses the regex
//! engine (PCRE2 through the `pcre2` package of DUB, its 16-bit library with
//! the JIT). The rest of the code sees TextRegex (one expression) and RegexSet
//! (any of several), so the engine can be replaced here alone
//! (docs/experiments/2026-11-25-pcre2-d.md, docs/experiments/2026-11-10-regex-matcher-cache.md).
//! The meaning of an expression is PCRE2's with these settings: UTF mode,
//! `\d \w \s \b` by the properties of Unicode (UCP: a letter of any script is of a
//! word), `.` any character but `\n`, `$` only at the very end of a text (a line
//! under `(?m)`), case by simple case folding of Unicode. `TextRegex.of` writes an
//! expression of the portable dialect (`utils/portable_regex`) in this syntax; it is
//! compiled the same way.
//! A text that is not UTF-16 (a lone surrogate: a text cut, a log that is not
//! what it says) is matched as if each lone surrogate were U+FFFD: of the same
//! length, places in it hold.
module utils.text_regex;

import pcre2 : CompileError, Flags, getErrorMessage, MatchData, MatchStatus, Regex;
import utils.portable_regex : GroupKind, Node, NodeKind, PortableRegex, RegexFlags, Shorthand;
import utils.text_search : TextPattern;

//! A regular expression the library refused: not valid, or too large for it; its message says why
class RegexError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! A compiled expression: by the JIT where the library has it, and by the interpreter for the
//! texts the stack of the JIT is too small for. The binding gives the JIT 1 MB, and a group
//! repeated by the character (`(.)*x`, `"(?:\\.|[^"])*"`) takes it all at some 40 thousand units:
//! the interpreter keeps its frames on the heap and goes on (`Limits.heap`)
private struct Compiled
{
    Regex regex;
    Regex interpreted; // only if `regex` runs by the JIT
}

//! What a group of an expression took of a text, in UTF-16 units
struct Capture
{
    bool found; //!< false: the expression didn't match, or the group took no part in the match
    size_t start;
    size_t end;
}

//! @brief One regular expression, compiled once for many texts.
//! Matching only reads it: one may be used from many threads at once, its
//! copies too (they share the compiled expression). A plain value: the compiled expression
//! is immutable and the GC frees it, so a `TextRegex` is mutable, const or immutable with no
//! cast (`immutable re = TextRegex(...)`).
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

    //! @return `re` translated into the engine's syntax and compiled, its
    //!   meaning that of the portable dialect
    static TextRegex of(in PortableRegex re)
    {
        import std.array : appender;

        auto text = appender!(wchar[]);
        translate(re.root, re.flags, text);
        return TextRegex(text[], re.flags.ignoreCase);
    }

    //! @returns the expression that finds `text` as it is, every character standing for itself
    //! @throws RegexError if the engine doesn't compile it: a text longer than some 30 thousand units
    static TextRegex literal(const(wchar)[] text, bool ignoreCase)
    {
        return TextRegex(escaped(text), ignoreCase);
    }

    //! @return true if the expression matches somewhere in `text`
    bool foundIn(const(wchar)[] text) const
    {
        return found(_compiled, text);
    }

    //! @return what group `group` (0: the whole match) took of the first
    //!   match in `text`
    Capture capture(const(wchar)[] text, size_t group) const
    {
        if (!_compiled.regex.valid)
            return Capture.init;
        auto scratch = Scratch.take();
        if (matched(scratch, _compiled, text) != MatchStatus.match || group > uint.max)
            return Capture.init;
        const taken = scratch.data.group(cast(uint) group); // a group out of the match, or one that took no part: not participated
        return taken.participated ? Capture(true, taken.begin, taken.end) : Capture.init;
    }

    //! @brief Calls `sink(start, end)` for each match in `text`, in order and
    //! not overlapping, empty ones too, until it returns false.
    void forEachMatch(const(wchar)[] text, scope bool delegate(size_t start, size_t end) sink) const
    {
        if (!_compiled.regex.valid)
            return;
        auto scratch = Scratch.take();
        size_t given; // the matches given to the sink
        // A lone surrogate is read as U+FFFD: of the same length, the offsets are those of `text`
        auto matches = scratch.data.matchesLossy(_compiled.regex, text);
        for (; !matches.empty; matches.popFront())
        {
            const one = matches.front;
            ++given;
            if (!sink(one.begin, one.end))
                return;
        }
        if (matches.status != MatchStatus.jitStackLimit || !_compiled.interpreted.valid)
            return;
        // the stack of the JIT ran out: the interpreter gives the same matches, the ones given skipped
        size_t seen;
        for (auto again = scratch.data.matchesLossy(_compiled.interpreted, text); !again.empty; again.popFront())
        {
            if (seen++ < given)
                continue;
            const one = again.front;
            if (!sink(one.begin, one.end))
                return;
        }
    }
}

//! A value this long or shorter is matched by units (`ByUnits`) where the text allows: a call of the
//! engine costs more than the compares on a short field (an AppId), while on a longer value the
//! engine finds faster; both cost the same at some 20 units in any case, 32 in its case
//! (docs/experiments/2026-11-29-joined-text-chips.md)
private enum byUnitsUpTo = 16;

//! @brief A text to find as it is, in its case or in any, matched by code units without a call of
//! the engine, as the engine matches it (proved by a test over every unit of the BMP). It takes in
//! its case a text with no surrogate and no U+FFFD (the engine reads a lone surrogate of a value as
//! U+FFFD), in any case an ASCII text: by simple case folding of Unicode the one letters beyond
//! ASCII that fold to ASCII ones are `ſ` (an `s`) and the Kelvin sign `K` (a `k`)
private struct ByUnits
{
    private immutable(wchar)[] _text; // lowered in any case
    private bool _ignoreCase;

    //! @return true if `text` is matched by units as the engine matches it
    static bool fits(const(wchar)[] text, bool ignoreCase) pure nothrow @nogc
    {
        foreach (unit; text)
            if (ignoreCase ? unit >= 0x80 : (unit >= 0xD800 && unit <= 0xDFFF) || unit == 0xFFFD)
                return false;
        return true;
    }

    this(const(wchar)[] text, bool ignoreCase) pure
    {
        assert(fits(text, ignoreCase));
        _ignoreCase = ignoreCase;
        if (!ignoreCase)
        {
            _text = text.idup;
            return;
        }
        auto lowered = new wchar[text.length];
        foreach (i, unit; text)
            lowered[i] = folded(unit);
        _text = cast(immutable) lowered;
    }

    //! @return true if the text is in `value`; an empty text is in any
    bool foundIn(const(wchar)[] value) const pure nothrow @nogc
    {
        return _ignoreCase ? find!true(value) : find!false(value);
    }

    private bool find(bool fold)(const(wchar)[] value) const pure nothrow @nogc
    {
        if (_text.length == 0)
            return true;
        if (value.length < _text.length)
            return false;
        const first = _text[0];
        outer: foreach (i; 0 .. value.length - _text.length + 1)
        {
            if ((fold ? folded(value[i]) : value[i]) != first)
                continue;
            foreach (j; 1 .. _text.length)
                if ((fold ? folded(value[i + j]) : value[i + j]) != _text[j])
                    continue outer;
            return true;
        }
        return false;
    }

    //! @returns the ASCII unit `unit` folds to, lowered; 0xFFFF, no ASCII unit, for the others
    private static wchar folded(wchar unit) pure nothrow @nogc
    {
        if (unit < 0x80)
            return unit >= 'A' && unit <= 'Z' ? cast(wchar)(unit + ('a' - 'A')) : unit;
        if (unit == 0x017F) // ſ
            return 's';
        if (unit == 0x212A) // the Kelvin sign
            return 'k';
        return 0xFFFF;
    }
}

//! @brief A text to find as it is, in its case or in any: a literal of the engine, so it folds
//! letters as the expressions do (`ſ` is an `s`). A short value is matched by units (`ByUnits`) where
//! the text allows, with the same answers. A text longer than the engine compiles (some 30 thousand
//! units) is looked for by code units (`utils/text_search`), which folds a few letters otherwise
//! (`ſ` is no `s`, `İ` is an `i`). Matching only reads it, from many threads at once too.
//! A plain value, as `TextRegex` is: mutable, const or immutable with no cast.
struct PlainText
{
    private TextRegex _literal; // unless _isLong
    private TextPattern _long;
    private bool _isLong;
    private ByUnits _byUnits; // for a value up to `byUnitsUpTo`, if _hasByUnits
    private bool _hasByUnits;

    this(const(wchar)[] text, bool ignoreCase)
    {
        _hasByUnits = ByUnits.fits(text, ignoreCase);
        if (_hasByUnits)
            _byUnits = ByUnits(text, ignoreCase);
        const pattern = escaped(text);
        CompileError error;
        auto compiled = tryCompile(pattern, ignoreCase, error);
        if (compiled.regex.valid)
        {
            _literal._compiled = compiled;
            _literal._pattern = pattern;
            _literal._ignoreCase = ignoreCase;
        }
        else
        {
            // every character of a literal is escaped: its one way to fail is its length
            assert(error.code == patternTooLarge, "a literal that is not valid");
            _long = TextPattern(text, ignoreCase);
            _isLong = true;
        }
    }

    //! @return true if the text is in `value`; an empty text is in any
    bool foundIn(const(wchar)[] value) const
    {
        if (_hasByUnits && value.length <= byUnitsUpTo)
            return _byUnits.foundIn(value);
        return _isLong ? _long.foundIn(value) : _literal.foundIn(value);
    }

    //! @brief Calls `sink(start, end)` for each place of the text in `value`, in order and not
    //! overlapping, until it returns false. An empty text gives empty places, as an expression does
    void forEachMatch(const(wchar)[] value, scope bool delegate(size_t start, size_t end) sink) const
    {
        if (!_isLong)
            return _literal.forEachMatch(value, sink);
        size_t end; // a long text is never empty
        for (ptrdiff_t at = _long.find(value, 0, end); at >= 0; at = _long.find(value, end, end))
            if (!sink(at, end))
                return;
    }

    //! @return true for an empty text: found anywhere, with only empty places
    bool isEmpty() const pure nothrow @nogc
    {
        return _isLong ? false : _literal._pattern.length == 0;
    }

    //! @returns the literal, to join in a `RegexSet`; null for a text too long for the engine
    const(TextRegex)* literal() const return
    {
        return _isLong ? null : &_literal;
    }
}

//! @brief Tells whether any of several expressions matches a text, in few passes:
//! they are joined into alternations, each with its own case; the ones that can't
//! be joined (inline flags, back-references, a join that doesn't compile) are tried
//! apart. A join is one pass, but the JIT of PCRE2 finds where a match may start
//! fast only while the first places of the join hold few units, and a word alone
//! always does: three words in any case of other letters hold 6 at every place,
//! and their join was 1.5 times slower than the words by turns. So the words go in
//! groups that keep that start (`startsFast`), at most `mostGroups` of them, and the
//! expressions of no known start are joined among themselves (docs/experiments/2026-11-29-regex-join-start.md).
//! The groups change only the time: the answers are those of the expressions by turns.
//! Matching only reads it: one may be used from many threads at once, its copies too.
//! It keeps the compiled expressions immutable, so its copies, of a const or an immutable set too,
//! share them with no cast: a copy is a copy of three slices.
struct RegexSet
{
    // Expressions joined into one, and they themselves: for a text the join gives up on
    private static struct Join
    {
        Compiled compiled;
        immutable(TextRegex)[] members;
    }

    private immutable(Join)[] _joins; // the groups of joined expressions
    private immutable(TextRegex)[] _alone; // the expressions of a group of their own
    private immutable(TextRegex)[] _apart; // ones that can't be joined, tried one by one

    //! @param all - the expressions; none: the set matches nothing
    this(const(TextRegex)[] all)
    {
        immutable(TextRegex)[] joinable;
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
        // The first group that keeps its fast start with it, or a new one
        static struct Group
        {
            wchar[][] start;
            immutable(TextRegex)[] members;
        }

        Group[] groups;
        immutable(TextRegex)[] unknown; // of no known start: alone or joined, a pass by the first unit
        foreach (ref one; joinable)
        {
            auto start = startUnits(one._pattern, one._ignoreCase);
            if (!startsFast(start))
            {
                unknown ~= one;
                continue;
            }
            bool placed;
            foreach (ref group; groups)
            {
                auto both = unitsOfBoth(group.start, start);
                if (startsFast(both))
                {
                    group.start = both;
                    group.members ~= one;
                    placed = true;
                    break;
                }
            }
            if (!placed)
                groups ~= Group(start, [one]);
        }
        if (groups.length > mostGroups)
        {
            // many words of other letters: one pass that stops at each of their first letters costs
            // less than a pass of each group
            immutable(TextRegex)[] words;
            foreach (ref group; groups)
                words ~= group.members;
            groups = [Group(null, words)];
        }
        if (unknown.length)
            groups ~= Group(null, unknown);
        foreach (ref group; groups)
        {
            if (group.members.length == 1)
            {
                _alone ~= group.members[0];
                continue;
            }
            try
                _joins ~= immutable(Join)(compile(joined(group.members), false), group.members);
            catch (RegexError) // e.g. a group name used twice
                _apart ~= group.members;
        }
    }

    //! @returns the alternation of `members`: an inline flag holds to the end of its group, each sets its case
    private static immutable(wchar)[] joined(const(TextRegex)[] members)
    {
        import std.array : appender;

        auto text = appender!(wchar[]);
        foreach (i, ref one; members)
        {
            if (i > 0)
                text ~= "|";
            text ~= one._ignoreCase ? "(?:(?i)"w : "(?:(?-i)"w;
            text ~= one._pattern;
            text ~= ")";
        }
        return text[].idup;
    }

    //! @return true if any of the expressions matches somewhere in `text`
    bool foundIn(const(wchar)[] text) const
    {
        foreach (ref join; _joins)
        {
            const status = search(join.compiled, text);
            if (status == MatchStatus.match)
                return true;
            if (status == MatchStatus.noMatch)
                continue;
            // An expression ran out of the limits: the others may still be there
            foreach (ref one; join.members)
                if (one.foundIn(text))
                    return true;
        }
        foreach (ref one; _alone)
            if (one.foundIn(text))
                return true;
        foreach (ref one; _apart)
            if (one.foundIn(text))
                return true;
        return false;
    }
}

//! @brief Writes `node` in the syntax of PCRE2. The meaning of the dialect is spelled
//! out where the engine's own differs (`^ $` under `m`: the ends of lines are `\n` only,
//! and a `^` after a last `\n` is a place). The shorthands and `\b` are the engine's own,
//! of Unicode.
private void translate(Out)(const ref Node node, RegexFlags flags, ref Out text)
{
    final switch (node.kind)
    {
    case NodeKind.empty:
        break;
    case NodeKind.literal:
        writeChar(node.ch, text);
        break;
    case NodeKind.any:
        // `\p{Any}`, not `[\s\S]`: with UCP that class is a fifth slower
        text ~= flags.dotAll ? `\p{Any}`w : `[^\n]`w;
        break;
    case NodeKind.charClass:
        writeClass(node, text);
        break;
    case NodeKind.textStart:
        text ~= flags.multiline ? `(?:^|(?<=\n))`w : `^`w;
        break;
    case NodeKind.textEnd:
        text ~= flags.multiline ? `(?:$|(?=\n))`w : `$`w;
        break;
    case NodeKind.wordBoundary:
        text ~= `\b`w;
        break;
    case NodeKind.notWordBoundary:
        text ~= `\B`w;
        break;
    case NodeKind.group:
        final switch (node.group)
        {
        case GroupKind.capturing:
            text ~= "("; // named or not: the dialect resolves names to numbers
            break;
        case GroupKind.nonCapturing:
            text ~= "(?:";
            break;
        case GroupKind.lookahead:
            text ~= "(?=";
            break;
        case GroupKind.negativeLookahead:
            text ~= "(?!";
            break;
        }
        translate(node.children[0], flags, text);
        text ~= ")";
        break;
    case NodeKind.alternation:
        foreach (i, ref branch; node.children)
        {
            if (i > 0)
                text ~= "|";
            translate(branch, flags, text);
        }
        break;
    case NodeKind.sequence:
        foreach (ref item; node.children)
            translate(item, flags, text);
        break;
    case NodeKind.repeat:
        writeRepeat(node, flags, text);
        break;
    }
}

private void writeRepeat(Out)(const ref Node node, RegexFlags flags, ref Out text)
{
    import std.conv : to;

    const child = &node.children[0];
    // The parser puts a quantifier on an atom only: it needs no group
    assert(child.kind == NodeKind.literal || child.kind == NodeKind.any
        || child.kind == NodeKind.charClass || child.kind == NodeKind.group);
    translate(*child, flags, text);
    if (node.min == 0 && node.max == Node.unbounded)
        text ~= "*";
    else if (node.min == 1 && node.max == Node.unbounded)
        text ~= "+";
    else if (node.min == 0 && node.max == 1)
        text ~= "?";
    else
    {
        text ~= "{";
        text ~= node.min.to!wstring;
        if (node.max != node.min)
        {
            text ~= ",";
            if (node.max != Node.unbounded)
                text ~= node.max.to!wstring;
        }
        text ~= "}";
    }
    if (node.lazy_)
        text ~= "?";
}

//! Writes a class; one shorthand alone bare (`[^\w]` as `\W`): the engine runs a class of
//! one shorthand up to 1.5 times slower (docs/experiments/2026-11-25-pcre2-d.md)
private void writeClass(Out)(const ref Node node, ref Out text)
{
    if (node.items.length == 0 && node.shorthands.length == 1)
    {
        const one = node.shorthands[0];
        text ~= written(node.negated ? opposite(one) : one);
        return;
    }
    text ~= node.negated ? "[^" : "[";
    foreach (item; node.items)
    {
        writeChar(item.first, text, true);
        if (item.last != item.first)
        {
            text ~= "-";
            writeChar(item.last, text, true);
        }
    }
    foreach (one; node.shorthands)
        text ~= written(one);
    text ~= "]";
}

//! @returns `shorthand` in the syntax of PCRE2
private wstring written(Shorthand shorthand) pure nothrow @nogc
{
    final switch (shorthand)
    {
    case Shorthand.digit:
        return `\d`;
    case Shorthand.notDigit:
        return `\D`;
    case Shorthand.word:
        return `\w`;
    case Shorthand.notWord:
        return `\W`;
    case Shorthand.space:
        return `\s`;
    case Shorthand.notSpace:
        return `\S`;
    }
}

//! @returns the shorthand of the characters `shorthand` hasn't
private Shorthand opposite(Shorthand shorthand) pure nothrow @nogc
{
    final switch (shorthand)
    {
    case Shorthand.digit:
        return Shorthand.notDigit;
    case Shorthand.notDigit:
        return Shorthand.digit;
    case Shorthand.word:
        return Shorthand.notWord;
    case Shorthand.notWord:
        return Shorthand.word;
    case Shorthand.space:
        return Shorthand.notSpace;
    case Shorthand.notSpace:
        return Shorthand.space;
    }
}

//! Writes a character to stand for itself, in a class (`inClass`) or outside
private void writeChar(Out)(dchar c, ref Out text, bool inClass = false)
{
    import std.algorithm : canFind;

    // The characters special to PCRE2 there (a `\` before any other non-alphanumeric one is the one itself)
    const special = inClass ? `\]^-[&~|`d : `\^$.|?*+()[]{}`d;
    if (special.canFind(c))
    {
        text ~= `\`;
        text ~= cast(wchar) c;
    }
    else
        writePlain(c, text);
}

//! Writes a character no special one of the engine: a control one by its code
private void writePlain(Out)(dchar c, ref Out text)
{
    import std.format : format;
    import std.utf : encode;

    if (c < ' ' || c == 0x7f)
    {
        text ~= format!"\\x%02X"w(cast(uint) c);
        return;
    }
    wchar[2] units;
    const length = encode(units, c);
    text ~= units[0 .. length];
}

//! @throws RegexError if `pattern` is not valid
private Compiled compile(immutable(wchar)[] pattern, bool ignoreCase)
{
    import std.conv : to;

    CompileError error;
    auto compiled = tryCompile(pattern, ignoreCase, error);
    if (!compiled.regex.valid)
    {
        char[256] buffer;
        throw new RegexError(getErrorMessage(error.code, buffer[]).idup ~ " at " ~ error.offset.to!string);
    }
    return compiled;
}

//! PCRE2_ERROR_PATTERN_TOO_LARGE: the one way a literal fails to compile
private enum patternTooLarge = 120;

//! @returns `pattern` compiled, its `regex` not valid if it isn't, and why in `error`
private Compiled tryCompile(const(wchar)[] pattern, bool ignoreCase, out CompileError error)
{
    // `$` is the very end of a text, not before a last `\n`; UCP: `\w` takes the letters of any
    // script
    const flags = Flags.utf | Flags.ucp | Flags.dollarEndOnly | (ignoreCase ? Flags.caseless : Flags.none);
    Compiled compiled = {regex: Regex.compile(pattern, flags, error)};
    if (compiled.regex.valid && compiled.regex.jitEnabled)
    {
        CompileError none; // it compiled once: it does again
        compiled.interpreted = Regex.compile(pattern, flags | Flags.noJit, none);
    }
    return compiled;
}

//! @returns `text` as an expression that finds it as it is: every special character escaped
private immutable(wchar)[] escaped(const(wchar)[] text) pure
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
    return cast(immutable) pattern;
}

//! @return true if the expression matches somewhere in `text`. An expression
//!   that runs out of its limits (a runaway one, `Limits` of the binding) matches nothing.
//!   A lone surrogate is read as U+FFFD (a text cut, a log that is not what it says); a text
//!   with no surrogate at all is not checked by the engine (`matchLossy` of the binding)
private bool found(ref const Compiled compiled, const(wchar)[] text)
{
    if (!compiled.regex.valid) // a TextRegex that was never compiled finds nothing
        return false;
    return search(compiled, text) == MatchStatus.match;
}

//! @return how the search of `compiled` (a valid one) in `text` ended
private MatchStatus search(ref const Compiled compiled, const(wchar)[] text)
{
    auto scratch = Scratch.take();
    return matched(scratch, compiled, text);
}

//! @return how the first match in `text` ended, its groups in `scratch`: by the interpreter
//!   if the stack of the JIT ran out
private MatchStatus matched(ref Scratch scratch, ref const Compiled compiled, const(wchar)[] text)
{
    const status = scratch.data.matchLossy(compiled.regex, text);
    if (status == MatchStatus.jitStackLimit && compiled.interpreted.valid)
        return scratch.data.matchLossy(compiled.interpreted, text);
    return status;
}

// The scratch of matching (`MatchData`) is of one thread and fits any expression (the binding
// applies the limits of the expression at each call and grows the groups): a thread makes one at
// its first match and frees it when it ends. A call made while the scratch of the thread is in use
// (a `sink` of `forEachMatch` that matches again) gets one made for that call alone: the range of
// the outer call reads the groups of the scratch
private MatchData* threadScratch; // of the thread
private bool threadScratchBusy; // of the thread
version (unittest) private shared size_t scratchesMade, scratchesFreed; // of all the threads, for the tests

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

    //! @returns the scratch of the thread, or one of its own while that is in use
    static Scratch take() @trusted
    {
        Scratch scratch;
        if (!threadScratchBusy)
        {
            if (threadScratch is null)
                threadScratch = make();
            threadScratchBusy = true;
            scratch.shared_ = true;
            scratch.data = threadScratch;
        }
        else
            scratch.data = make();
        return scratch;
    }

    ~this() @trusted
    {
        if (shared_)
            threadScratchBusy = false;
        else if (data !is null) // null: make() threw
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
    version (unittest)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(scratchesMade, 1);
    }
    return place;
}

private void dispose(MatchData* data) @trusted
{
    import core.stdc.stdlib : free;

    destroy(*data);
    free(data);
    version (unittest)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(scratchesFreed, 1);
    }
}

//! @return false if `pattern` changes its flags inline (they would hold for
//!   the expressions after it), refers to its groups by number (a condition too) or by name of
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
            // flags, the calls of groups: (?1) (?-1) (?+1) (?R) (?&n) (?P>n) (?P=n), and a condition
            // on a group by its number, (?(1)...); by a relative one, (?(-1)...), it holds in a join
            if (flag == 'i' || flag == 'm' || flag == 's' || flag == 'x' || flag == '-' || flag == 'J'
                || flag == 'n' || flag == 'U' || flag == '^' || flag == '+' || flag == 'R' || flag == '&'
                || (flag >= '0' && flag <= '9')
                || (flag == '(' && i + 3 < pattern.length && pattern[i + 3] >= '0' && pattern[i + 3] <= '9')
                || (flag == 'P' && i + 3 < pattern.length && (pattern[i + 3] == '=' || pattern[i + 3] == '>')))
                return false;
        }
    }
    return true;
}

//! The most groups of words a `RegexSet` tries by turns; with more it joins them all: three
//! passes of groups cost as much as one pass by the first unit, or more
//! (docs/experiments/2026-11-29-regex-join-start.md)
private enum mostGroups = 2;

//! The most places of the start of an expression the JIT of PCRE2 looks at (MAX_N_CHARS of
//! pcre2_jit_compile.c, 10.49)
private enum startPlaces = 12;

//! @returns the units each first place of `pattern` may hold, as the JIT of PCRE2 sees them where
//!   it is plain to tell: the characters that stand for themselves from the start (past the ones of
//!   no width there, `^ \b \B \A`) up to anything else, in any case each with its other cases;
//!   empty if the start is not known so (an alternation at the top, a class first). A wrong guess
//!   costs only time: the groups of `RegexSet` change no answer
private wchar[][] startUnits(const(wchar)[] pattern, bool ignoreCase) pure
{
    if (alternatesAtTop(pattern))
        return null;
    size_t i;
    while (i < pattern.length)
    {
        if (pattern[i] == '^')
            ++i;
        else if (pattern[i] == '\\' && i + 1 < pattern.length
            && (pattern[i + 1] == 'b' || pattern[i + 1] == 'B' || pattern[i + 1] == 'A'))
            i += 2;
        else
            break;
    }
    wchar[][] places;
    while (i < pattern.length && places.length < startPlaces)
    {
        wchar unit = pattern[i];
        size_t next = i + 1;
        if (unit == '\\')
        {
            if (next == pattern.length)
                break;
            unit = pattern[next++];
            const letterOrDigit = (unit >= '0' && unit <= '9') || (unit >= 'a' && unit <= 'z')
                || (unit >= 'A' && unit <= 'Z');
            if (letterOrDigit)
                break; // a class, a character by its code, an assertion
        }
        else if (unit == '^' || unit == '$' || unit == '.' || unit == '[' || unit == '(' || unit == ')'
            || unit == '|' || unit == '?' || unit == '*' || unit == '+' || unit == '{')
            break;
        if (unit >= 0xD800 && unit <= 0xDFFF)
            break; // a character of two units
        const after = next < pattern.length ? pattern[next] : wchar.init;
        if (after == '?' || after == '*' || after == '{')
            break; // it may be absent
        places ~= casesOf(unit, ignoreCase);
        if (after == '+')
            break; // the places after it are not known
        i = next;
    }
    return places;
}

//! @return true if `pattern` is an alternation at its top: `|` out of every group and class
private bool alternatesAtTop(const(wchar)[] pattern) pure nothrow @nogc
{
    size_t depth;
    for (size_t i = 0; i < pattern.length; ++i)
    {
        const unit = pattern[i];
        if (unit == '\\')
            ++i;
        else if (unit == '[')
        {
            // `]` first in a class (after `^` too) is one of its characters
            ++i;
            if (i < pattern.length && pattern[i] == '^')
                ++i;
            if (i < pattern.length && pattern[i] == ']')
                ++i;
            for (; i < pattern.length && pattern[i] != ']'; ++i)
                if (pattern[i] == '\\')
                    ++i;
        }
        else if (unit == '(')
            ++depth;
        else if (unit == ')' && depth > 0)
            --depth;
        else if (unit == '|' && depth == 0)
            return true;
    }
    return false;
}

//! @returns `unit` and, in any case, its other cases by simple case folding (the ones of the BMP)
private wchar[] casesOf(wchar unit, bool ignoreCase) pure
{
    import std.algorithm : canFind;
    import std.uni : toLower, toUpper;

    wchar[] all = [unit];
    if (!ignoreCase)
        return all;
    void add(dchar other)
    {
        if (other <= 0xFFFF && !all.canFind(other))
            all ~= cast(wchar) other;
    }

    const folded = toLower(toUpper(unit));
    add(folded);
    add(toUpper(folded));
    // the cases not of the upper and the lower ones
    if (folded == 'k')
        add(0x212A); // the Kelvin sign
    else if (folded == 's')
        add(0x017F); // ſ
    else if (folded == 'σ')
        add('ς');
    return all;
}

//! @returns the start of a join of two: the places both have, each with the units of both
private wchar[][] unitsOfBoth(const(wchar[])[] first, const(wchar[])[] second) pure
{
    import std.algorithm : canFind, min;

    auto both = new wchar[][min(first.length, second.length)];
    foreach (i, ref units; both)
    {
        units = first[i].dup;
        foreach (unit; second[i])
            if (!units.canFind(unit))
                units ~= unit;
    }
    return both;
}

//! @return true if the JIT of PCRE2 finds where a match may start with these first places without
//!   a pass by the first unit (`fast_forward_first_n_chars` of pcre2_jit_compile.c, 10.49): a place
//!   of at most 2 units (by SIMD), or 4 places in a row of at most 5 each (MAX_DIFF_CHARS: a table
//!   of skips). Without them every unit that may start a match stops the pass
private bool startsFast(const(wchar[])[] places) pure nothrow @nogc
{
    size_t run;
    foreach (units; places)
    {
        if (units.length <= 2)
            return true;
        run = units.length <= 5 ? run + 1 : 0;
        if (run >= 4)
            return true;
    }
    return false;
}

version (unittest)
{
    private TextRegex re(wstring pattern, bool ignoreCase = false)
    {
        return TextRegex(pattern, ignoreCase);
    }

    private TextRegex portable(string pattern, string flags = "")
    {
        const parsed = PortableRegex.parse(pattern, flags);
        return TextRegex.of(parsed);
    }
}

@("TextRegex.of: the meaning of the portable dialect")
unittest
{
    import std.format : format;

    static struct Case
    {
        string pattern, flags;
        wstring text;
        bool found;
    }

    const cases = [
        Case(`abc`, ``, "xabcx", true), Case(`abc`, ``, "ABC", false), Case(`abc`, `i`, "xABCx", true),
        Case(`ошибка`, `i`, "ОШИБКА", true), Case(`[а-я]+`, `i`, "Я", true),
        // \d \w \s \b by the properties of Unicode, as in the expressions of the window
        Case(`\d`, ``, "٣", true), Case(`\d+`, ``, "x42", true), Case(`\D`, ``, "٣", false),
        Case(`\d`, ``, "²", false), Case(`\w`, ``, "²", true), // a number, not a decimal digit
        Case(`\w`, ``, "ж", true), Case(`\W`, ``, "ж", false), Case(`\w`, ``, "_", true),
        Case(`\w`, ``, "\u0301", true), Case(`\w`, ``, ".", false), // a combining mark is of a word
        Case(`\ba`, ``, "жa", false), Case(`\ba`, ``, " a", true), Case(`\ba`, ``, "ba", false),
        Case(`a\b`, ``, "a ", true), Case(`a\B`, ``, "ab", true), Case(`a\B`, ``, "a.", false),
        Case(`\Ba`, ``, "жa", true),
        Case(`[\d]`, ``, "٣", true), Case(`[^\d]`, ``, "٣", false), Case(`[x\D]`, ``, "1", false),
        Case(`[x\D]`, ``, "ж", true), Case(`[^\W]`, ``, "ж", true), Case(`[^\W]`, ``, ".", false),
        Case(`[^x\D]`, ``, "٣", true), Case(`[^x\D]`, ``, "x", false), Case(`[a-c\d]+z`, ``, "b٣z", true),
        Case(`\s`, ``, "\t", true), Case(`[\S]`, ``, " ", false),
        // . is any character but \n; s takes \n too
        Case(`a.b`, ``, "a\rb", true), Case(`a.b`, ``, "a\nb", false), Case(`a.b`, `s`, "a\nb", true),
        Case(`a.b`, `s`, "a😀b", true), // a pair of surrogates is one character
        // ^ $ are the ends of the text; m: of a line
        Case(`^b`, ``, "a\nb", false), Case(`^b`, `m`, "a\nb", true), Case(`a$`, ``, "a\n", false),
        Case(`a$`, `m`, "a\nb", true), Case(`^a$`, ``, "a", true), Case(`a$`, `m`, "a\rb", false),
        // the rest of the constructs
        Case(`a{2,3}`, ``, "a", false), Case(`a{2,3}`, ``, "aa", true), Case(`(?:ab)+c`, ``, "ababc", true),
        Case(`ab+`, ``, "abb", true), Case(`x(?=1)`, ``, "x2x1", true), Case(`x(?!1)`, ``, "x1", false),
        Case(`cat|dog`, ``, "hotdog", true), Case(`(?<n>a)(?P<m>b)`, ``, "ab", true),
        Case(`\.\*\(\)\[\]\{\}\|\^\$\\\/\-`, ``, `.*()[]{}|^$\/-`, true),
        Case(`[\]\-\^\\]+`, ``, `]-^\`, true), Case(`[-a]`, ``, "-", true), Case(`\x41\t`, ``, "A\t", true),
        Case(`[&|~]`, ``, "~", true), Case(``, ``, "", true), Case(`a|`, ``, "b", true),
        // \s: the separators of Unicode and the controls of white space
        Case(`\s`, ``, "\u00A0", true), Case(`\S`, ``, "\u00A0", false), Case(`[\s]`, ``, "\u2003", true),
        Case(`\s`, ``, "\u0085", true), Case(`\s`, ``, "\u180E", true), Case(`\s`, ``, "\u200B", false),
        Case(`\s`, ``, "\x0B", true), Case(`[^\S]`, ``, "\f", true), Case(`[x\S]`, ``, " ", false),
        // \b, ^ and $ whatever the text around
        Case(`\bab\b`, ``, "x ab y", true), Case(`\bab\b`, ``, "xab", false), Case(`x\B`, ``, "x_", true),
        Case(`\b_`, ``, "a _", true), Case(`\b_`, ``, "a_", false), Case(`a\b`, ``, "a\rb", true),
        Case(`^b$`, `m`, "a\nb\nc", true), Case(`^b`, `m`, "a\rb", false), Case(`^b`, ``, "a\nb", false),
        Case(`a$`, ``, "a\nb", false), Case(`\bok$`, `m`, "ok\nno", true), Case(`\bok$`, `m`, "ok\rno", false),
    ];
    foreach (c; cases)
        assert(portable(c.pattern, c.flags).foundIn(c.text) == c.found,
            format!"`%s` /%s on \"%s\": expected %s"(c.pattern, c.flags, c.text, c.found));
}

@("TextRegex.capture: a group by number, where it is in the text, or not taken")
unittest
{
    const re = portable(`(\w+)=(\d*)(x)?`);
    assert(re.capture("key=42"w, 0) == Capture(true, 0, 6));
    assert(re.capture("a key=42"w, 1) == Capture(true, 2, 5));
    assert(re.capture("key=42"w, 2) == Capture(true, 4, 6));
    assert(re.capture("key="w, 2) == Capture(true, 4, 4), "an empty group is found");
    assert(!re.capture("key=42"w, 3).found, "a group out of the match is not found");
    assert(re.capture("key=1x"w, 3) == Capture(true, 5, 6));
    assert(!re.capture("nothing"w, 0).found, "no match, nothing found");
    assert(re.capture("ж=٣"w, 1) == Capture(true, 0, 1), "a letter and a digit of any script");
    assert(re.capture("ж=٣"w, 2) == Capture(true, 2, 3));
}

@("TextRegex.capture: greedy and lazy quantifiers take as much or as little as they may")
unittest
{
    assert(portable(`a+?`).capture("aaaa"w, 0) == Capture(true, 0, 1));
    assert(portable(`a{2}`).capture("aaaa"w, 0) == Capture(true, 0, 2));
    assert(portable(`a{2,}`).capture("aaaa"w, 0) == Capture(true, 0, 4));
    assert(portable(`a{2,}?`).capture("aaaa"w, 0) == Capture(true, 0, 2));
    assert(portable(`a{1,3}?`).capture("aaaa"w, 0) == Capture(true, 0, 1));
    assert(portable(`a{1,3}`).capture("aaaa"w, 0) == Capture(true, 0, 3));
    assert(portable(`a??`).capture("aaaa"w, 0) == Capture(true, 0, 0));
    assert(portable(`(?:ab)*?c`).capture("ababc"w, 0) == Capture(true, 0, 5));
}

@("TextRegex.capture: a group the expression doesn't have is not found")
unittest
{
    assert(!portable(`(a)`).capture("a"w, 2).found);
}

@("TextRegex.capture: a named group by the number the expression gives its name")
unittest
{
    const parsed = PortableRegex.parse(`(?<key>[a-z]+):(?P<code>\d+)`);
    const re = TextRegex.of(parsed);
    assert(re.capture("id:404"w, parsed.groupNumber("code").get) == Capture(true, 3, 6));
    assert(re.capture("id:404"w, parsed.groupNumber("key").get) == Capture(true, 0, 2));
}

@("RegexSet: expressions of the portable dialect are joined like the others")
unittest
{
    const set = RegexSet([portable(`\bok\b`), portable(`fail`, `i`), portable(`^(a)$`, `m`)]);
    assert(set._apart.length == 0, "translated expressions can be joined");
    assert(set.foundIn("is ok"w));
    assert(!set.foundIn("okay"w));
    assert(set.foundIn("FAIL"w));
    assert(set.foundIn("x\na"w));
    assert(!set.foundIn("ba"w));
}

@("RegexSet: translated expressions are tried as one, each with its case and lines")
unittest
{
    import std.conv : to;

    const set = RegexSet([portable(`\bok\b`), portable(`fail`, `i`), portable(`^a$`, `m`), re(`^z`)]);
    assert(set._apart.length == 0, "the expression of the window with the translated ones");
    foreach (text; ["is ok"w, "okay"w, "жok"w, "FAIL"w, "x\na"w, "x\ra"w, "ba"w, "x\nz"w, "z"w, "a\nb"w])
    {
        bool any = false;
        foreach (one; [portable(`\bok\b`), portable(`fail`, `i`), portable(`^a$`, `m`), re(`^z`)])
            any = any || one.foundIn(text);
        assert(set.foundIn(text) == any, "as any of them on \"" ~ text.to!string ~ "\"");
    }
}

@("TextRegex.of: a shorthand alone is written bare, in a class as it is, a dot under s as any character")
unittest
{
    // Bare: the engine runs a class of one shorthand up to 1.5 times slower
    assert(portable(`\w+\s\D`)._pattern == `\w+\s\D`w);
    assert(portable(`[\d]`)._pattern == `\d`w);
    assert(portable(`[^\w]`)._pattern == `\W`w);
    assert(portable(`[^\W]`)._pattern == `\w`w);
    assert(portable(`[^x\D]`)._pattern == `[^x\D]`w);
    assert(portable(`[\s\d]`)._pattern == `[\s\d]`w);
    assert(portable(`a.`, `s`)._pattern == `a\p{Any}`w);
    assert(portable(`a.`)._pattern == `a[^\n]`w);
}

@("TextRegex.of: \\b and \\B are the engine's own; under m a ^ after the last line break is a place")
unittest
{
    assert(portable(`\bok\B`)._pattern == `\bok\B`w, "no lookaround for a word boundary");
    // a ^ after the last line break is a place of the dialect, as in JS: PCRE2's own m would not give it
    assert(portable(`^$`, `m`).foundIn("a\n"w));
    assert(portable(`^`, `m`).capture("a\n"w, 0) == Capture(true, 0, 0));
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
    assert(set._joins.length > 0 && set._apart.length == 0, "none is kept apart for what it holds");
    foreach (text; texts)
        assert(set.foundIn("<"w ~ text ~ ">"w));
    assert(!set.foundIn("a b x"w));

    const first = "a"w.replicate(20_000), second = "b"w.replicate(20_000);
    const long_ = RegexSet([TextRegex.literal(first, false), TextRegex.literal(second, false)]);
    assert(long_._joins.length == 0 && long_._apart.length == 2);
    assert(long_.foundIn(first) && long_.foundIn(second) && !long_.foundIn("ab"w));
}

@("TextRegex, RegexSet: a group repeated over a long text is found past the stack of the JIT")
unittest
{
    import std.array : replicate;

    // a repeated group takes the stack of the JIT by the character: 1 MB is some 40 thousand of them
    const long_ = "a"w.replicate(64_000);
    assert(re(`(.)*x`).foundIn(long_ ~ "x"w));
    assert(!re(`(.)*x`).foundIn(long_));
    const quoted = `"`w ~ long_ ~ `"`w;
    assert(re(`"(?:\\.|[^"])*"`).foundIn(quoted), "a quoted string of JSON");
    assert(RegexSet([re(`(.)*x`), re(`zz`)]).foundIn(long_ ~ "x"w), "joined too");

    size_t[2][] all;
    re(`(?:a|b)*c`).forEachMatch("c"w ~ long_ ~ "c"w ~ "ac"w, (size_t start, size_t end) {
        all ~= [start, end];
        return true;
    });
    assert(all == [[0, 1], [1, 64_002], [64_002, 64_004]], "every match once, in order, the short ones too");
}

@("PlainText: a text as it is, by the engine, or by code units when too long for it")
unittest
{
    import std.array : replicate;
    import std.conv : to;

    const short_ = PlainText("a.b(c)"w, true);
    assert(short_.literal !is null && short_.foundIn("x A.B(C) y"w) && !short_.foundIn("axb(c)"w));
    assert(PlainText("s"w, true).foundIn("ſ"w), "folded as the expressions fold");
    size_t[2][] all;
    short_.forEachMatch("a.b(c)a.b(c)"w, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[0, 6], [6, 12]]);

    assert(PlainText(""w, true).isEmpty && !short_.isEmpty);

    const text = "q".replicate(40_000);
    const long_ = PlainText(text.to!wstring, false);
    assert(!long_.isEmpty);
    assert(long_.literal is null, "too long for the engine");
    const value = ("z" ~ text ~ "z" ~ text).to!wstring;
    assert(long_.foundIn(value) && !long_.foundIn("qq"w));
    all = null;
    long_.forEachMatch(value, (size_t start, size_t end) { all ~= [start, end]; return true; });
    assert(all == [[1, 40_001], [40_002, 80_002]]);
}

@("PlainText by units: every unit of the BMP matched as the engine matches it, for every ASCII text of one unit")
unittest
{
    import std.format : format;

    foreach (ignoreCase; [false, true])
        foreach (wchar unit; 0 .. 0x80)
        {
            const wchar[1] text = [unit];
            assert(ByUnits.fits(text[], ignoreCase));
            const byUnits = ByUnits(text[], ignoreCase);
            const engine = TextRegex.literal(text[], ignoreCase);
            foreach (uint other; 0 .. 0x10000)
            {
                const wchar[1] value = [cast(wchar) other];
                assert(byUnits.foundIn(value[]) == engine.foundIn(value[]),
                    format!"U+%04X in U+%04X, ignoreCase %s"(other, unit, ignoreCase));
            }
        }
}

@("PlainText by units: in its case any text but surrogates and U+FFFD, in any case ASCII only")
unittest
{
    import std.format : format;

    foreach (wchar unit; ['ж', 'Ж', 'ſ', 'K', 'İ', 'ı', 'ß', 'µ', 'ς', 'Σ', ' ', '￿'])
    {
        const wchar[1] text = [unit];
        assert(ByUnits.fits(text[], false) && !ByUnits.fits(text[], true));
        const byUnits = ByUnits(text[], false);
        const engine = TextRegex.literal(text[], false);
        foreach (uint other; 0 .. 0x10000)
        {
            const wchar[1] value = [cast(wchar) other];
            assert(byUnits.foundIn(value[]) == engine.foundIn(value[]), format!"U+%04X in U+%04X"(other, unit));
        }
    }
    foreach (ignoreCase; [false, true])
    {
        assert(!ByUnits.fits("a�"w, ignoreCase), "the engine finds U+FFFD at a lone surrogate");
        assert(!ByUnits.fits("a😀"w, ignoreCase));
    }
}

@("PlainText by units: texts of several units as the engine finds them, at every place of a value")
unittest
{
    import std.format : format;

    immutable wchar[] alphabet = ['a', 'S', 's', 'ſ', 'k', 'K', 'ж', '.', 0xDC00, 0xFFFD];
    // every value of up to three units of the alphabet
    wstring[] values = [""w];
    for (size_t from = 0, length = 0; length < 3; ++length)
    {
        const to = values.length;
        foreach (value; values[from .. to])
            foreach (unit; alphabet)
                values ~= value ~ unit;
        from = to;
    }
    foreach (ignoreCase; [false, true])
        foreach (text; [""w, "a"w, "sk"w, "SK"w, "ks"w, "a.s"w, "ss"w, "ж."w, "жs"w])
        {
            if (!ByUnits.fits(text, ignoreCase))
                continue;
            const byUnits = ByUnits(text, ignoreCase);
            const engine = TextRegex.literal(text, ignoreCase);
            foreach (value; values)
                assert(byUnits.foundIn(value) == engine.foundIn(value),
                    format!"%s in %(%04X %), ignoreCase %s"(text, cast(const(ushort)[]) value, ignoreCase));
        }
}

@("PlainText: a short value is matched by units, a long one by the engine, with the same answers")
unittest
{
    import std.array : replicate;

    assert(PlainText("Error"w, true)._hasByUnits && PlainText("Ошибка"w, false)._hasByUnits);
    assert(!PlainText("Ошибка"w, true)._hasByUnits, "beyond ASCII in any case: the engine");
    foreach (length; [byUnitsUpTo - 1, byUnitsUpTo, byUnitsUpTo + 1, 4 * byUnitsUpTo])
    {
        const head = "x"w.replicate(length - 3);
        foreach (ignoreCase; [false, true])
        {
            const text = PlainText("sk"w, ignoreCase);
            assert(text.foundIn(head ~ "sk!"w) && !text.foundIn(head ~ "s!k"w));
            assert(text.foundIn(head ~ "ſK!"w) == ignoreCase, "ſ and the Kelvin sign in any case only");
        }
    }
}

@("TextRegex, PlainText, RegexSet: plain values, mutable, const and immutable with no cast")
unittest
{
    import std.meta : AliasSeq;

    static foreach (T; AliasSeq!(TextRegex, PlainText, RegexSet))
        static assert(is(T : immutable(T)) && is(const(T) : T) && is(immutable(T) : T));

    TextRegex error = TextRegex(`err\w+`, true);
    immutable frozen = error;
    const TextRegex viewed = frozen;
    TextRegex again = viewed;
    TextRegex literal = TextRegex.literal("a.b"w, false);
    immutable text = PlainText("Timeout"w, true);
    RegexSet set = RegexSet([again, literal, *text.literal]);
    assert(frozen.foundIn("ERRORS"w) && literal.foundIn("xa.by"w) && !literal.foundIn("axb"w));
    assert(text.foundIn("a TIMEOUT"w) && text.foundIn("timeout, then more"w));
    foreach (value; ["ERRORS"w, "a.b"w, "TIMEOUT"w])
        assert(set.foundIn(value));
    assert(!set.foundIn("axb"w));
}

@("RegexSet: a copy, of a const or an immutable set too, shares the compiled expressions")
unittest
{
    immutable set = RegexSet([re(`a\d`), re(`b\d`), re(`(?i)c`)]);
    const(RegexSet) viewed = set;
    RegexSet copy = viewed;
    assert(copy._joins.ptr is set._joins.ptr && copy._apart.ptr is set._apart.ptr);
    assert(copy.foundIn("b1"w) && copy.foundIn("C"w) && !copy.foundIn("b"w));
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
    assert(set._joins.length == 1, "the plain ones are joined");
    assert(set._apart.length == 2, "the others are tried apart");
}

@("RegexSet: words are joined while the start of the join keeps few units at a place")
unittest
{
    TextRegex[] words(bool ignoreCase, wstring[] all...)
    {
        TextRegex[] made;
        foreach (one; all)
            made ~= re(one, ignoreCase);
        return made;
    }

    // in any case three words of other letters hold 6 units at every place
    auto three = RegexSet(words(true, "error", "timeout", "failed"));
    assert(three._joins.length == 1 && three._alone.length == 1, "two joined, the third alone");
    auto two = RegexSet(words(true, "error", "timeout"));
    assert(two._joins.length == 1 && two._alone.length == 0, "4 units at a place: joined");
    auto inCase = RegexSet(words(false, "error", "timeout", "failed"));
    assert(inCase._joins.length == 1 && inCase._alone.length == 0, "3 units at a place: joined");
    auto common = RegexSet(words(true, "zzq1", "zzq2", "zzq3", "zzq4", "zzq5"));
    assert(common._joins.length == 1 && common._alone.length == 0, "a start in common: joined");
    auto group = RegexSet(words(true, "error", "timeout", "fail(ed|ure)"));
    assert(group._joins.length == 1 && group._alone.length == 1, "the start of a word before its group");
    auto five = RegexSet(words(true, "error", "timeout", "failed", "warning", "disconnect"));
    assert(five._joins.length == 1 && five._alone.length == 0, "more than two groups: one join, as many passes cost more");
    auto bounded = RegexSet(words(false, `\bERROR\b`, `^WARN`, `\bINFO`));
    assert(bounded._joins.length == 1 && bounded._alone.length == 0, "a start of no width is no unit");
}

@("startUnits: the characters that stand for themselves from the start, each with its cases")
unittest
{
    assert(startUnits(`ab?c`, false) == ["a"w], "a character that may be absent ends it");
    assert(startUnits(`ab+c`, false) == ["a"w, "b"w], "a repeated one is its last place");
    assert(startUnits(`\.x\d`, false) == ["."w, "x"w], "an escaped sign stands for itself");
    assert(startUnits(`^\bok`, false) == ["o"w, "k"w], "no width at the start");
    assert(startUnits(`k`, true) == ["kKK"w] && startUnits(`ſ`, true) == ["ſsS"w]);
    assert(startUnits(`Ж`, true) == ["Жж"w]);
    foreach (unknown; [`a|b`w, `[(]|x`w, `(ab)`w, `[ab]c`w, `.x`w, `\wx`w])
        assert(startUnits(unknown, false).length == 0, "no known start");
    assert(startUnits(`x[|]`, false) == ["x"w] && startUnits(`x(a|b)`, false) == ["x"w], "| in a class or a group");
}

@("RegexSet: expressions of no known start are joined among themselves, apart from words")
unittest
{
    auto set = RegexSet([re(`error`, true), re(`\d{4,}`), re(`[a-z]+x`), re(`timeout`, true),
        re(`a|b`), re(`x?yz`)]);
    assert(set._joins.length == 2 && set._alone.length == 0, "the words, and the others");
    foreach (text; ["ERROR"w, "1234"w, "qx"w, "TimeOut"w, "b"w, "yz"w, "123 Q"w])
        assert(set.foundIn(text) == (text != "123 Q"w));
}

@("RegexSet: words split into groups find what each of them finds")
unittest
{
    const three = [re(`error`, true), re(`timeout`, true), re(`fail(ed|ure)`, true)];
    const many = three ~ [re(`kill`, true), re(`stop`, true), re(`ok`), re(`Ошибка`, true)];
    assert(RegexSet(three)._alone.length == 1, "split");
    foreach (all; [three, many])
    {
        const set = RegexSet(all);
        foreach (text; ["ERROR"w, "a TimeOut"w, "FAILURE"w, "failing"w, "KILL"w, "Kill"w, "ſtop"w,
                "ok"w, "OK"w, "ОШИБКА"w, "nothing"w, ""w])
        {
            bool any;
            foreach (ref one; all)
                any = any || one.foundIn(text);
            assert(set.foundIn(text) == any);
        }
    }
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
    assert(set._joins.length == 1, "the plain ones are joined");
    assert(set._apart.length == 6, "the others are tried apart");
    assert(RegexSet([re(`\Qa.b`), re(`fine`)]).foundIn("a.b"w) && !RegexSet([re(`\Qa.b`), re(`fine`)]).foundIn("axb"w));
}

@("RegexSet: a condition on a group by its number is not joined, one by a relative number is")
unittest
{
    const byNumber = re(`(x)?(?(1)a|b)`);
    const set = RegexSet([re(`(q)`), byNumber]);
    assert(set._apart.length == 2, "the number would be of a group of another expression");
    assert(byNumber.foundIn("xa"w) && set.foundIn("xa"w));
    assert(RegexSet([re(`(q)`), re(`(x)?(?(-1)a|b)`)])._joins.length == 1, "a relative number holds in a join");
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
    import core.atomic : atomicLoad;
    import core.thread : Thread;

    const one = re(`b+`);
    shared size_t found;
    const made = atomicLoad(scratchesMade), freed = atomicLoad(scratchesFreed);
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
    assert(atomicLoad(scratchesMade) - made >= 20, "each thread made its own");
    assert(atomicLoad(scratchesFreed) - freed >= 20, "and freed it as it ended");
}

@("RegexSet: an expression of the window and one of the dialect are joined, a word the same for both")
unittest
{
    foreach (set; [RegexSet([re(`\bок\b`), portable(`a\b`)]), RegexSet([portable(`a\b`), re(`\bок\b`)]),
            RegexSet([re(`\bок\b`), re(`zz`), portable(`a\b`), portable(`yy`)])])
    {
        assert(set._apart.length == 0);
        assert(!set.foundIn("aж"w), "a Cyrillic letter is a word character for the dialect");
        assert(!set.foundIn("срок"w), "and for the window");
        assert(set.foundIn("всё ок."w) && set.foundIn("a."w));
        assert(!set.foundIn("ab"w));
    }
}

@("TextRegex.capture: a group over a long text is taken past the stack of the JIT")
unittest
{
    import std.array : replicate;

    const text = "a"w.replicate(64_000) ~ "x"w;
    assert(portable(`(.)*(x)`).capture(text, 2) == Capture(true, 64_000, 64_001));
}

@("TextRegex, RegexSet: a text of a lone surrogate is matched as if it were U+FFFD, not refused; places kept")
unittest
{
    const wchar[] broken = ['c', 'o', 'd', 'e', '=', cast(wchar) 0xD800, '7', ' ', 'o', 'k'];
    const code = portable(`code=(\S+)`);
    assert(code.foundIn(broken));
    assert(code.capture(broken, 1) == Capture(true, 5, 7), "the place of the group in the text as it is");
    size_t[] starts;
    portable(`\S+`).forEachMatch(broken, (size_t start, size_t end) { starts ~= start; return true; });
    assert(starts == [0, 8], "each match once, from where it is");
    assert(RegexSet([portable(`nope`), portable(`=\S7`)]).foundIn(broken));
    assert(!RegexSet([portable(`nope`), portable(`zz`)]).foundIn(broken));
    assert(portable(`ok`).foundIn(broken) && !portable(`no`).foundIn(broken));
}

@("TextRegex: under i the Kelvin sign is a k, as the folding of Unicode says")
unittest
{
    assert(portable(`k`, `i`).foundIn("K"w), "a known difference from JS without u, kept from the engine before");
    assert(!portable(`k`).foundIn("K"w));
}

@("RegexSet: a runaway expression of a join doesn't hide the others")
unittest
{
    import std.array : replicate;
    import std.conv : to;

    const text = ("a".replicate(5000) ~ "! timeout").to!wstring;
    assert(re(`timeout`).foundIn(text) && !re(`(a+)+b`).foundIn(text));
    assert(RegexSet([re(`(a+)+b`), re(`timeout`)]).foundIn(text));
    assert(RegexSet([re(`(a+)+b`), re(`(x|timeou)t`), re(`\d+`)]).foundIn(text));
    assert(!RegexSet([re(`(a+)+b`), re(`\d+`)]).foundIn(text));
}
