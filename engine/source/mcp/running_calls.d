//! RunningCalls: the calls of tools of one MCP session, from their start to their end. Each runs apart (StartCall)
//! and answers its request. One that may become a task of MCP (begin's taskLimit not zero: a tool that may, a client
//! that takes tasks) and gives no answer within TaskSettings.answerWithin becomes one (mcp/mcp_tasks): its request is
//! answered by the task at once, the id of the request is free again, and the answer of the call goes to the task.
//! end() cancels them all and waits for them. Of the protocol it knows the ids of requests (one call each at a time),
//! that a call answers by a result or an error of JSON-RPC (CallError: a failed task) and the fields of a task; the
//! session makes the answers (CallResponder) and marks them.
module mcp.running_calls;

import core.time : Duration, MonoTime;
import mcp.json_rpc : ErrorCode;
import mcp.mcp_tasks : McpTasks;
import std.json : JSONValue;
import std.typecons : Nullable;
import utils.alarms : Alarms;

//! Starts `call` to run apart from the thread of the session (its own thread by default)
alias StartCall = void delegate(void delegate() call);

//! Told of each call of a tool of a session: once it starts, before the tool runs, and once it ended (answered, or
//! cancelled and not answered), on the thread of the call; of its task, as each says (the thread of the call, of the
//! alarms, of a request)
interface CallObserver
{
    import mcp.call_journal : CallState;

    //! @param key - the call's own number, as text: one call each in the process (not the id of its request: a
    //!   request may take the id of one that became a task)
    //! @param client - who called, as caller.clientText names it; empty: a client without a name
    void callStarted(string key, string tool, string client, const JSONValue arguments);
    //! @param error - what the answer of a failed call says; of a cancelled one too, if its tool failed (the tool
    //!   runs to its end, its answer is not sent)
    //! @param result - the result of tools/call it answered, or would have if cancelled; null if the server failed
    void callEnded(string key, CallState state, string error, const JSONValue result);
    //! @brief The call `key` became a task of MCP: told before it ended, from the thread of the call or of the
    //! alarms, maybe twice
    void callBecameTask(string key);
    //! @brief The client fetched the result of the task of the call `key` (tasks/get), once; from the thread of the
    //! request
    void taskFetched(string key);
    //! @brief The result of the task of the call `key` was let go before the client fetched it (McpTasks evicted
    //! it, or the session ended: RunningCalls.end), once; from the thread of a call that ended or of end()
    void taskDropped(string key);
}

//! What became of a call: where its answer goes, whether it was cancelled. A call starts `running`; each change is
//! one compare-and-swap, so of "answered", "became a task" and "cancelled" only one happens first:
//!
//! | fate          | its answer goes        | made by                                                   |
//! |---------------|------------------------|-----------------------------------------------------------|
//! | running       | to its request         | begin                                                     |
//! | cancelled     | nowhere                | notifications/cancelled, end(), a call that didn't start  |
//! | task          | to its task            | its time passed (answerWithin), while running             |
//! | taskCancelled | its task ends cancelled| tasks/cancel, end(), while a task                         |
//! | answered      | went                   | the call returned, while running or a task                |
enum CallFate : ubyte
{
    running,
    cancelled,
    task,
    taskCancelled,
    answered,
}

//! An error of JSON-RPC a call answers by: the server failed (a bug), not the tool
struct CallError
{
    ErrorCode code;
    string message;
}

//! What a call answered
struct CallOutcome
{
    JSONValue result; //!< the result of tools/call; null if the server failed
    Nullable!CallError error; //!< set if the server failed
    string failure; //!< what a failed call says (an error of its tool, isError, or of the server); null if none
}

//! How a call answers its request: made by the session, which knows the protocol. One of them is called, once, from
//! the thread of the call or of the alarms
struct CallResponder
{
    void delegate(ref const CallOutcome outcome) answered; //!< by what the call answered
    //! by the task the call became: its fields (McpTasks.get), not marked as an answer of a task yet
    void delegate(JSONValue task) becameTask;
}

