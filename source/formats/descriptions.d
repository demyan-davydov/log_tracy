//! The files of descriptions a format decodes by (formats/registry: withDescriptions): a FIBEX
//! file, or every `*.xml` of a folder in the order of their names, each read from the disk once
//! and its text given to the readers of what it describes (DLT messages, SOME/IP services),
//! which know nothing of each other. An error names the file it is of.
module formats.descriptions;

import utils.ui_text : uiText, uiTextOf, UiTextException;

//! @brief Reads the file at `path`, or every `*.xml` of the folder at `path`, and gives the
//! text of each to `read`
//! @param read - takes the text of a file: false gives the read up (its `stop` did)
//! @param stop - asked before each file: true gives the read up
//! @returns false if `read` or `stop` gave it up
//! @throws UiTextException if a file can't be read or `read` refuses its text (naming the file)
bool readDescriptionFiles(string path, scope bool delegate(string text) read,
    scope bool delegate() nothrow stop = null)
{
    import std.file : readText;

    foreach (file; filesOf(path))
    {
        if (stop !is null && stop())
            return false;
        bool done;
        try
            done = read(readText(file));
        catch (Exception e)
            throw new UiTextException(uiText("can't read the FIBEX file {file}: {reason}",
                    "file", file, "reason", uiTextOf(e)));
        if (!done)
            return false;
    }
    return true;
}

// `path` if it is a file, the `*.xml` of the folder at `path` by their names
private string[] filesOf(string path)
{
    import std.algorithm : filter, map, sort;
    import std.array : array;
    import std.file : dirEntries, isDir, SpanMode;
    import std.path : extension;
    import std.uni : toLower;

    bool folder;
    try
        folder = isDir(path);
    catch (Exception e)
        throw new UiTextException(uiText("can't read the FIBEX file {file}: {reason}",
                "file", path, "reason", uiTextOf(e)));
    if (!folder)
        return [path];
    string[] files;
    try
        files = dirEntries(path, SpanMode.shallow)
            .filter!(e => e.isFile && e.name.extension.toLower == ".xml")
            .map!(e => e.name)
            .array;
    catch (Exception e)
        throw new UiTextException(uiText("can't read the FIBEX folder {folder}: {reason}",
                "folder", path, "reason", uiTextOf(e)));
    sort(files);
    if (!files.length)
        throw new UiTextException(uiText("no FIBEX files (*.xml) in {folder}", "folder", path));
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
    assertThrown!UiTextException(textsOf(buildPath(folder, "none.xml")));
}

@("readDescriptionFiles: a folder with no *.xml, a text refused: a text for the user naming it")
unittest
{
    import std.exception : collectException;

    const folder = testFolder("log_tracy_descriptions_errors_test");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "notes.txt"), "not FIBEX");
    auto none = cast(UiTextException) collectException(textsOf(folder));
    assert(none !is null && none.msg == "no FIBEX files (*.xml) in " ~ folder, none.msg);

    const filter = buildPath(folder, "filter.xml");
    write(filter, "<dltfilter/>");
    auto wrong = cast(UiTextException) collectException(readDescriptionFiles(filter,
            delegate bool(string text) {
                throw new UiTextException(uiText("its root element is <{root}>, not <FIBEX>",
                    "root", "dltfilter"));
            }));
    assert(wrong !is null && wrong.msg == "can't read the FIBEX file " ~ filter
        ~ ": its root element is <dltfilter>, not <FIBEX>", wrong.msg);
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
        auto e = cast(UiTextException) collectException(textsOf(folder));
        assert(e !is null && e.text.text == "can't read the FIBEX folder {folder}: {reason}",
            e is null ? "listed: run as a user the permissions stop" : e.msg);
        assert(e.msg.canFind(folder));
    }
}
