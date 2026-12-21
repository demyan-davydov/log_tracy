//! The results of the investigations of a server (docs/stories/investigation-result.md): what an investigation came to,
//! as the model says it at its end: the answer, the conclusions with how sure each is and the findings for and against
//! it, the hypotheses not taken, what was checked. One an investigation, by its name, as the findings name it: a later
//! one takes its place. InvestigationResults keeps them, thread-safe (its lock a leaf: nothing is called under it); the
//! owner of the server keeps it (LogServer.results: the window over a restart of its server). A result is read while its
//! investigation is open and after: it outlives the close, and a restart of the server. In memory only, as the
//! findings. So what is said of the investigation is kept in the result, not asked of it: whether it went on since
//! (wentOn), and its goal, by which a result is replaced once the server remembers the investigation no more
//! (Investigations.noteResultCall). The tool over it is mcp/tools/result_tools, which checks what the model wrote.
module mcp.investigation_results;

import mcp.session : ClientInfo;
import std.array : staticArray;
import std.datetime.systime : SysTime;

//! What an investigation came to; the values are the words of the tool
enum Outcome : string
{
    found = "found", //!< what it was to find out is found
    suspected = "suspected", //!< only suspicions
    nothingFound = "nothing_found", //!< looked for, and it is not there
    notEnoughData = "not_enough_data", //!< the logs can't tell
}

//! How sure a conclusion is; the values are the words of the tool
enum Confidence : string
{
    proven = "proven",
    likely = "likely",
    guess = "guess",
}

//! What became of a hypothesis that is no conclusion; the values are the words of the tool
enum HypothesisStatus : string
{
    rejected = "rejected",
    undecided = "undecided",
}

//! A conclusion of a result
struct Conclusion
{
    string statement;
    Confidence confidence;
    const(uint)[] findings; //!< the ids of the findings it rests on
    const(uint)[] against; //!< the ids of the findings that speak against it
    string doubts; //!< what lets one doubt it; empty: none said
}

//! A hypothesis checked and not taken: one taken is a conclusion
struct Hypothesis
{
    string statement;
    HypothesisStatus status;
    string why;
}

//! What the model says of an investigation at its end
struct ResultContent
{
    string question; //!< the one it answers: the goal, or as the user made it clearer since
    Outcome outcome;
    string answer; //!< in a sentence or two
    const(Conclusion)[] conclusions;
    const(Hypothesis)[] hypotheses;
    const(string)[] checked; //!< what was asked and what came out
    const(string)[] unchecked;
}

//! The result of an investigation
struct InvestigationResult
{
    string investigation; //!< its name
    //! of the investigation, which may be gone when the result is read or replaced. Made again under its name, it is
    //! the goal of the new one (markWentOn), what the result answers stays in its question
    string goal;
    ResultContent content;
    ClientInfo client; //!< of the call that set it
    SysTime when;
    //! the investigation went on since: a program of it started, or it was made again under its name. The result may
    //! be of the past. A program started before the result and running still doesn't mark it
    bool wentOn;
}

//! @returns true if the result `content` names the finding `id`, for a conclusion or against it
bool namesFinding(in ResultContent content, uint id) pure nothrow @nogc @safe
{
    foreach (ref c; content.conclusions)
        foreach (ids; [c.findings, c.against].staticArray)
            foreach (named; ids)
                if (named == id)
                    return true;
    return false;
}

//! @brief The results of the investigations of a server, one a name. Thread-safe
final class InvestigationResults
{
    import core.sync.mutex : Mutex;
    import std.typecons : Nullable;

    //! The most results kept: the one set the longest ago goes first
    enum size_t maxResults = 200;

    private Mutex _lock;
    private InvestigationResult[] _results; // the one set the longest ago first, a name once

    //! Told of each change, outside the lock; null: none
    void delegate() nothrow onChanged;

    this()
    {
        _lock = new Mutex;
    }

