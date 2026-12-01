//! A workaround for Sciter 6.0.5.7 on macOS, to be removed once it is fixed (.ai/knowledge/sciter.md, Popups): Sciter puts
//! the window of a popup (the list of a <select>, a menu, a tooltip) at the floating level, above a plain window but below
//! a modal dialog, which is at the level of a modal panel: the list of a <select> in a dialog opens behind the dialog.
//! `raisePopups()` raises a popup above the level of the window it is opened over whenever Sciter shows it or sets its level.
module sciter.popup_order;

/// Whether a window of Sciter is a popup: one with no title bar (bit 0 of the style mask). The main window and the dialogs
/// have one
bool isPopup(ulong styleMask) pure nothrow @nogc @safe
{
    return (styleMask & titled) == 0;
}

/// The level a popup gets: its own when it is above the window it is opened over, else one more than that window's. The
/// same level is not enough: Sciter orders a dialog to the front again right after it shows a popup over it
long popupLevel(long own, long over) pure nothrow @nogc @safe
{
    return own > over ? own : over + 1;
}

private enum ulong titled = 1; // NSWindowStyleMaskTitled

version (OSX)
{
    import utils.objc : cls, msg, sel_registerName;

    private extern (C) nothrow
    {
        void* class_getMethodImplementation(void* cls, void* selector);
        void* class_replaceMethod(void* cls, void* selector, void* implementation, const(char)* types);
    }

    private alias SetLevel = extern (C) void function(void*, void*, long) nothrow;
    private alias OrderRelative = extern (C) void function(void*, void*, long, long) nothrow;
    private alias OrderFront = extern (C) void function(void*, void*, void*) nothrow;
    private alias OrderRegardless = extern (C) void function(void*, void*) nothrow;

    // what Sciter's window class did before: its own methods or those of NSWindow, called after ours
    private __gshared SetLevel sciterSetLevel;
    private __gshared OrderRelative sciterOrderRelative;
    private __gshared OrderFront sciterOrderFront;
    private __gshared OrderRegardless sciterOrderRegardless;

    /// From now on a popup of Sciter is never below the window it is opened over. Call once, on the main thread, before
    /// the first popup. The methods of Sciter's window class (`Window`, the subclass AppKit observes inherits them) are
    /// replaced: they run inside a modal dialog's loop too, where an observer of the run loop is not called
    void raisePopups()
    {
        auto windowClass = cls("Window");
        if (windowClass is null)
            return; // not Sciter's class any more: the popups stay as Sciter puts them
        sciterSetLevel = cast(SetLevel) replace(windowClass, "setLevel:", &onSetLevel, "v@:q");
        sciterOrderRelative = cast(OrderRelative) replace(windowClass, "orderWindow:relativeTo:", &onOrderRelative, "v@:qq");
        sciterOrderFront = cast(OrderFront) replace(windowClass, "orderFront:", &onOrderFront, "v@:@");
        sciterOrderRegardless = cast(OrderRegardless) replace(windowClass, "orderFrontRegardless", &onOrderRegardless, "v@:");
    }

    private void* replace(void* windowClass, const(char)* name, void* implementation, const(char)* types)
    {
        auto selector = sel_registerName(name);
        auto before = class_getMethodImplementation(windowClass, selector);
        class_replaceMethod(windowClass, selector, implementation, types);
        return before;
    }

    // Sciter sets the level of a popup: no lower than the window it is opened over
    private extern (C) void onSetLevel(void* window, void* selector, long level) nothrow
    {
        try
        {
            if (isPopup(msg!ulong(window, "styleMask")))
                level = popupLevel(level, overLevel());
        }
        catch (Exception e)
        {
            // set as Sciter asked
        }
        sciterSetLevel(window, selector, level);
    }

    private extern (C) void onOrderRelative(void* window, void* selector, long place, long relativeTo) nothrow
    {
        sciterOrderRelative(window, selector, place, relativeTo);
        raise(window);
    }

    private extern (C) void onOrderFront(void* window, void* selector, void* sender) nothrow
    {
        sciterOrderFront(window, selector, sender);
        raise(window);
    }

    private extern (C) void onOrderRegardless(void* window, void* selector) nothrow
    {
        sciterOrderRegardless(window, selector);
        raise(window);
    }

    // A popup just shown: above the window it is opened over, if it is not already (through onSetLevel)
    private void raise(void* window) nothrow
    {
        try
        {
            if (!isPopup(msg!ulong(window, "styleMask")) || !msg!bool(window, "isVisible"))
                return;
            const own = msg!long(window, "level");
            if (popupLevel(own, overLevel()) != own)
                msg!void(window, "setLevel:", own); // onSetLevel raises it
        }
        catch (Exception e)
        {
            // it stays where Sciter put it
        }
    }

    // The level of the window a popup is opened over: the key one (a dialog), with the application not active the
    // frontmost window with a title bar; 0 (a plain window) if there is none
    private long overLevel()
    {
        static bool canOwn(void* window)
        {
            return window !is null && msg!bool(window, "isVisible") && !isPopup(msg!ulong(window, "styleMask"));
        }

        auto app = msg(cls("NSApplication"), "sharedApplication");
        auto key = msg(app, "keyWindow");
        if (canOwn(key))
            return msg!long(key, "level");
        auto ordered = msg(app, "orderedWindows");
        foreach (i; 0 .. msg!ulong(ordered, "count"))
        {
            auto window = msg(ordered, "objectAtIndex:", i);
            if (canOwn(window))
                return msg!long(window, "level");
        }
        return 0;
    }
}

@("isPopup: a window of Sciter with no title bar")
unittest
{
    // the masks measured on a menu and a list of 6.0.5.6, on a tooltip of 6.0.5.7
    assert(isPopup(32_772));
    assert(!isPopup(15), "a dialog");
    assert(!isPopup(32_772 | 1), "the main window has a title bar too");
}

@("popupLevel: above the window it is opened over, never lowered")
unittest
{
    assert(popupLevel(3, 8) == 9, "a list over a modal dialog (NSModalPanelWindowLevel)");
    assert(popupLevel(3, 0) == 3, "over the main window: Sciter's floating level stays");
    assert(popupLevel(0, 0) == 1, "the same level: the dialog ordered to the front again would cover it");
}
