//! LineTemplate: how the lines of a text log are written, as a line of rules read from left to
//! right, `{time:ymd} - {word}({number:PID}) [{level}] {rest}`, and the split of a line by it.
//! No choice and no repetition: a line is read in one pass, nothing is tried again.
//!
//! Columns, a name after the colon is the title of a text column:
//! - `{time:<TimeStyle>}`, `{level}`: at most one of each. The time has one kind in the whole log, the usual
//!   one of its style (line_time.usualKind) unless named, as timeKindName does: `{time:ymd:absolute}` has a zone.
//!   `:12h` after it: AM or PM after a space, `{time:mdy:12h}`; `:comma` at the end: a comma after the seconds
//!   begins the next cell of a table, not a fraction, `{time:ymd:comma},{text}`. What the template doesn't name is left to the message (TimeTail);
//! - `{word}`, `{text}`, `{number}`: the text columns, LineFields.maxFields at most;
//! - `{rest}`: the rest of the line as it is, the last rule of every template.
//! Between them, not shown:
//! - a space: any spaces and tabs, none too;
//! - `\t`: one tab; `\\`, `\{`: the sign itself;
//! - any other text: itself (the brackets about a column too);
//! - `{sep:-:|}`: a separator that is not the same in every line, not empty: spaces and tabs, a hard sign or soft ones
//!   together of those after the colon, spaces and tabs. A sign that begins a value (` -5`) is not of it.
//! A text column has something after it before the next column, a space at least.
//!
//! Where a text column ends (hard and soft signs: formats/custom_text/line_signs), "what is next" the rule
//! after it, or after a space after it:
//! - `{number}`: after its digits: decimal, a sign and a fraction or not, or hex after `0x`;
//! - `{word}`, not empty: at a space or before; before a text that is next, at its last place in the word
//!   (`{word}[` of `a[b][5]` is `a[b]`); before a `{sep}`, at a hard sign of it or without the soft
//!   ones of it at the end of the word (`my-app:` is `my-app`);
//! - `{text}`, may be empty, spaces in it but not about it: at the first place of the text or the `{sep}` that is
//!   next; a soft sign counts there only next to a space (for a text, if the template has a space before it);
//!   before a column, at the first space.
//!
//! The start of a line whose end has not come is split for good (splitIsFinal) once the rest has begun after a space: what
//! ends a column is read by then. But by a template that looks further than the space, no start is (looksPastSpace).
module formats.custom_text.line_template;

import formats.custom_text.line_signs : beginsWith, blankRun, isBlank, isDigit, isHardSign, isLetter, isSoftSign, trimmed, wordLength;
import formats.custom_text.line_time : beginsWithDatedTime, beginsWithLongClock, canHaveKind, readTime, TimeStyle, TimeTail, usualKind;
import log_core.log_format : lineStartOf;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind, timeKindName;
import utils.ascii_text : equalsLower;

enum RuleKind : ubyte
{
    blank,
    literal,
    sep,
    time,
    level,
    word,
    text,
    number,
    rest,
}

//! One rule of a template
struct Rule
{
    RuleKind kind;
    TimeStyle style; // time
    string text; // literal: itself; sep: its signs; word, text, number: the title given, "" for none
    TimeKind timeKind; // time: the one most lines have; a line may have another (LineFields.timeKind)
    TimeTail tail; // time
}

//! What a line holds by a template: slices of the line
struct LineFields
{
    enum maxFields = LogMessage!wchar.maxFields; // of a record, whatever its characters

    const(char)[][maxFields] fields; // the text columns, in order
    size_t count;
    long timeNs;
    TimeKind timeKind; // None: the template has no time, or the line breaks it before
    LogLevel level; // None: as timeKind
    bool started; // the rules up to the start of a record are read (always, if the template can't tell the start); false
                  // for a line of another time too, which starts a record (LineTemplate.startsRecord)
    const(char)[] rest; // of a line not written so: from the first rule it breaks
}

//! The rules of a template; immutable once parsed
struct LineTemplate
{
    immutable(Rule)[] rules;
    private size_t _startLength; // the rules that tell the start of a record

