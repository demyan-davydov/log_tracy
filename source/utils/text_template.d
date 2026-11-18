//! The template of a text: its variable values (numbers, hex) replaced by `#`, so that
//! `Retry 3 of 5 for id=48716` and `Retry 4 of 5 for id=1` are one message,
//! `Retry # of # for id=#`. A word (ASCII letters and digits, `_`, any code unit past
//! ASCII) of hex digits only with a digit among them, `0x` before them or not, is `#`; in
//! another word each run of digits is `#` (`id48716` is `id#`, `eth0` is `eth#`); a word
//! without digits stays (`deadbeef`, `added`). Read by code units, never decoded. Hashed
//! as it is read (hashTemplate: no text is built per record), written out only for what is
//! shown (templateText).
module utils.text_template;

import utils.hash64 : Hash64;

//! @brief Feeds the template of `text` into `hash`: the same as hashing templateText(text)
void hashTemplate(ref Hash64 hash, scope const(wchar)[] text) pure nothrow @nogc @safe
{
    eachTemplateUnit!((wchar unit) { hash.put(unit); })(text);
}

//! @returns the template of `text`
wstring templateText(scope const(wchar)[] text) pure nothrow @safe
{
    wchar[] result;
    result.reserve(text.length);
    eachTemplateUnit!((wchar unit) { result ~= unit; })(text);
    return (() @trusted => cast(wstring) result)();
}

// Gives `sink` the code units of the template of `text`, in order
private void eachTemplateUnit(alias sink)(scope const(wchar)[] text)
{
    size_t i = 0;
    while (i < text.length)
    {
        if (!isWordUnit(text[i]))
        {
            sink(text[i++]);
            continue;
        }
        size_t end = i;
        while (end < text.length && isWordUnit(text[end]))
            ++end;
        templateOfWord!sink(text[i .. end]);
        i = end;
    }
}

// The template of one word
private void templateOfWord(alias sink)(scope const(wchar)[] word)
{
    if (isHexValue(word))
        return sink('#');
    bool inDigits = false;
    foreach (unit; word)
    {
        if (isDigit(unit))
        {
            if (!inDigits)
                sink('#');
            inDigits = true;
            continue;
        }
        inDigits = false;
        sink(unit);
    }
}

// true for a word that is a hex value: hex digits only, a digit among them, `0x` or not
private bool isHexValue(scope const(wchar)[] word) pure nothrow @nogc @safe
{
    if (word.length > 2 && word[0] == '0' && (word[1] == 'x' || word[1] == 'X'))
        word = word[2 .. $];
    bool digit = false;
    foreach (unit; word)
    {
        if (isDigit(unit))
            digit = true;
        else if (!((unit >= 'a' && unit <= 'f') || (unit >= 'A' && unit <= 'F')))
            return false;
    }
    return digit;
}

private bool isDigit(wchar unit) pure nothrow @nogc @safe
{
    return unit >= '0' && unit <= '9';
}

private bool isWordUnit(wchar unit) pure nothrow @nogc @safe
{
    return isDigit(unit) || (unit >= 'a' && unit <= 'z') || (unit >= 'A' && unit <= 'Z') || unit == '_'
        || unit >= 0x80;
}

@("templateText: numbers and hex values are #, words without digits stay")
unittest
{
    assert(templateText("Retry 3 of 5 for id=48716"w) == "Retry # of # for id=#"w);
    assert(templateText("Retry 4 of 5 for id=1"w) == "Retry # of # for id=#"w);
    assert(templateText("addr 0x1F3a, crc a3f9, magic deadbeef"w) == "addr #, crc #, magic deadbeef"w);
    assert(templateText("eth0 up, id48716, v2_build3"w) == "eth# up, id#, v#_build#"w);
    assert(templateText("took 3.14 s, delta -5"w) == "took #.# s, delta -#"w);
    assert(templateText("uuid 123e4567-e89b-12d3"w) == "uuid #-#-#"w);
    assert(templateText("added face"w) == "added face"w);
    assert(templateText("0x"w) == "#x"w);
    assert(templateText(""w) == ""w);
}

@("templateText: code units past ASCII are part of a word, surrogates left whole")
unittest
{
    assert(templateText("ошибка42 в блоке 7"w) == "ошибка# в блоке #"w);
    assert(templateText("😀1 x"w) == "😀# x"w);
}

@("hashTemplate: two texts of one template hash alike, as their template does")
unittest
{
    Hash64 a, b, c, t;
    hashTemplate(a, "Retry 3 of 5 for id=48716"w);
    hashTemplate(b, "Retry 4 of 5 for id=1"w);
    hashTemplate(c, "Retry 4 of 5 for ID=1"w);
    t.put("Retry # of # for id=#"w);
    assert(a.value == b.value && a.value == t.value);
    assert(c.value != a.value);
}
