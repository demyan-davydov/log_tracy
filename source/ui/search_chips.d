//! The chips of a search query as the search editor of the script sends them:
//! a JSON array of {"text", "kind", "matchCase", "color", "withPrevious"} (resources/pane-commands.js, `runSearch`).
//! "kind" is a name of ChipKind; the queries kept before it was there say "isRegex", a boolean, instead.
//! "withPrevious" is there only when true: the chip is joined with the one before it (AND).
//! The same form, without the colors, keeps queries in the settings: the search history of a file, the pinned ones.
//! Apart from the window so it can be tested.
module ui.search_chips;

import log_core.log_filter : LogFilter;
import log_core.search_filter : ChipKind, SearchChip;
import std.conv : to;
import std.json : JSONException, JSONType, JSONValue;

//! @brief Reads the chips of a query sent by the script.
//! @throws Exception if `json` is not an array of chips
SearchChip[] chipsFromJson(string json)
{
    import std.json : parseJSON;

    return chipsFromJson(parseJSON(json));
}

//! ditto, of parsed JSON
SearchChip[] chipsFromJson(const JSONValue json)
{
    SearchChip[] chips;
    foreach (const ref item; json.array) // throws if not an array
    {
        if (item.type != JSONType.object)
            throw new JSONException("a chip is not an object");
        const joined = ("withPrevious" in item.object) !is null && flag(item, "withPrevious");
        chips ~= SearchChip(item["text"].str, kindOf(item), !flag(item, "matchCase"), joined);
    }
    return chips;
}

//! @brief Reads a query of the script or of the settings (chipsFromJson of either)
//! @returns null if it can't be read or has no chips
SearchChip[] queryOrNone(Json)(Json json)
if (is(Json : string) || is(Json : const JSONValue))
{
    try
    {
        auto chips = chipsFromJson(json);
        return chips.length ? chips : null;
    }
    catch (Exception)
        return null;
}

//! A query the script starts: its chips and the match color of each, by its place (`LogPalette.match`, the script's
//! `matchColorClass`): what a chip finds is colored by its color, which is the chip's own, not its place in the query
struct ChipQuery
{
    SearchChip[] chips;
    uint[] colors;
}

//! @brief Reads a query the script starts: a chip without a color gets the one of its place
//! @throws Exception if `json` is not an array of chips, or a color is not a number of 0 or more
ChipQuery queryFromJson(string json)
{
    import std.json : parseJSON;

    const parsed = parseJSON(json);
    ChipQuery query;
    query.chips = chipsFromJson(parsed);
    foreach (i, const ref item; parsed.array)
    {
        const color = "color" in item.object;
        if (color is null)
            query.colors ~= cast(uint) i;
        else if (color.type == JSONType.uinteger || (color.type == JSONType.integer && color.integer >= 0))
            query.colors ~= cast(uint) color.integer;
        else
            throw new JSONException("the color of a chip is not a number of 0 or more");
    }
    return query;
}

//! The match colors of the searches of a document, each by the search it is for (its filter, by identity): a new query is told
//! at once, while the matches shown are still those of the search that runs (`Document.searchFilter`) until the new one starts, or
//! for good when the new one is dropped. So the colors of the search that runs are kept beside those of the latest query.
struct SearchColors
{
    private const(LogFilter!wchar)[] _filters;
    private uint[][] _colors;

    //! @brief The colors of the query that made `filter`; `running` is the search the document runs now: its colors stay, the
    //! colors of any other search go
    void told(const LogFilter!wchar filter, uint[] colors, const LogFilter!wchar running)
    {
        const(LogFilter!wchar)[] filters;
        uint[][] kept;
        foreach (i, f; _filters)
            if (f is running && running !is filter)
            {
                filters ~= f;
                kept ~= _colors[i];
            }
        _filters = filters ~ filter;
        _colors = kept ~ colors;
    }

    //! @brief The colors of the chips of the search `filter`, by the place of a chip; null if not told (a chip takes the color of
    //! its place)
    const(uint)[] of(const LogFilter!wchar filter) const
    {
        foreach (i, f; _filters)
            if (f is filter)
                return _colors[i];
        return null;
    }
}

