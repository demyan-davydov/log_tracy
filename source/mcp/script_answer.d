//! The answer of a run of a program for the model (mcp/run_script), as text and as data: its
//! value of the record sets (a record set: how many, its first and last records and their
//! times, its first rows; a record and its row; a time in UTC; a number; a table, its first rows;
//! windows of time, the first of them; spans, the first of them; null; the rows of each within the shape: AnswerRows), its caveats as notes, within one budget of
//! characters; or its error (the kind, the operation, the line of the program marked under the
//! column, the hint); or the log still loading that stopped it. A set is read from the leases of
//! the run (mcp/script_logs): before its evaluation is closed (docs/stories/scripts.md, stage 2).
module mcp.script_answer;

import log_algebra.value : EngineValue = Value;
import log_script.script_error : ScriptError;
import log_script.script_result : ScriptResult;
import log_script.script_stop : ScriptStop;
import mcp.log_tools : realText;
import mcp.logs : LogInfo;
import mcp.record_range : recordsText;
import mcp.record_text : answerBudget;
import mcp.script_logs : ScriptLogs;
import mcp.script_values : Keeping;
import mcp.session : ToolResult;
import utils.iso_time : isoUtcText;
import std.datetime.timezone : TimeZone;

//! The clock a run read the log `log` by (LogClock), read as its time column
alias ClockOf = imported!"log_algebra.clock".LogClock delegate(imported!"domain.document_id".DocumentId log);

//! How a value is shown
struct AnswerShape
{
    size_t rows = 20; //!< of a record set, at most
    size_t maxChars = 300; //!< of a text value of a row
    size_t budget = answerBudget; //!< characters of the rows of an answer
    immutable(TimeZone) zone; //!< of its times
}

//! @returns the answer of what a program returned, read from `logs`, its times of spans by `clockOf`,
//!   the clock the run read a log by (that of its evaluation: the answer is written before it is
//!   closed); a set's rows stop once the run's `stop` is requested, its log closed or the ring of a
//!   stream needs their room: then the answer is that error. A structure is written to any depth within
//!   one budget of characters: past it a set shows no rows, past twice it no more items are listed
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
        const text = cutText(result.text, shape.budget);
        answer = ToolResult(text, JSONValue(["kind": "text", "text": text]));
        if (text != result.text)
        {
            import mcp.session : addNote;
            import std.format : format;

            answer.structured["truncated"] = true;
            addNote(answer, format!"Not all of the string is shown: return a later part of it, as s.slice(%s)"(
                shape.budget));
        }
        break;
    case ScriptResult.Kind.flag:
        answer = ToolResult(result.flag.to!string, JSONValue(["kind": JSONValue("boolean"),
            "flag": JSONValue(result.flag)]));
        break;
    case ScriptResult.Kind.array:
    case ScriptResult.Kind.object:
        answer = structureAnswer(result, logs, clockOf, shape, stop);
        break;
    }
    if (!answer.isError)
        noteCaveats(answer, result.caveats.join(goneSince(result, logs)), logs);
    return answer;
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
                    gone = gone.join(Caveats(null, false, [r.log.log]));
            }, (_) {});
        }, (_) {});
    });
    return gone;
}

// The error of a log whose records are to be printed, not leased again after a wait (leaseAgain)
private ScriptError lostWhileWaiting(imported!"domain.document_id".DocumentId log)
{
    import log_script.script_error : ScriptErrorKind;

    return ScriptError(ScriptErrorKind.logClosed, "log " ~ log.toString
        ~ " was closed or read anew while the program waited, or could not be read just now: its records can't be "
        ~ "shown", null,
        "run the program again");
}

//! ditto, of one value
ToolResult valueAnswer(const EngineValue value, const ScriptLogs logs, scope ClockOf clockOf, in AnswerShape shape,
    ScriptStop stop)
{
    return valueAnswer(ScriptResult.of(cast() value), logs, clockOf, shape, stop);
}

// The answer of one value, without its caveats. One that names records (a set, a record, spans, a table of sets) of
// a log not held as it was read (closed or read anew while the program waited) is the error of that: its numbers
// would be shown as of the log now
private ToolResult leafAnswer(const EngineValue value, const ScriptLogs logs, scope ClockOf clockOf,
    in AnswerShape shape, ScriptStop stop)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.spans : SpanSet;
    import log_algebra.time_windows : TimeWindows;
    import log_algebra.table : NoValue;
    import log_algebra.table : Table;
    import log_algebra.value : logsOf, milliseconds, Moment, Number, Real, RecordRef, Scalar;
    import std.json : JSONValue;
    import std.sumtype : match;

    foreach (of; logsOf(value))
        if (auto log = logs.find(of.log))
            if (!log.held || log.info.generation != of.generation)
                return errorAnswer(lostWhileWaiting(of.log), null);

    static ToolResult scalar(string text, string kind)
    {
        return ToolResult(text, JSONValue(["kind": kind]));
    }

    auto result = value.value.match!(
        (const ComputedRecords set) => setAnswer(set, logs, shape, stop),
        (const Scalar s) => s.match!((const Number n) {
            auto answer = scalar(n.value.to!string, "number");
            answer.structured["value"] = n.value;
            return answer;
        }, (const Real r) {
            auto answer = scalar(realText(r.value), "number");
            answer.structured["value"] = r.value;
            return answer;
        }, (const Moment m) {
            const utc = isoUtcText(m.ns);
            auto answer = scalar(utc ~ " (UTC; " ~ decimalText(m.ns, 1_000_000) ~ " ms since 1970)", "time");
            answer.structured["utc"] = utc;
            answer.structured["ms"] = milliseconds(m.ns);
            return answer;
        }, (const RecordRef r) => recordAnswer(r, logs, shape, stop),
            (const NoValue _) => scalar("null (no value)", "null"),
            _ => cannotShow()),
        (const Table t) => tableAnswer(t, shape),
        (const TimeWindows w) => windowsAnswer(w, shape),
        (const SpanSet s) => spansAnswer(s, clockOf, shape));
    return result;
}

