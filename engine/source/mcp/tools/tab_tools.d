//! list_tabs: the tabs of the user while the user shares the state of the app (docs/stories/scripts.md, the plan of
//! investigations, stage 3): each tab's log (its id, which openLogById and tab(id) of a program take), its filters,
//! markers and search in words (mcp/tools/tab_words), the records selected and anchored. Reading a tab takes nothing: a
//! program takes its log (openLogById) for its investigation. The text is for the model, in English; the data matches
//! the output schema.
module mcp.tools.tab_tools;

import mcp.log_texts : grouped, logData, logSchema, markRenumbered, summaryText;
import mcp.logs : InvestigationLogs;
import mcp.tool_texts : toolText;
import mcp.user_tabs : UserTabs, TabInfo;
import mcp.tool : Tool, ToolResult;
import std.json : JSONValue;
import utils.interval_set : Interval;

//! The most anchors of a tab list_tabs names; a program reads more (tab(id).anchored())
private enum size_t anchorsListed = 20;
private enum size_t intervalsListed = 20; // of the records selected in a tab

//! @returns the tool list_tabs over the tabs `logs` reads
Tool[] tabTools(InvestigationLogs logs)
{
    import mcp.tools.arguments : Arguments;
    import mcp.tool : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    Tool listTabs = {
        name: "list_tabs", title: "List the user's tabs",
        description: toolText!"list_tabs",
        inputSchema: parseJSON(`{"type": "object", "properties": {}}`),
        outputSchema: listSchema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) {
            import mcp.app_state : askToShare;
            import std.array : join;

            Arguments(arguments, []);
            TabInfo[] shared_;
            if (!logs.userTabs.list(shared_, intervalsListed)) // the user may stop sharing at any moment: asked once
                return ToolResult(logs.userTabs.canShare
                    ? "The user's tabs are not shared with you: if you need what the user has open, " ~ askToShare
                    : "There are no tabs of a user: Log Tracy runs without a window", JSONValue(["shared": false]));
            string[] texts;
            JSONValue[] tabs;
            foreach (ref tab; shared_)
            {
                auto one = ToolResult(tabText(tab), tabData(tab));
                markRenumbered(one, tab.info);
                logs.renumberedSaid(tab.info);
                texts ~= one.text;
                tabs ~= one.structured;
            }
            return ToolResult(texts.length ? "Tabs of the user (shared by the user):\n\n" ~ texts.join("\n\n")
                : "The user has no tabs open", JSONValue(["shared": JSONValue(true), "tabs": JSONValue(tabs)]));
        },
    };
    return [listTabs];
}

// The data of list_tabs: the tabs of the user while shared
private JSONValue listSchema()
{
    import std.json : parseJSON;

    auto schema = parseJSON(`{"type": "object", "properties": {"shared": {"type": "boolean"},
        "tabs": {"type": "array", "items": {}}}, "required": ["shared"]}`);
    auto tab = logSchema;
    tab["properties"]["active"] = JSONValue(["type": "boolean"]);
    tab["properties"]["sortedByTime"] = JSONValue(["type": "boolean"]);
    tab["properties"]["filter"] = JSONValue(["type": "string"]);
    tab["properties"]["markers"] = JSONValue(["type": "array"]);
    tab["properties"]["search"] = JSONValue(["type": "string"]);
    tab["properties"]["selected"] = parseJSON(`{"type": "array", "items": {"type": "array", "items": {"type": "integer"}}}`);
    tab["properties"]["selectedCount"] = JSONValue(["type": "integer"]);
    tab["properties"]["selectedHasMore"] = JSONValue(["type": "boolean"]);
    tab["properties"]["current"] = JSONValue(["type": "integer"]);
    tab["properties"]["anchors"] = parseJSON(`{"type": "array", "items": {"type": "integer"}}`);
    tab["properties"]["anchorCount"] = JSONValue(["type": "integer"]);
    schema["properties"]["tabs"]["items"] = tab;
    return schema;
}

