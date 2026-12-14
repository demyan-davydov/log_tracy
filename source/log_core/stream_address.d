//! StreamAddress: the "path" of a log that is a stream (`tcp://host:port`, `serial://<port>?baud=N`, `udp://:port`).
//! And what is told of the "path" of any source, file or stream: its key, its name, whether it is there, its stamp.
module log_core.stream_address;

import utils.file_stamp : FileStamp;
import utils.ui_text : UiText, UiTextException, uiText;

//! @brief Where a stream comes from: a TCP server, a serial port, or a local UDP port it listens on. Written as a string, so that
//! it goes everywhere a path of a file goes (tabs, recent files, the format chosen for it)
struct StreamAddress
{
    enum Kind
    {
        tcp,
        serial,
        udp,
    }

    Kind kind;
    string host; // tcp: a name or an address
    ushort port; // tcp: of the server; udp: the local one
    string device; // serial: `/dev/ttyUSB0`, `COM3`
    uint baud = defaultBaud; // serial

    enum defaultBaud = 115_200;

    //! The address as written: what parseStreamAddress takes
    string toString() const
    {
        import std.conv : to;

        final switch (kind)
        {
        case Kind.tcp:
            return "tcp://" ~ hostAndPort;
        case Kind.serial:
            return "serial://" ~ device ~ "?baud=" ~ baud.to!string;
        case Kind.udp:
            return "udp://:" ~ port.to!string;
        }
    }

    //! Whether the stream is had from a port of this machine (a UDP port it waits on for
    //! senders, a serial port) instead of a connection to its source (tcp): its texts say "port"
    bool byPort() const nothrow @nogc @safe
    {
        return kind == Kind.udp || kind == Kind.serial;
    }

    //! `host:port`, an IPv6 host in brackets
    string hostAndPort() const
    {
        import std.algorithm : canFind;
        import std.conv : to;

        return (host.canFind(':') ? "[" ~ host ~ "]" : host) ~ ":" ~ port.to!string;
    }
}

//! @param address - what `text` says, when it is a stream
//! @return true if `text` is the address of a stream, false if it is the path of a file
//! @throws UiTextException if it starts as an address and isn't a good one
bool parseStreamAddress(string text, out StreamAddress address)
{
    if (hasScheme(text, "tcp://"))
    {
        address = parseTcp(text[6 .. $], text);
        return true;
    }
    if (hasScheme(text, "serial://"))
    {
        address = parseSerial(text[9 .. $], text);
        return true;
    }
    if (hasScheme(text, "udp://"))
    {
        address = parseUdp(text[6 .. $], text);
        return true;
    }
    return false;
}

private StreamAddress parseTcp(string rest, string whole)
{
    import std.algorithm : findSplit;

    StreamAddress address;
    address.kind = StreamAddress.Kind.tcp;
    string portText;
    if (rest.length && rest[0] == '[') // [::1]:3490
    {
        const close = findSplit(rest, "]");
        if (!close[1].length)
            throw bad(whole, uiText("the address in brackets is not closed"));
        address.host = close[0][1 .. $];
        if (!close[2].length || close[2][0] != ':')
            throw bad(whole, uiText("the port is missing"));
        portText = close[2][1 .. $];
    }
    else
    {
        // The last colon: a name has none, and what is before it is the host
        import std.string : lastIndexOf;

        const colon = rest.lastIndexOf(':');
        if (colon < 0)
            throw bad(whole, uiText("the port is missing"));
        address.host = rest[0 .. colon];
        portText = rest[colon + 1 .. $];
    }
    if (!address.host.length)
        throw bad(whole, uiText("the host is missing"));
    foreach (c; address.host)
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
            throw bad(whole, uiText("the host has a space in it"));
    address.port = parsePort(portText, whole);
    return address;
}