// The answer of an array or an object: its text an outline, a line a leaf and the rows of a set under
// it; its data `parts`, the same structure with the data of each value
private ToolResult structureAnswer(const ScriptResult result, const ScriptLogs logs, scope ClockOf clockOf,
    in AnswerShape shape, ScriptStop stop)
{
    import std.algorithm.searching : count;
    import std.array : replace;
    import std.format : format;
    import std.string : representation;
    import std.json : JSONValue;

    size_t used; // characters written, their indentation included
    bool cut; // some are summaries or left out
    ToolResult failed;

    static bool container(const ScriptResult node)
    {
        return node.kind == ScriptResult.Kind.array || node.kind == ScriptResult.Kind.object;
    }

    bool leaf(const ScriptResult node, out string text, out JSONValue data)
    {
        import log_algebra.table : NoValue;
        import log_algebra.value : Number, Real, Scalar;
        import std.sumtype : match;

        final switch (node.kind)
        {
        case ScriptResult.Kind.text:
            const given = cutText(node.text, shape.maxChars);
            if (given != node.text)
                cut = true;
            data = JSONValue(given);
            text = data.toString;
            break;
        case ScriptResult.Kind.flag:
            data = JSONValue(node.flag);
            text = node.flag.to!string;
            break;
        case ScriptResult.Kind.value:
            // Numbers and null are written as they are; the others as they are answered alone
            const plain = node.value.value.match!((const Scalar s) => s.match!((const Number n) {
                    data = JSONValue(n.value);
                    text = n.value.to!string;
                    return true;
                }, (const Real r) {
                    data = JSONValue(r.value);
                    text = realText(r.value);
                    return true;
                }, (const NoValue _) {
                    data = JSONValue(null);
                    text = "null";
                    return true;
                }, _ => false), _ => false);
            if (plain)
                break;
            AnswerShape left = shape;
            left.budget = used < shape.budget ? shape.budget - used : 0;
            if (left.budget == 0)
            {
                left.rows = 0;
                cut = true;
            }
            auto answer = leafAnswer(node.value, logs, clockOf, left, stop);
            if (answer.isError)
            {
                failed = answer;
                return false;
            }
            text = answer.text;
            data = answer.structured;
            break;
        case ScriptResult.Kind.array:
        case ScriptResult.Kind.object:
            assert(false);
        }
        used += text.length + 1;
        return true;
    }

    // Writes the items of an array or an object `depth` deep, each level indented under the one above;
    // false once the answer is an error
    bool write(const ScriptResult node, size_t depth, out string text, out JSONValue data)
    {
        const object = node.kind == ScriptResult.Kind.object;
        if (object)
            data = JSONValue(string[string].init);
        else
            data = JSONValue(JSONValue[].init);
        if (node.items.length == 0)
            text = object ? "{}" : "[]";
        foreach (i, ref item; node.items)
        {
            if (used >= 2 * shape.budget)
            {
                text ~= format!"%s… %,d more not shown"(i ? "
" : "", node.items.length - i);
                cut = true;
                break;
            }
            string name;
            if (object)
            {
                name = cutText(node.names[i], shape.maxChars);
                if (name != node.names[i])
                {
                    cut = true;
                    if (name in data.object)
                        name ~= format!" (%s)"(i); // two names cut alike are two still
                }
            }
            const head = object ? name ~ ":" : "-";
            used += 2 * depth + head.length + 1;
            string below;
            JSONValue value;
            if (container(item) ? !write(item, depth + 1, below, value) : !leaf(item, below, value))
                return false;
            if (!container(item))
                // The rows of a set, indented here; by bytes: a string of the program may not be UTF-8
                used += 2 * (depth + 1) * below.representation.count('\n');
            const under = container(item) && item.items.length;
            text ~= (i ? "
" : "") ~ head ~ (under ? "
  " : " ") ~ below.replace("
", "
  ");
            if (object)
                data.object[name] = value;
            else
                data.array ~= value;
        }
        return true;
    }

    string text;
    JSONValue parts;
    if (!write(result, 0, text, parts))
        return failed;
    JSONValue data = ["kind": JSONValue(result.kind == ScriptResult.Kind.object ? "object" : "array"),
        "parts": parts];
    if (cut)
    {
        data["truncated"] = true;
        text ~= "
Not all is shown: return less, or keep it with `name` and read it in parts with saved(name)";
    }
    return ToolResult(text, data);
}

//! @brief Says in `result`, the answer of a program run to keep its value as `name`, what came of
//! keeping it: where it is kept and, if the answer shows a part of a set, how to read the rest;
//! or why it was not kept. The answer is not changed otherwise
void noteSaved(ref ToolResult result, string name, in Keeping keeping)
{
    import mcp.session : addNote;
    import std.format : format;
    import std.json : JSONType, JSONValue;

    const quoted = JSONValue(name).toString;
    if (!keeping.kept)
    {
        addNote(result, format!"Not kept as %s: %s"(quoted, keeping.why));
        return;
    }
    addNote(result, format!"Kept as %s%s"(quoted, keeping.replaced ? ", replacing the earlier value" : ""));
    result.structured["saved"] = name;
    if (result.structured.type == JSONType.object && "more" in result.structured.object
        && result.structured["more"].integer > 0 && "shown" in result.structured.object)
    {
        const shown = result.structured["shown"].integer;
        const kind = result.structured["kind"].str;
        const what = kind == "table" ? "table" : kind == "spans" ? "spans" : "set";
        addNote(result, format!"The rest of the %s: saved(%s).slice(%s, %s)"(what, quoted, shown, shown));
    }
}

//! @returns the answer of `error` of the program `script`: an error of the call
ToolResult errorAnswer(in ScriptError error, string script)
{
    import std.array : join;
    import std.format : format;
    import std.json : JSONValue;

    string[] at;
    if (error.where.length)
        at ~= format!"in `%s`"(error.where);
    if (error.line > 0)
        at ~= (at.length ? "" : "at ") ~ format!"line %s"(error.line)
            ~ (error.column > 0 ? format!", column %s"(error.column) : "");
    auto text = "Error " ~ (at.length ? at.join(", ") : format!"(%s)"(error.kind)) ~ ": " ~ error.message;
    JSONValue data = ["kind": error.kind.to!string, "message": error.message];
    if (error.where.length)
        data["where"] = error.where;
    if (error.hint.length)
        data["hint"] = error.hint;
    if (error.line > 0)
        data["line"] = error.line;
    if (error.column > 0)
        data["column"] = error.column;
    size_t caret;
    const code = codeAt(script, error.line, error.column, caret);
    if (code.length)
    {
        data["code"] = code;
        text ~= "\n  " ~ code;
        if (error.column > 0)
        {
            import std.array : replicate;

            text ~= "\n  " ~ " ".replicate(caret) ~ "^";
        }
    }
    if (error.hint.length)
        text ~= "\nHint: " ~ error.hint;
    JSONValue answer = ["kind": JSONValue("error"), "error": data];
    return ToolResult(text, answer, true);
}

//! @returns the answer of a program stopped by the log `info` still loading, without partial
ToolResult loadingAnswer(in LogInfo info)
{
    import mcp.logs : loadStatus;
    import mcp.session : notedResult;
    import std.format : format;
    import std.json : JSONValue;

    JSONValue data = ["kind": JSONValue("loading"), "log": JSONValue(cast(long) info.id.toInt), "loading": JSONValue(true)];
    return notedResult(format!("Log %s is %s. Run the program again once it is loaded, wait for it in the program (log.waitLoaded()), or pass partial: true to "
        ~ "read the %,d records loaded so far")(info.id.toInt, loadStatus(info), info.state.records), "", "", data);
}

private:

import std.conv : to;

// The characters of a line of the program shown around its column at most
enum size_t codeChars = 120;

// The line `line` (from 1) of `script`, cut to codeChars around `column` (from 1; 0: none), and
// where the column is in what is returned; empty if the program has no such line
string codeAt(string script, int line, int column, out size_t caret)
{
    import std.algorithm.comparison : max, min;
    import std.string : lineSplitter;

    if (line <= 0)
        return null;
    int at = 1;
    foreach (text; script.lineSplitter)
        if (at++ == line)
        {
            const chars = text.to!dstring;
            const target = column > 0 ? min(cast(size_t)(column - 1), chars.length) : 0;
            if (chars.length <= codeChars)
            {
                caret = target;
                return text.idup;
            }
            const start = min(target > codeChars / 2 ? target - codeChars / 2 : 0, chars.length - codeChars);
            const end = start + codeChars;
            caret = target - start + (start > 0 ? 1 : 0);
            return (start > 0 ? "…" : "") ~ chars[start .. end].to!string ~ (end < chars.length ? "…" : "");
        }
    return null;
}

// The answer of a value the output can't show yet: no operation gives one now
ToolResult cannotShow()
{
    import log_script.script_error : ScriptErrorKind;

    return errorAnswer(ScriptError(ScriptErrorKind.internal, "the program returned a value that can't be shown yet"),
        null);
}

// The answer of a record set: how many, the first and last ones and their times, its first rows
ToolResult setAnswer(const imported!"log_algebra.computed_records".ComputedRecords set, const ScriptLogs logs,
    in AnswerShape shape, ScriptStop stop)
{
    import domain.time_column : NoTimeColumn, TimeColumn;
    import log_algebra.leased_log : stoppedReading;
    import log_core.log_message : LogMessage;
    import log_script.script_error : ScriptErrorKind, scriptErrorOf;
    import mcp.record_text : RecordLine, recordText;
    import mcp.time_text : columnTimeText;
    import std.format : format;
    import std.json : JSONValue;

    const id = set.reading.log.log;
    const log = logs.find(id);
    if (log is null)
        return errorAnswer(ScriptError(ScriptErrorKind.internal, "the set is of a log the program didn't read"), null);
    if (!log.held)
        return errorAnswer(lostWhileWaiting(id), null);
    const records = log.lease.records;
    const count = set.numbers.length;
    JSONValue data = ["kind": JSONValue("records"), "log": JSONValue(cast(long) id.toInt), "count": JSONValue(cast(long) count)];
    if (count == 0)
        return ToolResult(format!"No records of log %s"(id.toInt), data);
    const first = set.numbers.at(0), last = set.numbers.at(count - 1);
    data["first"] = cast(long) first;
    data["last"] = cast(long) last;
    LogMessage!wchar msg;
    TimeColumn axis;

    // The time of the record `n` on the axis of the log as the answers write it; empty without one
    string timeOf(uint n)
    {
        long time;
        return n >= records.first && axis.timeAt(records, n, msg, time) ? axis.columnTimeText(time, shape.zone) : null;
    }

    auto head = format!"%,d record%s of log %s: #%s"(count, count == 1 ? "" : "s", id.toInt, first)
        ~ (count > 1 ? format!" … #%s"(last) : "");
    if (set.reading.snapshot < records.length) // kept from before the log grew
    {
        head ~= format!" (of the records before #%s)"(set.reading.snapshot);
        data["computedTo"] = cast(long) set.reading.snapshot;
    }
    if (TimeColumn.find(records.columns, "", axis) == NoTimeColumn.none)
    {
        const firstTime = timeOf(first), lastTime = timeOf(last);
        if (firstTime.length)
            data["firstTime"] = firstTime;
        if (lastTime.length)
            data["lastTime"] = lastTime;
        if (firstTime.length && lastTime.length)
            head ~= ", " ~ firstTime ~ (count > 1 ? " … " ~ lastTime : "");
    }

    auto line = RecordLine(records.columns, shape.maxChars, shape.zone);
    auto rows = AnswerRows(shape);
    foreach (k; 0 .. count)
    {
        if (rows.full)
            break;
        const n = set.numbers.at(k);
        if (n < records.first)
            continue; // gone with the head of a stream: its caveat says so
        if (records.givesUp(() => stop.requested))
            return errorAnswer(scriptErrorOf(stoppedReading(records, null).error, stop), null);
        JSONValue item;
        if (!rows.add(recordText(line, records, n, msg, item), item))
            break;
    }
    return rows.answer(head, data, "records", count, "narrow the set with where()");
}

// The answer of a record: its log, its number, its row
ToolResult recordAnswer(const imported!"log_algebra.value".RecordRef record, const ScriptLogs logs,
    in AnswerShape shape, ScriptStop stop)
{
    import log_algebra.leased_log : stoppedReading;
    import log_core.log_message : LogMessage;
    import log_script.script_error : ScriptErrorKind, scriptErrorOf;
    import mcp.record_text : RecordLine, recordText;
    import mcp.session : notedResult;
    import std.format : format;
    import std.json : JSONValue;

    const id = record.log.log;
    const log = logs.find(id);
    if (log is null)
        return errorAnswer(ScriptError(ScriptErrorKind.internal, "the record is of a log the program didn't read"), null);
    if (!log.held)
        return errorAnswer(lostWhileWaiting(id), null);
    const records = log.lease.records;
    JSONValue data = ["kind": JSONValue("record"), "log": JSONValue(cast(long) id.toInt),
        "record": JSONValue(cast(long) record.record)];
    const head = format!"Record #%s of log %s"(record.record, id.toInt);
    if (record.record < records.first)
        return notedResult(head ~ ": gone with the head of the stream", "", "", data);
    if (records.givesUp(() => stop.requested))
        return errorAnswer(scriptErrorOf(stoppedReading(records, null).error, stop), null);
    LogMessage!wchar msg;
    auto line = RecordLine(records.columns, shape.maxChars, shape.zone);
    JSONValue item;
    const text = recordText(line, records, record.record, msg, item);
    data["row"] = item;
    return notedResult(head, "\n" ~ text, "", data);
}

// The answer of a table: its fields, its first rows within the budget, how many more
ToolResult tableAnswer(const imported!"log_algebra.table".Table table, in AnswerShape shape)
{
    import log_algebra.table : CellType, NoValue;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.value : milliseconds;
    import std.algorithm.iteration : map;
    import std.array : join;
    import std.format : format;
    import std.json : JSONValue;
    import std.sumtype : match;

    const count = table.rowCount;
    JSONValue[] fields;
    foreach (ref field; table.fields)
        fields ~= JSONValue(["name": JSONValue(field.name), "type": JSONValue(field.type.to!string)]);
    JSONValue data = ["kind": JSONValue("table"), "count": JSONValue(cast(long) count), "fields": JSONValue(fields)];
    const head = format!"Table of %,d row%s: %-(%s | %)"(count, count == 1 ? "" : "s", table.fields.map!(f => f.name));

    // A cell of a record set: how many, its first and last records
    string setCellText(ref const ComputedRecords set, out JSONValue value)
    {
        const n = set.numbers.length;
        value = ["count": JSONValue(cast(long) n)];
        if (n == 0)
            return "0 records";
        const first = set.numbers.at(0), last = set.numbers.at(n - 1);
        value["first"] = cast(long) first;
        value["last"] = cast(long) last;
        return n == 1 ? format!"1 record: #%s"(first) : format!"%,d records: #%s … #%s"(n, first, last);
    }

    // The text of a cell of the type `type`, and its value in the data
    string cellText(ref const imported!"log_algebra.table".Cell cell, CellType type, out JSONValue value)
    {
        value = JSONValue(null);
        return cell.match!((NoValue _) => "", (long n) {
            final switch (type)
            {
            case CellType.time:
                const text = isoUtcText(n);
                value = text;
                return text;
            case CellType.duration: // milliseconds, as a program has them (table.at)
                value = milliseconds(n);
                return decimalText(n, 1_000_000) ~ " ms";
            case CellType.integer:
            case CellType.text:
            case CellType.records:
                value = n;
                return n.to!string;
            }
        }, (string text) {
            value = text;
            return cutText(text, shape.maxChars);
        }, (ref const ComputedRecords set) => setCellText(set, value));
    }

    auto rows = AnswerRows(shape);
    foreach (i; 0 .. count)
    {
        if (rows.full)
            break;
        string[] texts;
        JSONValue item = JSONValue(string[string].init);
        foreach (k, ref field; table.fields)
        {
            JSONValue value;
            texts ~= cellText(table.cell(i, k), field.type, value);
            item[field.name] = value;
        }
        if (!rows.add(texts.join(" | "), item))
            break;
    }
    return rows.answer(head, data, "rows", count, "read the rest with slice()");
}

// The rows of an answer of many: as many as its shape takes, within its budget of characters
private struct AnswerRows
{
    import std.json : JSONValue;

    private size_t _limit, _budget, _used, _shown;
    private string _text;
    private JSONValue[] _items;

    this(in AnswerShape shape)
    {
        _limit = shape.rows;
        _budget = shape.budget;
    }

    //! @returns true if it has as many rows as the shape takes
    bool full() const
    {
        return _shown == _limit;
    }

    //! @returns true if the row `line` and its data `item` were added: the first always is, a
    //!   later one if it fits the budget
    bool add(string line, JSONValue item)
    {
        if (_shown > 0 && _used + line.length + 1 > _budget)
            return false;
        _text ~= "\n" ~ line;
        _items ~= item;
        _used += line.length + 1;
        ++_shown;
        return true;
    }

    //! @returns the answer of `head` and these rows of `count` in all: their data under `field` of
    //!   `data` with shown and more, a last line of how many more and `rest`, how to read them
    ToolResult answer(string head, JSONValue data, string field, size_t count, string rest)
    {
        import mcp.session : notedResult;
        import std.format : format;

        data[field] = _items;
        data["shown"] = cast(long) _shown;
        data["more"] = cast(long)(count - _shown);
        const tail = count > _shown ? format!"\n%,d more: %s"(count - _shown, rest) : null;
        return notedResult(head, _text, tail, data);
    }
}

// The answer of windows of time: how many, the first of them within the budget, each [from, to) in UTC
private ToolResult windowsAnswer(const imported!"log_algebra.time_windows".TimeWindows windows, in AnswerShape shape)
{
    import std.format : format;
    import std.json : JSONValue;

    const all = windows.intervals;
    const head = format!"%,d window%s of time [from, to), to excluded (UTC)"(all.length, all.length == 1 ? "" : "s");
    auto rows = AnswerRows(shape);
    foreach (ref w; all)
    {
        if (rows.full)
            break;
        import log_algebra.time_windows : TimeWindows;

        const from = isoUtcText(w.from), to = isoUtcText(TimeWindows.endOf(w));
        if (!rows.add(from ~ " … " ~ to, JSONValue(["from": from, "to": to])))
            break;
    }
    JSONValue data = ["kind": JSONValue("windows"), "count": JSONValue(cast(long) all.length)];
    return rows.answer(head, data, "windows", all.length, "windows.at(k) reads them");
}

// The answer of spans: how many, of which log, the first of them within the budget, each its first
// and last records, start (UTC on the axis by the clock of the run; of a log whose time is since
// boot alone, milliseconds since boot), duration in milliseconds, status and depth
private ToolResult spansAnswer(const imported!"log_algebra.spans".SpanSet spans, scope ClockOf clockOf,
    in AnswerShape shape)
{
    import log_algebra.clock : minus;
    import log_algebra.core_error : CoreException;
    import log_algebra.value : milliseconds;
    import log_script.script_error : ScriptErrorKind;
    import std.conv : to;
    import std.format : format;
    import std.json : JSONValue;

    const all = spans.spans;
    JSONValue data = ["kind": JSONValue("spans"), "count": JSONValue(cast(long) all.length)];
    auto head = format!"%,d span%s"(all.length, all.length == 1 ? "" : "s");
    imported!"domain.document_id".DocumentId log;
    try
        log = spans.onlyLog("answer"); // a set of spans of a program is of one log
    catch (CoreException e)
        return errorAnswer(ScriptError(ScriptErrorKind.internal, e.error.message), null);
    data["log"] = cast(long) log.toInt;
    imported!"log_algebra.clock".LogClock clock;
    try
        clock = clockOf(log); // asked anew after a wait: the log may be closed by now
    catch (CoreException)
        return errorAnswer(lostWhileWaiting(log), null);
    head ~= format!" of log %s"(log.toInt);
    const sinceBoot = clock.bootTimeOnly;
    head ~= sinceBoot ? " (starts in ms since boot)" : " (UTC)";
    auto rows = AnswerRows(shape);
    foreach (ref span; all)
    {
        if (rows.full)
            break;
        const records = span.length == 1 ? format!"#%s"(span.first)
            : recordsText(span.first, span.first + span.length);
        JSONValue item = ["first": JSONValue(cast(long) span.first),
            "length": JSONValue(cast(long) span.length), "status": JSONValue(span.block.status.to!string),
            "depth": JSONValue(cast(long) span.block.depth)];
        string time = "no time";
        if (span.time.known)
        {
            const duration = minus(span.time.end, span.time.start);
            const at = clock.valueTime(span.time.start);
            string start;
            if (sinceBoot)
            {
                start = decimalText(at, 1_000_000) ~ " ms";
                item["start"] = milliseconds(at);
            }
            else
            {
                start = isoUtcText(at);
                item["start"] = start;
            }
            item["duration"] = milliseconds(duration);
            time = start ~ " | " ~ decimalText(duration, 1_000_000) ~ " ms";
        }
        if (!rows.add(format!"%s | %s | %s | %s"(records, time, span.block.status, span.block.depth), item))
            break;
    }
    return rows.answer(head, data, "spans", all.length, "spans.slice(offset, limit) or spans.at(k) reads them");
}

// `units` of 1/`perUnit` as a decimal without trailing zeros: 1500000 of 1/1e6 is 1.5 (milliseconds)
string decimalText(long units, long perUnit)
{
    import std.format : format;
    import std.string : stripRight;

    const magnitude = units < 0 ? -units : units;
    size_t digits;
    for (long p = perUnit; p > 1; p /= 10)
        ++digits;
    auto fraction = format!"%0*d"(digits, magnitude % perUnit).stripRight("0");
    return format!"%s%s"(units < 0 ? "-" : "", magnitude / perUnit) ~ (fraction.length ? "." ~ fraction : "");
}

// `text` cut to `chars` characters at most, an ellipsis at the cut
package string cutText(string text, size_t chars)
{
    import std.utf : count, toUTFindex;

    return text.count <= chars ? text : text[0 .. text.toUTFindex(chars)] ~ "…";
}

// Says each caveat of a value in the notes of `result` and in its data
void noteCaveats(ref ToolResult result, const imported!"log_algebra.caveats".Caveats caveats, const ScriptLogs logs)
{
    import mcp.logs : goneText, markGone;
    import mcp.session : addNote;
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
    if (caveats.undecided)
    {
        addNote(result, "Records of a growing log were left undecided: ask for them again once it has more records (a value "
            ~ "kept by name stays as it was: find its records anew)");
        result.structured["undecided"] = true;
    }
}

public:

version (unittest)
{
    import domain.document_id : DocumentId;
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
        auto logs = new ScriptLogs(f.logs, null, false);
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
    assert(answer.text.canFind("1 more: narrow the set"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "records" && data["log"].integer == id && data["count"].integer == 3
        && data["first"].integer == 1 && data["last"].integer == 3 && data["shown"].integer == 2
        && data["more"].integer == 1 && data["records"].array.length == 2);
    assert(data["records"][0]["record"].integer == 1 && data["records"][0]["values"]["tag"].str == "Net");
    assert(data["firstTime"].str.canFind("14:22:01.121"));
}

@("valueAnswer: an empty set; rows past the budget go to more")
unittest
{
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
    const cut = valueAnswer(setOf(logs, id, [0, 1, 2, 3]), logs, clocksOf(logs), shape(20, 80), stopNever);
    assert(cut.structured["shown"].integer == 1 && cut.structured["more"].integer == 3, cut.text);
}

@("valueAnswer: a whole number; null")
unittest
{
    auto f = ToolFixture.make("script_answer_scalar");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    const number = valueAnswer(EngineValue(Datum(Scalar(Number(42)))), logs, clocksOf(logs), shape, stopNever);
    assert(number.text == "42" && number.structured["kind"].str == "number" && number.structured["value"].integer == 42);
    const none = valueAnswer(EngineValue(Datum(Scalar(NoValue()))), logs, clocksOf(logs), shape, stopNever);
    assert(none.text == "null (no value)" && none.structured["kind"].str == "null", none.text);
}

@("valueAnswer: each caveat a note, in the text and the data")
unittest
{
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
    const answer = valueAnswer(EngineValue(Datum(Scalar(Number(3))), caveats), logs, clocksOf(logs), shape, stopNever);
    const notes = notesOf(answer);
    assert(notes.length == 3, answer.text);
    assert(answer.text.canFind("left undecided") && answer.text.canFind("Records before #0 are gone")
        && answer.text.canFind("clocks are not aligned"), answer.text);
    assert(answer.structured["undecided"].boolean && answer.structured["goneBefore"].integer == 0
        && "trimmed" !in answer.structured.object && answer.structured["unaligned"].array.length == 2);

    caveats = Caveats.init;
    caveats.trimmed = [DocumentId(id), DocumentId(id + 1)];
    const two = valueAnswer(EngineValue(Datum(Scalar(Number(3))), caveats), logs, clocksOf(logs), shape, stopNever);
    assert(notesOf(two).length == 2 && two.text.canFind("Log " ~ id.to!string ~ ": Records before #0"), two.text);
    assert(two.structured["trimmed"].array.length == 2 && "goneBefore" !in two.structured.object);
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
    f.logs.close(id);
    const closed = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNever);
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed", closed.text);
}

@("errorAnswer: the operation, the line of the program marked under its column, the hint")
unittest
{
    const script = "const all = logs(1).records();\nreturn all.where(col(\"nope\").eq(\"x\"));";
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
    assert(code.length < 200 && code.canFind("BAD"), code);
    import std.string : lineSplitter;
    import std.array : array;

    // The caret under the column, past the "…" the line is cut with
    const lines = long_.text.lineSplitter.array;
    assert(lines.length == 3, long_.text);
    const shown = lines[1].to!dstring, caret = lines[2].to!dstring;
    assert(shown[0 .. 3] == "  …", long_.text);
    assert(shown[caret.length - 1 .. caret.length + 2] == "BAD" && caret[$ - 1] == '^', long_.text);
}

@("loadingAnswer: how far the log is, how to go on; no error")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;

    LogInfo info;
    info.id = DocumentId(3);
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 97_412);
    info.elapsed = 43.seconds;
    const answer = loadingAnswer(info);
    assert(!answer.isError);
    assert(answer.text == "Log 3 is loading 43%, about 57 s left. Run the program again once it is loaded, wait for it in the program (log.waitLoaded()), or pass "
        ~ "partial: true to read the 97,412 records loaded so far", answer.text);
    assert(answer.structured["kind"].str == "loading" && answer.structured["log"].integer == 3
        && answer.structured["loading"].boolean);
}

