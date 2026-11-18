//! FullSpeed: while one is held, the system doesn't slow the program down for being in the
//! background — macOS App Nap (a whole app out of the front lowered to a low priority,
//! threads of work too: a scan 6–8 times slower), Windows power throttling (EcoQoS); Linux
//! has nothing of the kind. The holders are counted: the mark of the system is taken by the
//! first and given back by the last, from any thread.
module utils.full_speed;

//! @brief The program at full speed while this lives: FullSpeed.hold takes it, the end of
//! its scope gives it back. Neither made empty nor copied
struct FullSpeed
{
    private Holders _holders;

    @disable this();
    @disable this(this);

    //! @param why - what needs it, told to the system (macOS shows it to the user)
    //! @param holders - the count it joins; null: the program's own, over the system
    static FullSpeed hold(string why, Holders holders = null)
    {
        auto speed = FullSpeed(holders !is null ? holders : systemHolders);
        speed._holders.take(why);
        return speed;
    }

    private this(Holders holders) nothrow @nogc
    {
        _holders = holders;
    }

    ~this() nothrow
    {
        if (_holders !is null)
            _holders.give();
    }
}

//! @brief The holders of the program at full speed: the first taking begins the mark of the
//! system, the last giving back ends it. Thread-safe
final class Holders
{
    import core.sync.mutex : Mutex;

    private void delegate(string why) nothrow _begin;
    private void delegate() nothrow _end;
    private Mutex _lock;
    private size_t _count;

    //! @param begin - takes the mark of the system; it fails quietly (a program slowed down
    //!   still works)
    //! @param end - gives it back, the same way
    this(void delegate(string why) nothrow begin, void delegate() nothrow end)
    {
        _begin = begin;
        _end = end;
        _lock = new Mutex;
    }

    //! @brief One more holder
    void take(string why) nothrow
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        if (_count++ == 0)
            _begin(why); // under the lock: a give back can't end it before it began
    }

    //! @brief One holder less
    void give() nothrow
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        assert(_count > 0, "given back more than taken");
        if (--_count == 0)
            _end();
    }
}

// The holders of the program over the system, made once
private Holders systemHolders()
{
    import std.concurrency : initOnce;
    import std.functional : toDelegate;

    __gshared Holders holders;
    return initOnce!holders(new Holders(toDelegate(&beginSystem), toDelegate(&endSystem)));
}

version (OSX)
{
    // The activity of NSProcessInfo while held: retained, given back by endSystem
    private __gshared void* activity;

    // NSActivityUserInitiatedAllowingIdleSystemSleep: no App Nap, no throttling of the
    // timers, but the Mac may still go to sleep when idle (an agent's scan doesn't keep it
    // awake)
    private enum ulong userInitiated = 0x00FF_FFFFUL & ~(1UL << 20);

    private void beginSystem(string why) nothrow
    {
        import std.string : toStringz;
        import utils.objc : cls, msg, objc_autoreleasePoolPop, objc_autoreleasePoolPush;

        // The thread of a scan has no pool of its own: the objects made here go to this one
        auto pool = objc_autoreleasePoolPush();
        scope (exit)
            objc_autoreleasePoolPop(pool);
        try
        {
            auto info = msg(cls("NSProcessInfo"), "processInfo");
            auto reason = msg(cls("NSString"), "stringWithUTF8String:", why.toStringz);
            auto taken = msg(info, "beginActivityWithOptions:reason:", userInitiated, reason);
            if (taken !is null)
                activity = msg(taken, "retain");
        }
        catch (Exception)
        {
        } // slowed down, it still works
    }

    private void endSystem() nothrow
    {
        import utils.objc : cls, msg, objc_autoreleasePoolPop, objc_autoreleasePoolPush;

        if (activity is null)
            return;
        auto pool = objc_autoreleasePoolPush();
        scope (exit)
            objc_autoreleasePoolPop(pool);
        try
        {
            msg!void(msg(cls("NSProcessInfo"), "processInfo"), "endActivity:", activity);
            msg!void(activity, "release");
        }
        catch (Exception)
        {
        }
        activity = null;
    }
}
else version (Windows)
{
    import core.sys.windows.windows : BOOL, DWORD, HANDLE;

    // PROCESS_POWER_THROTTLING_STATE of processthreadsapi.h
    private struct PowerThrottlingState
    {
        DWORD version_ = 1;
        DWORD controlMask;
        DWORD stateMask;
    }

    private enum int processPowerThrottling = 4; // of PROCESS_INFORMATION_CLASS
    private enum DWORD executionSpeed = 1; // PROCESS_POWER_THROTTLING_EXECUTION_SPEED

    private alias SetProcessInformation = extern (Windows) BOOL function(HANDLE process, int infoClass,
        void* info, DWORD size) nothrow @nogc;

    // Windows 8 and later have it: found by name, an older one runs without
    private void setThrottling(DWORD controlMask) nothrow
    {
        import core.sys.windows.windows : GetCurrentProcess, GetModuleHandleW, GetProcAddress;

        auto kernel = GetModuleHandleW("kernel32.dll"w.ptr);
        auto set = kernel is null ? null : cast(SetProcessInformation) GetProcAddress(kernel, "SetProcessInformation");
        if (set is null)
            return;
        auto state = PowerThrottlingState(1, controlMask, 0);
        set(GetCurrentProcess(), processPowerThrottling, &state, cast(DWORD) state.sizeof);
    }

    // Execution speed controlled and not throttled: the program runs at full speed
    private void beginSystem(string why) nothrow
    {
        setThrottling(executionSpeed);
    }

    // Nothing controlled: the system decides again, as before
    private void endSystem() nothrow
    {
        setThrottling(0);
    }
}
else
{
    // Linux: nothing slows a program down for being in the background
    private void beginSystem(string why) nothrow
    {
    }

    private void endSystem() nothrow
    {
    }
}

version (unittest)
{
    // The marks a count takes and gives back, as calls (under the lock of the count)
    private final class Marks
    {
        string[] calls;

        Holders holders()
        {
            return new Holders((string why) nothrow { calls ~= "begin " ~ why; }, () nothrow { calls ~= "end"; });
        }
    }
}

@("FullSpeed: the first holder takes the mark of the system, the last gives it back")
unittest
{
    auto marks = new Marks;
    auto holders = marks.holders;
    {
        auto scan = FullSpeed.hold("a scan", holders);
        assert(marks.calls == ["begin a scan"]);
        {
            auto other = FullSpeed.hold("another scan", holders);
            assert(marks.calls == ["begin a scan"], "taken already");
        }
        assert(marks.calls == ["begin a scan"], "one holder is left");
    }
    assert(marks.calls == ["begin a scan", "end"], "the last one gave it back");
    {
        auto again = FullSpeed.hold("later", holders);
    }
    assert(marks.calls == ["begin a scan", "end", "begin later", "end"], "taken anew");
}

@("FullSpeed: held from many threads at once, taken once and given back once")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    auto marks = new Marks;
    auto holders = marks.holders;
    auto first = FullSpeed.hold("the first", holders);
    Thread[] threads;
    foreach (t; 0 .. 8)
        threads ~= new Thread({
            foreach (i; 0 .. 200)
            {
                auto speed = FullSpeed.hold("a thread", holders);
            }
        }).start();
    foreach (thread; threads)
        thread.join();
    assert(marks.calls == ["begin the first"], "the first holder held it all along");
    destroy(first);
    assert(marks.calls == ["begin the first", "end"]);
}

@("FullSpeed: the program's own over the system can be taken and given back")
unittest
{
    auto speed = FullSpeed.hold("a test of Log Tracy"); // whatever the system: nothing fails
}
