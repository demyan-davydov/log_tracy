# 6.0.5.7, macOS: thanks for the dialogs; a crash on the tooltip of a cut text, a `<select>` of a modal dialog opens behind it

A letter to the author of Sciter about 6.0.5.7, after the reports on 6.0.5.6 (`2026-11-26-sciter-popups-behind.md`,
`2026-11-28-sciter-modal-dialog.md`, `2026-11-29-sciter-follow-up.md`). **Not sent yet.**

---

Hello Andrey,

thank you for 6.0.5.7! I tried it in my application on macOS. The modal dialogs are fixed for me: they stay above their
parent and behave as real macOS modal windows, the parent gets no mouse under them, and `Cmd+Q` after a dialog no longer
crashes. I removed my workarounds for all of that. Thank you, that was a lot of code I'm glad to delete.

Two things are new: the application crashes on tooltips, and the list of a `<select>` in a modal dialog opens behind
the dialog. Both happen in bare `scapp` too. For the second I have a workaround (section 3); for the crash I have none.

## Environment

- Sciter 6.0.5.7, `scapp` and `libsciter.dylib` of the SDK (`bin/macosx`)
- macOS 27.2 (26B123), Apple M1 Pro
- My application: D over the C API, native menus

## In short

| # | What happens | In `scapp` |
|---|---|---|
| 1 | The tooltip of a cut text (`text-overflow: ellipsis`) crashes after a few hovers: `SIGSEGV` at `0x1d0` | yes |
| 2 | The same tooltip with a style of its own first hangs (the spinning wheel), then crashes the same way | yes |
| 3 | The list of a `<select>` in a modal dialog opens behind the dialog (in a plain window it is fine) | yes |

A `title` tooltip never crashes: I hovered it many times.

## 1. A crash on the tooltip of a cut text

The page below. Hover the labels, leave them, hover them again: after a few times (not the first) `scapp` crashes. With a
style on the tooltip (`label.custom popup[role=overflow-tooltip]`, as in your `samples.sciter/tooltips++/tooltip-ellipsis.htm`)
it is the same; a background alone is enough, and the styled one first hangs for a while before the crash.

```html
<html>
<head>
<title>6.0.5.7</title>
<style>
  body { padding: 16dip; }
  label { display: block; width: 6em; border: 1dip solid; overflow-x: hidden; white-space: nowrap; text-overflow: ellipsis; }
</style>
</head>
<body>
  <label>A long text that is cut, 1</label>
  <label>A long text that is cut, 2</label>
  <label>A long text that is cut, 3</label>
</body>
</html>
```

`scapp`, exit code 139:

```
Bad pointer dereference at 0x00000000000001d0

 0 <unknown> + 12 in scapp                          (-[ContentView isOpaque], see below)
 1 <unknown> + 28 in AppKit
 ...
 5 _NSViewUpdateLayer + 96 in AppKit
 7 __29-[NSViewBackingLayer display]_block_invoke + 144 in AppKit
 9 -[NSViewBackingLayer display] + 272 in AppKit
10 CA::Layer::display_if_needed(CA::Transaction*) + 788 in QuartzCore
14 CA::Transaction::flush_as_runloop_observer(bool) + 140 in QuartzCore
15 stepTransactionFlush + 588 in AppKit
...
29 wing::internal::WaitEventsTimeoutCocoa(double) + 84 in scapp
31 xwing::application::run() + 104 in scapp
32 SciterExecImp + 640 in scapp
```

My application crashes with the same address; its stack has two frames of `libsciter.dylib` on top: `0x9bd89c` and
`0x9bd92c` of the arm64 slice, then the same frames of AppKit. The transaction is flushed sometimes from a Mach port
source, sometimes from the observer of the run loop: the same crash either way.

### What I think it is

The library has no symbols, so I named the two frames of my application's stack by the method lists of the Objective-C
classes: `0x9bd89c` is `-[ContentView isOpaque]` +12 (the frame 0 of `scapp` too), `0x9bd92c` is
`-[ContentView updateLayer]` +24, which calls it first. `isOpaque` is

```
ldr x8, [x0, x8]        ; the window object of the view (an ivar)
ldr x0, [x8, #0x1d0]    ; <- here: the ivar is NULL
```

So the `ContentView` of a tooltip window is still in the layer tree and Core Animation asks it to update its layer, while
the window object it points to is already gone (the ivar was set to null). Neither `updateLayer` nor `isOpaque` checks
for that. A tooltip of a cut text is shown and closed often as the mouse moves, which would explain why it takes a few
hovers. Perhaps the view should leave its window (or the window be ordered out) before the window object goes, or these
methods should return early on a null window.

I have not seen this crash with 6.0.5.6, though my application had the same tooltips.

## 2. Popups: what I see in 6.0.5.7

I traced the windows of my application (`[NSApp windows]` before each wait of the run loop):

- The popups (tooltips, my own `element.popup()` ones) now come at level 3 (`NSFloatingWindowLevel`), which I guess is the
  z-order fix: thank you. All of them are `isOpaque = YES` and `hasShadow = YES`.
- A popup of mine with a rounded border and a CSS `box-shadow` casts an ugly shadow now, while your own tooltips look
  right. I think it is the system shadow of an opaque window drawn around my CSS one; I have not checked it further.

## 3. The list of a `<select>` in a modal dialog opens behind the dialog

In a plain window the list of a `<select>` opens above it now, thank you. In a dialog of `Window.this.modal()` it opens
**behind the dialog**: nothing is seen, a styled `<select>` or not.

The levels of the windows on the screen (`CGWindowListCopyWindowInfo`, `kCGWindowLayer`) tell why: the dialog is at
layer 8 (`NSModalPanelWindowLevel`), the window of the list at layer 3 (`NSFloatingWindowLevel`), and a window of a lower
level is always below. Over the main window (layer 0) the same list at layer 3 is above. So a popup needs a level above
the window it is opened over; the same level is not enough, as the dialog is ordered to the front again right after the
list is shown (I saw `orderWindow:relativeTo:` of the dialog after `orderFront:` of the list). As a workaround I replace
`setLevel:` and the ordering methods of your `Window` class and raise a popup with no title bar to one level above the key
window: the lists show above the dialogs then (layer 9 over 8).

Two files side by side, open `main.htm`: the list 1 opens above the window, the button opens a dialog, its list 2
opens behind it.

`main.htm`:

```html
<html>
<head>
<title>select main</title>
<style> body { padding: 16dip; } div { margin: 8dip 0; } </style>
</head>
<body>
  <div>1. <select><option>one</option><option>two</option><option>three</option></select></div>
  <div><button #open>Open a modal dialog</button></div>
<script>
  document.$("#open").on("click", () => Window.this.modal({ url: __DIR__ + "dialog.htm", alignment: -5 }));
</script>
</body>
</html>
```

`dialog.htm`:

```html
<html>
<head>
<title>select dialog</title>
<style> body { padding: 16dip; } </style>
</head>
<body>
  <div>2. <select><option>one</option><option>two</option><option>three</option></select></div>
</body>
</html>
```

## Not checked yet

The GTK4 clipboard fix: I'll check it on Linux and write separately.

Thank you again for the quick fixes!
