//! The Sciter application: its start and shutdown, its arguments, the iterations of its
//! event loop, the options of the library (those of a window: SciterWindow.setOption).
module sciter.application;

import sciter.api;

import sciter.capi.api;
import sciter.capi.types;
import sciter.capi.behavior;
import sciter.capi.def;

import std.algorithm : map;
import std.utf : toUTF16;
import std.array : array;

/// Sets an option of the library, for every window (SciterSetOption with no window).
/// False when Sciter refused it: an unknown option or one of a window only
bool setLibraryOption(SCITER_RT_OPTIONS option, UINT_PTR value) @nogc
{
    return sciterApi().SciterSetOption(null, option, value) != 0;
}

/// Sets the media type of the styles (`media` of CSS) of every window (SciterSetMediaType with
/// no window). Any slice: the zero Sciter's C string needs is added here. False when Sciter refused it
bool setLibraryMediaType(const(wchar)[] mediaType)
{
    return sciterApi().SciterSetMediaType(null, (mediaType ~ '\0').ptr) != 0;
}

private __gshared SciterApplication _instance;

SciterApplication* sciterApplication() nothrow @nogc
{
    return &_instance;
}

private struct SciterApplication
{
    private const(wchar)[][] _argv;
    private HINSTANCE _hinstance;

    auto argv() const nothrow @nogc @property
    {
        return _argv;
    }

    auto hinstance() nothrow @nogc @property
    {
        return _hinstance;
    }

    private INT_PTR sciterExec(UINT cmd, UINT_PTR p1, UINT_PTR p2) nothrow @nogc
    {
        return sciterApi().SciterExec(cmd, p1, p2);
    }

    private INT_PTR appInit(UINT_PTR p1, UINT_PTR p2) nothrow @nogc
    {
        return sciterExec(SCITER_APP_CMD.SCITER_APP_INIT, p1, p2);
    }

    void start() nothrow @nogc
    {
        appInit(0, 0);
    }

    void start(const(char)[][] args) nothrow
    {
        const(wchar)[][] wargs = cast(const(wchar)[][]) args.map!(str => toUTF16(str)).array;

        start(wargs);
    }

    void start(const(wchar)[][] args) nothrow
    {
        const(wchar)*[] ptrArr = args.map!(str => str.ptr).array;

        appInit(cast(UINT_PTR) ptrArr.length, cast(UINT_PTR) ptrArr.ptr);
    }

    int runEventLoop() nothrow @nogc
    {
        return cast(int) sciterExec(SCITER_APP_CMD.SCITER_APP_LOOP, 0, 0);
    }

    bool requestQuit(int returnValue = 0) nothrow @nogc
    {
        return sciterExec(SCITER_APP_CMD.SCITER_APP_STOP, returnValue, 0) == 0;
    }

    void shutdown() nothrow @nogc
    {
        sciterExec(SCITER_APP_CMD.SCITER_APP_SHUTDOWN, 0, 0);
    }

    bool runIteration() nothrow @nogc
    {
        return cast(bool) sciterExec(SCITER_APP_CMD.SCITER_APP_LOOP_ITERATION, 0, 0);
    }

    bool runHeartbeat() nothrow @nogc
    {
        return cast(bool) sciterExec(SCITER_APP_CMD.SCITER_APP_LOOP_HEARTBEAT, 0, 0);
    }
}
