//! The name of a member of an archive as text. An archive keeps the bytes of a name and, but for a
//! mark of UTF-8 in a zip, not their encoding: a name that is no UTF-8 is guessed. Sciter-free.
module utils.archive.member_name;

//! @brief The name of a member by its bytes: as they are if they are UTF-8, else each byte by the
//! code page zips made on a Russian Windows have (866). Another code page reads wrong and still
//! names one member: no two bytes give the same character, so the name shown finds it again (but
//! for an archive of both kinds of names, two of which may read the same)
//! @return valid UTF-8, whatever the bytes
string memberName(in ubyte[] bytes) pure @safe
{
    import std.utf : validate, UTFException;

    const text = cast(const(char)[]) bytes;
    try
    {
        validate(text);
        return text.idup;
    }
    catch (UTFException)
    {
    }
    string name;
    foreach (b; bytes)
        name ~= b < 0x80 ? cast(wchar) b : cp866[b - 0x80];
    return name;
}

// The characters of the bytes 0x80 .. 0xFF in the code page 866
private immutable wstring cp866 = "АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯабвгдежзийклмноп"w
    ~ "░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀"w
    ~ "рстуфхцчшщъыьэюяЁёЄєЇїЎў°∙·√№¤■\u00A0"w;
static assert(cp866.length == 0x80);

@("memberName: UTF-8 as it is, a name in the code page 866 read by it")
pure @safe unittest
{
    assert(memberName(cast(const(ubyte)[]) "dir/Журнал.log") == "dir/Журнал.log");
    const ubyte[] cp866 = [0x86, 0xE3, 0xE0, 0xAD, 0xA0, 0xAB, '_', 0xF1, '.', 'l', 'o', 'g'];
    assert(memberName(cp866) == "Журнал_ё.log");
}

@("memberName: bytes of any code page give valid text, no two the same")
@safe unittest
{
    import std.utf : validate;

    bool[string] seen;
    foreach (b; 0x80 .. 0x100)
    {
        const ubyte[2] bytes = ['a', cast(ubyte) b];
        const name = memberName(bytes[]);
        validate(name);
        assert(name !in seen);
        seen[name] = true;
    }
}
