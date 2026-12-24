//! The answer of a run of a program for the model (mcp/tools/run_script), as text and as data: its
//! value of the record sets (a time in UTC; a number; null; a record set, a record, a table, windows and spans by
//! mcp/tools/script_answer_kinds; an array or an object by mcp/tools/script_answer_structure), its caveats as notes, within one budget of
//! characters; or its error (the kind, the operation, the line of the program marked under the
//! column, the hint); what came of the fields it wrote (noteSaving); a log returned: its summary (logAnswer), or one line
//! of it inside a structure (logItem; mcp/log_texts). A set is read from the leases of
//! the run (mcp/tools/script_logs): before its evaluation is closed (docs/stories/scripts.md, the plan of scripts, stage 2).
module mcp.tools.script_answer;

import domain.document_id : DocumentId;
import log_algebra.value : EngineValue = Value;
import std.json : JSONValue;
import log_script.script_error : ScriptError;
import log_script.script_result : ScriptResult;
import log_script.script_stop : ScriptStop;
import mcp.call_journal : ErrorPlace;
import mcp.logs : LogInfo;
import mcp.tools.script_logs : LoadingRead, ScriptLogs;
import mcp.tools.script_answer_kinds : leafAnswer;
import mcp.tools.script_answer_structure : structureAnswer;
import mcp.tool : answerBudget, ToolResult;
import std.datetime.timezone : TimeZone;

//! The clock a run read the log `log` by (LogClock), read as its time column
alias ClockOf = imported!"log_algebra.clock".LogClock delegate(imported!"domain.document_id".DocumentId log);

//! How a value is shown
struct AnswerShape
{
    size_t rows = 20; //!< of a record set, at most
    size_t maxChars = 300; //!< of a text value of a row
    size_t budget = answerBudget; //!< characters of an answer, of its text or its data as JSON, the longer
    immutable(TimeZone) zone; //!< of its times
}

//! @returns the answer of what a program returned, read from `logs`, its times of spans by `clockOf`,
//!   the clock the run read a log by (that of its evaluation: the answer is written before it is
//!   closed); a set's rows stop once the run's `stop` is requested, its log closed or the ring of a
//!   stream needs their room: then the answer is that error. A structure is written to any depth within
//!   one budget of characters: past rowsBudget of it a set shows no rows, past all of it no more items are listed
ToolResult valueAnswer(const ScriptResult result, const ScriptLogs logs, scope ClockOf clockOf, in AnswerShape shape,
    ScriptStop stop)
{
    import std.json : JSONValue;

    ToolResult answer;
    final switch (result.kind)
    {
    case ScriptResult.Kind.value:
        answer = leafAnswer(result.value, logs, clockOf, shape, stop);
        break;
    case ScriptResult.Kind.text:
        size_t shown;
        const text = cutToJson(result.text, shape.budget, shown);
        answer = ToolResult(text, JSONValue(["kind": "text", "text": text]));
        if (text != result.text)
        {
            import mcp.tool : addNote;
            import std.format : format;
            import std.utf : codeLength, toUTFindex;

            answer.structured["truncated"] = true;
            // slice of JS counts UTF-16 units
            addNote(answer, format!"Not all of the string is shown: return a later part of it, as s.slice(%s)"(
                result.text[0 .. result.text.toUTFindex(shown)].codeLength!wchar));
        }
        break;
    case ScriptResult.Kind.flag:
        answer = ToolResult(result.flag.to!string, JSONValue(["kind": JSONValue("boolean"),
            "flag": JSONValue(result.flag)]));
        break;
    case ScriptResult.Kind.log:
        answer = logAnswer(result.log, logs);
        break;
    case ScriptResult.Kind.array:
    case ScriptResult.Kind.object:
        answer = structureAnswer(result, logs, clockOf, shape, stop);
        break;
    case ScriptResult.Kind.packedArray:
    case ScriptResult.Kind.packedObject:
        assert(false, "only a field kept is packed, never what a program returns");
    }
    if (!answer.isError)
        noteCaveats(answer, result.caveats.join(goneSince(result, logs)), logs);
    return answer;
}

//! @returns the answer of a log a program returned: its summary (mcp/log_texts), as it is now
ToolResult logAnswer(DocumentId log, const ScriptLogs logs)
{
    import mcp.log_texts : logData, summaryText;

    const info = logs.infoNow(log);
    return ToolResult(summaryText(info), logData(info));
}

//! @returns a log inside a structure a program returned: one line of it and its data, short
void logItem(DocumentId log, const ScriptLogs logs, out string text, out JSONValue data)
{
    import mcp.log_texts : logLine, logLineData;

    const info = logs.infoNow(log);
    text = logLine(info);
    data = logLineData(info);
    data["kind"] = "log";
}

// The caveat of the records returned that are gone since the program took them: a stream whose ring took their
// room while it waited. A set needs none: it is computed as it is returned, and marked by the engine
private imported!"log_algebra.caveats".Caveats goneSince(const ScriptResult result, const ScriptLogs logs)
{
    import log_algebra.caveats : Caveats;
    import log_algebra.value : RecordRef, Scalar;
    import std.sumtype : match;

    Caveats gone;
    result.eachValue((ref const EngineValue one) {
        one.value.match!((const Scalar s) {
            s.match!((const RecordRef r) {
                const log = logs.find(r.log.log);
                if (log !is null && log.held && r.record < log.lease.records.first)
                    gone = gone.join(Caveats(trimmed: [r.log.log]));
            }, (_) {});
        }, (_) {});
    });
    return gone;
}

//! ditto, of one value
ToolResult valueAnswer(const EngineValue value, const ScriptLogs logs, scope ClockOf clockOf, in AnswerShape shape,
    ScriptStop stop)
{
    return valueAnswer(ScriptResult.of(cast() value), logs, clockOf, shape, stop);
}

//! What came of what a run wrote to the fields of its investigation and of the zones it gave the logs
struct Saving
{
    string investigation;
    string[] written; //!< the fields saved
    string[] deleted; //!< the fields deleted
    string[] zoned; //!< the files of logs whose zone the investigation keeps as the program gave it
    string why; //!< why none of them was saved, in the words for the model; empty: they were
}

//! @brief Says in `result`, the answer of a program that wrote to the fields of its investigation or gave a log a zone,
//!   what
//! came of it: the fields saved and deleted and the zones kept, or why none was; with fields saved, each log the run read
//! not loaded to its end (`whileLoading`, ScriptLogs.whileLoading), and why if no more of it will load: what it saved may be of what the log had then. The answer is not changed
//! otherwise
void noteSaving(ref ToolResult result, in Saving saving, const(LoadingRead)[] whileLoading = null)
{
    import mcp.log_texts : whyEnded;
    import mcp.tool : addNote;
    import std.format : format;
    import std.json : JSONType, JSONValue;

    const isObject = result.structured.type == JSONType.object;
    if (saving.why.length)
    {
        addNote(result, "Fields not saved: " ~ saving.why);
        if (isObject)
            result.structured["notSaved"] = saving.why;
        return;
    }
    string[] parts;
    if (saving.written.length)
        parts ~= format!"%-(%s, %)"(saving.written);
    if (saving.deleted.length)
        parts ~= format!"deleted %-(%s, %)"(saving.deleted);
    if (saving.zoned.length)
        parts ~= format!"the zone of %-(%s, %)"(saving.zoned);
    addNote(result, format!"Saved in investigation %s: %-(%s; %)"(JSONValue(saving.investigation).toString, parts));
    // What the run read of logs not loaded to their end (ScriptLogs.whileLoading): the fields it saved may be of it
    if (saving.written.length)
        foreach (ref read; whileLoading)
        {
            const ended = whyEnded(read.info);
            const how = ended is null ? "while it was loading" : "as far as it was loaded, no more of it will be: " ~ ended;
            addNote(result, read.filesOnly ? format!("This run listed the files sent in log %s %s "
                ~ "(it had records [#%s, #%s) then): the fields it saved may be of the files it had then")(
                read.info.id.toInt, how, read.from, read.to) : format!("This run read log %s %s (records "
                ~ "[#%s, #%s)): the fields it saved may be of what it had then")(read.info.id.toInt, how, read.from,
                read.to));
        }
    if (isObject)
        result.structured["saved"] = JSONValue(["investigation": JSONValue(saving.investigation), "fields": JSONValue(saving.written),
            "deleted": JSONValue(saving.deleted), "zones": JSONValue(saving.zoned)]);
}