    //! @throws Exception if `text` is no template: a rule of the language above is broken
    static LineTemplate parse(string text)
    {
        auto rules = parseRules(text).idup;
        size_t start;
        foreach (kind; [RuleKind.level, RuleKind.time]) // the time where there is one
            foreach (i, ref rule; rules)
                if (rule.kind == kind)
                    start = i + 1;
        return LineTemplate(rules, start);
    }

    //! @returns true if a line tells whether it starts a record (startsRecord): the template has a time or a level
    bool tellsStart() const pure nothrow @nogc @safe
    {
        return _startLength != 0;
    }

    //! @brief Splits the start of a line only, up to its time (up to its level without one): cheap, asked
    //! of every line of a log. Every line does if the template can't tell (tellsStart). A line that has another time
    //! where the template has its own does too, or it would vanish in the record before: a date written otherwise
    //! (of another library, of a layout changed since), hours past 23 of a time since a start
    //! @param into - what is read up to there: the time with it, if the template has one; nothing of a line of another time
    //! @returns false if the line doesn't start a record: a continuation of the one before
    bool startsRecord(const(char)[] line, ref LineFields into) const pure nothrow @nogc
    in (isSet)
    {
        if (read(line, rules[0 .. _startLength], into))
            return true;
        if (into.started || !_startLength || !beginsWithOtherTime(into.rest, rules[_startLength - 1]))
            return false;
        into = LineFields.init;
        return true;
    }

    //! @returns false for LineTemplate.init, which splits nothing
    bool isSet() const pure nothrow @nogc @safe
    {
        return rules.length != 0;
    }

    bool has(RuleKind kind) const pure nothrow @nogc @safe
    {
        foreach (ref rule; rules)
            if (rule.kind == kind)
                return true;
        return false;
    }

    //! @returns the titles of the text columns in the order of LineFields.fields: the name given, else "C" and the
    //!   place of the column in the table, the time and the level counted: "C2" after a time
    string[] titles() const pure @safe
    {
        import std.conv : to;

        string[] all;
        size_t place;
        foreach (ref rule; rules)
        {
            const isText = isTextColumn(rule.kind);
            place += isText || rule.kind == RuleKind.time || rule.kind == RuleKind.level;
            if (isText)
                all ~= rule.text.length ? rule.text : "C" ~ place.to!string;
        }
        return all;
    }

    //! @returns what a line begins with up to each text column, with it, in the order of LineFields.fields: a key
    //!   to compare (ColumnInfo.lineStart), no template to parse. Filters and column layouts (layoutKey) keep it: the
    //!   notation is not to be changed. Left out is what the guess may tell otherwise of another log of the same program: spaces, the
    //!   signs of a separator (all seen in one log, one of them in most lines of another), the style of the time, how a value is read, its name
    string[] lineStarts() const pure @safe
    {
        string[] all;
        string line;
        foreach (ref rule; rules)
        {
            final switch (rule.kind)
            {
            case RuleKind.blank:
                break;
            case RuleKind.literal:
                line ~= withoutSigns(rule.text);
                break;
            case RuleKind.sep:
                line ~= "{sep}";
                break;
            case RuleKind.time:
                line ~= lineStartOf("time");
                break;
            case RuleKind.level:
                line ~= lineStartOf("level");
                break;
            case RuleKind.word:
            case RuleKind.text:
            case RuleKind.number:
                line ~= "{}";
                all ~= line;
                break;
            case RuleKind.rest:
                break;
            }
        }
        return all;
    }

    //! @brief Splits a line (without its line break)
    //! @returns false if it is not written so; `into` holds what was read before then
    bool split(const(char)[] line, ref LineFields into) const pure nothrow @nogc
    in (isSet)
    {
        return read(line, rules, into);
    }

    //! @returns true if a line that begins with `lineStart` is split as it is, whatever comes after it: only the rest goes on
    bool splitIsFinal(const(char)[] lineStart) const pure nothrow @nogc
    in (isSet)
    {
        LineFields fields;
        return split(lineStart, fields) && fields.rest.length != 0 && fields.rest.length < lineStart.length
            && isBlank(lineStart[$ - fields.rest.length - 1]) && !looksPastSpace(rules);
    }

