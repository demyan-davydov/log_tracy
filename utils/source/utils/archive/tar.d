//! The members of a tar one after another, read from a ByteStream (a tar, or a tar inflated as it
//! is read: tar.gz): ustar, GNU long names, pax paths and sizes. Knows nothing of logs.
//! Sciter-free.
module utils.archive.tar;

import utils.archive.member_name : memberName;
import utils.archive.stream : ArchiveException, ByteStream, endsTooEarly, skipByReading;
import utils.tr_text : trText;

//! A member of a tar, as its header tells it
struct TarEntry
{
    string name; //! its path in the archive, '/' between folders
    ulong size; //! of its bytes
    Kind kind;

    enum Kind
    {
        file,
        folder,
        other, //! a link, a device...: no bytes of its own to read
    }
}

//! Whether `head` (the first bytes of a file, 512 at least) starts a tar
bool isTar(const(ubyte)[] head) pure nothrow @nogc @safe
{
    return head.length >= 262 && head[257 .. 262] == "ustar";
}

//! Reads the members of a tar one after another: next() goes to the next one, read() reads the
//! bytes of the one it went to
final class TarReader
{
    private ByteStream _stream;
    private ulong _left; // of the bytes of the member, not read yet
    private ulong _padding; // after them, to the next block
    private MemberStream _member; // what member() gives: reads _left

    this(ByteStream stream)
    {
        _stream = stream;
        _member = new MemberStream(this);
    }

    //! Goes to the next member, past what is left of the bytes of this one
    //! @return false at the end of the archive
    //! @throws ArchiveException if it is damaged or cut
    bool next(out TarEntry entry)
    {
        skip(_left + _padding);
        _left = _padding = 0;
        string longName; // of the member after: a GNU long name, a pax path
        long paxSize = -1;
        ubyte[512] h;
        while (true)
        {
            const n = readFully(h[]);
            if (n == 0)
                return false; // ended at a member's end, without the end blocks
            if (n < h.length)
                throw endsTooEarly();
            if (allZero(h[]))
                return false;
            checkSum(h);
            const size = sizeOf(h);
            const type = h[156];
            if (type == 'L' || type == 'x' || type == 'g')
            {
                // Its bytes tell of the member after it
                auto data = readData(size);
                if (type == 'L')
                    longName = cString(data);
                else if (type == 'x')
                    readPax(data, longName, paxSize);
                continue;
            }
            entry.name = memberName(cast(const(ubyte)[]) (longName.length ? longName : nameOf(h)));
            entry.size = paxSize >= 0 ? paxSize : size;
            entry.kind = type == '0' || type == 0 || type == '7' ? TarEntry.Kind.file
                : type == '5' ? TarEntry.Kind.folder : TarEntry.Kind.other;
            if (entry.kind == TarEntry.Kind.file && entry.name.length && entry.name[$ - 1] == '/')
                entry.kind = TarEntry.Kind.folder; // an old tar tells a folder by its name only
            // A link has a size of none, whatever its field says: nothing follows it
            const follows = type == '1' || type == '2' ? 0 : entry.size;
            _left = follows;
            _padding = (512 - follows % 512) % 512;
            return true;
        }
    }

    //! The bytes of the member next() went to, as they are read; a stream valid until next()
    ByteStream member()
    {
        return _member;
    }

    private static final class MemberStream : ByteStream
    {
        private TarReader _reader;

        this(TarReader reader)
        {
            _reader = reader;
        }

        override size_t read(ubyte[] buffer)
        {
            auto r = _reader;
            const want = buffer.length < r._left ? buffer.length : cast(size_t) r._left;
            const n = r.readFully(buffer[0 .. want]);
            if (n < want)
                throw endsTooEarly();
            r._left -= n;
            return n;
        }

        override void skip(ulong count)
        {
            skipByReading(this, count);
        }

        override void close()
        {
            // The stream of the tar is its reader's
        }
    }

    // Reads as many as fit, fewer only at the end of the stream
    private size_t readFully(ubyte[] buffer)
    {
        size_t got;
        while (got < buffer.length)
        {
            const n = _stream.read(buffer[got .. $]);
            if (n == 0)
                break;
            got += n;
        }
        return got;
    }

