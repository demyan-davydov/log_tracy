//! A workaround for Sciter 6.0.5.6 on macOS, to be removed once it is fixed (.ai/knowledge/sciter.md, Popups): its windows
//! don't stay above the ones they belong over. The window of a popup Sciter opens itself (the list of a <select>, a context
//! menu) is ordered behind its window, a modal dialog goes behind the main window once that is clicked or dragged, and the
//! main window still gets the mouse under it, and quitting while a modal dialog is open crashes it. `raisePopups()` makes
//! every popup a child of the window it was opened over, keeps the dialogs at a higher window level, and while a dialog
//! is open withholds the mouse from the main window and holds off quitting (Quit greyed, `terminate:` refused).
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

/// Whether an event is withheld from a window of Sciter: one of the mouse, of the main window, while a dialog is
/// open. Not mouseExited: the window has to learn that the mouse left it, or what it hovered stays hovered
bool withheld(ulong eventType, bool isMain, bool dialogOpen) pure nothrow @nogc @safe
{
    return isMain && dialogOpen && ofMouse(eventType);
}

/// Whether quitting is held off: while a dialog is open. Sciter 6.0.5.6 crashes when the application terminates inside
/// the loop of a modal dialog (notifyWindowClose of a window already gone), so the dialog is to be closed first, as
/// AppKit wants it of its own modal windows
bool quitHeld(bool dialogOpen) pure nothrow @nogc @safe
{
    return dialogOpen;
}

/// Whether a menu item of the action named `action` is enabled: Quit (`terminate:`) not while quitting is held off,
/// the rest as `otherwise`, what AppKit would say without us
bool menuItemEnabled(const(char)[] action, bool dialogOpen, bool otherwise) pure nothrow @nogc @safe
{
    return otherwise && !(action == "terminate:" && quitHeld(dialogOpen));
}