// `:port`, every local address. The host before the colon is refused for now: a group of
// multicast (224.0.0.0/4) is what it will be, any other host has no meaning (the port is
// listened on every address); options after "?" likewise (the interface of a group)
private StreamAddress parseUdp(string rest, string whole)
{
    import std.algorithm : canFind;
    import std.string : lastIndexOf;

    StreamAddress address;
    address.kind = StreamAddress.Kind.udp;
    if (rest.canFind('?'))
        throw bad(whole, uiText("a UDP address has no options"));
    const colon = rest.lastIndexOf(':');
    if (colon < 0)
        throw bad(whole, uiText("the port is missing"));
    const host = rest[0 .. colon];
    if (host.length)
        throw bad(whole, isMulticastGroup(host) ? uiText("a multicast group is not supported yet")
                : uiText("UDP listens on every address: udp://:port"));
    address.port = parsePort(rest[colon + 1 .. $], whole);
    return address;
}

// Whether `host` is a numeric IPv4 address of 224.0.0.0/4
private bool isMulticastGroup(string host)
{
    import std.socket : InternetAddress;

    if (host.length < 7 || host[0] < '0' || host[0] > '9')
        return false;
    const address = InternetAddress.parse(host);
    return address != InternetAddress.ADDR_NONE && (address >> 28) == 0xE;
}

// A port of 1 .. 65535 from its digits
private ushort parsePort(string text, string whole)
{
    import std.conv : ConvException, to;

    uint port;
    try
        port = text.to!uint;
    catch (ConvException)
        throw bad(whole, uiText("the port is not a number"));
    if (port == 0 || port > 65_535)
        throw bad(whole, uiText("the port is out of 1 .. 65535"));
    return cast(ushort) port;
}

private StreamAddress parseSerial(string rest, string whole)
{
    import std.algorithm : findSplit;
    import std.conv : ConvException, to;
    import utils.serial_port : isSupportedBaud;

    StreamAddress address;
    address.kind = StreamAddress.Kind.serial;
    const parts = findSplit(rest, "?");
    address.device = parts[0];
    if (!address.device.length)
        throw bad(whole, uiText("the port is missing"));
    if (parts[1].length)
    {
        const query = findSplit(parts[2], "=");
        if (query[0] != "baud" || !query[1].length)
            throw bad(whole, uiText("only baud=<speed> is known"));
        try
            address.baud = query[2].to!uint;
        catch (ConvException)
            throw bad(whole, uiText("the speed is not a number"));
        if (!isSupportedBaud(address.baud))
            throw bad(whole, uiText("the speed is not supported"));
    }
    return address;
}

private UiTextException bad(string address, UiText reason)
{
    return new UiTextException(uiText("\"{address}\" is not a good address of a stream: {reason}", "address",
        address, "reason", reason));
}

//! Whether the text starts as the address of a stream (the scheme `tcp://`, `serial://`, `udp://`),
//! a good one or not: it is no file. For what is kept per file but has no meaning for a
//! capture that begins anew every time (the anchors)
bool isStreamAddress(string path) pure nothrow @safe
{
    return hasScheme(path, "tcp://") || hasScheme(path, "serial://") || hasScheme(path, "udp://");
}

//! Whether `text` starts with `scheme` (lower case), in any case: bytes only, nothing is decoded
private bool hasScheme(string text, string scheme) pure nothrow @nogc @safe
{
    if (text.length < scheme.length)
        return false;
    foreach (i, c; scheme)
    {
        const t = text[i];
        if ((t >= 'A' && t <= 'Z' ? cast(char)(t + ('a' - 'A')) : t) != c)
            return false;
    }
    return true;
}

@("isStreamAddress: the scheme of a stream, in any case, a bad address too; a path of a file is not")
unittest
{
    assert(isStreamAddress("tcp://127.0.0.1:3490") && isStreamAddress("TCP://h:1") && isStreamAddress("tcp://host"));
    assert(isStreamAddress("serial:///dev/ttyUSB0") && isStreamAddress("Serial://COM3") && isStreamAddress("serial://"));
    assert(!isStreamAddress("/logs/a.log") && !isStreamAddress("tcp:/one-slash") && !isStreamAddress(""));
    assert(!isStreamAddress("tcp") && !isStreamAddress("serial:"));
    assert(isStreamAddress("udp://:3490") && isStreamAddress("Udp://") && !isStreamAddress("udp:/x"));
}

