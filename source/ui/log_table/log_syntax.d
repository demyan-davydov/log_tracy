//! What is told apart in a text of a log: numbers (hex, times; a unit right after one stays usual), strings in quotes, the keys of
//! `key=value` and of JSON, addresses (IP, MAC, a URL), true/false/null. One pass over the text, no regular expressions, nothing allocated
//! but the spans. A word is told apart whole or not at all: an id of letters and digits (a hash, a UUID, `stream10`) stays usual, and so
//! does a dump of bytes or a fingerprint, where a `00` would be a number and the `de` next to it would not. The exception is a number with a
//! short word right after it, taken for its unit: the number alone is told apart, the 3 of `3gpp` too. The colors are ids of the look
//! (`LogColor`). Free of Sciter.
module ui.log_table.log_syntax;

import ptable.memory : Buffer;
import ptable_text.graphemes : plainBoundary;
import ptable_text.textstyle : Emphasis, StyleParser, StyleSpan, TextStyle;
import ui.log_table.log_look : LogColor;

import std.algorithm.comparison : min;

/// The parser of the texts of a log
final class LogSyntax : StyleParser
{
    bool parse(const(wchar)[] text, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
    {
        // a token that begins before `upTo` is read to its end past it
        auto scan = Scan(text);
        bool put(size_t from, size_t to, TextStyle style) { return LogSyntax.put(spans, min(from, upTo), min(to, upTo), style); }
        size_t done; // up to where the spans go
        for (size_t at = 0;;)
        {
            while (at < upTo && text[at] < 0x80 && !(kinds[text[at]] & Kind.starts))
                ++at;
            if (at >= upTo)
                break;
            const token = scan.tokenAt(at);
            const styleEnd = token.end - token.usualTail;
            if (token.style != usual && scan.betweenCharacters(at) && scan.betweenCharacters(styleEnd))
            {
                if (!put(done, at, usual))
                    return false;
                size_t rest = at; // of the token, after what it has inside
                if (token.style == stringStyle)
                {
                    const url = scan.urlInString(at, token.end);
                    if (url > at && (!put(at, at + 1, stringStyle) || !put(at + 1, url, urlStyle)))
                        return false;
                    rest = url;
                }
                if (!put(rest, styleEnd, token.style))
                    return false;
                done = styleEnd;
            }
            at = token.end;
        }
        return put(done, upTo, usual);
    }

    // Adds the part [`from`, `to`) in `style`: to the span before it if that is in the same style. False if there is no memory
    private static bool put(ref Buffer!StyleSpan spans, size_t from, size_t to, TextStyle style) nothrow
    {
        if (to == from)
            return true;
        if (spans.length && spans[][$ - 1].style == style)
        {
            spans[][$ - 1].end = cast(uint) to;
            return true;
        }
        return spans.put(StyleSpan(cast(uint) to, style));
    }
}

private enum usual = TextStyle.init;
private enum numberStyle = TextStyle(LogColor.syntaxNumber), stringStyle = TextStyle(LogColor.syntaxString),
    keyStyle = TextStyle(LogColor.syntaxKey), addressStyle = TextStyle(LogColor.syntaxAddress),
    urlStyle = TextStyle(LogColor.syntaxAddress, Emphasis.underlined), literalStyle = TextStyle(LogColor.syntaxLiteral);

// What a place of the text begins: where it ends and its style, the usual one for what is not told apart
private struct Token
{
    size_t end;
    TextStyle style;
    ubyte usualTail; // how much of its end stays usual: the unit of a number, read with it so that it begins no token of its own
}

static assert(Token.sizeof == 16); // returned for every word of every text drawn: 24 bytes made the parsing up to 13 % slower

// The reading of a text from its start on, a token after another. What was looked for ahead and not found is remembered, so that no text
// is read more than a few times over
private struct Scan
{
    private const(wchar)[] _text;
    private size_t _noString, _noChars; // up to here no " and no ' has an end on its line
    private size_t _noDump; // up to here the words are no dump: a row of them that is none has none in it

    this(const(wchar)[] text) pure nothrow @nogc @safe
    {
        _text = text;
    }

    // The token at `at`, a place where one may begin: not inside a word; the places asked go up. It takes a unit at least
    Token tokenAt(size_t at) nothrow @safe
    {
        const c = _text[at];
        if (c == '"')
            return opensString(at) ? quoted(at, _noString) : Token(at + 1);
        if (c == '\'')
            return at > 0 && isWord(_text[at - 1]) ? Token(at + 1) : quoted(at, _noChars); // don't
        if (c == '\\' && (unit(at + 1) == '"' || unit(at + 1) == '\''))
            return Token(at + 2); // an escaped quote begins no string
        if (c == '-')
            return isDigit(unit(at + 1)) && !(at > 0 && endsValue(_text[at - 1])) ? number(at, at + 1) : Token(at + 1);
        if (c == ':')
            return at > 0 && (isWord(_text[at - 1]) || _text[at - 1] == ':' || _text[at - 1] == '>') ? Token(at + 1) : orUnit(colonRow(at), at);
        if (!isWord(c))
            return Token(at + 1);
        if (isHex(c))
        {
            if (const end = dumpEnd(at))
                return Token(end);
            const row = colonRow(at);
            if (row.end)
                return row;
        }
        return isDigit(c) ? number(at, at) : name(at, at);
    }

