//! The MCP server without a window: the documents in a store of its own, the store's thread
//! the caller's. The loop of that thread waits for a work of the store
//! (QueueStoreThread.pump(wait)) and dispatches the events of the documents; it ends in the
//! order of docs/stories/mcp.md («Потоки: правила»): the work of the sessions (mcp/shared_work: the calls waiting for
//! the store's thread refused, the sessions ended, the logs let go), the agent scans, the store's thread, the
//! documents, the copies of the files sent in logs. Over two transports: serveHeadless, one session over lines
//! of JSON (mcp/line_connection), its input read on a thread of its own, until the input ends
//! or the output can't be written; serveHttp, the sessions of Streamable HTTP on a port
//! of this machine (mcp/server), until it is told to stop. The MCP adapters of main() run them; they touch no descriptor of the process.
module mcp.headless;

import mcp.agent_scans : AgentScans;
import mcp.log_server : LogServer;
import mcp.shared_work : SharedWork;
import mcp.logs : OpenDocument;
import mcp.session : MessageSink;
import std.json : JSONValue;
import std.stdio : File;

// A log that never stops the server: a line that can't be written (its stream gone) is lost
private void delegate(string) nothrow quiet(void delegate(string line) log)
{
    return (string line) nothrow{
        if (log is null)
            return;
        try
            log(line);
        catch (Exception)
        {
        }
    };
}

// Runs the store's thread of a server without a window on this thread: `begin` starts the
// serving over the server and the work of its sessions it is given (`end` ends the loop, from any thread) and returns
// what ends the sessions; the loop runs until `end` is called or `stopped` says so. `busyChanged`: told when the agent
// scans begin and end (AgentScans.BusyChanged)
private void runStore(OpenDocument open, string version_, void delegate(string) nothrow say,
    scope void delegate() delegate(LogServer server, SharedWork work, void delegate() nothrow end) begin,
    scope bool delegate() nothrow stopped, AgentScans.BusyChanged busyChanged)
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : msecs, seconds;
    import domain.document_store : DocumentStore;
    import mcp.attachment_files : AttachmentFiles;
    import mcp.log_server : newLogServer;
    import mcp.store_thread : QueueStoreThread;

    enum period = 20.msecs; // the events of the documents are dispatched at least that often
    auto store = new DocumentStore;
    auto queue = new QueueStoreThread(5.seconds);
    auto scans = new AgentScans(0, busyChanged);
    shared bool ended;
    void end() nothrow
    {
        atomicStore(ended, true);
        try
            queue.wake();
        catch (Exception)
        {
        } // the loop sees `ended` at the end of its period anyway
    }

    AttachmentFiles copies;
    // In this order whatever throws: the documents closed, their threads joined, then the copies of the files sent in logs
    // removed (Windows removes no file still open)
    scope (exit)
        if (copies !is null)
            copies.removeAll();
    scope (exit)
        store.closeAll();
    scope (exit)
        queue.stop();
    scope (exit)
        scans.finish();
    auto server = newLogServer(store, queue, open, scans, version_);
    copies = server.attachments;
    auto work = new SharedWork(server);
    auto endSessions = begin(server, work, &end);
    scope (exit)
        work.end(endSessions); // refuses the calls waiting for this thread, ends the sessions, lets the logs go
    while (!atomicLoad(ended) && (stopped is null || !stopped()))
    {
        queue.pump(period);
        try
            store.dispatchEvents();
        catch (Exception e)
            say("an event of a document failed: " ~ e.msg);
        catch (Throwable e) // an Error may leave a lock of a document held: closeAll on the way out would hang on it
        {
            import utils.fatal : dieOn;

            dieOn("the events of the documents", e);
            throw e;
        }
    }
}

