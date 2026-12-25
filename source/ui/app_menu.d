//! The main menu of the window, described once for every platform: its entries for each
//! platform (`appMenu`), the texts of their shortcuts, and the menu as JSON for the script,
//! which draws it on Windows and Linux as a flat list behind a button (`windowMenuJson`;
//! `menuJson`: what the items are, not how they are drawn). Free of Sciter: the native macOS
//! menu is built from it by `ui/main_menu_loader`.
module ui.app_menu;


/// The platform whose conventions a menu follows.
enum MenuPlatform
{
    mac,
    windows,
    linux,
}

/// The platform this build runs on.
MenuPlatform hostMenuPlatform() pure nothrow @nogc @safe
{
    version (OSX)
        return MenuPlatform.mac;
    else version (Windows)
        return MenuPlatform.windows;
    else
        return MenuPlatform.linux;
}

/// The menu the window has: of which platform, and whether the script draws it (not on macOS,
/// where the menu is native; the script still uses its shortcut texts).
struct WindowMenu
{
    MenuPlatform platform;
    bool drawn;
}

/// The menu of the window on `host`.
/// @param forced - "windows" or "linux": the interface of that platform on any platform, for a
///     try (the environment variable UI_PLATFORM); anything else is ignored
WindowMenu windowMenu(MenuPlatform host, string forced) pure nothrow @safe
{
    if (forced == "windows")
        return WindowMenu(MenuPlatform.windows, true);
    if (forced == "linux")
        return WindowMenu(MenuPlatform.linux, true);
    return WindowMenu(host, host != MenuPlatform.mac);
}

/// The commands of the menu, given to the script's `onMenuCommand(id)` on every platform.
enum MenuCommand : string
{
    settings = "app.settings",
    quit = "app.quit",
    about = "app.about",
    openFile = "file.open",
    openStream = "file.openStream",
    minimize = "window.minimize",
    goToMessage = "navigation.goToMessage",
    find = "navigation.find",
    zoomIn = "view.zoomIn", /// the text of the log tables larger, in every document: the one size of Settings
    zoomOut = "view.zoomOut",
    zoomReset = "view.zoomReset", /// back to the normal size, 100%
    bottomPanel = "view.bottomPanel", /// hides the bottom panel of the documents, or shows it again
}

/// What of the state of the window the menu shows: the labels that follow it and the commands that can be chosen. By
/// default no document is on the screen
struct MenuState
{
    bool bottomPanelShown = true; /// the bottom panel of the documents is shown, not collapsed
    bool documentShown; /// a document is on the screen: not the start screen, not the New Tab
}

/// A key combination, independent of the platform.
struct Shortcut
{
    string key; /// "O", ",", "F4"; empty: no shortcut
    bool primary; /// Cmd on macOS, Ctrl elsewhere
    bool shift;
    bool alt; /// Option on macOS
    bool bySystem; /// the OS handles it itself (Alt+F4): only shown next to the item

    bool isNone() const scope pure nothrow @nogc @safe => key.length == 0;
}

/// The primary modifier (Cmd / Ctrl) with `key`.
Shortcut primary(string key, bool shift = false) pure nothrow @nogc @safe
{
    return Shortcut(key, true, shift, false);
}

/// What an entry of the bar is on macOS.
enum MenuRole
{
    none,
    app, /// the application menu: merged into the one macOS already has
}

/// What an item of the menu is.
enum MenuItemKind
{
    command,
    separator,
    submenu, /// an entry of the bar, or a nested menu; may be empty
}

/// An item of the menu: a command, a separator or a submenu.
struct MenuItem
{
    MenuItemKind kind;
    string id; /// the command; empty for a separator or a submenu
    string label; /// as shown
    Shortcut shortcut;
    MenuItem[] items; /// of a submenu
    MenuRole role;
    bool disabled; /// of a command: it can't be chosen now, by its key either
}

MenuItem command(string id, string label, Shortcut shortcut = Shortcut.init) pure nothrow @safe
{
    return MenuItem(MenuItemKind.command, id, label, shortcut);
}

MenuItem separator() pure nothrow @safe
{
    return MenuItem(MenuItemKind.separator);
}

MenuItem submenu(string label, MenuItem[] items, MenuRole role = MenuRole.none) pure nothrow @safe
{
    MenuItem item;
    item.kind = MenuItemKind.submenu;
    item.label = label;
    item.items = items;
    item.role = role;
    return item;
}