    // `token`, or the unit at `at` alone if it is none
    private static Token orUnit(Token token, size_t at) pure nothrow @nogc @safe
    {
        return token.end ? token : Token(at + 1);
    }

    // Whether the " at `at` may begin a string: not one of inches or the end of a string whose start is cut off. Of a word only a letter alone
    // stands right before a string (L"...", b"...")
    private bool opensString(size_t at) const pure nothrow @nogc @safe
    {
        if (at == 0 || !isWord(_text[at - 1]))
            return true;
        return isLetter(_text[at - 1]) && (at == 1 || !isWord(_text[at - 2]));
    }

    // Whether no character as it is seen goes over `at`
    bool betweenCharacters(size_t at) const pure nothrow @nogc @safe
    {
        return at == 0 || at == _text.length || _text[at - 1] == '\n' || plainBoundary(_text[at - 1], _text[at]);
    }

    // The unit at `at`, 0 past the end
    private wchar unit(size_t at) const pure nothrow @nogc @safe
    {
        return at < _text.length ? _text[at] : '\0';
    }

    private bool wordAt(size_t at) const pure nothrow @nogc @safe
    {
        return at < _text.length && isWord(_text[at]);
    }

    // Where the URL right after the quote of the string [`at`, `end`) ends; `at` if there is none
    size_t urlInString(size_t at, size_t end) const nothrow @safe
    {
        if (!wordAt(at + 1))
            return at;
        const inside = name(at + 1, at + 1);
        return inside.style == urlStyle && inside.end < end && betweenCharacters(at + 1) && betweenCharacters(inside.end) ? inside.end : at;
    }

    // A string from the quote at `at` to the next one on its line not escaped, or the key of an object (`isKey`). None if a word follows the
    // next one: that begins a string of its own, this one has no pair. `none`: up to where such a quote is known to have no end
    private Token quoted(size_t at, ref size_t none) const pure nothrow @nogc @safe
    {
        if (at < none)
            return Token(at + 1);
        const quote = _text[at];
        size_t i = at + 1;
        while (i < _text.length && _text[i] != quote && _text[i] != '\n')
            i += _text[i] == '\\' && i + 1 < _text.length && _text[i + 1] != '\n' ? 2 : 1;
        if (unit(i) != quote)
        {
            none = i;
            return Token(at + 1);
        }
        const end = i + 1;
        if (wordAt(end))
            return Token(at + 1);
        return Token(end, isKey(at, end) ? keyStyle : stringStyle);
    }

    // Whether the string [`at`, `end`) is the key of an object: a colon follows it, and it stands after "{" or before a value of JSON (or None);
    // not a name a message quotes (`can't open "a.txt": no such file`, `"a.json": 3 errors`)
    private bool isKey(size_t at, size_t end) const pure nothrow @nogc @safe
    {
        size_t i = pastSpaces(end);
        if (unit(i) != ':' || unit(i + 1) == ':')
            return false;
        size_t before = at;
        while (before > 0 && isSpace(_text[before - 1]))
            --before;
        if (before > 0 && _text[before - 1] == '{')
            return true;
        i = pastSpaces(i + 1);
        const c = unit(i);
        if (c == '"' || c == '\'' || c == '{' || c == '[')
            return true;
        const from = i;
        if (isDigit(c) || (c == '-' && isDigit(unit(i + 1))))
            while (isWord(unit(i)) || unit(i) == '.' || unit(i) == '-' || unit(i) == '+')
                ++i;
        else
        {
            while (i - from < 6 && wordAt(i))
                ++i;
            if (!isLiteral(_text[from .. i]) && _text[from .. i] != "None"w)
                return false;
        }
        while (unit(i) == ' ' || unit(i) == '\t')
            ++i;
        const next = unit(i); // after a value: the next one, the end of the object, of the line or of the text
        return next == ',' || next == '}' || next == ']' || next == '\n' || next == '\r' || i == _text.length;
    }

    private size_t pastSpaces(size_t at) const pure nothrow @nogc @safe
    {
        while (at < _text.length && isSpace(_text[at]))
            ++at;
        return at;
    }

