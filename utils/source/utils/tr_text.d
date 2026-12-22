//! A text for the user made where it can't be translated (a lower layer, another thread): an
//! english template with its parameters, `trText("no column \"{column}\" in this log",
//! "column", id)`, translated where it is shown (ui/translations.Catalog); its english is for
//! the log and the tests. A parameter is a text of its own (a reason in a reason) or a plain
//! string put in as it is (a name, a path, the message of the OS). The template is always a
//! literal: scripts/utils/i18n-extract finds the texts by it.
module utils.tr_text;

/// A text for the user: a template with its parameters, or a plain string put in as it is.
struct TrText
{
    string text; /// the template ("Can't load the filter: {reason}"), or the plain string
    bool plain; /// put in as it is: no template, not translated
    immutable(string)[] names; /// of the parameters
    immutable(TrText)[] values; /// of the parameters, by their names: immutable, so a text is copied
                                /// as it is, also a const one (an event, a view)

    /// Whether there is no text (no error)
    bool empty() const scope pure nothrow @nogc @safe => text.length == 0;

    /// The text as an immutable one, to be a parameter of another
    immutable(TrText) frozen() const pure nothrow @safe => immutable TrText(text, plain, names, values);
}

/// A plain string, put in as it is: a name, a path, a message of the OS.
TrText plainText(string text) pure nothrow @safe
{
    return TrText(text, true);
}

/// The template `text` with its parameters `args`: name, value, name, value...; a value is a
/// TrText (translated as well), a string (plain) or a number.
TrText trText(Args...)(string text, Args args)
{
    import std.conv : to;

    static assert(Args.length % 2 == 0, "trText: parameters go as name, value");
    TrText t = TrText(text);
    static foreach (i; 0 .. Args.length / 2)
    {{
        static assert(is(Args[2 * i] : string), "trText: the name of a parameter is a string");
        alias Value = Args[2 * i + 1];
        t.names ~= args[2 * i];
        static if (is(Value : const TrText))
            t.values ~= args[2 * i + 1].frozen;
        else static if (is(Value : string))
            t.values ~= plainText(args[2 * i + 1]).frozen;
        else
            t.values ~= plainText(args[2 * i + 1].to!string).frozen;
    }}
    return t;
}

/// `t` put together by `translate` (the translation of a template): its parameters put in
/// ({name}), a text of a parameter put together the same way, a plain one as it is.
string render(const TrText t, scope string delegate(string) @safe translate) @safe
{
    import std.array : appender;
    import std.ascii : isAlphaNum;

    if (t.plain)
        return t.text;
    const translated = translate(t.text);
    auto result = appender!string;
    size_t i;
    while (i < translated.length)
    {
        if (translated[i] == '{')
        {
            size_t j = i + 1;
            while (j < translated.length && (isAlphaNum(translated[j]) || translated[j] == '_'))
                j++;
            if (j > i + 1 && j < translated.length && translated[j] == '}')
            {
                const name = translated[i + 1 .. j];
                bool found;
                foreach (k, n; t.names)
                    if (n == name)
                    {
                        result.put(render(t.values[k], translate));
                        found = true;
                        break;
                    }
                if (!found)
                    result.put(translated[i .. j + 1]);
                i = j + 1;
                continue;
            }
        }
        result.put(translated[i]);
        i++;
    }
    return result[];
}

/// `t` in english.
string english(const TrText t) @safe
{
    return render(t, (string text) => text);
}

version (unittest)
{
    /// `t` in english, each of its templates between «»: a test sees the text went through what
    /// was given to translate it
    string marked(const TrText t) @safe => render(t, (string s) => "«" ~ s ~ "»");
}

/// What puts a text for the user in the language of the interface (AppSession.textForUser),
/// given to what makes text of its own (the JSON of a view, of the filter panel)
alias TextForUser = string delegate(const TrText) @safe;

/// `t` put by `text`; in english if there is none
string say(scope TextForUser text, const TrText t) @safe
{
    return text is null ? english(t) : text(t);
}

/// An exception that carries a text for the user; its message is the english of the text.
class TrTextException : Exception
{
    TrText text;

    this(TrText text, string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(english(text), file, line);
        this.text = text;
    }
}

/// The text of `e` for the user: that of a TrTextException, the message of another one
/// (of the OS, of a library) as a plain string.
TrText trTextOf(const Throwable e) @safe
{
    if (auto ours = cast(const TrTextException) e)
        return ours.text;
    return plainText(e.msg.idup);
}

@("trText: a template with no parameters is its english")
unittest
{
    assert(english(trText("the file is no longer available")) == "the file is no longer available");
    assert(!trText("x").plain && plainText("x").plain);
    assert(TrText.init.empty && !trText("x").empty);
}

@("trText: parameters by name, of any order, numbers and strings plain")
unittest
{
    const t = trText("{a} of {b}, {c}", "b", 2, "a", "one", "c", 3.5);
    assert(english(t) == "one of 2, 3.5");
    assert(t.values[0].plain && t.values[1].plain);
}

@("trText: a parameter that is a text of its own, put together the same way")
unittest
{
    const inner = trText("no column \"{column}\" in this log", "column", "ecu");
    const t = trText("Can't load the filter: {reason}", "reason", inner);
    assert(english(t) == "Can't load the filter: no column \"ecu\" in this log");
}

@("render: the templates translated, plain parameters as they are, an unknown parameter as written")
unittest
{
    string russian(string text) @safe
    {
        switch (text)
        {
        case "reason: {reason}, file {file} {missing}": return "причина: {reason}, файл {file} {missing}";
        case "gone": return "нет";
        case "a.dlt": return "не переводится";
        default: return text;
        }
    }

    const t = trText("reason: {reason}, file {file} {missing}", "reason", trText("gone"), "file", "a.dlt");
    assert(render(t, &russian) == "причина: нет, файл a.dlt {missing}");
}

@("render: a parameter in the translation only once, or twice, or not at all")
unittest
{
    string twice(string text) @safe => text == "{a}" ? "{a}{a}" : text;
    assert(render(trText("{a}", "a", "x"), &twice) == "xx");
    string without(string text) @safe => text == "{a} b" ? "b only" : text;
    assert(render(trText("{a} b", "a", "x"), &without) == "b only");
}

@("TrTextException: the message is the english, the text is kept")
unittest
{
    auto e = new TrTextException(trText("no column \"{column}\" in this log", "column", "ecu"));
    assert(e.msg == "no column \"ecu\" in this log");
    assert(trTextOf(e).text == "no column \"{column}\" in this log");
}

@("trTextOf: the message of another exception is a plain string")
unittest
{
    const t = trTextOf(new Exception("Permission denied"));
    assert(t.plain && t.text == "Permission denied");
}
