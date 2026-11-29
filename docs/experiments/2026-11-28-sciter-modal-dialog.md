# 6.0.5.6, macOS: popups and modal dialogs over their parent, and a crash with a dialog opened from a popup menu

A report for the author of Sciter. **Not sent yet.**

## Environment

- Sciter 6.0.5.6, `libsciter.dylib` of the SDK (`bin/macosx`)
- macOS 27.2, Apple M1 Pro
- My application: D over the C API, native menus; dialogs are opened with
  `Window.this.modal({url, alignment: -5, parameters})`

## In short

| # | What happens | My workaround | After it |
|---|---|---|---|
| 1 | `<select>` lists and context menus open behind their window | make each popup a child window | seen again |
| 2 | A modal dialog goes under its parent | raise the dialog's window level | stays above, doesn't move with the parent |
| 3 | The parent still gets the mouse under a dialog | drop the parent's mouse events | nothing shows over the dialog, tooltips beside it remain |
| 4 | Closing the application crashes while a dialog opened from a popup menu is up | none of its own | the close button is shut by that for 3, `Cmd+Q` still crashes (with any dialog, see the update) |

All of it seen in my application. It happens in `scapp` too, with the pages at the end. The `Cmd+Q` case of 4 turned out
to be a crash of its own, with any modal dialog: see "Quitting by `Cmd+Q`".

## 1. Popups open behind their window

The popup events come as usual (`popuprequest`, `popupready`, `popupdismissed`), the popup windows are created, but
they are ordered **behind** the window they belong to (`CGWindowListCopyWindowInfo`, on-screen order). Seen for the
drop-down list of a `<select>`, a context menu given by `evt.source` in `contextmenu`, and a text field's own context
menu (the last one in `scapp`). The same page in 6.0.5.5 shows the first two. `element.popup()` from script came in
front in `scapp`; in my application the first few opened that way were behind too.

## 2. A modal dialog goes under its parent

- A click on the parent covers the dialog: it blinks as if hiding behind the parent.
- Dragging the parent by its title bar brings it to the front; the dialog stays at its place on the screen and under
  the parent after the drag, until the parent is clicked again. Nothing tells the user why the parent doesn't answer.
- The system's modal file dialog does neither: clicks on its parent just do nothing.

In 6.0.5.5 the dialog was a child window of the parent (`[parent childWindows]` held it, it moved with the parent).

## 3. The parent still gets the mouse under a modal dialog

The `title` tooltips of the parent show **over the dialog**, in odd places; I noticed it after a tooltip had shown
beside the dialog. They stayed with my workaround for 1 switched off. With a hook on `sendEvent:` I saw the parent
receive, while the dialog was open, mouse moved, entered, exited, left button down, dragged and up.

## 4. A crash on closing the application with a dialog opened from a popup menu

The steps, in bare `scapp` (`menu.htm` below), with none of my workarounds:

1. a button opens a popup menu (`element.popup()`);
2. the click handler of a menu item opens a modal dialog;
3. with the dialog open, press the close button of the main window.

`SIGSEGV`:

```
html::view::on_mouse(int, unsigned int, unsigned int, gool::geom::point_t<int>, html::EVENT_SOURCE) +208
xwing::popup::on_mouse(int, unsigned int, unsigned int, gool::geom::point_t<int>, html::EVENT_SOURCE) +280
html::iwindow::handle_event(wing::event*) +1808
wing::internal::notifyMouseClick(wing::internal::window*, int, wing::KB_STATE, int) +124
AppKit  _routeLeftMouseUpEvent
AppKit  -[NSWindow(NSEventRouting) sendEvent:]
AppKit  -[NSApplication(NSEventRouting) sendEvent:]
wing::internal::PollEventsCocoa() +132
wing::waitEventsTimeout(double) +108
xwing::application::run() +104
SciterExecImp +640
```

My application crashes with the same frames at the same offsets (three crash reports; its loop goes through
`xwing::application::heartbit()` instead of `run()`). The dialog there is opened from an item of a context menu.

