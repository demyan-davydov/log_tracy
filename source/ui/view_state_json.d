//! How a view of the machines of the views (ui/main_view_fsm, ui/search_view_fsm) is told the script: its status, whether it
//! can be cancelled and its fields by their names, a text for the user translated; a field marked `ForTablesOnly` is left out.
module ui.view_state_json;

import std.json : JSONValue;
import utils.tr_text : say, TextForUser, TrText;

/// A field of a view the script is not told (`viewStateJson` leaves it out): the tables read it (ui/view_listeners versionOfView,
/// by its name: the one field so marked is `reordering`, a field of another name is not heard there)
struct ForTablesOnly
{
}

/// `{"status": "<name>", "canCancel": bool, <fields of the view>}`; `text` translates a text for the user (english if null)
JSONValue viewStateJson(View)(in View view, scope TextForUser text)
{
    import std.traits : FieldNameTuple, hasUDA, Unqual;

    alias T = Unqual!View;
    auto json = JSONValue(["status": JSONValue(T.status)]);
    json["canCancel"] = __traits(hasMember, T, "canCancel");
    static foreach (name; FieldNameTuple!T)
    {
        static if (hasUDA!(__traits(getMember, T, name), ForTablesOnly))
        {
        }
        else static if (is(typeof(__traits(getMember, view, name)) : const TrText))
            json[name] = say(text, __traits(getMember, view, name));
        else
            json[name] = JSONValue(__traits(getMember, view, name));
    }
    return json;
}

@("viewStateJson: the status, canCancel and the fields of the view; one for the tables only is left out")
unittest
{
    static struct Shown
    {
        enum status = "ready";
        uint dataVersion = 3;
        @ForTablesOnly bool reordered = true;
    }

    assert(viewStateJson(Shown(), null).toString == `{"canCancel":false,"dataVersion":3,"status":"ready"}`);
}
