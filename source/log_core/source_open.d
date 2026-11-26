//! openByteSource: the source of the bytes of a log by its "path": a file, or a stream by its address.
module log_core.source_open;

import log_core.byte_source : ByteSource, FileSource;
import log_core.spool_dir : newSpoolPath;
import log_core.stream_address : parseStreamAddress, StreamAddress;
import log_core.stream_source : StreamSource;
import log_core.tcp_transport : TcpTransport;
import log_core.transport : Transport;
import log_core.uart_transport : UartTransport;

//! @param path - the path of a file, or the address of a stream (log_core.stream_address)
//! @return the source of its bytes; a stream is already connecting, its bytes spooled to a file
//! the source owns
//! @throws Exception if the file can't be opened, or the address is not a good one
ByteSource openByteSource(string path)
{
    StreamAddress address;
    if (!parseStreamAddress(path, address))
        return new FileSource(path);
    final switch (address.kind)
    {
    case StreamAddress.Kind.tcp:
        return new StreamSource(new TcpTransport(address.host, address.port), newSpoolPath());
    case StreamAddress.Kind.serial:
        return new StreamSource(new UartTransport(address.device, address.baud), newSpoolPath());
    }
}

@("openByteSource: a path is a file, a tcp address is a stream with a spool that goes with it")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import log_core.spool_dir : spoolFolder;
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;
    import std.file : dirEntries, remove, SpanMode, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const file = buildPath(tempDir(), "source_open_" ~ thisProcessID.to!string ~ ".log");
    write(file, "one\n");
    scope (exit)
        remove(file);
    auto plain = openByteSource(file);
    assert(cast(FileSource) plain !is null && plain.state.tail == 4);
    plain.close();

    size_t spools()
    {
        size_t count;
        foreach (entry; dirEntries(spoolFolder, thisProcessID.to!string ~ "-*.spool", SpanMode.shallow))
            ++count;
        return count;
    }

    auto server = new LocalServer;
    scope (exit)
        server.close();
    const before = spools();
    auto stream = openByteSource("tcp://127.0.0.1:" ~ server.port.to!string);
    assert(cast(StreamSource) stream !is null);
    assert(spools() == before + 1);
    auto client = server.accept();
    send(client, "one\n");
    client.close();
    stream.close();
    assert(spools() == before, "the spool goes with the source");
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