    // Where the dump of bytes that begins at `at` ends, 0 for none: three words at least of two hex digits each, or of four or eight, with a
    // letter somewhere; else they are numbers, but for a row of bytes that has a 0 before a digit or is long
    private size_t dumpEnd(size_t at) pure nothrow @nogc @safe
    {
        if (at < _noDump)
            return 0;
        size_t width, words, end = at;
        bool letters, padded;
        for (size_t i = at;;)
        {
            const start = i;
            bool letter;
            while (i - start <= 8 && isHex(unit(i)))
                letter |= !isDigit(_text[i++]);
            const length = i - start;
            if (words == 0 ? length != 2 && length != 4 && length != 8 : length != width)
                break;
            if (wordAt(i) || (isJoiner(unit(i)) && wordAt(i + 1)))
                break;
            width = length;
            letters |= letter;
            padded |= length == 2 && _text[start] == '0';
            ++words;
            end = i;
            while (unit(i) == ' ' && i - end < 2) // a dump may have a gap in its middle
                ++i;
            if (i == end)
                break;
        }
        if (words >= 3 && (letters || padded || (width == 2 && words >= 8)))
            return end;
        _noDump = end;
        return 0;
    }

    // The row of hex digits joined by colons that begins at `at`: a MAC or an IPv6 address, or a fingerprint, usual to its end (more groups
    // than an address has, or pairs with a letter among them that are no MAC). `Token.init`: none of them
    private Token colonRow(size_t at) const pure nothrow @nogc @safe
    {
        enum size_t most = 8; // the groups of an IPv6 address
        enum none = Token.init;
        size_t i = at, end = at, groups, pairs, gaps;
        bool letters, digits, digitFirst; // a hex letter, a digit somewhere; a group that begins with a digit: no name does
        if (unit(at) == ':') // "::1"
        {
            if (unit(at + 1) != ':')
                return none;
            i += 2;
            gaps = 1;
        }
        for (;;)
        {
            const start = i;
            while (i - start < 4 && isHex(unit(i)))
            {
                const digit = isDigit(_text[i++]);
                digits |= digit;
                letters |= !digit;
            }
            if (i == start)
                return none; // two colons with nothing after them
            if (unit(i) == '.' && (groups > 0 || gaps > 0))
            {
                const v4 = ipv4End(start);
                if (v4 && (gaps == 1 ? groups < 7 : gaps == 0 && groups == 6))
                    return Token(v4, addressStyle);
            }
            if (wordAt(i))
            {
                if (groups <= most)
                    return none;
                break; // a word after a long row: the row ends before it
            }
            ++groups;
            pairs += i - start == 2;
            digitFirst |= isDigit(_text[start]);
            end = i;
            const colons = unit(i) != ':' ? 0 : unit(i + 1) == ':' ? 2 : 1;
            if (colons == 0 || !isHex(unit(i + colons)))
                break;
            gaps += colons == 2;
            i += colons;
        }
        if (groups > most)
            return Token(end);
        if (unit(end) == '.' && wordAt(end + 1))
            return none; // it goes on as something else
        if (pairs == groups && gaps == 0 && groups > 3 && groups < most)
            return groups == 6 ? Token(end, addressStyle) : letters ? Token(end) : none;
        // a short one with no group a name can't be: only of the prefixes of the addresses of a link, of a group, of a private network
        const known = (_text[at] | 0x20) == 'f' && end > at + 4 && _text[at + 4] == ':' && (isDigit(_text[at + 1]) || isDigit(_text[at + 2]) || isDigit(_text[at + 3]));
        const ip = gaps == 0 ? groups == most && digits : gaps == 1 && groups < most && digits && (digitFirst || known || groups > 3);
        return ip ? Token(end, addressStyle) : none;
    }

    // Where the IPv4 address that begins at `at` ends, 0 if there is none
    private size_t ipv4End(size_t at) const pure nothrow @nogc @safe
    {
        size_t i = at;
        while (i - at < 16 && (isDigit(unit(i)) || (unit(i) == '.' && isDigit(unit(i + 1)))))
            ++i;
        return !wordAt(i) && isIpv4(_text[at .. i]) ? i : 0;
    }

