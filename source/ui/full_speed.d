//! AgentsFullSpeed: the program at full speed while the agents' scans run, if the settings say: the
//! system doesn't slow it down for being in the background — macOS App Nap (a whole app out of
//! the front lowered to a low priority, threads of work too: a scan 6–8 times slower), Windows
//! power throttling (EcoQoS); Linux has nothing of the kind. The window's: the pool of the scans
//! (mcp/agent_scans) only tells when it is busy.
module ui.full_speed;

//! @brief Takes the mark of the system when the pool of agent scans becomes busy, if wanted, and
//! gives it back when the pool is idle again: busyChanged is the pool's AgentScans.BusyChanged.
//! `want` from any thread; busyChanged one call at a time, as the pool makes them. One holder of
//! the mark: a second one (another pool, the loading of a log) would need a count again
final class AgentsFullSpeed
{
    private shared bool _wanted;
    private bool _held; // by busyChanged only: the pool calls it one at a time, under its lock
    private void delegate(string why) nothrow _begin;
    private void delegate() nothrow _end;

    //! @param wanted - whether to keep the program at full speed (the MCP settings)
    this(bool wanted)
    {
        import std.functional : toDelegate;

        this(wanted, toDelegate(&beginSystem), toDelegate(&endSystem));
    }

    //! @param begin - takes the mark of the system; it fails quietly (a program slowed down
    //!   still works)
    //! @param end - gives it back, the same way
    this(bool wanted, void delegate(string why) nothrow begin, void delegate() nothrow end)
    {
        _wanted = wanted;
        _begin = begin;
        _end = end;
    }

    //! @brief Whether to keep the program at full speed from the next time the pool is busy
    void want(bool wanted) nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_wanted, wanted);
    }

    //! @brief The pool became busy or idle (AgentScans.BusyChanged): called one at a time, never
    //! at once from two threads (the pool calls it under its lock)
    void busyChanged(bool busy) nothrow
    {
        import core.atomic : atomicLoad;

        if (busy && !_held && atomicLoad(_wanted))
        {
            // The window is in the background while the user talks to the agent
            _begin("an AI agent reads a log");
            _held = true;
        }
        else if (!busy && _held)
        {
            _end();
            _held = false;
        }
    }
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

@("AgentsFullSpeed: the mark of the system taken while the pool is busy, given back when it is idle")
unittest
{
    string[] calls;
    auto speed = new AgentsFullSpeed(true, (string why) nothrow { calls ~= "begin"; }, () nothrow { calls ~= "end"; });
    speed.busyChanged(true);
    assert(calls == ["begin"]);
    speed.busyChanged(false);
    assert(calls == ["begin", "end"]);
}

@("AgentsFullSpeed: not wanted, the system may slow the program down")
unittest
{
    string[] calls;
    auto speed = new AgentsFullSpeed(false, (string why) nothrow { calls ~= "begin"; }, () nothrow { calls ~= "end"; });
    speed.busyChanged(true);
    speed.busyChanged(false);
    assert(calls.length == 0);
}

@("AgentsFullSpeed: a change of the settings counts from the next time the pool is busy")
unittest
{
    string[] calls;
    auto speed = new AgentsFullSpeed(true, (string why) nothrow { calls ~= "begin"; }, () nothrow { calls ~= "end"; });
    speed.busyChanged(true);
    speed.want(false);
    speed.busyChanged(false);
    assert(calls == ["begin", "end"], "what was taken is given back");
    speed.busyChanged(true);
    assert(calls == ["begin", "end"], "not taken any more");
    speed.want(true);
    speed.busyChanged(false);
    speed.busyChanged(true);
    assert(calls == ["begin", "end", "begin"], "taken again");
}

@("AgentsFullSpeed: the mark of the system can be taken and given back")
unittest
{
    auto speed = new AgentsFullSpeed(true); // whatever the system: nothing fails
    speed.busyChanged(true);
    speed.busyChanged(false);
}
