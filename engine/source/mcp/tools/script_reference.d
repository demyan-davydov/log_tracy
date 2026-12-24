//! The reference of the API of programs (run_script) for the model, apart from the description of run_script, which
//! clients cut past a length (docs/stories/script-api.md): describe_script_api gives the TypeScript declarations of the
//! names asked, each name's text the file `engine/source/mcp/texts/api/<name>.md`. The list of names here is the one place they are named: the schema's enum and the
//! texts come from it. That the texts tell every method of the classes of log_script, and that the description of
//! run_script declares every global of a program (taken from its context) as these texts do, is held by the tests of
//! mcp/tools/run_script, which run programs ("apiReference: the text of each object names every method of its class",
//! "runScriptTool: its description declares each global of a program…"). A global or a method added without its text
//! fails them; a new class is seen only once the methods test lists it, a signature changed not at all.
module mcp.tools.script_reference;

import mcp.tool : Tool;
import mcp.tool_texts : toolText;

// A name of the API with its text: `aliases` are names that have no text of their own, found in this one (`TimeLike`
// in that of `Time`); `spellings`: the name as the description of run_script writes it otherwise (`Tab` of `tab`), in
// the enum of the schema only, for a client that checks the arguments by it
private struct ApiName
{
    string name;
    string text;
    string[] aliases;
    string[] spellings;
}

// The entry of `name`, its text the file api/<name>.md
private ApiName entry(string name)(string[] aliases = null, string[] spellings = null) // by name at a call
{
    return ApiName(name, toolText!("api/" ~ name), aliases, spellings);
}

// The global functions first, then the objects and types; the order of the list of names an unknown name is answered
// with. Names are unique without their case, as they are looked up and as files are on macOS and Windows: `tab` is the
// function and its `Tab` too, `col` the function and the `Col` of an argument
private immutable ApiName[] apiNames = [
    entry!"openLog",
    entry!"openLogById",
    entry!"tab"(aliases: ["Intervals"], spellings: ["Tab"]),
    entry!"col"(spellings: ["Col"]),
    entry!"text",
    entry!"re",
    entry!"timeWindow",
    entry!"isTimeComparable",
    entry!"investigation",
    entry!"Log",
    entry!"RecordSet"(aliases: ["changes"]), // a function until 2026-12-22, asked by that name
    entry!"Record",
    entry!"Column",
    entry!"Predicate",
    entry!"Regex",
    entry!"Table",
    entry!"Spans",
    entry!"Span",
    entry!"Windows",
    entry!"Seq",
    entry!"Time"(aliases: ["TimeLike"]),
];

//! @returns every name describe_script_api knows, aliases too, in the order of the list; not the spellings, which
//!   are only in the enum of its schema and found as the names they spell (without their case)
string[] scriptApiNames() pure @safe
{
    string[] names;
    foreach (ref entry; apiNames)
        names ~= entry.name ~ entry.aliases;
    return names;
}

//! @returns the answer of describe_script_api to `asked`: the text of each name known, in the order asked, each once
//!   (a name compared without its case and its type arguments: `seq<T>` is `Seq`), then a line naming those it doesn't
//!   know with the list of names; a {{tableRows}} in a text is `tableRows`
string apiReference(in string[] asked, size_t tableRows) pure @safe
{
    import mcp.tool_texts : filled;
    import std.algorithm.searching : canFind;
    import std.array : join;
    import std.conv : to;

    string[] texts;
    size_t[] given;
    string[] unknown;
    foreach (name; asked)
    {
        const found = entryOf(name);
        if (found == size_t.max)
            unknown ~= name;
        else if (!given.canFind(found))
        {
            given ~= found;
            const entry = apiNames[found];
            texts ~= entry.text.canFind("{{tableRows}}") ? filled(entry.text, ["tableRows": tableRows.to!string])
                : entry.text;
        }
    }
    if (unknown.length)
        texts ~= "No such name: " ~ unknown.join(", ") ~ ". The names: " ~ scriptApiNames.join(", ") ~ ".";
    return texts.join("\n\n");
}

// The place in apiNames of the entry `name` is of (its own name or an alias), without its case and its type arguments;
// size_t.max for none
private size_t entryOf(string name) pure @safe
{
    import std.algorithm.searching : findSplitBefore;
    import std.string : strip;
    import std.uni : sicmp;

    const bare = name.findSplitBefore("<")[0].strip;
    foreach (i, ref entry; apiNames)
    {
        if (sicmp(entry.name, bare) == 0)
            return i;
        foreach (alias_; entry.aliases)
            if (sicmp(alias_, bare) == 0)
                return i;
    }
    return size_t.max;
}