//! @brief Serves one MCP session over the lines of `input` and `output` until either ends;
//! this thread is the store's thread meanwhile
//! @param version_ - of the application, told to the client
//! @param log - takes a line on each message in and out (its method, id and size: not its
//!   text, which may hold pieces of logs), from any thread; what it throws is dropped (a log
//!   that can't be written stops nothing); null: none
//! @param askGoal - a call of run_script says its goal (ScriptSettings.askGoal): of the stand (mcp-eval run --goal)
//! @param busyChanged - told when the agent scans begin and end (AgentScans.BusyChanged): the program keeps itself at
//!   full speed meanwhile; null: nobody is told
void serveHeadless(File input, File output, OpenDocument open, string version_,
    void delegate(string line) log = null, bool askGoal = false, AgentScans.BusyChanged busyChanged = null)
{
    import core.thread : Thread;
    import mcp.line_connection : LineOutput, readLines;
    import mcp.log_session : LogSession;

    auto say = quiet(log);
    // On the heap: a closure can't hold a File
    auto source = new File, target = new File;
    *source = input;
    *target = output;
    const logged = log !is null;
    runStore(open, version_, say, (LogServer server, SharedWork work, void delegate() nothrow end) {
        MessageSink sink = new LineOutput(*target, end);
        if (logged)
            sink = new LoggedSink(sink, say);
        // before the session: LogSession takes server.script when made
        server.script.askGoal = askGoal;
        auto session = new LogSession(server, work, sink);
        // A daemon: blocked in a read when the loop ends otherwise (the output gone), it doesn't
        // keep the process
        auto reader = new Thread({
            scope (exit)
                end(); // however the reading ends: the loop waits for it
            try
                readLines(*source, (const(char)[] line) {
                    say("<- " ~ messageSummary(line));
                    session.receive(line);
                });
            catch (Exception e)
                say("the input can't be read: " ~ e.msg);
        });
        reader.isDaemon = true;
        reader.start();
        return &session.end;
    }, null, busyChanged);
}

//! @brief Serves MCP over Streamable HTTP on `port` of 127.0.0.1 (the endpoint:
//! mcp.http_path.mcpPath), a session per client (mcp/server), until `stopped` says to
//! stop; this thread is the store's thread meanwhile
//! @param port - 0: any free one
//! @param token - what every request must carry (`Authorization: Bearer`), not empty
//! @param listening - told the port once it is listened on, before the first request
//! @param log - as serveHeadless takes it
//! @param busyChanged - as serveHeadless takes it
//! @throws McpPortUnavailable if the port can't be listened on
void serveHttp(ushort port, string token, OpenDocument open, string version_, scope bool delegate() nothrow stopped,
    scope void delegate(ushort port) listening = null, void delegate(string line) log = null,
    AgentScans.BusyChanged busyChanged = null)
{
    import mcp.server : McpServer, McpServerSettings;

    auto say = quiet(log);
    runStore(open, version_, say, (LogServer server, SharedWork work, void delegate() nothrow end) {
        auto mcp = new McpServer(server, work, McpServerSettings(port, token), say);
        if (listening !is null)
            listening(mcp.port);
        mcp.start();
        return &mcp.stop;
    }, stopped, busyChanged);
}

// A sink that logs what it sends (its summary)
private final class LoggedSink : MessageSink
{
    private MessageSink _sink;
    private void delegate(string) nothrow _log;

    this(MessageSink sink, void delegate(string) nothrow log)
    {
        _sink = sink;
        _log = log;
    }

    void send(string message, const JSONValue request, bool answers)
    {
        _log("-> " ~ messageSummary(message));
        _sink.send(message, request, answers);
    }
}

//! @returns what the log tells of a message: `tools/call #3, 120 bytes`; read cheaply from
//!   its start (an answer may be large), so a field past the first 300 characters is not told
string messageSummary(const(char)[] message)
{
    import std.format : format;
    import utils.utf : repairedUtf8;

    // Of bytes of any client, the last character cut perhaps: read as characters below
    const head = repairedUtf8(message[0 .. (message.length < 300 ? message.length : 300)].idup);
    const method = stringOf(head, `"method"`), id = tokenOf(head, `"id"`);
    const size = format!"%s bytes"(message.length);
    if (method.length)
        return id.length ? format!"%s #%s, %s"(method, id, size) : format!"%s, %s"(method, size);
    return id.length ? format!"answer #%s, %s"(id, size) : size;
}

