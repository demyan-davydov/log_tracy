//! The answer of an array or an object a program returned (mcp/tools/script_answer valueAnswer): its text an outline, a
//! line a value and the rows of a set under it, its data the same structure with the data of each value, written to
//! any depth within one budget of characters.
module mcp.tools.script_answer_structure;

import log_script.script_result : ScriptResult;
import log_script.script_stop : ScriptStop;
import mcp.log_texts : realText;
import mcp.tools.script_answer : AnswerShape, ClockOf, cutText;
import mcp.tools.script_answer_kinds : leafAnswer;
import mcp.tools.script_logs : ScriptLogs;
import mcp.session : ToolResult;
import std.conv : to;

// The answer of an array or an object: its text an outline, a line a leaf and the rows of a set under
// it; its data `parts`, the same structure with the data of each value
package ToolResult structureAnswer(const ScriptResult result, const ScriptLogs logs, scope ClockOf clockOf,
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
        case ScriptResult.Kind.packedArray:
        case ScriptResult.Kind.packedObject:
            assert(false, "only a field kept is packed, never what a program returns");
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
Not all is shown: return less, or keep it in a field (investigation.x = ...) and read it in parts";
    }
    return ToolResult(text, data);
}