    // The number that begins at `at`, its first digit at `first` (after a sign): hex; or digits joined by what joins those of a fraction, a
    // time (with its Z), a date, with a power after them, and a unit, which stays usual. An IPv4 address is told apart here. What goes on as a
    // word is one, and so is what "=" and a value follow: a key
    private Token number(size_t at, size_t first) const nothrow @safe
    {
        size_t i = first;
        if (_text[i] == '0' && (unit(i + 1) | 0x20) == 'x')
        {
            i += 2;
            while (isHex(unit(i)))
                ++i;
            return i > first + 2 && !wordAt(i) && !valueFollows(i) ? Token(i, numberStyle) : name(at, i);
        }
        size_t dots, dashes, colons;
        for (;; ++i)
        {
            while (isDigit(unit(i)))
                ++i;
            const c = unit(i);
            if (!isDigit(unit(i + 1)) || !(isJoiner(c) || c == '/' || (c == 'T' && dashes == 2)))
                break;
            dots += c == '.';
            dashes += c == '-';
            colons += c == ':';
        }
        if (dots == 3 && first == at && !wordAt(i) && isIpv4(_text[at .. i]))
            return Token(i, addressStyle);
        if ((unit(i) | 0x20) == 'e')
        {
            const signed = unit(i + 1) == '+' || unit(i + 1) == '-';
            size_t power = i + 1 + signed;
            const from = power;
            while (isDigit(unit(power)))
                ++power;
            if (power > from && (signed || dots == 1)) // 12e4 may be a part of a hash
                i = power;
        }
        if (colons > 0 && unit(i) == 'Z' && !wordAt(i + 1))
            ++i; // UTC: a part of the time, no unit
        const numberEnd = i;
        i = unitEnd(i, i - first == 1);
        const goesOn = wordAt(i) || (unit(i) != ':' && isJoiner(unit(i)) && wordAt(i + 1));
        return goesOn || valueFollows(i) ? name(at, i) : Token(i, numberStyle, cast(ubyte)(i - numberEnd));
    }

    // Where the unit of measure right after a number that ends at `at` ends: "%", or a word of up to `longestUnit` letters of any script. One of
    // hex letters only may be a part of a hash: it is a unit if it is one of `hexUnits`, and not where it makes a byte of the number of
    // `oneDigit` (3C). `at` if there is none, a longer word too
    private size_t unitEnd(size_t at, bool oneDigit) const pure nothrow @nogc @safe
    {
        if (unit(at) == '%')
            return at + 1;
        size_t i = at;
        bool hexOnly = true;
        while (i - at < longestUnit && wordAt(i) && !isDigit(_text[i]) && _text[i] != '_')
            hexOnly &= isHex(_text[i++]);
        if (i == at || wordAt(i))
            return at;
        if (!hexOnly)
            return i;
        if (oneDigit && i - at == 1)
            return at;
        foreach (known; hexUnits)
            if (_text[at .. i] == known)
                return i;
        return at;
    }

    private enum size_t longestUnit = 7; // minutes, seconds

    // The units of hex letters only; any other has a letter no hash has and needs no place here. No "F": it would cut ids of hex (12F, 8086F)
    private static immutable wstring[] hexUnits = ["A", "B", "C", "dB", "dBA"];

    // Whether "=" and a value right after it stand at `at`: the word before is a key. Not a comparison, an arrow, the end of base64
    private bool valueFollows(size_t at) const pure nothrow @nogc @safe
    {
        if (unit(at) != '=')
            return false;
        const next = unit(at + 1);
        return next != '=' && next != '~' && next != '>' && next > ' ';
    }

    // The word that begins at `at` and is one up to `i` at least: a URL if it is its scheme, a key if "=" and a value follow it, a literal
    private Token name(size_t at, size_t i) const nothrow @safe
    {
        for (;; ++i)
        {
            while (wordAt(i))
                ++i;
            if ((unit(i) != '.' && unit(i) != '-') || !wordAt(i + 1))
                break;
        }
        if (i == at) // a sign with no word after it
            return Token(at + 1);
        if (unit(i) == ':' && unit(i + 1) == '/' && unit(i + 2) == '/')
        {
            const end = urlEnd(i + 3);
            return end > i + 3 ? Token(end, urlStyle) : Token(i);
        }
        if (valueFollows(i))
            return Token(i, keyStyle);
        return Token(i, isLiteral(_text[at .. i]) ? literalStyle : usual);
    }