// The value of `key` in `text` up to the next "," or "}": a number or a string, quotes kept
private const(char)[] tokenOf(const(char)[] text, string key)
{
    import std.algorithm.searching : find;
    import std.string : indexOfAny, strip;

    auto rest = text.find(key);
    if (rest.length == 0)
        return null;
    rest = rest[key.length .. $].strip;
    if (rest.length == 0 || rest[0] != ':')
        return null;
    rest = rest[1 .. $].strip;
    const end = rest.indexOfAny(",}");
    return end < 0 ? null : rest[0 .. end].strip;
}

// The string value of `key` in `text`, without its quotes
private const(char)[] stringOf(const(char)[] text, string key)
{
    const token = tokenOf(text, key);
    return token.length >= 2 && token[0] == '"' && token[$ - 1] == '"' ? token[1 .. $ - 1] : null;
}

@("messageSummary: the method and id of a request, the id of an answer, the size")
unittest
{
    assert(messageSummary(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {}}`)
        == "tools/call #3, 65 bytes", messageSummary(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {}}`));
    assert(messageSummary(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)
        == "notifications/initialized, 54 bytes");
    assert(messageSummary(`{"id":"a-1","jsonrpc":"2.0","result":{}}`) == "answer #\"a-1\", 40 bytes");
    assert(messageSummary(`not json`) == "8 bytes");
    // Bytes that are no UTF-8, and a character the first 300 bytes cut
    const broken = messageSummary("{\"id\": \"\xFF\", \"method\": \"x\"}");
    assert(broken == "x #\"\uFFFD\", 26 bytes", broken);
    string cut = `{"id": "`;
    foreach (_; 0 .. 200)
        cut ~= "ж";
    foreach (pad; ["", " "])
        assert(messageSummary(pad ~ cut) == (pad.length ? "409 bytes" : "408 bytes"));
}

@("serveHeadless: a session over pipes answers, opens a log and finds its errors by a program (its scans told busy, then idle), ends at the end of the input")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : pipe, thisProcessID;

    const path = buildPath(tempDir, "mcp_headless_test_" ~ thisProcessID.to!string ~ ".log");
    string text;
    foreach (i; 0 .. 100)
        text ~= "line " ~ i.to!string ~ (i == 42 ? " ERROR here" : "") ~ "\n";
    write(path, text);
    scope (exit)
        remove(path);

    auto input = pipe(), output = pipe();
    string[] logged;
    string[] busy; // under the lock of the agent scans: one at a time
    shared bool served;
    auto server = new Thread({
        serveHeadless(input.readEnd, output.writeEnd, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o),
            "9.9.9", (string line) { synchronized logged ~= line; }, false,
            (bool isBusy) nothrow { busy ~= isBusy ? "busy" : "idle"; });
        output.writeEnd.close(); // the end of the answers for the reader below
        import core.atomic : atomicStore;

        atomicStore(served, true);
    });
    server.start();
    // Even when an assert below fails: a server left waiting for its input would hold the process at its end
    scope (exit)
        input.writeEnd.close();

    string ask(string message)
    {
        input.writeEnd.writeln(message);
        input.writeEnd.flush();
        return output.readEnd.readln();
    }

    const init = parseJSON(ask(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`));
    assert(init["result"]["serverInfo"]["version"].str == "9.9.9");
    ask(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation", "arguments": {"name": "q",`
        ~ ` "goal": "the errors"}}}`);
    const found = ask(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script", "arguments": {`
        ~ `"investigation": "q", "script": "const log = openLog(` ~ scriptStringInJson(path) ~ `); log.waitLoaded(); `
        ~ `return log.records().where(text(re(\"ERROR\")));"}}}`);
    assert(found.canFind("#42"), found);

    input.writeEnd.close(); // the client is done
    const deadline = MonoTime.currTime + 5.seconds;
    import core.atomic : atomicLoad;

    while (!atomicLoad(served) && MonoTime.currTime < deadline)
        Thread.sleep(1.seconds / 100);
    assert(atomicLoad(served), "the end of the input ends the loop");
    server.join();
    assert(output.readEnd.readln() == "", "nothing more written");
    synchronized
    {
        assert(logged.canFind!(l => l.canFind("tools/call #1")), "the messages in are logged");
        assert(logged.canFind!(l => l.canFind("answer #2")), "the answers too");
    }
    assert(busy.length >= 2 && busy[0] == "busy" && busy[$ - 1] == "idle", "told when the program ran and when it ended");
}

