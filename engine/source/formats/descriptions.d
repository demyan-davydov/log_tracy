//! The files of descriptions a format decodes by (formats/registry: withDescriptions): a FIBEX
//! file, or every `*.xml` of a folder but the hidden ones in the order of their names, each read from the disk once
//! and its text given to the readers of what it describes (DLT messages, SOME/IP services),
//! which know nothing of each other. An error names the file it is of. The text is given in UTF-8, read
//! from the encodings formats/fibex_xml knows (xmlText).
module formats.descriptions;

import formats.fibex_xml : xmlText;
import formats.xml_problem : xmlProblem;
import utils.tr_text : TrText, trText, trTextOf, TrTextException;

//! @brief Reads the file at `path`, or every `*.xml` of the folder at `path` but the hidden ones, and gives the
//! text of each to `read`
//! @param read - takes the text of a file: false gives the read up (its `stop` did). It refuses a text by
//! an exception and keeps nothing of it: the next file of the folder is read
//! @param stop - asked before each file: true gives the read up
//! @param leftOut - set to the files of the folder left out, that couldn't be read or that `read` refused, and why
//! the first one was: empty if none was. null: not wanted
//! @returns false if `read` or `stop` gave it up
//! @throws TrTextException if the file, or every one of the folder, can't be read or is refused (naming it)
bool readDescriptionFiles(string path, scope bool delegate(string text) read,
    scope bool delegate() nothrow stop = null, scope TrText* leftOut = null)
{
    static import std.file;

    const files = filesOf(path);
    size_t refused;
    TrText firstReason;
    foreach (file; files)
    {
        if (stop !is null && stop())
            return false;
        try
        {
            if (!read(xmlText(cast(const(ubyte)[]) std.file.read(file))))
                return false;
        }
        catch (Exception e)
        {
            if (refused++ == 0)
                firstReason = trText("can't read the FIBEX file {file}: {reason}", "file", file, "reason", xmlProblem(e));
        }
    }
    if (refused == files.length)
        throw new TrTextException(refused == 1 ? firstReason
                : trText("none of the {total} FIBEX files can be read; the first: {reason}", "total", refused, "reason", firstReason));
    if (leftOut !is null)
        *leftOut = refused == 0 ? TrText.init
            : refused == 1 ? trText("1 of {total} FIBEX files left out: {reason}", "total", files.length, "reason", firstReason)
            : trText("{count} of {total} FIBEX files left out; the first: {reason}",
                "count", refused, "total", files.length, "reason", firstReason);
    return true;
}

// `path` if it is a file, the `*.xml` of the folder at `path` by their names; not the hidden ones (macOS writes a
// "._name.xml" beside a file on a disk of another system: no XML)
private string[] filesOf(string path)
{
    import std.algorithm : filter, map, sort;
    import std.array : array;
    import std.file : dirEntries, isDir, SpanMode;
    import std.path : baseName, extension;
    import std.uni : toLower;

    bool folder;
    try
        folder = isDir(path);
    catch (Exception e)
        throw new TrTextException(trText("can't read the FIBEX file {file}: {reason}",
                "file", path, "reason", trTextOf(e)));
    if (!folder)
        return [path];
    string[] files;
    try
        files = dirEntries(path, SpanMode.shallow)
            .filter!(e => e.isFile && e.name.extension.toLower == ".xml" && e.name.baseName[0] != '.')
            .map!(e => e.name)
            .array;
    catch (Exception e)
        throw new TrTextException(trText("can't read the FIBEX folder {folder}: {reason}",
                "folder", path, "reason", trTextOf(e)));
    sort(files);
    if (!files.length)
        throw new TrTextException(trText("no FIBEX files (*.xml) in {folder}", "folder", path));
    return files;
}