/// The items of the macOS application menu to put at the top of the one macOS already has:
/// without Quit (it has its own), without separators left at the edges or doubled, and a
/// separator after them, before the system items. Empty if nothing is left.
MenuItem[] macAppMenuMerge(MenuItem[] items) pure nothrow @safe
{
    MenuItem[] merged;
    foreach (ref item; items)
    {
        if (item.kind == MenuItemKind.command && item.id == MenuCommand.quit)
            continue;
        if (item.kind == MenuItemKind.separator
            && (merged.length == 0 || merged[$ - 1].kind == MenuItemKind.separator))
            continue;
        merged ~= item;
    }
    while (merged.length && merged[$ - 1].kind == MenuItemKind.separator)
        merged = merged[0 .. $ - 1];
    if (merged.length)
        merged ~= separator();
    return merged;
}

/// What translates the texts of the menu: the english text to the language of the interface.
alias Translate = string delegate(string text) pure @safe;

/// The menu of the window on `platform` in the state `state`, in english.
MenuItem[] appMenu(MenuPlatform platform, MenuState state = MenuState.init) pure @safe
{
    return appMenu(platform, delegate(string text) => text, state);
}

/// The menu of the window on `platform` in the state `state`, its labels translated by `tr`.
MenuItem[] appMenu(MenuPlatform platform, scope Translate tr, MenuState state = MenuState.init) pure @safe
{
    auto openFile = command(MenuCommand.openFile, tr("Open File..."), primary("O"));
    auto openStream = command(MenuCommand.openStream, tr("Open Stream..."));
    auto settings = command(MenuCommand.settings, tr("Settings..."), primary(","));
    auto about = command(MenuCommand.about, tr("About"));
    auto bottomPanel = command(MenuCommand.bottomPanel,
        state.bottomPanelShown ? tr("Hide Bottom Panel") : tr("Show Bottom Panel"), primary("J"));
    auto find = command(MenuCommand.find, tr("Find"), primary("F"));
    auto goToMessage = command(MenuCommand.goToMessage, tr("Go to Message..."), primary("G"));
    auto zoomIn = command(MenuCommand.zoomIn, tr("Zoom In"), primary("+"));
    auto zoomOut = command(MenuCommand.zoomOut, tr("Zoom Out"), primary("-"));
    auto zoomReset = command(MenuCommand.zoomReset, tr("Reset Zoom"), primary("0"));
    // what acts on the document on the screen
    foreach (item; [&bottomPanel, &find, &goToMessage, &zoomIn, &zoomOut, &zoomReset])
        item.disabled = !state.documentShown;
    // Windows and Linux: a short flat list behind a button, as GNOME's main menu (the choice
    // of the project on Windows too); only the way out is the platform's
    auto flat(MenuItem quit) => [
        openFile, openStream, separator(),
        find, goToMessage, bottomPanel, separator(),
        zoomIn, zoomOut, zoomReset, separator(),
        settings, about, separator(),
        quit,
    ];
    final switch (platform)
    {
    case MenuPlatform.mac:
        return [
            submenu("Log Tracy", [
                about, separator(), settings, separator(), command(MenuCommand.quit, tr("Quit"), primary("Q")),
            ], MenuRole.app),
            submenu(tr("File"), [openFile, openStream]),
            submenu(tr("View"), [bottomPanel, separator(), zoomIn, zoomOut, zoomReset]),
            submenu(tr("Navigation"), [find, goToMessage]),
            submenu(tr("Window"), [command(MenuCommand.minimize, tr("Minimize"), primary("M"))]),
        ];
    case MenuPlatform.windows:
        return flat(command(MenuCommand.quit, tr("Exit"), Shortcut("F4", false, false, true, true)));
    case MenuPlatform.linux:
        return flat(command(MenuCommand.quit, tr("Quit"), primary("Q")));
    }
}

/// The text of `s` as `platform` shows it next to an item: "⇧⌘S", "Ctrl+Shift+S".
string shortcutText(in Shortcut s, MenuPlatform platform) pure @safe
{
    if (s.isNone)
        return "";
    if (platform == MenuPlatform.mac) // the order of the macOS menus: ⌃⌥⇧⌘
        return (s.alt ? "⌥" : "") ~ (s.shift ? "⇧" : "") ~ (s.primary ? "⌘" : "") ~ s.key;
    return (s.primary ? "Ctrl+" : "") ~ (s.alt ? "Alt+" : "") ~ (s.shift ? "Shift+" : "") ~ s.key;
}

