# 6.0.5.6, macOS: a modal dialog doesn't hold its parent window

Notes for a report to the author of Sciter, **not sent yet**. Still to do before sending: reproduce in `scapp` with a
page of its own and put the page at the end.

## Environment

- Sciter 6.0.5.6, `libsciter.dylib` of the SDK (`bin/macosx`)
- macOS 27.2, Apple M1 Pro
- Seen in my application with native menus, on 2026-11-28; none of it tried in `scapp` yet

## What happens

I open a dialog with `Window.this.modal({url, alignment: -5, parameters})`.

1. **The dialog can go under its parent.** A click on the parent covers the dialog (it blinks and comes back); dragging
   the parent by its title bar leaves the dialog at its place on the screen and under the parent, until the parent is
   clicked. The system's modal file dialog does neither.
2. **The parent still gets the mouse.** The `title` tooltips of the parent show over the dialog, in odd places. I saw
   them with my workaround for the popups (`2026-11-26-sciter-popups-behind.md`) switched off too.
3. **Closing the application with the dialog open crashes it** (`SIGSEGV`). I have three crash reports with this stack;
   how I closed the application is not noted:

```
libsciter.dylib  html::view::on_mouse(int, unsigned int, unsigned int, gool::geom::point_t<int>, html::EVENT_SOURCE) +208
libsciter.dylib  xwing::popup::on_mouse(int, unsigned int, unsigned int, gool::geom::point_t<int>, html::EVENT_SOURCE) +280
libsciter.dylib  html::iwindow::handle_event(wing::event*) +1808
libsciter.dylib  wing::internal::notifyMouseClick(wing::internal::window*, int, wing::KB_STATE, int) +124
AppKit           _routeLeftMouseUpEvent
AppKit           -[NSWindow(NSEventRouting) sendEvent:]
AppKit           -[NSApplication(NSEventRouting) sendEvent:]
libsciter.dylib  wing::internal::PollEventsCocoa() +132
libsciter.dylib  wing::waitEventsTimeout(double) +108
libsciter.dylib  xwing::application::heartbit(bool) +60
libsciter.dylib  SciterExecImp +616
```

The window handler of the main window is detached just before. My workaround for the popups was on in all three runs;
the one for the dialogs (below) was on in two.

## What the library shows

`libsciter.dylib` of 6.0.5.5 names the selector `addChildWindow:ordered:`, that of 6.0.5.6 does not. Neither names
`runModalForWindow:` or `beginModalSessionForWindow:`. My guess: 6.0.5.5 held the dialog and the popups above as child
windows, 6.0.5.6 does not, and AppKit knows nothing of the dialog being modal.

## What helps on my side

From the run loop observer that raises the popups:

- for 1: while my application is active I keep every dialog at `NSModalPanelWindowLevel`; otherwise I put it back to
  the normal level and order it right above the parent. The dialog stays above but does not move with its parent, and
  blinks when I come back from another application by clicking the parent;
- for 2: I replace `sendEvent:` of the class `Window` and drop the mouse events (not `mouseExited`) of the parent while
  a dialog is open. No tooltip shows over the dialog any more, though the parent still shows tooltips beside it. The
  close button of the parent does nothing then, so 3 can't happen through it; Cmd+Q with the dialog open doesn't
  crash.