    // Reads the first rules, `asked`; what ends a column may be in a rule after them
    private bool read(const(char)[] line, immutable(Rule)[] asked, ref LineFields into) const pure nothrow @nogc
    {
        into = LineFields.init;
        auto s = line;
        scope (exit)
            into.rest = s;
        into.started = _startLength == 0;
        foreach (i, ref rule; asked)
        {
            into.started |= i == _startLength; // the rules before it are read
            final switch (rule.kind)
            {
            case RuleKind.blank:
                s = s[blankRun(s) .. $];
                break;
            case RuleKind.literal:
                if (!beginsWith(s, rule.text))
                    return false;
                s = s[rule.text.length .. $];
                break;
            case RuleKind.sep:
                const n = sepRun(s, rule.text);
                if (n == 0)
                    return false;
                s = s[n .. $];
                break;
            case RuleKind.time:
                auto afterTime = s;
                long ns;
                TimeKind kind;
                if (!readTime(afterTime, rule.style, rule.tail, ns, kind))
                    return false;
                into.timeNs = ns;
                into.timeKind = kind;
                s = afterTime;
                break;
            case RuleKind.level:
                if (!readLevel(s, into.level))
                    return false;
                break;
            case RuleKind.word:
            case RuleKind.text:
            case RuleKind.number:
                const n = rule.kind == RuleKind.word ? wordEnd(s, rules[i + 1 .. $])
                    : rule.kind == RuleKind.text ? textEnd(s, rules[i + 1 .. $]) : numberEnd(s);
                if (n == none || (n == 0 && rule.kind != RuleKind.text))
                    return false;
                into.fields[into.count++] = rule.kind == RuleKind.text ? trimmed(s[0 .. n]) : s[0 .. n];
                s = s[n .. $];
                break;
            case RuleKind.rest:
                break; // what is left
            }
        }
        into.started = true;
        return true;
    }
}

// Whether what comes after the first sign past a space may change a column before that space:
// - a text of several signs after a space: "a ->" ends a word, "a -" doesn't;
// - a year after a time (TimeTail.year), with a column or a text of letters next: "PST 2" may be "PST 2026";
// - a zone or PM after a time, with only the rest next: "U" may be "UTC"
private bool looksPastSpace(immutable(Rule)[] rules) pure nothrow @nogc @safe
{
    foreach (i, ref rule; rules)
    {
        if (rule.kind == RuleKind.rest)
            break; // the last of every template
        const next = rules[i + 1 .. $];
        if (rule.kind == RuleKind.blank && next[0].kind == RuleKind.literal && next[0].text.length > 1)
            return true;
        if (rule.kind != RuleKind.time)
            continue;
        size_t at;
        while (next[at].kind == RuleKind.blank || next[at].kind == RuleKind.sep)
            ++at;
        const sign = next[at].kind == RuleKind.literal && !isLetter(next[at].text[0]) && !isDigit(next[at].text[0]);
        if ((rule.tail.year && !sign) || ((rule.tail.zone || rule.tail.halfDay) && next[at].kind == RuleKind.rest))
            return true;
    }
    return false;
}

// Whether `s` begins with a time that `last`, the rule a record starts by, doesn't read
private bool beginsWithOtherTime(const(char)[] s, in Rule last) pure nothrow @nogc @safe
{
    return last.kind == RuleKind.time
        && (beginsWithDatedTime(s) || (last.style == TimeStyle.clock && beginsWithLongClock(s)));
}

//! @returns true if `kind` is a text column: one of LineFields.fields
bool isTextColumn(RuleKind kind) pure nothrow @nogc @safe
{
    return kind == RuleKind.word || kind == RuleKind.text || kind == RuleKind.number;
}

