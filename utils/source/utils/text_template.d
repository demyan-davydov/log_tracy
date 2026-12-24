//! The template of a text: its variable values (numbers, hex, base64) replaced by `#`, so
//! that `Retry 3 of 5 for id=48716` and `Retry 4 of 5 for id=1` are one message,
//! `Retry # of # for id=#`. A word is ASCII letters and digits, `_` and any code unit past
//! ASCII. A word of hex digits is `#` when a digit is among them, when `0x` is before them,
//! when it has 8 letters or more (`deadbeef`, `FFFFFFFF`) or when it has 6 letters after a `#`
//! (a colour, `#ABCDEF`); in another word each run of digits is `#` (`id48716` is `id#`,
//! `eth0` is `eth#`); another word without digits stays (`added`, `decade`). A run of base64 (20
//! units or more of letters, digits, `+`, `/`, `_`, `-`, `=` at its end with no word after, of
//! mixed kinds) is one `#`, unless a word of a name shows in it (5 small letters or 6 capitals in
//! a row, as in `getStatPr5ST3Attribute`) and no `=` at its end or `+` says otherwise; the `=` of
//! `key=value` ends no run. A run is tried first, at each word that may start one; the rules of
//! words apply to the rest (another word without digits stays). A run starts at a
//! word and goes on through `/`, `+`, `-`, so it may hold several words; the words of a run
//! that is not base64 are read as words, none starts a run of its own (`Library/aHR0cHM6...`
//! keeps its tail: a text is read once, never again from each word). Read by code units,
//! never decoded. Given unit by unit as it is read (templateUnits: the key of a group writes it,
//! no text built per record), each place of a value told by the slice it replaced (to sum up the
//! values of a place), written out only for what is shown (templateText).
module utils.text_template;

//! @returns the template of `text`
wstring templateText(scope const(wchar)[] text) pure nothrow @safe
{
    wchar[] result;
    result.reserve(text.length);
    templateUnits!((wchar unit) { result ~= unit; })(text);
    return (() @trusted => cast(wstring) result)();
}

//! @brief Gives `sink` the code units of the template of `text`, in order: what templateText
//! writes, without building it; and `place(start, end)` the slice `text[start .. end]` of each
//! value, just before the `#` that replaces it: a run of digits, a hex word (with its `0x`), the
//! letters of a colour (not its `#`, a unit of the text), a run of base64 (with its `=`).
//! A `sink` that returns a bool stops it by false: the rest of the text is not read
void templateUnits(alias sink, alias place = noPlace)(scope const(wchar)[] text)
{
    size_t i = 0;
    size_t notBase64Until = 0; // a run up to there was not base64: a word inside it starts none
    while (i < text.length)
    {
        if (!isWordUnit(text[i]))
        {
            mixin(put!("text[i++]", "return;"));
            continue;
        }
        if (i >= notBase64Until)
        {
            const run = runOf(text[i .. $]);
            if (isBase64(text[i .. i + run]))
            {
                place(i, i + run);
                mixin(put!("'#'", "return;"));
                i += run;
                continue;
            }
            notBase64Until = i + run;
        }
        size_t end = i;
        while (end < text.length && isWordUnit(text[end]))
            ++end;
        if (!templateOfWord!(sink, place)(text[i .. end], i, i > 0 && text[i - 1] == '#'))
            return;
        i = end;
    }
}

// No place told: the key of a group needs the units alone
private void noPlace(size_t, size_t) pure nothrow @nogc @safe
{
}

// The code that gives `unit` to `sink` and does `stop` when the sink says so (one that returns nothing never does).
// Mixed in, no function: one more template between a lambda and its call has the closure of the lambda allocated by the GC
private enum put(string unit, string stop) = "static if (is(typeof(sink(wchar.init)) == bool)) { if (!sink(" ~ unit
    ~ ")) " ~ stop ~ " } else sink(" ~ unit ~ ");";