/// The key equivalent of an NSMenuItem: a character key in lower case, F1..F12 as the
/// function key characters of AppKit (NSF1FunctionKey...).
string macKeyEquivalent(const Shortcut s) pure @safe
{
    import std.conv : to;
    import std.uni : toLower;

    if (s.key.length >= 2 && s.key[0] == 'F')
    {
        int n;
        try
            n = s.key[1 .. $].to!int;
        catch (Exception)
            return s.key.toLower;
        if (n >= 1 && n <= 35)
            return [cast(dchar)(0xF704 + n - 1)].to!string;
    }
    return s.key.toLower;
}

/// The key equivalent modifier mask of an NSMenuItem (NSEventModifierFlags).
ulong macModifierMask(in Shortcut s) pure nothrow @nogc @safe
{
    enum ulong shift = 1UL << 17, option = 1UL << 19, cmd = 1UL << 20;
    return (s.primary ? cmd : 0) | (s.shift ? shift : 0) | (s.alt ? option : 0);
}

/// The `KeyboardEvent.code` of the key of a shortcut: "KeyO", "Digit1", "Comma", "F4"; "+" is that of
/// the key that carries it (Equal), as browsers show the zoom; null for another character that is no key
/// of its own, such a shortcut can't work.
string domKeyCode(string key) pure @safe
{
    import std.ascii : isAlpha, isDigit, toUpper;

    if (key.length == 1)
    {
        const c = key[0];
        if (c.isAlpha)
            return "Key" ~ c.toUpper;
        if (c.isDigit)
            return "Digit" ~ c;
        switch (c)
        {
        case ',': return "Comma";
        case '.': return "Period";
        case '/': return "Slash";
        case ';': return "Semicolon";
        case '-': return "Minus";
        case '=': return "Equal";
        case '+': return "Equal";
        case '[': return "BracketLeft";
        case ']': return "BracketRight";
        case '\'': return "Quote";
        case '`': return "Backquote";
        case '\\': return "Backslash";
        case ' ': return "Space";
        default: return null;
        }
    }
    import std.utf : count;

    if (key.count == 1)
        return null; // a character with no key of its own on the US layout
    return key; // F4, Delete, ...: named as they are
}

/// The menu for the script to show: what the items are, not how Sciter draws
/// them. `[{"label", "items": [...]}]`, an item `{"command", "label", "shortcut"?}`,
/// `{"separator": true}` or `{"label", "items"}`, a label as shown, `"disabled": true` of a command that can't be
/// chosen now; a shortcut `{"text" (as `platform` shows it),
/// "code" (`KeyboardEvent.code`), "ctrl" (the primary modifier), "shift", "alt", "bySystem"}`.
string menuJson(MenuItem[] bar, MenuPlatform platform) @safe
{
    return menuJsonValue(bar, platform).toString();
}

/// The menu of the window for the script in the state `state`, its labels translated by `tr`: `{"drawn": whether
/// it draws it, "platform": "mac" | "windows" | "linux", the interface of which platform, "menus": menuJson}`.
string windowMenuJson(WindowMenu menu, scope Translate tr, MenuState state = MenuState.init) @safe
{
    import std.conv : to;
    import std.json : JSONValue;

    JSONValue json;
    json["drawn"] = menu.drawn;
    json["platform"] = to!string(menu.platform);
    json["menus"] = menuJsonValue(appMenu(menu.platform, tr, state), menu.platform);
    return json.toString();
}

