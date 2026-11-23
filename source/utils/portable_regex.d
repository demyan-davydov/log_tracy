//! The portable dialect of regular expressions: parses a pattern into a tree,
//! refusing, with its position, what the common dialects (JS, Python `re`,
//! PCRE, Java, .NET) read differently. The meaning of the tree is fixed here,
//! not by an engine: `\d \w \s \b` are ASCII, `.` is any character but `\n`,
//! `^ $` are the ends of the text (of a line under `m`), `i` compares letters by
//! simple case folding of Unicode. `utils/text_regex` translates the tree for
//! its engine (docs/stories/record-sets.md).
module utils.portable_regex;

import std.typecons : Nullable;

//! Why a pattern or its flags were refused
enum Refusal
{
    invalid, //!< not a regular expression in any dialect
    unsupported, //!< valid somewhere, but the dialects read it differently
    badFlag, //!< a flag other than `i`, `s`, `m`, or one given twice
}

//! @brief A pattern or flags refused; `position` is where, in code points of
//! the pattern (of the flags for `Refusal.badFlag`).
class PortableRegexError : Exception
{
    Refusal refusal;
    size_t position;

    this(Refusal refusal, size_t position, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.refusal = refusal;
        this.position = position;
    }
}

//! The flags of an expression
struct RegexFlags
{
    bool ignoreCase; //!< `i`: letters match in any case, by simple case folding of Unicode
    bool dotAll; //!< `s`: `.` matches `\n` too
    bool multiline; //!< `m`: `^` and `$` match at the ends of lines
}

//! What a node of the tree is
enum NodeKind
{
    empty, //!< matches the empty text
    literal, //!< one character, `Node.ch`
    any, //!< `.`
    charClass, //!< `[...]`, `\d`, `\W` and alike: the ranges `Node.items`, `Node.negated`
    textStart, //!< `^`
    textEnd, //!< `$`
    wordBoundary, //!< `\b`
    notWordBoundary, //!< `\B`
    group, //!< `(...)` of `Node.group`, its one child the content
    alternation, //!< `a|b`: the children
    sequence, //!< `ab`: the children in order
    repeat, //!< its one child `Node.min` to `Node.max` times
}

//! The kinds of groups
enum GroupKind
{
    capturing,
    nonCapturing,
    lookahead,
    negativeLookahead,
}

//! One range of a character class, `first`..`last`; one character: `first == last`
struct ClassItem
{
    dchar first;
    dchar last;
}

//! The characters of `\d`, in order: the meaning of the dialect, ASCII as in JS
immutable ClassItem[] digitRanges = [ClassItem('0', '9')];

//! The characters of `\w`, in order; `\b` is a boundary between them and others
immutable ClassItem[] wordRanges = [ClassItem('0', '9'), ClassItem('A', 'Z'), ClassItem('_', '_'), ClassItem('a', 'z')];

//! The characters of `\s`, in order: ASCII white space, `\t \n \v \f \r` and the space
immutable ClassItem[] spaceRanges = [ClassItem('\t', '\r'), ClassItem(' ', ' ')];

//! @return the code points (no surrogates) not in `ranges`, which are in order and apart
immutable(ClassItem)[] complementOf(const(ClassItem)[] ranges) pure @safe
{
    enum dchar lastCodePoint = 0x10FFFF;
    immutable ClassItem surrogates = ClassItem(0xD800, 0xDFFF);
    import std.algorithm : sort;

    ClassItem[] all = ranges.dup ~ surrogates;
    all.sort!((a, b) => a.first < b.first);
    immutable(ClassItem)[] result;
    dchar next = 0; // the first not yet covered
    foreach (range; all)
    {
        if (range.first > next)
            result ~= ClassItem(next, cast(dchar)(range.first - 1));
        if (range.last + 1 > next)
            next = cast(dchar)(range.last + 1);
    }
    if (next <= lastCodePoint)
        result ~= ClassItem(next, lastCodePoint);
    return result;
}

