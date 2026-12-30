//! A program waiting for records: set.waitFirst({timeoutMs}), the first record of a set, waited for if it has
//! none yet. Each time the log has grown only what was written since is looked at (a range from there, of a cache
//! for that one run: TreeCache.ofTail), with the last record of the look before: it may have got more text. That alone
//! doesn't end the wait for the log, a new record does: while that record is unfinished it is looked at every lookAgain. A set cut before a
//! number is waited for till its last record is whole too, though no record more can be of it. The tree of that range
//! is no value of the program, and not counted in its uses: a set it is built on is not shared for it, read over those
//! records alone; the program's logs are let go while it waits (script_api.letLogsGo). The timeout of every wait of a program
//! is read here (timeoutOf): log.waitLoaded and log.waitRecords are of script_logs.
module log_script.script_wait;

import core.time : Duration, MonoTime, msecs, seconds;
import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated;
import log_algebra.core_error : badArgument, CoreErrorKind, CoreException;
import log_algebra.log_source : Direction;
import log_algebra.tree_cache : TreeCache;
import log_algebra.record_node : RecordNode;
import log_algebra.node_reading : caveatsOf, mayGain;
import log_algebra.value : RecordRef;
import log_script.script_api : guarded, JsRecords, letLogsGo, optionsOf, position, recordAt, ScriptRun;
import log_script.script_kinds : record;
import quickjs_ng;
import std.algorithm.comparison : min;
import std.typecons : Nullable;

//! The longest one wait of a program
package enum Duration longestWait = 60.seconds;

// How soon the last record is looked at again while it may get more text. A trial; longer than the pause between the looks of
// waitLog (mcp/tools/log_waits.pollSlice), so that a wait given up early is told from one whose part is out
private enum Duration lookAgain = 500.msecs;

//! @returns the timeout of a wait by its options, `options` empty or {timeoutMs} in milliseconds; the longest
//!   wait if left out. It was {timeout}: a duration is named with its unit, as durationMs and the other options in ms
//!   (2026-12-20, docs/stories/top-messages-pages.md)
//! @throws CoreException (badArgument) for other options or a timeout past the longest
package Duration timeoutOf(scope Value[] options, string op, string usage)
{
    if (options.length == 0)
        return longestWait;
    auto given = optionsOf(options[0], "{timeoutMs}", op, usage)["timeoutMs"];
    if (given.isUndefined)
        return longestWait;
    const ms = position(given, op, "the timeout in milliseconds", usage);
    if (ms > longestWait.total!"msecs")
        throw badArgument(op, "a wait is 60000 milliseconds at most", usage);
    return ms.msecs;
}

package Value waitFirstMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "waitFirst", (ref ScriptRun run) {
        enum op = "waitFirst", usage = "set.waitFirst(), set.waitFirst({timeoutMs: 30000}): milliseconds, 60000 at most";
        if (args.length > 1)
            throw badArgument(op, "it takes the options alone", usage);
        const timeout = timeoutOf(args, op, usage);
        if (self.node.sliced)
            throw badArgument(op, "a set cut by first, last or slice is not waited for: records written later move "
                ~ "what it takes", "wait for the set itself, the condition in where(): set.where(p).waitFirst()");
        return record(context, run, firstWaited(run, self.node, timeout, op));
    });
}

// The first record of `node`, the log of it waited for no longer than `timeout` while it has none; none if
// the time ran out or none can come
private Caveated!(Nullable!RecordRef) firstWaited(ref ScriptRun run, const RecordNode node, Duration timeout,
    string op)
{
    const id = node.log.log;
    const deadline = MonoTime.currTime + timeout;
    size_t looked; // the records before it were looked at, and are whole
    bool over; // the time is out, or no more records come: the last look
    for (bool first = true;; first = false)
    {
        const snapshot = run.host.logs.of(id, op).reading.snapshot;
        // The last record while it may get more text counts for one to come: it may yet be of the set
        const settled = run.host.logs.of(id, op).settled(snapshot);
        const gains = mayGain(node, settled ? snapshot : snapshot - 1);
        if (first && !gains)
            throw badArgument(op, "the set can't grow: it is of records found already (snapshot(), a field kept of a snapshot, "
                ~ "a group, timeRange, timeRangeBootMs of a log whose time is since boot, within, precededBy and the like, "
                ~ "spans.starts() and ends()) or before a record",
                "wait for a set of the log: "
                ~ "log.records().where(p).after(r).waitFirst()");
        const found = looked == 0 ? recordAt(run, node, 0, op) : firstSince(run, node, looked, op);
        const left = deadline - MonoTime.currTime;
        if (!found.value.isNull || !gains || over || left <= Duration.zero)
            return found;
        if (run.host.waitLog is null)
            throw badArgument(op, "this run waits for no logs", "set.at(0): the first record the set has");
        looked = snapshot > 0 ? snapshot - 1 : 0;
        letLogsGo(run);
        Duration rest = left;
        do
        {
            const part = settled ? rest : min(rest, lookAgain), from = MonoTime.currTime;
            // Given up before its part is out: the log won't grow any more
            over = !run.host.waitLog(id, Nullable!size_t(snapshot + 1), part) && MonoTime.currTime - from < part;
            rest = deadline - MonoTime.currTime;
        }
        while (rest > Duration.zero && !readAnew(run, id, op));
    }
}

// Reads the log let go for a wait; false if the app was too busy to give it, which is no reason to end the wait
private bool readAnew(ref ScriptRun run, DocumentId log, string op)
{
    try
        run.host.logs.of(log, op);
    catch (CoreException e)
    {
        if (e.error.kind != CoreErrorKind.cancelled || run.host.stop.requested)
            throw e;
        return false;
    }
    return true;
}

// The first record of `node` written from the number `from` on
private Caveated!(Nullable!RecordRef) firstSince(ref ScriptRun run, const RecordNode node, size_t from, string op)
{
    auto source = run.host.logs.of(node.log.log, op);
    // asked again and again, never a value: not counted as built on `node`, which stays as before the wait
    const tail = RecordNode.range(node, from, ulong.max);
    const found = source.scanTree(tail, TreeCache.ofTail(run.uses), 1, Direction.forward, op);
    Nullable!RecordRef record_;
    if (found.numbers.length)
        record_ = RecordRef(found.reading.log, found.numbers.at(0));
    return Caveated!(Nullable!RecordRef)(record_, caveatsOf(tail, found.reading));
}
