//! What the program does with an `Error` (a bug: an assert, a range, the memory) where it can't go on: a lock
//! of another thread may be left held, and the program would hang without a word on its next take. The `Error`
//! is logged and the process aborts (`dieOn`). Where the program goes on (a thread that holds no lock another
//! waits on), the `Error` is only logged the same way (`logError`).
//!
//! The log comes first without the GC (an `OutOfMemoryError` would fail any allocation, and the GC's own lock
//! may be left held): the kind of the `Error`, its place and its message; then its whole text with the stack,
//! unless the memory is what failed. It goes to stdout as `utils/app_log` does, but not through it (that one
//! allocates); stdout is flushed before the abort: a redirected one is fully buffered, and `abort` flushes
//! nothing.
module utils.fatal;

private alias Handler = void function(string where, Throwable e) nothrow;

private shared Handler handler = &logAndAbort;

/// Ends the program on `e`, a fatal `Error` that came in `where`: logs it and aborts. In tests alone it returns
/// (`fatalsOf`): the code after a call runs only there, and goes on as if its work had failed
void dieOn(string where, Throwable e) nothrow
{
    import core.atomic : atomicLoad;

    atomicLoad(handler)(where, e);
}

private void logAndAbort(string where, Throwable e) nothrow
{
    import core.stdc.stdlib : abort;

    logError("fatal error in", where, e);
    abort();
}

/// Writes `e` to the program's log, flushed, as "`lead` `where`: kind at file(line): message", then its text
/// with the stack unless the memory is what failed. Never throws, takes no memory before the first line: fit
/// for a thread an `Error` ends, the program going on
void logError(scope const(char)[] lead, scope const(char)[] where, Throwable e) nothrow
{
    import core.exception : InvalidMemoryOperationError, OutOfMemoryError;
    import core.stdc.stdio : fflush, fprintf, stdout;

    version (unittest)
    {
        import core.atomic : atomicLoad;

        if (atomicLoad(handler) is &catchFatal) // a test prints nothing
            return catchFatal(where.idup, e);
    }
    const kind = typeid(e).name;
    fprintf(stdout, "%.*s %.*s: %.*s at %.*s(%zu): %.*s\n", cast(int) lead.length, lead.ptr, cast(int) where.length,
        where.ptr, cast(int) kind.length, kind.ptr, cast(int) e.file.length, e.file.ptr, e.line,
        cast(int) e.msg.length, e.msg.ptr);
    fflush(stdout);
    // The text with the stack allocates: not after the GC failed, which may hold its lock still
    if (cast(OutOfMemoryError) e is null && cast(InvalidMemoryOperationError) e is null)
    {
        try
        {
            const text = e.toString();
            fprintf(stdout, "%.*s\n", cast(int) text.length, text.ptr);
        }
        catch (Throwable) // a broken Throwable: the line above is said
        {
        }
        fflush(stdout);
    }
}

version (unittest)
{
    import core.sync.mutex : Mutex;

    /// A fatal `Error` caught by `fatalsOf`
    struct Fatal
    {
        string where;
        Throwable error;
    }

    private __gshared Mutex caughtLock;
    private __gshared Fatal[] caught;

    shared static this()
    {
        caughtLock = new Mutex;
    }

    private void catchFatal(string where, Throwable e) nothrow
    {
        caughtLock.lock_nothrow();
        scope (exit)
            caughtLock.unlock_nothrow();
        caught ~= Fatal(where, e);
    }

    /// The fatal `Error`s `test` gave (of any thread), and those it would only log (`logError`), caught
    /// instead of aborting: the code that gave them goes on as if its work had failed. `test` waits for the threads that may give one
    Fatal[] fatalsOf(scope void delegate() test)
    {
        import core.atomic : atomicExchange, atomicStore;

        synchronized (caughtLock)
            caught = null;
        const before = atomicExchange(&handler, &catchFatal);
        scope (exit)
            atomicStore(handler, before);
        test();
        synchronized (caughtLock)
            return caught.dup;
    }
}

@("dieOn: the Error and where it came, to the handler; a caught one returns")
unittest
{
    import core.atomic : atomicLoad;

    auto bug = new Error("a bug");
    const fatals = fatalsOf({ dieOn("a pass", bug); });
    assert(fatals.length == 1 && fatals[0].where == "a pass" && fatals[0].error is bug);
    assert(atomicLoad(handler) is &logAndAbort, "the handler back");
    const logged = fatalsOf({ logError("an error ended", "a thread", bug); });
    assert(logged.length == 1 && logged[0].where == "a thread" && logged[0].error is bug);
}
