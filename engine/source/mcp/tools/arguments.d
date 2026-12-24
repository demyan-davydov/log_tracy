//! Arguments: the arguments of a tool call read by name and type, a path resolved
//! (resolvePath), each mistake a ToolError that tells the model what to send instead. The
//! JSON Schema of a tool says the same to the model before the call; this checks it after,
//! so a tool never runs on a wrong argument.
module mcp.tools.arguments;

import mcp.tool_error : ToolError;
import std.json : JSONValue;

//! @brief The arguments of one call (an object), read by name.
struct Arguments
{
    private const(JSONValue) _json;

    //! @param json - the arguments object of the call
    //! @param known - the names the tool takes
    //! @throws ToolError for an argument it doesn't take, naming those it does
    this(const JSONValue json, const(string)[] known)
    {
        import std.algorithm.searching : canFind;
        import std.format : format;

        _json = json;
        foreach (name, _; json.object)
            if (!known.canFind(name))
                throw new ToolError(known.length ? format!`unknown argument "%s"; this tool takes: %-(%s, %)`(name, known)
                    : format!`unknown argument "%s"; this tool takes no arguments`(name));
    }

    //! @returns the arguments `json`, an object, a name the tool doesn't take no error: for a tool that tells of those
    //!   itself
    static Arguments ofAnyNames(const JSONValue json)
    {
        return Arguments(json, json.object.keys);
    }

    //! @returns true if the argument was given (and isn't null)
    bool has(string name) const
    {
        return valueOf(name) !is null;
    }

    //! @returns the text argument `name`
    //! @throws ToolError if it is missing or not a string
    string text(string name) const
    {
        const value = required(name);
        return textOf(name, *value);
    }

    //! @returns the text argument `name`, `default_` if it wasn't given
    //! @throws ToolError if it is not a string
    string text(string name, string default_) const
    {
        const value = valueOf(name);
        return value is null ? default_ : textOf(name, *value);
    }

    //! @returns the integer argument `name`, min <= value <= max
    //! @throws ToolError if it is missing, not an integer or out of the range
    long integer(string name, long min, long max) const
    {
        return integerOf(name, *required(name), min, max);
    }

    //! @returns the integer argument `name`, `default_` if it wasn't given
    //! @throws ToolError if it is not an integer or out of the range
    long integer(string name, long default_, long min, long max) const
    {
        const value = valueOf(name);
        return value is null ? default_ : integerOf(name, *value, min, max);
    }

    //! @returns the integer argument `name`, `default_` if it wasn't given, at most `most`:
    //!   asked for more, a tool gives its most and says how to go on (docs/stories/mcp.md, «Лимиты»)
    //! @throws ToolError if it is not an integer or below `min`
    long capped(string name, long default_, long min, long most) const
    {
        import std.algorithm.comparison : smaller = min;

        const value = valueOf(name);
        return value is null ? default_ : smaller(integerOf(name, *value, min, long.max), most);
    }

    //! @returns the path argument `name`, resolved (resolvePath)
    //! @param home - the home folder of the user, for a path starting with ~
    //! @throws ToolError if it is missing, not a string or can't be resolved
    string path(string name, string home) const
    {
        return resolvePath(text(name), home);
    }

    //! @returns the argument `name`, an array of strings (it may be empty)
    //! @throws ToolError if it is missing, not an array, or an item of it is not a string
    string[] strings(string name) const
    {
        import std.json : JSONType;

        const value = required(name);
        string[] result;
        if (value.type == JSONType.array)
            foreach (ref item; value.array)
            {
                if (item.type != JSONType.string)
                    break;
                result ~= item.str;
            }
        if (value.type != JSONType.array || result.length != value.array.length)
            throw new ToolError(`argument "` ~ name ~ `" must be an array of strings`);
        return result;
    }

    //! @returns the boolean argument `name`, `default_` if it wasn't given
    //! @throws ToolError if it is not a boolean
    bool flag(string name, bool default_) const
    {
        import std.json : JSONType;

        const value = valueOf(name);
        if (value is null)
            return default_;
        if (value.type != JSONType.true_ && value.type != JSONType.false_)
            throw new ToolError(`argument "` ~ name ~ `" must be true or false`);
        return value.type == JSONType.true_;
    }