//! @brief Says in `result`, the answer of a program that returned the field `field` of its investigation as it is kept,
//!   how
//! to read the rest of it if the answer shows a part of it (a set, a table, spans). The answer is not changed
//! otherwise
void noteRest(ref ToolResult result, string field)
{
    import mcp.tool : addNote;
    import std.format : format;
    import std.json : JSONType;

    if (result.structured.type == JSONType.object && "more" in result.structured.object
        && result.structured["more"].integer > 0 && "shown" in result.structured.object)
    {
        const shown = result.structured["shown"].integer;
        const kind = result.structured["kind"].str;
        const what = kind == "table" ? "table" : kind == "spans" ? "spans" : "set";
        addNote(result, format!"The rest of the %s: investigation.%s.slice(%s, %s)"(what, field, shown, 2 * shown));
    }
}

//! @returns the place of the error `result` (of tools/call) tells: the line and column that errorAnswer wrote into its
//!   structuredContent.error, the column in characters; none for a result without one (a timeout, an error of the
//!   call, an answer of a value) and for a null one. The reader of what errorAnswer writes: the journal keeps it
//!   (CallEntry.errorPlace) for the page to mark the code
ErrorPlace errorPlaceOf(const JSONValue result)
{
    import std.json : JSONType;

    ErrorPlace place;
    if (result.type != JSONType.object)
        return place;
    const structured = "structuredContent" in result.object;
    if (structured is null || structured.type != JSONType.object)
        return place;
    const error = "error" in structured.object;
    if (error is null || error.type != JSONType.object)
        return place;
    int number(string name)
    {
        const found = name in error.object;
        return found !is null && found.type == JSONType.integer && found.integer > 0 && found.integer <= int.max
            ? cast(int) found.integer : 0;
    }
    place.line = number("line");
    if (place.line > 0)
        place.column = number("column");
    return place;
}

//! @returns the answer of `error` of the program `script`: an error of the call. Its column, of QuickJS in bytes, is
//!   told and marked in characters of its line. Its texts are cut (maxErrorChars): a program throws a text of any
//!   length
ToolResult errorAnswer(in ScriptError error, string script)
{
    import mcp.tool : addNote;
    import std.array : join;
    import std.format : format;
    import std.json : JSONValue;
    import std.utf : count;

    ScriptError shown = error;
    string[] cut;
    static foreach (field; ["message", "where", "hint"])
    {
        __traits(getMember, shown, field) = cutText(__traits(getMember, error, field), maxErrorChars);
        if (__traits(getMember, shown, field).length != __traits(getMember, error, field).length)
            cut ~= format!"The %s of the error is cut: it has %,d characters"(field,
                __traits(getMember, error, field).count);
    }
    const line = lineOf(script, shown.line);
    const charColumn = line.isNull || shown.column <= 0 ? 0 : characterColumn(line.get, shown.column);
    string[] at;
    if (shown.where.length)
        at ~= format!"in `%s`"(shown.where);
    if (shown.line > 0)
        at ~= (at.length ? "" : "at ") ~ format!"line %s"(shown.line)
            ~ (charColumn > 0 ? format!", column %s"(charColumn) : "");
    auto text = "Error " ~ (at.length ? at.join(", ") : format!"(%s)"(shown.kind)) ~ ": " ~ shown.message;
    JSONValue data = ["kind": shown.kind.to!string, "message": shown.message];
    if (shown.where.length)
        data["where"] = shown.where;
    if (shown.hint.length)
        data["hint"] = shown.hint;
    if (shown.line > 0)
        data["line"] = shown.line;
    if (charColumn > 0)
        data["column"] = charColumn;
    if (!line.isNull && line.get.length)
    {
        size_t caret;
        const code = codeAt(line.get, charColumn, caret);
        data["code"] = code;
        text ~= "\n  " ~ code;
        if (charColumn > 0)
        {
            import std.array : replicate;

            text ~= "\n  " ~ " ".replicate(caret) ~ "^";
        }
    }
    if (shown.hint.length)
        text ~= "\nHint: " ~ shown.hint;
    JSONValue answer = ["kind": JSONValue("error"), "error": data];
    auto result = ToolResult(text, answer, true);
    foreach (note; cut)
        addNote(result, note);
    return result;
}

private:

import std.conv : to;
import std.typecons : Nullable;

// The characters of a text of an error shown at most
enum size_t maxErrorChars = 4000;

// The characters of a line of the program shown around its column at most
enum size_t codeChars = 120;

// The line `line` (from 1) of `script`, without its end; null if it has no such line. Lines end as QuickJS and
// log_script/script_run count them: at "\n" ("\r\n" too), not at "\v", "\f" or a lone "\r"
Nullable!string lineOf(string script, int line)
{
    import std.algorithm.iteration : splitter;
    import std.string : chomp;

    if (line <= 0)
        return Nullable!string.init;
    int at = 1;
    foreach (text; script.splitter('\n'))
        if (at++ == line)
            return Nullable!string(text.chomp("\r"));
    return Nullable!string.init;
}

// The column `byteColumn` of QuickJS (in bytes of UTF-8, from 1) of `line`, in characters (code points): the column
// the model sees in its program. A byte inside a character is of that character; past the end of the line, the
// characters of the line plus the bytes past it
int characterColumn(string line, int byteColumn)
in (byteColumn > 0)
{
    import std.utf : count, stride;

    size_t end = 0;
    while (end < line.length && end + stride(line, end) < byteColumn)
        end += stride(line, end);
    const past = byteColumn - 1 > line.length ? byteColumn - 1 - line.length : 0;
    return cast(int)(line[0 .. end].count + past + 1);
}

// `line` of the program cut to codeChars around `column` (from 1, in characters; 0: none), and where the column is
// in what is returned
string codeAt(string line, int column, out size_t caret)
{
    import std.algorithm.comparison : min;

    const chars = line.to!dstring;
    const target = column > 0 ? min(cast(size_t)(column - 1), chars.length) : 0;
    if (chars.length <= codeChars)
    {
        caret = target;
        return line;
    }
    const start = min(target > codeChars / 2 ? target - codeChars / 2 : 0, chars.length - codeChars);
    const end = start + codeChars;
    caret = target - start + (start > 0 ? 1 : 0);
    return (start > 0 ? "…" : "") ~ chars[start .. end].to!string ~ (end < chars.length ? "…" : "");
}

// The answer of a value the output can't show yet: no operation gives one now
ToolResult cannotShow()
{
    import log_script.script_error : ScriptErrorKind;

    return errorAnswer(ScriptError(ScriptErrorKind.internal, "the program returned a value that can't be shown yet"),
        null);
}

// `text` cut to `chars` characters at most, an ellipsis at the cut
package string cutText(string text, size_t chars)
{
    import std.utf : count, toUTFindex;

    return text.count <= chars ? text : text[0 .. text.toUTFindex(chars)] ~ "…";
}