//! @brief A call of a tool running (begin): what a tool sees of it through CallContext
final class Call
{
    private shared CallFate _fate;
    private string _key; // the id of its request as text while it answers it; null once it became a task (under the
                         // lock of RunningCalls)
    private string _number; // its own number, as text: what the observer knows it by
    private Duration _taskLimit; // the longest it runs, if it may become a task; zero: never
    private MonoTime _started;
    private string _taskId; // written before it becomes a task
    private CallResponder _responder;

    //! @returns true once cancelled: nobody wants its answer any more (of its request, of its task). Any thread
    bool cancelled() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        const fate = atomicLoad(_fate);
        return fate == CallFate.cancelled || fate == CallFate.taskCancelled;
    }

    //! @brief Runs `send` (a message to its request: its progress) while the call answers its request: never after
    //! the task it became answered it. Any thread
    //! @returns false if it doesn't any more (a task, cancelled, answered): `send` didn't run
    bool whileAnswering(scope void delegate() send)
    {
        import core.atomic : atomicLoad;

        synchronized (this) // becoming a task changes the fate under it too
        {
            if (atomicLoad(_fate) != CallFate.running)
                return false;
            send();
            return true;
        }
    }
}

// How many calls began in the process: the number of the next (Call._number)
private shared ulong callsBegun;

