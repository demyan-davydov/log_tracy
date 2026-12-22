//! McpTasks: the tasks of MCP (the extension io.modelcontextprotocol/tasks of revision 2026-07-28,
//! docs/stories/mcp-stateless.md, stage 4) of one MCP session: a call of a tool that ran longer than the session
//! waits becomes one, answered at once by its task, its result asked for later by tasks/get. Not an investigation of
//! run_script, not a task of std.parallelism's TaskPool. It keeps the records of the tasks alone: the state, the
//! answer, the times and how to cancel the call; the call runs where it ran (mcp/running_calls). It starts no thread,
//! its clocks are parameters; thread-safe, its lock a leaf (a cancel is called outside it).
module mcp.mcp_tasks;

import core.time : Duration, MonoTime, minutes, seconds;
import mcp.json_rpc : ErrorCode, RequestError;
import mcp.time_text : minutesText, wallTimeText;
import std.datetime.systime : SysTime;
import std.json : JSONValue;

//! The values of the tasks of MCP: first guesses (decision 4 of the story), to be measured
struct TaskSettings
{
    //! a call that may become a task and runs longer becomes one: read by mcp/running_calls, which gives a call its
    //! time; kept here with the other numbers of the tasks
    Duration answerWithin = 10.seconds;
    Duration pollInterval = 2.seconds; //!< pollIntervalMs: how often the client is asked to look
    Duration keep = 10.minutes; //!< how long the result of a task is kept once its call ended
    size_t maxEnded = 32; //!< the most tasks kept ended: one more evicts the oldest, those fetched first
}

//! How the call of a task ended
enum TaskEnd : ubyte
{
    completed, //!< its tool answered, an error of the tool too (isError): the answer is its result
    failed, //!< an error of JSON-RPC (the server failed): the answer is that error
    cancelled, //!< tasks/cancel, or the session ended: no answer
}

//! How many tasks a session has
struct TaskCounts
{
    size_t running; //!< their calls go on
    size_t kept; //!< ended, their results kept
}

//! @brief The tasks of MCP of one session
final class McpTasks
{
    import core.sync.mutex : Mutex;

    private TaskSettings _settings;
    private Mutex _lock; // over _tasks; a leaf: nothing is called under it
    private Task[string] _tasks; // by taskId

    // One task: while its call runs, and once it ended, till its result expires
    private static final class Task
    {
        // Its moments on two clocks: *Mono on the clock of the process (what it is timed by), *Wall on the clock of the
        // wall (what the client is told)
        MonoTime started; // of its call
        Duration limit; // the longest its call runs, from `started`
        MonoTime createdMono;
        SysTime createdWall; // the moment of createdMono
        void delegate() nothrow cancel; // cancels its call; null once it ended
        TaskStatus status;
        JSONValue answer; // of an ended one: the result (completed) or the error (failed)
        MonoTime endedMono; // of an ended one
        SysTime endedWall; // the moment of endedMono; a working one is last updated the moment asked (lastUpdatedAt)
        bool fetched; // tasks/get gave its end
        void delegate() nothrow onFetched; // told once it is; null: none
        void delegate() nothrow onDropped; // told if its result goes before it is fetched (not expired); null: none

        bool ended() const pure nothrow @nogc
        {
            return status != TaskStatus.working;
        }
    }

    this(TaskSettings settings = TaskSettings.init)
    {
        _settings = settings;
        _lock = new Mutex;
    }

    //! @returns the values it keeps its tasks by
    TaskSettings settings() const pure nothrow @nogc
    {
        return _settings;
    }

