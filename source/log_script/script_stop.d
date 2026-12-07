//! When a run of a script has to stop (ScriptStop): its time is over, its caller cancelled it, or
//! a pass of the engine grew past what the run allows it (ScriptLimits.passGroups, passBytes).
//! One of them is given to the run and, by its caller, to the scans of the evaluation
//! (ScanResources.cancelled and grown), so that an operation of the engine stops as the script
//! does. The limits of the passes are only here: the engine tells the growth and keeps none.
//! The caller may tell one more: its logs need their room back (the ring of a stream, roomWanted),
//! told apart from a cancel so that the error says to run the program again. Once the program has
//! ended (endProgram) only a cancel stops what still reads for its answer: a log of the answer
//! gives up by its own ring (docs/stories/scripts.md, «Место кольца»).
module log_script.script_stop;

import core.time : Duration, MonoTime;
import log_algebra.leased_log : PassGrowth;
import log_script.script_limits : ScriptLimits;

//! Why a run has to stop
enum StopReason
{
    none, //!< it hasn't to
    cancelled, //!< its caller cancelled it
    timeout, //!< its time is over
    memory, //!< a pass of the engine grew past its limits (ScriptStop.overgrowth)
    roomNeeded, //!< a log it read needs the room of its records back (the ring of a stream)
}

//! @brief The stop of one run, its time counted from when it is made. Thread-safe
final class ScriptStop
{
    private bool delegate() _cancelled; // called from many threads
    private bool delegate() _roomWanted; // ditto
    private MonoTime delegate() _now; // ditto
    private MonoTime _deadline;
    private shared int _reason;
    private shared bool _ended; // the program: its time and the room of its logs stop it no more
    private immutable size_t _passGroups, _passBytes;
    private PassGrowth _overgrowth; // written before the reason, read on the thread of the run after it

    //! @param cancelled - whether the caller cancelled; null: never
    //! @param now - the clock; null: MonoTime.currTime. Both called from many threads
    //! @param limits - of the run: those of its passes are taken (passGroups, passBytes)
    //! @param roomWanted - whether a log the run read needs the room of its records back; null:
    //!   never. Called from many threads, asked after the cancel, before the time
    this(Duration limit, bool delegate() cancelled = null, MonoTime delegate() now = null,
        in ScriptLimits limits = ScriptLimits.init, bool delegate() roomWanted = null)
    {
        _passGroups = limits.passGroups;
        _passBytes = limits.passBytes;
        _cancelled = cancelled;
        _roomWanted = roomWanted;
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
        const ended = atomicLoad(_ended);
        if (_cancelled !is null && _cancelled())
            found = StopReason.cancelled;
        else if (!ended && _roomWanted !is null && _roomWanted())
            found = StopReason.roomNeeded;
        else if (!ended && _now() >= _deadline)
            found = StopReason.timeout;
        else
            return false;
        cas(&_reason, cast(int) StopReason.none, cast(int) found); // the first one stays
        return true;
    }

    //! @brief The program has ended: its time and the room of its logs were its own. From now on
    //! only the caller stops what still reads the logs for it (the output of its answer); a log
    //! read for the answer gives up by its own ring (Records.givesUp)
    void endProgram()
    {
        import core.atomic : atomicStore;

        atomicStore(_ended, true);
    }

    //! @brief Weighs the growth of a pass of the engine (ScanResources.grown): past the groups or
    //! the bytes allowed, the run has to stop for memory. On the thread of the pass, one at a time
    //! @returns false once the run has to stop, for this reason or another
    bool grown(in PassGrowth growth)
    {
        import core.atomic : cas;

        if (growth.groups > _passGroups || growth.bytes > _passBytes)
        {
            if (reason == StopReason.none)
            {
                _overgrowth = growth;
                cas(&_reason, cast(int) StopReason.none, cast(int) StopReason.memory); // the first one stays
            }
            return false;
        }
        return !requested;
    }