//! @brief The calls of tools of one session (see the module). Any thread
final class RunningCalls
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;

    private McpTasks _tasks;
    private StartCall _startCall;
    private CallObserver _observer; // null: none
    private Alarms _alarms; // gives a call that may become a task its time
    private Mutex _lock; // over _running, _ended and the keys of the calls: the calls end on their own threads
    private Condition _callEnded;
    private bool[Call] _running;
    private bool _ended;

    //! @param tasks - where the calls that become tasks go, made by the owner of the session; its settings say how
    //!   long a call runs before it becomes one (TaskSettings.answerWithin)
    //! @param startCall - runs a call apart; null: on a thread of its own
    //! @param observer - told of the calls; null: none
    //! @param alarms - gives a call that may become a task its time; null: a thread of its own, made by the first
    this(McpTasks tasks, StartCall startCall = null, CallObserver observer = null, Alarms alarms = null)
    {
        import utils.alarms : AlarmThread;

        _tasks = tasks;
        _observer = observer;
        _startCall = startCall !is null ? startCall : (void delegate() call) {
            import core.thread : Thread;

            auto thread = new Thread(call);
            thread.isDaemon = true; // end() waits for it; a stuck call never keeps the program from exiting
            thread.start();
        };
        _alarms = alarms !is null ? alarms : new AlarmThread;
        _lock = new Mutex;
        _callEnded = new Condition(_lock);
    }

    //! @returns the tasks of the calls
    McpTasks tasks()
    {
        return _tasks;
    }

    //! @returns true once end() was called
    bool ended()
    {
        synchronized (_lock)
            return _ended;
    }

    //! @brief Begins a call of the request whose id is `key` (as text). Every call begun must be run (run()): end()
    //! waits for it till it returns
    //! @param taskLimit - the longest the call runs (Tool.taskLimit), if it may become a task; zero: it never does
    //! @param responder - answers its request
    //! @returns the call, or null once end() was called
    //! @throws RequestError (invalidRequest) if a call of `key` still answers its request
    Call begin(string key, Duration taskLimit, CallResponder responder)
    {
        import core.atomic : atomicFetchAdd;
        import mcp.json_rpc : RequestError;
        import std.conv : to;

        auto call = new Call;
        call._taskLimit = taskLimit;
        call._started = MonoTime.currTime;
        call._responder = responder;
        call._number = (atomicFetchAdd(callsBegun, 1) + 1).to!string;
        synchronized (_lock)
        {
            if (_ended)
                return null;
            foreach (other, _; _running)
                if (other._key == key)
                    throw new RequestError(ErrorCode.invalidRequest,
                        "A request with the id " ~ key ~ " is still running");
            call._key = key;
            _running[call] = true;
        }
        return call;
    }

    //! @brief Runs `call` (begin) apart: tells the observer of it (`tool`, `client`, `arguments` are for the observer
    //! alone),
    //! gets what it answers from `answer` and sends that where the fate of the call says; one that may become a task
    //! gets its time first. A call that couldn't start is counted out, cancelled
    //! @param answer - runs the tool and makes the answer of the call; an Error it throws (every Exception it
    //!   catches) is a bug: the call ends with an internal error all the same (its task fails), then the Error ends
    //!   the program (utils/fatal: it may leave a lock of a document held, a RecordHold's)
    void run(Call call, string tool, string client, JSONValue arguments, CallOutcome delegate() answer)
    {
        import core.atomic : cas;

        scope (failure)
        {
            cas(&call._fate, CallFate.running, CallFate.cancelled); // its time passing changes nothing
            countOut(call); // the call didn't start
        }
        if (call._taskLimit > Duration.zero)
            _alarms.after(_tasks.settings.answerWithin, () nothrow { becomeTask(call); });
        _startCall(() {
            import mcp.call_journal : CallState;

            scope (exit)
                countOut(call); // whatever happens, an Error too: end() waits for it
            tell(() => _observer.callStarted(call._number, tool, client, arguments));
            CallOutcome outcome;
            Throwable broken;
            try
                outcome = answer();
            catch (Throwable e) // an Error (answer catches every Exception): the call still ends, then the program
            {
                broken = e;
                outcome.error = CallError(ErrorCode.internalError, "Internal error of the server: " ~ e.msg);
                outcome.failure = outcome.error.get.message;
            }
            bool toTask;
            const cancelled = deliver(call, outcome, toTask);
            if (toTask)
                tell(() => _observer.callBecameTask(call._number)); // before its end, whenever the alarm told it
            tell(() => _observer.callEnded(call._number, cancelled ? CallState.cancelled : outcome.failure.length
                ? CallState.failed : CallState.done, outcome.failure, outcome.result));
            if (broken !is null)
            {
                import utils.fatal : dieOn;

                dieOn("an MCP call", broken);
                throw broken;
            }
        });
    }

    // Tells the observer, if there is one: what it throws is of what the user sees of a call, and keeps no call from
    // its answer
    private void tell(scope void delegate() told) nothrow
    {
        if (_observer is null)
            return;
        try
            told();
        catch (Exception)
        {
        }
    }

    //! @brief Cancels the call that answers the request `key` (notifications/cancelled); not one that became a task
    void cancel(string key)
    {
        import core.atomic : cas;

        synchronized (_lock)
            foreach (call, _; _running)
                if (call._key == key)
                    cas(&call._fate, CallFate.running, CallFate.cancelled);
    }

    //! @brief Cancels every call (those of tasks too: their tasks end cancelled) and waits for them to return; begins
    //! no call after it. The tasks are forgotten then: the results not fetched are told gone (taskDropped)
    void end()
    {
        import core.atomic : cas;

        _alarms.stop();
        synchronized (_lock)
        {
            _ended = true;
            foreach (call, _; _running)
                if (!cas(&call._fate, CallFate.running, CallFate.cancelled))
                    cas(&call._fate, CallFate.task, CallFate.taskCancelled);
            while (_running.length)
                _callEnded.wait();
        }
        _tasks.forgetAll();
    }

    //! @returns true while a call runs (one that answers its request too) or the result of a task is kept, at
    //!   `now`: the session has work, it is not idle. A call that answers its request counts too, on purpose: a
    //!   session whose call never returns (a tool that doesn't heed its cancel) then never ends by idle, but ending
    //!   it would only wait for that call anyway (end())
    bool keepsWork(MonoTime now)
    {
        synchronized (_lock)
            if (_running.length)
                return true;
        return _tasks.counts(now).kept != 0;
    }

    // Sends what `call` answered where its fate says; `toTask`: it was a task then. @returns true if it was cancelled
    // (nothing sent)
    private bool deliver(Call call, ref const CallOutcome outcome, out bool toTask)
    {
        import core.atomic : atomicLoad, cas;
        import mcp.mcp_tasks : TaskEnd;
        import std.datetime.systime : Clock;

        for (;;)
            final switch (atomicLoad(call._fate))
            {
            case CallFate.running:
                if (!cas(&call._fate, CallFate.running, CallFate.answered))
                    continue; // it became a task, or was cancelled, meanwhile
                call._responder.answered(outcome);
                return false;
            case CallFate.task:
                if (!cas(&call._fate, CallFate.task, CallFate.answered))
                    continue; // its task was cancelled meanwhile
                toTask = true;
                if (outcome.error.isNull)
                    _tasks.end(call._taskId, TaskEnd.completed, outcome.result, MonoTime.currTime, Clock.currTime);
                else
                {
                    const error = outcome.error.get;
                    _tasks.end(call._taskId, TaskEnd.failed, JSONValue(["code": JSONValue(cast(int) error.code),
                        "message": JSONValue(error.message)]), MonoTime.currTime, Clock.currTime);
                }
                return false;
            case CallFate.cancelled:
                return true;
            case CallFate.taskCancelled:
                toTask = true;
                _tasks.end(call._taskId, TaskEnd.cancelled, JSONValue(null), MonoTime.currTime, Clock.currTime);
                return true;
            case CallFate.answered:
                assert(false, "a call answers once");
            }
    }

    // The time of `call` passed: if it still runs, it becomes a task and its request is answered by the task. The
    // task is made first: tasks/get finds it as soon as its id is out, the call finds it as soon as it is a task.
    // The fate changes under the call's own lock: a message to its request sent before it (whileAnswering) goes
    // before the answer, none after
    private void becomeTask(Call call) nothrow
    {
        import core.atomic : atomicLoad, cas;
        import std.datetime.systime : Clock;

        try
        {
            if (atomicLoad(call._fate) != CallFate.running)
                return;
            const now = MonoTime.currTime;
            const id = _tasks.create(call._started, call._taskLimit, () nothrow {
                cas(&call._fate, CallFate.task, CallFate.taskCancelled);
            }, now, Clock.currTime, () nothrow { tellFetched(call); }, () nothrow { tellDropped(call); });
            auto created = _tasks.get(id, now);
            call._taskId = id;
            bool became;
            synchronized (call)
                became = cas(&call._fate, CallFate.running, CallFate.task);
            if (!became)
                return _tasks.drop(id); // it answered, or was cancelled, meanwhile
            synchronized (_lock)
                call._key = null; // before the answer: the client may use the id again at once
            tell(() => _observer.callBecameTask(call._number)); // the call may have ended meanwhile: run tells it too
            call._responder.becameTask(created);
        }
        catch (Exception)
        {
            // the answer of the task couldn't be sent: the transport is gone, the session ends with it
        }
    }

    // The client fetched the result of the task of `call`: to the observer
    private void tellFetched(Call call) nothrow
    {
        tell(() => _observer.taskFetched(call._number));
    }

    // The result of the task of `call` went unfetched: to the observer
    private void tellDropped(Call call) nothrow
    {
        tell(() => _observer.taskDropped(call._number));
    }

    // `call` ended: end() no longer waits for it. In a cleanup: plain calls only (ldc for Windows breaks on a
    // synchronized block there)
    private void countOut(Call call) nothrow
    {
        _lock.lock_nothrow();
        _running.remove(call);
        try
            _callEnded.notifyAll();
        catch (Exception)
        {
            // never: a condition signals or fails with an Error
        }
        _lock.unlock_nothrow();
    }
}