// `text` cut to `budget` characters at most as it is written in JSON, its escapes counted; `shown` are its own
// characters left
private string cutToJson(string text, size_t budget, out size_t shown)
{
    import mcp.call_size : jsonCharacters;
    import std.algorithm.comparison : min;
    import std.utf : count;

    shown = min(budget, text.count); // from its own length: a step from past it would cut nothing
    auto cut = cutText(text, shown);
    for (size_t size = jsonCharacters(JSONValue(cut)); size > budget && shown > 0; size = jsonCharacters(JSONValue(cut)))
    {
        shown = shown * budget / size; // fewer each time: size is more than budget
        cut = cutText(text, shown);
    }
    return cut;
}

// Says each caveat of a value in the notes of `result` and in its data
void noteCaveats(ref ToolResult result, const imported!"log_algebra.caveats".Caveats caveats, const ScriptLogs logs)
{
    import mcp.log_texts : goneText, markGone;
    import mcp.tool : addNote;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.format : format;
    import std.json : JSONValue;

    // The first record left of a log trimmed: as the run's lease of it holds
    static size_t firstOf(const ScriptLogs logs, imported!"domain.document_id".DocumentId log)
    {
        const read = logs.find(log);
        return read is null ? 0 : read.held ? read.lease.records.first : read.from;
    }

    if (caveats.trimmed.length == 1)
        markGone(result, firstOf(logs, caveats.trimmed[0]));
    else if (caveats.trimmed.length > 1)
    {
        foreach (log; caveats.trimmed)
            addNote(result, format!"Log %s: "(log.toInt) ~ goneText(firstOf(logs, log)));
        result.structured["trimmed"] = caveats.trimmed.map!(log => JSONValue(cast(long) log.toInt)).array;
    }
    if (caveats.unaligned.length)
    {
        addNote(result, format!"Logs %-(%s, %) were related by time while their clocks are not aligned"(
            caveats.unaligned.map!(log => log.toInt)));
        result.structured["unaligned"] = caveats.unaligned.map!(log => JSONValue(cast(long) log.toInt)).array;
    }
    if (caveats.givenSinceBoot.length)
    {
        const one = caveats.givenSinceBoot.length == 1;
        addNote(result, format!("Log%s %-(%s, %) %s a time since boot alone: the window given was taken as milliseconds since "
            ~ "boot, a date finds nothing there")(one ? "" : "s", caveats.givenSinceBoot.map!(log => log.toInt),
            one ? "has" : "have"));
        result.structured["givenSinceBoot"] = caveats.givenSinceBoot.map!(log => JSONValue(cast(long) log.toInt)).array;
    }
    if (caveats.datesCounted)
    {
        addNote(result, "Logs were related by time while the times of one have no date or no year: it is counted from the first "
            ~ "record of each log, so times written alike in two logs may be a day or a year apart, and records near in time not "
            ~ "found: compare the times as written");
        result.structured["datesCounted"] = true;
    }
    if (caveats.undecided)
    {
        addNote(result, "Records of a growing log were left undecided: ask for them again once it has more records (a field "
            ~ "of an investigation stays as it was: find its records anew)");
        result.structured["undecided"] = true;
    }
}

public:

version (unittest)
{
    import domain.document_id : DocumentId;
    import mcp.investigation_id : InvestigationId;
    import log_algebra.caveats : Caveats;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.table : NoValue;
    import log_algebra.value : Datum, Number, Scalar;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_stop : ScriptStop, StopReason;
    import mcp.tool_testing : notesOf, ToolFixture;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.datetime.timezone : UTC;

    // Records of logcat, each with its time: 0 and 1 of Net, 2 and 3 of Disk
    private immutable string logcat = "11-03 14:22:01.120  1234  1250 I Net: connected id=42\n"
        ~ "11-03 14:22:01.121  1234  1250 W Net: retry 3 of 5\n"
        ~ "11-03 14:22:01.122  1234  1251 E Disk: failed id=7\n"
        ~ "11-03 14:22:01.123  1234  1251 D Disk: flushed\n";

    // A run of a fixture's log `id`, opened
    private ScriptLogs runOf(ref ToolFixture f, uint id)
    {
        auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
        logs.open(DocumentId(id));
        return logs;
    }

    // The records `numbers` of the log `id` read by `logs`
    private EngineValue setOf(ScriptLogs logs, uint id, immutable(uint)[] numbers, Caveats caveats = Caveats.init)
    {
        const log = logs.find(DocumentId(id));
        const reading = LogReading(LogRef(DocumentId(id), log.info.generation), log.lease.records.length);
        return EngineValue(Datum(ComputedRecords(reading, RecordNumbers.of(numbers))), caveats);
    }

    // The clocks of the logs `logs` read, as an evaluation of no zones reads them
    private ClockOf clocksOf(const ScriptLogs logs)
    {
        import log_algebra.clock : axisClock, LogClock;

        return (DocumentId id) {
            const log = logs.find(id);
            return log is null ? LogClock.init : axisClock(LogClock.init, log.lease.records.columns);
        };
    }

    private AnswerShape shape(size_t rows = 20, size_t budget = answerBudget)
    {
        return AnswerShape(rows, 300, budget, UTC());
    }

    // A stop of a run that never comes
    private ScriptStop stopNever()
    {
        import core.time : hours;

        return new ScriptStop(1.hours);
    }

    // A stop of a run come for `reason`
    private ScriptStop stopNow(StopReason reason)
    {
        import core.time : Duration, hours;

        auto stop = reason == StopReason.timeout ? new ScriptStop(Duration.zero) : new ScriptStop(1.hours, () => true);
        assert(stop.requested && stop.reason == reason);
        return stop;
    }
}

@("valueAnswer: a set read of fewer records than its log has now says so: a value kept from before it grew")
unittest
{
    auto f = ToolFixture.make("script_answer_shorter");
    scope (exit)
        f.close();
    const id = f.open("a.log", cast(const(ubyte)[]) "one\ntwo\nthree\n").to!uint;
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const reading = LogReading(LogRef(DocumentId(id), logs.find(DocumentId(id)).info.generation), 2);
    const set = EngineValue(Datum(ComputedRecords(reading, RecordNumbers.of([0, 1]))));
    const answer = valueAnswer(set, logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.canFind("of the records before #2"), answer.text);
    assert(answer.structured["computedTo"].integer == 2);
}

