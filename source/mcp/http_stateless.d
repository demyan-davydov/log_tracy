//! StatelessRequests: the requests of revision 2026-07-28 (stateless, their version in `_meta`) as the Streamable
//! HTTP transport (mcp/http_transport) serves them, without a session of the client (docs/stories/mcp-stateless.md).
//! One HttpSession serves them all, made for the first and anew once it ended; each request is admitted under an id
//! of its own (`request-N`), so that the requests of two clients with the same id don't meet, and its answer goes
//! back with the client's id (withId). Also whether the headers of such a request say what it does (checkHeaders).
module mcp.http_stateless;

import core.time : Duration, MonoTime;
import mcp.http_session : HttpSession, Opened;
import mcp.json_rpc : ErrorCode, Message;
import std.json : JSONValue;
import utils.http_message : HttpRequest;

//! @brief The session serving the stateless requests and the ids it gives them; any thread. The transport ends the
//! session (HttpSession.finish) once it let go of it here (endingIdle, ending, endingAll)
final class StatelessRequests
{
    import core.sync.mutex : Mutex;

    private HttpSession delegate() _newSession;
    private Mutex _lock; // over the rest: a session is made, a request admitted and a session let go under it
    private HttpSession _session; // null: none yet, or let go to be ended
    private ulong _ownIds; // the ids given so far
    private bool _ended;

    //! A request admitted: the session serving it and the id it has there, a channel open under its text (`key`)
    struct Admitted
    {
        HttpSession session; // null: none admitted, the transport ended
        JSONValue ownId;
        string key;
    }

    //! @param newSession - a new session of the transport, its MCP session started
    this(HttpSession delegate() newSession)
    {
        _newSession = newSession;
        _lock = new Mutex;
    }

    //! @brief Admits a request: opens its channel in the session, made if there is none. Close the channel
    //! (HttpSession.close of `key`) once the request is answered. Never a session ended: one is let go under the
    //! same lock
    //! @returns Admitted.init once the transport ended (endingAll)
    Admitted admit()
    {
        import std.conv : to;

        synchronized (_lock)
        {
            if (_ended)
                return Admitted.init;
            if (_session is null)
                _session = _newSession(); // the server's own locks are taken there, never this one
            const own = JSONValue("request-" ~ (++_ownIds).to!string);
            const key = own.toString;
            const opened = _session.open(key);
            assert(opened == Opened.yes, "an own id is never taken twice, a session is let go before it ends");
            return Admitted(_session, own, key);
        }
    }

    //! @returns the session if it is idle for `limit` at `now` (HttpSession.idle), let go for the caller to end; null
    //!   if not
    HttpSession endingIdle(Duration limit, MonoTime now)
    {
        synchronized (_lock)
            return _session !is null && _session.idle(limit, now) ? letGo() : null;
    }

    //! @returns the session if it is named `id`, let go for the caller to end; null if not
    HttpSession ending(string id)
    {
        synchronized (_lock)
            return _session !is null && _session.id == id ? letGo() : null;
    }

    //! @returns the session, let go for the caller to end; null if there is none. No request is admitted after it
    HttpSession endingAll()
    {
        synchronized (_lock)
        {
            _ended = true;
            return _session !is null ? letGo() : null;
        }
    }

    //! @returns 1 while a session serves the requests, else 0
    size_t sessions()
    {
        synchronized (_lock)
            return _session !is null;
    }

    // The session, forgotten: the next request admitted makes a new one. _lock held
    private HttpSession letGo()
    {
        auto session = _session;
        _session = null;
        return session;
    }
}

//! Whether the headers of a request say what it does
struct HeaderCheck
{
    ErrorCode code; // headerMismatch, or unsupportedProtocolVersion if both name a version the server doesn't speak
    string why; // empty: they do
    JSONValue data; // of the error; null for none
}

