//! callJob: how a call of a tool asks a background job (mcp/jobs) for its answer, the same
//! for every tool that scans (search, the counts, time_range): the job of its key picked up,
//! or its work prepared and started; waited for a bounded time, with progress; the call's
//! cancel, the job's cancel, a failure of its work and records lost told as errors; then
//! the answer of the work, as far as it has got. The key, which job fits a call and the
//! answer are the tool's (docs/stories/mcp.md, «Долгие операции»).
module mcp.job_call;

import core.time : Duration;
import mcp.jobs : JobWork, Jobs;
import mcp.session : CallContext, ToolResult;

//! The work of a job of a tool
interface ToolWork : JobWork
{
    //! @returns true if its scan reached its end (or its limit): it neither was cancelled
    //!   nor lost its records
    bool finished();

    //! @returns how far its scan has got: positions scanned, in any order (ahead of what
    //!   it has merged in order), of how many
    size_t[2] progress();
}

//! @returns what a partial answer adds after "N% scanned": how much of the `total`
//!   positions was looked at in any order (ToolWork.progress), when it is more than the
//!   `scanned` in order (a thread slowed down: the scan isn't idle); "" otherwise
string lookedText(size_t looked, size_t scanned, size_t total) pure @safe
{
    import std.format : format;

    return looked > scanned && total > 0 ? format!" (%s%% looked at)"(looked * 100 / total) : "";
}

//! A call of a job: which job, how long to wait for it
struct JobCall
{
    string key; // of the job: starts with the name of the tool
    uint log; // the log it reads
    uint generation; // of the log, as the call found it
    string task; // what the job is, for the errors: "search", "count"
    string doing; // what the job does, for the progress: "searching", "counting"
    Duration wait; // the longest the call waits: then it answers what was found so far
}

//! What the answer of a call tells of its job
enum Answered
{
    whole, /// the job's end, all of it: the job goes
    keep, /// the job stays for a later call (cut short, or worth answering again)
}

//! @brief Answers a call from the job of `call.key` that `fits` (prepared and started if none)
//! @param prepare - the work of a new job, without the lock of `jobs`; `early` set to an
//!   answer without a scan (the log loading, an empty range): then the work is closed and
//!   `early` is the answer
//! @param answer - the answer of the work now; `ended`: its job ended. It tells whether the
//!   job goes or stays. A work that stopped for the room of its records (JobWork.yields) answers
//!   what it has, or throws mcp/logs.roomError
//! @throws ToolError for the call cancelled, the job cancelled or its records lost; what the
//!   work threw
ToolResult callJob(Jobs jobs, in JobCall call, CallContext context, scope bool delegate(JobWork) fits,
    scope ToolWork delegate(out ToolResult early) prepare,
    scope ToolResult delegate(ToolWork work, bool ended, out Answered answered) answer,
    scope Exception delegate() unreadable)
{
    import mcp.jobs : Release;
    import mcp.session : ToolError;

    auto job = jobs.pickUp(call.key, call.log, call.generation, fits);
    if (job is null)
    {
        ToolResult early;
        auto prepared = prepare(early);
        if (prepared is null)
            return early;
        {
            // Its lease is let go now: one left to the GC holds the log for good
            scope (failure)
                prepared.close();
            job = jobs.start(call.key, call.log, call.generation, prepared, fits);
        }
        if (job.work !is prepared)
            prepared.close(); // another call started the same job first
    }
    auto work = cast(ToolWork) job.work;
    assert(work !is null, "a job of a key of a tool does the work of that tool");
    auto how = Release.keep;
    scope (exit)
        jobs.release(job, how);

    void progress()
    {
        const at = work.progress;
        context.progress(at[0], at[1], call.doing);
    }

    const ended = jobs.await(job, call.wait, () => context.cancelled, context.wantsProgress ? &progress : null);
    if (context.cancelled)
    {
        how = Release.cancelled;
        throw new ToolError("the call was cancelled");
    }
    // Stopped for the room of its records: they are there while this call holds them, what it found
    // is answered, and its job goes whatever the answer tells
    const gaveRoom = ended && !work.finished && work.yields && !work.closing && job.failure is null;
    if (ended && !work.finished && !gaveRoom)
    {
        how = Release.answered;
        if (auto failure = cast(Exception) job.failure)
            throw failure;
        if (job.failure !is null)
            throw new Exception("the " ~ call.task ~ " failed: " ~ job.failure.msg);
        if (job.cancelled)
            throw new ToolError("the " ~ call.task ~ " was cancelled: " ~ job.whyCancelled);
        throw unreadable();
    }
    // An ended job goes unless its answer keeps it: an answer that throws (too many groups) too.
    // So does one whose work got to its end while its thread hasn't ended yet: its answer is
    // already the whole one, and it would wait to idle otherwise
    if (ended || work.finished)
        how = Release.answered;
    Answered answered;
    auto result = answer(work, ended, answered);
    if (answered == Answered.keep && !gaveRoom)
        how = Release.keep;
    return result;
}