version (unittest)
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    // A new empty folder in the temporary one
    string testFolder(string name)
    {
        const folder = buildPath(tempDir(), name);
        try
            rmdirRecurse(folder);
        catch (Exception)
        {
        }
        mkdirRecurse(folder);
        return folder;
    }

    // The parameter {reason} of `text`
    TrText reasonOf(const TrText text)
    {
        import std.algorithm : countUntil;

        const at = text.names.countUntil("reason");
        assert(at >= 0, text.text);
        const reason = text.values[at];
        return TrText(reason.text, reason.plain, reason.names, reason.values);
    }

    // The texts `readDescriptionFiles` gives for `path`
    string[] textsOf(string path)
    {
        string[] texts;
        readDescriptionFiles(path, (text) { texts ~= text; return true; });
        return texts;
    }
}

@("readDescriptionFiles: a file, or every *.xml of a folder by their names")
unittest
{
    import std.exception : assertThrown;

    const folder = testFolder("log_tracy_descriptions_test");
    scope (exit)
        rmdirRecurse(folder);
    const one = buildPath(folder, "b.xml");
    write(one, "two");
    write(buildPath(folder, "a.XML"), "one");
    write(buildPath(folder, "notes.txt"), "not FIBEX");

    assert(textsOf(one) == ["two"]);
    assert(textsOf(folder) == ["one", "two"]);
    assertThrown!TrTextException(textsOf(buildPath(folder, "none.xml")));
}

@("readDescriptionFiles: a folder with no *.xml, a text refused: a text for the user naming it")
unittest
{
    import std.algorithm : canFind;
    import std.exception : collectException;

    const folder = testFolder("log_tracy_descriptions_errors_test");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "notes.txt"), "not FIBEX");
    auto none = cast(TrTextException) collectException(textsOf(folder));
    assert(none !is null && none.msg.canFind(folder) && none.msg.canFind("*.xml"), none is null ? "" : none.msg);

    const filter = buildPath(folder, "filter.xml");
    write(filter, "<dltfilter/>");
    auto wrong = cast(TrTextException) collectException(readDescriptionFiles(filter,
            delegate bool(string text) {
                throw new TrTextException(trText("its root element is <{root}>, not <FIBEX>",
                    "root", "dltfilter"));
            }));
    assert(wrong !is null && wrong.msg.canFind(filter) && wrong.msg.canFind("<dltfilter>"),
        "the file and the reader's reason: " ~ (wrong is null ? "" : wrong.msg));
}

@("readDescriptionFiles: stopped before a file, or by its reader, it gives up without an error")
unittest
{
    const folder = testFolder("log_tracy_descriptions_stop_test");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.xml"), "a");
    write(buildPath(folder, "b.xml"), "b");

    size_t read;
    assert(!readDescriptionFiles(folder, (text) { ++read; return true; }, () => true));
    assert(read == 0, "stopped before the first file");
    assert(!readDescriptionFiles(folder, (text) { ++read; return false; }));
    assert(read == 1, "the reader gave up: the next file is not read");
    assert(readDescriptionFiles(folder, (text) => true, () => false));
}

@("readDescriptionFiles: a folder that can't be listed: a text for the user naming it")
unittest
{
    version (Posix)
    {
        import core.sys.posix.sys.stat : chmod;
        import core.sys.posix.unistd : geteuid;
        import std.algorithm : canFind;
        import std.conv : octal;
        import std.exception : collectException;
        import std.string : toStringz;

        const folder = testFolder("log_tracy_descriptions_unlisted_test");
        scope (exit)
        {
            chmod(folder.toStringz, octal!755);
            rmdirRecurse(folder);
        }
        if (geteuid() == 0)
            return; // the superuser lists a folder of no permissions: nothing to check
        chmod(folder.toStringz, 0);
        auto e = cast(TrTextException) collectException(textsOf(folder));
        assert(e !is null, "listed: run as a user the permissions stop");
        // With the reason the system gives, unlike a folder of no descriptions
        assert(e.msg.canFind(folder) && e.text.names.canFind("reason"), e.msg);
    }
}