version (unittest)
{
    import std.functional : toDelegate;
    import utils.alarms : ManualAlarms;

    private void inline(void delegate() call)
    {
        call();
    }

    // What the requests of the calls of a test were answered
    private final class Answers
    {
        JSONValue[] results;
        CallError[] errors;
        JSONValue[] tasks;

        CallResponder responder()
        {
            return CallResponder((ref const CallOutcome outcome) {
                if (outcome.error.isNull)
                    results ~= outcome.result;
                else
                    errors ~= outcome.error.get;
            }, (JSONValue task) { tasks ~= task; });
        }
    }

    private CallOutcome said(string text)
    {
        return CallOutcome(JSONValue(["content": [JSONValue(["type": "text", "text": text])]]));
    }
}

@("RunningCalls: a call that answers within its time answers its request; its time passing after does nothing")
unittest
{
    import core.time : minutes;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), null, alarms);
    auto answers = new Answers;
    auto call = calls.begin("1", 1.minutes, answers.responder);
    calls.run(call, "t", null, JSONValue(null), () => said("done"));
    assert(answers.results.length == 1 && answers.results[0]["content"][0]["text"].str == "done");
    assert(alarms.fire() == 1 && answers.results.length == 1 && answers.tasks.length == 0, "answered once");
    assert(calls.tasks.counts(MonoTime.currTime).running == 0, "no task made");
}