//! @brief The spelling of the "path" of a source where it is a key (the recent list, the open
//! documents): a stream by its address written the one way, a file absolute and normalized. A
//! text that starts as the address of a stream and isn't a good one stays as it is
string sourceKey(string path)
{
    import std.path : absolutePath, buildNormalizedPath;

    StreamAddress address;
    if (tryParseStreamAddress(path, address))
        return address.toString();
    return isStreamAddress(path) ? path : buildNormalizedPath(absolutePath(path));
}

//! Whether the source of a "path" can be opened as far as can be told without opening it: a
//! file is there (of a file of an archive, the archive), an address is a good one
bool sourceExists(string path)
{
    import std.file : exists;
    import utils.archive.archive_path : diskFileOf;

    StreamAddress address;
    if (tryParseStreamAddress(path, address))
        return true;
    return !isStreamAddress(path) && exists(diskFileOf(path));
}

//! @returns the stamp of the file on the disk that holds the source at `path` now: of a file of an
//!   archive the archive's (a change of any file of it then counts as a change of each), of a
//!   stream none (FileStamp.init); never throws
FileStamp sourceStamp(string path) nothrow
{
    import utils.archive.archive_path : diskFileOf;
    import utils.file_stamp : fileStamp;

    try
        return isStreamAddress(path) ? FileStamp.init : fileStamp(diskFileOf(path));
    catch (Exception)
        return FileStamp.init;
}

//! The name of a source for a tab or a list: the file name of a file; of a stream its kind as the
//! stream dialog names it (not translated), then where it comes from: `TCP host:port`,
//! `UDP :port` (every address), `UART <port> @ <speed>`
string sourceDisplayName(string path)
{
    import std.conv : to;
    import std.path : baseName;

    StreamAddress address;
    if (tryParseStreamAddress(path, address))
    {
        final switch (address.kind)
        {
        case StreamAddress.Kind.tcp:
            return "TCP " ~ address.hostAndPort;
        case StreamAddress.Kind.serial:
            return "UART " ~ baseName(address.device) ~ " @ " ~ address.baud.to!string;
        case StreamAddress.Kind.udp:
            return "UDP :" ~ address.port.to!string;
        }
    }
    return isStreamAddress(path) ? path : baseName(path);
}

//! Whether `path` is a good address of a stream had from a port (StreamAddress.byPort)
bool byPort(string path)
{
    StreamAddress address;
    return tryParseStreamAddress(path, address) && address.byPort;
}

//! @return true if `path` is a good address of a stream; false for a path of a file and for an
//! address that is not a good one (no exception)
bool tryParseStreamAddress(string path, out StreamAddress address)
{
    try
        return parseStreamAddress(path, address);
    catch (UiTextException)
        return false;
}

@("sourceKey: an address is written the one way and kept as it is, a file is absolute and normalized")
unittest
{
    import std.path : absolutePath, buildNormalizedPath;

    assert(sourceKey("TCP://Host:3490") == "tcp://Host:3490", "the scheme in lower case");
    assert(sourceKey("tcp://127.0.0.1:3490") == "tcp://127.0.0.1:3490", "not a path of the folder it was opened from");
    assert(sourceKey("serial://COM3") == "serial://COM3?baud=115200");
    assert(sourceKey("tcp://host") == "tcp://host", "a bad address stays as written, it is no file");
    assert(sourceKey("UDP://:3490") == "udp://:3490");
    assert(sourceKey("/logs/../logs/a.log") == buildNormalizedPath(absolutePath("/logs/a.log")));
    assert(sourceKey("a.log") == buildNormalizedPath(absolutePath("a.log")));
}