// A tab of the user as the model reads it: its log, then what the user has in it
private string tabText(const ref TabInfo tab)
{
    import mcp.tools.tab_words : chipsText, markersText, rulesText;
    import std.format : format;
    import utils.interval_set : intervalsText;

    auto text = "Tab: " ~ summaryText(tab.info) ~ (tab.tab.active ? "\nShown: the tab the user looks at" : "");
    if (tab.sortedByTime)
        text ~= "\nOrder: by time (the user sorted the tab); the record numbers are those of the file";
    const filter = rulesText(tab.info.columns, tab.tab.filters);
    text ~= filter is null ? "\nFilter: none, every record shown"
        : "\nFilter (the records the tab shows; tab(id).filter() is its condition): " ~ filter;
    foreach (marker; markersText(tab.info.columns, tab.tab.filters))
        text ~= format!"\nMarker %s (%s): %s"(marker.name, marker.color, marker.conditions);
    const search = chipsText(tab.info.columns, tab.tab.search);
    if (search !is null)
        text ~= "\nSearch of the tab (what it highlights): " ~ search;
    const selection = tab.tab.selection;
    if (selection.hasMore)
        text ~= format!("\nSelected: %s records; the first intervals: %s and more: tab(id).selected() gives "
            ~ "up to %s intervals (hasMore if there are more)")(grouped(selection.count),
            intervalsText(selection.intervals), UserTabs.intervalsLimit);
    else if (selection.intervals.length)
        text ~= format!"\nSelected: %s (%s records)"(intervalsText(selection.intervals), grouped(selection.count));
    if (selection.hasCurrent)
        text ~= format!"\nCurrent: #%s, the record picked last (tab(id).active())"(selection.current);
    const anchors = sortedAnchors(tab);
    if (anchors.length)
    {
        text ~= format!"\nAnchors: %(#%s, %)"(anchors.length > anchorsListed ? anchors[0 .. anchorsListed] : anchors);
        if (anchors.length > anchorsListed)
            text ~= format!" and %s more (tab(id).anchored() gives up to %s intervals, hasMore if there are more)"(
                anchors.length - anchorsListed, UserTabs.intervalsLimit);
    }
    return text;
}

private size_t[] sortedAnchors(const ref TabInfo tab)
{
    import std.algorithm.sorting : sort;

    auto anchors = tab.anchors.dup;
    anchors.sort();
    return anchors;
}

private JSONValue tabData(const ref TabInfo tab)
{
    import mcp.tools.record_range : rangesData;
    import mcp.tools.tab_words : chipsText, markersText, rulesText;
    import std.algorithm.iteration : map;
    import std.array : array;

    auto data = logData(tab.info);
    data["active"] = tab.tab.active;
    if (tab.sortedByTime)
        data["sortedByTime"] = true;
    const filter = rulesText(tab.info.columns, tab.tab.filters);
    if (filter !is null)
        data["filter"] = filter;
    JSONValue[] markers;
    foreach (marker; markersText(tab.info.columns, tab.tab.filters))
        markers ~= JSONValue(["name": marker.name, "color": marker.color, "conditions": marker.conditions]);
    if (markers.length)
        data["markers"] = markers;
    const search = chipsText(tab.info.columns, tab.tab.search);
    if (search !is null)
        data["search"] = search;
    const selection = tab.tab.selection;
    data["selected"] = rangesData(selection.intervals);
    data["selectedCount"] = cast(long) selection.count;
    if (selection.hasMore)
        data["selectedHasMore"] = true;
    if (selection.hasCurrent)
        data["current"] = cast(long) selection.current;
    const anchors = sortedAnchors(tab);
    data["anchors"] = (anchors.length > anchorsListed ? anchors[0 .. anchorsListed] : anchors)
        .map!(a => JSONValue(cast(long) a)).array;
    data["anchorCount"] = cast(long) anchors.length;
    return data;
}

