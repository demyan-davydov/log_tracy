//! processAlive: whether a process of this machine runs, by its id: a file a process left
//! behind (its address, its lock) is told from one of a process still running.
module utils.process_alive;

//! @returns true if the process `pid` runs (a process of another user too); false for an
//!   id of none, 0 or less
bool processAlive(int pid) nothrow @nogc
{
    if (pid <= 0)
        return false;
    version (Windows)
    {
        import core.sys.windows.windows : CloseHandle, DWORD, FALSE, GetExitCodeProcess, OpenProcess;

        enum DWORD queryLimitedInformation = 0x1000, stillActive = 259;
        auto process = OpenProcess(queryLimitedInformation, FALSE, cast(DWORD) pid);
        if (process is null)
            return false;
        scope (exit)
            CloseHandle(process);
        DWORD code;
        return GetExitCodeProcess(process, &code) && code == stillActive;
    }
    else
    {
        import core.stdc.errno : EPERM, errno;
        import core.sys.posix.signal : kill;

        // Signal 0 only asks: no signal is sent. EPERM: it runs, as another user
        return kill(pid, 0) == 0 || errno == EPERM;
    }
}

@("processAlive: this process runs; one that ended doesn't; no id is none")
unittest
{
    import std.process : spawnProcess, thisProcessID, wait;

    assert(processAlive(thisProcessID), "this one");
    version (Posix)
        auto child = spawnProcess(["true"]);
    else
        auto child = spawnProcess(["cmd", "/c", "exit"]);
    const pid = child.processID;
    wait(child); // ended and reaped: its id is free
    assert(!processAlive(pid), "ended");
    assert(!processAlive(0) && !processAlive(-1));
}