@("valueAnswer: a record set: how many, the first and last records and their times, its rows")
unittest
{
    auto f = ToolFixture.make("script_answer_set");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const answer = valueAnswer(setOf(logs, id, [1, 2, 3]), logs, clocksOf(logs), shape(2), stopNever);
    assert(!answer.isError);
    assert(answer.text.startsWith("3 records of log " ~ id.to!string ~ ": #1 … #3, "), answer.text);
    assert(answer.text.canFind("14:22:01.121") && answer.text.canFind("14:22:01.123"), "their times: " ~ answer.text);
    assert(answer.text.canFind("\n#1 | ") && answer.text.canFind("\n#2 | ") && !answer.text.canFind("\n#3 | "),
        "the first rows: " ~ answer.text);
    assert(answer.text.canFind("1 more"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "records" && data["logId"].integer == id && data["count"].integer == 3
        && data["first"].integer == 1 && data["last"].integer == 3 && data["shown"].integer == 2
        && data["more"].integer == 1 && data["records"].array.length == 2);
    assert(data["records"][0]["number"].integer == 1 && data["records"][0]["values"]["tag"].str == "Net");
    assert(data["firstTime"].str.canFind("14:22:01.121"));
}

@("valueAnswer: a record set gives its records as intervals, as add_finding takes them")
unittest
{
    auto f = ToolFixture.make("script_answer_ranges");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const apart = valueAnswer(setOf(logs, id, [0, 1, 3]), logs, clocksOf(logs), shape(1), stopNever);
    assert(apart.text.canFind("\nRecords: [0, 2), 3"), apart.text);
    assert(apart.structured["intervals"].toString == "[[0,2],[3,4]]" && "intervalsMore" !in apart.structured);
    const whole = valueAnswer(setOf(logs, id, [1, 2, 3]), logs, clocksOf(logs), shape(1), stopNever);
    assert(!whole.text.canFind("Records:"), "one interval: #1 … #3 says it");
    assert(whole.structured["intervals"].toString == "[[1,4]]");
}

@("valueAnswer: an empty set; rows past the budget go to more")
unittest
{
    import mcp.call_size : characters, jsonCharacters;
    import std.algorithm.comparison : max;
    import std.string : splitLines;

    auto f = ToolFixture.make("script_answer_empty");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const none = valueAnswer(setOf(logs, id, []), logs, clocksOf(logs), shape, stopNever);
    assert(none.text == "No records of log " ~ id.to!string, none.text);
    assert(none.structured["count"].integer == 0 && "records" !in none.structured.object);
    // The budget counts each row by its line or its JSON, the longer, and its end: exactly two fit, one character less
    // holds one
    const whole = valueAnswer(setOf(logs, id, [0, 1, 2, 3]), logs, clocksOf(logs), shape, stopNever);
    const rows = whole.text.splitLines[1 .. $];
    assert(whole.structured["shown"].integer == 4 && rows.length == 4, whole.text);
    size_t sizeOf(size_t i) => max(characters(rows[i]), jsonCharacters(whole.structured["records"][i])) + 1;
    const two = sizeOf(0) + sizeOf(1);
    foreach (budget, shown; [two: 2, two - 1: 1])
    {
        const cut = valueAnswer(setOf(logs, id, [0, 1, 2, 3]), logs, clocksOf(logs), shape(20, budget), stopNever);
        assert(cut.structured["shown"].integer == shown && cut.structured["more"].integer == 4 - shown, cut.text);
    }
}

@("valueAnswer: a whole number; null")
unittest
{
    auto f = ToolFixture.make("script_answer_scalar");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const number = valueAnswer(EngineValue(Datum(Scalar(Number(42)))), logs, clocksOf(logs), shape, stopNever);
    assert(number.text == "42" && number.structured["kind"].str == "number" && number.structured["value"].integer == 42);
    const none = valueAnswer(EngineValue(Datum(Scalar(NoValue()))), logs, clocksOf(logs), shape, stopNever);
    assert(none.text == "null (no value)" && none.structured["kind"].str == "null", none.text);
}

@("valueAnswer: each caveat a note, in the text and the data; a selection read in part too")
unittest
{
    import std.algorithm.searching : count;

    auto f = ToolFixture.make("script_answer_caveats");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    Caveats caveats;
    caveats.undecided = true;
    caveats.trimmed = [DocumentId(id)];
    caveats.unaligned = [DocumentId(1), DocumentId(2)];
    caveats.datesCounted = true;
    const answer = valueAnswer(EngineValue(Datum(Scalar(Number(3))), caveats), logs, clocksOf(logs), shape, stopNever);
    const notes = notesOf(answer);
    assert(notes.length == 4, answer.text);
    // A note each, of its own: what is undecided, gone before what, which logs are not aligned, whose dates lack a year
    foreach (part; ["undecided", "#0", "1, 2", "year"])
        assert(notes.count!(n => n.canFind(part)) == 1, part ~ ": " ~ answer.text);
    foreach (note; notes)
        assert(answer.text.canFind(note), note);
    assert(answer.structured["undecided"].boolean && answer.structured["goneBefore"].integer == 0
        && "trimmed" !in answer.structured.object && answer.structured["unaligned"].array.length == 2);
    assert(answer.structured["datesCounted"].boolean);

    caveats = Caveats.init;
    caveats.trimmed = [DocumentId(id), DocumentId(id + 1)];
    const two = valueAnswer(EngineValue(Datum(Scalar(Number(3))), caveats), logs, clocksOf(logs), shape, stopNever);
    assert(notesOf(two).length == 2 && two.text.canFind("Log " ~ id.to!string ~ ": Records before #0"), two.text);
    assert(two.structured["trimmed"].array.length == 2 && "goneBefore" !in two.structured.object);

    caveats = Caveats.init;
    caveats.givenSinceBoot = [DocumentId(1), DocumentId(2)];
    const given = valueAnswer(EngineValue(Datum(Scalar(Number(0))), caveats), logs, clocksOf(logs), shape, stopNever);
    assert(notesOf(given).length == 1 && given.text.canFind("Logs 1, 2 have a time since boot alone")
        && !given.text.canFind("related"), given.text);
    assert(given.structured["givenSinceBoot"].array.length == 2 && "unaligned" !in given.structured.object);
    caveats.givenSinceBoot = [DocumentId(1)];
    caveats.unaligned = [DocumentId(2), DocumentId(3)];
    const both = valueAnswer(EngineValue(Datum(Scalar(Number(0))), caveats), logs, clocksOf(logs), shape, stopNever);
    assert(notesOf(both).length == 2 && both.text.canFind("Log 1 has a time since boot alone")
        && both.text.canFind("Logs 2, 3 were related"), both.text);
}

@("valueAnswer: rows stopped (the ring of a stream, a cancel) are the error, not a cut answer")
unittest
{
    auto f = ToolFixture.make("script_answer_stop");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const answer = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNow(StopReason.cancelled));
    assert(answer.isError && answer.structured["error"]["kind"].str == "cancelled", answer.text);
    const late = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNow(StopReason.timeout));
    assert(late.isError && late.structured["error"]["kind"].str == "timeout", late.text);
}

@("valueAnswer: rows of a stream whose ring needs their room are roomNeeded; of a log closed, logClosed")
unittest
{
    auto f = ToolFixture.make("script_answer_stopped");
    scope (exit)
        f.close();
    const stream = f.openStream(10);
    auto read = runOf(f, stream.to!uint);
    scope (exit)
        read.close();
    f.askStreamRoom(stream, 5);
    const room = valueAnswer(setOf(read, stream.to!uint, [0, 1]), read, clocksOf(read), shape, stopNever);
    assert(room.isError && room.structured["error"]["kind"].str == "roomNeeded", room.text);

    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    f.logs.letGoForTest(id);
    const closed = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNever);
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed", closed.text);
}

@("errorAnswer: the operation, the line of the program marked under its column, the hint")
unittest
{
    const script = "const all = openLogById(1).records();\nreturn all.where(col(\"nope\").eq(\"x\"));";
    const answer = errorAnswer(ScriptError(ScriptErrorKind.badArgument, `no column "nope" in log 1`, "where",
        "its columns: tag, payload", 2, 18), script);
    assert(answer.isError);
    assert(answer.text == "Error in `where`, line 2, column 18: no column \"nope\" in log 1\n"
        ~ "  return all.where(col(\"nope\").eq(\"x\"));\n"
        ~ "                   ^\n"
        ~ "Hint: its columns: tag, payload", answer.text);
    const error = answer.structured["error"];
    assert(answer.structured["kind"].str == "error" && error["kind"].str == "badArgument"
        && error["where"].str == "where" && error["line"].integer == 2 && error["column"].integer == 18
        && error["code"].str == `return all.where(col("nope").eq("x"));`);
}