    // The bytes of a header that tells of the next one, and its padding
    private ubyte[] readData(ulong size)
    {
        if (size > 1 << 20)
            throw damaged(); // a name or a pax header of more than a MB is no header
        auto data = new ubyte[cast(size_t) size];
        if (readFully(data) < data.length)
            throw endsTooEarly();
        skip((512 - size % 512) % 512);
        return data;
    }

    // Over a tar as it is (a slice) a jump: the bytes of the members not read are not touched
    private void skip(ulong count)
    {
        if (count)
            _stream.skip(count);
    }
}

private ArchiveException damaged()
{
    return new ArchiveException(trText("the archive is damaged"));
}

private bool allZero(const(ubyte)[] bytes) pure nothrow @nogc @safe
{
    foreach (b; bytes)
        if (b)
            return false;
    return true;
}

// The checksum of a header: the sum of its bytes, those of the checksum taken as spaces
private void checkSum(const ref ubyte[512] h)
{
    uint sum;
    foreach (i, b; h)
        sum += i >= 148 && i < 156 ? ' ' : b;
    if (octal(h[148 .. 156]) != sum)
        throw damaged();
}

private ulong sizeOf(const ref ubyte[512] h)
{
    const field = h[124 .. 136];
    if (field[0] & 0x80)
    {
        // base-256 (GNU): a big-endian number in the rest of the field
        ulong v;
        foreach (b; field[1 .. $])
            v = v << 8 | b;
        return v;
    }
    return octal(field);
}

private ulong octal(const(ubyte)[] field)
{
    ulong v;
    bool digits;
    foreach (b; field)
    {
        if (b == ' ' && !digits)
            continue;
        if (b < '0' || b > '7')
            break;
        v = v * 8 + (b - '0');
        digits = true;
    }
    if (!digits)
        throw damaged();
    return v;
}

private string cString(const(ubyte)[] bytes)
{
    size_t n;
    while (n < bytes.length && bytes[n])
        ++n;
    return (cast(const(char)[]) bytes[0 .. n]).idup;
}

// The name of a header: of ustar, its prefix before it
private string nameOf(const ref ubyte[512] h)
{
    const name = cString(h[0 .. 100]);
    const posix = h[257 .. 263] == "ustar\0";
    const prefix = posix ? cString(h[345 .. 500]) : "";
    return prefix.length ? prefix ~ "/" ~ name : name;
}

// The records of a pax header: "<length> <key>=<value>\n"; path and size are what it may tell
private void readPax(const(ubyte)[] data, ref string path, ref long size)
{
    import std.conv : to;
    import std.string : indexOf;

    auto text = cast(const(char)[]) data;
    while (text.length)
    {
        const space = text.indexOf(' ');
        if (space <= 0)
            throw damaged();
        size_t length;
        try
            length = text[0 .. space].to!size_t;
        catch (Exception)
            throw damaged();
        // At least its own number, the space and the "\n"
        if (length < space + 2 || length > text.length)
            throw damaged();
        const record = text[space + 1 .. length - 1]; // without the "\n"
        text = text[length .. $];
        const equals = record.indexOf('=');
        if (equals < 0)
            continue;
        const key = record[0 .. equals], value = record[equals + 1 .. $];
        if (key == "path")
            path = value.idup;
        else if (key == "size")
        {
            try
                size = value.to!long;
            catch (Exception)
                throw damaged();
        }
    }
}

version (unittest)
{
    import utils.archive.samples : tarEnd, tarMember, textOf;
    import utils.archive.stream : readAll, SliceStream;

    private TarEntry[] entriesOf(const(ubyte)[] tar, out ubyte[][] contents)
    {
        auto reader = new TarReader(new SliceStream(tar));
        TarEntry[] all;
        TarEntry e;
        while (reader.next(e))
        {
            all ~= e;
            contents ~= readAll(reader.member);
        }
        return all;
    }
}

@("TarReader: files and folders one after another with their bytes")
unittest
{
    const tar = tarMember("a.log", textOf(10)) ~ tarMember("dir/", [], '5') ~ tarMember("dir/b.log", textOf(1500))
        ~ tarEnd();
    assert(isTar(tar));
    ubyte[][] contents;
    const entries = entriesOf(tar, contents);
    assert(entries.length == 3, "3 members");
    assert(entries[0] == TarEntry("a.log", 10, TarEntry.Kind.file) && contents[0] == textOf(10));
    assert(entries[1].kind == TarEntry.Kind.folder);
    assert(entries[2] == TarEntry("dir/b.log", 1500, TarEntry.Kind.file) && contents[2] == textOf(1500));
}