//! A node of the tree of an expression
struct Node
{
    NodeKind kind;
    dchar ch; // literal
    immutable(ClassItem)[] items; // charClass
    bool negated; // charClass
    GroupKind group; // group
    size_t number; // group: the number of a capturing group, from 1
    size_t min, max; // repeat; max == unbounded: no upper bound
    bool lazy_; // repeat
    immutable(Node)[] children;

    enum size_t unbounded = size_t.max;
}

//! @brief A pattern of the portable dialect, parsed and checked. Immutable
//! once parsed.
struct PortableRegex
{
    string pattern; //!< as written
    RegexFlags flags;
    size_t groupCount; //!< capturing groups, numbered from 1 in the order of their `(`
    private immutable(Node)[] _root; // one node: a slice keeps the struct assignable
    private immutable(string)[] _names; // of each capturing group by its number - 1; null: none

    //! The tree of the expression
    ref immutable(Node) root() const return => _root[0];

    //! @throws PortableRegexError if `pattern` or `flags` are not of the dialect
    static PortableRegex parse(string pattern, string flags = "")
    {
        import std.conv : to;

        const parsedFlags = flagsOf(flags);
        auto parser = Parser(pattern.to!dstring);
        auto root = parser.parseAll();
        return PortableRegex(pattern, parsedFlags, parser.names.length, [root], parser.names.idup);
    }

    //! @return the number of the group named `name`, if there is one
    Nullable!size_t groupNumber(string name) const
    {
        foreach (i, one; _names)
            if (one !is null && one == name)
                return Nullable!size_t(i + 1);
        return Nullable!size_t.init;
    }
}

//! @throws PortableRegexError if `flags` are not `i`, `s`, `m`, each once
private RegexFlags flagsOf(string flags) pure @safe
{
    import std.conv : to;

    RegexFlags result;
    foreach (i, c; flags.to!dstring)
    {
        bool given;
        switch (c)
        {
        case 'i':
            given = result.ignoreCase;
            result.ignoreCase = true;
            break;
        case 's':
            given = result.dotAll;
            result.dotAll = true;
            break;
        case 'm':
            given = result.multiline;
            result.multiline = true;
            break;
        default:
            throw new PortableRegexError(Refusal.badFlag, i, "unknown flag '" ~ c.to!string ~ "': the flags are i, s, m");
        }
        if (given)
            throw new PortableRegexError(Refusal.badFlag, i, "flag '" ~ c.to!string ~ "' given twice");
    }
    return result;
}

//! A recursive descent over the code points of a pattern
private struct Parser
{
    dstring text;
    size_t pos;
    string[] names; // of each capturing group by its number - 1; null: none

    immutable(Node) parseAll()
    {
        auto root = parseAlternation();
        if (pos < text.length) // only `)` stops an alternation before the end
            refuse(Refusal.invalid, pos, "unmatched ')'");
        return root;
    }

private:
    bool atEnd() const => pos >= text.length;

    dchar peek(size_t ahead = 0) const => pos + ahead < text.length ? text[pos + ahead] : dchar.init;

    noreturn refuse(Refusal refusal, size_t at, string msg)
    {
        throw new PortableRegexError(refusal, at, msg);
    }

    immutable(Node) parseAlternation()
    {
        immutable(Node)[] branches = [parseSequence()];
        while (!atEnd && peek == '|')
        {
            ++pos;
            branches ~= parseSequence();
        }
        return branches.length == 1 ? branches[0] : node(NodeKind.alternation, branches);
    }

    immutable(Node) parseSequence()
    {
        immutable(Node)[] items;
        while (!atEnd && peek != '|' && peek != ')')
            items ~= parseQuantified();
        if (items.length == 0)
            return immutable Node(NodeKind.empty);
        return items.length == 1 ? items[0] : node(NodeKind.sequence, items);
    }