@("errorAnswer: without a line, its kind; a long line cut around the column")
unittest
{
    const timeout = errorAnswer(ScriptError(ScriptErrorKind.timeout, "the program ran out of its time", null,
        "ask less"), "for (;;);");
    assert(timeout.text == "Error (timeout): the program ran out of its time\nHint: ask less", timeout.text);
    assert("code" !in timeout.structured["error"].object);

    import std.array : replicate;

    const script = "x".replicate(500) ~ "BAD" ~ "y".replicate(500);
    const long_ = errorAnswer(ScriptError(ScriptErrorKind.script, "SyntaxError: unexpected", null, null, 1, 501),
        script);
    const code = long_.structured["error"]["code"].str;
    import std.range : walkLength;

    assert(code.walkLength <= codeChars + 2 && code.canFind("BAD"), code); // and an ellipsis at each end
    import std.string : lineSplitter;
    import std.array : array;

    // The caret under the column, past the "…" the line is cut with
    const lines = long_.text.lineSplitter.array;
    assert(lines.length == 3, long_.text);
    const shown = lines[1].to!dstring, caret = lines[2].to!dstring;
    assert(shown[0 .. 3] == "  …", long_.text);
    assert(shown[caret.length - 1 .. caret.length + 2] == "BAD" && caret[$ - 1] == '^', long_.text);
}

@("errorAnswer: the column of QuickJS, in bytes, told and marked in characters on a line not in ASCII")
unittest
{
    // `where` is the 34th character of the line and starts at its 40th byte: "ошибка" is 6 characters, 12 bytes
    const script = "const msg = \"ошибка\"; return msg.where(1);";
    const answer = errorAnswer(ScriptError(ScriptErrorKind.script, "TypeError: not a function", null, null, 1, 40),
        script);
    assert(answer.text == "Error at line 1, column 34: TypeError: not a function\n"
        ~ "  const msg = \"ошибка\"; return msg.where(1);\n"
        ~ "                                   ^", answer.text);
    assert(answer.structured["error"]["column"].integer == 34, answer.text);

    // A byte inside a character is of that character: the 15th byte is the second of "о", the 14th character
    const inside = errorAnswer(ScriptError(ScriptErrorKind.script, "SyntaxError", null, null, 1, 15), script);
    assert(inside.structured["error"]["column"].integer == 14, inside.text);
    // Past the line (48 bytes, 42 characters) the bytes past it are characters past it
    const past = errorAnswer(ScriptError(ScriptErrorKind.script, "SyntaxError", null, null, 1, 50), script);
    assert(past.structured["error"]["column"].integer == 44, past.text);
}

@("errorAnswer: the lines of a program are those of QuickJS: \\n and \\r\\n end one, \\v and \\f don't")
unittest
{
    const script = "const a = '\v\f';\r\nreturn a.where(1);";
    const answer = errorAnswer(ScriptError(ScriptErrorKind.script, "TypeError: not a function", null, null, 2, 10),
        script);
    assert(answer.structured["error"]["code"].str == "return a.where(1);", answer.text);
    assert(answer.structured["error"]["column"].integer == 10, answer.text);
}

@("noteSaving: the fields saved and deleted, in a note and the data; why none were, and nothing claimed")
unittest
{
    import std.json : JSONValue;

    auto answer = ToolResult("42", JSONValue(["kind": JSONValue("number"), "value": JSONValue(42L)]));
    noteSaving(answer, Saving("boot", ["errors", "ecu"], ["old"]));
    assert(answer.text.startsWith("42") && notesOf(answer).length == 1 && answer.text.canFind(`"boot"`)
        && answer.text.canFind("errors") && answer.text.canFind("ecu") && answer.text.canFind("deleted old"), answer.text);
    const saved = answer.structured["saved"];
    assert(saved["investigation"].str == "boot" && saved["fields"].array.length == 2 && saved["fields"][0].str == "errors"
        && saved["fields"][1].str == "ecu" && saved["deleted"].array.length == 1 && saved["deleted"][0].str == "old");

    auto deleted = ToolResult("1", JSONValue(["kind": JSONValue("number")]));
    noteSaving(deleted, Saving("boot", null, ["old"], ["/a.log"]));
    assert(deleted.text.canFind(`"boot"`) && deleted.text.canFind("deleted old") && deleted.text.canFind("zone")
        && deleted.text.canFind("/a.log"), deleted.text);

    auto refused = ToolResult("1", JSONValue(["kind": JSONValue("number")]));
    noteSaving(refused, Saving("boot", ["x"], null, null, "investigation.helper is a function"));
    assert(refused.text.canFind("Fields not saved: investigation.helper is a function") && "saved" !in refused.structured.object
        && refused.structured["notSaved"].str == "investigation.helper is a function", refused.text);
}

@("noteSaving: a log read while loading is said so; one whose load had ended before its end, why it was read so far")
unittest
{
    import domain.document : DocumentState;
    import mcp.log_texts : whyEnded;
    import std.json : JSONValue;

    LogInfo info;
    info.id = DocumentId(3);
    string noted(bool filesOnly)
    {
        auto answer = ToolResult("1", JSONValue(["kind": JSONValue("number")]));
        noteSaving(answer, Saving("boot", ["errors"]), [LoadingRead(info, 0, 40, filesOnly)]);
        assert(answer.text.canFind("log 3") && answer.text.canFind("[#0, #40)"), answer.text);
        return answer.text;
    }

    foreach (filesOnly; [false, true])
    {
        info.state = DocumentState(records: 40);
        assert(noted(filesOnly).canFind("while it was loading"), noted(filesOnly));
        info.state.sourceLost = true;
        const lost = noted(filesOnly);
        assert(!lost.canFind("was loading") && lost.canFind(whyEnded(info)), lost);
    }
}

@("noteRest: the rest of a set cut read by its field and slice; a set shown whole tells nothing")
unittest
{
    auto f = ToolFixture.make("script_answer_rest");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    auto answer = valueAnswer(setOf(logs, id, [0, 1, 2, 3]), logs, clocksOf(logs), shape(2), stopNever);
    noteRest(answer, "errors");
    assert(answer.text.canFind(`investigation.errors.slice(2, 4)`), answer.text);
    auto whole = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNever);
    noteRest(whole, "pair");
    assert(!whole.text.canFind("slice("), whole.text);
}

@("valueAnswer: a structure keeps to its budget: its indentation counted, a long name cut, a cut string said")
unittest
{
    import log_script.script_result : ScriptResult;
    import std.algorithm.searching : any;
    import std.array : replicate;

    auto f = ToolFixture.make("script_answer_budget");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    auto answerOf(ScriptResult result, size_t budget = answerBudget) => valueAnswer(result, logs, clocksOf(logs),
        shape(20, budget), stopNever);
    ScriptResult numberAt(long n) => ScriptResult.of(EngineValue(Datum(Scalar(Number(n)))));

    ScriptResult[] numbers;
    foreach (i; 0 .. 5000)
        numbers ~= numberAt(i);
    auto deep = ScriptResult.arrayOf(numbers);
    foreach (level; 0 .. 97)
        deep = ScriptResult.arrayOf([deep]);
    const nested = answerOf(deep, 10_000);
    assert(nested.text.length < 11_000 && nested.structured["truncated"].boolean, nested.text.length.to!string);
    assert(nested.structured["notes"].array.any!(note => note.str.canFind("read it in parts")),
        "a client may give the model the data alone");

    const name = "k".replicate(100_000);
    const named = answerOf(ScriptResult.objectOf([name, name ~ "2"], [numberAt(1), numberAt(2)]));
    assert(named.text.length < 2000 && named.structured["truncated"].boolean, named.text.length.to!string);
    assert(named.structured["parts"].object.length == 2, "two names cut alike are two still");

    const inside = answerOf(ScriptResult.objectOf(["s"], [ScriptResult.of("x".replicate(1000))]));
    assert(inside.structured["truncated"].boolean, inside.text);
    const alone = answerOf(ScriptResult.of("x".replicate(100_000)));
    assert(alone.structured["truncated"].boolean && alone.text.canFind("slice("), "how to read the rest");
    assert("truncated" !in answerOf(ScriptResult.of("x")).structured.object);
}

