//! The search queries the user pinned for a kind of logs: kept by the key the layouts of the columns are kept by
//! (column_layout.layoutKey), so the logs that share a layout share them. The operations on them and how the
//! settings keep them in JSON.
module ui.pinned_searches;

import log_core.search_filter : SearchChip;
import std.algorithm : canFind, filter, map;
import std.array : array;
import std.json : JSONType, JSONValue, parseJSON;
import ui.search_chips : queriesFromJson, queriesToJson;

//! The queries pinned, by layoutKey, those of a key in the order they were pinned
alias PinnedSearches = SearchChip[][][string];

//! @returns a copy that shares no query with `pinned`
PinnedSearches copyOf(const PinnedSearches pinned)
{
    PinnedSearches copy;
    foreach (key, queries; pinned)
        copy[key] = queries.map!(q => q.dup).array;
    return copy;
}

//! @returns the queries pinned for the logs of `key`, null if there are none
const(SearchChip[])[] pinnedFor(const PinnedSearches pinned, string key)
{
    const queries = key in pinned;
    return queries is null ? null : *queries;
}

//! @returns `pinned` with `query` after the others of `key`; an empty query and one already there change nothing
PinnedSearches withPinned(const PinnedSearches pinned, string key, const(SearchChip)[] query)
{
    auto result = copyOf(pinned);
    if (query.length && !pinned.pinnedFor(key).canFind(query))
        result[key] ~= query.dup;
    return result;
}

//! @returns `pinned` without `query` for the logs of `key`; a query not there changes nothing
PinnedSearches withoutPinned(const PinnedSearches pinned, string key, const(SearchChip)[] query)
{
    auto result = copyOf(pinned);
    auto left = result.get(key, null).filter!(q => q != query).array;
    if (left.length)
        result[key] = left;
    else
        result.remove(key);
    return result;
}

//! The pinned queries as settings.json has them: {layoutKey: [[chips]]}
JSONValue pinnedSearchesToJson(const PinnedSearches pinned)
{
    JSONValue json = parseJSON("{}");
    foreach (key, queries; pinned)
        json.object[key] = queriesToJson(queries);
    return json;
}

//! @brief Reads what pinnedSearchesToJson wrote. A query that can't be read is skipped; a key no format has now is
//!   kept: the logs of it may come again
PinnedSearches pinnedSearchesFromJson(const JSONValue json)
{
    PinnedSearches pinned;
    if (json.type != JSONType.object)
        return pinned;
    foreach (key, list; json.object)
        if (auto queries = queriesFromJson(list))
            pinned[key] = queries;
    return pinned;
}

version (unittest)
{
    import log_core.search_filter : ChipKind;

    private enum error = [SearchChip("error")];
    private enum timeout = [SearchChip("time(out|d)", ChipKind.regex, false), SearchChip("net", ChipKind.text, true, true)];
}

@("withPinned: a query goes after the others of its key, once; other keys and what was given stay")
unittest
{
    const PinnedSearches none;
    const one = withPinned(none, "dlt", error);
    const two = withPinned(one, "dlt", timeout);
    assert(two.pinnedFor("dlt") == [error, timeout]);
    assert(withPinned(two, "dlt", error).pinnedFor("dlt") == [error, timeout], "its place stays");
    assert(two.pinnedFor("logcat").length == 0);
    assert(one.pinnedFor("dlt") == [error] && none.length == 0, "what was given isn't changed");
    assert(withPinned(one, "dlt", null).pinnedFor("dlt") == [error], "an empty query is none");
}

@("withoutPinned: the query goes from its key only; the last one takes the key with it")
unittest
{
    PinnedSearches pinned = ["dlt": [error, timeout], "logcat": [error]];
    auto less = withoutPinned(pinned, "dlt", error);
    assert(less.pinnedFor("dlt") == [timeout] && less.pinnedFor("logcat") == [error]);
    assert(pinned["dlt"].length == 2, "what was given isn't changed");
    assert("dlt" !in withoutPinned(less, "dlt", timeout));
    assert(withoutPinned(less, "text", error).pinnedFor("dlt") == [timeout]);
}

@("pinnedSearchesFromJson: reads what was written; what is no query or no list is skipped, an unknown key is kept")
unittest
{
    PinnedSearches pinned = ["dlt": [error, timeout], "custom-text {time}[{}": [error]];
    assert(pinnedSearchesFromJson(pinnedSearchesToJson(pinned)) == pinned);

    const read = pinnedSearchesFromJson(parseJSON(`{"gone": [5, [{"text": 1}], [],
        [{"text": "error", "isRegex": false, "matchCase": true}]], "dlt": 7, "text": []}`));
    assert(read == cast(const) ["gone": [error]]);
    assert(pinnedSearchesFromJson(parseJSON("[1]")).length == 0);
}