@("RunningCalls: a call whose time passed becomes a task: its request answered by the task, its answer the task's")
unittest
{
    import core.time : minutes;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), null, alarms);
    auto answers = new Answers;
    auto call = calls.begin("1", 1.minutes, answers.responder);
    calls.run(call, "t", null, JSONValue(null), () {
        // the call runs long: its time passes while it runs, and another call takes the id of its request
        assert(call.whileAnswering({}), "it answers its request");
        assert(alarms.fire() == 1 && answers.tasks.length == 1, "answered by the task while it runs");
        assert(!call.whileAnswering({ assert(false, "nothing goes to its request after the task"); }));
        assert(!call.cancelled);
        auto again = calls.begin("1", Duration.zero, answers.responder);
        assert(again !is null, "the id of its request is free");
        calls.cancel("1"); // of the new call: not of the task
        assert(!call.cancelled && again.cancelled);
        calls.run(again, "t", null, JSONValue(null), () => said("again"));
        return said("long");
    });
    const task = answers.tasks[0];
    assert(task["status"].str == "working" && "resultType" !in task.object, "the session marks it: " ~ task.toString);
    assert(answers.results.length == 0, "the call cancelled is not answered, the task's call goes to its task");
    const got = calls.tasks.get(task["taskId"].str, MonoTime.currTime);
    assert(got["status"].str == "completed" && got["result"]["content"][0]["text"].str == "long", got.toString);
}

@("RunningCalls: a call that may not become a task gets no time; a call whose server failed is a failed task")
unittest
{
    import core.time : minutes;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), null, alarms);
    auto answers = new Answers;
    calls.run(calls.begin("1", Duration.zero, answers.responder), "t", null, JSONValue(null), () => said("short"));
    assert(alarms.fire() == 0);
    auto call = calls.begin("2", 1.minutes, answers.responder);
    calls.run(call, "t", null, JSONValue(null), () {
        alarms.fire();
        CallOutcome outcome;
        outcome.error = CallError(ErrorCode.internalError, "broken");
        outcome.failure = "broken";
        return outcome;
    });
    const got = calls.tasks.get(answers.tasks[0]["taskId"].str, MonoTime.currTime);
    assert(got["status"].str == "failed" && got["error"]["message"].str == "broken", got.toString);
    assert(got["error"]["code"].integer == ErrorCode.internalError);
    assert(answers.errors.length == 0, "the request was answered by the task");
}