private auto menuJsonValue(MenuItem[] bar, MenuPlatform platform) @safe
{
    import std.json : JSONValue;

    JSONValue itemJson(ref MenuItem item)
    {
        JSONValue json;
        final switch (item.kind)
        {
        case MenuItemKind.separator:
            json["separator"] = true;
            break;
        case MenuItemKind.submenu:
            json["label"] = item.label;
            JSONValue[] items;
            foreach (ref sub; item.items)
                items ~= itemJson(sub);
            json["items"] = JSONValue(items);
            break;
        case MenuItemKind.command:
            json["command"] = item.id;
            json["label"] = item.label;
            if (item.disabled)
                json["disabled"] = true;
            if (!item.shortcut.isNone)
            {
                JSONValue s;
                s["text"] = shortcutText(item.shortcut, platform);
                s["code"] = domKeyCode(item.shortcut.key);
                s["ctrl"] = item.shortcut.primary;
                s["shift"] = item.shortcut.shift;
                s["alt"] = item.shortcut.alt;
                s["bySystem"] = item.shortcut.bySystem;
                json["shortcut"] = s;
            }
            break;
        }
        return json;
    }

    JSONValue[] entries;
    foreach (ref entry; bar)
        entries ~= itemJson(entry);
    return JSONValue(entries);
}

version (unittest)
{
    private const(MenuItem)* find(return scope const(MenuItem)[] items, string id) pure nothrow @safe
    {
        foreach (ref item; items)
        {
            if (item.id == id)
                return &item;
            if (auto found = find(item.items, id))
                return found;
        }
        return null;
    }
}

@("every platform has the same commands")
unittest
{
    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto bar = appMenu(platform);
        foreach (id; [MenuCommand.openFile, MenuCommand.settings, MenuCommand.quit, MenuCommand.goToMessage, MenuCommand.find,
                MenuCommand.bottomPanel, MenuCommand.about])
            assert(find(bar, id) !is null, "a platform lacks " ~ id);
    }
}

@("Open Stream: on every platform right after Open File, with no shortcut")
unittest
{
    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto bar = appMenu(platform);
        auto stream = find(bar, MenuCommand.openStream);
        assert(stream !is null && stream.shortcut.isNone);
        auto holder = platform == MenuPlatform.mac ? bar[1].items : bar;
        assert(holder[0].id == MenuCommand.openFile && holder[1].id == MenuCommand.openStream);
    }
}

@("appMenu: a command that opens a dialog ends in three dots, one that acts at once has none")
unittest
{
    import std.algorithm.searching : endsWith;

    static bool dotted(string label)
    {
        return label.endsWith("...") || label.endsWith("…");
    }

    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto bar = appMenu(platform);
        foreach (id; [MenuCommand.openFile, MenuCommand.openStream, MenuCommand.settings, MenuCommand.goToMessage])
            assert(dotted(find(bar, id).label), "opens a dialog: " ~ id);
        foreach (id; [MenuCommand.find, MenuCommand.bottomPanel, MenuCommand.quit])
            assert(!dotted(find(bar, id).label), "acts at once: " ~ id);
    }
}

@("macOS: Go to Message and Find in Navigation, the bottom panel in View right after File")
unittest
{
    auto bar = appMenu(MenuPlatform.mac);
    size_t file, view, navigation;
    foreach (i, ref menu; bar)
    {
        if (menu.label == "File")
            file = i;
        if (menu.label == "View")
            view = i;
        if (menu.label == "Navigation")
            navigation = i;
    }
    assert(view == file + 1, "View right after File");
    assert(find(bar[view].items, MenuCommand.bottomPanel) !is null, "not in View");
    assert(find(bar[navigation].items, MenuCommand.goToMessage) !is null, "not in Navigation");
    assert(find(bar[navigation].items, MenuCommand.find) !is null, "not in Navigation");
}

@("the shortcuts of Find, Go to Message, the bottom panel; its label follows the state")
unittest
{
    import std.algorithm.searching : startsWith;

    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto bar = appMenu(platform);
        assert(find(bar, MenuCommand.find).shortcut == primary("F"));
        assert(find(bar, MenuCommand.goToMessage).shortcut == primary("G"));
        assert(find(bar, MenuCommand.bottomPanel).shortcut == primary("J"));
        assert(find(bar, MenuCommand.bottomPanel).label.startsWith("Hide"), "shown: hides it");
        assert(find(appMenu(platform, MenuState(false)), MenuCommand.bottomPanel).label.startsWith("Show"), "collapsed: shows it");
    }
}

@("appMenu: the zoom: on every platform, shown with plus, minus and zero and the key of the platform")
unittest
{
    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto bar = appMenu(platform);
        foreach (id, key; [MenuCommand.zoomIn: "+", MenuCommand.zoomOut: "-", MenuCommand.zoomReset: "0"])
        {
            const item = find(bar, id);
            assert(item !is null, "a platform lacks " ~ id);
            assert(item.shortcut == primary(key), id);
        }
    }
    assert(find(appMenu(MenuPlatform.mac)[2].items, MenuCommand.zoomIn) !is null, "in View");
}