    //! @brief Keeps `result`, in the place of the one of its investigation if there is one
    //! @returns the one it took the place of; null: none
    Nullable!InvestigationResult set(InvestigationResult result)
    {
        import std.algorithm.mutation : remove;

        typeof(return) before;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            const at = indexOf(result.investigation);
            if (at >= 0)
            {
                before = _results[at];
                _results = _results.remove(at);
            }
            else if (_results.length == maxResults)
                _results = _results.remove(0);
            _results ~= result;
        }
        tell();
        return before;
    }

    //! @returns the result of the investigation `name`; null: none
    Nullable!InvestigationResult find(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        const at = indexOf(name);
        return at < 0 ? typeof(return).init : typeof(return)(_results[at]);
    }

    //! @brief The investigation `name`, its goal `goal` (another one if it was made again), goes on: its result, if it
    //!   has one, is said to be of before (wentOn), its goal now `goal`
    void markWentOn(string name, string goal) nothrow
    {
        {
            _lock.lock_nothrow();
            scope (exit)
                _lock.unlock_nothrow();
            const at = indexOf(name);
            if (at < 0 || _results[at].wentOn && _results[at].goal == goal)
                return;
            _results[at].wentOn = true;
            _results[at].goal = goal;
        }
        tell();
    }

    //! @returns the results, the one set the longest ago first
    InvestigationResult[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _results.dup;
    }

    // The place of the result of the investigation `name`, -1 if it has none. Under the lock
    private ptrdiff_t indexOf(string name) const nothrow
    {
        foreach (i, ref r; _results)
            if (r.investigation == name)
                return i;
        return -1;
    }

    private void tell() nothrow
    {
        if (onChanged !is null)
            onChanged();
    }
}

version (unittest)
{
    private InvestigationResult resultOf(string name, string answer = "an answer")
    {
        return InvestigationResult(name, "a goal", ResultContent("why", Outcome.found, answer));
    }
}

@("InvestigationResults.set: one a name, a later one in its place and the latest in the list; the earlier one returned")
unittest
{
    auto results = new InvestigationResults;
    int told;
    results.onChanged = () nothrow { ++told; };
    assert(results.find("boot").isNull);
    assert(results.set(resultOf("boot", "first")).isNull);
    results.set(resultOf("net"));
    const before = results.set(resultOf("boot", "second"));
    assert(!before.isNull && before.get.content.answer == "first");
    assert(results.find("boot").get.content.answer == "second" && told == 3);
    const list = results.list;
    assert(list.length == 2 && list[0].investigation == "net" && list[1].investigation == "boot");
}

@("InvestigationResults.markWentOn: marks the result there is and gives it the goal, told once; a result set again is not of the past")
unittest
{
    auto results = new InvestigationResults;
    results.set(resultOf("boot"));
    int told;
    results.onChanged = () nothrow { ++told; };
    results.markWentOn("net", "a goal");
    assert(told == 0, "no result: nothing changed");
    results.markWentOn("boot", "a goal");
    results.markWentOn("boot", "a goal");
    assert(results.find("boot").get.wentOn && told == 1);
    results.markWentOn("boot", "another goal");
    assert(results.find("boot").get.goal == "another goal" && told == 2, "made again of another goal");
    results.set(resultOf("boot"));
    assert(!results.find("boot").get.wentOn);
}

@("InvestigationResults.set: past the most kept, the one set the longest ago goes")
unittest
{
    import std.conv : to;

    auto results = new InvestigationResults;
    foreach (i; 0 .. InvestigationResults.maxResults + 1)
        results.set(resultOf("n" ~ i.to!string));
    assert(results.list.length == InvestigationResults.maxResults && results.find("n0").isNull
        && !results.find("n1").isNull);
}

@("namesFinding: a finding for a conclusion or against it")
unittest
{
    const content = ResultContent("q", Outcome.found, "a", [Conclusion("s", Confidence.proven, [1, 2], [5])]);
    assert(content.namesFinding(2) && content.namesFinding(5) && !content.namesFinding(3));
}
