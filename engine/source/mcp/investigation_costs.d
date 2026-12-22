//! InvestigationCosts: what the calls of each investigation of a server came to (docs/stories/mcp.md, «Время и токены
//! расследования»): from the start of its first call to the end of its latest, the time of its calls together and the
//! characters the model wrote and read in them (mcp/call_size). Kept by the id of the investigation, which a call
//! takes as it starts (the one that makes it, as it ends): an investigation made again under its name counts anew, a
//! call once its investigation is closed (refused, or its result taken) or naming none counts to none, a long call counts to the one it
//! started in. The calls of no investigation are not told to it. One a server, kept by SharedWork, told by the
//! observers of the calls of its sessions (LogSession); thread-safe, its lock a leaf (the lookup of an id is called
//! outside it). It keeps a cost for every investigation the server made in its run: a few numbers each. The times are
//! of the wall clock, as the journal's: a clock set back meanwhile makes them shorter, even below zero.
module mcp.investigation_costs;

import core.time : Duration;
import mcp.investigation_id : InvestigationId;
import std.datetime.systime : SysTime;

//! What the calls of an investigation came to (InvestigationCosts), of the calls ended only. Its time from first to
//! last counts the pauses between the calls too: the model thinking, the client doing other work, waiting for its user
struct InvestigationCost
{
    SysTime first; /// when its first call started
    SysTime last; /// when its latest call ended
    Duration busy; /// the time while any of its calls ran, once however many ran: the work of the server; of the calls
                   /// that ran together, added once the last of them ended
    size_t characters; /// what the model wrote in its calls and read of their answers (mcp/call_size)
}

//! @brief What the calls of each investigation of a server came to. Thread-safe
final class InvestigationCosts
{
    import core.sync.mutex : Mutex;

    // A call running of an investigation: what it is counted to once it ends
    private static struct Running
    {
        string name; // of the investigation it names
        InvestigationId investigation; // open as it started; InvestigationId.init: none, looked up as it ends
        SysTime started;
        size_t characters; // of its arguments
    }

    // An investigation: what its calls came to, and its calls running now that were counted to it as they started
    private static struct Tally
    {
        InvestigationCost cost; // once `ended`
        bool ended; // a call of it ended
        uint running; // its calls running
        SysTime busySince; // since when one of them runs, while any does
        SysTime busyUntil; // the latest end of those that ended meanwhile
    }

    private Mutex _lock;
    private InvestigationId delegate(string name) _openId;
    private Running[string] _running; // by the key of the call (RunningCalls: one call each in the process)
    private Tally[InvestigationId] _tallies;

    //! @param openId - the id of the investigation `name` open now, InvestigationId.init if none (Investigations.openId)
    this(InvestigationId delegate(string name) openId)
    {
        _lock = new Mutex;
        _openId = openId;
    }

    //! @brief The call `key` naming the investigation `name` started at `time` with arguments of `characters`
    //!   (call_size.argumentCharacters)
    void started(string key, string name, size_t characters, SysTime time)
    {
        const investigation = _openId(name); // outside the lock: Investigations' is a leaf too
        synchronized (_lock)
        {
            _running[key] = Running(name, investigation, time, characters);
            if (investigation != InvestigationId.init)
            {
                auto tally = tallyOf(investigation);
                if (tally.running++ == 0)
                    tally.busySince = tally.busyUntil = time;
            }
        }
    }

    //! @brief The call `key` ended at `time`, the model reading `characters` of its answer (call_size.resultCharacters;
    //!   0 if cancelled: not answered); nothing if no such call was told to start
    void ended(string key, size_t characters, SysTime time)
    {
        Running call;
        synchronized (_lock)
        {
            const running = key in _running;
            if (running is null)
                return;
            call = *running;
            _running.remove(key);
        }
        // None open as it started: the call that made it, counted to it once it did
        const investigation = call.investigation != InvestigationId.init ? call.investigation : _openId(call.name);
        if (investigation == InvestigationId.init)
            return;
        synchronized (_lock)
        {
            auto tally = tallyOf(investigation);
            if (!tally.ended || call.started < tally.cost.first)
                tally.cost.first = call.started;
            if (!tally.ended || time > tally.cost.last)
                tally.cost.last = time;
            tally.ended = true;
            if (call.investigation == InvestigationId.init) // the one that made it: none of it ran before
                tally.cost.busy += time - call.started;
            else
            {
                if (time > tally.busyUntil)
                    tally.busyUntil = time;
                if (--tally.running == 0)
                    tally.cost.busy += tally.busyUntil - tally.busySince;
            }
            tally.cost.characters += call.characters + characters;
        }
    }