@("TarReader: a member not read is skipped, one read in part too")
unittest
{
    const tar = tarMember("a.log", textOf(5000)) ~ tarMember("b.log", textOf(700)) ~ tarEnd();
    auto reader = new TarReader(new SliceStream(tar));
    TarEntry e;
    assert(reader.next(e) && e.name == "a.log");
    ubyte[10] part;
    assert(reader.member.read(part[]) == 10);
    assert(reader.next(e) && e.name == "b.log");
    assert(readAll(reader.member) == textOf(700));
    assert(!reader.next(e));
}

@("TarReader: a member not read is jumped over: its bytes are not read")
unittest
{
    // Counts the bytes read, not those skipped
    static final class Counted : ByteStream
    {
        SliceStream slice;
        ulong bytesRead;

        this(const(ubyte)[] bytes)
        {
            slice = new SliceStream(bytes);
        }

        override size_t read(ubyte[] buffer)
        {
            const n = slice.read(buffer);
            bytesRead += n;
            return n;
        }

        override void skip(ulong count)
        {
            slice.skip(count);
        }

        override void close()
        {
        }
    }

    auto stream = new Counted(tarMember("a.log", textOf(1_000_000)) ~ tarMember("b.log", textOf(10)) ~ tarEnd());
    auto reader = new TarReader(stream);
    TarEntry e;
    assert(reader.next(e) && reader.next(e) && e.name == "b.log");
    assert(stream.bytesRead == 2 * 512, "the two headers only");
}

@("TarReader: a GNU long name and a pax path name the member after them")
unittest
{
    const longName = "folder/" ~ "x".replicateText(150) ~ ".log";
    const paxRecord = "29 path=pax/named/member.log\n";
    const tar = tarMember("././@LongLink", cast(const(ubyte)[]) (longName ~ "\0"), 'L') ~ tarMember("short", textOf(3))
        ~ tarMember("PaxHeaders/x", cast(const(ubyte)[]) paxRecord, 'x') ~ tarMember("trimmed", textOf(4)) ~ tarEnd();
    ubyte[][] contents;
    const entries = entriesOf(tar, contents);
    assert(entries.length == 2);
    assert(entries[0].name == longName && contents[0] == textOf(3));
    assert(entries[1].name == "pax/named/member.log" && contents[1] == textOf(4), entries[1].name);
}

@("TarReader: the prefix of ustar goes before the name; links are other")
unittest
{
    auto member = tarMember("b.log", textOf(2));
    member[345 .. 349] = cast(const(ubyte)[]) "deep";
    // The checksum anew: the prefix is a part of the header
    member[148 .. 156] = ' ';
    uint sum;
    foreach (b; member[0 .. 512])
        sum += b;
    import std.format : format;

    member[148 .. 156] = cast(const(ubyte)[]) format("%06o\0 ", sum);
    ubyte[][] contents;
    const entries = entriesOf(member ~ tarMember("link", [], '2') ~ tarEnd(), contents);
    assert(entries[0].name == "deep/b.log");
    assert(entries[1].kind == TarEntry.Kind.other);
}

@("TarReader: without the end blocks it ends at a member's end; cut or damaged, an ArchiveException")
unittest
{
    import std.exception : assertThrown;

    ubyte[][] contents;
    assert(entriesOf(tarMember("a.log", textOf(10)), contents).length == 1);
    const tar = tarMember("a.log", textOf(5000)) ~ tarEnd();
    assertThrown!ArchiveException(entriesOf(tar[0 .. 2000], contents));
    auto bad = tar.dup;
    bad[130] = '9'; // the size: the checksum no longer agrees
    assertThrown!ArchiveException(entriesOf(bad, contents));
}

version (unittest) private string replicateText(string s, size_t n)
{
    import std.array : replicate;

    return s.replicate(n);
}

@("TarReader: a pax record too short for its own length is damage")
unittest
{
    import std.exception : assertThrown;

    foreach (record; ["2 path=x\n", "2 AAAAAAAA", "1 a=b\n"])
    {
        const tar = tarMember("x", cast(const(ubyte)[]) record, 'x') ~ tarMember("a.log", textOf(10)) ~ tarEnd();
        TarEntry e;
        assertThrown!ArchiveException(new TarReader(new SliceStream(tar)).next(e), record);
    }
}
