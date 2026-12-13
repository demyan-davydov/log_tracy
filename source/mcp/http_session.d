//! HttpSession: a session of the Streamable HTTP transport (mcp/http_transport), between the MCP session it feeds and
//! the POSTs waiting for their answers. It hands each message the MCP session sends to the request it belongs to (its
//! channel), where the thread of that POST waits for it; it knows when it was last busy (idle) and ends its MCP
//! session once.
module mcp.http_session;

import core.time : Duration, MonoTime;
import mcp.session : MessageSink;
import mcp.session_status : SessionEnd;
import std.json : JSONValue;

//! One session as a transport feeds it: every message received, in order; its end, and why
struct Served
{
    void delegate(const(char)[] message) receive;
    void delegate(SessionEnd why) end;
}

//! Why a request waiting gets no answer any more
enum Gone : ubyte
{
    no,
    cancelled, // by the client (notifications/cancelled): a cancelled request is not answered
    ended, // the session ended
}

//! What came for a request waiting (HttpSession.wait)
struct Waited
{
    string[] messages; // sent for it since the last wait, in order
    bool answered; // its answer is the last of them
    Gone gone;
    bool timedOut; // nothing came in the time given
}

//! Whether a request was taken to wait for its answer
enum Opened : ubyte
{
    yes,
    running, // a request of the same id still waits
    ended, // the session ended
}

//! A session of the transport: the sink of its MCP session; any thread
final class HttpSession : MessageSink
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;

    // What the session sent for a request waiting
    private static final class Channel
    {
        string[] messages; // not taken yet
        bool answered; // its response is among them, the last
        Gone gone;
    }

    immutable string id;
    Served served;
    private Mutex _lock; // over _channels and _ended
    private Condition _changed;
    private Channel[string] _channels; // by the text of the id of the request
    private bool _ended;
    private MonoTime _active; // when its last request ended, or it started
    private Mutex _receiving; // the session takes its messages one at a time

    this(string id)
    {
        this.id = id;
        _active = MonoTime.currTime;
        _lock = new Mutex;
        _changed = new Condition(_lock);
        _receiving = new Mutex;
    }

    // Enough of the id to tell sessions apart in a log: the whole id opens the session
    string shortId() const pure nothrow @safe
    {
        return id.length > 8 ? id[0 .. 8] : id;
    }

    void receive(const(char)[] message)
    {
        synchronized (_receiving)
            served.receive(message);
    }

    // MessageSink: any thread. A message of no request waiting is dropped: its client is gone
    void send(string message, const JSONValue request, bool answers)
    {
        synchronized (_lock)
            if (auto channel = request.toString in _channels)
            {
                channel.messages ~= message;
                if (answers)
                    channel.answered = true;
                _changed.notifyAll();
            }
    }

    Opened open(string key)
    {
        synchronized (_lock)
        {
            if (_ended)
                return Opened.ended;
            if (key in _channels)
                return Opened.running;
            _channels[key] = new Channel;
            return Opened.yes;
        }
    }

    void close(string key) nothrow
    {
        _lock.lock_nothrow();
        _channels.remove(key);
        _active = MonoTime.currTime;
        _lock.unlock_nothrow();
    }

    // A message that is no request (a notification, an answer of the client) came
    void touch() nothrow
    {
        _lock.lock_nothrow();
        _active = MonoTime.currTime;
        _lock.unlock_nothrow();
    }

    // True if no request of it waits and none ended in `limit` before `now`
    bool idle(Duration limit, MonoTime now)
    {
        synchronized (_lock)
            return _channels.length == 0 && now - _active >= limit;
    }

    //! @brief Waits for the next messages of the request `key`, its answer, or that none comes, at most `upTo`
    //! (Duration.max: no end), however often the messages of other requests come meanwhile
    Waited wait(string key, Duration upTo = Duration.max)
    {
        const deadline = upTo == Duration.max ? MonoTime.max : MonoTime.currTime + upTo;
        synchronized (_lock)
        {
            auto channel = _channels[key];
            while (channel.messages.length == 0 && !channel.answered && channel.gone == Gone.no)
            {
                if (deadline == MonoTime.max)
                    _changed.wait();
                else
                {
                    const left = deadline - MonoTime.currTime;
                    if (left <= Duration.zero)
                        return Waited(null, false, Gone.no, true);
                    _changed.wait(left);
                }
            }
            auto waited = Waited(channel.messages, channel.answered, channel.gone, false);
            channel.messages = null;
            return waited;
        }
    }

    //! @brief Cancels the request `key` (the JSON text of its id) as its client would by notifications/cancelled: no
    //! answer waits for it, the MCP session cancels its call
    void cancel(string key)
    {
        abandon(key, Gone.cancelled);
        receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": ` ~ key ~ `}}`);
    }

    void abandon(string key, Gone why)
    {
        synchronized (_lock)
            if (auto channel = key in _channels)
            {
                channel.gone = why;
                _changed.notifyAll();
            }
    }

    // Ends the session for `why`: its requests waiting get no answer; then the MCP session ends
    void finish(SessionEnd why)
    {
        synchronized (_lock)
        {
            if (_ended)
                return;
            _ended = true;
            foreach (channel; _channels)
                channel.gone = Gone.ended;
            _changed.notifyAll();
        }
        served.end(why);
    }
}

@("HttpSession: wait ends once its time passed, however often the messages of other requests wake it")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;

    auto session = new HttpSession("s");
    assert(session.open("1") == Opened.yes && session.open("2") == Opened.yes);
    auto stop = new shared bool;
    auto chatter = new Thread({
        const end = MonoTime.currTime + 2.seconds; // a wait that never ends would wait this long
        while (!atomicLoad(*stop) && MonoTime.currTime < end)
        {
            session.send(`{}`, JSONValue(2), false);
            Thread.sleep(5.msecs);
        }
    });
    chatter.start();
    scope (exit)
    {
        atomicStore(*stop, true);
        chatter.join();
    }
    const started = MonoTime.currTime;
    const waited = session.wait("1", 50.msecs);
    assert(waited.timedOut && waited.messages.length == 0 && !waited.answered && waited.gone == Gone.no);
    assert(MonoTime.currTime - started < 1.seconds, "the messages of request 2 put the end off");
}

@("HttpSession: wait gives what came for its request: the messages, the answer last, or why none comes")
unittest
{
    auto session = new HttpSession("s");
    assert(session.open("1") == Opened.yes && session.open("2") == Opened.yes);
    session.send(`{"progress": 1}`, JSONValue(1), false);
    session.send(`{"result": 1}`, JSONValue(1), true);
    const answered = session.wait("1");
    assert(answered.messages == [`{"progress": 1}`, `{"result": 1}`] && answered.answered && !answered.timedOut);
    session.abandon("2", Gone.cancelled);
    const cancelled = session.wait("2");
    assert(cancelled.messages.length == 0 && cancelled.gone == Gone.cancelled && !cancelled.timedOut);
}