// The template of one word, `at` in its text; `afterHash`: a `#` is before it. @returns whether to go on
private bool templateOfWord(alias sink, alias place)(scope const(wchar)[] word, size_t at, bool afterHash)
{
    if (isHexValue(word, afterHash))
    {
        place(at, at + word.length);
        mixin(put!("'#'", "return false;"));
        return true;
    }
    size_t k = 0;
    while (k < word.length)
    {
        if (!isDigit(word[k]))
        {
            mixin(put!("word[k++]", "return false;"));
            continue;
        }
        size_t end = k;
        while (end < word.length && isDigit(word[end]))
            ++end;
        place(at + k, at + end);
        mixin(put!("'#'", "return false;"));
        k = end;
    }
    return true;
}

// true for a word that is a hex value: hex digits only, with a digit among them, `0x` before them, 8 of them or more,
// or 6 after a `#` (`afterHash`)
private bool isHexValue(scope const(wchar)[] word, bool afterHash) pure nothrow @nogc @safe
{
    const prefixed = word.length > 2 && word[0] == '0' && (word[1] == 'x' || word[1] == 'X');
    if (prefixed)
        word = word[2 .. $];
    bool digit = false;
    foreach (unit; word)
    {
        if (isDigit(unit))
            digit = true;
        else if (!((unit >= 'a' && unit <= 'f') || (unit >= 'A' && unit <= 'F')))
            return false;
    }
    return digit || prefixed || word.length >= 8 || (afterHash && word.length == 6);
}

// The rule of a run of base64 (isBase64)
private enum
{
    minRun = 20, // units of a run at least
    minDigits = 2, // digits in it at least
    minChangesPer5 = 2, // a share: changes of the kind of a unit (digit, small, capital) at least, 2 of 5 units
    nameSmalls = 5, // small letters in a row: a word of a name
    nameCapitals = 6, // capitals in a row: a word of a name
}

// The length of a run of base64 units at the start of a text: letters, digits, `+`, `/`, `_`, `-`, then `=` with no
// unit of a word after them (the `=` of `key=value` is not one)
private size_t runOf(scope const(wchar)[] text) pure nothrow @nogc @safe
{
    size_t end = 0;
    while (end < text.length && isRunUnit(text[end]))
        ++end;
    size_t padded = end;
    while (padded < text.length && text[padded] == '=')
        ++padded;
    return padded < text.length && isWordUnit(text[padded]) ? end : padded;
}

// true for a run that is base64: minRun units or more; small letters, capitals and minDigits digits at least; the kind
// of a unit changing at minChangesPer5 of 5 of them at least; a `=` at its end, a `+`, or no word of a name in it
// (nameSmalls small letters or nameCapitals capitals in a row)
private bool isBase64(scope const(wchar)[] run) pure nothrow @nogc @safe
{
    if (run.length < minRun)
        return false;
    bool plus;
    foreach (unit; run)
        plus |= unit == '+';
    const nameDecides = run[$ - 1] != '=' && !plus; // a word of a name says no at once
    enum Kind { other, digit, small, capital }
    size_t smalls, capitals, digits, changes, counted, smallRow, capitalRow;
    Kind last = Kind.other;
    foreach (unit; run)
    {
        const kind = isDigit(unit) ? Kind.digit : unit >= 'a' && unit <= 'z' ? Kind.small
            : unit >= 'A' && unit <= 'Z' ? Kind.capital : Kind.other;
        smallRow = kind == Kind.small ? smallRow + 1 : 0;
        capitalRow = kind == Kind.capital ? capitalRow + 1 : 0;
        if (nameDecides && (smallRow >= nameSmalls || capitalRow >= nameCapitals))
            return false;
        if (kind == Kind.other)
            continue;
        smalls += kind == Kind.small;
        capitals += kind == Kind.capital;
        digits += kind == Kind.digit;
        changes += last != Kind.other && kind != last;
        last = kind;
        ++counted;
    }
    return smalls && capitals && digits >= minDigits && changes * 5 >= counted * minChangesPer5;
}