//! @brief Reads the name of a level, in any case, from the front of `s`, past it: a word of its own
bool readLevel(ref const(char)[] s, out LogLevel level) pure nothrow @nogc @safe
{
    static struct Name
    {
        string name;
        LogLevel level;
    }

    static immutable Name[] names = [
        Name("info", LogLevel.Info), Name("debug", LogLevel.Debug), Name("warn", LogLevel.Warn),
        Name("warning", LogLevel.Warn), Name("error", LogLevel.Error), Name("trace", LogLevel.Verbose),
        Name("verbose", LogLevel.Verbose), Name("fatal", LogLevel.Fatal), Name("notice", LogLevel.Info),
        Name("critical", LogLevel.Fatal), Name("crit", LogLevel.Fatal), Name("err", LogLevel.Error),
        Name("dbg", LogLevel.Debug), Name("inf", LogLevel.Info), Name("wrn", LogLevel.Warn),
        Name("ftl", LogLevel.Fatal), Name("vrb", LogLevel.Verbose), Name("trc", LogLevel.Verbose),
        Name("information", LogLevel.Info), Name("severe", LogLevel.Error), Name("config", LogLevel.Debug),
        Name("fine", LogLevel.Debug), Name("finer", LogLevel.Verbose), Name("finest", LogLevel.Verbose),
        Name("emergency", LogLevel.Fatal), Name("emerg", LogLevel.Fatal), Name("alert", LogLevel.Fatal),
        Name("panic", LogLevel.Fatal), Name("v", LogLevel.Verbose), Name("t", LogLevel.Verbose),
        Name("d", LogLevel.Debug), Name("i", LogLevel.Info), Name("w", LogLevel.Warn), Name("e", LogLevel.Error),
        Name("f", LogLevel.Fatal), Name("c", LogLevel.Fatal),
    ];
    size_t n;
    while (n < s.length && isLetter(s[n]))
        ++n;
    if (n == 0 || n > 11 || (n < s.length && (isDigit(s[n]) || s[n] == '_')))
        return false;
    foreach (ref known; names)
        if (equalsLower(s[0 .. n], known.name))
        {
            level = known.level;
            s = s[n .. $];
            return true;
        }
    return false;
}

//! @returns how many bytes a number takes at the front of `s`: decimal, a sign and a fraction or not, or hex after `0x`
size_t numberEnd(const(char)[] s) pure nothrow @nogc @safe
{
    size_t n = s.length && s[0] == '-' ? 1 : 0;
    const digits = n;
    if (s.length > 2 && s[0] == '0' && (s[1] | 0x20) == 'x')
    {
        n = 2;
        while (n < s.length && (isDigit(s[n]) || ((s[n] | 0x20) >= 'a' && (s[n] | 0x20) <= 'f')))
            ++n;
        return n > 2 ? n : 0;
    }
    while (n < s.length && isDigit(s[n]))
        ++n;
    if (n == digits)
        return 0;
    if (n + 1 < s.length && s[n] == '.' && isDigit(s[n + 1]))
    {
        ++n;
        while (n < s.length && isDigit(s[n]))
            ++n;
    }
    return n;
}

private enum size_t none = size_t.max;

private bool isOf(char c, const(char)[] signs) pure nothrow @nogc @safe
{
    foreach (sign; signs)
        if (c == sign)
            return true;
    return false;
}

// The separator at the front of `s`, as the guess goes past one (line_signs.signsAt): spaces, one hard sign or the soft
// ones together, spaces. Signs that begin a value (" -5", " --all") are not of it
private size_t sepRun(const(char)[] s, const(char)[] signs) pure nothrow @nogc @safe
{
    const blank = blankRun(s);
    size_t n = blank;
    if (n < s.length && isHardSign(s[n]) && isOf(s[n], signs))
        ++n;
    else
    {
        while (n < s.length && !isHardSign(s[n]) && isOf(s[n], signs))
            ++n;
        if (n == blank || (blank && n < s.length && !isBlank(s[n])))
            return blank;
    }
    return n + blankRun(s[n .. $]);
}