    //! @brief A call becomes a task
    //! @param started - when the call started; `limit` - the longest it runs from then (Tool.taskLimit)
    //! @param cancel - cancels the call (tasks/cancel)
    //! @param now, wall - the time it becomes a task, on the clock of the process and the wall clock
    //! @param fetched - told once tasks/get gave its end, out of the lock; null: none
    //! @param dropped - told, out of the lock, if its result is let go before tasks/get gave it: evicted past
    //!   settings.maxEnded, or forgetAll; not when it expires (who shows it knows when: settings.keep); null: none
    //! @returns its taskId, a secret nobody can guess: tasks/get answers it at once
    string create(MonoTime started, Duration limit, void delegate() nothrow cancel, MonoTime now, SysTime wall,
        void delegate() nothrow fetched = null, void delegate() nothrow dropped = null)
    {
        import utils.secure_random : secureRandomId;

        auto task = new Task;
        task.started = started;
        task.limit = limit;
        task.createdMono = now;
        task.createdWall = wall;
        task.cancel = cancel;
        task.onFetched = fetched;
        task.onDropped = dropped;
        const id = secureRandomId();
        synchronized (_lock)
            _tasks[id] = task;
        return id;
    }

    //! @returns the task `id` at `now` as a result of MCP (its fields; with its result, its error once ended), without
    //!   resultType; marks an ended one fetched (told to its `fetched` the first time)
    //! @throws RequestError (invalidParams) for a task it doesn't know: never made, or expired, or of a session ended
    JSONValue get(string id, MonoTime now)
    {
        void delegate() nothrow tell;
        JSONValue fields;
        synchronized (_lock)
        {
            auto task = found(id, now);
            if (task.ended && !task.fetched)
            {
                task.fetched = true;
                tell = task.onFetched;
            }
            fields = fieldsOf(id, *task, now);
        }
        if (tell !is null)
            tell();
        return fields;
    }

    //! @brief Cancels the call of the task `id` (tasks/cancel): it ends as it can, most often cancelled; an ended
    //! task stays as it ended
    //! @throws RequestError (invalidParams) for a task it doesn't know
    void cancel(string id, MonoTime now)
    {
        void delegate() nothrow cancelCall;
        synchronized (_lock)
            cancelCall = (*found(id, now)).cancel;
        if (cancelCall)
            cancelCall();
    }

    //! @brief The call of the task `id` ended `how`, its answer `answer` (the result of the call if completed, the
    //! error of JSON-RPC if failed, nothing if cancelled) at `now` (`wall` on the wall clock); its result is kept
    //! settings.keep from then. A task forgotten meanwhile (its session ended) is let be
    void end(string id, TaskEnd how, JSONValue answer, MonoTime now, SysTime wall)
    {
        void delegate() nothrow[] dropped;
        synchronized (_lock)
        {
            auto task = id in _tasks;
            if (!task || (*task).ended)
                return;
            auto ending = *task;
            ending.status = statusAfter(how);
            ending.answer = how == TaskEnd.cancelled ? JSONValue(null) : answer;
            ending.endedMono = now;
            ending.endedWall = wall;
            ending.cancel = null;
            dropped = evictPastLimit();
        }
        tell(dropped);
    }

    //! @brief Forgets every task: their session ended. Those ended whose results were not fetched are told so
    //! (`dropped` of create); those running have no result to lose
    void forgetAll()
    {
        void delegate() nothrow[] dropped;
        synchronized (_lock)
        {
            foreach (task; _tasks)
                if (task.ended && !task.fetched && task.onDropped !is null)
                    dropped ~= task.onDropped;
            _tasks = null;
        }
        tell(dropped);
    }

    //! @throws RequestError (invalidParams) for a task `id` it doesn't know at `now` (tasks/update)
    void ensureKnown(string id, MonoTime now)
    {
        synchronized (_lock)
            found(id, now);
    }

    //! @brief Forgets the task `id`: one made for a call that ended before it became the task (its id never given)
    void drop(string id)
    {
        synchronized (_lock)
            _tasks.remove(id);
    }

    //! @returns how many tasks run and how many ended are kept at `now` (the expired ones forgotten)
    TaskCounts counts(MonoTime now)
    {
        synchronized (_lock)
        {
            forgetExpired(now);
            TaskCounts result;
            foreach (task; _tasks)
                ++(task.ended ? result.kept : result.running);
            return result;
        }
    }

