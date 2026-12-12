//! ScriptTasks: the tasks of one session (docs/stories/scripts.md, the plan of tasks): a task is a scope
//! the model creates by a name and a goal, and every program of run_script runs in one; its fields are kept
//! in TaskFields by its id, its zones of logs in a LogZones of its own. A run holds its task from begin to
//! end; a task closed while a run of it goes on keeps its name taken until the last one ends, and its
//! fields are let go at once (the commit of that run is refused by TaskFields). It alone closes a task: its logs are
//! let go by it too (the delegate releaseLogs: SessionLogs.release in a session), once no run of it goes on, so that
//! the answer of a run still going reads them: by close if none goes on, else by the end of the last one. So does one
//! log a task lets go apart from the others (closeLog, close_log: the delegate releaseLog). Letting
//! logs go may wait for the store's thread (a busy window): ScriptTasks does it outside its lock, on the thread of
//! close or end, and end is called where a wait may be (mcp/run_script: out of the queue of the scans).
//! Thread-safe, its lock a leaf: TaskFields, releaseLogs and releaseLog are called outside it.
module mcp.script_tasks;

import mcp.log_info : LogInfo;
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

//! The most characters of the name of a task
enum size_t maxTaskName = 64;

//! What a name of a task may hold, as said to the model: in taskNameFault and in the schemas that take a name
enum string taskNameChars = "letters, digits, _, spaces and - . : ( ); a letter, a digit or _ first";

//! The schema of an argument of the name of a task, an object of JSON as text: its description `description`
string taskNameSchema(string description)
{
    import std.format : format;
    import std.json : JSONValue;

    return format!`{"type": "string", "maxLength": %s, "description": %s}`(maxTaskName,
        JSONValue(description).toString);
}

//! @returns `name` quoted as a string of JSON, for texts to the model: a name may hold spaces and ':'
//!   (taskNameFault), so it is told from the words around it only quoted
string quoted(string name)
{
    import std.json : JSONValue;

    return JSONValue(name).toString;
}

//! @returns `names` each quoted (quoted), joined by ", "
string quotedNames(const string[] names)
{
    import std.algorithm.iteration : map;
    import std.array : join;

    return names.map!quoted.join(", ");
}

//! @returns why `name` is not a name of a task; null if it is one. Not a name of a field (TaskFields.checkName: an
//!   identifier of JS, `task.errors`): a task is named only in arguments, so it may read as words: letters, digits,
//!   _, spaces and - . : ( ), a letter, a digit or _ first, no space last (two names that look the same are one)
string taskNameFault(string name)
{
    import std.format : format;
    import std.json : JSONValue;
    import std.range : walkLength;
    import std.uni : isAlpha, isNumber;
    import std.utf : UTFException, validate;

    const fault = format!"the name %s is not allowed: %s, no space last; at most %s characters"(quoted(name),
        taskNameChars, maxTaskName);
    try
        validate(name); // the loop below decodes: a name that is not UTF-8 is refused, not thrown
    catch (UTFException)
        return fault;
    static bool word(dchar c) => c.isAlpha || c.isNumber || c == '_';
    const length = name.walkLength;
    bool good = length >= 1 && length <= maxTaskName;
    size_t i;
    foreach (dchar c; name)
    {
        good = good && (i == 0 ? word(c) : word(c) || c == ' ' || c == '-' || c == '.' || c == ':' || c == '('
            || c == ')');
        ++i;
    }
    good = good && name[$ - 1] != ' ';
    return good ? null : fault;
}

//! @throws ToolError if `name` is not a name of a task (taskNameFault)
void checkTaskName(string name)
{
    import mcp.session : ToolError;

    if (const why = taskNameFault(name))
        throw new ToolError(why);
}

//! What ScriptTasks.close did
struct Closed
{
    bool found; //!< false: there is no such task, nothing was done
    TaskId id; //!< the task's
    Released fieldsReleased; //!< how many of its fields were let go, and their bytes
    LogInfo[] logs; //!< its logs let go now; none while a run of it goes on (logsAfterRun)
    bool logsAfterRun; //!< a run of it goes on: its logs are let go as the last one ends
}

//! Lets the logs of the task `task` go (SessionLogs.release): called once per task, when it is closed and no run of it
//! goes on, outside the lock of ScriptTasks; `name` for the texts of what happened to them later. It may wait for the
//! store's thread. @returns the logs let go
alias ReleaseLogs = LogInfo[] delegate(TaskId task, string name);