    // The tally of `investigation`, made if none. Under the lock; valid till another is made
    private Tally* tallyOf(InvestigationId investigation)
    {
        if (auto tally = investigation in _tallies)
            return tally;
        _tallies[investigation] = Tally.init;
        return investigation in _tallies;
    }

    //! @returns what the calls of each investigation came to, by its id: those of which a call ended
    InvestigationCost[InvestigationId] all()
    {
        InvestigationCost[InvestigationId] copy;
        synchronized (_lock)
            foreach (id, tally; _tallies)
                if (tally.ended)
                    copy[id] = tally.cost;
        return copy;
    }
}

version (unittest)
{
    // The ids of the investigations open by their names, as Investigations.openId gives them
    private final class OpenIds
    {
        InvestigationId[string] open;

        InvestigationId of(string name)
        {
            const id = name in open;
            return id is null ? InvestigationId.init : *id;
        }
    }
}

@("InvestigationCosts: from the start of the first call to the end of the latest, their time and characters; of calls ended")
unittest
{
    import core.time : msecs, seconds;
    import std.datetime.systime : Clock;

    auto ids = new OpenIds;
    ids.open["a"] = InvestigationId(1);
    auto costs = new InvestigationCosts(&ids.of);
    const t = Clock.currTime;
    costs.started("1", "a", 10, t);
    costs.ended("1", 100, t + 5.msecs);
    costs.started("2", "a", 20, t + 10.seconds);
    costs.started("3", "a", 30, t + 11.seconds);
    costs.ended("3", 300, t + 14.seconds);
    costs.ended("2", 200, t + 12.seconds); // ends before the latest end
    costs.ended("9", 900, t); // never started
    const a = costs.all[InvestigationId(1)];
    assert(a.first == t && a.last == t + 14.seconds, "from the first start to the latest end");
    assert(a.busy == 5.msecs + 4.seconds, "the time while any of its calls ran: the second and the third ran together");
    assert(a.characters == 10 + 100 + 20 + 200 + 30 + 300);
    costs.started("4", "a", 40, t + 30.seconds);
    assert(costs.all[InvestigationId(1)] == a, "a call running not counted yet");
}

@("InvestigationCosts: a call counts to the investigation open as it started, the one that made it as it ended")
unittest
{
    import core.time : seconds;
    import std.datetime.systime : Clock;

    auto ids = new OpenIds;
    auto costs = new InvestigationCosts(&ids.of);
    const t = Clock.currTime;
    costs.started("1", "a", 10, t); // create_investigation: none open yet
    ids.open["a"] = InvestigationId(1);
    costs.ended("1", 7, t + 1.seconds);
    costs.started("2", "a", 20, t + 2.seconds); // a long run of the first
    ids.open.remove("a"); // closed
    costs.started("3", "a", 30, t + 3.seconds); // refused: none open
    costs.ended("3", 50, t + 3.seconds);
    costs.started("4", "typo", 40, t + 4.seconds);
    costs.ended("4", 60, t + 4.seconds);
    ids.open["a"] = InvestigationId(2); // made again
    costs.started("5", "a", 1, t + 60.seconds);
    costs.ended("5", 2, t + 61.seconds);
    costs.ended("2", 200, t + 100.seconds);
    const all = costs.all;
    assert(all.length == 2, "no cost of a call refused or of a name none has");
    assert(all[InvestigationId(1)].first == t && all[InvestigationId(1)].last == t + 100.seconds
        && all[InvestigationId(1)].characters == 10 + 7 + 20 + 200, "the long run to the one it started in");
    assert(all[InvestigationId(2)].first == t + 60.seconds && all[InvestigationId(2)].characters == 3, "anew");
}

@("InvestigationCosts: calls at the same time count the server's time once: no longer than from the first to the last")
unittest
{
    import core.time : minutes, seconds;
    import std.datetime.systime : Clock;

    auto ids = new OpenIds;
    ids.open["a"] = InvestigationId(1);
    auto costs = new InvestigationCosts(&ids.of);
    const t = Clock.currTime;
    costs.started("1", "a", 0, t);
    costs.started("2", "a", 0, t + 5.minutes);
    costs.ended("1", 0, t + 10.minutes);
    costs.ended("2", 0, t + 20.minutes);
    costs.started("3", "a", 0, t + 30.minutes); // alone, after a pause
    costs.ended("3", 0, t + 30.minutes + 30.seconds);
    const a = costs.all[InvestigationId(1)];
    assert(a.busy == 20.minutes + 30.seconds && a.last - a.first == 30.minutes + 30.seconds,
        "while either ran, once: " ~ a.busy.toString);
}
