//! RewriteWatch: tells that a file read as one that only grows was written anew in place: the bytes
//! that were there are others now, though it is not shorter. Knows nothing of logs.
module utils.rewrite_watch;

import utils.mapped_file : MappedFile;

//! How many of the last bytes of a file a writer may write over by each append: "]" of an array, "</log4j:events>".
//! RewriteWatch takes that for no rewrite, so who shows a text that ends there is to notice it itself
enum size_t endMarkRoom = 64;

//! @brief Remembers the last bytes of a mapped file and compares them once the file was written since.
//! The last ones: a log written anew has other times there even if it starts the same, and a format
//! that keeps its length in a header changes its first bytes as it grows. One thread, as
//! MappedFile.grow
struct RewriteWatch
{
    private ubyte[512] _last; // the last bytes of the file, _count of them
    private size_t _count;
    private size_t _end; // where they end: the length of the file then
    private long _written; // when the file was written last then

    //! Takes `file` as it is
    void start(const ref MappedFile file) nothrow @nogc
    {
        remember(file, file.lastWritten);
    }

    //! @return true once the bytes of `file` remembered are others: it was written anew. One that was
    //! zero doesn't count: the room of a file made of its full size first, filled later. Nor do the very
    //! last ones alone (endMarkRoom, half of a short file at most): an end mark written over. Asked after
    //! MappedFile.grow told it is not shorter; what it gained is remembered then
    bool rewritten(const ref MappedFile file) nothrow @nogc
    {
        const written = file.lastWritten;
        if (written == _written && file.data.length == _end)
            return false;
        ubyte[_last.length] now = void;
        if (file.readFile(_end - _count, now[0 .. _count]) < _count)
            return false; // cut since: the next MappedFile.grow tells it
        const endMark = _count / 2 < endMarkRoom ? _count / 2 : endMarkRoom;
        foreach (i, was; _last[0 .. _count - endMark])
            if (was != now[i] && was != 0)
                return true;
        remember(file, written);
        return false;
    }

    private void remember(const ref MappedFile file, long written) nothrow @nogc
    {
        _end = file.data.length;
        _written = written;
        const count = _end < _last.length ? _end : _last.length;
        _count = file.readFile(_end - count, _last[0 .. count]) == count ? count : 0;
    }
}

version (unittest)
{
    import std.stdio : File;
    import utils.anon_file : testFolder;

    private struct Watched
    {
        string folder, path;
        MappedFile file;
        RewriteWatch watch;

        this(string name, const(char)[] content)
        {
            import std.file : write;
            import std.path : buildPath;

            folder = testFolder(name);
            path = buildPath(folder, "a.log");
            write(path, content);
            file = MappedFile(path);
            watch.start(file);
        }

        ~this()
        {
            import std.file : rmdirRecurse;

            file.close();
            rmdirRecurse(folder);
        }

        // Writes in place at `offset`, the file stays as long at least; later than any time it has
        bool rewrittenBy(size_t offset, const(char)[] bytes)
        {
            import core.time : seconds;
            import std.file : setTimes, timeLastModified;

            const before = path.timeLastModified;
            {
                auto f = File(path, "r+b");
                f.seek(offset);
                f.rawWrite(bytes);
            }
            setTimes(path, before + 2.seconds, before + 2.seconds);
            file.grow();
            return watch.rewritten(file);
        }
    }
}

@("RewriteWatch.rewritten: a file that grows, or is only touched, is not written anew")
unittest
{
    import std.array : replicate;

    auto w = Watched("rewrite_watch_grows", "one\n");
    assert(!w.watch.rewritten(w.file));
    assert(!w.rewrittenBy(0, "one\n"), "the same bytes again");
    assert(!w.rewrittenBy(4, "two\n"));
    assert(!w.rewrittenBy(8, "a long line\n".replicate(1000)));
    assert(!w.rewrittenBy(8 + 12_000, "three\n"));
}

@("RewriteWatch.rewritten: other bytes in place of those that were there, as many or more")
unittest
{
    import std.array : replicate;

    const old = "10:00 old line\n".replicate(1000), fresh = "11:00 new line\n".replicate(1000);
    assert(Watched("rewrite_watch_same", old).rewrittenBy(0, fresh));
    assert(Watched("rewrite_watch_longer", old).rewrittenBy(0, fresh ~ fresh));
    auto grown = Watched("rewrite_watch_grown", "one\n");
    assert(!grown.rewrittenBy(4, old));
    assert(grown.rewrittenBy(0, "two\n" ~ fresh), "what it gained is remembered too");
}

@("RewriteWatch.rewritten: an end mark written over by each append is no new file, long or short")
unittest
{
    import std.array : replicate;

    foreach (end; ["]\n", "</log4j:events>\n"])
        foreach (count; [1, 1000])
        {
            const line = "{\"message\": \"a line of a log\"}\n";
            const lines = line.replicate(count);
            auto w = Watched("rewrite_watch_end", lines ~ end);
            foreach (i; 0 .. 3)
                assert(!w.rewrittenBy(lines.length + i * line.length, line ~ end));
            assert(w.rewrittenBy(0, "another log\n".replicate(4 * count + 20)));
        }
}

@("RewriteWatch.rewritten: a header changed as the file grows, and zeros written over, are no new file")
unittest
{
    import std.array : replicate;

    auto header = Watched("rewrite_watch_header", "size 0001\n" ~ "a line\n".replicate(1000));
    assert(!header.rewrittenBy(0, "size 0002\n"));

    // A file made of its full size first, filled as it is written
    auto filled = Watched("rewrite_watch_filled", "one\n" ~ "\0".replicate(2000));
    assert(!filled.rewrittenBy(4, "two\n"));
    assert(!filled.rewrittenBy(8, "a line\n".replicate(280)));
    assert(!filled.rewrittenBy(8 + 1960, "end\n"));
}
