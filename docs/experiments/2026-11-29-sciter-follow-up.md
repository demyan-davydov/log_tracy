# 6.0.5.6, macOS: a follow-up on popups behind their window: modal dialogs, the mouse under them, two crashes on quitting

A follow-up to my report on popups opened behind their window (`2026-11-26-sciter-popups-behind.md`). It gathers
what I found since; the record of the checks is `2026-11-28-sciter-modal-dialog.md`. **Not sent yet.**

---

Hello Andrey,

this follows my report on `<select>` lists and context menus opening behind their window in 6.0.5.6 on macOS. Working
around that, I ran into more of the same kind with modal dialogs, and into two crashes on quitting while a modal dialog
is open. Everything below happens in bare `scapp` too (pages at the end).

## Environment

- Sciter 6.0.5.6, `scapp` and `libsciter.dylib` of the SDK (`bin/macosx`)
- macOS 27.2, Apple M1 Pro
- My application: D over the C API, native menus; dialogs are opened with
  `Window.this.modal({url, alignment: -5, parameters})`

## In short

| # | What happens | In `scapp` |
|---|---|---|
| 1 | A modal dialog goes under its parent | yes |
| 2 | The parent still gets the mouse under a dialog: its tooltips show over the dialog | yes |
| 3 | A dialog opened from a popup menu item, then the main window's close button: `SIGSEGV` | yes |
| 4 | Any modal dialog (from a plain button too), then `Cmd+Q`: `EXC_BAD_ACCESS` | yes |

## 1. A modal dialog goes under its parent

- A click on the parent covers the dialog: it blinks as if hiding behind the parent.
- Dragging the parent by its title bar brings it to the front; the dialog stays at its place on the screen and under
  the parent, until the parent is clicked again. Nothing tells the user why the parent doesn't answer.
- The system's modal file dialog does neither: clicks on its parent just do nothing.

In 6.0.5.5 the dialog was a child window of the parent (`[parent childWindows]` held it, it moved with the parent).

## 2. The parent still gets the mouse under a modal dialog

The `title` tooltips of the parent show **over the dialog**, in odd places. They stay with my workaround for the popups
switched off. With a hook on `sendEvent:` I saw the parent receive, while the dialog was open, mouse moved, entered,
exited, left button down, dragged and up. So the parent can also be clicked, and closed by its button, under its own
modal dialog.

## 3. A crash: the close button with a dialog opened from a popup menu

1. a button opens a popup menu (`element.popup()`);
2. the click handler of a menu item opens a modal dialog;
3. with the dialog open, press the close button of the main window.

`SIGSEGV` (`scapp`):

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
`xwing::application::heartbit()` instead of `run()`). There the dialog is opened from an item of a context menu. With
the dialog opened by a plain button (`parent.htm`) I have not seen it: three runs in `scapp`.

### What I think it is

The loop of the modal dialog runs **inside** `xwing::popup::on_mouse`, while the release of the mouse over the menu
item is still being handled (in my application the stack of 4 shows `xwing::popup::on_mouse` under `show_modal`). Closing the
application destroys the popup, and when the loop returns the engine goes on in `view::on_mouse` of the popup's view,
which is gone. The fault addresses differ from run to run, which fits that.

## 4. A crash: `Cmd+Q` with any modal dialog open

1. open `parent.htm` and press its button: a modal dialog opens;
2. with the dialog open, press `Cmd+Q`.

`EXC_BAD_ACCESS` at address `0x5b`, on `strb w8, [x0, #0x5b]` with a null `x0`. The main thread (`scapp`, under
`lldb`):

```
wing::internal::notifyWindowClose(wing::internal::window*) +16
CoreFoundation  __CFNOTIFICATIONCENTER_IS_CALLING_OUT_TO_AN_OBSERVER__
Foundation  -[NSNotificationCenter postNotificationName:object:userInfo:]
AppKit  -[NSApplication terminate:] +1616
AppKit  -[NSMenu performKeyEquivalent:] ... (the Quit item, Cmd+Q)
AppKit  -[NSApplication(NSEventRouting) sendEvent:]
wing::internal::WaitEventsTimeoutCocoa(double) +100
wing::waitEventsTimeout(double) +108
xwing::view::do_event(html::DO_EVENT_MANNER, bool&) +156
xwing::view::show_modal() +408
qjs::window_modal(qjs::xcontext&, qjs::xview*, qjs::hvalue) +1900
...     the script's click handler of the button
html::event_target::handle_event(html::context&, html::event&, html::element*) +612
html::view::send_behavior_event(html::event_behavior&) +76
html::view::handle_posted_event(tool::handle<html::posted_event>) +112
html::view::process_posted_things(bool) +584
html::view::on_idle() +72
html::iwindow::handle_event(wing::event*) +1692
wing::internal::notifyWindowIdle(wing::internal::window*) +76
Foundation  __NSFireDelayedPerform
CoreFoundation  __CFRunLoopDoTimers
...
wing::internal::PollEventsCocoa() +168
wing::waitEventsTimeout(double) +108
xwing::application::run() +104
SciterExecImp +640
```

