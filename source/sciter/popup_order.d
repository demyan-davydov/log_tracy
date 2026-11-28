//! A workaround for Sciter 6.0.5.6 on macOS, to be removed once it is fixed (.ai/knowledge/sciter.md, Popups): its windows
//! don't stay above the ones they belong over. The window of a popup Sciter opens itself (the list of a <select>, a context
//! menu) is ordered behind its window, and a modal dialog goes behind the main window once that is clicked or dragged.
//! `raisePopups()` makes every popup a child of the window it was opened over and keeps the dialogs at a higher window level.
module sciter.popup_order;

/// Whether a window of the application is a popup of Sciter that no window holds above itself: of Sciter's window class
/// ("Window"), with no title bar (bit 0 of the style mask), shown and not a child of another
bool needsOwner(const(char)[] className, ulong styleMask, bool visible, bool hasParent) pure nothrow @nogc @safe
{
    return visible && !hasParent && (styleMask & titled) == 0 && ofSciter(className);
}

/// Whether a window of the application is a dialog of Sciter: of Sciter's window class, shown, with a title bar and
/// not the main window (the system's dialogs are of classes of their own)
bool isDialog(const(char)[] className, ulong styleMask, bool visible, bool isMain) pure nothrow @nogc @safe
{
    return visible && !isMain && (styleMask & titled) != 0 && ofSciter(className);
}

/// The window level of a dialog: that of a modal panel, above the main window whatever is clicked or dragged, while
/// the application is active; the normal one else, not to float over the windows of other applications
long dialogLevel(bool appActive) pure nothrow @nogc @safe
{
    return appActive ? modalPanelLevel : normalLevel;
}

/// Whether `className` is that of a window of Sciter: its own, or of the subclass AppKit puts over a window once it is
/// observed (key-value observing), which a titled window is
private bool ofSciter(const(char)[] className) pure nothrow @nogc @safe
{
    return className == "Window" || className == "NSKVONotifying_Window";
}

private enum ulong titled = 1; // NSWindowStyleMaskTitled
private enum long normalLevel = 0; // NSNormalWindowLevel
private enum long modalPanelLevel = 8; // NSModalPanelWindowLevel

version (OSX)
{
    import std.string : fromStringz;
    import sciter.capi.types : HWINDOW;
    import sciter.window : nsWindowOf;
    import utils.objc : cls, msg;

    private extern (C) nothrow
    {
        alias CFRunLoopObserverCallBack = void function(void*, size_t, void*);
        void* CFRunLoopGetMain();
        void* CFRunLoopObserverCreate(void*, size_t, ubyte, ptrdiff_t, CFRunLoopObserverCallBack, void*);
        void CFRunLoopAddObserver(void*, void*, const(void)*);
        extern __gshared const(void)* kCFRunLoopCommonModes;
        const(char)* object_getClassName(void* object);
    }

    private enum size_t beforeWaiting = 1 << 5; // kCFRunLoopBeforeWaiting
    private enum long above = 1; // NSWindowAbove

    private void* mainNsWindow; // of the main window: every other titled window of Sciter is a dialog

    /// From now on the popups and the dialogs of Sciter are raised over their windows. Call once, on the main thread,
    /// with the main window
    void raisePopups(HWINDOW mainWindow)
    {
        mainNsWindow = nsWindowOf(mainWindow);
        // before the main run loop waits, in its common modes: while a modal dialog runs too
        auto observer = CFRunLoopObserverCreate(null, beforeWaiting, 1, 0, &onRunLoop, null);
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    }

    private extern (C) void onRunLoop(void*, size_t, void*) nothrow
    {
        try
        {
            auto app = msg(cls("NSApplication"), "sharedApplication");
            levelDialogs(app); // first: a popup is then given an owner already raised
            giveOwners(app);
        }
        catch (Exception e)
        {
            // nothing to tell and nobody to tell it: the window stays behind
        }
    }

    private void levelDialogs(void* app)
    {
        if (mainNsWindow is null)
            return; // the main window can't be told from a dialog
        const level = dialogLevel(msg!bool(app, "isActive"));
        auto windows = msg(app, "windows");
        foreach (i; 0 .. msg!ulong(windows, "count"))
        {
            auto window = msg(windows, "objectAtIndex:", i);
            // set only when it differs: setting a level orders the window anew
            if (isDialog(object_getClassName(window).fromStringz, msg!ulong(window, "styleMask"),
                    msg!bool(window, "isVisible"), window is mainNsWindow) && msg!long(window, "level") != level)
                msg!void(window, "setLevel:", level);
        }
    }

    private void giveOwners(void* app)
    {
        auto windows = msg(app, "windows");
        foreach (i; 0 .. msg!ulong(windows, "count"))
        {
            auto window = msg(windows, "objectAtIndex:", i);
            if (!needsOwner(object_getClassName(window).fromStringz, msg!ulong(window, "styleMask"),
                    msg!bool(window, "isVisible"), msg(window, "parentWindow") !is null))
                continue;
            // a closed popup leaves its parent by itself: AppKit removes a child ordered out
            if (auto owner = ownerWindow(app))
                msg!void(owner, "addChildWindow:ordered:", window, above);
        }
    }

    // The window a popup is opened over: the key one (a dialog), with the application not active the frontmost one
    private void* ownerWindow(void* app)
    {
        static bool canOwn(void* window)
        {
            return window !is null && msg!bool(window, "isVisible") && (msg!ulong(window, "styleMask") & titled) != 0;
        }

        auto key = msg(app, "keyWindow");
        if (canOwn(key))
            return key;
        auto ordered = msg(app, "orderedWindows");
        foreach (i; 0 .. msg!ulong(ordered, "count"))
        {
            auto window = msg(ordered, "objectAtIndex:", i);
            if (canOwn(window))
                return window;
        }
        return null;
    }
}

@("isDialog: a visible titled window of Sciter that is not the main one")
unittest
{
    assert(isDialog("Window", 32_772 | 1, true, false));
}

@("isDialog: a dialog AppKit observes, of the subclass it puts over Sciter's")
unittest
{
    // the class and the mask seen of a modal dialog of 6.0.5.6
    assert(isDialog("NSKVONotifying_Window", 15, true, false));
    assert(!isDialog("NSKVONotifying_TUINSWindow", 15, true, false), "another class observed");
}

@("isDialog: not the main window, a popup, a hidden one, or a window that is not Sciter's")
unittest
{
    assert(!isDialog("Window", 32_772 | 1, true, true));
    assert(!isDialog("Window", 32_772, true, false));
    assert(!isDialog("Window", 32_772 | 1, false, false));
    assert(!isDialog("NSOpenPanel", 1, true, false), "a file dialog of the system");
}

@("dialogLevel: above the other windows while the application is active, among them else")
unittest
{
    assert(dialogLevel(true) == 8, "NSModalPanelWindowLevel");
    assert(dialogLevel(false) == 0, "NSNormalWindowLevel");
}

@("needsOwner: a visible popup of Sciter with no parent window")
unittest
{
    // the mask measured on a menu and a list of 6.0.5.6
    assert(needsOwner("Window", 32_772, true, false));
}

@("needsOwner: not a window with a title bar, a hidden one, a child, or one that is not Sciter's")
unittest
{
    assert(!needsOwner("Window", 32_772 | 1, true, false));
    assert(!needsOwner("Window", 32_772, false, false));
    assert(!needsOwner("Window", 32_772, true, true));
    assert(!needsOwner("NSToolTipPanel", 0, true, false));
}
