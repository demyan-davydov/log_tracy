//! ClosedNames: the names of investigations closed, each with why and when and who called it last, remembered till
//! an investigation is made under it again; the last maxClosedNames, the oldest forgotten first. Investigations keeps it
//! and tells a call naming one why it is gone. Not thread-safe: Investigations reads and changes it under its lock.
module mcp.closed_names;

import core.time : Duration;
import mcp.investigation_id : InvestigationId;
import mcp.session : Caller;
import std.datetime.systime : SysTime;

//! Why an investigation was closed
enum ClosedBy
{
    model, //!< close_investigation
    idle, //!< no call for the limit (Investigations.closeIdle)
    sessionEnded, //!< the legacy session that called it last ended (Investigations.closeLastCalledBy)
    user, //!< the user, in the window: its programs stopped (InvestigationRun.stopped)
}

//! A name of an investigation closed, remembered till one is made under it again (ClosedNames)
struct ClosedName
{
    string name;
    string goal;
    ClosedBy by;
    SysTime when;
    Duration idle; //!< the limit it went past, for ClosedBy.idle
    InvestigationId id; //!< of the investigation closed
    Caller lastCaller; //!< of the last call that named it: before the close, or one to set its result after, a refused one too
    SysTime lastCallAt; //!< when that call came
}

//! The most names closed ClosedNames remembers: the oldest go first
enum size_t maxClosedNames = 100;

//! @brief The names of investigations closed, remembered till one is made under them again
final class ClosedNames
{
    private ClosedName[] _names; // the oldest first, at most maxClosedNames, a name once

    //! @brief Remembers the name closed `record`, as the latest; the oldest forgotten past maxClosedNames
    void remember(ClosedName record)
    {
        import std.algorithm.mutation : remove;

        forget(record.name);
        if (_names.length == maxClosedNames)
            _names = _names.remove(0);
        _names ~= record;
    }

    //! @brief Forgets the name closed `name`, if remembered: an investigation is made under it again
    void forget(string name)
    {
        import std.algorithm.mutation : remove;

        _names = _names.remove!(c => c.name == name);
    }

    //! @returns the name closed `name`, null if it isn't remembered
    const(ClosedName)* find(string name) const
    {
        foreach (ref c; _names)
            if (c.name == name)
                return &c;
        return null;
    }

    //! @brief Notes the call of `caller` at `at` as the last one of the name closed `name`, if remembered
    void noteCall(string name, Caller caller, SysTime at)
    {
        foreach (ref c; _names)
            if (c.name == name)
            {
                c.lastCaller = caller;
                c.lastCallAt = at;
            }
    }

    //! @returns true if `name` is remembered closed by the user (ClosedBy.user)
    bool byUser(string name) const
    {
        const found = find(name);
        return found !is null && found.by == ClosedBy.user;
    }

    //! @returns the names remembered, the oldest first
    ClosedName[] list() const
    {
        return _names.dup;
    }
}

@("ClosedNames: a name remembered once, the latest last; forgotten as one is made under it; the oldest go past the limit")
unittest
{
    import core.time : minutes;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.conv : to;

    auto names = new ClosedNames;
    names.remember(ClosedName("boot", "a goal", ClosedBy.model));
    names.remember(ClosedName("net", "", ClosedBy.user));
    names.remember(ClosedName("boot", "again", ClosedBy.idle, SysTime.init, 60.minutes));
    assert(names.list.map!(c => c.name).array == ["net", "boot"], "once, the latest last");
    assert(names.find("boot").by == ClosedBy.idle && names.find("boot").idle == 60.minutes);
    assert(names.find("none") is null);
    assert(names.byUser("net") && !names.byUser("boot"));
    names.forget("net");
    assert(names.find("net") is null && !names.byUser("net"), "made again: forgotten");

    foreach (i; 0 .. maxClosedNames)
        names.remember(ClosedName("n" ~ i.to!string));
    assert(names.list.length == maxClosedNames && names.find("boot") is null && names.list[0].name == "n0",
        "the oldest gone first");
}