private bool isDigit(wchar unit) pure nothrow @nogc @safe
{
    return unit >= '0' && unit <= '9';
}

private bool isWordUnit(wchar unit) pure nothrow @nogc @safe
{
    return unit >= 0x80 || (asciiClass[unit] & wordClass) != 0;
}

private bool isRunUnit(wchar unit) pure nothrow @nogc @safe
{
    return unit < 0x80 && (asciiClass[unit] & runClass) != 0;
}

// What an ASCII unit is: of a word (letters, digits, `_`), of a run of base64 (those and `+`, `/`, `-`)
private enum ubyte wordClass = 1, runClass = 2;

private immutable ubyte[0x80] asciiClass = () {
    ubyte[0x80] table;
    foreach (unit; 0 .. 0x80)
    {
        const alnum = (unit >= '0' && unit <= '9') || (unit >= 'a' && unit <= 'z') || (unit >= 'A' && unit <= 'Z');
        if (alnum || unit == '_')
            table[unit] = wordClass | runClass;
        else if (unit == '+' || unit == '/' || unit == '-')
            table[unit] = runClass;
    }
    return table;
}();

@("templateText: numbers and hex values are #, other words of letters only stay")
unittest
{
    assert(templateText("Retry 3 of 5 for id=48716"w) == "Retry # of # for id=#"w);
    assert(templateText("Retry 4 of 5 for id=1"w) == "Retry # of # for id=#"w);
    assert(templateText("addr 0x1F3a, crc a3f9, magic deadbeef"w) == "addr #, crc #, magic #"w);
    assert(templateText("eth0 up, id48716, v2_build3"w) == "eth# up, id#, v#_build#"w);
    assert(templateText("took 3.14 s, delta -5"w) == "took #.# s, delta -#"w);
    assert(templateText("uuid 123e4567-e89b-12d3"w) == "uuid #-#-#"w);
    assert(templateText("added face"w) == "added face"w);
    assert(templateText("0x"w) == "#x"w);
    assert(templateText(""w) == ""w);
}

@("templateText: hex of letters only is # from 8 letters, shorter words stay")
unittest
{
    assert(templateText("fill FFFFFFFF, magic cafebabe, mask FAFFFFFFFFFE"w) == "fill #, magic #, mask #"w);
    assert(templateText("decade, acceded, faded, Dead Beef"w) == "decade, acceded, faded, Dead Beef"w);
    assert(templateText("deadbeefs"w) == "deadbeefs"w);
}

@("templateText: a word after 0x is # whatever its hex digits")
unittest
{
    assert(templateText("mask 0xFF, 0Xdeadbeef, 0xa, 0x1F"w) == "mask #, #, #, #"w);
    assert(templateText("0x, 0xZZ, 0xFFg"w) == "#x, #xZZ, #xFFg"w);
}

@("templateText: 6 hex letters after # are # (a colour), fewer or more stay")
unittest
{
    assert(templateText("color #ABCDEF, #FF00AA, #faced, #accedes"w) == "color ##, ##, #faced, #accedes"w);
    assert(templateText("ABCDEF #-ABCDEF"w) == "ABCDEF #-ABCDEF"w);
}

@("templateText: a run of base64 is #, names of code stay")
unittest
{
    assert(templateText("jwt eyJhbGciOiJIUzI1NiJ9.x"w) == "jwt #.x"w);
    assert(templateText("key M0f154drk2GRqKwTfbSNtsMStaq3NxN59y298+y3TUU= end"w) == "key # end"w);
    assert(templateText("place ChIJQUy4DmtRqEcRnq_hGer9Ak8"w) == "place #"w);
    assert(templateText("url=aHR0cHM6Ly9xdWlja2FwcHBrZy5ibG9i"w) == "url=#"w);
    // names: a word of 5 small letters or of 6 capitals, too short, no capital, few changes of kind
    assert(templateText("getStWhlAnglStatPr5ST3Attribute"w) == "getStWhlAnglStatPr#ST#Attribute"w);
    assert(templateText("CIRaw2PosUTCGNSSPr6ST3"w) == "CIRaw#PosUTCGNSSPr#ST#"w);
    assert(templateText("aB3dE5fG7h"w) == "aB#dE#fG#h"w);
    assert(templateText("123e4567-e89b-12d3-a456-426614174000"w) == "#-#-#-#-#"w);
    assert(templateText("/System/Library/Frameworks2/X11/Data3"w) == "/System/Library/Frameworks#/X#/Data#"w);
    assert(templateText("com_apple_MobileAsset/9ebe8df2b81b6d9d8d8453e6"w) == "com_apple_MobileAsset/#"w);
}