@("appMenu: a command of a document is disabled while none is on the screen, the others never are")
unittest
{
    const ofDocument = [MenuCommand.find, MenuCommand.goToMessage, MenuCommand.bottomPanel, MenuCommand.zoomIn,
        MenuCommand.zoomOut, MenuCommand.zoomReset];
    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
        foreach (shown; [false, true])
        {
            auto bar = appMenu(platform, MenuState(bottomPanelShown: true, documentShown: shown));
            foreach (id; [MenuCommand.openFile, MenuCommand.openStream, MenuCommand.settings, MenuCommand.about, MenuCommand.quit])
                assert(!find(bar, id).disabled, id);
            foreach (id; ofDocument)
                assert(find(bar, id).disabled == !shown, id);
        }
}

@("menuJson: a disabled command says so, another doesn't")
unittest
{
    import std.json : parseJSON;

    auto off = command("a", "A");
    off.disabled = true;
    const json = parseJSON(menuJson([off, command("b", "B")], MenuPlatform.windows));
    assert(json[0]["disabled"].boolean && "disabled" !in json[1]);
}

@("windowMenuJson: the label of the bottom panel by the state")
unittest
{
    import std.algorithm.searching : startsWith;
    import std.json : JSONValue, parseJSON;

    string bottomPanelLabel(JSONValue json)
    {
        foreach (item; json["menus"].array)
            if ("command" in item && item["command"].str == MenuCommand.bottomPanel)
                return item["label"].str;
        return null;
    }

    const menu = windowMenu(MenuPlatform.windows, "");
    const shown = bottomPanelLabel(parseJSON(windowMenuJson(menu, delegate(string text) => text)));
    const collapsed = bottomPanelLabel(parseJSON(windowMenuJson(menu, delegate(string text) => text, MenuState(false))));
    assert(shown == find(appMenu(MenuPlatform.windows), MenuCommand.bottomPanel).label);
    assert(collapsed == find(appMenu(MenuPlatform.windows, MenuState(false)), MenuCommand.bottomPanel).label);
    assert(shown.startsWith("Hide") && collapsed.startsWith("Show"));
}

@("macOS: the application menu holds Settings and Quit, Window holds Minimize")
unittest
{
    auto bar = appMenu(MenuPlatform.mac);
    assert(bar[0].role == MenuRole.app);
    assert(find(bar[0].items, MenuCommand.settings) !is null);
    assert(find(bar[0].items, MenuCommand.quit) !is null);
    assert(find(bar, MenuCommand.minimize) !is null);
    assert(find(bar, MenuCommand.quit).shortcut == primary("Q"));
}

@("Windows and Linux: one flat list behind the menu button, ending with Exit Alt+F4 / Quit Ctrl+Q")
unittest
{
    foreach (shown; [true, false])
    {
        auto windows = appMenu(MenuPlatform.windows, MenuState(shown));
        auto linux = appMenu(MenuPlatform.linux, MenuState(shown));
        foreach (ref item; windows)
            assert(item.kind != MenuItemKind.submenu, item.label);
        assert(windows[0].id == MenuCommand.openFile);
        assert(find(windows, MenuCommand.minimize) is null);
        assert(windows[0 .. $ - 1] == linux[0 .. $ - 1], "the same but the quit");
        assert(windows[$ - 1].id == MenuCommand.quit && linux[$ - 1].id == MenuCommand.quit);
        assert(windows[$ - 1].label == "Exit");
        assert(shortcutText(windows[$ - 1].shortcut, MenuPlatform.windows) == "Alt+F4");
        assert(linux[$ - 1].label == "Quit");
        assert(shortcutText(linux[$ - 1].shortcut, MenuPlatform.linux) == "Ctrl+Q");
    }
}

