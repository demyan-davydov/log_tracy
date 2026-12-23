//! openByteSource: the source of the bytes of a log by its "path": a file, a file of an archive
//! (`bundle.zip/dir/trace.dlt`, a gz), or a stream (TCP, serial, UDP) by its address.
module log_core.source_open;

import log_core.archive_source : ArchiveSource;
import log_core.byte_source : ByteSource, FileSource;
import log_core.stream_address : parseStreamAddress, StreamAddress;
import log_core.stream_source : StreamSource;
import log_core.tcp_transport : TcpTransport;
import log_core.transport : Transport;
import log_core.uart_transport : UartTransport;
import log_core.udp_transport : UdpEndpoint, UdpTransport;

//! @param path - the path of a file, or the address of a stream (log_core.stream_address)
//! @return the source of its bytes; a stream is already connecting, its bytes spooled to a file
//! the source owns
//! @throws Exception if the file can't be opened, or the address is not a good one
ByteSource openByteSource(string path)
{
    StreamAddress address;
    if (!parseStreamAddress(path, address))
        return fileSourceOf(path);
    final switch (address.kind)
    {
    case StreamAddress.Kind.tcp:
        return new StreamSource(new TcpTransport(address.host, address.port));
    case StreamAddress.Kind.serial:
        return new StreamSource(new UartTransport(address.device, address.baud));
    case StreamAddress.Kind.udp:
        return new StreamSource(new UdpTransport(UdpEndpoint("", address.port)));
    }
}

//! The source of a file: of an archive by its path in it (`bundle.zip/dir/trace.dlt`), of a gz
//! the file in it, else the file as it is
private ByteSource fileSourceOf(string path)
{
    import utils.archive.archive : ArchiveKind, archiveKindAt, holdsFiles;
    import utils.archive.archive_path : ArchivePath, isFileAt, splitArchivePath;
    import utils.tr_text : TrTextException, trText;

    ArchivePath inArchive;
    if (splitArchivePath(path, p => isFileAt(p), inArchive))
        return new ArchiveSource(inArchive.archive, inArchive.inner);
    const kind = archiveKindAt(path);
    if (holdsFiles(kind))
        throw new TrTextException(trText("{path} is an archive: open a file in it", "path", path));
    if (kind == ArchiveKind.gz)
        return new ArchiveSource(path, "");
    return new FileSource(path); // a file that can't be read tells why, as ever
}

@("openByteSource: a path is a file, a tcp address is a stream that gives the bytes of the server")
unittest
{
    import log_core.stream_source : pollUntil;
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const file = buildPath(tempDir(), "source_open_" ~ thisProcessID.to!string ~ ".log");
    write(file, "one\n");
    scope (exit)
        remove(file);
    auto plain = openByteSource(file);
    assert(cast(FileSource) plain !is null && plain.state.tail == 4);
    plain.close();

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto stream = openByteSource("tcp://127.0.0.1:" ~ server.port.to!string);
    scope (exit)
        stream.close();
    auto polled = cast(StreamSource) stream;
    assert(polled !is null);
    auto client = server.accept();
    send(client, "one\n");
    pollUntil(polled, 4);
    assert(cast(const(char)[]) stream.data == "one\n");
}

@("openByteSource: a serial address is a stream too, a port that is not there is tried again")
unittest
{
    auto stream = openByteSource("serial:///dev/log_tracy_no_such_port?baud=9600");
    assert(cast(StreamSource) stream !is null);
    assert(stream.state.expectsMore && stream.state.link == ByteSource.Link.retrying);
    stream.close();
    assert(stream.state.ended);
}


version (unittest)
{
    import utils.anon_file : testFolder;
    import utils.archive.samples : gzipped, zipOf;
}

@("openByteSource: a path in an archive, as if it were a folder, is the file of the archive")
unittest
{
    import log_core.archive_source : ArchiveSource;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.archive.archive_path : archiveMemberPath;

    const folder = testFolder("source_open_member");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("dir/b.log", cast(const(ubyte)[]) "one\n"));
    auto source = openByteSource(archiveMemberPath(zip, "dir/b.log"));
    scope (exit)
        source.close();
    assert(cast(ArchiveSource) source !is null);
}

@("openByteSource: a gz is its file; a zip itself is an archive to open a file of")
unittest
{
    import log_core.archive_source : ArchiveSource;
    import std.exception : assertThrown;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.tr_text : TrTextException;

    const folder = testFolder("source_open_gz");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log.gz");
    write(path, gzipped(cast(const(ubyte)[]) "one\n"));
    auto source = openByteSource(path);
    scope (exit)
        source.close();
    assert(cast(ArchiveSource) source !is null);

    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("b.log", cast(const(ubyte)[]) "one\n"));
    assertThrown!TrTextException(openByteSource(zip));
    assertThrown(openByteSource(buildPath(folder, "none.log")), "no such file: as ever");
}

version (Posix)
@("openByteSource: a pipe and a folder are refused at once, a pipe with no writer isn't waited for")
unittest
{
    import core.sys.posix.fcntl : O_NONBLOCK, O_RDWR, open;
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : close;
    import core.thread : Thread;
    import core.time : seconds;
    import std.conv : octal;
    import std.exception : assertThrown;
    import std.file : rmdirRecurse;
    import std.path : buildPath;
    import std.string : toStringz;
    import utils.tr_text : TrTextException;

    const folder = testFolder("source_open_pipe");
    scope (exit)
        rmdirRecurse(folder);
    const pipe = buildPath(folder, "pipe");
    assert(mkfifo(pipe.toStringz, octal!600) == 0);
    // A writer that comes later: an open that waits ends the test failed, not hanging
    auto writer = new Thread({
        Thread.sleep(2.seconds);
        const fd = open(pipe.toStringz, O_RDWR | O_NONBLOCK);
        Thread.sleep(1.seconds);
        close(fd);
    });
    writer.isDaemon = true;
    writer.start();
    assertThrown!TrTextException(openByteSource(pipe));
    assertThrown!TrTextException(openByteSource(folder));
}
