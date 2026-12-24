//! Tool: a tool of the server as the tools make it and the session calls it: what it tells of itself, what it answers
//! (ToolResult, its notes), what a call may do while it runs (CallContext). It knows no protocol: the session
//! (mcp/session) writes the answers and the progress. How a call is refused is mcp/tool_error.
module mcp.tool;

import core.time : Duration;
import mcp.call_journal : InvestigationStep;
import mcp.caller : Caller;
import std.json : JSONValue;

//! The hints MCP gives a client about a tool (`annotations`): a client may ask the user
//! before it calls one that changes something
struct ToolAnnotations
{
    bool readOnly; // changes nothing
    bool destructive; // may destroy what is there (overwrite a file); only if not readOnly
    bool idempotent; // calling it again with the same arguments changes nothing more
}

//! What a tool answers: a text for the model, and the same as data when the tool has an
//! output schema
struct ToolResult
{
    string text;
    JSONValue structured; // an object matching the output schema; null if none
    bool isError; // the call failed: `text` says why and what to do
}

//! The most characters of one answer (of a program, the findings). Claude Code gives the model the data of an answer
//! as JSON, and one past 50,000 characters it writes to a file instead: the rest up to there is for the notes and marks
//! added to an answer
enum size_t answerBudget = 40_000;

//! @returns the answer of a tool whose text is `head`, then `rows` (the lines that show the
//!   items of `data`), then `tail`; rows and tail are empty or lines each after a "\n". The
//!   lines of head and tail are the `notes` of the data too: a client may give the model the
//!   data alone (Claude Code does), and they say what its fields don't say in words: what was
//!   looked at, how the question was understood, the call that goes on
ToolResult notedResult(string head, string rows, string tail, JSONValue data)
{
    import std.algorithm.iteration : filter, map, splitter;
    import std.array : array;

    auto result = ToolResult(head ~ rows ~ tail, data);
    result.structured["notes"] = (head ~ tail).splitter('\n').filter!(line => line.length).map!(line => JSONValue(line)).array;
    return result;
}

//! @brief Adds a line to the text of `result` and, if it has data, to the notes of its data
//! (notedResult)
void addNote(ref ToolResult result, string line)
{
    import std.json : JSONType;

    result.text ~= "\n" ~ line;
    if (result.structured.type != JSONType.object)
        return;
    if ("notes" in result.structured.object)
        result.structured["notes"].array ~= JSONValue(line);
    else
        result.structured["notes"] = [JSONValue(line)];
}

//! What a tool may do while it runs, besides answering
struct CallContext
{
    //! Tells the client how far a call has got: `total` 0 if unknown, `message` empty for none. Any thread
    alias TellProgress = void delegate(double done, double total, string message);

    private Caller _caller;
    private bool delegate() nothrow @nogc _cancelled; // null: a call nobody cancels
    private TellProgress _tellProgress; // null: the client asked for no progress

    //! @param cancelled - whether nobody wants the answer any more, asked from any thread
    //! @param tellProgress - null if the client asked for no progress
    this(Caller caller, bool delegate() nothrow @nogc cancelled, TellProgress tellProgress) pure nothrow @nogc
    {
        _caller = caller;
        _cancelled = cancelled;
        _tellProgress = tellProgress;
    }

    //! @returns who the call comes from
    Caller caller() const pure nothrow @nogc
    {
        return _caller;
    }

    //! @returns the context of a call from `caller` that nobody is told of or cancels: a tool called by a test
    static CallContext from(Caller caller) pure nothrow @nogc
    {
        return CallContext(caller, null, null);
    }

    //! @returns true once the call was cancelled (`notifications/cancelled`, tasks/cancel of the task it became, the
    //!   session ended): nobody wants its answer any more. Any thread
    bool cancelled() const nothrow @nogc
    {
        return _cancelled !is null && _cancelled();
    }

    //! @brief Tells the client how far the call has got, if it asked to be told
    //! (`_meta.progressToken` of the call) and the call still answers its request; nothing otherwise: a task of MCP
    //! has no progress (its statusMessage tells how long it runs)
    //! @param total - 0 if unknown
    void progress(double done, double total = 0, string message = null)
    {
        if (_tellProgress !is null)
            _tellProgress(done, total, message);
    }
}

//! A tool of the server
struct Tool
{
    string name; // what the model calls it by: stable
    string title; // for people; empty for none
    string description; // for the model: what it does and when to use it
    JSONValue inputSchema; // JSON Schema of its arguments: an object
    JSONValue outputSchema; // JSON Schema of `ToolResult.structured`; null if none
    ToolAnnotations annotations;
    //! The argument that names the investigation of run_script a call is of (`investigation`, `name`), and what a call
    //! answered without an error does to it: for the journal of the window (mcp/log_session reads them, call_journal);
    //! the session only keeps them. Empty: a call of no investigation
    string investigationArgument;
    InvestigationStep investigationStep;
    //! The argument that is the code a call runs (`script`): the journal of the window shows it, its lines kept,
    //! apart from the short text of the other arguments, up to maxCode of mcp.call_journal (16 KB, cut past it with
    //! "…"). Empty: none
    string codeArgument;
    //! The longest a call runs, if it may become a task of MCP (mcp/running_calls): a call of a client that takes
    //! tasks that runs longer than TaskSettings.answerWithin answers by a task. Zero: it never becomes one
    Duration taskLimit;
    //! Runs a call: `arguments` is an object (empty if none were given). Throws ToolError
    //! for a call it can't do; any other exception is an internal error of the server
    ToolResult delegate(const JSONValue arguments, CallContext context) run;
}

@("notedResult: the lines of the text besides its rows are the notes of the data; addNote adds one")
unittest
{
    import std.algorithm.iteration : map;
    import std.array : array;

    auto result = notedResult("3 matches (the limit)", "\n#1 | a\n#2 | b", "\nOnly 5 records loaded\nMore: from=3",
        JSONValue(["matches": 3]));
    assert(result.text == "3 matches (the limit)\n#1 | a\n#2 | b\nOnly 5 records loaded\nMore: from=3");
    assert(result.structured["notes"].array.map!(n => n.str).array == ["3 matches (the limit)", "Only 5 records loaded",
        "More: from=3"]);
    addNote(result, "Note: read anew");
    assert(result.text[$ - 22 .. $] == "from=3\nNote: read anew" && result.structured["notes"].array.length == 4);
    assert(result.structured["notes"][3].str == "Note: read anew" && result.structured["matches"].integer == 3);

    auto plain = ToolResult("Log 1 closed"); // no data: nothing to note in
    addNote(plain, "Note");
    assert(plain.text == "Log 1 closed\nNote" && plain.structured.isNull);
    auto bare = ToolResult("Summary", JSONValue(["log": 1]));
    addNote(bare, "Note");
    assert(bare.structured["notes"].array.map!(n => n.str).array == ["Note"]);
}