@("noteSaved: where the value is kept, in a note and the data; the rest of a set read by saved(name).slice")
unittest
{
    auto f = ToolFixture.make("script_answer_saved");
    scope (exit)
        f.close();
    const id = f.open("a.logcat", cast(const(ubyte)[]) logcat);
    auto logs = runOf(f, id);
    scope (exit)
        logs.close();
    auto answer = valueAnswer(setOf(logs, id, [0, 1, 2, 3]), logs, clocksOf(logs), shape(2), stopNever);
    noteSaved(answer, "errors", Keeping(true));
    assert(answer.structured["saved"].str == "errors" && answer.text.canFind(`Kept as "errors"`), answer.text);
    assert(answer.text.canFind(`The rest of the set: saved("errors").slice(2, `) && notesOf(answer).length == 4,
        answer.text); // the head, "more", kept, the page

    auto whole = valueAnswer(setOf(logs, id, [0, 1]), logs, clocksOf(logs), shape, stopNever);
    noteSaved(whole, "pair", Keeping(true, true));
    assert(whole.text.canFind(`Kept as "pair", replacing the earlier value`) && !whole.text.canFind("slice("), whole.text);

    auto number = valueAnswer(EngineValue(Datum(Scalar(Number(42)))), logs, clocksOf(logs), shape, stopNever);
    noteSaved(number, "n", Keeping(true));
    assert(number.text == "42\nKept as \"n\"" && number.structured["value"].integer == 42, number.text);
}