// The rule a field ends at: the first one after it that is no blank; `spaced` if a blank is before it
private immutable(Rule) endOf(immutable(Rule)[] next, out bool spaced) pure nothrow @nogc @safe
{
    foreach (ref rule; next)
    {
        if (rule.kind != RuleKind.blank)
            return rule;
        spaced = true;
    }
    return Rule(RuleKind.rest);
}

// The end of a word: at a space, or at the last of the signs that come next in it
private size_t wordEnd(const(char)[] s, immutable(Rule)[] next) pure nothrow @nogc @safe
{
    const n = wordLength(s);
    bool spaced;
    const end = endOf(next, spaced);
    if (end.kind == RuleKind.sep)
    {
        foreach (i, c; s[0 .. n])
            if (isHardSign(c) && isOf(c, end.text))
                return i;
        size_t cut = n;
        while (cut > 0 && isOf(s[cut - 1], end.text))
            --cut;
        return cut;
    }
    if (end.kind != RuleKind.literal)
        return n;
    if (spaced && beginsWith(s[n + blankRun(s[n .. $]) .. $], end.text))
        return n;
    if (end.text[0] == '\t')
        return n;
    for (size_t i = n; i-- > 0;)
        if (s[i] == end.text[0] && beginsWith(s[i .. n], end.text))
            return i;
    return none;
}

// The end of a text: where what comes next in the template is first
private size_t textEnd(const(char)[] s, immutable(Rule)[] next) pure nothrow @nogc @trusted
{
    import core.stdc.string : memchr;

    bool spaced;
    const end = endOf(next, spaced);
    if (end.kind == RuleKind.literal)
    {
        // A soft sign with a space before it in the template is not one inside a name
        const anywhere = !spaced || isHardSign(end.text[0]);
        for (size_t i = 0; i < s.length; ++i)
        {
            const found = cast(const(char)*) memchr(s.ptr + i, end.text[0], s.length - i);
            if (found is null)
                return none;
            i = found - s.ptr;
            if ((anywhere || i == 0 || isBlank(s[i - 1])) && beginsWith(s[i .. $], end.text))
                return i;
        }
        return none;
    }
    if (end.kind == RuleKind.sep)
    {
        for (size_t i = 0; i < s.length; ++i)
        {
            const run = sepRun(s[i .. $], end.text);
            if (run == 0)
                continue;
            bool soft, hard, blank;
            foreach (c; s[i .. i + run])
            {
                hard |= isHardSign(c) && isOf(c, end.text);
                blank |= isBlank(c);
                soft |= !isBlank(c);
            }
            if (hard || (soft && blank))
                return i;
            i += run - 1; // no part of the run is a separator either: it is not read again
        }
        return none;
    }
    const n = wordLength(s);
    return n < s.length || end.kind == RuleKind.rest ? n : none;
}

// ─── The Text of a Template ─────────────────────────────────────────────────

private Rule[] parseRules(string text)
{
    import std.algorithm.searching : canFind;
    import std.exception : enforce;
    import std.string : indexOf;

    Rule[] rules;
    size_t fields;

    void literal(char c)
    {
        if (rules.length && rules[$ - 1].kind == RuleKind.literal && !isHardSign(c) && !isHardSign(rules[$ - 1].text[0]))
            rules[$ - 1].text ~= c;
        else
            rules ~= Rule(RuleKind.literal, TimeStyle.init, [c].idup);
    }

    for (size_t i = 0; i < text.length; ++i)
    {
        const c = text[i];
        if (c == '\\')
        {
            enforce(++i < text.length, "a template ends with \\");
            literal(text[i] == 't' ? '\t' : text[i]);
        }
        else if (isBlank(c))
        {
            if (!rules.length || rules[$ - 1].kind != RuleKind.blank)
                rules ~= Rule(RuleKind.blank);
        }
        else if (c != '{')
            literal(c);
        else
        {
            const close = text.indexOf('}', i);
            enforce(close > 0, "a { without its }");
            const rule = parseField(text[i + 1 .. close]);
            enforce(!(rule.kind == RuleKind.time || rule.kind == RuleKind.level) || !rules.canFind!(r => r.kind == rule.kind),
                "a template has one time and one level");
            enforce(rule.kind == RuleKind.sep || !rules.length || !isTextColumn(rules[$ - 1].kind), "two columns with nothing between them");
            fields += isTextColumn(rule.kind);
            enforce(fields <= LineFields.maxFields, "too many text columns");
            rules ~= rule;
            i = close;
        }
    }
    enforce(rules.length && rules[$ - 1].kind == RuleKind.rest, "a template ends with {rest}");
    foreach (ref rule; rules[0 .. $ - 1])
        enforce(rule.kind != RuleKind.rest, "{rest} is the last of a template");
    return rules;
}

