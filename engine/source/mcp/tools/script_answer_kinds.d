//! The answer of one value of a program for the model, by its kind (leafAnswer, for mcp/tools/script_answer valueAnswer): a
//! number, a time, null, a record set (how many, its first and last records and their times, its first rows), a record
//! and its row, a table and its first rows, windows of time and spans, the first of them; each within the rows and the
//! budget of characters of its shape. One that names records of a log the run no longer holds is that error.
module mcp.tools.script_answer_kinds;

import log_algebra.value : EngineValue = Value;
import log_script.script_error : ScriptError;
import log_script.script_stop : ScriptStop;
import mcp.tools.record_range : rangesData, recordsText;
import utils.interval_set : intervalsText;
import mcp.log_texts : decimalText, realText;
import mcp.tools.script_answer : AnswerShape, cannotShow, ClockOf, cutText, errorAnswer;
import mcp.tools.script_logs : ScriptLogs;
import mcp.tool : ToolResult;
import utils.iso_time : isoUtcText;
import std.conv : to;

// The error of a log whose records are to be printed, not leased again after a wait (leaseAgain)
private ScriptError lostWhileWaiting(imported!"domain.document_id".DocumentId log)
{
    import log_script.script_error : ScriptErrorKind;

    return ScriptError(ScriptErrorKind.logClosed, "log " ~ log.toString
        ~ " was closed or read anew while the program waited, or could not be read just now: its records can't be "
        ~ "shown", null,
        "run the program again");
}

// The answer of one value, without its caveats. One that names records (a set, a record, spans, a table of sets) of
// a log not held as it was read (closed or read anew while the program waited) is the error of that: its numbers
// would be shown as of the log now
package ToolResult leafAnswer(const EngineValue value, const ScriptLogs logs, scope ClockOf clockOf,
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

//! The most intervals of a set an answer gives (SetIntervals)
enum size_t setIntervals = 100;

// The first intervals of the numbers of a set (setIntervals at most), and whether it has more
private struct SetIntervals
{
    imported!"utils.interval_set".Interval[] intervals;
    bool more;
}

// ditto, walking the numbers until one past the last interval kept
private SetIntervals intervalsOf(const imported!"log_algebra.numbers".RecordNumbers numbers)
{
    import utils.interval_set : Interval;

    SetIntervals found;
    for (auto n = numbers.cursor; !n.empty; n.popFront())
    {
        if (found.intervals.length && found.intervals[$ - 1].last + 1 == n.front)
            ++found.intervals[$ - 1].last;
        else if (found.intervals.length == setIntervals)
            return SetIntervals(found.intervals, true);
        else
            found.intervals ~= Interval(n.front, n.front);
    }
    return found;
}

@("intervalsOf: the intervals of the numbers of a set, the first setIntervals of many and that it has more")
unittest
{
    import log_algebra.numbers : RecordNumbers;
    import std.array : array;
    import std.range : iota;

    const few = intervalsOf(RecordNumbers.ofSorted([0u, 1, 3]));
    assert(few.intervals.length == 2 && few.intervals[0].last == 1 && few.intervals[1].first == 3 && !few.more);
    const many = intervalsOf(RecordNumbers.ofSorted(iota(0u, cast(uint)(10 * setIntervals), 2u).array.idup));
    assert(many.intervals.length == setIntervals && many.intervals[$ - 1].first == 2 * (setIntervals - 1) && many.more);
    assert(!intervalsOf(RecordNumbers.ofSorted(iota(0u, cast(uint)(2 * setIntervals), 2u).array.idup)).more, "as many as it gives");
}

// The answer of a record set: how many, the first and last ones and their times, its first rows, its intervals
ToolResult setAnswer(const imported!"log_algebra.computed_records".ComputedRecords set, const ScriptLogs logs,
    in AnswerShape shape, ScriptStop stop)
{
    import domain.time_column : NoTimeColumn, TimeColumn;
    import log_algebra.leased_log : stoppedReading;
    import log_core.log_message : LogMessage;
    import log_script.script_error : ScriptErrorKind, scriptErrorOf;
    import mcp.tools.record_text : RecordLine, recordText;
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
    JSONValue data = ["kind": JSONValue("records"), "logId": JSONValue(cast(long) id.toInt), "count": JSONValue(cast(long) count)];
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

    // Its records as intervals, as add_finding takes them: in the text when they are more than first … last says
    // Under "intervals": "ranges" are of ScriptLogs.mark, the records of each log the program was computed over
    const some = intervalsOf(set.numbers);
    data["intervals"] = rangesData(some.intervals);
    if (some.more)
        data["intervalsMore"] = true;
    if (some.intervals.length > 1 || some.more)
        head ~= "\nRecords: " ~ intervalsText(some.intervals) ~ (some.more ? " and more" : "");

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
    import mcp.tools.record_text : RecordLine, recordText;
    import mcp.tool : notedResult;
    import std.format : format;
    import std.json : JSONValue;

    const id = record.log.log;
    const log = logs.find(id);
    if (log is null)
        return errorAnswer(ScriptError(ScriptErrorKind.internal, "the record is of a log the program didn't read"), null);
    if (!log.held)
        return errorAnswer(lostWhileWaiting(id), null);
    const records = log.lease.records;
    JSONValue data = ["kind": JSONValue("record"), "logId": JSONValue(cast(long) id.toInt),
        "number": JSONValue(cast(long) record.record)];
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

// The answer of a table: its fields, its first rows within the budget, how many more; of a page, the rows of its list
ToolResult tableAnswer(const imported!"log_algebra.table".Table table, in AnswerShape shape)
{
    import log_algebra.cells : columnOfField;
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
    // A page of a longer list (topMessages with from) says how long the list is
    const page = table.total > count;
    if (page)
        data["total"] = cast(long) table.total;
    const head = format!"Table of %,d row%s%s: %-(%s | %)"(count, count == 1 ? "" : "s",
        page ? format!" of %,d in all"(table.total) : "", table.fields.map!(f => f.name));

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
            const shown = cutText(text, shape.maxChars);
            value = shown;
            return shown;
        }, (ref const ComputedRecords set) => setCellText(set, value));
    }

    auto rows = AnswerRows(shape);
    foreach (i; 0 .. count)
    {
        if (rows.full)
            break;
        string[] texts;
        // as a program reads the row: the values of its columns under values (log_script.script_tables.rowValue)
        JSONValue item = JSONValue(string[string].init), values = JSONValue(string[string].init);
        foreach (k, ref field; table.fields)
        {
            JSONValue value;
            texts ~= cellText(table.cell(i, k), field.type, value);
            if (const column = columnOfField(field.name))
                values[column] = value;
            else
                item[field.name] = value;
        }
        if (values.object.length)
            item["values"] = values;
        if (!rows.add(texts.join(" | "), item))
            break;
    }
    return rows.answer(head, data, "rows", count, "read the rest with slice()");
}

