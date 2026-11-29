//! StreamIndicator: which mark the tab of a stream shows, by the status its document tells, and
//! the mark as the script gets it (StreamMark).
module ui.stream_indicator;

import domain.document : StreamStatus;
import log_core.byte_source : ByteSource;
import std.json : JSONValue;

//! The mark on the tab of a stream (resources/tabs.js draws it; its name goes to the script)
enum StreamIndicator
{
    receiving, //! bytes are coming
    quiet, //! connected (a port bound), nothing coming
    retrying, //! the connection or the port is being tried again (or not told yet)
    ended, //! no more will come, what came is kept
    failed, //! what comes can't be kept or seen
}

//! The mark of a stream in `status`: a failure first, then the end, then the connection
StreamIndicator indicatorOf(in StreamStatus status) pure nothrow @nogc @safe
{
    if (status.failed)
        return StreamIndicator.failed;
    if (status.ended)
        return StreamIndicator.ended;
    if (status.link != ByteSource.Link.online)
        return StreamIndicator.retrying;
    return status.receiving ? StreamIndicator.receiving : StreamIndicator.quiet;
}

//! @brief The mark of the tab of a document: none for a file. Starts as being connected (no
//! status told yet), and as changed: a document opened anew in a tab (Retry, Open As) has a tab
//! that shows the mark of the one before, so its first one is told
struct StreamMark
{
    bool stream; //! the document is of a stream (its address tells it): it has a mark
    bool byPort; //! the stream is had from a port (udp, serial): the title of the mark says "port"
    StreamIndicator indicator = StreamIndicator.retrying;
    bool changed; //! since it was last told to the script (taken by the caller)

    this(bool stream, bool byPort) pure nothrow @nogc @safe
    {
        this.stream = stream;
        this.byPort = byPort;
        changed = stream;
    }

    //! Takes the status a document told: changed if its mark is another one now
    void take(in StreamStatus status) pure nothrow @nogc @safe
    {
        if (!stream)
            return;
        const next = indicatorOf(status);
        if (next == indicator)
            return;
        indicator = next;
        changed = true;
    }

    //! For the script: {"indicator", "byPort"}, null for a file
    JSONValue toJson() const
    {
        import std.conv : to;

        if (!stream)
            return JSONValue(null);
        return JSONValue(["indicator": JSONValue(indicator.to!string), "byPort": JSONValue(byPort)]);
    }
}

@("StreamMark: a stream's first mark is to be told, a change of it too, the same mark not; a file has none")
unittest
{
    auto mark = StreamMark(true, false);
    assert(mark.changed && mark.indicator == StreamIndicator.retrying);
    mark.changed = false;
    mark.take(StreamStatus(ByteSource.Link.retrying));
    assert(!mark.changed, "the same mark");
    mark.take(StreamStatus(ByteSource.Link.online));
    assert(mark.changed && mark.indicator == StreamIndicator.quiet);
    assert(mark.toJson()["indicator"].str == "quiet" && !mark.toJson()["byPort"].boolean);

    auto file = StreamMark(false, false);
    file.take(StreamStatus(ByteSource.Link.online, false, false, true));
    assert(!file.changed && file.toJson().isNull);
}

@("indicatorOf: a failure above the end, the end above the link, receiving only while online")
unittest
{
    alias Link = ByteSource.Link;
    assert(indicatorOf(StreamStatus(Link.online, false, false, true)) == StreamIndicator.receiving);
    assert(indicatorOf(StreamStatus(Link.online)) == StreamIndicator.quiet);
    assert(indicatorOf(StreamStatus(Link.retrying)) == StreamIndicator.retrying);
    assert(indicatorOf(StreamStatus(Link.retrying, false, false, true)) == StreamIndicator.retrying,
        "the bytes of before don't make a lost connection receiving");
    assert(indicatorOf(StreamStatus(Link.disconnected, true)) == StreamIndicator.ended);
    assert(indicatorOf(StreamStatus(Link.disconnected, true, true)) == StreamIndicator.failed);
    assert(indicatorOf(StreamStatus(Link.online, false, true, true)) == StreamIndicator.failed,
        "a source that can't be read while bytes come");
}