@("RunningCalls: a call that couldn't start is counted out and cancelled: its time passing makes no task")
unittest
{
    import core.time : minutes;
    import std.exception : assertThrown;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, (void delegate() call) { throw new Exception("no thread"); }, null,
        alarms);
    auto answers = new Answers;
    auto call = calls.begin("1", 1.minutes, answers.responder);
    assertThrown(calls.run(call, "t", null, JSONValue(null), () => said("never")));
    assert(call.cancelled && !calls.keepsWork(MonoTime.currTime), "counted out: end() doesn't wait for it");
    assert(alarms.fire() == 1 && answers.tasks.length == 0 && answers.results.length == 0);
    auto again = calls.begin("1", Duration.zero, answers.responder);
    assert(again !is null, "the id of its request is free");
    assertThrown(calls.run(again, "t", null, JSONValue(null), () => said("never"))); // run, as every call begun

    alarms.failing = true; // no thread for the alarms either
    auto timeless = calls.begin("2", 1.minutes, answers.responder);
    assertThrown(calls.run(timeless, "t", null, JSONValue(null), () => said("never")));
    assert(timeless.cancelled);
    calls.end(); // returns: nothing is waited for
}

@("RunningCalls: a call whose tool throws an Error still ends: its task fails, its request is answered an error, then it is fatal")
unittest
{
    import utils.fatal : fatalsOf;

    const fatals = fatalsOf({ testCallWithError(); });
    assert(fatals.length == 2 && fatals[0].where == "an MCP call" && fatals[1].error.msg == "a bug");
}

version (unittest) private void testCallWithError()
{
    import core.time : minutes;
    import mcp.mcp_tasks : TaskSettings;
    import std.exception : assertThrown;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), null, alarms);
    auto answers = new Answers;
    assertThrown!Error(calls.run(calls.begin("1", 1.minutes, answers.responder), "t", null, JSONValue(null), () {
        alarms.fire(); // it became a task
        throw new Error("a bug");
        return said("never"); // @suppress(dscanner.suspicious.unreachable)
    }));
    const task = calls.tasks.get(answers.tasks[0]["taskId"].str, MonoTime.currTime);
    assert(task["status"].str == "failed" && task["error"]["code"].integer == ErrorCode.internalError, task.toString);

    assertThrown!Error(calls.run(calls.begin("2", 1.minutes, answers.responder), "t", null, JSONValue(null), () {
        throw new Error("a bug");
        return said("never"); // @suppress(dscanner.suspicious.unreachable)
    }));
    assert(answers.errors.length == 1 && answers.errors[0].code == ErrorCode.internalError, "its request answered");
    assert(alarms.fire() == 1 && answers.tasks.length == 1, "its time passing after makes no task");
    assert(!calls.keepsWork(MonoTime.currTime + 1.minutes + TaskSettings.init.keep), "nothing left running");
}

@("RunningCalls: the observer knows a call by its own number, not by the id of its request, which may come again")
unittest
{
    import core.time : minutes;
    import mcp.call_journal : CallState;

    static final class Seen : CallObserver
    {
        string[] started, ended;

        void callStarted(string key, string tool, string client, const JSONValue arguments)
        {
            started ~= key;
        }

        void callEnded(string key, CallState state, string error, const JSONValue result)
        {
            ended ~= key;
        }

        void callBecameTask(string key)
        {
        }

        void taskFetched(string key)
        {
        }

        void taskDropped(string key)
        {
        }
    }

    auto seen = new Seen;
    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), seen, alarms);
    auto answers = new Answers;
    calls.run(calls.begin("1", 1.minutes, answers.responder), "t", null, JSONValue(null), () {
        alarms.fire();
        calls.run(calls.begin("1", Duration.zero, answers.responder), "t", null, JSONValue(null), () => said("again"));
        return said("long");
    });
    assert(seen.started.length == 2 && seen.started[0] != seen.started[1], "two calls of request 1, two keys");
    assert(seen.ended == [seen.started[1], seen.started[0]]);
}