    //! @returns the growth of the pass that stopped the run for memory
    PassGrowth overgrowth() const nothrow @nogc
    {
        return _overgrowth;
    }

    //! @returns the groups a pass may find
    size_t passGroups() const nothrow @nogc
    {
        return _passGroups;
    }

    //! @returns the bytes a pass may build
    size_t passBytes() const nothrow @nogc
    {
        return _passBytes;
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

@("ScriptStop.endProgram: after it neither the time nor the room of the logs stops, a cancel does")
unittest
{
    import core.time : seconds;

    bool cancel, room;
    MonoTime at = MonoTime.currTime;
    auto stop = new ScriptStop(5.seconds, () => cancel, () => at, ScriptLimits.init, () => room);
    stop.endProgram();
    at += 10.seconds;
    room = true;
    assert(!stop.requested);
    cancel = true;
    assert(stop.requested && stop.reason == StopReason.cancelled);
}

@("ScriptStop: asked to stop once its logs need their room, and the reason stays")
unittest
{
    import core.time : seconds;

    bool cancel, room;
    MonoTime at = MonoTime.currTime;
    auto stop = new ScriptStop(5.seconds, () => cancel, () => at, ScriptLimits.init, () => room);
    assert(!stop.requested);
    room = true;
    assert(stop.requested && stop.reason == StopReason.roomNeeded);
    cancel = true;
    at += 10.seconds;
    assert(stop.requested && stop.reason == StopReason.roomNeeded, "the first one stays");
}

@("ScriptStop: a cancel is found before the room of the logs, the room before the time")
unittest
{
    import core.time : seconds;

    MonoTime at = MonoTime.currTime;
    auto cancelled = new ScriptStop(5.seconds, () => true, null, ScriptLimits.init, () => true);
    assert(cancelled.requested && cancelled.reason == StopReason.cancelled);
    auto room = new ScriptStop(5.seconds, null, () => at, ScriptLimits.init, () => true);
    at += 10.seconds;
    assert(room.requested && room.reason == StopReason.roomNeeded);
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

version (unittest)
{
    import log_algebra.leased_log : PassGrowth;
    import log_script.script_limits : ScriptLimits;

    // A stop of an hour, a pass allowed 10 groups and 1000 bytes
    private ScriptStop smallPasses(bool delegate() cancelled = null)
    {
        import core.time : hours;

        ScriptLimits limits;
        limits.passGroups = 10;
        limits.passBytes = 1000;
        return new ScriptStop(1.hours, cancelled, null, limits);
    }
}

@("ScriptStop.grown: a pass within its limits goes on, the run not stopped")
unittest
{
    auto stop = smallPasses();
    assert(stop.grown(PassGrowth("groupBy", 10, 1000)));
    assert(!stop.requested && stop.reason == StopReason.none);
}

@("ScriptStop.grown: more groups or bytes than a pass is allowed stop the run for memory, the growth kept")
unittest
{
    auto groups = smallPasses();
    assert(!groups.grown(PassGrowth("groupBy", 11, 10)));
    assert(groups.requested && groups.reason == StopReason.memory);
    assert(groups.overgrowth == PassGrowth("groupBy", 11, 10));
    auto bytes = smallPasses();
    assert(!bytes.grown(PassGrowth("around", 0, 1001)) && bytes.reason == StopReason.memory);
    assert(bytes.overgrowth.where == "around" && bytes.passGroups == 10 && bytes.passBytes == 1000);
    assert(!bytes.grown(PassGrowth("around", 0, 1)), "the run stays stopped");
}

@("ScriptStop.grown: a run stopped for another reason first keeps it")
unittest
{
    bool cancel;
    auto stop = smallPasses(() => cancel);
    cancel = true;
    assert(stop.requested);
    assert(!stop.grown(PassGrowth("groupBy", 11, 0)), "stopped all the same");
    assert(stop.reason == StopReason.cancelled);
}