    immutable(Node) parseQuantified()
    {
        auto atom = parseAtom();
        const at = pos;
        size_t min, max;
        if (!quantifierAt(min, max))
            return atom;
        if (isAssertion(atom))
            refuse(Refusal.unsupported, at, "an assertion can't be repeated");
        bool lazy_ = false;
        if (peek == '?')
        {
            lazy_ = true;
            ++pos;
        }
        if (peek == '+')
            refuse(Refusal.unsupported, pos, "possessive quantifiers differ between dialects");
        size_t dummyMin, dummyMax;
        const next = pos;
        if (quantifierAt(dummyMin, dummyMax))
            refuse(Refusal.invalid, next, "nothing to repeat");
        Node repeat = Node(NodeKind.repeat);
        repeat.min = min;
        repeat.max = max;
        repeat.lazy_ = lazy_;
        repeat.children = [atom];
        return cast(immutable) repeat;
    }

    //! Reads a quantifier at `pos`, if there is one; a brace that isn't one is left
    bool quantifierAt(out size_t min, out size_t max)
    {
        switch (peek)
        {
        case '*':
            ++pos;
            max = Node.unbounded;
            return true;
        case '+':
            ++pos;
            min = 1;
            max = Node.unbounded;
            return true;
        case '?':
            ++pos;
            max = 1;
            return true;
        case '{':
            return braceAt(min, max);
        default:
            return false;
        }
    }

    //! `{n}`, `{n,}`, `{n,m}` at `pos`; `{,m}` is refused, anything else is no quantifier
    bool braceAt(out size_t min, out size_t max)
    {
        const start = pos;
        size_t i = pos + 1;
        if (i < text.length && text[i] == ',' && i + 1 < text.length && isDigit(text[i + 1]))
            refuse(Refusal.unsupported, start, "'{,m}' differs between dialects: write '{0,m}'");
        bool hasMin = numberAt(i, min);
        if (!hasMin)
            return false;
        max = min;
        if (i < text.length && text[i] == ',')
        {
            ++i;
            if (!numberAt(i, max))
                max = Node.unbounded;
        }
        if (i >= text.length || text[i] != '}')
            return false;
        if (max < min)
            refuse(Refusal.invalid, start, "the quantifier's maximum is less than its minimum");
        pos = i + 1;
        return true;
    }

    enum size_t maxCount = 65_535;

    bool numberAt(ref size_t i, out size_t value)
    {
        const start = i;
        while (i < text.length && isDigit(text[i]))
        {
            value = value * 10 + (text[i] - '0');
            if (value > maxCount)
                refuse(Refusal.invalid, start, "a count of a quantifier is over 65535");
            ++i;
        }
        return i > start;
    }

    immutable(Node) parseAtom()
    {
        const at = pos;
        const c = peek;
        switch (c)
        {
        case '(':
            return parseGroup();
        case '[':
            return parseClass();
        case '.':
            ++pos;
            return immutable Node(NodeKind.any);
        case '^':
            ++pos;
            return immutable Node(NodeKind.textStart);
        case '$':
            ++pos;
            return immutable Node(NodeKind.textEnd);
        case '\\':
            return parseEscape();
        case '*', '+', '?':
            refuse(Refusal.invalid, at, "nothing to repeat");
        case '{':
            {
                size_t min, max;
                if (braceAt(min, max))
                    refuse(Refusal.invalid, at, "nothing to repeat");
                refuse(Refusal.unsupported, at, "a '{' that is no quantifier differs between dialects: write '\\{'");
            }
        case '}', ']':
            refuse(Refusal.unsupported, at, "a lone '" ~ cast(char) c ~ "' differs between dialects: write '\\" ~ cast(char) c ~ "'");
        default:
            ++pos;
            return literal(c);
        }
    }

