//! The size of a call of a tool as the model sees it, in characters (docs/stories/mcp.md, «Время и токены
//! расследования»): what it wrote (the arguments, as JSON) and what it reads (the texts of the content of the result).
//! The window turns the characters into an estimate of tokens; the server knows no tokenizer of a model.
module mcp.call_size;

import std.json : JSONValue;

//! @returns the characters of `arguments` as JSON, as the model wrote them (escapes and quotes counted: the model
//!   wrote them too); 0 for none
size_t argumentCharacters(const JSONValue arguments)
{
    import std.json : JSONType;

    return arguments.type == JSONType.null_ ? 0 : jsonCharacters(arguments);
}

//! @returns the characters of `value` written as JSON, null too: what a client that gives the model the data of an
//!   answer (structuredContent; Claude Code) shows of it
size_t jsonCharacters(const JSONValue value)
{
    return characters(value.toString);
}

//! @returns the characters of the texts of the content of `result` (of tools/call), what the model reads; 0 for a
//!   result of no content (the server failed: null). Not structuredContent: a client gives the model the text, and
//!   our tools write the same data into both
size_t resultCharacters(const JSONValue result)
{
    import std.json : JSONType;

    if (result.type != JSONType.object)
        return 0;
    const content = "content" in result.object;
    if (content is null || content.type != JSONType.array)
        return 0;
    size_t count;
    foreach (item; content.array)
        if (item.type == JSONType.object)
            if (const text = "text" in item.object)
                if (text.type == JSONType.string)
                    count += characters(text.str);
    return count;
}

//! @returns the characters of `text`: its bytes that start one in UTF-8. Not decoded, so a text not UTF-8 is counted
//!   too (a byte that is no character as one), never refused: the observer of a call that counts it must not throw
size_t characters(const(char)[] text) pure nothrow @nogc
{
    size_t count;
    foreach (c; text)
        if ((c & 0xC0) != 0x80)
            ++count;
    return count;
}

@("argumentCharacters: the characters of the arguments as JSON, a character of Cyrillic one; none: 0")
unittest
{
    import std.json : parseJSON;

    assert(argumentCharacters(parseJSON(`{"log":3}`)) == `{"log":3}`.length);
    assert(argumentCharacters(parseJSON(`{"q":"жж"}`)) == `{"q":"жж"}`.length - 2, "characters, not bytes");
    assert(argumentCharacters(JSONValue(null)) == 0 && argumentCharacters(JSONValue.init) == 0);
}

@("resultCharacters: the texts of the content counted, structuredContent not; no content: 0")
unittest
{
    import std.json : parseJSON;

    const result = parseJSON(`{"content": [{"type": "text", "text": "Log 3: ж"}, {"type": "text", "text": "ok"}],
        "structuredContent": {"log": 3}, "isError": false}`);
    assert(resultCharacters(result) == "Log 3: ж".length - 1 + 2);
    assert(resultCharacters(parseJSON(`{"content": [{"type": "image", "data": "AAAA"}]}`)) == 0, "a text only");
    assert(resultCharacters(JSONValue(null)) == 0 && resultCharacters(parseJSON(`{"content": 3}`)) == 0);
}

@("resultCharacters: a text not UTF-8 is counted, not refused: a character per byte that starts one")
unittest
{
    const bad = cast(string) [cast(immutable(char)) 'a', 0xFF, 0xD0]; // a byte that is no character, a cut one
    assert(resultCharacters(JSONValue(["content": [JSONValue(["type": "text", "text": bad])]])) == 3);
}
