//! Texts compared with words of ASCII whatever the case of their letters, cheap enough for every line of a log:
//! std.uni.sicmp folds the case of any Unicode letter and is several times slower.
module utils.ascii_text;

//! @param lower - with no capital letter of ASCII
//! @returns true if `text` is `lower` in any case of the letters of ASCII; any other character is only itself
bool equalsLower(const(char)[] text, string lower) pure nothrow @nogc @safe
{
    if (text.length != lower.length)
        return false;
    foreach (i, c; text)
        if ((c >= 'A' && c <= 'Z' ? c | 0x20 : c) != lower[i])
            return false;
    return true;
}

@("equalsLower: the letters of ASCII in any case, every other character as it is, the whole text")
unittest
{
    assert(equalsLower("info", "info") && equalsLower("INFO", "info") && equalsLower("iNfO", "info"));
    assert(!equalsLower("inf", "info") && !equalsLower("info1", "info") && !equalsLower("", "info"));
    assert(equalsLower(".TAR.7z", ".tar.7z"));
    assert(!equalsLower("\x0E7z", ".7z"), "the bit of the case makes a point of a control character");
    assert(!equalsLower("@", "`") && !equalsLower("[", "{"), "next to the letters");
    assert(!equalsLower("\u017Fevere", "severe"), "the long s is not a letter of ASCII");
}