@("RunningCalls: the observer is told that a call became a task before it ended, once its result was fetched, and that one never fetched went with the end")
unittest
{
    import core.time : minutes;
    import mcp.call_journal : CallState;
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind, countUntil;
    import std.array : array;
    import std.conv : to;

    static final class Seen : CallObserver
    {
        string[] told;

        void callStarted(string key, string tool, string client, const JSONValue arguments)
        {
            told ~= "start " ~ client;
        }

        void callEnded(string key, CallState state, string error, const JSONValue result)
        {
            told ~= "end";
        }

        void callBecameTask(string key)
        {
            told ~= "task";
        }

        void taskFetched(string key)
        {
            told ~= "fetched";
        }

        void taskDropped(string key)
        {
            told ~= "dropped";
        }
    }

    auto seen = new Seen;
    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), seen, alarms);
    auto answers = new Answers;
    calls.run(calls.begin("1", 1.minutes, answers.responder), "t", "codex 0.9", JSONValue(null), () {
        alarms.fire();
        return said("long");
    });
    calls.run(calls.begin("2", 1.minutes, answers.responder), "t", "codex 0.9", JSONValue(null), () => said("short"));
    // "task" may be told twice (the alarm and the run), but before the end of its call
    const ended = seen.told.countUntil("end"), task = seen.told.countUntil("task");
    assert(task > 0 && task < ended && !seen.told[ended .. $].canFind("task"), seen.told.to!string);
    assert(seen.told.filter!(t => t != "task").array == ["start codex 0.9", "end", "start codex 0.9", "end"],
        seen.told.to!string);
    const taskId = answers.tasks[0]["taskId"].str;
    calls.tasks.get(taskId, MonoTime.currTime);
    calls.tasks.get(taskId, MonoTime.currTime);
    assert(seen.told[$ - 1] == "fetched" && seen.told[$ - 2] == "end", "fetched once: " ~ seen.told.to!string);
    calls.run(calls.begin("3", 1.minutes, answers.responder), "t", "codex 0.9", JSONValue(null), () {
        alarms.fire();
        return said("long");
    });
    calls.end();
    assert(seen.told[$ - 1] == "dropped", "the result never fetched went with the end: " ~ seen.told.to!string);
}

@("RunningCalls: an observer that throws keeps no call from its answer")
unittest
{
    import mcp.call_journal : CallState;

    static final class Broken : CallObserver
    {
        void callStarted(string key, string tool, string client, const JSONValue arguments)
        {
            throw new Exception("started");
        }

        void callEnded(string key, CallState state, string error, const JSONValue result)
        {
            throw new Exception("ended");
        }

        void callBecameTask(string key)
        {
        }

        void taskFetched(string key)
        {
        }

        void taskDropped(string key)
        {
        }
    }

    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), new Broken, new ManualAlarms);
    auto answers = new Answers;
    bool ran;
    calls.run(calls.begin("1", Duration.zero, answers.responder), "t", null, JSONValue(null), () {
        ran = true;
        return said("done");
    });
    assert(ran && !calls.keepsWork(MonoTime.currTime));
}

@("RunningCalls: tasks/cancel reaches a task's call, notifications/cancelled doesn't; keepsWork till its end expires")
unittest
{
    import core.time : minutes;
    import mcp.mcp_tasks : TaskSettings;

    auto alarms = new ManualAlarms;
    auto calls = new RunningCalls(new McpTasks, toDelegate(&inline), null, alarms);
    auto answers = new Answers;
    auto call = calls.begin("1", 1.minutes, answers.responder);
    calls.run(call, "t", null, JSONValue(null), () {
        alarms.fire();
        assert(calls.keepsWork(MonoTime.currTime), "a call runs");
        calls.cancel("1");
        assert(!call.cancelled, "notifications/cancelled doesn't reach a task");
        calls.tasks.cancel(answers.tasks[0]["taskId"].str, MonoTime.currTime);
        assert(call.cancelled, "tasks/cancel does");
        return said("late");
    });
    const taskId = answers.tasks[0]["taskId"].str;
    assert(calls.tasks.get(taskId, MonoTime.currTime)["status"].str == "cancelled");
    assert(calls.keepsWork(MonoTime.currTime), "its end is kept");
    assert(!calls.keepsWork(MonoTime.currTime + TaskSettings.init.keep), "till it expires");
    calls.end();
    assert(calls.begin("2", Duration.zero, answers.responder) is null, "no call after end");
}