// The rows of an answer of many: as many as its shape takes, within its budget of characters (of the text or of the
// data as JSON, the longer)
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
        import mcp.call_size : characters, jsonCharacters;
        import std.algorithm.comparison : max;

        const size = max(characters(line), jsonCharacters(item)) + 1;
        if (_shown > 0 && _used + size > _budget)
            return false;
        _text ~= "\n" ~ line;
        _items ~= item;
        _used += size;
        ++_shown;
        return true;
    }

    //! @returns the answer of `head` and these rows of `count` in all: their data under `field` of
    //!   `data` with shown and more, a last line of how many more and `rest`, how to read them
    ToolResult answer(string head, JSONValue data, string field, size_t count, string rest)
    {
        import mcp.tool : notedResult;
        import std.format : format;

        data[field] = _items;
        data["shown"] = cast(long) _shown;
        data["more"] = cast(long)(count - _shown);
        const tail = count > _shown ? format!"\n%,d more: %s"(count - _shown, rest) : null;
        return notedResult(head, _text, tail, data);
    }
}

// A time of a value as an answer gives it, in its text and its data
private struct ShownTime
{
    string text;
    imported!"std.json".JSONValue data;
}

// The time `ns`: UTC; `sinceBoot`: milliseconds since boot (of a log whose time is since boot alone, LogClock.bootTimeOnly),
// as a program reads it (log_script/script_kinds.timeValue)
private ShownTime shownTime(long ns, bool sinceBoot)
{
    import log_algebra.value : milliseconds;
    import std.json : JSONValue;

    if (sinceBoot)
        return ShownTime(decimalText(ns, 1_000_000) ~ " ms", JSONValue(milliseconds(ns)));
    const text = isoUtcText(ns);
    return ShownTime(text, JSONValue(text));
}

// The answer of windows of time: how many, the first of them within the budget, each [from, to) in UTC; of a log whose
// time is since boot alone in milliseconds since boot, as a program reads them (windows.at)
package ToolResult windowsAnswer(const imported!"log_algebra.time_windows".TimeWindows windows, in AnswerShape shape)
{
    import log_algebra.time_windows : TimeWindows;
    import std.format : format;
    import std.json : JSONValue;

    const all = windows.intervals;
    const sinceBoot = windows.sinceBoot;
    const head = format!"%,d window%s of time [from, to), to excluded (%s)"(all.length, all.length == 1 ? "" : "s",
        sinceBoot ? "ms since boot" : "UTC");
    auto rows = AnswerRows(shape);
    foreach (ref w; all)
    {
        if (rows.full)
            break;
        auto from = shownTime(w.first, sinceBoot), to = shownTime(TimeWindows.endOf(w), sinceBoot);
        if (!rows.add(from.text ~ " … " ~ to.text, JSONValue(["from": from.data, "to": to.data])))
            break;
    }
    JSONValue data = ["kind": JSONValue("windows"), "count": JSONValue(cast(long) all.length)];
    return rows.answer(head, data, "windows", all.length, "windows.at(k) reads them");
}

// The answer of spans: how many, of which log, the first of them within the budget, each its first
// and last records, start (UTC on the axis by the clock of the run; of a log whose time is since
// boot alone, milliseconds since boot), duration in milliseconds, status and depth
package ToolResult spansAnswer(const imported!"log_algebra.spans".SpanSet spans, scope ClockOf clockOf,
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
    data["logId"] = cast(long) log.toInt;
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
        const records = span.count == 1 ? format!"#%s"(span.from) : recordsText(span.from, span.to);
        // as a program reads a span (log_script.script_spans): its records [from, to), startTime, durationMs
        JSONValue item = ["from": JSONValue(cast(long) span.from), "to": JSONValue(cast(long) span.to), "status": JSONValue(span.block.status.to!string),
            "depth": JSONValue(cast(long) span.block.depth)];
        string time = "no time";
        if (span.time.known)
        {
            const duration = minus(span.time.end, span.time.start);
            auto start = shownTime(clock.valueTime(span.time.start), sinceBoot);
            item["startTime"] = start.data;
            item["durationMs"] = milliseconds(duration);
            time = start.text ~ " | " ~ decimalText(duration, 1_000_000) ~ " ms";
        }
        if (!rows.add(format!"%s | %s | %s | %s"(records, time, span.block.status, span.block.depth), item))
            break;
    }
    return rows.answer(head, data, "spans", all.length, "spans.slice(from, to) or spans.at(k) reads them");
}