@("templateText: a = followed by a word ends no run of base64: a key of key=value keeps its words")
unittest
{
    assert(templateText("someVeryLongKey12AB=5"w) == "someVeryLongKey#AB=#"w);
    // guards, true before the rule too: a = then no word ends a run, a run after key= is one
    assert(templateText("key M0f154drk2GRqKwTfbSNtsMStaq3NxN59y298+y3TUU=&x=1"w) == "key #&x=#"w, "= then no word");
    assert(templateText("tok=aGVsbG8gd29ybGQgaGVsbG8gd29ybGQ= end"w) == "tok=# end"w);
}

@("templateText: a word inside a run that is not base64 is read as a word, starts no run")
unittest
{
    // the run starts at Library, a word of a name: its tail, base64 alone, keeps its words
    assert(templateText("Library/aHR0cHM6Ly9xdWlja2FwcHBrZy5ibG9i"w) == "Library/aHR#cHM#Ly#xdWlja#FwcHBrZy#ibG#i"w);
    assert(templateText("at aHR0cHM6Ly9xdWlja2FwcHBrZy5ibG9i"w) == "at #"w);
}

@("templateText: code units past ASCII are part of a word, surrogates left whole")
unittest
{
    assert(templateText("ошибка42 в блоке 7"w) == "ошибка# в блоке #"w);
    assert(templateText("😀1 x"w) == "😀# x"w);
}

@("templateUnits: the units of the template, as templateText writes them")
unittest
{
    wchar[] units;
    templateUnits!((wchar unit) { units ~= unit; })("Retry 3 of 5 for id=48716"w);
    assert(units == "Retry # of # for id=#"w && units == templateText("Retry 3 of 5 for id=48716"w));
}

@("templateUnits: each place of a value told by the slice of the text it replaced, before its #")
unittest
{
    static string[] placesOf(wstring text)
    {
        import std.conv : to;

        string[] seen;
        templateUnits!((wchar unit) { if (unit == '#') seen ~= "#"; },
            (size_t start, size_t end) { seen ~= text[start .. end].to!string; })(text);
        return seen;
    }

    assert(placesOf("id48716 at 3.14"w) == ["48716", "#", "3", "#", "14", "#"], "runs of digits in a word");
    assert(placesOf("addr 0x1F3a, magic deadbeef"w) == ["0x1F3a", "#", "deadbeef", "#"], "a hex word, 0x with it");
    assert(placesOf("color #ABCDEF"w) == ["#", "ABCDEF", "#"], "a colour: its letters, the # before them a unit");
    assert(placesOf("key M0f154drk2GRqKwTfbSNtsMStaq3NxN59y298+y3TUU= end"w)
        == ["M0f154drk2GRqKwTfbSNtsMStaq3NxN59y298+y3TUU=", "#"], "a run of base64 whole");
    assert(placesOf("no values here"w) == [], "no place");
}

@("templateUnits: a sink that returns false stops it, inside a word too")
unittest
{
    wchar[] units;
    size_t places;
    templateUnits!((wchar unit) { units ~= unit; return units.length < 4; }, (size_t start, size_t end) { ++places; })("xy12zz34 5"w);
    assert(units == "xy#z"w && places == 1);
}