    immutable(Node) parseGroup()
    {
        const at = pos;
        ++pos; // (
        Node group = Node(NodeKind.group);
        if (peek != '?')
            group.group = GroupKind.capturing;
        else
        {
            const kind = peek(1);
            pos += 2;
            switch (kind)
            {
            case ':':
                group.group = GroupKind.nonCapturing;
                break;
            case '=':
                group.group = GroupKind.lookahead;
                break;
            case '!':
                group.group = GroupKind.negativeLookahead;
                break;
            case '<':
                if (peek == '=' || peek == '!')
                    refuse(Refusal.unsupported, at, "lookbehind differs between dialects");
                group.group = GroupKind.capturing;
                group.number = named();
                break;
            case 'P':
                if (peek == '=')
                    refuse(Refusal.unsupported, at, "back-references differ between dialects");
                if (peek != '<')
                    refuse(Refusal.invalid, pos, "'(?P' is followed by '<name>'");
                ++pos;
                group.group = GroupKind.capturing;
                group.number = named();
                break;
            case '>':
                refuse(Refusal.unsupported, at, "atomic groups differ between dialects");
            case '(':
                refuse(Refusal.unsupported, at, "conditions differ between dialects");
            case '#':
                refuse(Refusal.unsupported, at, "comments differ between dialects");
            default:
                if (isAsciiLetter(kind) || kind == '-')
                    refuse(Refusal.unsupported, at, "inline flags differ between dialects: pass the flags apart");
                refuse(Refusal.invalid, pos - 1, "unknown group '(?" ~ kind.toUtf8 ~ "'");
            }
        }
        if (group.group == GroupKind.capturing && group.number == 0)
        {
            names ~= null;
            group.number = names.length;
        }
        group.children = [parseAlternation()];
        if (peek != ')')
            refuse(Refusal.invalid, pos, "missing ')'");
        ++pos;
        return cast(immutable) group;
    }

    //! Reads `name>` at `pos`: a new capturing group named so
    //! @return its number
    size_t named()
    {
        const start = pos;
        while (!atEnd && peek != '>' && (isAsciiLetter(peek) || peek == '_' || (pos > start && isDigit(peek))))
            ++pos;
        if (pos == start || peek != '>')
            refuse(Refusal.invalid, start, "a group's name is a letter or '_', then letters, digits, '_', then '>'");
        const name = text[start .. pos].toUtf8;
        foreach (one; names)
            if (one == name)
                refuse(Refusal.invalid, start, "the group name '" ~ name ~ "' is used twice");
        ++pos; // >
        names ~= name;
        return names.length;
    }

    immutable(Node) parseEscape()
    {
        const at = pos;
        ++pos; // backslash
        if (atEnd)
            refuse(Refusal.invalid, at, "a '\\' at the end of the pattern");
        const c = peek;
        ++pos;
        switch (c)
        {
        case 'd', 'D', 'w', 'W', 's', 'S':
            return charClass(shorthandRanges(c), isUpper(c));
        case 'b':
            return immutable Node(NodeKind.wordBoundary);
        case 'B':
            return immutable Node(NodeKind.notWordBoundary);
        default:
            return literal(escapedChar(c, at));
        }
    }

    //! The character an escape other than a shorthand or a boundary stands for
    dchar escapedChar(dchar c, size_t at)
    {
        switch (c)
        {
        case 't':
            return '\t';
        case 'n':
            return '\n';
        case 'r':
            return '\r';
        case 'f':
            return '\f';
        case 'x':
            if (pos + 2 <= text.length && isHex(text[pos]) && isHex(text[pos + 1]))
            {
                const value = hexValue(text[pos]) * 16 + hexValue(text[pos + 1]);
                pos += 2;
                return cast(dchar) value;
            }
            refuse(Refusal.invalid, at, "'\\x' is followed by two hex digits");
        case '1': .. case '9':
        case 'k':
            refuse(Refusal.unsupported, at, "back-references differ between dialects");
        default:
            if (c < 0x80 && !isDigit(c) && !isAsciiLetter(c) && c > ' ')
                return c; // escaped punctuation is itself everywhere
            refuse(Refusal.unsupported, at, "'\\" ~ c.toUtf8 ~ "' differs between dialects or is none");
        }
    }

