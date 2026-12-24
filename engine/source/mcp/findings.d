//! The findings of a server (docs/stories/mcp.md, «Находки»; docs/stories/mcp-stateless.md, stage 5): records of a log
//! the model notes with a comment, for the user to go to, shared by every session of the server; the owner of the
//! server keeps them (LogServer.findings: the window over a restart of its server). Findings keeps them, thread-safe
//! (its lock a leaf: nothing is called under it); the tools over it are mcp/tools/finding_tools. A finding may name
//! the investigation it is of. It outlives the log it names: it keeps what finds that reading again (FindingLog) for
//! the user to go to it after the log is let go; it holds no log, but the copy of a file sent in a log stays while a
//! finding names it (namesFile, asked by mcp/logs as the copy would go). Its id is the number the user sees in the app and names to the model
//! ("5."); kept in memory only, the ids start again with Log Tracy. Its limits and a missing id are ToolError texts for
//! the model (naming remove_finding): the tools pass them on as they are.
module mcp.findings;

import mcp.caller : ClientInfo;
import mcp.tool_error : ToolError;
import std.datetime.systime : SysTime;
import log_core.log_format : FormatChoice;
import utils.file_stamp : FileStamp;
import utils.interval_set : Interval;

//! The log of a finding: the reading of a file its numbers are of
struct FindingLog
{
    uint id; // of the log: the id of its document, as the model knows it (InvestigationLogs)
    uint generation; // of its document when the finding was added
    string path; // of a file sent in a log: of its copy (mcp/attachment_files), nothing here tells it from a file of the user
    FormatChoice choice; // the format it was read in
    FileStamp stamp; // of the file when the server opened it, or found it read anew (LogInfo.stamp)
}

//! A finding of the server
struct Finding
{
    uint id; // from 1, never reused while Log Tracy runs: the number the user sees and names to the model
    FindingLog log;
    immutable(Interval)[] records; // ascending, disjoint
    size_t count; // of the records
    string comment;
    string investigation; // the name of the investigation it is of, as the model gave it; empty: none given
    ClientInfo client; // of the call that added it
    SysTime added;
}

//! The findings of a server, in the order they were added. Thread-safe
final class Findings
{
    import core.sync.mutex : Mutex;

    //! The most findings of a server, and characters of a comment: more is an error
    enum size_t maxFindings = 1000, maxComment = 4000;

    private Mutex _lock;
    private Finding[] _findings;
    private uint _lastId;

    //! Told the findings after each add or remove, outside the lock here but maybe under one of the caller (add_finding:
    //! that of the logs): it takes a leaf lock only and never waits for the store's thread; null: none
    void delegate(const(Finding)[] findings) nothrow onChanged;

    this()
    {
        _lock = new Mutex;
    }

    //! @brief Adds a finding of the records `records` (ascending, disjoint), of the investigation `investigation` (its
    //!   name; null: none), by `client` at `when`
    //! @returns it, with its id
    //! @throws ToolError past the most findings or with a comment too long or empty
    Finding add(in FindingLog log, immutable(Interval)[] records, string comment, string investigation,
        ClientInfo client, SysTime when)
    {
        import std.algorithm.iteration : map, sum;

        import std.format : format;
        import std.range.primitives : walkLength;
        import std.utf : byDchar;
        import std.string : strip;

        if (comment.strip.length == 0)
            throw new ToolError("the comment is empty: say what the records show");
        const characters = comment.byDchar.walkLength; // an invalid sequence counts as one, never throws
        if (characters > maxComment)
            throw new ToolError(format!"the comment has %s characters: write at most %s characters"(characters,
                maxComment));
        Finding added;
        const(Finding)[] now;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            if (_findings.length >= maxFindings)
                throw new ToolError(format!"there are %s findings, the most kept: remove some with remove_finding"(
                    maxFindings));
            _findings ~= Finding(++_lastId, log, records, records.map!(i => i.length).sum, comment, investigation,
                client, when);
            added = _findings[$ - 1];
            now = _findings.dup;
        }
        tell(now);
        return added;
    }

    private void tell(const(Finding)[] now) nothrow
    {
        if (onChanged !is null)
            onChanged(now);
    }

    //! @returns the findings, in the order they were added
    Finding[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _findings.dup;
    }

    //! @returns whether a finding is of a log read from the file `path`: spelled as FindingLog.path is
    bool namesFile(string path)
    {
        import std.algorithm.searching : canFind;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _findings.canFind!(f => f.log.path == path);
    }

    //! @returns the ids of the findings, ascending
    uint[] ids()
    {
        import std.algorithm.iteration : map;
        import std.array : array;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _findings.map!(f => f.id).array;
    }

    //! @brief Removes the finding `id`
    //! @throws ToolError if there is none, naming those there are
    void remove(uint id)
    {
        import std.algorithm.mutation : remove;

        const(Finding)[] now;
        bool removed;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (i, ref f; _findings)
                if (f.id == id)
                {
                    _findings = _findings.remove(i);
                    now = _findings.dup;
                    removed = true;
                    break;
                }
            if (!removed)
                throw new ToolError(missingText(id, _findings));
        }
        tell(now);
    }

    //! @returns the finding `id`
    //! @throws ToolError if there is none, naming those there are
    Finding get(uint id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref f; _findings)
            if (f.id == id)
                return f;
        throw new ToolError(missingText(id, _findings));
    }

    // Why there is no finding `id` among `findings`, and those there are (past `listed`, their count and the first and
    // last id): the numbers start again with Log Tracy, the user may name one of an earlier run
    private static string missingText(uint id, const(Finding)[] findings)
    {
        import std.algorithm.iteration : map;
        import std.format : format;

        enum listed = 10;
        const why = format!"no finding %s: removed, or Log Tracy was restarted since (the numbers start again)"(id);
        if (findings.length == 0)
            return why ~ "; there are no findings";
        if (findings.length <= listed)
            return format!"%s; the findings: %-(%s, %)"(why, findings.map!(f => f.id));
        return format!"%s; there are %s findings, %s to %s"(why, findings.length, findings[0].id, findings[$ - 1].id);
    }
}