version (unittest)
{
    import mcp.tool : CallContext;

    private ToolResult call(Tool[] tools, string name, string arguments = `{}`)
    {
        import std.json : parseJSON;

        foreach (tool; tools)
            if (tool.name == name)
                return tool.run(parseJSON(arguments), CallContext.init);
        assert(false, "no tool " ~ name);
    }

    private string writeLog(string name, const(ubyte)[] bytes)
    {
        import std.conv : to;
        import std.file : mkdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const folder = buildPath(tempDir, "mcp_tab_tools_test_" ~ thisProcessID.to!string);
        mkdirRecurse(folder);
        const path = buildPath(folder, name);
        write(path, bytes);
        return path;
    }

    private struct Fixture
    {
        import domain.document_store : DocumentStore;
        import mcp.app_state : AppState;

        DocumentStore store;
        InvestigationLogs logs;
        Tool[] tools;

        static Fixture make(AppState state = null)
        {
            import domain.document : Document;
            import domain.log_document : LogDocument;
            import log_core.log_format : ChoiceOrigin, FormatChoice;
            import mcp.store_thread : DirectStoreThread;

            Fixture f;
            f.store = new DocumentStore;
            f.logs = new InvestigationLogs(f.store, new DirectStoreThread, (string path, FormatChoice choice,
                ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin), null, state);
            f.tools = tabTools(f.logs);
            return f;
        }
    }
}

@("list_tabs: the tabs of the user while shared: their logs, filters and search in words, the records selected and anchored; a hint while not")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import log_core.rule_filter : Check, Condition, FilterRule, FilterSet, RuleKind;
    import log_core.search_filter : SearchChip;
    import mcp.app_state : askToShare, SharedSelection, SharedTab, TestAppState;
    import mcp.tools.tab_words : chipsText, markersText, rulesText;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto state = new TestAppState;
    auto f = Fixture.make(state);
    scope (exit)
        f.store.closeAll();
    const path = writeLog("tab.log", cast(const(ubyte)[]) "one\ntwo\nthree\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = f.store.add(new LogDocument(path, FormatChoice.init), path);
    const id = tab.docId.toInt;
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        const deadline = MonoTime.currTime + 3000.msecs; // the tab's document loads
        while (!f.store.doc(tab.docId).state.loaded && MonoTime.currTime < deadline)
        {
            f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }
    f.store.doc(tab.docId).importAnchors([2, 0]);
    auto crash = Condition("payload", Check.Contains, "crash", 0, 0, true);
    state.all = [SharedTab(id, path, true, [FilterSet("mine", "", true, [FilterRule("drop", RuleKind.Exclude, true,
        "", [crash]), FilterRule("mark", RuleKind.Marker, true, "#00ff00", [crash])])], [SearchChip("two")],
        SharedSelection([Interval(1, 2)], count: 2))];

    const hidden = call(f.tools, "list_tabs");
    assert(hidden.text.canFind(askToShare), "what to ask the user: " ~ hidden.text);
    assert(!hidden.structured["shared"].boolean && !hidden.text.canFind(path), "nothing of the tabs told");

    state.share(true);
    const listed = call(f.tools, "list_tabs");
    assert(listed.text.canFind("Log " ~ id.to!string ~ ": tab.log"), listed.text);
    assert(listed.text.canFind("\nShown: "), listed.text);
    // Its filter and search in the words of tab_words, the call that gives the filter named
    const columns = f.store.doc(tab.docId).columns;
    const filter = rulesText(columns, state.all[0].filters), search = chipsText(columns, state.all[0].search);
    assert(filter.canFind("crash") && search.canFind("two"), filter ~ " / " ~ search);
    assert(listed.text.canFind(filter) && listed.text.canFind("tab(id).filter()") && listed.text.canFind(search), listed.text);
    assert(listed.text.canFind("\nMarker mark (#00ff00): " ~ markersText(columns, state.all[0].filters)[0].conditions),
        listed.text);
    assert(listed.text.canFind("\nSelected: [1, 3) (2 records)"), listed.text);
    assert(listed.text.canFind("\nAnchors: #0, #2"), listed.text);
    auto data = listed.structured["tabs"][0];
    assert(data["kind"].str == "log" && data["logId"].integer == id && data["active"].boolean
        && data["records"].integer == 3);
    assert(data["filter"].str == filter && data["markers"][0]["name"].str == "mark");
    assert(data["search"].str == search && data["selected"][0][1].integer == 3
        && data["selectedCount"].integer == 2);
    assert(data["anchors"].array.length == 2 && data["anchors"][1].integer == 2 && data["anchorCount"].integer == 2);
    assert(f.logs.list.length == 0, "listing takes no tab");
    assert("sortedByTime" !in data.object && !listed.text.canFind("Order:"), "in the order of the file: nothing said");

    TabInfo[] all;
    assert(f.logs.userTabs.list(all, UserTabs.intervalsLimit) && all.length == 1);
    all[0].sortedByTime = true;
    assert(tabText(all[0]).canFind("\nOrder: by time (the user sorted the tab); the record numbers are those of the file"));
    assert(tabData(all[0])["sortedByTime"].boolean);
}