    immutable(Node) parseClass()
    {
        const at = pos;
        ++pos; // [
        bool negated = false;
        if (peek == '^')
        {
            negated = true;
            ++pos;
        }
        if (peek == ']')
            refuse(Refusal.unsupported, pos, "a ']' first in a class differs between dialects: write '\\]'");
        immutable(ClassItem)[] items;
        while (true)
        {
            if (atEnd)
                refuse(Refusal.invalid, pos, "missing ']'");
            if (peek == ']')
                break;
            checkSetOperation();
            const itemAt = pos;
            bool isShorthand;
            auto item = classItem(isShorthand);
            if (peek == '-' && peek(1) != ']' && pos + 1 < text.length)
            {
                ++pos; // -
                checkSetOperation(pos - 1);
                const endAt = pos;
                bool endIsShorthand;
                auto end = classItem(endIsShorthand);
                if (isShorthand || endIsShorthand)
                    refuse(Refusal.unsupported, endAt - 1, "a range of a shorthand differs between dialects");
                if (end[0].first < item[0].first)
                    refuse(Refusal.invalid, itemAt, "the range goes down");
                item = [ClassItem(item[0].first, end[0].first)];
            }
            items ~= item;
        }
        ++pos; // ]
        return charClass(items, negated);
    }

    //! Refuses `&&`, `--`, `||`, `~~` at `at`: set operations in some dialects
    void checkSetOperation(size_t at = size_t.max)
    {
        if (at == size_t.max)
            at = pos;
        if (at + 1 < text.length && text[at] == text[at + 1]
                && (text[at] == '&' || text[at] == '-' || text[at] == '|' || text[at] == '~'))
            refuse(Refusal.unsupported, at, "'" ~ text[at .. at + 2].toUtf8 ~ "' in a class is a set operation in some dialects");
    }

    //! Reads one character or shorthand of a class
    //! @return its ranges: one character, or the ranges of a shorthand (`isShorthand`)
    immutable(ClassItem)[] classItem(out bool isShorthand)
    {
        const at = pos;
        const c = peek;
        if (c == '[')
            refuse(Refusal.unsupported, at, "a '[' in a class differs between dialects: write '\\['");
        ++pos;
        if (c != '\\')
            return [ClassItem(c, c)];
        if (atEnd)
            refuse(Refusal.invalid, at, "missing ']'");
        const e = peek;
        ++pos;
        switch (e)
        {
        case 'd', 'w', 's':
            isShorthand = true;
            return shorthandRanges(e);
        case 'D', 'W', 'S':
            isShorthand = true;
            return complementOf(shorthandRanges(e)); // a class may hold more: no negation of the whole
        case 'b', 'B':
            refuse(Refusal.unsupported, at, "'\\" ~ e.toUtf8 ~ "' in a class differs between dialects");
        default:
            const ch = escapedChar(e, at);
            return [ClassItem(ch, ch)];
        }
    }

    //! The ranges of shorthand `c` (`\d`, `\D` and alike), not negated
    static immutable(ClassItem)[] shorthandRanges(dchar c)
    {
        switch (c | 0x20)
        {
        case 'd':
            return digitRanges;
        case 'w':
            return wordRanges;
        default:
            return spaceRanges;
        }
    }

    static bool isUpper(dchar c) => c >= 'A' && c <= 'Z';

    static immutable(Node) charClass(immutable(ClassItem)[] items, bool negated)
    {
        Node result = Node(NodeKind.charClass);
        result.items = items;
        result.negated = negated;
        return cast(immutable) result;
    }

    static immutable(Node) literal(dchar c)
    {
        Node result = Node(NodeKind.literal);
        result.ch = c;
        return cast(immutable) result;
    }

    static immutable(Node) node(NodeKind kind, immutable(Node)[] children)
    {
        Node result = Node(kind);
        result.children = children;
        return cast(immutable) result;
    }