    // @returns the task `id`, the expired ones forgotten at `now`; under _lock
    // @throws RequestError (invalidParams) for none
    private Task* found(string id, MonoTime now)
    {
        forgetExpired(now);
        auto task = id in _tasks;
        if (!task)
            throw new RequestError(ErrorCode.invalidParams, "Failed to retrieve task: Task not found or expired. "
                ~ "The result of a task is kept " ~ minutesText(_settings.keep) ~ " after its call ends; "
                ~ "the session could also be ended in Log Tracy, or Log Tracy restarted: call the tool again");
        return task;
    }

    // Tells each of `dropped`, out of the lock
    private static void tell(void delegate() nothrow[] dropped) nothrow
    {
        foreach (told; dropped)
            told();
    }

    // Forgets the ended tasks whose results expired at `now`; under _lock
    private void forgetExpired(MonoTime now)
    {
        string[] expired;
        foreach (id, task; _tasks)
            if (task.ended && now - task.endedMono >= _settings.keep)
                expired ~= id;
        foreach (id; expired)
            _tasks.remove(id);
    }

    // Keeps at most settings.maxEnded ended tasks: evicts the oldest, those fetched first; under _lock
    // @returns what to tell of those evicted unfetched (their `dropped`), out of the lock
    private void delegate() nothrow[] evictPastLimit()
    {
        void delegate() nothrow[] dropped;
        for (;;)
        {
            string oldest;
            const(Task)* oldestTask;
            size_t ended;
            foreach (id, ref task; _tasks)
            {
                if (!task.ended)
                    continue;
                ++ended;
                if (!oldestTask || (task.fetched && !oldestTask.fetched)
                    || (task.fetched == oldestTask.fetched && task.endedMono < oldestTask.endedMono))
                {
                    oldest = id;
                    oldestTask = &task;
                }
            }
            if (ended <= _settings.maxEnded)
                return dropped;
            if (!oldestTask.fetched && oldestTask.onDropped !is null)
                dropped ~= oldestTask.onDropped;
            _tasks.remove(oldest);
        }
    }

    // @returns the fields of the task `id` at `now`: those of Task of the extension, its result or error once ended
    private JSONValue fieldsOf(string id, const Task task, MonoTime now) const
    {
        JSONValue fields = ["taskId": id];
        fields["status"] = statusText(task.status);
        fields["createdAt"] = wallTimeText(task.createdWall);
        // while it works, its statusMessage is of `now` ("12 s so far"), and so is its update; once ended, its end
        fields["lastUpdatedAt"] = wallTimeText(task.ended ? task.endedWall : task.createdWall + (now - task.createdMono));
        // counted from its creation: while the call runs up to the end of its limit (or now, past it), then the
        // time it is kept
        const until = task.ended ? task.endedMono : later(task.started + task.limit, now);
        fields["ttlMs"] = (until - task.createdMono + _settings.keep).total!"msecs";
        fields["pollIntervalMs"] = _settings.pollInterval.total!"msecs";
        fields["statusMessage"] = statusMessage(task, now);
        if (task.status == TaskStatus.completed)
            fields["result"] = task.answer;
        if (task.status == TaskStatus.failed)
            fields["error"] = task.answer;
        return fields;
    }

    // @returns what the task says of itself at `now`, for the model or the user
    private string statusMessage(const Task task, MonoTime now) const
    {
        import std.format : format;

        const kept = "its result is kept " ~ minutesText(_settings.keep) ~ " after it ends";
        final switch (task.status)
        {
        case TaskStatus.working:
            return format!"The call runs, %s s so far of at most %s s; %s"((now - task.started).total!"seconds",
                task.limit.total!"seconds", kept);
        case TaskStatus.completed:
            return "The call ended; " ~ kept;
        case TaskStatus.failed:
            const message = "message" in task.answer.object;
            return "The call failed: " ~ (message ? message.str : "an error of the server");
        case TaskStatus.cancelled:
            return "The call was cancelled";
        }
    }
}

// Where a task is: its status of the extension, named so
private enum TaskStatus : ubyte
{
    working,
    completed,
    failed,
    cancelled,
}

private TaskStatus statusAfter(TaskEnd end) pure nothrow @nogc @safe
{
    final switch (end)
    {
    case TaskEnd.completed:
        return TaskStatus.completed;
    case TaskEnd.failed:
        return TaskStatus.failed;
    case TaskEnd.cancelled:
        return TaskStatus.cancelled;
    }
}

