//! The order of a document's views and the change of it asked for (TimeSortState) as the script reads it
//! (`backend.timeSortState`): its members by the names of their values in D, as JSON.
module ui.order_json;

import domain.document : OrderChangeEnd, OrderChangePhase, OrderWait, TimeSortState;

/// @brief `{shown, asked, phase, waitsFor?, done?, unavailable}`: `shown`, `asked` "file" | "byTime"; `phase` "none" |
/// "waitsForViews" | "runs"; `waitsFor` "filter" | "search" | "otherPass" | "timeSummary", only while it waits; `done` 0..1,
/// only while a sort runs (not a change back to the order of the file); `unavailable` "none" | "loading" | "stream" |
/// "noTimeColumn" | "noTimeRead" | "lost" | "alreadyByTime". The end of a change is told by an event instead
/// (onOrderChangeEnded)
string stateJson(const TimeSortState state)
{
    import domain.document : ViewOrder;
    import std.conv : to;
    import std.json : JSONValue;

    JSONValue json = [
        "shown": JSONValue(state.shown.to!string),
        "asked": JSONValue(state.asked.to!string),
        "phase": JSONValue(state.phase.to!string),
        "unavailable": JSONValue(state.unavailable.to!string),
    ];
    if (state.phase == OrderChangePhase.waitsForViews)
        json["waitsFor"] = JSONValue(state.waitsFor.to!string);
    if (state.phase == OrderChangePhase.runs && state.asked == ViewOrder.byTime)
        json["done"] = JSONValue(state.done);
    return json.toString;
}

/// The end of a change of the order (`onOrderChangeEnded`) as a JSON string: "shown" | "cancelled" | "tooBig" |
/// "noMemory" | "noTimes" | "inOrder"
string orderChangeEndJson(OrderChangeEnd end)
{
    import std.conv : to;
    import std.json : JSONValue;

    return JSONValue(end.to!string).toString;
}

@("stateJson: the members by their names; what it waits for and how far only while they mean something")
unittest
{
    import domain.document : TimeSortUnavailable, ViewOrder;
    import std.json : parseJSON;

    auto idle = parseJSON(stateJson(TimeSortState.init));
    assert(idle["shown"].str == "file" && idle["asked"].str == "file" && idle["phase"].str == "none");
    assert(idle["unavailable"].str == "none" && "waitsFor" !in idle && "done" !in idle);

    TimeSortState waits;
    waits.asked = ViewOrder.byTime;
    waits.phase = OrderChangePhase.waitsForViews;
    waits.waitsFor = OrderWait.search;
    auto waiting = parseJSON(stateJson(waits));
    assert(waiting["asked"].str == "byTime" && waiting["phase"].str == "waitsForViews");
    assert(waiting["waitsFor"].str == "search" && "done" !in waiting);

    TimeSortState runs;
    runs.asked = ViewOrder.byTime;
    runs.phase = OrderChangePhase.runs;
    runs.done = 0.25;
    runs.unavailable = TimeSortUnavailable.noTimeRead;
    auto running = parseJSON(stateJson(runs));
    assert(running["done"].floating == 0.25 && running["unavailable"].str == "noTimeRead");

    runs.asked = ViewOrder.file;
    runs.shown = ViewOrder.byTime;
    assert("done" !in parseJSON(stateJson(runs)), "back to the order of the file: no sort, no share");
}

@("orderChangeEndJson: the end by its name, a JSON string")
unittest
{
    assert(orderChangeEndJson(OrderChangeEnd.tooBig) == `"tooBig"`);
    assert(orderChangeEndJson(OrderChangeEnd.noTimes) == `"noTimes"`);
    assert(orderChangeEndJson(OrderChangeEnd.inOrder) == `"inOrder"`);
}