    static bool isAssertion(const ref Node n)
    {
        with (NodeKind)
            return n.kind == textStart || n.kind == textEnd || n.kind == wordBoundary || n.kind == notWordBoundary
                || (n.kind == group && (n.group == GroupKind.lookahead || n.group == GroupKind.negativeLookahead));
    }
}

private bool isDigit(dchar c) pure nothrow @nogc @safe => c >= '0' && c <= '9';

private bool isAsciiLetter(dchar c) pure nothrow @nogc @safe => (c | 0x20) >= 'a' && (c | 0x20) <= 'z';

private bool isHex(dchar c) pure nothrow @nogc @safe => isDigit(c) || ((c | 0x20) >= 'a' && (c | 0x20) <= 'f');

private uint hexValue(dchar c) pure nothrow @nogc @safe => isDigit(c) ? c - '0' : (c | 0x20) - 'a' + 10;

private string toUtf8(dchar c) pure @safe
{
    import std.conv : to;

    return [c].to!string;
}

private string toUtf8(const(dchar)[] s) pure @safe
{
    import std.conv : to;

    return s.to!string;
}

version (unittest)
{
    private PortableRegexError refusalOf(string pattern, string flags = "")
    {
        import std.exception : collectException;

        return collectException!PortableRegexError(PortableRegex.parse(pattern, flags));
    }

    private void assertRefused(string pattern, Refusal refusal, size_t position, string flags = "",
        string file = __FILE__, size_t line = __LINE__)
    {
        import core.exception : AssertError;
        import std.format : format;

        auto e = refusalOf(pattern, flags);
        if (e is null)
            throw new AssertError(format!"`%s` /%s is accepted"(pattern, flags), file, line);
        if (e.refusal != refusal || e.position != position)
            throw new AssertError(format!"`%s` /%s: %s at %s, expected %s at %s (%s)"(pattern, flags,
                e.refusal, e.position, refusal, position, e.msg), file, line);
        if (e.msg.length == 0)
            throw new AssertError(format!"`%s`: no message"(pattern), file, line);
    }
}

@("PortableRegex: the constructs of the dialect are accepted")
unittest
{
    import std.format : format;

    foreach (pattern; [``, `abc`, `a.b`, `[a-z0-9_]`, `[^\]\-]`, `[-a]`, `[a-]`, `^a$`, `a*b+c?`,
            `a{2}`, `a{2,}`, `a{2,5}`, `a*?b+?c??d{1,2}?`, `(a)(?:b)`, `a|b|`, `(?=a)(?!b)`,
            `(?<n>a)(?P<m>b)`, `\d\D\w\W\s\S\b\B`, `[\d\D\w\W\s\S]`, `\t\n\r\f\x41`,
            `\.\*\+\?\(\)\[\]\{\}\|\^\$\\\/\-\,\#\&\~`, `ошибка`, `[а-я]`, `a\{1\}`])
        assert(refusalOf(pattern) is null, format!"`%s` is refused: %s"(pattern, refusalOf(pattern).msg));
}