@("sourceExists: an address is there if it is a good one, a file if it exists")
unittest
{
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    assert(sourceExists("tcp://127.0.0.1:3490") && sourceExists("serial:///dev/ttyUSB0?baud=9600"));
    assert(!sourceExists("tcp://host") && !sourceExists("serial://"), "a bad address can't be opened");
    const path = buildPath(tempDir(), "stream_address_exists_" ~ thisProcessID.to!string ~ ".log");
    assert(!sourceExists(path));
    write(path, "one\n");
    scope (exit)
        remove(path);
    assert(sourceExists(path));
}

@("sourceStamp: of a file the file's, of a file of an archive the archive's, of a stream none")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : zipOf;
    import utils.file_stamp : FileStamp, fileStamp;

    const folder = buildPath(tempDir, "stream_address_stamp_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("dir/b.log", cast(const(ubyte)[]) "one\n"));
    assert(fileStamp(zip).exists);
    assert(sourceStamp(archiveMemberPath(zip, "dir/b.log")) == fileStamp(zip), "the archive's");
    assert(sourceStamp(zip) == fileStamp(zip));
    assert(sourceStamp("tcp://127.0.0.1:3490") == FileStamp.init && sourceStamp("udp://:3490") == FileStamp.init);
    assert(!sourceStamp(buildPath(folder, "none.log")).exists);
}

@("sourceExists: a file of an archive is there if the archive is")
unittest
{
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.archive.archive_path : archiveMemberPath;

    const archive = buildPath(tempDir(), "stream_address_exists_" ~ thisProcessID.to!string ~ ".zip");
    write(archive, "PK");
    scope (exit)
        remove(archive);
    assert(sourceExists(archiveMemberPath(archive, "dir/a.log")));
    assert(!sourceExists(archiveMemberPath(archive ~ ".gone", "a.log")));
}

@("sourceDisplayName: the file name; a stream by its kind, then where it comes from")
unittest
{
    assert(sourceDisplayName("/logs/a.log") == "a.log");
    assert(sourceDisplayName("tcp://127.0.0.1:3490") == "TCP 127.0.0.1:3490");
    assert(sourceDisplayName("tcp://[::1]:3490") == "TCP [::1]:3490");
    assert(sourceDisplayName("serial:///dev/ttyUSB0?baud=9600") == "UART ttyUSB0 @ 9600");
    assert(sourceDisplayName("serial://COM3") == "UART COM3 @ 115200");
    assert(sourceDisplayName("tcp://host") == "tcp://host", "a bad address is shown as it is");
    assert(sourceDisplayName("udp://:3490") == "UDP :3490", "every address: the port only");
}

@("parseStreamAddress: a tcp address, a name or an address, IPv6 in brackets")
unittest
{
    StreamAddress a;
    assert(parseStreamAddress("tcp://127.0.0.1:3490", a));
    assert(a.kind == StreamAddress.Kind.tcp && a.host == "127.0.0.1" && a.port == 3490);
    assert(a.toString == "tcp://127.0.0.1:3490");

    assert(parseStreamAddress("tcp://dlt.example.com:3490", a) && a.host == "dlt.example.com");
    assert(parseStreamAddress("tcp://[::1]:3490", a) && a.host == "::1" && a.port == 3490);
    assert(a.toString == "tcp://[::1]:3490", "an IPv6 address is written in brackets again");
    assert(parseStreamAddress("TCP://host:1", a) && a.host == "host", "the scheme in any case");
}

@("parseStreamAddress: a serial port with its speed, the usual one when none is written")
unittest
{
    StreamAddress a;
    assert(parseStreamAddress("serial:///dev/ttyUSB0?baud=9600", a));
    assert(a.kind == StreamAddress.Kind.serial && a.device == "/dev/ttyUSB0" && a.baud == 9600);
    assert(a.toString == "serial:///dev/ttyUSB0?baud=9600");

    assert(parseStreamAddress("serial://COM3", a) && a.device == "COM3" && a.baud == 115_200);
    assert(a.toString == "serial://COM3?baud=115200", "the speed is written out");
}