@("valueAnswer: the budget is of the whole answer as JSON, the longer of its two forms")
unittest
{
    import log_script.script_result : ScriptResult;
    import std.array : replicate;

    auto f = ToolFixture.make("script_answer_json_budget");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    enum budget = 4000, around = 400; // the kind, the marks and the notes of an answer
    auto answerOf(ScriptResult result) => valueAnswer(result, logs, clocksOf(logs), shape(20, budget), stopNever);
    void fits(in ToolResult answer, string what)
    {
        const size = answer.structured.toString.length;
        assert(size < budget + around && size > budget / 2 && answer.structured["truncated"].boolean,
            what ~ ": " ~ size.to!string);
    }

    // Quotes: twice as long in JSON as in the string
    fits(answerOf(ScriptResult.of(`"`.replicate(budget))), "a string");
    ScriptResult[] strings, sets;
    foreach (i; 0 .. 200)
    {
        strings ~= ScriptResult.of(`"`.replicate(100));
        sets ~= ScriptResult.of(setOf(logs, id, [0, 1, 2, 3]));
    }
    fits(answerOf(ScriptResult.arrayOf(strings)), "strings");
    const ofSets = answerOf(ScriptResult.arrayOf(sets));
    fits(ofSets, "sets");
    const parts = ofSets.structured["parts"].array;
    assert(parts[0]["shown"].integer == 4 && parts[$ - 1]["shown"].integer == 0 && parts[$ - 1]["count"].integer == 4,
        "the rows leave room for sets told by their count: " ~ ofSets.text);

    ScriptResult[] empty;
    foreach (i; 0 .. 5000)
        empty ~= ScriptResult.arrayOf([]);
    fits(answerOf(ScriptResult.arrayOf(empty)), "empty lists");

    // A list none of whose items fits is left out: an empty one would say there are none
    const after = answerOf(ScriptResult.objectOf(["many", "late"], [ScriptResult.arrayOf(strings),
        ScriptResult.arrayOf(strings)]));
    assert("many" in after.structured["parts"].object && "late" !in after.structured["parts"].object, after.text);
}

@("valueAnswer: a long cell of a table is cut in the data as in the text; a row or a record too long for a structure is cut shorter, for what goes after it to be told")
unittest
{
    import log_algebra.log_ref : LogRef;
    import log_algebra.value : RecordRef;
    import log_script.script_result : ScriptResult;
    import std.array : replicate;

    auto f = ToolFixture.make("script_answer_long_cell");
    scope (exit)
        f.close();
    const id = f.open("quotes.logcat", cast(const(ubyte)[])("11-03 14:22:01.123  1234  1250 I Tag: "
        ~ `"`.replicate(20_000) ~ "\n"));
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    enum budget = 4000;
    auto builder = TableBuilder([Field("values.payload", CellType.text)]);
    builder.addRow([Cell("x".replicate(45_000))]);
    const table = EngineValue(Datum(builder.build(0)));
    ScriptResult text(string s) => ScriptResult.of(s);
    auto within(EngineValue value) => ScriptResult.objectOf(["errors", "long", "total"],
        [text("five"), ScriptResult.of(value), text("last")]);

    const alone = valueAnswer(table, logs, clocksOf(logs), shape(20, budget), stopNever);
    assert(alone.structured["rows"][0]["values"]["payload"].str == "x".replicate(300) ~ "…");
    const cut = valueAnswer(within(table), logs, clocksOf(logs), shape(20, budget), stopNever).structured["parts"];
    assert(cut["long"]["shown"].integer == 1 && cut["total"].str == "last");

    // Asked for by max_chars, the text is longer than the answer may be, or leaves no room for what goes after it
    const record = EngineValue(Datum(Scalar(RecordRef(LogRef(DocumentId(id), logs.find(DocumentId(id)).info.generation), 0))));
    foreach (maxChars; [3850, 20_000])
        foreach (of; [table, record])
        {
            const long_ = AnswerShape(20, maxChars, budget, UTC());
            const answer = valueAnswer(within(of), logs, clocksOf(logs), long_, stopNever);
            const parts = answer.structured["parts"];
            assert(parts["total"].str == "last", answer.text);
            const row = "row" in parts["long"].object ? parts["long"]["row"] : parts["long"]["rows"][0];
            const shown = row["values"]["payload"].str;
            assert(shown.length > 100 && shown.canFind("…"), answer.text);
            assert(answer.structured["truncated"].boolean && answer.structured.toString.length < budget + 400);
            // the one value of a structure too: no rows would leave nothing to read
            const only = valueAnswer(ScriptResult.arrayOf([ScriptResult.of(of)]), logs, clocksOf(logs), long_, stopNever);
            assert(only.structured["parts"][0].toString.length > 100 && only.structured.toString.length < budget + 400, only.text);
            assert("shown" !in only.structured["parts"][0].object || only.structured["parts"][0]["shown"].integer == 1);
        }
}

@("valueAnswer: a string a little over the budget as JSON loses its end alone, the note says from where to read on")
unittest
{
    import log_script.script_result : ScriptResult;
    import std.array : replicate;

    auto f = ToolFixture.make("script_answer_string_edge");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    // 2001 quotes are 4004 characters of JSON: 1998 and the mark of the cut are 3999
    const answer = valueAnswer(ScriptResult.of(`"`.replicate(2001)), logs, clocksOf(logs), shape(20, 4000), stopNever);
    assert(answer.structured["text"].str == `"`.replicate(1998) ~ "…" && answer.text.canFind("s.slice(1998)"), answer.text);
}

@("valueAnswer: a number with a fraction")
unittest
{
    import log_algebra.value : Real;

    auto f = ToolFixture.make("script_answer_real");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const answer = valueAnswer(EngineValue(Datum(Scalar(Real(750.25)))), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text == "750.25" && answer.structured["kind"].str == "number"
        && answer.structured["value"].floating == 750.25, answer.text);
}

@("valueAnswer: a time, in UTC and in milliseconds since the epoch")
unittest
{
    import log_algebra.value : Moment;

    auto f = ToolFixture.make("script_answer_time");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    // 2025-11-03T09:19:51.123456Z
    const answer = valueAnswer(EngineValue(Datum(Scalar(Moment(1_762_161_591_123_456_000)))), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text == "2025-11-03T09:19:51.123456+00:00 (UTC; 1762161591123.456 ms since 1970)", answer.text);
    assert(answer.structured["kind"].str == "time" && answer.structured["utc"].str == "2025-11-03T09:19:51.123456+00:00"
        && answer.structured["ms"].floating > 1762161591123.455 && answer.structured["ms"].floating < 1762161591123.457);
}

@("valueAnswer: a log returned is its summary; inside a structure, one line of it with its id")
unittest
{
    import std.conv : to;

    auto f = ToolFixture.make("script_answer_log");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const alone = valueAnswer(ScriptResult.ofLog(DocumentId(id)), logs, clocksOf(logs), shape, stopNever);
    assert(!alone.isError && alone.text.startsWith("Log " ~ id.to!string ~ ": a.logcat") && alone.text.canFind("format"),
        alone.text);
    assert(alone.structured["kind"].str == "log" && alone.structured["logId"].integer == id
        && alone.structured["format"]["id"].str.length, alone.structured.toString);

    const nested = valueAnswer(ScriptResult.objectOf(["log", "n"], [ScriptResult.ofLog(DocumentId(id)),
        ScriptResult.of(EngineValue(Datum(Scalar(Number(1)))))]), logs, clocksOf(logs), shape, stopNever);
    assert(!nested.isError && nested.text.canFind("log " ~ id.to!string ~ ": a.logcat, format "), nested.text);
    const item = nested.structured["parts"]["log"];
    assert(item["kind"].str == "log" && item["logId"].integer == id && item["path"].str.canFind("a.logcat"),
        nested.structured.toString);
}

