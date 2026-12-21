//! The texts the server gives the model (its instructions, what each tool does, the declarations of the API of programs
//! describe_script_api answers, in api/): files of `engine/source/mcp/texts/` built into the program, to be read and
//! edited as text; a `{{name}}` in one is filled with a value of the settings
module mcp.tool_texts;

//! The text of `engine/source/mcp/texts/<name>.md` (a string import path of engine/dub.sdl), without the line end the
//! file ends with
enum string toolText(string name) = withoutLastLineEnd(import(name ~ ".md"));

//! @returns `text` with each `{{name}}` in it replaced by `values[name]`. Every name of the text has a value and every
//! value a place: a text and its call that drifted apart are a mistake of the program
string filled(string text, in string[string] values) pure @safe
{
    import std.algorithm.searching : findSplit;

    string result;
    bool[string] used;
    auto rest = text;
    for (auto open = rest.findSplit("{{"); open; open = rest.findSplit("{{"))
    {
        auto close = open[2].findSplit("}}");
        assert(close, "no }} after {{ in a text of the server: " ~ open[2]);
        const name = close[0];
        auto value = name in values;
        assert(value, "no value for {{" ~ name ~ "}} in a text of the server");
        result ~= open[0] ~ *value;
        used[name] = true;
        rest = close[2];
    }
    foreach (name, _; values)
        assert(name in used, "a value for {{" ~ name ~ "}} the text has no place for");
    return result ~ rest;
}

private string withoutLastLineEnd(string text) pure @safe
{
    return text.length && text[$ - 1] == '\n' ? text[0 .. $ - 1] : text;
}

@("filled: each {{name}} replaced by its value, as many times as it is there; the rest as it is")
unittest
{
    assert(filled("for {{time}} at most, {{rows}} rows; {{time}} again {x}", ["time": "30 s", "rows": "1000"])
        == "for 30 s at most, 1000 rows; 30 s again {x}");
    assert(filled("nothing to fill", null) == "nothing to fill");
}

@("filled: a name without a value, or a value without a place, is a mistake")
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    assertThrown!AssertError(filled("for {{time}}", null));
    assertThrown!AssertError(filled("for {{time}}", ["time": "1 s", "rows": "1"]));
    assertThrown!AssertError(filled("for {{time", ["time": "1 s"]));
}

@("toolText: a text of the server as its file holds it, without the line end of the file")
unittest
{
    import std.algorithm.searching : canFind, startsWith;

    assert(toolText!"remove_finding".length && toolText!"remove_finding"[$ - 1] != '\n');
    assert(toolText!"instructions".startsWith("Log Tracy reads log files"));
    assert(toolText!"api/RecordSet".canFind("{{tableRows}}"));
}
