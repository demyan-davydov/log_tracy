//! StreamReport: what a document says of its stream and when: the status its tab shows and why
//! it shows no record, each told once until it changes (LogDocument publishes them).
module domain.stream_report;

import core.time : MonoTime, msecs;
import domain.document : DocumentState, StreamStatus, streamStatusOf, StreamWait, streamWaitOf, streamWaitSettled;

//! @brief What was told of a stream, and what is to be told now. Pure of any thread and clock:
//! the document gives its state and the time. Made for every document, a file too
struct StreamReport
{
    //! How long a stream is told receiving after its bytes last grew (what its tab shows)
    enum receivingHold = 2000.msecs;

    private bool _isStream; // a stream: only it has a wait to tell
    private StreamWait _toldWait; // what takeWait last told
    private bool _statusTold; // a status was told once
    private StreamStatus _toldStatus; // what takeStatus last told
    private ulong _bytesSeen; // the bytes that had come when they last grew (before it was opened, first)
    private MonoTime _grewAt; // when they last grew; MonoTime.init: never

    //! @param isStream - the log is a stream, ended or not: a file is never waited for
    //! @param bytes - those that came before the log is opened (a capture opened anew: none of
    //! them came now)
    this(bool isStream, ulong bytes) pure nothrow @nogc @safe
    {
        _isStream = isStream;
        _bytesSeen = bytes;
    }

    //! The status of the stream (streamStatusOf) in `state` at `now`, if it is to be told: the
    //! first one, and every change. Told of a file too: the interface knows which documents
    //! are streams
    //! @return false if there is nothing new
    bool takeStatus(in DocumentState state, MonoTime now, out StreamStatus status) pure nothrow @nogc @safe
    {
        // What came, not what the log has taken: nothing is taken while a pass runs
        if (state.receivedBytes > _bytesSeen)
        {
            _bytesSeen = state.receivedBytes;
            _grewAt = now;
        }
        const receiving = _grewAt != MonoTime.init && now - _grewAt < receivingHold;
        status = streamStatusOf(state, receiving);
        if (_statusTold && status == _toldStatus)
            return false;
        _statusTold = true;
        _toldStatus = status;
        return true;
    }

    //! The status takeStatus told last; false if none yet
    bool toldStatus(out StreamStatus status) const pure nothrow @nogc @safe
    {
        status = _toldStatus;
        return _statusTold;
    }

    //! Why a stream shows no record, as takeWait told it last (none before it told anything)
    StreamWait toldWait() const pure nothrow @nogc @safe
    {
        return _toldWait;
    }

    //! Why a stream shows no record (streamWaitOf), if it is other than told before
    //! @param splitting - bytes are being split, or the format of the first ones is waited for:
    //! nothing is told of a stream without a record meanwhile (streamWaitSettled), or the wait
    //! would flicker with every poll of a stream that sends no whole record
    //! @return false if there is nothing new
    bool takeWait(in DocumentState state, bool splitting, out StreamWait wait) pure nothrow @nogc @safe
    {
        if (!_isStream || !streamWaitSettled(state, splitting))
            return false;
        wait = streamWaitOf(state);
        if (wait == _toldWait)
            return false;
        _toldWait = wait;
        return true;
    }
}

version (unittest)
{
    import log_core.byte_source : ByteSource;
}

@("StreamReport.takeStatus: the first status, then changes; receiving for a while after the bytes grew")
unittest
{
    import core.time : msecs;

    auto report = StreamReport(true, 10);
    DocumentState state;
    state.expectsMore = true;
    state.receivedBytes = 10;
    const start = MonoTime.currTime;
    StreamStatus status;
    assert(report.takeStatus(state, start, status) && !status.receiving, "the bytes it had came before");
    assert(!report.takeStatus(state, start, status), "told once");

    state.receivedBytes = 11; // not taken into the log yet: a pass runs, nothing polls
    assert(report.takeStatus(state, start, status) && status.receiving);
    assert(!report.takeStatus(state, start + StreamReport.receivingHold - 1.msecs, status), "still receiving");
    assert(report.takeStatus(state, start + StreamReport.receivingHold, status) && !status.receiving);
}

@("StreamReport.takeWait: a change of the wait of a stream, nothing while bytes are split, none of a file")
unittest
{
    auto report = StreamReport(true, 0);
    DocumentState state;
    state.expectsMore = true;
    state.indexed = true;
    state.link = ByteSource.Link.retrying;
    StreamWait wait;
    assert(!report.takeWait(state, true, wait), "being split");
    assert(report.takeWait(state, false, wait) && wait == StreamWait.connecting);
    assert(!report.takeWait(state, false, wait), "told once");
    state.link = ByteSource.Link.online;
    state.records = 1;
    assert(report.takeWait(state, true, wait) && wait == StreamWait.none, "a record: nothing to wait for");

    auto file = StreamReport(false, 0);
    state.records = 0;
    assert(!file.takeWait(state, false, wait));
}

@("StreamReport: what it told last, for a view that begins with a document open for long")
unittest
{
    auto report = StreamReport(true, 0);
    StreamStatus status;
    assert(!report.toldStatus(status), "nothing told yet");
    assert(report.toldWait == StreamWait.none);

    DocumentState state;
    state.expectsMore = true;
    state.indexed = true;
    state.link = ByteSource.Link.retrying;
    StreamWait wait;
    assert(report.takeWait(state, false, wait) && report.toldWait == StreamWait.connecting);
    StreamStatus taken;
    assert(report.takeStatus(state, MonoTime.currTime, taken));
    assert(report.toldStatus(status) && status == taken);
}