version (unittest) import mcp.tool_testing : errorOf;

@("Findings: added with ids from 1 never reused, listed in order, removed")
unittest
{
    import std.algorithm.searching : canFind;

    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    const a = findings.add(FindingLog(3, 1), one, "first", null, ClientInfo.init, SysTime.init);
    const b = findings.add(FindingLog(3, 1), one, "second", null, ClientInfo.init, SysTime.init);
    assert(a.id == 1 && b.id == 2 && a.log.id == 3 && a.comment == "first");
    findings.remove(1);
    const c = findings.add(FindingLog(4, 2), one, "third", null, ClientInfo.init, SysTime.init);
    assert(c.id == 3, "an id is never reused");
    const list = findings.list;
    assert(findings.ids == [2, 3]);
    assert(list.length == 2 && list[0].id == 2 && list[1].id == 3 && list[1].log.generation == 2);
    const missing = errorOf({ findings.remove(1); });
    assert(missing.canFind("finding 1") && missing.canFind("2, 3"), missing);
    findings.remove(2);
    findings.remove(3);
    const none = errorOf({ findings.remove(3); });
    assert(none.canFind("finding 3") && none.canFind("no findings"), none);
    assert(new Findings().add(FindingLog(3, 1), [Interval(5, 7), Interval(9, 9)], "four", null, ClientInfo.init,
        SysTime.init).count == 4, "counted from the records");

    const(Finding)[][] told;
    auto watched = new Findings;
    watched.onChanged = (const(Finding)[] list) nothrow { told ~= list; };
    watched.add(FindingLog(3, 1, "/a.log"), one, "a", null, ClientInfo.init, SysTime.init);
    watched.add(FindingLog(3, 1, "/a.log"), one, "b", null, ClientInfo.init, SysTime.init);
    watched.remove(1);
    assert(told.length == 3 && told[1].length == 2 && told[2].length == 1 && told[2][0].comment == "b"
        && told[2][0].log.path == "/a.log", "the whole list after each change");
}

@("Findings: the most findings and characters of a comment; an empty comment")
unittest
{
    import std.algorithm.searching : canFind;
    import std.array : replicate;
    import std.format : format;

    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    assert(errorOf({ findings.add(FindingLog(3, 1), one, "x".replicate(Findings.maxComment + 1), null, ClientInfo.init, SysTime.init); })
        .canFind(format!"at most %s characters"(Findings.maxComment)));
    assert(errorOf({ findings.add(FindingLog(3, 1), one, " ", null, ClientInfo.init, SysTime.init); }).canFind("comment is empty"));
    findings.add(FindingLog(3, 1), one, "ä".replicate(Findings.maxComment), null, ClientInfo.init, SysTime.init); // characters, not bytes
    foreach (i; 1 .. Findings.maxFindings)
        findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init);
    assert(errorOf({ findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init); }).canFind(format!"%s findings"(Findings.maxFindings)));
}

@("Findings: one missing names a few there are, of many their count and range")
unittest
{
    import std.algorithm.searching : canFind;

    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    foreach (i; 0 .. 30)
        findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init);
    findings.remove(7);
    const missing = errorOf({ findings.get(7); });
    assert(missing.canFind("finding 7") && missing.canFind("29") && missing.canFind("1 to 30"), missing);
}

@("Findings.namesFile: while a finding of its log is there")
unittest
{
    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    foreach (id; [3, 4]) // two logs of one file
        findings.add(FindingLog(id, 1, "/tmp/0-a.dlt"), one, "here", null, ClientInfo.init, SysTime.init);
    assert(findings.namesFile("/tmp/0-a.dlt") && !findings.namesFile("/tmp/1-a.dlt"));
    findings.remove(1);
    assert(findings.namesFile("/tmp/0-a.dlt"), "the other names it");
    findings.remove(2);
    assert(!findings.namesFile("/tmp/0-a.dlt"));
}
