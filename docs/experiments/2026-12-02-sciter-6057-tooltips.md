# 6.0.5.7, macOS: tooltips shown as popup windows crash; a popup with a CSS shadow casts an ugly one

A letter to the author of Sciter about the tooltips of 6.0.5.7. The popups and dialogs go in a letter of their own
(`2026-12-02-sciter-6057-popups.md`). **Not sent yet.**

---

Hello Andrey,

with 6.0.5.7 on macOS my application crashes on tooltips shown as popup windows of Sciter: after a few hovers the
application goes down: the tooltip of a cut text (`text-overflow: ellipsis`) and a popup a script shows with
`element.popup()`. Both happen in bare `scapp` too. And a popup with a CSS shadow of its own looks wrong now.

## Environment

- Sciter 6.0.5.7, `scapp` and `libsciter.dylib` of the SDK (`bin/macosx`)
- macOS 27.2 (26B123), Apple M1 Pro
- My application: D over the C API, native menus

## In short

| # | What happens | In `scapp` |
|---|---|---|
| 1 | The tooltip of a cut text (`text-overflow: ellipsis`) crashes after a few hovers: `SIGSEGV` at `0x1d0` | yes |
| 2 | The same tooltip with a style of its own first hangs (the spinning wheel), then crashes the same way | yes |
| 3 | A popup of `element.popup()` shown on hover beside an element and closed on leaving crashes the same way, sooner | yes |
| 4 | A popup with a rounded border and a CSS `box-shadow` casts an ugly shadow | not checked |

A `title` tooltip never crashes: I hovered it many times. I guess it is no window of Sciter on macOS (I saw windows of
`NSToolTipPanel` with 6.0.5.6), so it has no `ContentView` (see below). So it is not the ellipsis that matters, nor
where the tooltip is shown: a popup window of Sciter that is shown and closed often crashes.

## 1. A crash on tooltips shown as popup windows

The page below. Hover the labels, leave them, hover them again: after a few times (not the first) `scapp` crashes. The
popup of the script (hover "hover me") crashes it sooner, within a few hovers. With a style on the tooltip (`label.custom popup[role=overflow-tooltip]`, as in your `samples.sciter/tooltips++/tooltip-ellipsis.htm`)
it is the same; a background alone is enough, and the styled one first hangs for a while before the crash.

```html
<html>
<head>
<title>6.0.5.7</title>
<style>
  body { padding: 16dip; }
  label { display: block; width: 6em; border: 1dip solid; overflow-x: hidden; white-space: nowrap; text-overflow: ellipsis; }
  #owner { display: inline-block; margin-top: 16dip; padding: 4dip 8dip; border: 1dip solid; }
  popup.tip { background: #eee; border: 1dip solid #999; padding: 2pt 6pt; }
</style>
</head>
<body>
  <label>A long text that is cut, 1</label>
  <label>A long text that is cut, 2</label>
  <label>A long text that is cut, 3</label>
  <div #owner>hover me</div>
<script>
  const owner = document.$("#owner");
  let tip = null;
  owner.on("mouseenter", () => {
    if (tip) return;
    tip = Element.create(<popup class="tip">a popup shown by the script</popup>);
    document.body.append(tip);
    owner.popup(tip, { anchorAt: 1, popupAt: 7 }); // its top-left on the element's bottom-left
  });
  owner.on("mouseleave", () => {
    if (!tip) return;
    tip.state.popup = false;
    tip.remove();
    tip = null;
  });
</script>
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

In my application the same crash comes from my own tooltip too (the case of the script above): the full name of a short
column title, a popup I show with `element.popup()` on hover, beside the title, not over it and not under the mouse. I
have not seen this crash with
6.0.5.6, though my application had the same tooltips.

## 2. A popup with a CSS shadow casts an ugly shadow

I show the full name of a short column title in a popup of my own (`element.popup()`) with a rounded border and a CSS
`box-shadow`:

```css
popup.column-tip {
    border: 1dip solid var(--border-color);
    border-radius: 0 4.5pt 4.5pt 4.5pt;
    padding: 2pt 6pt;
    box-shadow: 0 1.5pt 4.5pt var(--shadow-color);
}
```

With 6.0.5.7 its shadow looks dirty, while your own tooltips look right. Tracing the windows of my application I see that
every popup window is now `isOpaque = YES` and `hasShadow = YES`, so I think the system shadow of the window is drawn
around my CSS shadow. I have not checked it further.

Thank you!