    // The argument, null if it wasn't given or is null
    private const(JSONValue)* valueOf(string name) const
    {
        import std.json : JSONType;

        const value = name in _json.object;
        return value is null || value.type == JSONType.null_ ? null : value;
    }

    private const(JSONValue)* required(string name) const
    {
        const value = valueOf(name);
        if (value is null)
            throw new ToolError(`missing argument "` ~ name ~ `"`);
        return value;
    }

    private static string textOf(string name, ref const JSONValue value)
    {
        import std.json : JSONType;

        if (value.type != JSONType.string)
            throw new ToolError(`argument "` ~ name ~ `" must be a string`);
        return value.str;
    }

    //! @returns the integer `value`, of the argument `name` or an item of it, min <= it <= max; a whole number written
    //!   20.0 too
    //! @throws ToolError if it is not an integer or out of the range
    static long integerOf(string name, ref const JSONValue value, long min, long max)
    {
        import std.format : format;
        import std.json : JSONType;
        import std.math : trunc;

        long number;
        switch (value.type)
        {
        case JSONType.integer:
            number = value.integer;
            break;
        case JSONType.uinteger:
            if (value.uinteger > long.max)
                throw new ToolError(format!`argument "%s" must be from %s to %s, not %s`(name, min, max, value.uinteger));
            number = value.uinteger;
            break;
        case JSONType.float_: // a whole number written as one (20.0): some clients send them so
            const f = value.floating;
            if (f != trunc(f) || f < long.min || f >= 0x1p63)
                goto default;
            number = cast(long) f;
            break;
        default:
            throw new ToolError(`argument "` ~ name ~ `" must be an integer`);
        }
        if (number < min || number > max)
            throw new ToolError(max == long.max ? format!`argument "%s" must be %s or more, not %s`(name, min, number)
                : format!`argument "%s" must be from %s to %s, not %s`(name, min, max, number));
        return number;
    }
}

version (unittest)
{
    private string errorOf(scope void delegate() call)
    {
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }

    // The whole numbers `text` names, in order
    private long[] numbersIn(string text)
    {
        import std.algorithm.iteration : map;
        import std.array : array;
        import std.conv : to;
        import std.regex : matchAll, regex;

        return text.matchAll(regex(`-?\d+`)).map!(m => m.hit.to!long).array;
    }
}


//! @brief Resolves a path a model gave: `~` and `~/...` are the home folder; anything else
//! must be absolute (the working folder of the server means nothing to the model).
//! @param home - the home folder of the user
//! @throws ToolError naming what to send instead
string resolvePath(string path, string home)
{
    import std.path : buildNormalizedPath, isAbsolute;

    if (path.length == 0)
        throw new ToolError("the path is empty: give an absolute path");
    if (path[0] == '~' && home.length == 0)
        throw new ToolError("the home folder is unknown here: give the absolute path instead of " ~ path);
    if (path == "~")
        return home;
    if (path[0] == '~')
    {
        if (path[1] != '/' && path[1] != '\\')
            throw new ToolError("can't resolve " ~ path ~ ": only ~ (the home folder) is known; give an absolute path");
        return buildNormalizedPath(home, path[2 .. $]);
    }
    if (!isAbsolute(path))
        throw new ToolError("the path " ~ path ~ " is relative: give an absolute path (or one starting with ~/)");
    return buildNormalizedPath(path);
}

@("Arguments: texts, integers and flags by name, with their defaults")
unittest
{
    import std.json : parseJSON;

    const json = parseJSON(`{"path": "/logs/a.dlt", "limit": 20, "whole": 3.0, "reverse": true, "none": null}`);
    auto args = Arguments(json, ["path", "limit", "whole", "reverse", "none", "other"]);
    assert(args.has("path") && !args.has("other") && !args.has("none"));
    assert(args.text("path") == "/logs/a.dlt" && args.text("other", "x") == "x" && args.text("none", "y") == "y");
    assert(args.integer("limit", 1, 100) == 20 && args.integer("other", 50, 1, 500) == 50);
    assert(args.integer("whole", 0, 10) == 3); // a whole number written as a float
    assert(args.flag("reverse", false) && !args.flag("other", false));
    assert(args.capped("limit", 50, 1, 10) == 10 && args.capped("limit", 50, 1, 500) == 20);
    assert(args.capped("other", 50, 1, 500) == 50);
}