private Rule parseField(string text)
{
    import std.algorithm.searching : canFind, countUntil, endsWith;
    import std.conv : to;
    import std.exception : enforce;
    import std.string : indexOf;

    const colon = text.indexOf(':');
    const name = colon < 0 ? text : text[0 .. colon];
    const given = colon < 0 ? "" : text[colon + 1 .. $];
    switch (name)
    {
    case "time":
        enum halfDaySign = ":12h", commaSign = ":comma";
        const commaParts = given.endsWith(commaSign);
        const clocked = commaParts ? given[0 .. $ - commaSign.length] : given;
        const halfDay = clocked.endsWith(halfDaySign);
        const named = halfDay ? clocked[0 .. $ - halfDaySign.length] : clocked;
        const second = named.indexOf(':');
        const styleName = second < 0 ? named : named[0 .. second];
        enforce([__traits(allMembers, TimeStyle)].canFind(styleName), "no way to write a time: " ~ text);
        const style = styleName.to!TimeStyle;
        auto kind = usualKind(style);
        if (second >= 0)
        {
            const kinds = [TimeKind.Absolute, TimeKind.Local, TimeKind.LocalNoYear, TimeKind.LocalNoDate];
            const at = kinds.countUntil!(k => timeKindName(k) == named[second + 1 .. $]);
            enforce(at >= 0 && canHaveKind(style, kinds[at]), "a time is never so: " ~ text);
            kind = kinds[at];
        }
        return Rule(RuleKind.time, style, null, kind, TimeTail.of(style, kind, halfDay, commaParts));
    case "sep":
        enforce(given.length, "a {sep:} without signs");
        return Rule(RuleKind.sep, TimeStyle.init, given);
    case "level":
        return Rule(RuleKind.level);
    case "word":
        return Rule(RuleKind.word, TimeStyle.init, given);
    case "text":
        return Rule(RuleKind.text, TimeStyle.init, given);
    case "number":
        return Rule(RuleKind.number, TimeStyle.init, given);
    case "rest":
        return Rule(RuleKind.rest);
    default:
        throw new Exception("no field {" ~ text ~ "} in a template");
    }
}

version (unittest)
{
    // The fields of `line` by `text`, then its rest
    private const(char)[][] cut(string text, string line)
    {
        LineFields f;
        if (!LineTemplate.parse(text).split(line, f))
            return null;
        return f.fields[0 .. f.count] ~ f.rest;
    }
}

// `text` of a template with each run of the signs of a separator in it as `{sep}` (lineStarts)
private string withoutSigns(string text) pure @safe
{
    string line;
    bool inSigns;
    foreach (char c; text)
    {
        const sign = isSoftSign(c) || isHardSign(c);
        if (!sign)
            line ~= c;
        else if (!inSigns)
            line ~= "{sep}";
        inSigns = sign;
    }
    return line;
}

@("LineTemplate.lineStarts: the signs of a separator are {sep}, a bracket stays")
unittest
{
    assert(withoutSigns("-") == "{sep}" && withoutSigns("->") == "{sep}" && withoutSigns("\t") == "{sep}");
    assert(withoutSigns("]:") == "]{sep}" && withoutSigns("[") == "[" && withoutSigns("a=b") == "a{sep}b");
}