//! @returns whether the headers of `request` say what `message`, a stateless request (isStateless), does: its version,
//!   its method, the tool it calls or the task it asks about (mcp/request_meta.statelessHeaders). A request without
//!   Mcp-Name is let through for now: whether Claude Code sends it is not seen yet
//!   (docs/experiments/2026-12-13-claude-code-mcp-2026-07-28.md)
HeaderCheck checkHeaders(ref const HttpRequest request, ref const Message message)
{
    import mcp.request_meta : statelessHeaders, statelessProtocolVersions, statelessVersion, unsupportedVersionData;
    import std.algorithm.searching : canFind;
    import std.uni : toLower;

    const asked = statelessVersion(message.params);
    assert(asked !is null, "a stateless request");
    const sent = request.header("mcp-protocol-version");
    if (sent != asked)
        return HeaderCheck(ErrorCode.headerMismatch, "MCP-Protocol-Version '" ~ sent
            ~ "' is not the version of _meta, " ~ asked);
    if (!statelessProtocolVersions.canFind(asked))
        return HeaderCheck(ErrorCode.unsupportedProtocolVersion, "Unsupported protocol version",
            unsupportedVersionData(asked));
    foreach (header; statelessHeaders(asked, message.method, message.params))
    {
        const value = request.header(header[0].toLower);
        if (value.length == 0 && header[0] == "Mcp-Name")
            continue; // a trial, see above
        if (value != header[1])
            return HeaderCheck(ErrorCode.headerMismatch, header[0] ~ " '" ~ value ~ "' is not what the request says, "
                ~ header[1]);
    }
    return HeaderCheck.init;
}

//! @returns `message` (a request or a response, valid JSON) with the id `id`
string withId(const(char)[] message, const JSONValue id)
{
    import std.json : parseJSON;

    auto json = parseJSON(message);
    json["id"] = id;
    return json.toString;
}

version (unittest)
{
    import mcp.session_status : SessionEnd;

    private StatelessRequests requests(size_t* made)
    {
        import mcp.http_session : Served;
        import std.conv : to;

        return new StatelessRequests(() {
            auto session = new HttpSession("s" ~ (++*made).to!string);
            session.served = Served((const(char)[] message) {}, (SessionEnd why) {});
            return session;
        });
    }
}

@("StatelessRequests: one session admits every request, each under an id of its own")
unittest
{
    size_t made;
    auto stateless = requests(&made);
    const first = stateless.admit(), second = stateless.admit();
    assert(first.session is second.session && made == 1 && stateless.sessions == 1);
    assert(first.ownId.str == "request-1" && first.key == `"request-1"` && second.ownId.str == "request-2");
}

@("StatelessRequests: a session let go is made anew for the next request; after endingAll none is")
unittest
{
    size_t made;
    auto stateless = requests(&made);
    auto first = stateless.admit();
    assert(stateless.ending("another") is null);
    assert(stateless.ending(first.session.id) is first.session && stateless.sessions == 0);
    first.session.finish(SessionEnd.user);
    const second = stateless.admit();
    assert(second.session !is first.session && made == 2, "a session let go never admits a request");
    assert(stateless.endingAll() is second.session);
    assert(stateless.admit().session is null && stateless.sessions == 0);
}

@("StatelessRequests: endingIdle lets go of a session no request waits in")
unittest
{
    import core.time : seconds;

    size_t made;
    auto stateless = requests(&made);
    auto admitted = stateless.admit();
    const later = MonoTime.currTime + 10.seconds;
    assert(stateless.endingIdle(Duration.zero, later) is null, "a request waits");
    admitted.session.close(admitted.key);
    assert(stateless.endingIdle(Duration.zero, later) is admitted.session);
}

@("withId: the id replaced, the rest kept")
unittest
{
    import std.json : parseJSON;

    const text = withId(`{"jsonrpc": "2.0", "id": "request-3", "result": {"a": 1}}`, JSONValue(7));
    assert(parseJSON(text)["id"].integer == 7 && parseJSON(text)["result"]["a"].integer == 1);
}