// @returns `status` as the extension writes it
private string statusText(TaskStatus status) pure @safe
{
    import std.conv : to;

    return status.to!string;
}

private MonoTime later(MonoTime a, MonoTime b) pure nothrow @nogc @safe
{
    return a > b ? a : b;
}

version (unittest)
{
    import core.time : msecs;
    import std.conv : to;
    import std.exception : collectException;

    private enum TaskSettings trial = TaskSettings.init;
    private SysTime wallStart()
    {
        import std.datetime.date : DateTime;
        import std.datetime.timezone : UTC;

        return SysTime(DateTime(2026, 12, 13, 10, 0, 0), UTC());
    }
    private void delegate() nothrow nothing() { return () {}; }
}

@("McpTasks: a task made is asked for at once: working, its times, how long it is kept, how often to look")
unittest
{
    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    const id = tasks.create(t0, 10.minutes, nothing, t0 + 10.seconds, wallStart);
    assert(id.length >= 32, "a secret nobody can guess: " ~ id);
    const task = tasks.get(id, t0 + 11.seconds);
    assert(task["taskId"].str == id && task["status"].str == "working", task.toString);
    assert(task["createdAt"].str == "2026-12-13T10:00:00.000+00:00");
    assert(task["lastUpdatedAt"].str == "2026-12-13T10:00:01.000+00:00",
        "while it works its statusMessage is of the moment asked, and so is its update: " ~ task.toString);
    assert(task["ttlMs"].integer == (10.minutes - 10.seconds + trial.keep).total!"msecs",
        "the call may run to its limit, then its result is kept: " ~ task.toString);
    assert(task["pollIntervalMs"].integer == TaskSettings.init.pollInterval.total!"msecs");
    assert(task["statusMessage"].str.length && "result" !in task.object);
    assert(tasks.counts(t0 + 11.seconds) == TaskCounts(1, 0));
}

@("McpTasks: an ended task gives its result, kept settings.keep after its end; then it is not found")
unittest
{
    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    const id = tasks.create(t0, 10.minutes, nothing, t0 + 10.seconds, wallStart);
    JSONValue result = ["content": [JSONValue(["type": "text", "text": "42"])]];
    tasks.end(id, TaskEnd.completed, result, t0 + 70.seconds, wallStart + 60.seconds);
    const task = tasks.get(id, t0 + 80.seconds);
    assert(task["status"].str == "completed" && task["result"]["content"][0]["text"].str == "42", task.toString);
    assert(task["lastUpdatedAt"].str == "2026-12-13T10:01:00.000+00:00");
    assert(task["ttlMs"].integer == (60.seconds + trial.keep).total!"msecs", "kept settings.keep after its end");
    assert(tasks.counts(t0 + 80.seconds) == TaskCounts(0, 1));
    const gone = t0 + 70.seconds + trial.keep;
    auto e = collectException!RequestError(tasks.get(id, gone));
    assert(e !is null && e.code == ErrorCode.invalidParams, "expired");
    assert(tasks.counts(gone) == TaskCounts(0, 0));
}

@("McpTasks: a failed task gives its error; a cancelled one nothing")
unittest
{
    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    const failed = tasks.create(t0, 1.minutes, nothing, t0, wallStart);
    tasks.end(failed, TaskEnd.failed, JSONValue(["code": JSONValue(-32_603), "message": JSONValue("broken")]), t0,
        wallStart);
    const f = tasks.get(failed, t0);
    assert(f["status"].str == "failed" && f["error"]["code"].integer == -32_603 && "result" !in f.object, f.toString);
    assert(f["statusMessage"].str.length, "a failed task says why");
    const cancelled = tasks.create(t0, 1.minutes, nothing, t0, wallStart);
    tasks.end(cancelled, TaskEnd.cancelled, JSONValue(null), t0, wallStart);
    const c = tasks.get(cancelled, t0);
    assert(c["status"].str == "cancelled" && "result" !in c.object && "error" !in c.object, c.toString);
}