//! @brief The chips of a query in the form the script sends them
JSONValue chipsToJson(const(SearchChip)[] chips)
{
    JSONValue[] items;
    foreach (const ref chip; chips)
    {
        auto item = JSONValue(["text": JSONValue(chip.text), "kind": JSONValue(chip.kind.to!string),
            "matchCase": JSONValue(!chip.ignoreCase)]);
        if (chip.withPrevious)
            item["withPrevious"] = true;
        items ~= item;
    }
    return JSONValue(items);
}

// The kind of a chip, by its name or, in a query kept by an older version, by "isRegex"
private ChipKind kindOf(const ref JSONValue chip)
{
    import std.traits : EnumMembers;

    if ("kind" !in chip.object)
        return flag(chip, "isRegex") ? ChipKind.regex : ChipKind.text;
    const name = chip["kind"].str; // throws if not a string
    foreach (kind; EnumMembers!ChipKind)
        if (name == kind.to!string)
            return kind;
    throw new JSONException("no such kind of a chip");
}

//! @brief The places in `text`, the text of a like chip, of the values that may be others in a message like it:
//! a JSON array of {"from", "to"} in UTF-16 units, as the script marks them (resources/platform.js, `markRanges`)
JSONValue likeValuesToJson(string text)
{
    import utils.like_text : forEachValue;
    import utils.utf : utf16Of;

    JSONValue[] places;
    forEachValue(utf16Of(text), (size_t start, size_t end) @trusted {
        places ~= JSONValue(["from": start, "to": end]);
        return true;
    });
    return JSONValue(places);
}

//! @brief Queries as the settings and the script have them: [[chips]]
JSONValue queriesToJson(const(SearchChip[])[] queries)
{
    JSONValue[] items;
    foreach (query; queries)
        items ~= chipsToJson(query);
    return JSONValue(items);
}

//! @brief Reads what queriesToJson wrote: a query that can't be read, or an empty one, is skipped
//! @returns null if there are none: no array, an empty one, or none of it can be read
SearchChip[][] queriesFromJson(const JSONValue json)
{
    if (json.type != JSONType.array)
        return null;
    SearchChip[][] queries;
    foreach (const ref item; json.array)
        if (auto query = queryOrNone(item))
            queries ~= query;
    return queries;
}

private bool flag(const ref JSONValue chip, string name)
{
    return chip[name].boolean; // throws if missing or not a boolean
}

@("chipsFromJson: the chips in their order, with their type and case")
unittest
{
    const chips = chipsFromJson(`[{"text": "a|b", "kind": "text", "matchCase": false},
        {"text": "time(out|d)", "kind": "regex", "matchCase": true}, {"text": " ", "kind": "text", "matchCase": true}]`);
    assert(chips == [SearchChip("a|b", ChipKind.text, true), SearchChip("time(out|d)", ChipKind.regex, false), SearchChip(" ")]);
    assert(chipsFromJson(`[]`).length == 0);
}

@("queryOrNone: the chips; none of what is no JSON or no query")
unittest
{
    assert(queryOrNone(`[{"text": "a", "isRegex": false, "matchCase": true}]`) == [SearchChip("a")]);
    foreach (bad; [`[`, ``, `[]`, `{"text": "a"}`, `[{"text": 1}]`])
        assert(queryOrNone(bad) is null, bad);
}

@("chipsFromJson: anything but an array of chips is refused")
unittest
{
    import std.exception : assertThrown;

    assertThrown(chipsFromJson(`{"text": "a"}`), "not an array");
    assertThrown(chipsFromJson(`[{"kind": "text", "matchCase": true}]`), "no text");
    assertThrown(chipsFromJson(`[{"text": 1, "kind": "text", "matchCase": true}]`), "a text that isn't a string");
    assertThrown(chipsFromJson(`[{"text": "a", "kind": 1, "matchCase": true}]`), "a kind that isn't a name");
    assertThrown(chipsFromJson(`[{"text": "a", "kind": "text", "ignoreCase": true}]`), "no matchCase");
    assertThrown(chipsFromJson(`[{"text": "a", "kind": "glob", "matchCase": true}]`), "no such kind");
    assertThrown(chipsFromJson(`[{"text": "a", "isRegex": "yes", "matchCase": true}]`), "an old flag that isn't a boolean");
    assertThrown(chipsFromJson(`[`), "not JSON");
}