@("valueAnswer: a record: its log, its number, its row")
unittest
{
    import log_algebra.value : RecordRef;

    auto f = ToolFixture.make("script_answer_record");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const log = LogRef(DocumentId(id), logs.find(DocumentId(id)).info.generation);
    const answer = valueAnswer(EngineValue(Datum(Scalar(RecordRef(log, 2)))), logs, clocksOf(logs), shape, stopNever);
    assert(!answer.isError && answer.text.startsWith("Record #2 of log " ~ id.to!string) && answer.text.canFind("\n#2 | ")
        && answer.text.canFind("Disk"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "record" && data["logId"].integer == id && data["number"].integer == 2
        && data["row"]["values"]["tag"].str == "Disk");
    f.logs.letGoForTest(id);
    const closed = valueAnswer(EngineValue(Datum(Scalar(RecordRef(log, 2)))), logs, clocksOf(logs), shape, stopNever);
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed", closed.text);
}

version (unittest)
{
    import log_algebra.table : Cell, CellType, Field, Table, TableBuilder;

    // A table of `rows` rows of a record, a time, a duration, a text; a page of `total` rows (Table.total)
    private EngineValue tableOf(size_t rows, size_t total = 0)
    {
        auto builder = TableBuilder([Field("number", CellType.integer), Field("values.time", CellType.time),
            Field("values.ts", CellType.duration), Field("values.payload", CellType.text)]);
        foreach (i; 0 .. rows)
            builder.addRow([Cell(long(i)), Cell(1_762_161_591_123_000_000L + long(i) * 1_000_000),
                Cell(1_500_000L), i == 1 ? Cell(NoValue()) : Cell("line " ~ i.to!string)]);
        return EngineValue(Datum(builder.build(total)));
    }
}

@("valueAnswer: a table: its fields, its first rows (times in UTC, durations in milliseconds, no value empty), more")
unittest
{
    auto f = ToolFixture.make("script_answer_table");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const answer = valueAnswer(tableOf(3), logs, clocksOf(logs), shape(2), stopNever);
    assert(!answer.isError);
    assert(answer.text.startsWith("Table of 3 rows: number | values.time | values.ts | values.payload"), answer.text);
    assert(answer.text.canFind("\n0 | 2025-11-03T09:19:51.123+00:00 | 1.5 ms | line 0")
        && answer.text.canFind("\n1 | 2025-11-03T09:19:51.124+00:00 | 1.5 ms | ")
        && !answer.text.canFind("line 2"), answer.text);
    assert(answer.text.canFind("1 more") && answer.text.canFind("slice("), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "table" && data["count"].integer == 3 && data["shown"].integer == 2
        && data["more"].integer == 1 && data["fields"].array.length == 4 && data["fields"][1]["type"].str == "time");
    assert(data["rows"][0]["values"]["time"].str == "2025-11-03T09:19:51.123+00:00" && data["rows"][0]["number"].integer == 0
        && data["rows"][0]["values"]["ts"].floating == 1.5 && data["rows"][1]["values"]["payload"].isNull);
    const empty = valueAnswer(tableOf(0), logs, clocksOf(logs), shape, stopNever);
    assert(empty.text.startsWith("Table of 0 rows") && empty.structured["shown"].integer == 0, empty.text);
    assert("total" !in data.object, "no page, no total");
}

@("valueAnswer: a table that is a page of a longer list (topMessages with from): how many in all")
unittest
{
    auto f = ToolFixture.make("script_answer_table_page");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const answer = valueAnswer(tableOf(2, 1234), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.startsWith("Table of 2 rows of 1,234 in all: number | values.time"), answer.text);
    assert(answer.structured["count"].integer == 2 && answer.structured["total"].integer == 1234);
}

@("valueAnswer: a cell of a record set: how many records, the first and the last")
unittest
{
    auto f = ToolFixture.make("script_answer_table_sets");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    auto builder = TableBuilder([Field("values.app", CellType.text), Field("records", CellType.records)]);
    foreach (i, numbers; [[3u, 5, 9], [7u], []])
        builder.addRow([Cell("A" ~ i.to!string), Cell(ComputedRecords(reading, RecordNumbers.of(numbers.idup)))]);
    const answer = valueAnswer(EngineValue(Datum(builder.build())), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.canFind("\nA0 | 3 records: #3 … #9") && answer.text.canFind("\nA1 | 1 record: #7")
        && answer.text.canFind("\nA2 | 0 records"), answer.text);
    const rows = answer.structured["rows"];
    assert(rows[0]["records"]["count"].integer == 3 && rows[0]["records"]["first"].integer == 3
        && rows[0]["records"]["last"].integer == 9, rows.toString);
    assert(rows[2]["records"]["count"].integer == 0 && "first" !in rows[2]["records"].object, rows.toString);
}

@("valueAnswer: rows of a table past the budget go to more")
unittest
{
    auto f = ToolFixture.make("script_answer_table_budget");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const cut = valueAnswer(tableOf(10), logs, clocksOf(logs), shape(20, 120), stopNever);
    assert(cut.structured["shown"].integer >= 1 && cut.structured["shown"].integer < 10, cut.text);
    assert(cut.structured["more"].integer == 10 - cut.structured["shown"].integer, cut.text);
}

@("noteRest: a table cut tells the rest of the table by its field and slice")
unittest
{
    auto f = ToolFixture.make("script_answer_table_note");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    auto cut = valueAnswer(tableOf(10), logs, clocksOf(logs), shape(20, 120), stopNever);
    noteRest(cut, "rows");
    const shown = cut.structured["shown"].integer; // the rest from there, as many
    assert(cut.text.canFind("investigation.rows.slice(" ~ shown.to!string ~ ", " ~ (2 * shown).to!string ~ ")"), cut.text);
}

@("valueAnswer: windows of time: how many, each [from, to) in UTC, within the rows; more told")
unittest
{
    import log_algebra.time_windows : TimeWindows;

    auto f = ToolFixture.make("script_answer_windows");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    enum second = 1_000_000_000L;
    const three = TimeWindows.of([TimeWindows.upTo(10 * second, 11 * second), TimeWindows.through(20 * second, 20 * second),
        TimeWindows.upTo(30 * second, 31 * second + second / 2)]);
    const answer = valueAnswer(EngineValue(Datum(three)), logs, clocksOf(logs), shape(2), stopNever);
    assert(answer.text.startsWith("3 windows of time [from, to)")
        && answer.text.canFind("\n1970-01-01T00:00:10.000+00:00 … 1970-01-01T00:00:11.000+00:00")
        && answer.text.canFind("\n1970-01-01T00:00:20.000+00:00 … 1970-01-01T00:00:20.000001+00:00")
        && !answer.text.canFind("00:00:30") && answer.text.canFind("1 more"), answer.text);
    assert(answer.structured["kind"].str == "windows" && answer.structured["count"].integer == 3
        && answer.structured["shown"].integer == 2 && answer.structured["more"].integer == 1);
    assert(answer.structured["windows"][1]["from"].str == "1970-01-01T00:00:20.000+00:00", answer.structured.toString);
    const none = valueAnswer(EngineValue(Datum(TimeWindows.of(null))), logs, clocksOf(logs), shape, stopNever);
    assert(none.text.startsWith("0 windows of time") && none.structured["count"].integer == 0, none.text);
}

@("valueAnswer: spans: how many of which log, each its records, start in UTC, duration, status and depth; more told")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.spans : Block, Span, SpanSet, SpanStatus, SpanTime;
    import utils.interval_set : Interval;

    enum second = 1_000_000_000L;
    auto f = ToolFixture.make("script_answer_spans");
    scope (exit)
        f.close();
    const id = f.open("a.log", cast(const(ubyte)[]) ("(1.000000) can0 123#AA\n(4.000000) can0 123#BB\n"
        ~ "(5.000000) can0 123#BB\n"));
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const log = logs.find(DocumentId(id));
    const reading = LogReading(LogRef(DocumentId(id), log.info.generation), log.lease.records.length);
    const spans = SpanSet.of([Span(log: DocumentId(id), from: 0, to: 2, SpanTime(1 * second, 4 * second + second / 2)),
        Span(log: DocumentId(id), from: 2, to: 3, SpanTime.init, Block(SpanStatus.orphanClose)),
        Span(log: DocumentId(id), from: 1, to: 2, SpanTime(4 * second, 4 * second))], [reading], Key.none);
    const answer = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape(2), stopNever);
    assert(answer.text.startsWith("3 spans of log " ~ id.to!string ~ " (UTC)"), answer.text);
    assert(answer.text.canFind("\n[#0, #2) | 1970-01-01T00:00:01.000+00:00 | 3500 ms | closed | 0"), answer.text);
    assert(answer.text.canFind("\n#1 | 1970-01-01T00:00:04.000+00:00 | 0 ms | closed | 0")
        && !answer.text.canFind("orphanClose") && answer.text.canFind("1 more"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "spans" && data["logId"].integer == id && data["count"].integer == 3
        && data["shown"].integer == 2 && data["more"].integer == 1, data.toString);
    assert(data["spans"][0]["from"].integer == 0 && data["spans"][0]["to"].integer == 2
        && data["spans"][0]["startTime"].str == "1970-01-01T00:00:01.000+00:00"
        && data["spans"][0]["durationMs"].floating == 3500 && data["spans"][0]["status"].str == "closed", data.toString);
    const orphan = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape, stopNever);
    assert(orphan.text.canFind("\n#2 | no time | orphanClose | 0"), orphan.text);
}