@("McpTasks: cancel cancels the call of the task, which goes on till it ends; a task it doesn't know is refused")
unittest
{
    import core.atomic : atomicLoad, atomicStore;

    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    auto cancelled = new shared bool;
    const id = tasks.create(t0, 1.minutes, () nothrow { atomicStore(*cancelled, true); }, t0, wallStart);
    tasks.cancel(id, t0);
    assert(atomicLoad(*cancelled) && tasks.get(id, t0)["status"].str == "working", "cancelled once its call ends");
    foreach (call; [() { tasks.cancel("no-such", t0); }, () { tasks.get("no-such", t0); }])
    {
        auto e = collectException!RequestError(call());
        assert(e !is null && e.code == ErrorCode.invalidParams && e.msg.length);
    }
}

@("McpTasks: past settings.maxEnded the oldest ended task is evicted, one already fetched first")
unittest
{
    TaskSettings settings;
    settings.maxEnded = 2;
    auto tasks = new McpTasks(settings);
    const t0 = MonoTime.currTime;
    string[] ids;
    foreach (i; 0 .. 3)
    {
        ids ~= tasks.create(t0, 1.minutes, nothing, t0, wallStart);
        tasks.end(ids[$ - 1], TaskEnd.completed, JSONValue(["content": JSONValue(JSONValue[].init)]),
            t0 + (i + 1).seconds, wallStart);
        if (i == 1)
            tasks.get(ids[1], t0 + 2.seconds); // fetched: the first to go
    }
    assert(tasks.counts(t0 + 3.seconds) == TaskCounts(0, 2));
    assert(collectException!RequestError(tasks.get(ids[1], t0 + 3.seconds)) !is null, "the one fetched went");
    assert(tasks.get(ids[0], t0 + 3.seconds)["status"].str == "completed", "the older one not fetched stays");
}

@("McpTasks: a task whose call runs past its limit is kept while it runs")
unittest
{
    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    const id = tasks.create(t0, 1.minutes, nothing, t0, wallStart);
    const late = t0 + 1.minutes + trial.keep + 1.minutes;
    assert(tasks.get(id, late)["status"].str == "working");
    assert(tasks.counts(late) == TaskCounts(1, 0));
}

@("McpTasks: ensureKnown refuses a task it doesn't know; drop forgets one")
unittest
{
    auto tasks = new McpTasks;
    const t0 = MonoTime.currTime;
    const id = tasks.create(t0, 1.minutes, nothing, t0, wallStart);
    tasks.ensureKnown(id, t0);
    tasks.drop(id);
    assert(collectException!RequestError(tasks.ensureKnown(id, t0)) !is null);
    assert(tasks.counts(t0) == TaskCounts(0, 0));
}

@("McpTasks: the result of a task let go before the client fetched it is told: evicted past settings.maxEnded, or all at forgetAll; one fetched or running is not")
unittest
{
    TaskSettings settings;
    settings.maxEnded = 1;
    auto tasks = new McpTasks(settings);
    const t0 = MonoTime.currTime;
    string[] dropped;
    string make(string name)
    {
        return tasks.create(t0, 1.minutes, nothing, t0, wallStart, null, () nothrow { dropped ~= name; });
    }

    const a = make("a"), b = make("b"), c = make("c"), d = make("d");
    tasks.end(a, TaskEnd.completed, JSONValue(null), t0 + 1.seconds, wallStart);
    tasks.end(b, TaskEnd.completed, JSONValue(null), t0 + 2.seconds, wallStart);
    assert(dropped == ["a"], "a not fetched, evicted");
    tasks.get(b, t0 + 2.seconds);
    tasks.end(c, TaskEnd.completed, JSONValue(null), t0 + 3.seconds, wallStart);
    assert(dropped == ["a"], "b fetched: evicted without a word");
    tasks.forgetAll();
    assert(dropped == ["a", "c"], "c waited; d runs still: " ~ dropped.to!string);
    assert(tasks.counts(t0 + 3.seconds) == TaskCounts(0, 0), "none kept");
}