    // Where a URL ends whose part after "://" begins at `at`: at a space, a quote or an angle bracket, without the punctuation of the
    // sentence it is in; a closing bracket is of the sentence unless one opens in the URL
    private size_t urlEnd(size_t at) const pure nothrow @nogc @safe
    {
        size_t i = at;
        bool opens;
        for (; i < _text.length; ++i)
        {
            const c = _text[i];
            if (c <= ' ' || c == '"' || c == '\'' || c == '<' || c == '>' || c == '\\' || c == 0x7F)
                break;
            opens |= c == '(' || c == '[' || c == '{';
        }
        while (i > at && (isEndMark(_text[i - 1]) || (!opens && isClosing(_text[i - 1]))))
            --i;
        return i;
    }
}

// What a unit of ASCII is, looked up: these are asked of every unit of every text drawn
private enum Kind : ubyte
{
    digit = 1,
    letter = 2,
    hex = 4,
    word = 8, // a letter, a digit, "_"
    starts = 16, // a token that may be told apart begins with it
}

private immutable ubyte[128] kinds = () {
    ubyte[128] table;
    foreach (c; '0' .. '9' + 1)
        table[c] = Kind.digit | Kind.hex | Kind.word | Kind.starts;
    foreach (c; 'a' .. 'z' + 1)
        table[c] = table[c - 0x20] = Kind.letter | Kind.word | Kind.starts | (c <= 'f' ? Kind.hex : 0);
    table['_'] = Kind.word | Kind.starts;
    foreach (c; `"'\\-:`)
        table[c] = Kind.starts;
    return table;
}();

private bool isDigit(wchar c) pure nothrow @nogc @safe
{
    return c < 0x80 && (kinds[c] & Kind.digit);
}

private bool isLetter(wchar c) pure nothrow @nogc @safe
{
    return c < 0x80 && (kinds[c] & Kind.letter);
}

private bool isHex(wchar c) pure nothrow @nogc @safe
{
    return c < 0x80 && (kinds[c] & Kind.hex);
}

// A letter of any script, a digit, "_"
private bool isWord(wchar c) pure nothrow @nogc @safe
{
    import std.uni : isAlpha;

    return c < 0x80 ? (kinds[c] & Kind.word) != 0 : isAlpha(c);
}

// What may join the parts of one number or word
private bool isJoiner(wchar c) pure nothrow @nogc @safe
{
    return c == '.' || c == ':' || c == '-';
}

// Whether a "-" after `c` is no sign of the number that follows
private bool endsValue(wchar c) pure nothrow @nogc @safe
{
    return isWord(c) || c == ')' || c == ']' || c == '-';
}

// A space of JSON
private bool isSpace(wchar c) pure nothrow @nogc @safe
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

private bool isEndMark(wchar c) pure nothrow @nogc @safe
{
    return c == '.' || c == ',' || c == ';' || c == ':' || c == '!' || c == '?';
}

private bool isClosing(wchar c) pure nothrow @nogc @safe
{
    return c == ')' || c == ']' || c == '}';
}

private bool isLiteral(const(wchar)[] word) pure nothrow @nogc @safe
{
    static bool same(const(wchar)[] word, wstring literal)
    {
        foreach (i, c; word)
            if ((c | 0x20) != literal[i])
                return false;
        return true;
    }

    return word.length == 4 ? same(word, "true"w) || same(word, "null"w) : word.length == 5 && same(word, "false"w);
}

// Digits joined by three dots among others: four numbers up to 255, a port or the length of a prefix after them
private bool isIpv4(const(wchar)[] digits) pure nothrow @nogc @safe
{
    size_t groups = 1, length;
    uint value;
    foreach (i, c; digits)
    {
        if (isDigit(c))
        {
            value = value * 10 + (c - '0');
            if (++length > 3 || value > 255)
                return false;
        }
        else if (groups == 4)
            return (c == ':' || c == '/') && !hasJoiner(digits[i + 1 .. $]);
        else if (c != '.')
            return false;
        else
        {
            ++groups;
            length = 0;
            value = 0;
        }
    }
    return groups == 4;
}

private bool hasJoiner(const(wchar)[] digits) pure nothrow @nogc @safe
{
    foreach (c; digits)
        if (!isDigit(c))
            return true;
    return false;
}

version (unittest)
{
    import ptable.memory : mallocAllocator;

    private StyleSpan[] spansOf(const(wchar)[] text)
    {
        auto spans = Buffer!StyleSpan(mallocAllocator());
        assert((new LogSyntax).parse(text, text.length, spans));
        return spans[].dup;
    }

    // The parts of `text` that are not usual, each as a letter of its kind and its text: "n:12"
    private string[] told(const(wchar)[] text)
    {
        import std.conv : to;

        string[] parts;
        uint start;
        foreach (span; spansOf(text))
        {
            string kind;
            switch (span.style.color)
            {
            case LogColor.none: break;
            case LogColor.syntaxNumber: kind = "n"; break;
            case LogColor.syntaxString: kind = "s"; break;
            case LogColor.syntaxKey: kind = "k"; break;
            case LogColor.syntaxAddress: kind = span.style.has(Emphasis.underlined) ? "url" : "a"; break;
            case LogColor.syntaxLiteral: kind = "l"; break;
            default: kind = "?"; break;
            }
            if (kind.length)
                parts ~= kind ~ ":" ~ text[start .. span.end].to!string;
            start = span.end;
        }
        return parts;
    }
}

@("LogSyntax: numbers: whole ones, fractions, signed, hex, times and dates each as one, a unit after one is usual")
unittest
{
    assert(told("took 12 of 3.5, -7") == ["n:12", "n:3.5", "n:-7"]);
    assert(told("at 0x1F, 0XdeadBEEF") == ["n:0x1F", "n:0XdeadBEEF"]);
    assert(told("12ms 64KB 50% 5s") == ["n:12", "n:64", "n:50", "n:5"]);
    assert(told("1.5e-3 2.0E+10") == ["n:1.5e-3", "n:2.0E+10"]);
    assert(told("12:34:56.789 2026-12-26 2026/12/26") == ["n:12:34:56.789", "n:2026-12-26", "n:2026/12/26"]);
    assert(told("2026-12-26T10:20:30.123Z") == ["n:2026-12-26T10:20:30.123Z"]);
    assert(told("at 12:30:45Z, 5Z") == ["n:12:30:45Z", "n:5"], "the Z of a time is a part of it");
    assert(told("(5) [6] <7> #8 9.") == ["n:5", "n:6", "n:7", "n:8", "n:9"]);
    assert(told("main.cpp:120") == ["n:120"]);
}

@("LogSyntax: a short word of letters after a number is its unit, one of hex letters only where it is a known one")
unittest
{
    assert(told("512B 25C 3.5A 10dB 40dBA -70dBm") == ["n:512", "n:25", "n:3.5", "n:10", "n:40", "n:-70"]);
    assert(told("[1A, 2B, 3C, 4D] 0C 7F") == [], "bytes");
    assert(told("5min 60fps 900rpm 9600bps 100Mbps 8KiB 5MHz") == ["n:5", "n:60", "n:900", "n:9600", "n:100", "n:8", "n:5"]);
    assert(told("speed: 0mm/s heading: 0.0deg 5deg") == ["n:0", "n:0.0", "n:5"], "a unit of any name, a compound one");
    assert(told("5kPa 64bit 1.5e-3V 1.2beta 5seconds") == ["n:5", "n:64", "n:1.5e-3", "n:1.2", "n:5"]);
    assert(told("10µs 10мс 5Ω"w) == ["n:10", "n:10", "n:5"], "letters of any script");
    assert(told("3gpp") == ["n:3"], "a short word after a number is taken for a unit");
    assert(told("12F#0011 8086F") == ["n:0011"], "hex without 0x");
    assert(told("1a 12de 4abc 12.5abc 12B-7 5x2 5_ms 12abcdefgh 5kilobytes") == [], "ids, a word too long");
}

@("LogSyntax: before = and a value a word is a key, one that begins with a number or is one too")
unittest
{
    assert(told("1stBoot=1 lastBoot=2") == ["k:1stBoot", "n:1", "k:lastBoot", "n:2"]);
    assert(told("k=10ms 10ms=5 35=D 0x1F=on") == ["k:k", "n:10", "k:10ms", "n:5", "k:35", "k:0x1F"]);
    assert(told("5ms== 5ms= 5 = 6") == ["n:5", "n:5", "n:5", "n:6"], "no value right after it");
}

@("LogSyntax: a word of letters and digits is taken whole: an id, a hash, a UUID, a version have no numbers in them")
unittest
{
    foreach (text; ["stream10"w, "c4a94898-6769-4257-a860-3ecdf93b0af7"w, "6769a948-6769-4257-a860-3ecdf93b0af7"w, "1a2b3c4d"w, "v1.2.3"w,
        "foo_12"w, "stream10-5"w, "0x"w, "0xZZ"w, "python3.11"w])
        assert(told(text) == [], "a part of a word told apart");
}

@("LogSyntax: strings in quotes, an escaped quote inside; a quote with no end and an apostrophe are none")
unittest
{
    assert(told(`say "hello 12" now`) == [`s:"hello 12"`]);
    assert(told(`"a \" b" c`) == [`s:"a \" b"`]);
    assert(told(`open 'my file' ok`) == [`s:'my file'`]);
    assert(told("don't, can't 5") == ["n:5"], "apostrophes");
    assert(told(`an open " quote 5`) == ["n:5"]);
    assert(told("a \"b\nc\" 5") == ["n:5"], "a string does not go over a line break");
    assert(told(`""`) == [`s:""`]);
}

@("LogSyntax: a quote right after a word opens no string and one right before a word closes none: a quote without a pair does not swap the text and the strings after it")
unittest
{
    assert(told(`size 5" and 6" of "x"`) == ["n:5", "n:6", `s:"x"`], "inches");
    assert(told(`the rest of a value" id="x" n=5`) == ["k:id", `s:"x"`, "k:n", "n:5"], "the start of the text is cut");
    assert(told(`msg "cut, id=5 name="x"`) == ["k:id", "n:5", "k:name", `s:"x"`]);
    assert(told(`L"wide" b"raw" ("a")`) == [`s:"wide"`, `s:"raw"`, `s:"a"`], "the letter of a kind of string");
}

@("LogSyntax: a URL at the start of a string is underlined, the rest of the string is a string")
unittest
{
    assert(told(`get "https://a.b/c?d=1" 5`) == [`s:"`, "url:https://a.b/c?d=1", `s:"`, "n:5"]);
    assert(told(`'http://x.y/z is down'`) == ["s:'", "url:http://x.y/z", "s: is down'"]);
    assert(told(`{"url":"http://x.y/"}`) == [`k:"url"`, `s:"`, "url:http://x.y/", `s:"`]);
    assert(told(`"see http://x.y"`) == [`s:"see http://x.y"`] && told(`"http://"`) == [`s:"http://"`]);
}

@("LogSyntax: the keys of key=value and of JSON, the values by their own kind")
unittest
{
    assert(told("user=bob id=42 a.b-c=x") == ["k:user", "k:id", "n:42", "k:a.b-c"]);
    assert(told(`name="a b"`) == ["k:name", `s:"a b"`]);
    assert(told(`{"id":42,"name" : "x","on":true,"p":null}`)
        == [`k:"id"`, "n:42", `k:"name"`, `s:"x"`, `k:"on"`, "l:true", `k:"p"`, "l:null"]);
    assert(told("a==b x!=y c>=d") == [], "a comparison has no key");
    assert(told("aGVsbG8= QUJD=") == [], "base64 ends so: no value after it");
    assert(told("offset=-5") == ["k:offset", "n:-5"]);
    assert(told("a=>b, x => 5") == ["n:5"], "an arrow is no value");
}

@("LogSyntax: a name in quotes before a colon is a key where JSON has one: after a bracket or a comma, or before a value of JSON")
unittest
{
    assert(told(`can't open "a.txt": No such file`) == [`s:"a.txt"`]);
    assert(told(`user 'bob': access denied`) == ["s:'bob'"]);
    assert(told(`can't open "a", "b": no such file`) == [`s:"a"`, `s:"b"`], "a list of names");
    assert(told(`can't parse "a.json": 3 errors`) == [`s:"a.json"`, "n:3"] && told(`"a": null pointer`) == [`s:"a"`, "l:null"]);
    assert(told(`{'a': None, 'b' : None, "c": 'x', "d":1.5e-3 }`) == ["k:'a'", "k:'b'", `k:"c"`, "s:'x'", `k:"d"`, "n:1.5e-3"], "an object of Python");
    assert(told(`"a": 1`) == [`k:"a"`, "n:1"] && told(`"a": -1`) == [`k:"a"`, "n:-1"] && told(`"a": "b"`) == [`k:"a"`, `s:"b"`]);
    assert(told(`"a": {`) == [`k:"a"`] && told(`"a":[]`) == [`k:"a"`] && told(`"a": true`) == [`k:"a"`, "l:true"]);
}

@("LogSyntax: addresses: IP with a port, MAC, IPv6; a URL is underlined, without the punctuation after it")
unittest
{
    assert(told("from 192.168.0.1 to 10.0.0.2:8080") == ["a:192.168.0.1", "a:10.0.0.2:8080"]);
    assert(told("mac 00:1a:2b:3c:4d:5e, de:ad:be:ef:00:01") == ["a:00:1a:2b:3c:4d:5e", "a:de:ad:be:ef:00:01"]);
    assert(told("on fe80::1ff:fe23:4567:890a") == ["a:fe80::1ff:fe23:4567:890a"]);
    assert(told("get https://a.b/c?d=1&e=2.") == ["url:https://a.b/c?d=1&e=2"]);
    assert(told("(see http://x.y/z)") == ["url:http://x.y/z"]);
    assert(told("http://") == [], "a scheme alone");
    assert(told("1.2.3") == ["n:1.2.3"] && told("1.2.3.4.5") == ["n:1.2.3.4.5"], "no address");
}

@("LogSyntax: a short IPv6 address: one that begins with two colons, or ends in an IPv4 one; a scope of a program is none")
unittest
{
    assert(told("on ::1, [::1]:443") == ["a:::1", "a:::1", "n:443"]);
    assert(told("from ::ffff:10.0.0.1 to 64:ff9b::10.0.0.1") == ["a:::ffff:10.0.0.1", "a:64:ff9b::10.0.0.1"]);
    assert(told("fe80::1 cafe::1 2001:db8::ff00:42:8329 fe80::a:b:c:d1") == ["a:fe80::1", "a:cafe::1", "a:2001:db8::ff00:42:8329", "a:fe80::a:b:c:d1"]);
    assert(told("::ffff:10.0.0.300 fe80::1.") == ["n:10.0.0.300", "a:fe80::1"], "a wrong IPv4 one, the end of a sentence");
    assert(told("ff02::fb, fe80::be fd12::a") == ["a:ff02::fb", "a:fe80::be", "a:fd12::a"], "no group begins with a digit");
    assert(told("ab::c1 face::b1 a::b1 std::a1 T<x>::c1 add::dead::b2 ::add") == [], "names");
}

@("LogSyntax: a row of bytes joined by colons is a MAC only of six of them: a fingerprint stays usual, to its end")
unittest
{
    assert(told("SHA1 DE:AD:BE:EF:FE:ED:CA:FE:BA:BE:AA:BB:CC:DD:EE:FF:00:11:22:33 5") == ["n:5"]);
    assert(told("MD5 de:ad:be:ef:fe:ed:ca:fe:ba:be:aa:bb:cc:dd:ee:ff, x=1") == ["k:x", "n:1"]);
    assert(told("de:ad:be:ef:00:01:02 5") == ["n:5"], "seven");
    assert(told("10:20:30 00:10") == ["n:10:20:30", "n:00:10"], "times");
}

@("LogSyntax: true, false and null as whole words, in any case")
unittest
{
    assert(told("true False NULL") == ["l:true", "l:False", "l:NULL"]);
    assert(told("truethy untrue is_null null_ptr") == []);
    assert(told("on=true;") == ["k:on", "l:true"]);
}

@("LogSyntax: a dump of bytes stays usual, its digits are no numbers; two numbers of two digits are")
unittest
{
    assert(told("rx 00 de ad 12 ff 00 end 5") == ["n:5"]);
    assert(told("00 00 00 00") == []);
    assert(told("4865 6c6c 6f20 0000") == []);
    assert(told("deadbeef 00000000 00000001") == []);
    assert(told("of 12 34") == ["n:12", "n:34"]);
    assert(told("in 2024 2025 2026") == ["n:2024", "n:2025", "n:2026"], "four digits with no letter anywhere: numbers");
    assert(told("of 10 20 30") == ["n:10", "n:20", "n:30"], "two digits: a dump has a letter or a 0 before a digit");
    assert(told("rx 10 20 0a") == [] && told("rx 10 20 03") == [] && told("rx 10 20 30 40 50 60 70 80") == [], "or is long");
}

@("LogSyntax: the spans go one after another over all of the text, none into a character as it is seen")
unittest
{
    import ptable_text.graphemes : graphemeAt;

    foreach (text; [""w, "\n"w, "a\nb\n"w, "id=5\r\nn=6"w, "x\n\n\"a\" 5"w, "5\u0301 6"w, "5\uFE0F\u20E3"w, "k=\U0001F1E9\U0001F1EA 5"w,
        "\u200D5"w, "\"e\"\u0301"w, "true\u0301"w, "\"http://a\u0301\" "w, "\"\u0301http://a\""w])
    {
        const spans = spansOf(text);
        assert(text.length == 0 ? spans.length == 0 : spans[$ - 1].end == text.length, "all of the text");
        uint start;
        foreach (span; spans)
        {
            assert(span.end > start);
            if (span.end < text.length)
                assert(graphemeAt(text, span.end)[0] == span.end, "a character cut");
            start = span.end;
        }
    }
}

@("LogSyntax: the start of a text is told apart as in the whole of it: a string, a key, a word that end past the part asked for")
unittest
{
    const text = `{"id":42, "text":"5 of id=7 \"x\"", ip=10.0.0.1 "http://a.b/c" 12 34 ab 10ms 5kPa=1 open " 0x1F`w;
    TextStyle[] styles; // of each unit
    foreach (span; spansOf(text))
        while (styles.length < span.end)
            styles ~= span.style;
    foreach (upTo; 0 .. text.length + 1)
    {
        auto spans = Buffer!StyleSpan(mallocAllocator());
        assert((new LogSyntax).parse(text, upTo, spans));
        uint start;
        foreach (span; spans[])
        {
            assert(span.end > start && span.end <= upTo);
            foreach (style; styles[start .. span.end])
                assert(style == span.style);
            start = span.end;
        }
        assert(start == upTo, "all of the part");
    }
}

@("LogSyntax: a long text of quotes, numbers or hex words with no end to them takes a time by its length, not by its square")
unittest
{
    import core.time : MonoTime;
    import std.array : replicate;
    import std.format : format;

    static double timeOf(const(wchar)[] text)
    {
        const started = MonoTime.currTime;
        spansOf(text);
        return (MonoTime.currTime - started).total!"nsecs";
    }

    foreach (part; ["'a "w, "\" \\"w, "1234 "w, "12345678 "w, "a:"w, "1:"w, "1."w, "1-"w, "0a "w, "a://"w, "{"w, "ab:"w, "::a"w, "'a'b"w, "\"a "w,
        "\"a\":"w, "\"a://"w, "12 "w, "a:b:c:x"w])
    {
        // four times the text takes four times the time, sixteen by its square: a machine busy with something else spoils some of the tries, not all
        const text = part.replicate(40_000);
        double least = double.infinity;
        for (size_t tries; tries < 10 && least >= 8; ++tries)
        {
            const ratio = timeOf(text) / timeOf(text[0 .. $ / 4]);
            if (ratio < least)
                least = ratio;
        }
        assert(least < 8, format!"%s: %s times"(part, least));
    }
}
