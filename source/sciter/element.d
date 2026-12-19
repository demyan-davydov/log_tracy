//! The thin calls over the C API on an element of Sciter's DOM by its handle, that need no wrapper class:
//! what the code reads of it, and the commands to it (redraw, capture of the mouse, a frame event).
module sciter.element;

import sciter.api : sciterApi;
import sciter.capi.api;
import sciter.capi.dom : ELEMENT_AREAS, ELEMENT_STATE_BITS, SCDOM_OK;
import sciter.capi.types;

/// The value of the attribute `name` of the element `he`, as UTF-8; null when the element has no such attribute
string attributeOf(HELEMENT he, const(char)[] name)
{
    import std.string : toStringz;
    import std.utf : toUTF8;

    static struct Received
    {
        const(wchar)[] text;
        bool got;
    }

    extern (C) static void receive(LPCWSTR str, UINT length, void* param) nothrow
    {
        auto into = cast(Received*) param;
        into.text = str[0 .. length].idup;
        into.got = true;
    }

    Received received;
    // the binding declares the receiver as a pointer to the type of the function pointer (the C header's `LPCWSTR_RECEIVER*`, a
    // function type there): the address of the function is what Sciter calls
    auto receiver = cast(LPCWSTR_RECEIVER*) &receive;
    if (sciterApi().SciterGetAttributeByNameCB(he, name.toStringz, receiver, &received) != SCDOM_OK || !received.got)
        return null;
    return received.text.toUTF8;
}

/// Whether the element `he` is the one in focus now (`:focus`)
bool elementHasFocus(HELEMENT he) @nogc
{
    UINT bits;
    return sciterApi().SciterGetElementState(he, &bits) == SCDOM_OK && (bits & ELEMENT_STATE_BITS.STATE_FOCUS) != 0;
}

/// The element `he` is to be drawn again, all of it
void refreshElement(HELEMENT he) @nogc
{
    RECT area;
    if (sciterApi().SciterGetElementLocation(he, &area, ELEMENT_AREAS.ROOT_RELATIVE | ELEMENT_AREAS.BORDER_BOX) == SCDOM_OK)
        sciterApi().SciterRefreshElementArea(he, area);
}

/// Only the rectangle (x, y, w, h) of the element `he`, in its own coordinates, is to be drawn
/// again (a pixel wider on the right and below: the rounding of the fractions never leaves a gap)
void refreshElementPart(HELEMENT he, double x, double y, double w, double h) @nogc
{
    RECT box;
    if (sciterApi().SciterGetElementLocation(he, &box, ELEMENT_AREAS.ROOT_RELATIVE | ELEMENT_AREAS.BORDER_BOX) != SCDOM_OK)
        return;
    RECT part;
    part.left = box.left + cast(int) x;
    part.top = box.top + cast(int) y;
    part.right = box.left + cast(int)(x + w + 1);
    part.bottom = box.top + cast(int)(y + h + 1);
    sciterApi().SciterRefreshElementArea(he, part);
}

/// The element `he` takes the mouse even outside it (`on`) or lets it go
void captureMouse(HELEMENT he, bool on) @nogc
{
    if (on)
        sciterApi().SciterSetCapture(he);
    else
        sciterApi().SciterReleaseCapture(he);
}

/// The element `he` is drawn at once, not at the next frame
void updateElementNow(HELEMENT he) @nogc
{
    sciterApi().SciterUpdateElement(he, true);
}

/// Sciter sends the element `he` the event `eventCode` at its next animation frame
void requestFrameEvent(HELEMENT he, uint eventCode) @nogc
{
    sciterApi().SciterRequestAnimationFrameEvent(he, eventCode, 0);
}