@("readDescriptionFiles: a file of a folder that can't be read is left out and told, a hidden one not even told")
unittest
{
    import std.algorithm : canFind;
    import std.exception : collectException;
    import utils.tr_text : english;

    const folder = testFolder("log_tracy_descriptions_left_out_test");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.xml"), "bad");
    write(buildPath(folder, "b.xml"), "good");
    write(buildPath(folder, "._b.xml"), "bad"); // what macOS puts beside a file on a disk of another system

    static bool refuseBad(string text)
    {
        if (text == "bad")
            throw new Exception("no FIBEX");
        return true;
    }

    TrText leftOut;
    string[] read;
    assert(readDescriptionFiles(folder, (text) { refuseBad(text); read ~= text; return true; }, null, &leftOut));
    assert(read == ["good"]);
    const told = english(leftOut);
    assert(told.canFind(buildPath(folder, "a.xml")) && told.canFind("no FIBEX") && !told.canFind("._b"), told);

    assert(readDescriptionFiles(buildPath(folder, "b.xml"), (text) => refuseBad(text), null, &leftOut) && leftOut.empty);
    write(buildPath(folder, "b.xml"), "bad");
    auto none = cast(TrTextException) collectException(readDescriptionFiles(folder, (text) => refuseBad(text), null, &leftOut));
    assert(none !is null && none.msg.canFind(buildPath(folder, "a.xml")), "none of them can be read");
    assert(none.msg.canFind("none of the 2"), "not the first one only: " ~ none.msg);
}

@("readDescriptionFiles: a file that is no XML, or no UTF-8, is told by a text to translate, not by a library's message")
unittest
{
    import std.exception : collectException;
    import formats.fibex_xml : fibexEntities;

    const folder = testFolder("log_tracy_descriptions_no_xml_test");
    scope (exit)
        rmdirRecurse(folder);
    const file = buildPath(folder, "a.xml");

    TrTextException refusal()
    {
        return cast(TrTextException) collectException(readDescriptionFiles(file, (text) {
            foreach (entity; fibexEntities(text)) {}
            return true;
        }));
    }

    foreach (broken; ["<x", "<FIBEX>\n<A></B></FIBEX>"]) // at its start, and further on
    {
        write(file, broken);
        const e = refusal();
        assert(e !is null && !reasonOf(e.text).plain, broken);
        assert(reasonOf(e.text).names == ["line", "column"], e.msg);
    }
    write(file, cast(const(ubyte)[]) "<FIBEX>\xFF</FIBEX>");
    const e = refusal();
    assert(e !is null && !reasonOf(e.text).plain, e.msg);
}

@("readDescriptionFiles: the text of a file in UTF-16 or in an encoding of one byte is UTF-8")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;

    const folder = testFolder("log_tracy_descriptions_encodings_test");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.xml");
    enum text = `<?xml version="1.0"?><a>Tür Дверь</a>`;
    foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
        foreach (mark; [true, false])
        {
            write(path, utf16Bytes(text, encoding, mark));
            assert(textsOf(path) == [text]);
        }
    foreach (name; ["ISO-8859-1", "iso-8859-1", "Windows-1252"])
    {
        write(path, cast(const(ubyte)[]) `<?xml version="1.0" encoding='` ~ cast(const(ubyte)[]) name
            ~ cast(const(ubyte)[]) `'?><a>T` ~ cast(ubyte) 0xFC ~ cast(const(ubyte)[]) `r</a>`);
        assert(textsOf(path) == [`<?xml version="1.0" encoding='` ~ name ~ `'?><a>Tür</a>`]);
    }
}

@("readDescriptionFiles: an encoding declared that the text isn't in leaves it as it is, UTF-8")
unittest
{
    const folder = testFolder("log_tracy_descriptions_declared_test");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.xml");
    foreach (name; ["ASCII", "us-ascii", "ANSI_X3.4-1968", "UTF-16LE", "UTF-16", "UTF-8", "Shift_JIS"])
    {
        const text = `<?xml version="1.0" encoding="` ~ name ~ `"?><a>Tür</a>`;
        write(path, text);
        assert(textsOf(path) == [text], name);
    }
}