@("Arguments: an array of strings by name, an empty one too")
unittest
{
    import std.json : parseJSON;

    auto args = Arguments(parseJSON(`{"names": ["Log", "RecordSet"], "none": []}`), ["names", "none"]);
    assert(args.strings("names") == ["Log", "RecordSet"] && args.strings("none").length == 0);
}

@("Arguments: an array of strings missing, not an array or with an item not a string says what to send")
unittest
{
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto args = Arguments(parseJSON(`{"one": "Log", "mixed": ["Log", 3]}`), ["one", "mixed", "names"]);
    const missing = errorOf(() { args.strings("names"); });
    assert(missing.canFind(`"names"`) && missing.canFind("missing"), missing);
    foreach (name; ["one", "mixed"])
    {
        const why = errorOf(() { args.strings(name); });
        assert(why.canFind(`"` ~ name ~ `"`) && why.canFind("array of strings"), why);
    }
}

@("Arguments: each mistake says what to send")
unittest
{
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    const json = parseJSON(`{"path": 5, "limit": 900, "start": -1, "half": 1.5, "reverse": "yes", "big": 1e30}`);
    auto args = Arguments(json, ["path", "limit", "start", "half", "reverse", "big", "log"]);
    // Each names its argument, then what is wrong with it: the kind, or the limits and the value
    void says(scope void delegate() call, string name, string[] words, long[] numbers = null)
    {
        const why = errorOf(call);
        assert(why.canFind(`"` ~ name ~ `"`), why);
        foreach (word; words)
            assert(why.canFind(word), word ~ " in: " ~ why);
        assert(numbersIn(why) == numbers, why);
    }

    says(() { args.text("log"); }, "log", ["missing"]);
    says(() { args.text("path"); }, "path", ["a string"]);
    says(() { args.integer("limit", 1, 500); }, "limit", [], [1, 500, 900]);
    says(() { args.integer("start", 0, long.max); }, "start", [], [0, -1]);
    says(() { args.capped("start", 0, 0, 10); }, "start", [], [0, -1]); // the most is no limit of a capped one
    says(() { args.integer("half", 0, 10); }, "half", ["an integer"]);
    says(() { args.integer("big", 0, 10); }, "big", ["an integer"]);
    says(() { args.flag("reverse", false); }, "reverse", ["true", "false"]);

    const unknown = parseJSON(`{"path": "a", "lmit": 3}`);
    const why = errorOf(() { Arguments(unknown, ["path", "limit"]); });
    assert(why.canFind("unknown") && why.canFind(`"lmit"`) && why.canFind("path") && why.canFind("limit"), why);
    const none = errorOf(() { Arguments(parseJSON(`{"log": 3}`), []); });
    assert(none.canFind("unknown") && none.canFind(`"log"`) && none.canFind("no arguments"), none);
}

@("resolvePath: the home folder for ~, absolute paths as they are, the rest refused")
unittest
{
    import std.algorithm.searching : canFind;
    import std.exception : collectException;
    import std.path : buildNormalizedPath, buildPath;

    version (Windows)
        enum root = `C:\logs`;
    else
        enum root = "/logs";
    assert(resolvePath(buildPath(root, "a.dlt"), "/home/u") == buildPath(root, "a.dlt"));
    assert(resolvePath("~", "/home/u") == "/home/u");
    // Normalized: on Windows the separators of the home folder become \ too
    assert(resolvePath("~/logs/a.dlt", "/home/u") == buildNormalizedPath("/home/u", "logs", "a.dlt"));
    assert(resolvePath(buildPath(root, "x", "..", "a.dlt"), "/home/u") == buildPath(root, "a.dlt"));
    assert(collectException!ToolError(resolvePath("logs/a.dlt", "/home/u")).msg.canFind("absolute"));
    assert(collectException!ToolError(resolvePath("~other/a.dlt", "/home/u")).msg.canFind("~other"));
    assert(collectException!ToolError(resolvePath("", "/home/u")) !is null);
    assert(collectException!ToolError(resolvePath("~/a.dlt", "")).msg.canFind("home folder"));
}