//! @returns the tool describe_script_api: the rows a table of a program may have is `tableRows`
//!   (ScriptSettings.limits)
Tool describeScriptApiTool(size_t tableRows)
{
    import mcp.tool : CallContext, ToolAnnotations, ToolResult;
    import mcp.tool_error : ToolError;
    import mcp.tools.arguments : Arguments;
    import std.array : join;
    import std.json : JSONValue, parseJSON;

    auto names = JSONValue(["type": "array"]);
    names["minItems"] = 1;
    string[] spelled = scriptApiNames;
    foreach (ref entry; apiNames)
        spelled ~= entry.spellings;
    names["items"] = JSONValue(["type": JSONValue("string"), "enum": JSONValue(spelled)]);
    names["description"] = "The functions and objects to describe";
    auto schema = parseJSON(`{"type": "object", "required": ["names"]}`);
    schema["properties"] = JSONValue(["names": names]);
    // Only a text: a client given data shows the model the data alone (mcp/tool, notedResult), and there are no data
    Tool describe = {
        name: "describe_script_api", title: "Describe the API of programs",
        description: toolText!"describe_script_api",
        inputSchema: schema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) {
            const args = Arguments(arguments, ["names"]);
            const asked = args.has("names") ? args.strings("names") : null;
            if (!asked.length)
                throw new ToolError(`give "names", the functions and objects a program calls: `
                    ~ scriptApiNames.join(", "));
            return ToolResult(apiReference(asked, tableRows));
        },
    };
    return describe;
}

@("scriptApiNames: each name once, without its case, every one with a text")
unittest
{
    import std.algorithm.searching : canFind;
    import std.uni : toLower;

    string[] seen;
    foreach (name; scriptApiNames)
    {
        assert(!seen.canFind(name.toLower), name);
        seen ~= name.toLower;
        assert(!apiReference([name], 1000).canFind("No such name"), name);
    }
    foreach (ref entry; apiNames)
        assert(entry.text.length, entry.name);
}

@("apiReference: a name without its case or its type arguments; the texts in the order asked, each once")
unittest
{
    import mcp.tool_texts : filled;
    import std.algorithm.searching : canFind, count, countUntil, startsWith;

    const answer = apiReference(["recordset", "SEQ<T>", "RecordSet", "Tab", "tab", "timelike"], 1000);
    const set = filled(toolText!"api/RecordSet", ["tableRows": "1000"]);
    assert(answer.startsWith(set), answer);
    assert(answer.countUntil(set) < answer.countUntil(toolText!"api/Seq"), answer);
    assert(answer.count(set) == 1 && answer.count(toolText!"api/tab") == 1, answer);
    assert(answer.canFind(toolText!"api/Time") && !answer.canFind("No such name"), answer);
}

@("apiReference: names it doesn't know are named with the list of names; those it knows are given")
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.array : join;

    const none = apiReference(["help", "Foo"], 1000);
    assert(none.startsWith("No such name: help, Foo.") && none.canFind(scriptApiNames.join(", ")), none);
    const mixed = apiReference(["Span", "Foo"], 1000);
    assert(mixed.startsWith(toolText!"api/Span") && mixed.canFind("\n\nNo such name: Foo."), mixed);
}

@("apiReference: the texts say the rows a table may have, as the limits are")
unittest
{
    import std.algorithm.searching : canFind, count;

    // A number no text has of its own: written wherever a text says the rows of a table, and nowhere else
    const answer = apiReference(["RecordSet", "Spans"], 4321);
    const places = (toolText!"api/RecordSet" ~ toolText!"api/Spans").count("{{tableRows}}");
    assert(places > 0 && answer.count("4321") == places && !answer.canFind("1000") && !answer.canFind("{{"), answer);
}

@("describe_script_api: a text only, no data; names required, an empty list refused with the names")
unittest
{
    import mcp.tool : CallContext;
    import mcp.tool_error : ToolError;
    import std.algorithm.searching : canFind;
    import std.exception : collectException;
    import std.json : JSONValue, parseJSON;

    const describe = describeScriptApiTool(1000);
    assert(describe.name == "describe_script_api");
    assert(describe.annotations.readOnly && describe.annotations.idempotent && describe.outputSchema.isNull);
    assert(describe.inputSchema["required"].array == [JSONValue("names")]);
    // The enum has the names as the description of run_script writes them too: a client may check it before the call
    const spelled = describe.inputSchema["properties"]["names"]["items"]["enum"].array;
    foreach (name; scriptApiNames ~ ["Tab", "Col"])
        assert(spelled.canFind(JSONValue(name)), name);
    const result = describe.run(parseJSON(`{"names": ["Log"]}`), CallContext.init);
    assert(!result.isError && result.text == toolText!"api/Log" && result.structured.isNull, result.text);
    foreach (call; [`{}`, `{"names": []}`])
    {
        auto e = collectException!ToolError(describe.run(parseJSON(call), CallContext.init));
        assert(e !is null && e.msg.canFind("names") && e.msg.canFind("RecordSet"), call);
    }
}