@("PortableRegex: what the dialects read differently is refused where it stands")
unittest
{
    with (Refusal)
    {
        assertRefused(`(a)\1`, unsupported, 3); // back-references
        assertRefused(`(?<n>a)\k<n>`, unsupported, 7);
        assertRefused(`(?P<n>a)(?P=n)`, unsupported, 8);
        assertRefused(`x(?<=a)`, unsupported, 1); // lookbehind
        assertRefused(`x(?<!a)`, unsupported, 1);
        assertRefused(`a*+`, unsupported, 2); // possessive
        assertRefused(`a{1,2}+`, unsupported, 6);
        assertRefused(`(?>a)`, unsupported, 0); // atomic
        assertRefused(`(?(1)a|b)`, unsupported, 0); // conditional
        assertRefused(`(?i)a`, unsupported, 0); // inline flags
        assertRefused(`(?#note)`, unsupported, 0);
        assertRefused(`\p{L}`, unsupported, 0);
        assertRefused(`a\Z`, unsupported, 1);
        assertRefused(`\v`, unsupported, 0);
        assertRefused(`\u0041`, unsupported, 0);
        assertRefused(`\0`, unsupported, 0);
        assertRefused(`\ж`, unsupported, 0);
        assertRefused(`a{,2}`, unsupported, 1);
        assertRefused(`a{x}`, unsupported, 1); // a brace that isn't a quantifier
        assertRefused(`a}`, unsupported, 1);
        assertRefused(`a]`, unsupported, 1);
        assertRefused(`[]a]`, unsupported, 1); // `]` first
        assertRefused(`[]`, unsupported, 1);
        assertRefused(`[^]`, unsupported, 2);
        assertRefused(`[a[b]`, unsupported, 2); // nested classes
        assertRefused(`[a&&b]`, unsupported, 2); // set operations
        assertRefused(`[a--b]`, unsupported, 2);
        assertRefused(`[\b]`, unsupported, 1);
        assertRefused(`[\d-z]`, unsupported, 3); // a range from a shorthand
        assertRefused(`^*`, unsupported, 1); // an assertion repeated
        assertRefused(`(?=a)+`, unsupported, 5);
    }
}

@("PortableRegex: what is no regular expression is invalid where it stands")
unittest
{
    with (Refusal)
    {
        assertRefused(`(a`, invalid, 2);
        assertRefused(`a)`, invalid, 1);
        assertRefused(`[a`, invalid, 2);
        assertRefused(`*a`, invalid, 0);
        assertRefused(`a|?`, invalid, 2);
        assertRefused(`a**`, invalid, 2);
        assertRefused(`a{2}{3}`, invalid, 4);
        assertRefused(`a{3,2}`, invalid, 1);
        assertRefused(`[z-a]`, invalid, 1);
        assertRefused(`a\`, invalid, 1);
        assertRefused(`\xG1`, invalid, 0);
        assertRefused(`(?<1n>a)`, invalid, 3);
        assertRefused(`(?<>a)`, invalid, 3);
        assertRefused(`(?<n>a)(?<n>b)`, invalid, 10);
        assertRefused(`(?Px)`, invalid, 3);
        assertRefused(`ж(`, invalid, 2, ""); // in code points, not UTF-8 bytes
    }
}

@("PortableRegex: flags i, s, m, each once")
unittest
{
    const re = PortableRegex.parse("a", "ims");
    assert(re.flags == RegexFlags(true, true, true));
    assert(PortableRegex.parse("a", "s").flags == RegexFlags(false, true, false));
    assert(PortableRegex.parse("a").flags == RegexFlags.init);
    assertRefused("a", Refusal.badFlag, 1, "ig");
    assertRefused("a", Refusal.badFlag, 1, "ii");
    assertRefused("a", Refusal.badFlag, 0, "x");
}

@("PortableRegex: capturing groups are numbered by their `(`, named ones known by name")
unittest
{
    const re = PortableRegex.parse(`(a(?<inner>b))(?:c)(?=d)(?P<last>e)`);
    assert(re.groupCount == 3);
    assert(re.groupNumber("inner").get == 2);
    assert(re.groupNumber("last").get == 3);
    assert(re.groupNumber("none").isNull);
    assert(PortableRegex.parse(`abc`).groupCount == 0);
}

@("complementOf: the code points out of the ranges, surrogates left out")
unittest
{
    assert(complementOf(digitRanges) == [ClassItem(0, '/'), ClassItem(':', 0xD7FF), ClassItem(0xE000, 0x10FFFF)]);
    assert(complementOf(null) == [ClassItem(0, 0xD7FF), ClassItem(0xE000, 0x10FFFF)]);
    assert(complementOf([ClassItem(0, 0x10FFFF)]) == null);
    assert(complementOf([ClassItem(0x10FFFF, 0x10FFFF)]) == [ClassItem(0, 0xD7FF), ClassItem(0xE000, 0x10FFFE)]);
}