@("list_tabs: a long selection names its first intervals, how many records, and how to read the rest")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import mcp.app_state : SharedSelection, SharedTab, TestAppState;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto state = new TestAppState;
    auto f = Fixture.make(state);
    scope (exit)
        f.store.closeAll();
    const path = writeLog("tab.log", cast(const(ubyte)[]) "one\ntwo\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = f.store.add(new LogDocument(path, FormatChoice.init), path);
    Interval[] selected; // [0, 2), [10, 12) and on, more than are listed
    foreach (i; 0 .. intervalsListed + 10)
        selected ~= Interval(i * 10, i * 10 + 1);
    state.all = [SharedTab(tab.docId.toInt, path, true, null, null, SharedSelection(selected, hasMore: true, count: 100_000,
        hasCurrent: true, current: 191))];
    state.share(true);
    const listed = call(f.tools, "list_tabs");
    assert(listed.text.canFind("\nSelected: 100,000 records; the first intervals: [0, 2), [10, 12)"), listed.text);
    const last = (intervalsListed - 1) * 10; // the last interval listed, none of the next
    assert(listed.text.canFind(", [" ~ last.to!string ~ ", " ~ (last + 2).to!string ~ ")")
        && !listed.text.canFind("[" ~ (last + 10).to!string ~ ", ") && listed.text.canFind("tab(id).selected()"),
        listed.text);
    auto data = listed.structured["tabs"][0];
    assert(data["selected"].array.length == intervalsListed && data["selectedHasMore"].boolean, data.toString);
    assert(state.asked == [intervalsListed], "the window asked for the intervals listed only");
    assert(listed.text.canFind("\nCurrent: #191, the record picked last") && data["current"].integer == 191, listed.text);
}

@("list_tabs: the user stops sharing the tabs while it runs: no error, at whatever moment")
unittest
{
    import core.atomic : atomicFetchSub, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import mcp.app_state : AppState, SharedSelection, SharedTab;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    // Shared for the first `times` looks
    static final class Flipping : AppState
    {
        shared int times;
        SharedTab[] all;

        bool sharing() nothrow
        {
            return atomicFetchSub(times, 1) > 0;
        }

        SharedTab[] tabs(size_t selected)
        {
            return all;
        }

        bool selection(uint log, size_t max, out SharedSelection part)
        {
            return false;
        }
    }

    auto state = new Flipping;
    auto f = Fixture.make(state);
    scope (exit)
        f.store.closeAll();
    const path = writeLog("tab.log", cast(const(ubyte)[]) "one\ntwo\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = f.store.add(new LogDocument(path, FormatChoice.init), path);
    const deadline = MonoTime.currTime + 3000.msecs; // the tab's document loads
    while (!f.store.doc(tab.docId).state.loaded && MonoTime.currTime < deadline)
    {
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    foreach (times; 0 .. 6)
    {
        atomicStore(state.times, times);
        const listed = call(f.tools, "list_tabs");
        assert(!listed.isError, listed.text);
        // Shared at the first look or not: the answer is of that one
        assert(listed.structured["shared"].boolean == (times > 0), listed.text);
        assert(times == 0 || listed.structured["tabs"].array.length == 1, listed.text);
    }
}