@("noteSaved: a value not kept says why, and no name is claimed")
unittest
{
    auto f = ToolFixture.make("script_answer_notsaved");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    auto answer = valueAnswer(EngineValue(Datum(Scalar(Number(42)))), logs, clocksOf(logs), shape, stopNever);
    noteSaved(answer, "n", Keeping(false, false, "the store is full"));
    assert(answer.text.canFind(`Not kept as "n": the store is full`) && "saved" !in answer.structured.object, answer.text);
}

@("valueAnswer: a structure keeps to its budget: its indentation counted, a long name cut, a cut string said")
unittest
{
    import log_script.script_result : ScriptResult;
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
    assert(nested.text.length < 30_000 && nested.structured["truncated"].boolean, nested.text.length.to!string);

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

@("valueAnswer: a number with a fraction")
unittest
{
    import log_algebra.value : Real;

    auto f = ToolFixture.make("script_answer_real");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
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
    auto logs = new ScriptLogs(f.logs, null, false);
    // 2025-11-03T09:19:51.123456Z
    const answer = valueAnswer(EngineValue(Datum(Scalar(Moment(1_762_161_591_123_456_000)))), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text == "2025-11-03T09:19:51.123456+00:00 (UTC; 1762161591123.456 ms since 1970)", answer.text);
    assert(answer.structured["kind"].str == "time" && answer.structured["utc"].str == "2025-11-03T09:19:51.123456+00:00"
        && answer.structured["ms"].floating > 1762161591123.455 && answer.structured["ms"].floating < 1762161591123.457);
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
    assert(data["kind"].str == "record" && data["log"].integer == id && data["record"].integer == 2
        && data["row"]["values"]["tag"].str == "Disk");
    f.logs.close(id);
    const closed = valueAnswer(EngineValue(Datum(Scalar(RecordRef(log, 2)))), logs, clocksOf(logs), shape, stopNever);
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed", closed.text);
}

version (unittest)
{
    import log_algebra.table : Cell, CellType, Field, Table, TableBuilder;

    // A table of `rows` rows of a record, a time, a duration, a text
    private EngineValue tableOf(size_t rows)
    {
        auto builder = TableBuilder([Field("record", CellType.integer), Field("col.time", CellType.time),
            Field("col.ts", CellType.duration), Field("col.payload", CellType.text)]);
        foreach (i; 0 .. rows)
            builder.addRow([Cell(long(i)), Cell(1_762_161_591_123_000_000L + long(i) * 1_000_000),
                Cell(1_500_000L), i == 1 ? Cell(NoValue()) : Cell("line " ~ i.to!string)]);
        return EngineValue(Datum(builder.build()));
    }
}

@("valueAnswer: a table: its fields, its first rows (times in UTC, durations in milliseconds, no value empty), more")
unittest
{
    auto f = ToolFixture.make("script_answer_table");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    const answer = valueAnswer(tableOf(3), logs, clocksOf(logs), shape(2), stopNever);
    assert(!answer.isError);
    assert(answer.text.startsWith("Table of 3 rows: record | col.time | col.ts | col.payload"), answer.text);
    assert(answer.text.canFind("\n0 | 2025-11-03T09:19:51.123+00:00 | 1.5 ms | line 0")
        && answer.text.canFind("\n1 | 2025-11-03T09:19:51.124+00:00 | 1.5 ms | ")
        && !answer.text.canFind("line 2"), answer.text);
    assert(answer.text.canFind("1 more: read the rest with slice()"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "table" && data["count"].integer == 3 && data["shown"].integer == 2
        && data["more"].integer == 1 && data["fields"].array.length == 4 && data["fields"][1]["type"].str == "time");
    assert(data["rows"][0]["col.time"].str == "2025-11-03T09:19:51.123+00:00" && data["rows"][0]["record"].integer == 0
        && data["rows"][0]["col.ts"].floating == 1.5 && data["rows"][1]["col.payload"].isNull);
    const empty = valueAnswer(tableOf(0), logs, clocksOf(logs), shape, stopNever);
    assert(empty.text.startsWith("Table of 0 rows") && empty.structured["shown"].integer == 0, empty.text);
}

@("valueAnswer: a cell of a record set: how many records, the first and the last")
unittest
{
    auto f = ToolFixture.make("script_answer_table_sets");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    auto builder = TableBuilder([Field("col.app", CellType.text), Field("records", CellType.records)]);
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
    auto logs = new ScriptLogs(f.logs, null, false);
    const cut = valueAnswer(tableOf(10), logs, clocksOf(logs), shape(20, 120), stopNever);
    assert(cut.structured["shown"].integer >= 1 && cut.structured["shown"].integer < 10, cut.text);
    assert(cut.structured["more"].integer == 10 - cut.structured["shown"].integer, cut.text);
}

@("noteSaved: a table cut tells the rest of the table by saved(name).slice")
unittest
{
    auto f = ToolFixture.make("script_answer_table_note");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    auto cut = valueAnswer(tableOf(10), logs, clocksOf(logs), shape(20, 120), stopNever);
    noteSaved(cut, "rows", Keeping(true));
    assert(cut.text.canFind(`The rest of the table: saved("rows").slice(`), cut.text);
}

@("valueAnswer: windows of time: how many, each [from, to) in UTC, within the rows; more told")
unittest
{
    import log_algebra.time_windows : TimeWindows;

    auto f = ToolFixture.make("script_answer_windows");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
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
    const spans = SpanSet.of([Span(DocumentId(id), 0, 2, SpanTime(1 * second, 4 * second + second / 2)),
        Span(DocumentId(id), 2, 1, SpanTime.init, Block(SpanStatus.orphanClose)),
        Span(DocumentId(id), 1, 1, SpanTime(4 * second, 4 * second))], [reading], Key.none);
    const answer = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape(2), stopNever);
    assert(answer.text.startsWith("3 spans of log " ~ id.to!string ~ " (UTC)"), answer.text);
    assert(answer.text.canFind("\n[#0, #2) | 1970-01-01T00:00:01.000+00:00 | 3500 ms | closed | 0"), answer.text);
    assert(answer.text.canFind("\n#1 | 1970-01-01T00:00:04.000+00:00 | 0 ms | closed | 0")
        && !answer.text.canFind("orphanClose") && answer.text.canFind("1 more"), answer.text);
    const data = answer.structured;
    assert(data["kind"].str == "spans" && data["log"].integer == id && data["count"].integer == 3
        && data["shown"].integer == 2 && data["more"].integer == 1, data.toString);
    assert(data["spans"][0]["first"].integer == 0 && data["spans"][0]["length"].integer == 2
        && data["spans"][0]["start"].str == "1970-01-01T00:00:01.000+00:00"
        && data["spans"][0]["duration"].floating == 3500 && data["spans"][0]["status"].str == "closed", data.toString);
    const orphan = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape, stopNever);
    assert(orphan.text.canFind("\n#2 | no time | orphanClose | 0"), orphan.text);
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
    const spans = SpanSet.of([Span(DocumentId(id), 0, 2, SpanTime(500_000_000, 1_000_000_000))], [reading],
        Key.none);
    const answer = valueAnswer(EngineValue(Datum(spans)), logs, clocksOf(logs), shape, stopNever);
    assert(answer.text.startsWith("1 span of log " ~ id.to!string ~ " (starts in ms since boot)")
        && answer.text.canFind("\n[#0, #2) | 500 ms | 500 ms | closed | 0"), answer.text);
    assert(answer.structured["spans"][0]["start"].floating == 500, answer.structured.toString);
    const none = valueAnswer(EngineValue(Datum(SpanSet.of([Span(DocumentId(id), 1, 0)], [reading], Key.none))), logs,
        clocksOf(logs), shape, stopNever);
    assert(none.text.canFind("\n[#1, #1) | no time") && none.structured["spans"][0]["length"].integer == 0,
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
    assert(answer.structured["count"].integer == 0 && answer.structured["log"].integer == id);
}

@("noteSaved: the rest of spans kept read by saved(name).slice")
unittest
{
    import mcp.script_values : Keeping;
    import std.json : JSONValue;

    auto answer = ToolResult("2 spans", JSONValue(["kind": JSONValue("spans"), "shown": JSONValue(1L),
        "more": JSONValue(1L)]));
    noteSaved(answer, "sessions", Keeping(true));
    assert(answer.text.canFind(`The rest of the spans: saved("sessions").slice(1, 1)`), answer.text);
}