@("About: first in the application menu of macOS, after Settings before the way out elsewhere; no shortcut, no three dots, no name of the application")
unittest
{
    import std.algorithm.searching : canFind, countUntil, endsWith;

    auto mac = appMenu(MenuPlatform.mac)[0].items;
    assert(mac[0].id == MenuCommand.about && mac[1].kind == MenuItemKind.separator, "first, apart");
    foreach (platform; [MenuPlatform.windows, MenuPlatform.linux])
    {
        auto list = appMenu(platform);
        const settings = list.countUntil!(item => item.id == MenuCommand.settings);
        assert(settings >= 0 && list[settings + 1].id == MenuCommand.about, "next to Settings");
        assert(list[$ - 1].id == MenuCommand.quit, "before the way out");
    }
    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
    {
        auto about = find(appMenu(platform), MenuCommand.about);
        assert(about !is null && about.shortcut.isNone);
        const appName = appMenu(MenuPlatform.mac)[0].label;
        assert(!about.label.canFind(appName) && !about.label.endsWith("...") && !about.label.endsWith("…"), about.label);
    }
}

@("the labels of every menu are as shown: no mnemonics")
unittest
{
    import std.algorithm : canFind;

    void check(MenuItem[] items)
    {
        foreach (ref item; items)
        {
            assert(!item.label.canFind('&'), item.label);
            check(item.items);
        }
    }

    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
        check(appMenu(platform));
}

@("shortcut texts by platform")
unittest
{
    assert(shortcutText(primary("O"), MenuPlatform.mac) == "⌘O");
    assert(shortcutText(primary("S", true), MenuPlatform.mac) == "⇧⌘S");
    assert(shortcutText(Shortcut("F", true, true, true), MenuPlatform.mac) == "⌥⇧⌘F");
    assert(shortcutText(primary("O"), MenuPlatform.windows) == "Ctrl+O");
    assert(shortcutText(Shortcut("F", true, true, true), MenuPlatform.linux) == "Ctrl+Alt+Shift+F");
    assert(shortcutText(Shortcut.init, MenuPlatform.windows) == "");
}

@("macOS key equivalent and modifier mask")
unittest
{
    assert(macKeyEquivalent(primary("O")) == "o");
    assert(macKeyEquivalent(primary(",")) == ",");
    assert(macKeyEquivalent(Shortcut.init) == "");
    assert(macKeyEquivalent(Shortcut("F4", false, false, true)) == "\uF707");
    assert(macKeyEquivalent(Shortcut("F", true)) == "f");
    assert(macModifierMask(primary("O")) == 1UL << 20);
    assert(macModifierMask(Shortcut("F", true, true, true)) == (1UL << 20 | 1UL << 17 | 1UL << 19));
}

@("macOS application menu merged into the existing one: no Quit, one separator before the system items")
unittest
{
    auto merged = macAppMenuMerge(appMenu(MenuPlatform.mac)[0].items);
    assert(merged.length == 4);
    assert(merged[0].id == MenuCommand.about);
    assert(merged[1].kind == MenuItemKind.separator);
    assert(merged[2].id == MenuCommand.settings);
    assert(merged[3].kind == MenuItemKind.separator);

    auto items = [separator(), command("a", "A"), separator(), separator(), command("b", "B"),
        separator(), command(MenuCommand.quit, "Quit")];
    import std.algorithm : map;
    import std.array : array;
    assert(macAppMenuMerge(items).map!(i => i.kind).array == [MenuItemKind.command,
        MenuItemKind.separator, MenuItemKind.command, MenuItemKind.separator]);
    assert(macAppMenuMerge([command(MenuCommand.quit, "Quit")]).length == 0);
}

@("the menu of the window: drawn by the script but on macOS, any for a try (UI_PLATFORM)")
unittest
{
    assert(windowMenu(MenuPlatform.mac, "") == WindowMenu(MenuPlatform.mac, false));
    assert(windowMenu(MenuPlatform.mac, "nonsense") == WindowMenu(MenuPlatform.mac, false));
    assert(windowMenu(MenuPlatform.mac, "windows") == WindowMenu(MenuPlatform.windows, true));
    assert(windowMenu(MenuPlatform.mac, "linux") == WindowMenu(MenuPlatform.linux, true));
    assert(windowMenu(MenuPlatform.windows, "") == WindowMenu(MenuPlatform.windows, true));
    assert(windowMenu(MenuPlatform.linux, "windows") == WindowMenu(MenuPlatform.windows, true));
}