There is no popup in it: the dialog was opened by a plain button. My application crashes in the same place with a
dialog opened from a context menu item; there the frames under `qjs::window_modal` are those of the popup's mouse
release (`xwing::popup::on_mouse +280`, `html::view::on_mouse +184`), and the loop goes through
`xwing::application::heartbit()`. My Quit item is `terminate:` of `NSApplication`, and my
`applicationShouldTerminate:` returns `NSTerminateNow`.

So `terminate:` while `show_modal()` runs is enough. My guess: the windows are torn down first, and then AppKit posts
the close notification for a window whose `wing::internal::window` is already gone, so `notifyWindowClose` gets null.

3 and 4 are then two different crashes: 3 needs the dialog to be opened from a popup menu, 4 does not.

## A guess at the cause of 1 and 2, and of the popups

`libsciter.dylib` of 6.0.5.5 names the selector `addChildWindow:ordered:`, that of 6.0.5.6 does not. Neither names
`runModalForWindow:` or `beginModalSessionForWindow:`. My guess: 6.0.5.5 held popups and dialogs above as child
windows, 6.0.5.6 does not, and AppKit knows nothing of a dialog being modal, so it blocks nothing.

If the child link was removed because of what it did to dialogs in 6.0.5.5 (a dialog dragged with a lag, and vanished
when dragged to another display with separate Spaces), what I'd hope for is both: a dialog that stays above its parent
and moves freely. I have not checked those two in 6.0.5.6.

## My workarounds, and what they leave

All in one module, temporary. Sciter's windows are of the class `Window`; a titled one is observed by AppKit and shows
as `NSKVONotifying_Window`. In Objective-C terms (mine is in D):

A run loop observer (`kCFRunLoopBeforeWaiting`, common modes, so it runs while a dialog is open too):

```objc
// the popups (my last report): a visible Sciter window with no title bar and no parent;
// the owner is the key window, else the frontmost titled one
[owner addChildWindow:popup ordered:NSWindowAbove];

// 1: every titled Sciter window but the main one is a dialog
NSInteger level = NSApp.isActive ? NSModalPanelWindowLevel : NSNormalWindowLevel;
if (dialog.level != level) {
    dialog.level = level;
    if (level == NSNormalWindowLevel)   // lowered, it could land under the parent
        [dialog orderWindow:NSWindowAbove relativeTo:mainWindow.windowNumber];
}
dialogOpen = /* any visible dialog */;
```

A replaced `sendEvent:` of the class `Window`, for 2:

```objc
- (void)sendEvent:(NSEvent *)event {
    // mouse down/up/moved/dragged/entered (types 1...8), wheel (22), other buttons (25...27);
    // not mouseExited (9), or what was hovered stays hovered
    if (self == mainWindow && dialogOpen && isWithheldMouseEvent(event.type)) return;
    originalSendEvent(self, _cmd, event);
}
```

What is left:

- the dialog doesn't move with its parent;
- coming back from another application by clicking the parent, the dialog blinks;
- the parent still shows tooltips **beside** the dialog, though its mouse events are dropped: I don't know where their
  position comes from;
- 3 can't be reached in my application any more (the close button gets no mouse), but 4 can: I have nothing against
  it yet; refusing to quit from `applicationShouldTerminate:` while a dialog is open is what I would try;
- after the popup workaround a very quick second press on a `<select>` is sometimes lost; I have not checked whether
  that is the engine or my workaround.

Not checked at all: Windows and Linux.

## Pages to reproduce

`parent.htm`, `dialog.htm` and `menu.htm` side by side.

- 1 and 2: open `parent.htm`, press the button; click the parent and drag it by its title bar (1); rest the mouse on a
  row beside the dialog, then move over the dialog (2).
- 3: open `menu.htm`, press the button, choose the item of the menu, then press the close button of the main window.
- 4: open `parent.htm`, press the button, then `Cmd+Q`.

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

Thank you for looking into it.
