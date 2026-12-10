//! LogZones: the zones the programs of run_script of one session gave the logs (log.setTimeZone),
//! by the path of the file: a log opened again in the session reads its time by its zone too.
//! Of the session alone: other sessions and the window don't see them, nothing keeps them past
//! it (the user's decision: an AI changes nothing of the app). A log of no zone given reads its
//! time as it says (docs/stories/scripts.md, the clocks of logs). Thread-safe: a leaf lock. How a zone given
//! is written in the answers of the tools: utcText.
module mcp.log_zones;

import std.typecons : Nullable;

//! @brief The zones given to the files of logs in a session, minutes east of UTC. Thread-safe
final class LogZones
{
    import core.sync.mutex : Mutex;

    private Mutex _lock;
    private int[string] _zones;

    this()
    {
        _lock = new Mutex;
    }

    //! @returns the zone given to the file `path`; null: none, its log reads its time as it says
    Nullable!int of(string path)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (auto minutes = path in _zones)
            return Nullable!int(*minutes);
        return Nullable!int.init;
    }

    //! @brief Gives the file `path` the zone `minutes`; null: lets its zone go
    void give(string path, Nullable!int minutes)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (minutes.isNull)
            _zones.remove(path);
        else
            _zones[path] = minutes.get;
    }
}

//! @returns the zone `minutes` east of UTC as the answers of the tools write it: UTC+03:00, UTC-05:30
string utcText(int minutes)
{
    import std.format : format;

    const magnitude = minutes < 0 ? -minutes : minutes;
    return format!"UTC%s%02d:%02d"(minutes < 0 ? '-' : '+', magnitude / 60, magnitude % 60);
}

@("utcText: a zone east and west of UTC, with its minutes")
unittest
{
    assert(utcText(180) == "UTC+03:00" && utcText(-330) == "UTC-05:30" && utcText(0) == "UTC+00:00");
}

@("LogZones: a zone given to a file is its zone until let go; another file has none")
unittest
{
    auto zones = new LogZones;
    assert(zones.of("/a.log").isNull);
    zones.give("/a.log", Nullable!int(120));
    assert(zones.of("/a.log").get == 120 && zones.of("/b.log").isNull);
    zones.give("/a.log", Nullable!int(-60));
    assert(zones.of("/a.log").get == -60, "given anew");
    zones.give("/a.log", Nullable!int.init);
    assert(zones.of("/a.log").isNull);
}