@("DOM key codes of shortcut keys")
unittest
{
    assert(domKeyCode("O") == "KeyO");
    assert(domKeyCode("o") == "KeyO");
    assert(domKeyCode("1") == "Digit1");
    assert(domKeyCode(",") == "Comma");
    assert(domKeyCode(".") == "Period");
    assert(domKeyCode("F4") == "F4");
    assert(domKeyCode("[") == "BracketLeft");
    assert(domKeyCode("'") == "Quote");
    assert(domKeyCode(" ") == "Space");
    assert(domKeyCode("+") == "Equal", "the key that carries it: as the browsers show the zoom");
    assert(domKeyCode("*") is null); // no key of its own
    assert(domKeyCode("é") is null);
}

@("every shortcut of the menu has a DOM key code")
unittest
{
    void check(MenuItem[] items)
    {
        foreach (ref item; items)
        {
            check(item.items);
            if (!item.shortcut.isNone)
                assert(domKeyCode(item.shortcut.key) !is null, item.shortcut.key);
        }
    }

    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
        check(appMenu(platform));
}

@("menu for the script: submenus, commands, separators, shortcuts by platform")
unittest
{
    import std.json : parseJSON;

    auto bar = [
        submenu("File", [
            command("file.open", "Open", primary("O")),
            separator(),
            command("none", "None"),
            submenu("Recent", []),
            command("app.quit", "Exit", Shortcut("F4", false, false, true, true)),
        ]),
    ];
    assert(parseJSON(menuJson(bar, MenuPlatform.windows)) == parseJSON(`[{"label": "File", "items": [
        {"command": "file.open", "label": "Open", "shortcut": {"text": "Ctrl+O", "code": "KeyO",
            "ctrl": true, "shift": false, "alt": false, "bySystem": false}},
        {"separator": true},
        {"command": "none", "label": "None"},
        {"label": "Recent", "items": []},
        {"command": "app.quit", "label": "Exit", "shortcut": {"text": "Alt+F4", "code": "F4",
            "ctrl": false, "shift": false, "alt": true, "bySystem": true}}
    ]}]`));
    auto mac = parseJSON(menuJson([submenu("File", [command("a", "A", primary("S", true))])], MenuPlatform.mac));
    assert(mac[0]["items"][0]["shortcut"]["text"].str == "⇧⌘S");
}

@("appMenu: the labels are translated, the name of the application is not")
unittest
{
    const english = appMenu(MenuPlatform.windows);
    const quitLabel = english[$ - 1].label; // the one text of the catalog here
    string translateQuitOnly(string text) pure @safe
    {
        return text == quitLabel ? "Выход" : text;
    }

    const list = appMenu(MenuPlatform.windows, &translateQuitOnly);
    assert(list[$ - 1].label == "Выход");
    assert(list[0].label == english[0].label, "a text not translated stays as it is");

    string bracketAll(string text) pure @safe
    {
        return "<" ~ text ~ ">";
    }

    static void assertAllBracketed(const(MenuItem)[] translated, const(MenuItem)[] plain)
    {
        assert(translated.length == plain.length);
        foreach (i, ref item; translated)
        {
            if (item.kind != MenuItemKind.separator)
            {
                // the application menu is named as the application: no text to translate
                const expected = item.role == MenuRole.app ? plain[i].label : "<" ~ plain[i].label ~ ">";
                assert(item.label == expected, item.label);
            }
            assertAllBracketed(item.items, plain[i].items);
        }
    }

    foreach (platform; [MenuPlatform.mac, MenuPlatform.windows, MenuPlatform.linux])
        assertAllBracketed(appMenu(platform, &bracketAll), appMenu(platform));
}

@("windowMenuJson: the menu translated")
unittest
{
    import std.json : parseJSON;

    string upper(string text) pure @safe
    {
        import std.uni : toUpper;
        return text.toUpper;
    }

    const menu = windowMenu(MenuPlatform.windows, "");
    const json = parseJSON(windowMenuJson(menu, &upper));
    const english = parseJSON(windowMenuJson(menu, delegate(string text) => text));
    assert(json["menus"][0]["label"].str == upper(english["menus"][0]["label"].str));
}

@("windowMenuJson: the platform whose conventions the script draws the menu by")
unittest
{
    import std.json : parseJSON;

    foreach (platform, name; [MenuPlatform.mac: "mac", MenuPlatform.windows: "windows", MenuPlatform.linux: "linux"])
        assert(parseJSON(windowMenuJson(windowMenu(MenuPlatform.mac, name == "mac" ? "" : name),
            delegate(string text) => text))["platform"].str == name);
}
