//! ScriptTasks: the tasks of one session (docs/stories/scripts.md, the plan of tasks): a task is a scope
//! the model creates by a name and a goal, and every program of run_script runs in one; its fields are kept
//! in TaskFields by its id, its zones of logs in a LogZones of its own. A run holds its task from begin to
//! end; a task closed while a run of it goes on keeps its name taken until the last one ends, and its
//! fields are let go at once (the commit of that run is refused by TaskFields). Its logs are let go once no run
//! of it goes on (close or end tells the caller so, which lets them go: SessionLogs.release), so that the answer of
//! a run still going reads them. Thread-safe, its lock a leaf: TaskFields is called outside it.
module mcp.script_tasks;

import mcp.log_zones : LogZones;
import mcp.task_fields : Released, TaskFields;
import mcp.task_id : TaskId;
import std.datetime.systime : SysTime;

//! A task as a run of it holds it: what the run needs; its id and name don't change while it runs
struct TaskRun
{
    TaskId id;
    string name;
    LogZones zones; //!< of the task, shared by its runs: a run reads them as they are now, and gives them as it saves
}

//! A task as it is listed
struct TaskInfo
{
    TaskId id;
    string name;
    string goal;
    SysTime created;
    SysTime lastCalled; //!< SysTime.init: no program ran in it yet
}

//! The most characters of the goal of a task
enum size_t maxGoal = 300;

//! What ScriptTasks.close did
struct Closed
{
    bool found; //!< false: there is no such task, nothing was done
    Released released; //!< its fields let go and their bytes
    TaskId id; //!< the task's
    bool releaseLogsNow; //!< no run of it goes on: the caller lets its logs go now (else the last run to end says so)
}

//! @brief The tasks of one session. Thread-safe
final class ScriptTasks
{
    import core.sync.mutex : Mutex;

    private static final class Task
    {
        TaskInfo info;
        LogZones zones;
        size_t running; // runs begun and not ended
        bool closed;
    }

    private Mutex _lock;
    private TaskFields _fields;
    private SysTime delegate() _now;
    private Task[] _tasks; // in the order they were created, closed ones while a run of them goes on
    private uint _last; // the last id given

    //! @param fields - of the tasks: let go as a task is closed
    //! @param now - the time of a creation and a call; null: the clock
    this(TaskFields fields, SysTime delegate() now = null)
    {
        _lock = new Mutex;
        _fields = fields;
        _now = now;
    }

    //! @returns the store of the fields of the tasks, the one it was made over
    TaskFields fields() pure nothrow @nogc @safe
    {
        return _fields;
    }

    //! @returns the task made of `name` and `goal`
    //! @throws ToolError for a name not allowed or taken, a goal empty or too long
    TaskInfo create(string name, string goal)
    {
        import mcp.session : ToolError;
        import std.format : format;
        import std.json : JSONValue;
        import std.string : strip;

        TaskFields.checkName(name);
        if (goal.strip.length == 0)
            throw new ToolError("the goal is empty: say in one sentence what the task is to find out");
        if (goal.length > maxGoal)
            throw new ToolError(format!"the goal is too long: %s characters, at most %s; one sentence"(goal.length,
                maxGoal));
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (task; _tasks)
            if (task.info.name == name)
                throw new ToolError(task.closed
                    ? format!"task %s is closing: a program of it still runs; create it once it ends, or take another name"(
                        JSONValue(name).toString)
                    : format!"the name %s is taken by a task of this session (its goal: %s): run programs in it, or take another name"(
                        JSONValue(name).toString, task.info.goal));
        auto task = new Task;
        task.info = TaskInfo(TaskId(++_last), name, goal, now);
        task.zones = new LogZones;
        _tasks ~= task;
        return task.info;
    }

    //! @brief Checks there is a task `name` now, before a run waits for its turn (begin checks it again)
    //! @throws ToolError if there is none: the names of the tasks and how to create one
    void check(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (open(name) is null)
            throw missing(name);
    }

    //! @returns the task `name`, held by a run until end; the time of its call noted
    //! @throws ToolError if there is no such task: the names of the tasks and how to create one
    TaskRun begin(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto task = open(name);
        if (task is null)
            throw missing(name);
        ++task.running;
        task.info.lastCalled = now;
        return TaskRun(task.info.id, name, task.zones);
    }