// NSEventType: the buttons down and up, moved and dragged, entered (1 to 8), the wheel (22), the other buttons
// (25 to 27); not mouseExited (9)
private bool ofMouse(ulong type) pure nothrow @nogc @safe
{
    return (type >= 1 && type <= 8) || type == 22 || (type >= 25 && type <= 27);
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
    import utils.objc : cls, msg, sel_registerName;

    private extern (C) nothrow
    {
        alias CFRunLoopObserverCallBack = void function(void*, size_t, void*);
        void* CFRunLoopGetMain();
        void* CFRunLoopObserverCreate(void*, size_t, ubyte, ptrdiff_t, CFRunLoopObserverCallBack, void*);
        void CFRunLoopAddObserver(void*, void*, const(void)*);
        extern __gshared const(void)* kCFRunLoopCommonModes;
        const(char)* object_getClassName(void* object);
        void* object_getClass(void* object);
        void* class_getInstanceMethod(void* cls, void* selector);
        void* class_getMethodImplementation(void* cls, void* selector);
        void* class_replaceMethod(void* cls, void* selector, void* implementation, const(char)* types);
        const(char)* sel_getName(void* selector);
        void NSBeep();
    }

    private enum size_t beforeWaiting = 1 << 5; // kCFRunLoopBeforeWaiting
    private enum long above = 1; // NSWindowAbove

    private void* mainNsWindow; // of the main window: every other titled window of Sciter is a dialog

    /// From now on the popups and the dialogs of Sciter are raised over their windows. Call once, on the main thread,
    /// with the main window
    void raisePopups(HWINDOW mainWindow)
    {
        mainNsWindow = nsWindowOf(mainWindow);
        withholdMouse();
        holdQuit();
        // before the main run loop waits, in its common modes: while a modal dialog runs too
        auto observer = CFRunLoopObserverCreate(null, beforeWaiting, 1, 0, &onRunLoop, null);
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    }

    private alias SendEvent = extern (C) void function(void*, void*, void*) nothrow;
    private __gshared SendEvent sciterSendEvent; // what Sciter's window class did before
    private bool dialogOpen; // as the last turn of the run loop saw it

    // The events of the windows of Sciter go through onSendEvent from now on: those of the observed subclass too,
    // which inherits it
    private void withholdMouse()
    {
        auto windowClass = cls("Window");
        auto selector = sel_registerName("sendEvent:");
        // its own method or that of NSWindow: either way what is called after ours
        sciterSendEvent = cast(SendEvent) class_getMethodImplementation(windowClass, selector);
        class_replaceMethod(windowClass, selector, cast(void*) &onSendEvent, "v@:@");
    }

    private extern (C) void onSendEvent(void* window, void* selector, void* event) nothrow
    {
        try
        {
            const type = msg!ulong(event, "type");
            if (withheld(type, window is mainNsWindow, dialogOpen))
                return;
        }
        catch (Exception e)
        {
            // delivered, as without the hook
        }
        sciterSendEvent(window, selector, event);
    }

    private alias Terminate = extern (C) void function(void*, void*, void*) nothrow;
    private alias ValidateMenuItem = extern (C) bool function(void*, void*, void*) nothrow;
    private __gshared Terminate appTerminate; // what the application's class did before
    private __gshared ValidateMenuItem appValidateMenuItem; // null when the class had none: every item enabled
    private void* openDialog; // a dialog open, as the last turn of the run loop saw it: brought forward on Quit

    // terminate: of the application from now on goes through onTerminate (Quit of the menu, of the Dock, logging out),
    // and AppKit asks onValidateMenuItem whether Quit is enabled. On the class of the application itself: Sciter's
    // may be a subclass of NSApplication
    private void holdQuit()
    {
        auto appClass = object_getClass(msg(cls("NSApplication"), "sharedApplication"));
        auto terminate = sel_registerName("terminate:");
        appTerminate = cast(Terminate) class_getMethodImplementation(appClass, terminate);
        class_replaceMethod(appClass, terminate, cast(void*) &onTerminate, "v@:@");

        auto validate = sel_registerName("validateMenuItem:");
        if (class_getInstanceMethod(appClass, validate) !is null)
            appValidateMenuItem = cast(ValidateMenuItem) class_getMethodImplementation(appClass, validate);
        class_replaceMethod(appClass, validate, cast(void*) &onValidateMenuItem, "B@:@");
    }

    private extern (C) void onTerminate(void* app, void* selector, void* sender) nothrow
    {
        if (quitHeld(dialogOpen))
        {
            NSBeep();
            try
            {
                if (openDialog !is null)
                    msg!void(openDialog, "makeKeyAndOrderFront:", null);
            }
            catch (Exception e)
            {
                // the dialog stays where it is: the beep tells why nothing happened
            }
            return;
        }
        appTerminate(app, selector, sender);
    }

    private extern (C) bool onValidateMenuItem(void* app, void* selector, void* item) nothrow
    {
        bool otherwise = true;
        try
        {
            // without a validateMenuItem: of its own AppKit would ask validateUserInterfaceItem:, if there is one
            if (appValidateMenuItem !is null)
                otherwise = appValidateMenuItem(app, selector, item);
            else if (msg!bool(app, "respondsToSelector:", sel_registerName("validateUserInterfaceItem:")))
                otherwise = msg!bool(app, "validateUserInterfaceItem:", item);
            auto action = msg(item, "action");
            return menuItemEnabled(action is null ? "" : sel_getName(action).fromStringz, dialogOpen, otherwise);
        }
        catch (Exception e)
            return otherwise;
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
        void* anyDialog;
        scope (success)
        {
            dialogOpen = anyDialog !is null;
            openDialog = anyDialog;
        }
        const level = dialogLevel(msg!bool(app, "isActive"));
        auto windows = msg(app, "windows");
        foreach (i; 0 .. msg!ulong(windows, "count"))
        {
            auto window = msg(windows, "objectAtIndex:", i);
            // set only when it differs: setting a level orders the window anew
            if (!isDialog(object_getClassName(window).fromStringz, msg!ulong(window, "styleMask"),
                    msg!bool(window, "isVisible"), window is mainNsWindow))
                continue;
            anyDialog = window;
            if (msg!long(window, "level") == level)
                continue;
            msg!void(window, "setLevel:", level);
            // Lowered, it may land under the main window (seen after a click on another application's window): put
            // right over it, which neither activates the application nor raises it over the others
            if (level == normalLevel)
                msg!void(window, "orderWindow:relativeTo:", above, msg!long(mainNsWindow, "windowNumber"));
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

@("withheld: the presses, moves, entering and the wheel of the mouse over the main window under a dialog")
unittest
{
    import std.conv : to;

    // NSEventType: the buttons down and up, moved, dragged, entered; the wheel; the other buttons
    foreach (type; [1, 2, 3, 4, 5, 6, 7, 8, 22, 25, 26, 27])
        assert(withheld(type, true, true), "event type " ~ type.to!string);
}

@("withheld: nothing without a dialog, of a dialog itself, the mouse leaving, keys and the rest")
unittest
{
    assert(!withheld(1, true, false), "no dialog");
    assert(!withheld(1, false, true), "the dialog and the popups get their mouse");
    // mouseExited, keys down and up, flags, the events of AppKit, of the system, the cursor
    foreach (type; [9, 10, 11, 12, 13, 14, 17])
        assert(!withheld(type, true, true));
}

@("quitHeld: while a dialog is open, not without one")
unittest
{
    assert(quitHeld(true), "a dialog open: quitting would crash Sciter");
    assert(!quitHeld(false));
}

@("menuItemEnabled: Quit greyed while a dialog is open, the rest as AppKit says")
unittest
{
    assert(!menuItemEnabled("terminate:", true, true), "Quit with a dialog open");
    assert(menuItemEnabled("terminate:", false, true), "Quit without a dialog");
    assert(menuItemEnabled("copy:", true, true), "another item with a dialog open");
    assert(!menuItemEnabled("copy:", true, false), "another item disabled by AppKit stays so");
    assert(!menuItemEnabled("terminate:", false, false), "Quit disabled by AppKit stays so");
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
