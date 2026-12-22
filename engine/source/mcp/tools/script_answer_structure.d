//! The answer of an array or an object a program returned (mcp/tools/script_answer valueAnswer): its text an outline, a
//! line a value and the rows of a set under it, its data the same structure with the data of each value, written to
//! any depth within one budget of characters, each value counted by the longer of the two.
module mcp.tools.script_answer_structure;

import log_script.script_result : ScriptResult;
import log_script.script_stop : ScriptStop;
import mcp.log_texts : realText;
import mcp.tools.script_answer : AnswerShape, ClockOf, cutText;
import mcp.tools.script_answer_kinds : leafAnswer;
import mcp.tools.script_logs : ScriptLogs;
import mcp.session : ToolResult;
import std.conv : to;

// The characters of an answer of `budget` the rows of its sets may take: the rest is for the sets after them, told by
// their count, first and last records
private size_t rowsBudget(size_t budget) pure nothrow @safe @nogc
{
    return budget - budget / 4;
}

// Fewer characters of a text say nothing: a row of them gives way to the count of its set
private enum size_t leastChars = 20;

// The answer of an array or an object: its text an outline, a line a leaf and the rows of a set under
// it; its data `parts`, the same structure with the data of each value
package ToolResult structureAnswer(const ScriptResult result, const ScriptLogs logs, scope ClockOf clockOf,
    in AnswerShape shape, ScriptStop stop)
{
    import mcp.call_size : characters, jsonCharacters;
    import mcp.session : addNote;
    import std.algorithm.comparison : max;
    import std.algorithm.searching : count;
    import std.array : replace;
    import std.format : format;
    import std.string : representation;
    import std.json : JSONType, JSONValue;

    size_t used; // characters written: of each value those of its text, indentation included, or of its JSON, the more
    bool any; // a value is written: the first is whatever its size
    bool full; // the next value did not fit: nothing is written after it
    bool cut; // some are summaries or left out
    ToolResult failed;

    static bool container(const ScriptResult node)
    {
        return node.kind == ScriptResult.Kind.array || node.kind == ScriptResult.Kind.object;
    }

    static bool isEmpty(const JSONValue list)
    {
        return list.type == JSONType.object ? list.object.length == 0 : list.array.length == 0;
    }

    // `chars`: the most characters of a text of a row or a record, if fewer than the shape takes; 0: no rows either
    bool leaf(const ScriptResult node, out string text, out JSONValue data, size_t chars = size_t.max)
    {
        import log_algebra.table : NoValue;
        import log_algebra.value : Moment, Number, Real, Scalar;
        import std.sumtype : match;
        import utils.iso_time : isoUtcText;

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
        case ScriptResult.Kind.log:
            import mcp.tools.script_answer : logItem;

            logItem(node.log, logs, text, data);
            break;
        case ScriptResult.Kind.value:
            // Numbers and null are written as they are; a time as its text, as in a table and as a program reads it
            // (t.slice(11, 23)): an object {utc, ms} here had models write t.utc, which a time has not
            // (docs/experiments/2026-12-22-record-number.md). The others as they are answered alone
            const plain = node.value.value.match!((const Scalar s) => s.match!((const Number n) {
                    data = JSONValue(n.value);
                    text = n.value.to!string;
                    return true;
                }, (const Real r) {
                    data = JSONValue(r.value);
                    text = realText(r.value);
                    return true;
                }, (const Moment m) {
                    text = isoUtcText(m.ns);
                    data = JSONValue(text);
                    return true;
                }, (const NoValue _) {
                    data = JSONValue(null);
                    text = "null";
                    return true;
                }, _ => false), _ => false);
            if (plain)
                break;
            AnswerShape left = shape;
            const forRows = rowsBudget(shape.budget);
            left.budget = chars > 0 && used < forRows ? forRows - used : 0;
            if (chars < left.maxChars)
            {
                left.maxChars = chars;
                cut = true;
            }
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
        case ScriptResult.Kind.packedArray:
        case ScriptResult.Kind.packedObject:
            assert(false, "only a field kept is packed, never what a program returns");
        }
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
        size_t written;
        foreach (i, ref item; node.items)
        {
            if (full)
                break;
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
            const headText = 2 * depth + characters(head) + 1;
            const headJson = (object ? jsonCharacters(JSONValue(name)) + 1 : 0) + 1; // the name, a colon, a comma
            string below;
            JSONValue value;
            if (container(item))
            {
                const before = used;
                used += max(headText, headJson + 2); // and its brackets
                full = any && used > shape.budget;
                if (!full && !write(item, depth + 1, below, value))
                    return false;
                // None of its items fits: left out whole, an empty list would say there are none
                if (full && (value.type == JSONType.null_ || (item.items.length && isEmpty(value))))
                {
                    used = before;
                    break;
                }
                any = true;
            }
            else
            {
                // The rows of a set are indented here; by bytes: a string of the program may not be UTF-8
                size_t sizeOf() => max(headText + characters(below) + 1 + 2 * (depth + 1) * below.representation.count('\n'),
                    headJson + jsonCharacters(value));

                if (!leaf(item, below, value))
                    return false;
                size_t size = sizeOf();
                // Its first row, or a record, is written whatever its length: one that takes the room kept for what
                // goes after it (all but some of it, for the head of the value) has its texts cut shorter
                const most = used < rowsBudget(shape.budget) ? shape.budget - shape.budget / 8 : shape.budget;
                for (size_t chars = shape.maxChars; chars > 0 && used + size > most
                    && item.kind == ScriptResult.Kind.value; size = sizeOf())
                {
                    chars = chars < 4 * leastChars ? 0 : chars / 4;
                    if (!leaf(item, below, value, chars))
                        return false;
                }
                full = any && used + size > shape.budget;
                if (full)
                    break;
                used += size;
                any = true;
            }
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
            ++written;
        }
        if (written < node.items.length)
        {
            text ~= format!"%s… %,d more not shown"(written ? "\n" : "", node.items.length - written);
            cut = true;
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
        data["truncated"] = true;
    auto answer = ToolResult(text, data);
    if (cut)
        addNote(answer, "Not all is shown: return less, or keep it in a field (investigation.x = ...) and read it in parts");
    return answer;
}