@("valueAnswer: windows of a log whose time is since boot: from and to in milliseconds since boot")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.time_windows : TimeWindows;
    import log_core.log_message : TimeKind;

    auto f = ToolFixture.make("script_answer_windows_boot");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    const boot = LogReading(LogRef(DocumentId(1), 1), 10, LogClock(TimeKind.SinceBoot));
    const answer = valueAnswer(EngineValue(Datum(TimeWindows.of([TimeWindows.upTo(500_000_000, 1_000_000_000)], [boot]))),
        logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.startsWith("1 window of time [from, to), to excluded (ms since boot)")
        && answer.text.canFind("\n500 ms … 1000 ms"), answer.text);
    assert(answer.structured["windows"][0]["from"].floating == 500 && answer.structured["windows"][0]["to"].floating == 1000);
}

@("valueAnswer: spans of a log whose time is since boot: starts in milliseconds since boot")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.spans : Span, SpanSet, SpanTime;
    import utils.interval_set : Interval;

    auto f = ToolFixture.make("script_answer_spans_boot");
    scope (exit)
        f.close();
    const id = f.open("boot.dmesg", cast(const(ubyte)[]) "[    0.500000] one\n[    1.000000] two\n");
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const log = logs.find(DocumentId(id));
    const reading = LogReading(LogRef(DocumentId(id), log.info.generation), log.lease.records.length);
    const spans = SpanSet.of([Span(log: DocumentId(id), from: 0, to: 2, SpanTime(500_000_000, 1_000_000_000))], [reading],
        Key.none);
    const answer = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.startsWith("1 span of log " ~ id.to!string ~ " (starts in ms since boot)")
        && answer.text.canFind("\n[#0, #2) | 500 ms | 500 ms | closed | 0"), answer.text);
    assert(answer.structured["spans"][0]["startTime"].floating == 500, answer.structured.toString);
    const none = valueAnswer(EngineValue(Datum(SpanSet.of([Span(log: DocumentId(id), from: 1, to: 1)], [reading], Key.none))), logs,
        clocksOf(logs), shape, stopNever);
    assert(none.text.canFind("\n[#1, #1) | no time") && none.structured["spans"][0]["from"].integer == 1
        && none.structured["spans"][0]["to"].integer == 1,
        "a span of none: where it stands, empty: " ~ none.text);
}

@("valueAnswer: no spans still name their log")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.spans : SpanSet;

    auto f = ToolFixture.make("script_answer_spans_none");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    const log = logs.find(DocumentId(id));
    const reading = LogReading(LogRef(DocumentId(id), log.info.generation), log.lease.records.length);
    const answer = valueAnswer(EngineValue(Datum(SpanSet.of(null, [reading], Key.none))), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.startsWith("0 spans of log " ~ id.to!string), answer.text);
    assert(answer.structured["count"].integer == 0 && answer.structured["logId"].integer == id);
}

@("noteRest: the rest of spans read by their field and slice")
unittest
{
    import std.json : JSONValue;

    auto answer = ToolResult("2 spans", JSONValue(["kind": JSONValue("spans"), "shown": JSONValue(1L),
        "more": JSONValue(1L)]));
    noteRest(answer, "sessions");
    assert(answer.text.canFind(`The rest of the spans: investigation.sessions.slice(1, 2)`), answer.text);
}

@("errorPlaceOf: the line and column of the error of a script in its result; none for any other result")
unittest
{
    import std.json : parseJSON;

    const both = errorPlaceOf(parseJSON(`{"isError": true, "structuredContent": {"kind": "error", "error": {"kind": "script", "line": 2, "column": 18}}}`));
    assert(both.line == 2 && both.column == 18);
    const lineOnly = errorPlaceOf(parseJSON(`{"structuredContent": {"error": {"line": 7}}}`));
    assert(lineOnly.line == 7 && lineOnly.column == 0);
    assert(errorPlaceOf(parseJSON(`{"structuredContent": {"error": {"kind": "timeout"}}}`)) == ErrorPlace.init, "a timeout has none");
    assert(errorPlaceOf(parseJSON(`{"content": [], "structuredContent": {"count": 3}}`)) == ErrorPlace.init, "no error");
    assert(errorPlaceOf(parseJSON(`{"structuredContent": {"error": {"line": "x", "column": -4}}}`)) == ErrorPlace.init, "not a number, or negative");
    assert(errorPlaceOf(JSONValue(null)) == ErrorPlace.init && errorPlaceOf(JSONValue.init) == ErrorPlace.init, "no result: the server failed");
}

@("errorPlaceOf: reads what errorAnswer writes, the column in characters (not the bytes of QuickJS)")
unittest
{
    // "ошибка" is 6 characters and 12 bytes: the column 40 of QuickJS is the character 34
    const script = "const msg = \"ошибка\"; return msg.where(1);";
    JSONValue result = ["structuredContent": errorAnswer(ScriptError(ScriptErrorKind.script, "TypeError: not a function", null,
        null, 1, 40), script).structured];
    assert(errorPlaceOf(result) == ErrorPlace(1, 34), "the place as written");
    JSONValue timeout = ["structuredContent": errorAnswer(ScriptError(ScriptErrorKind.timeout, "the program ran out of its time",
        null, "ask less"), "for (;;);").structured];
    assert(errorPlaceOf(timeout) == ErrorPlace.init);
}