@("parseStreamAddress: a UDP address is a local port, listened on every address")
unittest
{
    StreamAddress a;
    assert(parseStreamAddress("udp://:3490", a));
    assert(a.kind == StreamAddress.Kind.udp && a.port == 3490 && a.host == "");
    assert(a.toString == "udp://:3490");
    assert(parseStreamAddress("UDP://:1", a) && a.port == 1, "the scheme in any case");
}

@("parseStreamAddress: a UDP address with a host or options is refused, a group by its own reason")
unittest
{
    import std.exception : collectException;

    StreamAddress a;
    foreach (bad; ["udp://", "udp://:", "udp://:0", "udp://:99999", "udp://:x", "udp://3490", "udp://127.0.0.1:3490",
            "udp://224.0.0.1:3490", "udp://:3490?if=192.168.1.5", "udp://: 3490"])
        assert(cast(UiTextException) collectException(parseStreamAddress(bad, a)) !is null, bad);
    const group = collectException(parseStreamAddress("udp://225.0.0.37:3491", a));
    assert(group !is null && group.msg == "\"udp://225.0.0.37:3491\" is not a good address of a stream: "
            ~ "a multicast group is not supported yet", group is null ? "" : group.msg);
    const host = collectException(parseStreamAddress("udp://127.0.0.1:3490", a));
    assert(host !is null && host.msg == "\"udp://127.0.0.1:3490\" is not a good address of a stream: "
            ~ "UDP listens on every address: udp://:port", host is null ? "" : host.msg);
}

@("byPort: a UDP and a serial stream are had from a port, a tcp one and a file not")
unittest
{
    assert(byPort("udp://:3490") && byPort("UDP://:1") && byPort("serial://COM3"));
    assert(!byPort("tcp://127.0.0.1:3490") && !byPort("/logs/a.log"));
    assert(!byPort("udp://") && !byPort("serial://"), "a bad address is no stream");
    StreamAddress a;
    assert(parseStreamAddress("udp://:3490", a) && a.byPort);
}

@("parseStreamAddress: the path of a file is not an address")
unittest
{
    StreamAddress a;
    assert(!parseStreamAddress("/logs/a.log", a));
    assert(!parseStreamAddress(`C:\logs\a.log`, a));
    assert(!parseStreamAddress("tcp:/one-slash", a), "a file of a folder named tcp:");
    assert(!parseStreamAddress("", a));
}

@("parseStreamAddress: what starts as an address and isn't one is refused with a reason")
unittest
{
    import std.exception : collectException;

    StreamAddress a;
    foreach (bad; ["tcp://", "tcp://host", "tcp://host:", "tcp://:80", "tcp://host:0", "tcp://host:99999",
            "tcp://host:12x", "tcp://[::1", "serial://", "serial://?baud=9600", "serial://COM3?baud=abc",
            "serial://COM3?baud=0", "serial://COM3?speed=9600", "tcp://ho st:1", "tcp://host :1", "tcp://[::1 ]:1",
            "tcp://ho\tst:1"])
        assert(cast(UiTextException) collectException(parseStreamAddress(bad, a)) !is null, bad);
}

@("parseStreamAddress: a path of a file with letters of many bytes is not cut in the middle of one")
unittest
{
    import std.path : absolutePath, baseName, buildNormalizedPath;

    StreamAddress a;
    foreach (path; ["ab日本.log", "日本語のログ.txt", "/logs/日本語.log", "ф.log", "aé日x.log", "abéé.log"])
    {
        assert(!parseStreamAddress(path, a), path);
        assert(sourceKey(path) == buildNormalizedPath(absolutePath(path)), path);
        assert(sourceDisplayName(path) == baseName(path), path);
        assert(!sourceExists(path), "no such file");
    }
}

@("parseStreamAddress: the refusal says which address and why, in english")
unittest
{
    import std.exception : collectException;

    StreamAddress a;
    const e = collectException(parseStreamAddress("tcp://host", a));
    assert(e !is null && e.msg == "\"tcp://host\" is not a good address of a stream: the port is missing", e is null ? "" : e.msg);
}