//! Lets the log `log` of the task `task` go (SessionLogs.releaseOne, close_log), the task open: called when no run of it
//! goes on, outside the lock of ScriptTasks; `taskName` for the texts of what happened to it later. It may wait for the
//! store's thread. A log no longer there is left alone, not an error: end lets several go in a row.
//! @returns true if no task holds the log any more
alias ReleaseLog = bool delegate(TaskId task, uint log, string taskName);

//! What ScriptTasks.closeLog did: one of four
enum LogClosing
{
    taskNotOpen, //!< no open task has the id: nothing done
    afterRun, //!< a run of it goes on: the log is let go as the last one ends
    letGo, //!< its hold went now, and no task holds the log any more
    released, //!< its hold went now (or was gone already); the log may be there still: held by another, or by it again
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
        uint[] closing; // its logs close_log let go while a run went on: let go as the last one ends
    }

    private Mutex _lock;
    private TaskFields _fields;
    private ReleaseLogs _releaseLogs;
    private ReleaseLog _releaseLog;
    private SysTime delegate() _now;
    private Task[] _tasks; // in the order they were created, closed ones while a run of them goes on
    private uint _last; // the last id given

    //! @param fields - of the tasks: let go as a task is closed
    //! @param releaseLogs - lets the logs of a task go once it is closed and no run of it goes on: called outside the
    //!   lock, on the thread of close or end; null: the tasks hold no logs
    //! @param releaseLog - lets one log of an open task go (closeLog) once no run of it goes on: called outside the
    //!   lock, on the thread of closeLog or end; null: close_log is refused
    //! @param now - the time of a creation and a call; null: the clock
    this(TaskFields fields, ReleaseLogs releaseLogs, ReleaseLog releaseLog = null, SysTime delegate() now = null)
    {
        _lock = new Mutex;
        _fields = fields;
        _releaseLogs = releaseLogs;
        _releaseLog = releaseLog;
        _now = now;
    }

    //! @returns the id of the task `name`
    //! @throws ToolError if there is no such task, naming those there are
    TaskId idOf(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto task = open(name);
        if (task is null)
            throw missing(name);
        return task.info.id;
    }

    //! @brief The task `task` lets its log `log` go (close_log): now if no run of it goes on, else as the last one ends
    //! (end); the task closed after this call, while a run goes on, close lets the log go with the others. By its id,
    //! not its name: the task close_log checked holds the log, and a task closed since and made again under its name
    //! is another; an id no open task has is told (taskNotOpen), not an error: to a caller that has just found the id
    //! (idOf), the task was closed since, and its logs go with it. Whether the task holds the log is not checked here
    //! @throws ToolError if this session lets no log go alone (no releaseLog)
    LogClosing closeLog(TaskId task, uint log)
    {
        import mcp.session : ToolError;
        import std.algorithm.searching : canFind;

        if (_releaseLog is null)
            throw new ToolError("this session lets no log go apart from its task: close_task lets them all go");
        string name;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            auto found = openById(task);
            if (found is null)
                return LogClosing.taskNotOpen;
            if (found.running > 0)
            {
                if (!found.closing.canFind(log))
                    found.closing ~= log;
                return LogClosing.afterRun;
            }
            name = found.info.name;
        }
        // Outside the lock: it may wait for the store's thread
        return _releaseLog(task, log, name) ? LogClosing.letGo : LogClosing.released;
    }

    //! @brief The task `task` took the log `log` (SessionLogs.onTaken): a close_log of it waiting for a run of the task
    //! is dropped, the later take wins. Nothing for a task not there or a log not waiting
    void taken(TaskId task, uint log) nothrow
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        foreach (t; _tasks)
            if (t.info.id == task)
            {
                const at = t.closing.countUntil(log);
                if (at >= 0)
                    t.closing = t.closing.remove(at);
                return;
            }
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

        checkTaskName(name);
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
                        quoted(name))
                    : format!"the name %s is taken by a task of this session (its goal: %s): run programs in it, or take another name"(
                        quoted(name), task.info.goal));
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

    //! @brief Ends the run of `run` (begun by begin): the last run of a task closed meanwhile lets its name and its
    //! logs go (releaseLogs); the last run of an open task, the logs close_log let go meanwhile (releaseLog). It may
    //! wait for that: not to be called where no wait may be (the queue of the scans)
    void end(TaskRun run)
    {
        import std.algorithm.mutation : remove;

        bool last;
        uint[] closing; // the logs close_log let go while a run went on, the task open
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            last = () {
                foreach (i, task; _tasks)
                    if (task.info.id == run.id)
                    {
                        assert(task.running > 0, "a run ended twice");
                        if (--task.running > 0)
                            return false;
                        if (!task.closed)
                        {
                            closing = task.closing;
                            task.closing = null;
                            return false;
                        }
                        _tasks = _tasks.remove(i);
                        return true;
                    }
                assert(false, "a run of no task");
            }();
        }
        // Outside the lock: they may wait for the store's thread
        if (last && _releaseLogs !is null)
            _releaseLogs(run.id, run.name);
        foreach (log; closing)
            _releaseLog(run.id, log, run.name);
    }

    //! @brief Closes the task `name`: its fields let go; its name free and its logs let go (releaseLogs) now if no run
    //! of it goes on, else as the last one ends (end). It may wait for letting the logs go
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
            closed.logsAfterRun = task.running > 0;
            if (task.running == 0)
                foreach (i, one; _tasks)
                    if (one is task)
                    {
                        _tasks = _tasks.remove(i);
                        break;
                    }
        }
        closed.fieldsReleased = _fields.release(closed.id); // outside the lock, a leaf
        if (!closed.logsAfterRun && _releaseLogs !is null)
            closed.logs = _releaseLogs(closed.id, name); // outside the lock: it may wait for the store's thread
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

    //! @returns the tasks closed while a run of theirs goes on, in the order they were created: they hold their logs till
    //! the last run ends (close)
    TaskInfo[] closing()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        TaskInfo[] found;
        foreach (task; _tasks)
            if (task.closed) // one closed stays only while a run of it goes on (close, end)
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

    // The task of the id `id` not closed, null if none. Under the lock
    private Task openById(TaskId id)
    {
        foreach (task; _tasks)
            if (task.info.id == id && !task.closed)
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
        return new ToolError(format!"there is no task %s in this session: %s"(quoted(name), names.length
            ? format!"the tasks: %s; create another with create_task"(quotedNames(names))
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

    // Tasks over fields of their own, at a time a test moves; the logs let go are noted (`released`, by the name of
    // the task), each task holding one log, its id the task's
    private struct Fixture
    {
        TaskFields fields;
        ScriptTasks tasks;
        SysTime* time;
        string[]* released;
        string[]* closedLogs; // "task:log", as close_log let them go
        bool* stillHeld; // what close_log's release says: another task holds the log still

        static Fixture make()
        {
            import domain.document_id : DocumentId;

            Fixture f;
            f.fields = new TaskFields;
            auto time = new SysTime;
            *time = SysTime.fromISOExtString("2026-12-11T10:00:00Z");
            f.time = time;
            auto released = new string[][](1).ptr; // apart from the fixture, which is copied
            f.released = released;
            auto closedLogs = new string[][](1).ptr;
            f.closedLogs = closedLogs;
            auto stillHeld = new bool;
            f.stillHeld = stillHeld;
            f.tasks = new ScriptTasks(f.fields, (TaskId task, string name) {
                *released ~= name;
                return [LogInfo(DocumentId(task.id))];
            }, (TaskId task, uint log, string name) {
                import std.conv : to;

                *closedLogs ~= name ~ ":" ~ log.to!string;
                return !*stillHeld;
            }, () => *time);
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
    assert(errorOf({ f.tasks.create("no/good", "a goal"); }).canFind("name"));
    assert(errorOf({ f.tasks.create("x", ""); }).canFind("goal"));
    assert(errorOf({ f.tasks.create("x", " \n "); }).canFind("goal"));
    assert(errorOf({ f.tasks.create("x", "g".replicate(maxGoal + 1)); }).canFind("goal"));
    assert(f.tasks.names == ["boot"]);
}

@("quotedNames: each name quoted as JSON, joined by commas")
unittest
{
    assert(quoted(`log: "a" (1)`) == `"log: \"a\" (1)"`, quoted(`log: "a" (1)`));
    assert(quotedNames(["a b", "c:d"]) == `"a b", "c:d"`, quotedNames(["a b", "c:d"]));
    assert(quotedNames([]) == "");
}

@("taskNameSchema: the limit of a name and the description given")
unittest
{
    import std.json : parseJSON;

    const schema = parseJSON(taskNameSchema(`a "name"`));
    assert(schema["maxLength"].integer == maxTaskName && schema["description"].str == `a "name"`);
}

@("checkTaskName: letters, digits, _, spaces, - . : ( ); a letter, a digit or _ first, no space last; at most 64")
unittest
{
    import std.array : replicate;

    foreach (good; ["a", "errors", "_x", "1st", "boot-check", "v1.2", "ecu:CU7", "timeouts (CU7)",
            "find the timeouts", "ошибки", "a".replicate(maxTaskName)])
        checkTaskName(good);
    foreach (bad; ["", " a", "a ", "-a", ".a", "(a)", "a/b", "a\\b", "a\nb", "a\tb", "a,b", `a"b`,
            "a\xFF", "\xC3", "a".replicate(maxTaskName + 1)]) // not UTF-8 too: refused, not thrown as it decodes
        assert(errorOf({ checkTaskName(bad); }).canFind("name"), bad);
}

@("ScriptTasks: a task name with spaces and signs is created, found and closed by it")
unittest
{
    auto f = Fixture.make();
    const made = f.tasks.create("timeouts (CU7): boot-1.2", "a goal");
    assert(made.name == "timeouts (CU7): boot-1.2" && f.tasks.names == ["timeouts (CU7): boot-1.2"]);
    assert(f.tasks.close("timeouts (CU7): boot-1.2").found);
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
    assert(missing.canFind(`"bot"`) && missing.canFind(`the tasks: "boot"`) && missing.canFind("create_task"), missing);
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
    assert(closed.found && closed.id == made.id && closed.logsAfterRun && closed.logs.length == 0, "runs go on");
    assert(f.released.length == 0, "its logs not yet");
    assert(f.fields.count == 0 && !f.fields.commit(made.id, oneField("y")).ok, "fields let go, a commit refused");
    assert(f.tasks.names.length == 0 && f.tasks.list.length == 0, "closed: not listed");
    assert(errorOf({ f.tasks.begin("boot"); }).canFind("no task"), "no new run of it");
    const closing = errorOf({ f.tasks.create("boot", "again"); });
    assert(closing.canFind("closing") && closing.canFind("still runs"), closing);
    f.tasks.end(other);
    assert(f.released.length == 0, "another run goes on");
    f.tasks.end(running);
    assert(*f.released == ["boot"], "the last run of a task closed lets its logs go");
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
    f.tasks.end(f.tasks.begin("boot"));
    assert(f.released.length == 0, "not closed: its logs stay");
    const closed = f.tasks.close("boot");
    assert(!closed.logsAfterRun && closed.logs.length == 1 && *f.released == ["boot"], "no run goes on: its logs go now");
    assert(!f.tasks.close("boot").found && f.released.length == 1, "closed already");
    f.tasks.create("boot", "a new goal");
}

@("ScriptTasks.idOf: the id of a task by its name; a name no task has is an error naming it")
unittest
{
    auto f = Fixture.make();
    const boot = f.tasks.create("boot", "a goal");
    assert(f.tasks.idOf("boot") == boot.id);
    assert(errorOf({ f.tasks.idOf("bot"); }).canFind("there is no task \"bot\""));
}

@("ScriptTasks.closing: a task closed while its run goes on, until the run ends; an open one or one closed idle is not")
unittest
{
    auto f = Fixture.make();
    f.tasks.create("boot", "a goal");
    f.tasks.create("idle", "a goal");
    f.tasks.create("net", "a goal");
    auto run = f.tasks.begin("boot");
    f.tasks.close("boot");
    f.tasks.close("idle");
    const closing = f.tasks.closing;
    assert(closing.length == 1 && closing[0].name == "boot", "net open, idle gone");
    f.tasks.end(run);
    assert(f.tasks.closing.length == 0, "its run ended: gone");
}

@("ScriptTasks.closeLog: an id no open task has does nothing; no run going, the log let go at once (or released, held by another); a run going, once the last run ends")
unittest
{
    auto f = Fixture.make();
    const boot = f.tasks.create("boot", "a goal");
    const none = f.tasks.closeLog(TaskId(99), 3);
    assert(none == LogClosing.taskNotOpen && f.closedLogs.length == 0, "an id no open task has");

    const now = f.tasks.closeLog(boot.id, 3);
    assert(now == LogClosing.letGo && *f.closedLogs == ["boot:3"]);
    *f.stillHeld = true;
    const kept = f.tasks.closeLog(boot.id, 5);
    assert(kept == LogClosing.released && *f.closedLogs == ["boot:3", "boot:5"], "another task holds it still");
    *f.stillHeld = false;
    *f.closedLogs = ["boot:3"];

    auto first = f.tasks.begin("boot");
    auto second = f.tasks.begin("boot");
    const later = f.tasks.closeLog(boot.id, 4);
    assert(later == LogClosing.afterRun && *f.closedLogs == ["boot:3"], "a run reads it");
    f.tasks.closeLog(boot.id, 4); // asked twice: let go once
    f.tasks.end(first);
    assert(*f.closedLogs == ["boot:3"], "another run goes on");
    f.tasks.end(second);
    assert(*f.closedLogs == ["boot:3", "boot:4"] && f.released.length == 0, "the last run ended: that log alone");
    f.tasks.end(f.tasks.begin("boot"));
    assert(*f.closedLogs == ["boot:3", "boot:4"], "let go once");
}

@("ScriptTasks.closeLog: by the id of the task checked: one closed (told not open, not thrown) and its name taken again lets nothing of the new one go")
unittest
{
    auto f = Fixture.make();
    const old = f.tasks.create("boot", "a goal");
    f.tasks.close("boot");
    f.tasks.create("boot", "again");
    auto run = f.tasks.begin("boot"); // the new task's run, which may hold the log
    const closing = f.tasks.closeLog(old.id, 4);
    assert(closing == LogClosing.taskNotOpen, "the task checked is gone: its logs go with it");
    f.tasks.end(run);
    assert(f.closedLogs.length == 0, "the new task keeps its logs");
}

@("ScriptTasks.taken: a log taken again while its close_log waits for the run stays; another task's take changes nothing")
unittest
{
    auto f = Fixture.make();
    const boot = f.tasks.create("boot", "a goal");
    const net = f.tasks.create("net", "a goal");
    auto run = f.tasks.begin("boot");
    f.tasks.closeLog(boot.id, 4);
    f.tasks.closeLog(boot.id, 5);
    f.tasks.taken(net.id, 5); // not the task that closes it
    f.tasks.taken(boot.id, 4); // the run opened it again after close_log
    f.tasks.end(run);
    assert(*f.closedLogs == ["boot:5"], "the log taken again is kept");
}

@("ScriptTasks.closeLog: a task closed while its log waits for its run lets all its logs go once, as close does")
unittest
{
    auto f = Fixture.make();
    const boot = f.tasks.create("boot", "a goal");
    auto run = f.tasks.begin("boot");
    assert(f.tasks.closeLog(boot.id, 4) == LogClosing.afterRun);
    f.tasks.close("boot");
    f.tasks.end(run);
    assert(*f.released == ["boot"] && f.closedLogs.length == 0, "its logs let go by the close, that one with them");
}

@("ScriptTasks: the logs of a task are let go outside its lock, on the thread of close or of the last end")
unittest
{
    import core.thread : Thread;
    import domain.document_id : DocumentId;

    auto fields = new TaskFields;
    ScriptTasks tasks;
    bool[] free; // whether another thread found the lock free, at each release
    tasks = new ScriptTasks(fields, (TaskId task, string name) {
        bool got;
        auto other = new Thread({
            got = tasks._lock.tryLock(); // the lock is recursive: only another thread tells it is held
            if (got)
                tasks._lock.unlock();
        });
        other.start();
        other.join();
        free ~= got;
        return [LogInfo(DocumentId(task.id))];
    });
    tasks.create("a", "a goal");
    tasks.close("a");
    tasks.create("b", "a goal");
    auto run = tasks.begin("b");
    tasks.close("b");
    tasks.end(run);
    assert(free == [true, true], "by close, then by the last end");
}

@("ScriptTasks: with no one to let logs go (null) a task closes all the same")
unittest
{
    auto tasks = new ScriptTasks(new TaskFields, null);
    tasks.create("a", "a goal");
    auto run = tasks.begin("a");
    const closed = tasks.close("a");
    assert(closed.found && closed.logsAfterRun && closed.logs.length == 0);
    tasks.end(run);
    tasks.create("a", "again");
}