version (unittest)
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : seconds;
    import mcp.agent_scans : AgentScans;
    import utils.parallel_scan : ScanTurns;

    // A work the test sets: it ends at once, finished or not, or throws
    private final class TestWork : ToolWork
    {
        shared bool isFinished = true, fails, closed, isAsked, isClosing;
        shared bool holds; // run() doesn't return while set: its thread hasn't ended

        void run(ScanTurns turns, scope bool delegate() cancelled)
        {
            import core.thread : Thread;
            import core.time : msecs;

            while (atomicLoad(holds))
                Thread.sleep(1.msecs);
            if (atomicLoad(fails))
                throw new Error("a bug of the work");
        }

        void close()
        {
            atomicStore(closed, true);
        }

        bool closing()
        {
            return atomicLoad(isClosing);
        }

        bool yields()
        {
            return atomicLoad(isAsked);
        }

        bool finished()
        {
            return atomicLoad(isFinished);
        }

        size_t[2] progress()
        {
            return [0, 0];
        }
    }

    private string errorOf(scope void delegate() call)
    {
        try
            call();
        catch (Exception e)
            return e.msg;
        return null;
    }
}

@("callJob: an answer without a scan closes nothing it didn't start and starts no job")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();
    const result = callJob(jobs, JobCall("count x", 1, 1, "count", "counting", 20.seconds), CallContext.init, (JobWork w) => true,
        (out ToolResult early) { early = ToolResult("loading"); return cast(ToolWork) null; },
        (ToolWork w, bool ended, out Answered answered) => ToolResult("never"), () => new Exception("lost"));
    assert(result.text == "loading" && jobs.length == 0);
}

@("callJob: the job's end answered whole goes, kept stays; a failure names the task")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();

    ToolResult ask(TestWork work, string key, Answered how)
    {
        return callJob(jobs, JobCall(key, 1, 1, "count", "counting", 20.seconds), CallContext.init, (JobWork w) => true,
            (out ToolResult early) => cast(ToolWork) work,
            (ToolWork w, bool ended, out Answered answered) {
                assert(ended);
                answered = how;
                return ToolResult("counted");
            }, () => new Exception("lost"));
    }

    assert(ask(new TestWork, "count a", Answered.whole).text == "counted" && jobs.length == 0);
    assert(ask(new TestWork, "count b", Answered.keep).text == "counted" && jobs.length == 1);

    auto failing = new TestWork;
    atomicStore(failing.fails, true);
    atomicStore(failing.isFinished, false); // a work that threw didn't get to its end
    assert(errorOf(() { ask(failing, "count c", Answered.whole); }) == "internal error of the server in a scan");

    auto unfinished = new TestWork;
    atomicStore(unfinished.isFinished, false);
    assert(errorOf(() { ask(unfinished, "count d", Answered.whole); }) == "lost", "its records lost");
}

@("callJob: a work stopped for the room of its records answers what it has, and its job goes; closed, it can't")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();

    string ask(TestWork work, string key)
    {
        return callJob(jobs, JobCall(key, 1, 1, "count", "counting", 20.seconds), CallContext.init, (JobWork w) => true,
            (out ToolResult early) => cast(ToolWork) work,
            (ToolWork w, bool ended, out Answered answered) {
                answered = Answered.keep;
                return ToolResult("the part counted");
            }, () => new Exception("lost")).text;
    }

    auto work = new TestWork;
    atomicStore(work.isFinished, false);
    atomicStore(work.isAsked, true);
    assert(ask(work, "count a") == "the part counted" && jobs.length == 0, "not kept, whatever the answer says");

    auto closed = new TestWork;
    atomicStore(closed.isFinished, false);
    atomicStore(closed.isAsked, true);
    atomicStore(closed.isClosing, true);
    assert(errorOf(() { ask(closed, "count b"); }) !is null, "its records may be zeros");
}

@("callJob: a work prepared that no job can take any more (the session ending) is closed")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    jobs.end();
    auto work = new TestWork; // it holds a lease: left to the GC, the ring of a stream would cut no more
    const error = errorOf(() {
        callJob(jobs, JobCall("count a", 1, 1, "count", "counting", 20.seconds), CallContext.init, (JobWork w) => true,
            (out ToolResult early) => cast(ToolWork) work,
            (ToolWork w, bool ended, out Answered answered) => ToolResult("never"), () => new Exception("lost"));
    });
    assert(error == "the session is ending: no scan starts any more", error);
    assert(atomicLoad(work.closed));
}

@("callJob: a work at its end whose thread hasn't ended yet, answered whole, goes")
unittest
{
    import core.time : Duration;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();
    auto work = new TestWork; // finished: its answer is complete
    atomicStore(work.holds, true);
    scope (exit)
        atomicStore(work.holds, false);
    const result = callJob(jobs, JobCall("count a", 1, 1, "count", "counting", Duration.zero), CallContext.init,
        (JobWork w) => true, (out ToolResult early) => cast(ToolWork) work,
        (ToolWork w, bool ended, out Answered answered) {
            answered = Answered.whole;
            return ToolResult("counted");
        }, () => new Exception("lost"));
    assert(result.text == "counted");
    assert(jobs.length == 0, "answered whole: no call picks it up again, nor does it wait to idle");
}