### Quitting by `Cmd+Q`

With the same dialog up, `Cmd+Q` crashes too, earlier and in another place (my application under `lldb`):
`EXC_BAD_ACCESS` at address `0x5b`, on `strb w8, [x0, #0x5b]` with a null `x0`.

```
wing::internal::notifyWindowClose(wing::internal::window*) +16
CoreFoundation, Foundation  -[NSNotificationCenter postNotificationName:object:userInfo:]
AppKit  -[NSApplication terminate:] +1616
AppKit  the key equivalent of the Quit menu item
wing::waitEventsTimeout(double) +108
xwing::view::do_event(html::DO_EVENT_MANNER, bool&) +156
xwing::view::show_modal() +408
qjs::window_modal(...) +1900
...     the click handler of the menu item
html::view::on_mouse(...) +184
xwing::popup::on_mouse(...) +280
html::iwindow::handle_event(wing::event*) +1808
wing::internal::notifyMouseClick(...) +124
AppKit  _routeLeftMouseUpEvent
```

### The cause, as I see it

The last stack shows that the loop of the modal dialog runs inside `xwing::popup::on_mouse`, while the release of the
mouse over the menu item is still being handled. My guess for the close button: closing the application destroys the
popup, and when the loop returns the engine goes on in `view::on_mouse` of a view that is gone. The fault addresses
differ from run to run there, which fits that.

With a dialog opened by a plain button (`parent.htm`) the close button has not crashed anything: three runs in
`scapp`.

### Update, 2026-11-29: `Cmd+Q` crashes with any modal dialog

`Cmd+Q` with a dialog opened by a plain button crashes too: bare `scapp`, `parent.htm`, under `lldb`, the same
`EXC_BAD_ACCESS` at `0x5b` in `notifyWindowClose +16`, from `-[NSApplication terminate:] +1616` inside
`xwing::view::show_modal() +408`. There is no popup in that stack: below `qjs::window_modal` come the button's click
handler, `html::view::handle_posted_event`, `process_posted_things`, `on_idle` and `xwing::application::run()`.

So the popup explains only the close button crash. The `Cmd+Q` one needs nothing but `terminate:` while `show_modal()`
runs; the guess above about the popup holds for the close button alone. The follow-up letter with all of it:
`2026-11-29-sciter-follow-up.md`.

## A guess at the common cause of 1 to 3

`libsciter.dylib` of 6.0.5.5 names the selector `addChildWindow:ordered:`, that of 6.0.5.6 does not. Neither names
`runModalForWindow:` or `beginModalSessionForWindow:`. My guess: 6.0.5.5 held popups and dialogs above as child
windows, 6.0.5.6 does not, and AppKit knows nothing of a dialog being modal, so it blocks nothing.

If the child link was removed because of what it did to dialogs in 6.0.5.5 (a dialog dragged with a lag, and vanished
when dragged to another display with separate Spaces), then what I'd hope for is both: a dialog that stays above its
parent and moves freely. I have not checked those two in 6.0.5.6.

## My workarounds

All of them live in one module and are temporary. Sciter's windows are of the class `Window`; a titled one is observed
by AppKit and shows as `NSKVONotifying_Window`. Written here in Objective-C terms (mine is in D).

A run loop observer (`kCFRunLoopBeforeWaiting`, common modes, so it runs while a dialog is open too):

```objc
// 2: every titled Sciter window but the main one is a dialog
NSInteger level = NSApp.isActive ? NSModalPanelWindowLevel : NSNormalWindowLevel;
if (dialog.level != level) {
    dialog.level = level;
    if (level == NSNormalWindowLevel)   // lowered, it could land under the parent
        [dialog orderWindow:NSWindowAbove relativeTo:mainWindow.windowNumber];
}
dialogOpen = /* any visible dialog */;

// 1: a visible Sciter window with no title bar and no parent is a popup;
// the owner is the key window, else the frontmost titled one
[owner addChildWindow:popup ordered:NSWindowAbove];
```

A replaced `sendEvent:` of the class `Window`, for 3:

```objc
- (void)sendEvent:(NSEvent *)event {
    // mouse down/up/moved/dragged/entered (types 1...8), wheel (22), other buttons (25...27);
    // not mouseExited (9), or what was hovered stays hovered
    if (self == mainWindow && dialogOpen && isWithheldMouseEvent(event.type)) return;
    originalSendEvent(self, _cmd, event);
}
```

What they leave:

- the dialog doesn't move with its parent;
- coming back from another application by clicking the parent, the dialog blinks;
- the parent can't be clicked or closed by its button while a dialog is open;
- the parent still shows tooltips **beside** the dialog, though its mouse events are dropped: I don't know where the
  position comes from;
- after 1, a very quick second press on a `<select>` is sometimes lost; I have not checked whether that is the engine
  or my workaround.

Not checked at all: Windows and Linux.

## Pages to reproduce

For 1, `popups.htm`: click the `<select>` (no list), right-click the grey block (no menu), click the button (the popup
opens).

```html
<html>
<head>
<title>popups behind</title>
<style>
  body { padding: 16dip; }
  select, button { margin-bottom: 12dip; }
  #area { width: 300dip; height: 80dip; background: #eee; padding: 8dip; margin-bottom: 12dip; }
</style>
</head>
<body>
  <div><select><option>one</option><option>two</option><option>three</option></select></div>
  <div #area>right click here</div>
  <div><input|text value="right click here too" size="30" /></div>
  <div><button #open>popup by script</button></div>
<script>
  document.$("#area").on("contextmenu", evt => {
    evt.source = Element.create(<menu class="context"><li>first item</li><li>second item</li></menu>);
    return true;
  });
  const button = document.$("#open");
  button.on("click", () => button.popup(Element.create(<menu><li>item</li></menu>), { anchorAt: 1, popupAt: 7 }));
</script>
</body>
</html>
```

For 2 and 3, `parent.htm` and `dialog.htm` side by side. Open the dialog, then: click the parent and drag it by its
title bar (2); rest the mouse on a row beside the dialog, then move over the dialog (3).

`parent.htm`:

```html
<html window-width="700" window-height="500">
<head>
<title>parent of a modal dialog</title>
<style>
  body { padding: 16dip; }
  div.row { padding: 12dip; border-bottom: 1dip solid #ccc; }
</style>
<script type="module">
  document.on("click", "button#open", () => {
    Window.this.modal({ url: __DIR__ + "dialog.htm", alignment: -5 });
  });
</script>
</head>
<body>
  <button #open>open the modal dialog</button>
  <div.row title="tooltip of row 1 of the parent">row 1</div>
  <div.row title="tooltip of row 2 of the parent">row 2</div>
  <div.row title="tooltip of row 3 of the parent">row 3</div>
  <div.row title="tooltip of row 4 of the parent">row 4</div>
  <div.row title="tooltip of row 5 of the parent">row 5</div>
  <div.row title="tooltip of row 6 of the parent">row 6</div>
</body>
</html>
```

`dialog.htm`:

```html
<html window-width="360" window-height="220">
<head>
<title>modal dialog</title>
<style> body { padding: 16dip; } </style>
</head>
<body>
  <p>A modal dialog without a tooltip of its own.</p>
  <select><option>one</option><option>two</option></select>
</body>
</html>
```

For 4, `menu.htm` beside `dialog.htm`: press the button, choose the item of the menu, then press the close button of
the main window.

`menu.htm`:

```html
<html window-width="700" window-height="500">
<head>
<title>modal dialog from a popup menu</title>
<style> body { padding: 16dip; } </style>
</head>
<body>
  <button #more>open the popup menu</button>
<script>
  const button = document.$("#more");
  button.on("click", () => {
    const menu = Element.create(<menu><li>open the modal dialog</li></menu>);
    menu.on("click", () => {
      Window.this.modal({ url: __DIR__ + "dialog.htm", alignment: -5 });
      return true;
    });
    button.popup(menu, { anchorAt: 1, popupAt: 7 });
  });
</script>
</body>
</html>
```
