//! LogZones: the zones the programs of run_script of one investigation gave the logs (log.setTimeZone), saved
//! with its fields, by the key of the file (LogInfo.fileKey, not its path): a log opened again reads its time by its zone too in the investigation.
//! Of the investigation alone: other investigations, sessions and the window don't see them, nothing keeps them past
//! it (the user's decision: an AI changes nothing of the app). A log of no zone given reads its
//! time as it says (docs/stories/scripts.md, the clocks of logs). Thread-safe: a leaf lock. How a zone given
//! is written in the answers of the tools: utcText.
module mcp.log_zones;

import std.typecons : Nullable;

//! @brief The zones given to the files of logs of one investigation, minutes east of UTC. Thread-safe
final class LogZones
{
    import core.sync.mutex : Mutex;

    private Mutex _lock;
    private int[string] _zones;

    this()
    {
        _lock = new Mutex;
    }

    //! @returns the zone given to the file `fileKey`; null: none, its log reads its time as it says
    Nullable!int of(string fileKey)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (auto minutes = fileKey in _zones)
            return Nullable!int(*minutes);
        return Nullable!int.init;
    }

    //! @brief Gives the file `fileKey` the zone `minutes`; null: lets its zone go
    void give(string fileKey, Nullable!int minutes)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (minutes.isNull)
            _zones.remove(fileKey);
        else
            _zones[fileKey] = minutes.get;
    }
}

//! A zone a program gave the file of a log
struct GivenZone
{
    string fileKey; //!< of its log (LogInfo.fileKey): no path of a file sent in a log
    Nullable!int minutes; //!< null: the program let the zone go
}

//! @brief The zones the program of one run gave the files of logs, until run_script saves them in its investigation
//!   with
//! its fields (LogZones.give): the run reads its logs by them before those of its investigation. Of one thread at a
//! time: the script's while it runs, the call's after it
struct GivenZones
{
    private GivenZone[] _zones; // in the order first given: a run names a few logs

    //! @brief Gives the file `fileKey` the zone `minutes`; null: lets its zone go, over that of the investigation
    void give(string fileKey, Nullable!int minutes)
    {
        foreach (ref zone; _zones)
            if (zone.fileKey == fileKey)
            {
                zone.minutes = minutes;
                return;
            }
        _zones ~= GivenZone(fileKey, minutes);
    }

    //! @returns true and the zone given to the file `fileKey` in `minutes` (null: let go) if one was
    bool find(string fileKey, out Nullable!int minutes) const
    {
        foreach (ref zone; _zones)
            if (zone.fileKey == fileKey)
            {
                minutes = zone.minutes;
                return true;
            }
        return false;
    }

    //! @returns the zones given, in the order first given
    const(GivenZone)[] all() const
    {
        return _zones;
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

@("GivenZones: the last zone given to a file, null too, in the order first given")
unittest
{
    GivenZones given;
    Nullable!int minutes;
    assert(!given.find("/a.log", minutes));
    given.give("/a.log", Nullable!int(120));
    given.give("/b.log", Nullable!int.init);
    given.give("/a.log", Nullable!int(-60));
    assert(given.find("/a.log", minutes) && minutes.get == -60);
    assert(given.find("/b.log", minutes) && minutes.isNull, "let go is given too");
    assert(given.all.length == 2 && given.all[0].fileKey == "/a.log" && given.all[1].fileKey == "/b.log");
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