@("LineTemplate.split: a time, words, a number in brackets, a level, what is between them not shown")
unittest
{
    const t = LineTemplate.parse("{time:ymd} - {word}({number:PID}) - {word} - {level} :: {rest}");
    LineFields f;
    assert(t.split("2025-03-29 05:20:56,735 - Main-Process(6125) - acme.svc - INFO :: Loading - it", f));
    assert(f.fields[0 .. f.count] == ["Main-Process", "6125", "acme.svc"]);
    assert(f.level == LogLevel.Info && f.timeKind == TimeKind.Local && f.rest == "Loading - it");
    assert(t.titles == ["C2", "PID", "C4"], "numbered by their places in the table");
    assert(!t.split("  continued", f) && !t.split("", f));
}

@("LineTemplate.split: a line that breaks a rule keeps what was read, the rest from that rule on")
unittest
{
    const t = LineTemplate.parse("{time:clock} {level} {word}: {rest}");
    LineFields f;
    assert(!t.split("07:56:46 INFO go on", f));
    assert(f.timeKind == TimeKind.LocalNoDate && f.level == LogLevel.Info && f.count == 0 && f.rest == "go on");
    assert(!t.split("07:56:99 INFO a: b", f) && f.timeKind == TimeKind.None && f.rest == "07:56:99 INFO a: b");
}

@("LineTemplate.startsRecord: by the time, by the level without one, by neither no line tells it")
unittest
{
    LineFields f;
    const timed = LineTemplate.parse("{level} {word} {time:ymd} {word}: {rest}");
    assert(timed.tellsStart && timed.startsRecord("INFO net 2026-10-24 07:56:46 whatever", f));
    assert(f.timeKind == TimeKind.Local);
    assert(!timed.startsRecord("INFO net goes on", f) && !timed.startsRecord("\tat a.b(c)", f) && !timed.startsRecord("", f));
    const leveled = LineTemplate.parse("[{level}] {word}: {rest}");
    assert(leveled.startsRecord("[INFO] x", f) && !leveled.startsRecord("more", f));
    assert(!LineTemplate.parse("{text}; {text}; {rest}").tellsStart);
}

@("LineTemplate.parse: the kind of the time, the usual one of its style unless named")
unittest
{
    import std.exception : assertThrown;

    static TimeKind of(string time) => LineTemplate.parse("{time:" ~ time ~ "} {rest}").rules[0].timeKind;
    assert(of("ymd") == TimeKind.Local && of("ymd:absolute") == TimeKind.Absolute);
    assert(of("month") == TimeKind.LocalNoYear && of("month:local") == TimeKind.Local);
    assert(of("clock") == TimeKind.LocalNoDate && of("epoch") == TimeKind.Absolute);
    foreach (none; ["ymd:", "ymd:x", "ymd:none", "clock:absolute", "ymd:localnoyear"])
        assertThrown(of(none), none);
}

@("LineTemplate.split: the words after the time are of the message unless the template names them")
unittest
{
    assert(cut("{time:ymd} {rest}", "2026-10-24 07:56:46 -1000 rpm") == ["-1000 rpm"]);
    assert(cut("{time:ymd:absolute} {rest}", "2026-10-24 07:56:46 +0300 go") == ["go"]);
    assert(cut("{time:clock} {rest}", "07:56:46 PM: suspend") == ["PM: suspend"]);
    assert(cut("{time:clock:12h} {rest}", "07:56:46 PM go") == ["go"]);
    assert(cut("{time:month} {rest}", "Oct 24 07:56:46 2048 bytes") == ["2048 bytes"]);
    assert(cut("{time:ymd:comma},{text},{rest}", "2026-10-24 07:56:46,370,go") == ["370", "go"]);
    assert(cut("{time:mdy:12h:comma},{text},{rest}", "10/24/2026 07:56:46 PM,370,go") == ["370", "go"]);
    assert(cut("{time:month:local:12h} {rest}", "Oct 24 07:56:46 PM 2026 go") == ["go"]);
}

@("LineTemplate.split: brackets, spaces inside them")
unittest
{
    assert(cut("[ {number}] {level} - {word} - {rest}", "[   4319]   WARN - i.mac.X - No URL") == ["4319", "i.mac.X", "No URL"]);
    assert(cut("[{text}] {rest}", "[main thread] go") == ["main thread", "go"]);
    assert(cut("{word}[{number}]: {rest}", "a.b[c][12]: go") == ["a.b[c]", "12", "go"], "the last bracket of the word");
}