@("serveHeadless: the copy of a file sent in a log that a finding names goes at the end")
unittest
{
    import core.thread : Thread;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import formats.dlt.testing_utils : buildDltMessage;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.attachment_files : attachmentsRoot;
    import mcp.tool_testing : nestedLog, scriptStringInJson;
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind, endsWith;
    import std.conv : to;
    import std.file : dirEntries, exists, remove, SpanMode, tempDir, write;
    import std.path : buildPath;
    import std.process : pipe, thisProcessID;
    import std.range.primitives : walkLength;

    const path = buildPath(tempDir, "mcp_headless_copies_" ~ thisProcessID.to!string ~ ".dlt");
    enum name = "headless-copy.dlt";
    write(path, nestedLog(buildDltMessage(), name));
    scope (exit)
        remove(path);
    // The copies of `name` this process has now
    size_t copies()
    {
        const folder = buildPath(attachmentsRoot, thisProcessID.to!string);
        return exists(folder) ? dirEntries(folder, SpanMode.depth).filter!(e => e.name.endsWith(name)).walkLength : 0;
    }

    auto input = pipe(), output = pipe();
    auto server = new Thread({
        serveHeadless(input.readEnd, output.writeEnd, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o),
            "9.9.9");
    });
    server.start();
    scope (failure)
        input.writeEnd.close();

    string ask(string message)
    {
        input.writeEnd.writeln(message);
        input.writeEnd.flush();
        return output.readEnd.readln();
    }

    ask(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    ask(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation", "arguments": {"name": "q",`
        ~ ` "goal": "the file"}}}`);
    const opened = ask(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script", "arguments": {`
        ~ `"investigation": "q", "script": "const log = openLog(` ~ scriptStringInJson(path) ~ `); log.waitLoaded(); `
        ~ `const file = log.openAttachment(0); file.waitLoaded(); return file.id();"}}}`);
    assert(copies() == 1, opened);
    const added = ask(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add_finding", "arguments": {`
        ~ `"logId": 2, "records": "0", "comment": "here"}}}`);
    assert(added.canFind("Finding 1"), added);
    ask(`{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "close_investigation", "arguments": {"name": "q"}}}`);
    assert(copies() == 1, "the finding names it");
    input.writeEnd.close();
    server.join();
    assert(copies() == 0, "gone with the findings");
}

@("serveHeadless: a log that can't be written stops nothing: the answers come, the input ends it")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.process : pipe;

    auto input = pipe(), output = pipe();
    shared bool served;
    auto server = new Thread({
        serveHeadless(input.readEnd, output.writeEnd, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) null, "1",
            (string line) { throw new Exception("the log is gone"); });
        atomicStore(served, true);
    });
    server.start();
    // Even when an assert below fails: a server left waiting for its input would hold the process at its end
    scope (exit)
        input.writeEnd.close();
    input.writeEnd.writeln(`{"jsonrpc": "2.0", "id": 7, "method": "ping"}`);
    input.writeEnd.flush();
    assert(output.readEnd.readln().canFind(`"id":7`), "answered");
    input.writeEnd.close();
    const deadline = MonoTime.currTime + 5.seconds;
    while (!atomicLoad(served) && MonoTime.currTime < deadline)
        Thread.sleep(1.seconds / 100);
    assert(atomicLoad(served), "the end of the input ended the loop");
    server.join();
}