@("chipsFromJson: a query kept by an older version says isRegex, no kind")
unittest
{
    assert(chipsFromJson(`[{"text": "a", "isRegex": false, "matchCase": false}, {"text": "b", "isRegex": true, "matchCase": true}]`)
        == [SearchChip("a", ChipKind.text, true), SearchChip("b", ChipKind.regex, false)]);
}

@("likeValuesToJson: the places of the values in UTF-16 units, none for a text without them")
unittest
{
    assert(likeValuesToJson("щит 😀 41 of 5").toString == `[{"from":7,"to":9},{"from":13,"to":14}]`);
    assert(likeValuesToJson("started").toString == "[]" && likeValuesToJson("").toString == "[]");
}

@("queryFromJson: each chip with its color, a chip without one with its place")
unittest
{
    const query = queryFromJson(`[{"text": "a", "kind": "text", "matchCase": false, "color": 5},
        {"text": "b", "kind": "text", "matchCase": false}, {"text": "c", "kind": "regex", "matchCase": true, "color": 2}]`);
    assert(query.chips == [SearchChip("a", ChipKind.text, true), SearchChip("b", ChipKind.text, true), SearchChip("c", ChipKind.regex, false)]);
    assert(query.colors == [5, 1, 2]);
}

@("queryFromJson: a color that is not a number of 0 or more is refused")
unittest
{
    import std.exception : assertThrown;

    assertThrown(queryFromJson(`[{"text": "a", "kind": "text", "matchCase": false, "color": "red"}]`));
    assertThrown(queryFromJson(`[{"text": "a", "kind": "text", "matchCase": false, "color": -1}]`));
    assertThrown(queryFromJson(`[{"text": "a", "kind": "text", "matchCase": false, "color": 1.5}]`));
}

@("SearchColors: the colors of the search that runs stay beside those of the latest query, others go")
unittest
{
    import log_core.search_filter : SearchFilter;

    auto s0 = SearchFilter.fromChips([SearchChip("a"), SearchChip("b")]);
    auto s1 = SearchFilter.fromChips([SearchChip("b")]);
    auto s2 = SearchFilter.fromChips([SearchChip("c")]);
    SearchColors colors;
    assert(colors.of(s0) is null, "none told");
    colors.told(s0, [0, 1], null);
    assert(colors.of(s0) == [0, 1]);
    colors.told(s1, [1], s0); // s0 still runs: its matches keep their colors
    assert(colors.of(s0) == [0, 1] && colors.of(s1) == [1]);
    colors.told(s2, [2], s0); // s1 never started
    assert(colors.of(s0) == [0, 1] && colors.of(s1) is null && colors.of(s2) == [2]);
    colors.told(null, [], s2); // the search cleared, s2 runs
    assert(colors.of(s0) is null && colors.of(s2) == [2]);
}

@("chipsToJson: a chip joined with the previous one says so, and is read back; a chip that says nothing isn't joined")
unittest
{
    import std.exception : assertThrown;

    const chips = [SearchChip("a"), SearchChip("b", ChipKind.text, false, true)];
    const json = chipsToJson(chips);
    assert(chipsFromJson(json) == chips);
    assert("withPrevious" !in json[0].object && json[1]["withPrevious"].boolean);
    assertThrown(chipsFromJson(`[{"text": "a", "kind": "text", "matchCase": false, "withPrevious": 1}]`));
}

@("chipsToJson: the form chipsFromJson reads")
unittest
{
    const chips = [SearchChip("a|b", ChipKind.text, true), SearchChip(`x\d+`, ChipKind.regex, false)];
    assert(chipsFromJson(chipsToJson(chips)) == chips);
    assert(chipsToJson(chips)[0]["text"].str == "a|b");
    assert(!chipsToJson(chips)[0]["matchCase"].boolean && chipsToJson(chips)[1]["matchCase"].boolean);
}