@("LineTemplate.split: hard signs part empty fields")
unittest
{
    assert(cut("{text}|{text}|{text}|{rest}", "a b||c| d") == ["a b", "", "c", " d"]);
    assert(cut(`{text}\t{text}\t{rest}`, "a\t\tb c") == ["a", "", "b c"]);
}

@("LineTemplate.split: a separator that is not the same in every line")
unittest
{
    enum t = "{word}{sep:-:|>}{rest}";
    foreach (line; ["my-app - go: on", "my-app: go: on", "my-app | go: on", "my-app|go: on", "my-app\tgo: on", "my-app -> go: on"])
        assert(cut(t, line) == ["my-app", "go: on"], line);
    // Of the message is what the guess (signsAt) takes for the start of a value
    assert(cut(t, "net - -5 dBm") == ["net", "-5 dBm"] && cut(t, "net: --force") == ["net", "--force"]);
    assert(cut(t, "net| |x") == ["net", "|x"], "one hard sign");
    assert(cut("{level}{sep:-:}{rest}", "INFO -5 dBm") == ["-5 dBm"], "spaces part them too");
    foreach (line; ["the my-app - go", "the my-app: go", "the my-app|go"])
        assert(cut("{text}{sep:-:|}{rest}", line) == ["the my-app", "go"], line);
}

@("LineTemplate.split: a long run of signs that part nothing is read once")
unittest
{
    import core.time : MonoTime, seconds;
    import std.array : replicate;

    // Read anew from each sign it took seconds
    const t = LineTemplate.parse("{text}{sep:-:}{rest}");
    LineFields f;
    const started = MonoTime.currTime;
    foreach (sign; ["-", " "])
        assert(!t.split("a" ~ sign.replicate(60_000) ~ "b", f));
    assert(MonoTime.currTime - started < 1.seconds);
}

@("LineTemplate.parse: a sign of a template itself")
unittest
{
    assert(cut(`\{{word}} \\ {rest}`, `{a} \ b`) == ["a", "b"]);
}

@("readLevel: the names in any case, a word of its own only")
unittest
{
    static LogLevel of(const(char)[] s)
    {
        LogLevel level;
        return readLevel(s, level) ? level : LogLevel.None;
    }

    with (LogLevel)
        foreach (level, texts; [Fatal: ["F", "FATAL", "critical", "emerg"], Error: ["e", "Error:", "ERR ", "SEVERE"],
                Warn: ["W", "warn", "Warning]"], Info: ["I", "info", "Notice", "INF"], Debug: ["D/", "DEBUG", "fine", "CONFIG"],
                Verbose: ["V", "trace", "FINEST", "verbose"]])
            foreach (text; texts)
                assert(of(text) == level, text);
    foreach (text; ["", "info_x", "err2", "information2", "x", "[info]", "warnings"])
        assert(of(text) == LogLevel.None, text);
}

@("numberEnd: decimal, a sign, a fraction, hex")
unittest
{
    foreach (text, n; ["12 a": 2, "-5": 2, "1.5s": 3, "1.": 1, "0x1F)": 4, "0x": 1, "-": 0, "": 0, "a1": 0])
        assert(numberEnd(text) == n, text);
}

@("LineTemplate.parse: what is no template")
unittest
{
    import std.array : replicate;
    import std.exception : assertNotThrown, assertThrown;

    // As many text columns as a record has fields, no more
    assertNotThrown(LineTemplate.parse("{word} ".replicate(LineFields.maxFields) ~ "{rest}"));
    foreach (text; ["", "{word}", "{rest} {word}", "{word}{word} {rest}", "{what} {rest}", "{word {rest", "{time:x} {rest}",
            "{level} {level} {rest}", "{sep:}{rest}",
            "{word} ".replicate(LineFields.maxFields + 1) ~ "{rest}", "{word}{rest}"])
        assertThrown(LineTemplate.parse(text), text);
}