    //! @brief Ends the run of `run` (begun by begin): a task closed meanwhile lets its name go after its last run
    //! @returns true if that was the last run of a task closed meanwhile: its logs are to be let go now
    bool end(TaskRun run)
    {
        import std.algorithm.mutation : remove;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (i, task; _tasks)
            if (task.info.id == run.id)
            {
                assert(task.running > 0, "a run ended twice");
                if (--task.running == 0 && task.closed)
                {
                    _tasks = _tasks.remove(i);
                    return true;
                }
                return false;
            }
        assert(false, "a run of no task");
    }

    //! @brief Closes the task `name`: its fields let go, its name free once no run of it goes on. The caller lets its
    //! logs go (SessionLogs.release) if `releaseLogsNow`; else the last run to end says so (end)
    //! @returns what was closed; `found` false if there is no such task
    Closed close(string name)
    {
        import std.algorithm.mutation : remove;

        Closed closed;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            auto task = open(name);
            if (task is null)
                return closed;
            task.closed = true;
            closed.found = true;
            closed.id = task.info.id;
            closed.releaseLogsNow = task.running == 0;
            if (task.running == 0)
                foreach (i, one; _tasks)
                    if (one is task)
                    {
                        _tasks = _tasks.remove(i);
                        break;
                    }
        }
        closed.released = _fields.release(closed.id); // outside the lock, a leaf
        return closed;
    }

    //! @returns the tasks open, in the order they were created
    TaskInfo[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        TaskInfo[] found;
        foreach (task; _tasks)
            if (!task.closed)
                found ~= task.info;
        return found;
    }

    //! @returns the names of the tasks open
    string[] names()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return openNames;
    }

    // The task `name` not closed; null if none. Under the lock
    private Task open(string name)
    {
        foreach (task; _tasks)
            if (task.info.name == name && !task.closed)
                return task;
        return null;
    }

    // The error of no task `name`: the names of the tasks and how to create one. Under the lock
    private Exception missing(string name)
    {
        import mcp.session : ToolError;
        import std.format : format;
        import std.json : JSONValue;

        const names = openNames;
        return new ToolError(format!"there is no task %s in this session: %s"(JSONValue(name).toString, names.length
            ? format!"the tasks: %-(%s, %); create another with create_task"(names)
            : "no task yet: create one with create_task (a name and its goal)"));
    }

    // The names of the tasks not closed. Under the lock
    private string[] openNames()
    {
        string[] found;
        foreach (task; _tasks)
            if (!task.closed)
                found ~= task.info.name;
        return found;
    }

    // The time now, by the clock given
    private SysTime now()
    {
        import std.datetime.systime : Clock;

        return _now is null ? Clock.currTime : _now();
    }
}

version (unittest)
{
    import core.time : seconds;
    import log_algebra.value : Datum, EngineValue = Value, Number, Scalar;
    import log_script.script_result : ScriptResult;
    import mcp.task_fields : FieldsCommit, TaskWrite;
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.datetime.timezone : UTC;
    import std.typecons : Nullable;

    // Tasks over fields of their own, at a time a test moves
    private struct Fixture
    {
        TaskFields fields;
        ScriptTasks tasks;
        SysTime* time;

        static Fixture make()
        {
            Fixture f;
            f.fields = new TaskFields;
            auto time = new SysTime;
            *time = SysTime.fromISOExtString("2026-12-11T10:00:00Z");
            f.time = time;
            f.tasks = new ScriptTasks(f.fields, () => *time);
            return f;
        }
    }

    private FieldsCommit oneField(string name)
    {
        return FieldsCommit(null, [TaskWrite(name, false, ScriptResult.of(EngineValue(Datum(Scalar(Number(1))))))]);
    }
}

@("ScriptTasks.create: a task of a name and a goal, listed in the order created, with the time")
unittest
{
    auto f = Fixture.make();
    const boot = f.tasks.create("boot", "why the ECU restarts after 10:40");
    *f.time += 5.seconds;
    const net = f.tasks.create("net", "what drops the connection");
    assert(boot.name == "boot" && boot.goal == "why the ECU restarts after 10:40" && boot.created == SysTime.fromISOExtString("2026-12-11T10:00:00Z"));
    assert(boot.id != net.id && boot.lastCalled == SysTime.init);
    const listed = f.tasks.list;
    assert(listed.length == 2 && listed[0].name == "boot" && listed[1].name == "net" && f.tasks.names == ["boot", "net"]);
}

