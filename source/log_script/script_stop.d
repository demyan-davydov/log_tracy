//! When a run of a script has to stop (ScriptStop): its time is over or its caller cancelled it.
//! One of them is given to the run and, by its caller, to the scans of the evaluation
//! (ScanResources.cancelled), so that an operation of the engine stops as the script does.
//! A reason of the caller's own (the ring of a stream needs its room) is only a cancel here:
//! run_script has to tell them apart itself (docs/stories/scripts.md, stage 2).
module log_script.script_stop;

import core.time : Duration, MonoTime;

//! Why a run has to stop
enum StopReason
{
    none, //!< it hasn't to
    cancelled, //!< its caller cancelled it
    timeout, //!< its time is over
}

//! @brief The stop of one run, its time counted from when it is made. Thread-safe
final class ScriptStop
{
    private bool delegate() _cancelled; // called from many threads
    private MonoTime delegate() _now; // ditto
    private MonoTime _deadline;
    private shared int _reason;
    private shared bool _noDeadline;

    //! @param cancelled - whether the caller cancelled; null: never
    //! @param now - the clock; null: MonoTime.currTime. Both called from many threads
    this(Duration limit, bool delegate() cancelled = null, MonoTime delegate() now = null)
    {
        _cancelled = cancelled;
        _now = now !is null ? now : () => MonoTime.currTime;
        _deadline = _now() + limit;
    }

    //! @returns true once the run has to stop; it stays true
    bool requested()
    {
        import core.atomic : atomicLoad, cas;

        if (reason != StopReason.none)
            return true;
        StopReason found;
        if (_cancelled !is null && _cancelled())
            found = StopReason.cancelled;
        else if (!atomicLoad(_noDeadline) && _now() >= _deadline)
            found = StopReason.timeout;
        else
            return false;
        cas(&_reason, cast(int) StopReason.none, cast(int) found); // the first one stays
        return true;
    }

    //! @brief The time was of the program and it has ended: from now on only the caller stops
    //! what still reads the logs for it (the output of its answer)
    void endDeadline()
    {
        import core.atomic : atomicStore;

        atomicStore(_noDeadline, true);
    }

    //! @returns why, as first found by requested()
    StopReason reason() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return cast(StopReason) atomicLoad(_reason);
    }
}

@("ScriptStop: asked to stop once its time is over, and stays so")
unittest
{
    import core.time : seconds;

    MonoTime at = MonoTime.currTime;
    auto stop = new ScriptStop(5.seconds, null, () => at);
    assert(!stop.requested && stop.reason == StopReason.none);
    at += 5.seconds;
    assert(stop.requested && stop.reason == StopReason.timeout);
    at -= 5.seconds;
    assert(stop.requested, "it stays");
}

@("ScriptStop.endDeadline: after it only a cancel stops")
unittest
{
    import core.time : seconds;

    bool cancel;
    MonoTime at = MonoTime.currTime;
    auto stop = new ScriptStop(5.seconds, () => cancel, () => at);
    stop.endDeadline();
    at += 10.seconds;
    assert(!stop.requested);
    cancel = true;
    assert(stop.requested && stop.reason == StopReason.cancelled);
}

@("ScriptStop: asked to stop when its caller cancels, the first reason kept")
unittest
{
    import core.time : seconds;

    bool cancel;
    MonoTime at = MonoTime.currTime;
    auto stop = new ScriptStop(5.seconds, () => cancel, () => at);
    assert(!stop.requested);
    cancel = true;
    assert(stop.requested && stop.reason == StopReason.cancelled);
    at += 10.seconds;
    assert(stop.requested && stop.reason == StopReason.cancelled);
}