@("serveHeadless: an output that can't be written ends the loop")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.process : pipe;

    version (Posix)
    {
        import core.sys.posix.signal : SIG_IGN, SIGPIPE, signal;

        auto before = signal(SIGPIPE, SIG_IGN);
        scope (exit)
            signal(SIGPIPE, before);
    }
    auto input = pipe(), output = pipe();
    shared bool served;
    auto server = new Thread({
        serveHeadless(input.readEnd, output.writeEnd, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) null, "1");
        import core.atomic : atomicStore;

        atomicStore(served, true);
    });
    server.start();
    // Even when an assert below fails: a server left waiting for its input would hold the process at its end
    scope (exit)
        input.writeEnd.close();
    output.readEnd.close(); // the client went away, its input still open
    input.writeEnd.writeln(`{"jsonrpc": "2.0", "id": 0, "method": "ping"}`);
    input.writeEnd.flush();
    const deadline = MonoTime.currTime + 5.seconds;
    import core.atomic : atomicLoad;

    while (!atomicLoad(served) && MonoTime.currTime < deadline)
        Thread.sleep(1.seconds / 100);
    assert(atomicLoad(served), "the answer that couldn't be written ended the loop");
    server.join();
    input.writeEnd.close();
}

@("serveHttp: a session over HTTP opens a log and finds its errors by a program; told to stop, it ends")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind, countUntil, find;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.format : format;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : InternetAddress, TcpSocket;
    import std.string : strip;

    const path = buildPath(tempDir, "mcp_http_test_" ~ thisProcessID.to!string ~ ".log");
    string text;
    foreach (i; 0 .. 100)
        text ~= "line " ~ i.to!string ~ (i == 42 ? " ERROR here" : "") ~ "\n";
    write(path, text);
    scope (exit)
        remove(path);

    shared bool stop, served;
    shared ushort port;
    enum token = "0123456789abcdef0123456789abcdef";
    auto server = new Thread({
        serveHttp(0, token, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o), "9.9.9",
            () => atomicLoad(stop), (ushort listened) { atomicStore(port, listened); });
        atomicStore(served, true);
    });
    server.start();
    // Even when an assert below fails: a server never told to stop would hold the process at its end
    scope (exit)
        atomicStore(stop, true);
    const deadline = MonoTime.currTime + 5.seconds;
    while (atomicLoad(port) == 0 && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(port) != 0);

    // A POST of `message`; the whole response, its head too
    string post(string message, string session = null)
    {
        auto client = new TcpSocket(new InternetAddress("127.0.0.1", atomicLoad(port)));
        scope (exit)
            client.close();
        client.send(format!"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\n%sContent-Length: %s\r\n\r\n%s"(
            token, session.length ? "Mcp-Session-Id: " ~ session ~ "\r\n" : "", message.length, message));
        string answer;
        ubyte[4096] buffer;
        for (;;)
        {
            const n = client.receive(buffer[]);
            if (n <= 0)
                return answer;
            answer ~= cast(string) buffer[0 .. n].idup;
        }
    }

    string bodyOf(string response)
    {
        return response[response.countUntil("\r\n\r\n") + 4 .. $];
    }

    const first = post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    assert(parseJSON(bodyOf(first))["result"]["serverInfo"]["version"].str == "9.9.9", first);
    auto named = first.find("Mcp-Session-Id: ")["Mcp-Session-Id: ".length .. $];
    const session = named[0 .. named.countUntil("\r\n")].strip;
    assert(session.length == 32, first);

    post(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation", "arguments": {"name": "q",`
        ~ ` "goal": "the errors"}}}`, session);
    const found = post(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script", "arguments": {`
        ~ `"investigation": "q", "script": "const log = openLog(` ~ scriptStringInJson(path) ~ `); log.waitLoaded(); `
        ~ `return log.records().where(text(re(\"ERROR\")));"}}}`, session);
    assert(found.canFind("#42"), found);

    atomicStore(stop, true);
    const ending = MonoTime.currTime + 5.seconds;
    while (!atomicLoad(served) && MonoTime.currTime < ending)
        Thread.sleep(10.msecs);
    assert(atomicLoad(served), "told to stop, the loop ended with its session open");
    server.join();
}