@("ScriptTasks.create: a name not allowed or taken, a goal empty or too long, are refused")
unittest
{
    import std.array : replicate;

    auto f = Fixture.make();
    f.tasks.create("boot", "a goal");
    assert(errorOf({ f.tasks.create("boot", "another"); }).canFind("taken"));
    assert(errorOf({ f.tasks.create("no good", "a goal"); }).canFind("name"));
    assert(errorOf({ f.tasks.create("x", ""); }).canFind("goal"));
    assert(errorOf({ f.tasks.create("x", " \n "); }).canFind("goal"));
    assert(errorOf({ f.tasks.create("x", "g".replicate(maxGoal + 1)); }).canFind("goal"));
    assert(f.tasks.names == ["boot"]);
}

@("ScriptTasks.begin: the task held with its zones, its call noted; a task that is not there names the tasks")
unittest
{
    auto f = Fixture.make();
    const made = f.tasks.create("boot", "a goal");
    *f.time += 7.seconds;
    auto run = f.tasks.begin("boot");
    assert(run.id == made.id && run.name == "boot" && run.zones !is null);
    assert(f.tasks.begin("boot").zones is run.zones, "one zones of a task");
    assert(f.tasks.list[0].lastCalled == made.created + 7.seconds);
    const missing = errorOf({ f.tasks.begin("bot"); });
    assert(missing.canFind(`"bot"`) && missing.canFind("boot") && missing.canFind("create_task"), missing);
    auto empty = Fixture.make();
    const none = errorOf({ empty.tasks.begin("boot"); });
    assert(none.canFind("no task") && none.canFind("create_task"), none);
}

@("ScriptTasks: the zones of one task are not those of another")
unittest
{
    auto f = Fixture.make();
    f.tasks.create("a", "goal a");
    f.tasks.create("b", "goal b");
    f.tasks.begin("a").zones.give("/x.log", Nullable!int(120));
    assert(f.tasks.begin("b").zones.of("/x.log").isNull && f.tasks.begin("a").zones.of("/x.log").get == 120);
}

@("ScriptTasks.close: the fields are let go at once; the name is taken until the last run of it ends")
unittest
{
    auto f = Fixture.make();
    const made = f.tasks.create("boot", "a goal");
    assert(f.fields.commit(made.id, oneField("x")).ok);
    auto running = f.tasks.begin("boot");
    auto other = f.tasks.begin("boot");
    const closed = f.tasks.close("boot");
    assert(closed.found && closed.id == made.id && !closed.releaseLogsNow, "runs go on: its logs not yet");
    assert(f.fields.count == 0 && !f.fields.commit(made.id, oneField("y")).ok, "fields let go, a commit refused");
    assert(f.tasks.names.length == 0 && f.tasks.list.length == 0, "closed: not listed");
    assert(errorOf({ f.tasks.begin("boot"); }).canFind("no task"), "no new run of it");
    const closing = errorOf({ f.tasks.create("boot", "again"); });
    assert(closing.canFind("closing") && closing.canFind("still runs"), closing);
    assert(!f.tasks.end(other), "another run goes on");
    assert(f.tasks.end(running), "the last run of a task closed: its logs go now");
    const again = f.tasks.create("boot", "again");
    assert(again.id != made.id, "a new task, its fields apart");
    assert(f.fields.commit(again.id, oneField("x")).ok);
}

@("ScriptTasks.close: a task that is not there is false; a task with no run going lets its name go at once")
unittest
{
    auto f = Fixture.make();
    assert(!f.tasks.close("boot").found);
    f.tasks.create("boot", "a goal");
    assert(!f.tasks.end(f.tasks.begin("boot")), "not closed: its logs stay");
    assert(f.tasks.close("boot").releaseLogsNow, "no run goes on: its logs go now");
    assert(!f.tasks.close("boot").found, "closed already");
    f.tasks.create("boot", "a new goal");
}
