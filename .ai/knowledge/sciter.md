# Sciter Behaviour and Traps

What was found the hard way, on the versions each note names, mostly 6.0.3.12 (scapp) and
6.0.5.5 (the app's library now: `libs/SCITER_VERSION`). Check a surprising behaviour here before blaming our code; add what
you find. When a behaviour differs between scapp and the app, the app wins: check it there.

The Sciter.JS SDK (docs in `docs/md`, samples in `samples.sciter/`, e.g. `tooltips++`,
`popup`) is not in the repository; keep a copy next to the project. Its `inspector.app` shows
the DOM, the styles and a script console of the running app started with `SCITER_DEBUG_MODE=1`
(Ctrl+Shift+I in the window connects, Ctrl+Shift+click shows an element): for people, an
agent can't drive it. In scapp a plain
`<script>` with JSX doesn't run: use `<script type="module">`. Previewing a page or the app:
`.ai/workflows/preview-ui.md`.

## The Move to 6.0.5.6

Merged into `master` on 2026-11-26 (merge `75c196e3`; the branch `sciter-6.0.5.6` removed):
`fee363c7` the libraries and the canvas graphics call, `073c8bf3` the popups kept above their
windows. Open after it: Windows and Linux not checked; `GET_CANVAS_GRAPHICS` not handled: no report
written in the repository. The popups were reported (`docs/experiments/2026-11-26-sciter-popups-behind.md`)
and fixed in 6.0.5.7 (Popups below). The popup workaround (a module `popup_order`)
was removed with the move to 6.0.5.7.

## Native Side

- `SciterPostCallback(hwnd, wparam, lparam, 0)` from any thread delivers
  `SC_POSTED_NOTIFICATION` to the window's host callback on its thread and wakes the event
  loop of `SCITER_APP_LOOP_ITERATION` (6.0.5.5): the answer comes at once, no idle tick needed.
  `postToWindowThread` (`sciter/window`) is built on it.
- The document events of the indexing thread don't wake the loop (`EventBusAsync.publish`
  only queues them): they reach the window because `runIteration()` returns by itself, with
  no input, at least every 50-100 ms. Measured on macOS (6.0.5.5, 2026-11-10): a search of
  a 1 GB log with nobody touching the window got its progress at the pace of the work (gaps
  of 52-686 ms) and its end 80 ms after the last progress, window in the background.
  Sciter doesn't promise it, and Windows and Linux are not checked: if events stall there
  until the mouse moves, wake the loop on publish (`postToWindowThread`). The poll of a file
  being written (`LogDocument.dispatchEvents`, every 250 ms) relies on the same: it would
  stall with them (`docs/backlog.md`).
- Nothing thrown in D may unwind through the frames of Sciter (or of Cocoa): every `extern (C)`
  function they call is `nothrow` and runs its body through `guardCallback`
  (`utils/foreign_callback`); a receiver that only copies a string is just `nothrow`. An `Exception` is logged and the callback answers its fallback, an
  `Error` is fatal (`utils/fatal`: logged, the process aborts). A failed xcall is an event left unhandled: the script's `xcall`
  throws "TypeError: unknown name '<name>'", as for a name the window doesn't know (6.0.5.5,
  macOS); the cause is in the log. The rule itself is in `.ai/knowledge/architecture.md`
  (Foreign Callbacks). Sciter calls its debug output on the window's thread (6.0.5.5, macOS,
  checked while a 50 MB log was indexed): the callback may allocate.
- The constants of `sciter-capi/source/sciter/capi` are copies of the SDK's headers, checked by hand: compare them
  with `include/*.h` of the SDK of `libs/SCITER_VERSION` after an update. `SCITER_WINDOW_STATE`
  was off by one (SHOWN 1, which is HIDDEN): `expand()` hid the window. macOS showed it anyway
  (`activate` brings it forward), Windows never did: the program ran with an invisible window,
  the "no window on Windows" of the users (found by the CI start check, 2026-11-17).
- The library is loaded once (`sciter/api`) and unloaded by a module destructor after main.
  The last collection of the GC runs after the module destructors: a `SciterValue` or a
  `SciterWindow` left to it would call an unloaded Sciter. `sciterApi()` asserts on such a use
  (debug builds and the unittests): release whatever holds Sciter before main returns.
- The script runs with no runtime features (`SCITER_SET_SCRIPT_RUNTIME_FEATURES` 0, `app.d`).
  Not gated by them (6.0.5.5, macOS): modules of `this://app`, `@env` (`language()`,
  `PLATFORM`), `Clipboard`, `Window.screens` and `Window.screenBox`, `Window.this.modal` (the
  dialogs of Settings and of a rule), `selectFile` opening its dialog, `SciterEval`, `fetch` of
  an https URL (6.0.5.8; with no options: `headers` fails with "not a function"). The path
  `selectFile` gives once a file is chosen, Windows and Linux are not checked. With `mode: "open"` its
  `path` is the folder the dialog starts in (6.0.5.9, macOS, 2026-12-30). While a native
  file dialog is open the window's thread runs its loop: a `postToWindowThread` task waits for
  the dialog to close (the debug channel times out).
- `import()` doesn't work in code of `SciterEval` ("no function filename for import()").
- `SciterEval` runs in the global scope of the window: the names of `<script type="module">`
  are not there, only what the modules put on `globalThis`. An `ArrayBuffer` comes back as
  bytes (`T_BYTES`).
- `new Graphics.Image(w, h, document).toBytes("png")` with `document.state.box("dimension")`
  renders the whole window in dips (1000x800 for a 2000x1600 Retina window), without the
  system's title bar. Popups are not in it: an open `menu`, a tooltip, a notice, the list of
  a `<select>` are windows of their own (checked 6.0.5.5: a menu open over the table is on
  the screen, not in the image). An element renders by itself, a popup too while it is open:
  `new Graphics.Image(w, h, element)` with `element.state.box("dimension", "border")` (the
  border is in it; a closed popup gives an empty image). The debug channel's `shot` does so.

- A CR or U+2028 within a text breaks the line of a layout in `white-space: pre` (how a piece is measured) but not in
  `nowrap` (how it is drawn): CR draws words over each other, U+2028 hides what follows it (6.0.5.6, 2026-11-27). A CR
  that ends a line is cut off by the text column (`drawnEnd`, ptable_text/wrap), one within a line is drawn as `␍`.
- A text with a NUL (U+0000) in it makes `gDrawText` of a `TextLayout` fault: the layout is lazy, the laying out in
  `gDrawText`/`textGetMetrics` walks the text and dereferences a null pointer
  (`html::tflow::getPlaceholderStyle` ← `text_block::init`, 6.0.5.5, macOS, 2026-11-24; a SIGSEGV of the first frame that
  draws it). Found by a DLT reopened as logcat: its binary payload has NULs. Measured on the real log, by what the
  host cleaned: the NUL alone is enough, a vertical tab alone and lone surrogates alone are not (the crash stays). A
  single character of each of the 73 tried (C0, DEL, C1, U+FFFE/FFFF, U+2028/2029, U+200B, U+200E, U+202E, U+FEFF), in a
  message of a small file, alone or as a word, did not fault the app: the NUL needs the text of that log (what else it needs is
  not known). Not reproduced on 6.0.5.6 with the code that gave it the raw text (2026-11-27, a DLT as logcat scrolled by script), nor
  compared with 6.0.5.5 then. So `SciterTextCache` hands Sciter only cleaned text (`ptable_text/safetext`: C0 but the tab and
  the line feed, and DEL, become their control pictures, U+2400 + the code (`␀` for NUL); the CR of a CRLF stays; C1, U+2028,
  U+FFFE/FFFF and lone surrogates become U+FFFD; 1:1 in UTF-16 units, `drawnGlyph` by the same `safeGlyph`; the keys of the cache are
  the raw text, the cleaning is on a miss). Every field of every column goes that way, not the payload alone; the model and
  the payload keep the original text (copy, search, export). Only that edge cleans: a new way of the text of the log table into
  Sciter goes through `SciterTextCache`. The text of the DOM (names, paths, messages, the values of File Info) is not cleaned: with a NUL in it
  it faulted Sciter too (the author of the project says so; not reproduced here). The one way the bytes of a log go into the
  DOM whole, the text of a file sent in it (File Info), is cleaned by the same rule (`ui/dom_text`: `safeForDom`), and so are the
  other texts of the log the list of its files shows (the name and the date a writer sent). A new text of a log for the DOM goes through it too. The crash was reported to the author of Sciter and is fixed (the user, 2026-12-15; not rechecked here); the cleaning stays.

- A native behavior of CSS `behavior: name` reaches the host callback as `SC_ATTACH_BEHAVIOR`
  (`SciterWindow.createBehavior` answers it; a handler Sciter holds by a bare pointer is kept from
  the GC by `SciterEventHandler.hold`). In `SCN_ATTACH_BEHAVIOR` `elementProc` is the function
  pointer itself: the C type `ElementEventProc*` is a pointer to a function, the D alias is
  already one (the struct had a pointer to it: a wrong layout, fixed before first use). A handler attached so gets
  `HANDLE_DRAW`, mouse, key and focus events, but `element.xcall(name)` of the script never
  reaches its `HANDLE_SCRIPTING_METHOD_CALL`: Sciter answers "unknown name" and only asks the
  object model (`HANDLE_SOM`, cmd 0). The script calls the window instead
  (`Window.this.xcall("logTableCall", method, ...)`, `ui/main_window` hands it to
  `runScript` of `ui/log_table_behavior`). 6.0.5.5, macOS (2026-11-19).
- **Sciter may detach a behavior from inside a call made of it**: once the element is to lose the
  behavior (the view is torn down, the element removed), anything that makes Sciter compute its
  style detaches it there and then, and the caller goes on after `handleDetached` ran. Seen with
  `textGetMetrics` of a layout made for the element and with `SciterGetElementLocation`
  (6.0.5.5, macOS, 2026-11-26): a log table disposed so wrote into its freed cache and the program
  crashed on close, now and then. So do not count on an object being whole after a call into
  Sciter, and in `handleDetached` ask nothing of another object with a behavior (it may be next,
  and be detached inside that). **Only partly dealt with**: `LogTable.dispose` leaves the column host
  asking nothing of the other table (`Table.detachSilently`); nothing guards a table detached amid
  work of its own begun for another reason (`docs/backlog.md`).
- 6.0.5.6 declares the behavior method `GET_CANVAS_GRAPHICS` (the graphics of a `<canvas>` for
  native code, `canvasOf` in `sciter/graphics`), but the engine doesn't answer it (macOS, probe of
  2026-11-26): `SciterCallBehaviorMethod` gives `SCDOM_OK_NOT_HANDLED` and no graphics for a
  `<canvas>` made by script, drawn on by its 2D context and on screen; no method id of 0..0x3ff is
  handled by it (`DO_CLICK` on a button is, so the call itself works). Windows and Linux not tried.
- The graphics API (`graphicsApi()`, `sciter-x-graphics.h`) has 72 functions in the table
  `SciterGraphicsAPI` (the order is checked by a unittest), every one `nothrow`. `RGBA` packs a, b, g, r from the
  top byte. A text layout (`TextLayout`, `textCreateForElementAndStyle`) takes the font, the size
  and the color from its style declaration (`font-size: 8pt; font-family: 'Courier New', ...;
  color: #333`); `gDrawText` has no color, so a text of another color is another layout. Not even
  through the fill: `gFillColor` before `gDrawText` doesn't recolor a layout (it keeps the color
  of its style), and a layout with no `color` in its style draws black, not in the fill color,
  and its words stood wider apart (the JS `graphics.draw(text, {fill})` of the docs paints it
  in a fill color; the C API can't: tried 2026-11-20, 6.0.5.5, macOS). That `fill` counts only at the first
  drawing of a `Graphics.Text`: later ones keep its color until the text is laid out again (a new `width`;
  6.0.5.9, macOS, reported 2026-12-26). A color at the drawing, places of characters, unrounded widths and
  replacing the text of a layout were asked of the author the same day: the links, the measurements and what
  to do when they come are in `docs/experiments/2026-12-26-sciter-text-api.md`. The C API gives no
  position of a character in a layout either (`textGetMetrics`: widths, height, lines only;
  the JS `Graphics.Text` likewise: its widths, height, the metrics and the text of a line): a place
  in a text is had by measuring the text before it, or by summing what was measured. Its
  coordinates of a `DRAW_CONTENT` are the element's own in dips (`params.area` is the content
  box on the view). A layout is lazy: `textCreateForElementAndStyle` costs ~3.6 µs, the laying out is done at the
  first `textGetMetrics` or `gDrawText` (~31 µs for 15 chars, ~52 µs for 95), a laid out one draws in ~1 µs,
  `textRelease` ~2-3 µs; the style is chosen and parsed anew for every layout (~45% of a short word's cost,
  6.0.5.9), and the same text in another layout is laid out again (no shared cache). `gStateSave`/`gStateRestore` keep the line and fill colors, transform and clip, not a text's
  color. There is no reading of the clip or of the area Sciter repaints; `imageCreate` + `gCreate` (or `imagePaint`)
  give a graphics on an image; `gGetNativeDC` gives the native context on Windows only (Direct2D types; on macOS it
  answers `GRAPHIN_FAILURE`). A partial paint is impossible: `SciterRefreshElementArea` with a small rect still has
  Sciter redraw the whole window at the next frame, every painted element gets its `DRAW_CONTENT` (one nobody asked
  too) on a cleared background, and what a handler leaves out is blank, not kept (tried 2026-11-21, 6.0.5.5, macOS:
  the table drew only the strip of its bar, the rest of it came out empty). A frame costs the whole draw of every
  painted table on the screen. A one-off refresh (`SciterRefreshElementArea`, `SciterUpdateElement`, JS
  `requestPaint()`) draws the window twice, ~2 ms apart: Sciter's own render in its loop, then again when Core
  Animation has the view's layer display (`NSViewBackingLayer display` → `notifyWindowPaint`). Frames of an animation
  frame request come once each. Not caused by the handler (a handler that only fills does the same), nor by the layer
  (CG, Skia raster alike); reported to the author.
  **Fixed in 6.0.5.6** (macOS, `scapp` repro, 2026-11-26): one paint per change; the same pages on 6.0.5.5 still paint
  twice. Not re-measured inside the app. Details in `docs/backlog.md`, "наведение перерисовывает всю таблицу".
  Drawing the table into an image to blit it on the second pass doesn't pay: inside `DRAW_CONTENT` `gCreate` on an
  image answers `GRAPHIN_NOTSUPPORTED`, `imagePaint` works and keeps text sharp at `gScale(2)`, but drawing into it
  costs ~3x drawing on the screen (the image is rastered by the CPU, the screen's commands go to the GPU). Numbers and what the API lacks:
  `docs/experiments/2026-11-21-text-layout-cost.md`. A layout costs ~20 KB of memory: 5000 cached ones were +100 MB of RSS, 600 are
  +10 MB (`SciterTextCache` keeps two generations, `ui/sciter_table/generations`). `white-space: pre` and `nowrap` give a text the same width, height and lines unless it has a
  space, a tab or a line feed (6.0.5.9, macOS, 2026-12-27: ~57 000 units of the BMP alone, at the start, inside and at the end of a word,
  Manrope 10 and 17.5pt, JetBrains Mono 8pt; 6003 words in Manrope 10pt; Windows and Linux not checked): a word is measured by the layout
  that draws it (`measuredAsDrawn` of `ui/sciter_table/host`). A layout wraps only by a `width: Npx` in its style: `textSetBox` alone leaves one line. Details and numbers:
  `docs/experiments/2026-11-19-painted-rows-d.md`.
- Sciter's own scroll bar (`overflow-y: scroll-indicator` on an element scrolling a spacer 1/shown of
  it high) doesn't fit the painted table: dropped after a try (2026-11-20, 6.0.5.5, macOS). The
  indicator covers its whole element (a child placed under the header for it); a child over the
  rows takes their mouse; it shows only over itself or while Sciter scrolls it, not on a
  `SciterSetScrollPos` without `smooth`, and a smooth one runs ~800 px at most; a press on the
  track pages (`SCROLL_PAGE_PLUS` and `SCROLL_PAGE_MINUS`, no place of the press); the drag is lost outside the
  window; `SciterGetScrollInfo` tells a content size of 0; a position set right after the
  spacer's height is clamped by the old height until the layout; the scroll events of a child
  don't bubble to the table (`SciterAttachEventHandler` on the child gets them), and a move of
  the position comes as cmd 14 (not in the SDK's enum) with no axis. Changing a style while
  the table paints (its `scrolled` is told during the paint) makes a paint of every paint: the
  window hung while a log was read. The table draws its own bars (`ptable/scrollbar`).

## Events of the System

- `SciterProcX` with `SXM_MOUSE`/`SXM_KEY` is for Sciter Lite (no window of its own): a real
  window answers "not handled" to every message and nothing reaches the document (6.0.5.5).
- macOS: the window's `contentView` is an `NSVisualEffectView`; Sciter's view (ContentView)
  is inside it (`hitTest:`). An `NSEvent` made by `mouseEventWithType:...` handed to that
  view's `mouseMoved:` gives `mouseenter`/`mousemove` and `:hover` as a real move (over an open
  popup, a window of its own: the window of `windowNumberAtPoint:` and its view); one made
  by `keyEventWithType:...` to its `keyDown:`/`keyUp:` types into the focused element (any
  character: it goes through the text input). Through `[NSWindow sendEvent:]` neither
  arrives. A press of a button reaches nothing whatever way: the view, the window,
  `[NSApp sendEvent:]`, `[NSApp postEvent:]` (it lies in the queue till a real event comes),
  `+[NSEvent pressedMouseButtons]` made to say "pressed", CGEventPostToPid to the own
  process. Sciter's tooltip of `title` doesn't show after such a hover (it seems to look at
  the real cursor). `sendMouseMove`, `sendKeyPress` (`sciter/window`).
- macOS: after the first iteration of the event loop the first responder of the window is the window itself, so the keys
  of the user reach nothing until a press in it, though `:focus` is right in the document. Set before the loop it is
  taken away again (`setInitialFirstResponder:` too): `SciterWindow.keepKeysInDocument` gives it to Sciter's view
  between events (6.0.5.9, 2026-12-24). `app.mjs key` hands a key to the view and doesn't show such a fault: ask the
  window for its `firstResponder` (lldb).

## DOM and Script

- `element.content(a, b, c)` uses only the first argument; build lists with
  `innerHTML = ""` + `append(jsx)` per item. `Element.append` takes a single node.
- `element.content([...])` of an array mixing texts and elements keeps only the elements
  (`["a", <i/>, "b"]` gives `<i></i>`); a fragment keeps both: `content(<>{pieces}</>)`.
- Don't keep state as properties of elements (`row.view = ...`): on rows reused as slots such
  properties went missing after a while (2026-11-15; an element held by the script kept them,
  the cause wasn't pinned down). Keep it in JS, by the element's place (elementIndex).
- `el.attributes["x"] = null` sets the text "null"; use `removeAttribute` / `setAttribute`.
- A part shown by a class (`display` by `.parent.x > .child` or by a class of its own) often stays
  hidden after the class changes (6.0.5.6, macOS, 2026-11-30): the right part of File Info was empty
  after about every other choice of a file, till the next change; a class toggled twice more on the
  child showed it. The parts of the view are shown by `style.display` (resources/attachment-panel.js
  `setShown`): 26 choices in a row right. Reproduced by the debug channel and a system screenshot;
  why only there, with other pages showing parts by classes fine, is not known.
- Any `classList` call (`add`, `remove`, `toggle`, even `contains`) on an element taken out of
  the DOM with `remove()` segfaults (6.0.5.5, 2026-11-15; `JS_GetPropertyInternal`). An element
  never inserted yet (`Element.create`) is fine; `className`, `setAttribute`, `textContent`
  and inserting it back are fine on a removed one. Keep elements out of the DOM only with
  `className` / `setAttribute("class")`, or reinsert first.
- Setting an input's `value` attribute in JSX doesn't change its current value: assign
  `input.value`.
- `style.variables({name: null})` doesn't remove a variable: `var(name, default)` then doesn't
  fall back; set the default value explicitly.
- componentUpdate() doesn't render synchronously: it posts `render()`. Anything posted right
  after it runs before the render and before what `render()` posts itself, so what depends on
  the render (a scroll target) is passed into render, not posted next to componentUpdate.
- An element needs `tabindex="0"` (not -1) to take the focus from `state.focus = true`;
  otherwise the focus lands on an ancestor.
- Focus stays on an element inside a pane hidden by `display: none` (or `visibility`): move it
  on a switch.
- `element.rangeFromPoint(x, y)` (x, y in the element's inner box) works on a non-selectable
  element too: it gives the character **under** the point (right of the text: length − 1), on
  the line under `y`; an empty element gives a node outside it.
- `Clipboard.readText()` returns the text with a trailing NUL (`\u0000`): strip it.
- Changing `src` of an existing `<style>` doesn't reload it. A `<style src>` created at run
  time does apply, but asynchronously: what is styled meanwhile computes without it, and when
  it arrives only `<html>` is restyled, its descendants keep the stale style until something
  restyles them (a click). A theme swapped so left the text of a dialog black. Load every
  stylesheet statically and switch by an attribute (`resources/theme.js` `applyTheme`).
- The appearance of the system is `Window.this.mediaVar("system-ambience")`, "light" or "dark".
  Since 6.0.5.9 (macOS) a switch of the system while the app runs changes it and sends
  "mediachange", more than once a switch; up to 6.0.5.8 it stayed as it was when the app
  started. Windows and Linux not tried.
- No built-in input groups the digits of a number as it is typed (6.0.5.5): `input` of type
  `integer`, `number`, `decimal` and even `<output type="integer">` show `1234567`;
  `type="masked"` has a fixed number of groups (a card, an IP), wrong for a number of any
  length. Formatting while typing is done by script, as the SDK's
  <sciter-js-sdk>/widgets/input-ex/inputex.js does (a port of Cleave.js): a class extending `Element`,
  bound by CSS (`numeral { style-set: edit-plus; prototype: NumeralInput url(inputex.js); }`,
  `@set edit-plus < std-edit` gives the element the behaviour of an edit box), handlers as
  methods (`["on change"]`, `["on keydown"]` to tell Backspace, `["on exec:edit:copy"]` to
  copy without the delimiters); on each change it formats `this.value` anew and puts the
  caret back (`this.edit.selectionEnd`, then `this.edit.selectRange(pos, pos)`): at the end
  it stays at the end, elsewhere it moves by one for a delimiter added or removed before it
  (getNextCursorPosition of its utils/Util.js). Counting the digits before the caret is more exact.

## Events

- **Don't replace the element under the mouse in a mouse handler, and read what it needs of
  `evt` first.** A press in a log table that dropped the text selected re-rendered the row
  (`patch`), removing `evt.target`, then read `evt.clientX`: a segfault on a null pointer in
  `qjs::event_client_x` went together with it (seen in a crash report, not reproduced). (Seen in the old table of the DOM, removed with the painted one.)
- A `click` may come with `evt.target` null (6.0.5.5, macOS, seen once in a user's log, not
  reproduced again): a failed open of a recent file had drawn the list again inside its click,
  the next click on the list got no target, and the clicks after it seemed lost. A delegated
  handler checks the target (`clickOpensRecent`); a change made by a click on the recent
  files draws the list after the click (`refreshTabsSoon` in `script.js`). Suspected, not
  confirmed: the redraw in the middle of a click.
- Mouse capture (`state.capture`) on an element recreated in the same mousedown went together
  with a segfault on tab drag; capture isn't needed for dragging: document-level
  `mousemove` / `mouseup` work.
- Files dragged from the system come to the script (the SDK's `samples.sciter/drag-n-drop-system/`): an element that
  returns true from `dragaccept` is the target and gets `dragenter`, `drag` (each move), `dragleave`, `dragcancel` and
  `drop`. Return true from `drag` as well, as the samples do: without it the window lit up on macOS but a drop did
  nothing (2026-12-26). `evt.detail` is
  `{ dataType: "file", data }`, `data` a path or a list of them. The names are these, not the `will-accept-drop` of its
  Event.md. Windows and Linux not tried.
- A `selectable` element consumes the mouse press and release itself: neither `mousedown` nor
  `mouseup` bubbles to its parent, and `addEventListener(..., {capture: true})` doesn't help. A
  class handler in the sinking phase works: `["on ^mousedown"]` / `["on ^mouseup"]`
  (`^` = sinking); not consuming it leaves the element its text selection.
  So a click on a child of a selectable element doesn't reach a delegated `click` handler either (6.0.5.8,
  2026-12-13: the findings of the MCP page in a selectable `.mcp-detail`): keep what is clicked out of it, make
  the text around selectable by parts.
- **Don't move the focus inside a mousedown handler, and don't let a press drop it to nothing.**
  A press on a non-focusable element (a tab) drops the focus to nothing before any handler
  runs (sinking phase included) and drops again a focus the handler set. A focus set to the
  log table in the mousedown of a tab cost a synchronous layout of the panel plus ~150 ms of
  restyle and layout after the handler (frames 200–310 ms instead of ~55 on large logs, 6.0.5.5,
  macOS); the same focus from a script or a timer costs ~20 ms. A press with the table focused
  cost the same. The tab strip has `tabindex="0"` so the press moves the focus to it, cheap, and
  the panel takes it when the press ends (`resources/press-focus.js`). Measured:
  `docs/experiments/2026-11-11-tab-switch-focus.md`.
- A focus set by `state.focus = true` reaches an ancestor's `on("focus", ...)` (bubbling,
  `evt.target` the focused element), not its `on("focusin", ...)` nor
  `addEventListener("focusin")`. `DocumentPane` listens to both.
- A focus moved by Tab or Shift+Tab sends `focus` and `blur` (both bubbling to an ancestor), not
  `focusin` nor `focusout` (6.0.5.8, macOS, 2026-12-09). A `behavior: edit` element so entered
  has its whole text selected by the time `focus` comes, the one left keeps its selection.
- A `<button>` (`behavior: button`) takes the focus after its mousedown handler when the focus
  was outside the element the handler focused: an editor that closes its popup on `focusout`
  closes it at once. Use `behavior: clickable` (non-focusable, same look).
- `behavior: edit` works on any `flow: text; white-space: pre` element and sizes itself to its
  text; `.edit.selectRange/selectionStart/insertText` work on it. It consumes arrows even at
  its edges, Cmd+Right isn't implemented (Cmd+Left is), and it starts selecting under a drag
  begun outside it: a container that must see keys/mouse first subscribes with
  `addEventListener(name, h, {capture: true})` and consumes with
  `preventDefault` + `stopPropagation`. `Range.applyMark(name)` + `::mark(name)` tints a range,
  `Range.clearMark(name)` takes it off (`platform.js clearMark`); an element has no call that takes off all of its marks. Typing over a selection sends
  `input` twice: the selection deleted, then the letter (6.0.5.9, macOS, 2026-12-23).
- Code is colored by Sciter's global `Tokenizer` (no behavior for it; the SDK's sample
  `samples.sciter/colorizer`): `new Tokenizer(element, "text/javascript")`, `nextToken()` gives the type
  ("name", "string", "number", "comment", "operator", brackets), `tokenValue` its text, `tokenRange`
  its range to mark (`platform.js markTokens`). Keywords are names: the script tells them. The marks
  cost, not the tokenizing: 200 blocks of 3 KB, 14 ms to tokenize, 1.4 s with their marks (6.0.5.8,
  2026-12-12): color only what is shown (`McpPage.markShownCode`). Marks of a range of one text node: `platform.js
  markRanges` (`new Range`, `setStart/setEnd`, `applyMark`); they don't change the DOM and are not taken off by a later mark of the same name.
- `element.patch(JSX)` with `key` on the items of a list keeps what didn't change, its marks and handlers too
  (`McpPage.renderKept`); patching the same tree of 200 blocks of 3 KB takes ~4 ms. The layout after it is what
  costs: an item added at the end ~13 ms, one taken off the top ~130 ms (everything under it is laid out anew; the
  backend's `CallJournal` drops its oldest calls a batch at a time, 200 of them).
- A moved frameset splitter fires `statechange`. `sizechange` on a `th` fires when the column
  is widened by the rows (`th.on("sizechange", ...)`, non-bubbling).
- `sizechange` reaches an element subscribed with `on("sizechange", ...)`; an
  `["on sizechange"]` method of its class is never called (an element bound by CSS
  `prototype:`: neither `this()` nor field initializers run either).
- `style.variable(name)` of a length (6.0.5.5, 2026-11-18) answers an object: its text is as written (`9pt`), its
  `units` the unit, and `Number()` of it is its size in dips whatever the unit (9pt → 12, 12px → 12, 1.5em → 20 in the
  element's font, 3mm → 11.3); a bare number answers a number. The log table takes every size in dips, so the script
  passes `Number()` of a length as it is (resources/log-table-look.js). A variable defined by `var()` of one declared
  further down in the same rule answers the resolved value.
- An element under `display: none` is not restyled when an attribute of `:root` changes (`theme`, 6.0.5.8,
  2026-12-17, measured through the debug channel): `style.variable` of a table in a hidden panel still answers the
  old theme (`#FFFFFF` for `bg-row` in dark) until it is shown. Read what depends on the theme from a shown element:
  the look of the log tables comes from the main table of the document shown (`lookSource`, resources/log-table-look.js).
- While the window is resized by its edge (macOS, 6.0.5.5, 2026-11-18), `sizechange` comes once the resize ends: an
  element a script places by it lags behind. An element anchored by CSS to the edges of a positioned container
  (`position: absolute; left: 0; top: 0; right: 0; bottom: 0`) follows at once.
- The wheel and the trackpad on macOS (6.0.5.5, 2026-11-15):
  - A mouse wheel comes as `wheel` in pixels (deltaMode 0), accelerated by the system: 12,
    112, 461, … up to ~1000 px an event every ~15 ms while it spins, single ones of 20 000
    px. Apply them once a frame (requestAnimationFrame), never one by one with a layout
    each: the queue grows and the window hangs. A native scroll moves less than the deltas.
    Frames heavy enough (20–35 ms) hold the input back, and macOS sends the wheel in lumps
    (20 000–30 000 px every ~300 ms): keep the way pending to about a screen, drop the surplus.
  - requestAnimationFrame callbacks come 5–36 ms apart, not at the screen's rate: a scroll
    stepped by the raw time between frames jerks; even the step out (a mean period, the lag
    caught up a little each frame).
  - A trackpad comes as gestures, and only to an element that asks: on `gesturestart` call
    `this.state.wantsGestures("pan-vertical", "pan-horizontal")`, then `gesturepan` carries
    the finger's move (deltaY; content follows the finger, scroll by -deltaY). Without
    the request a trackpad sends the script nothing, on the element or the document (a
    mouse wheel's `wheel` comes either way).
  - The inertia after a swipe isn't delivered: `gestureswipe` comes with zero deltas and
    Sciter animates only an element with a native scroll of its own (`scrollanimationstart`
    / `end`, ~1 s). An element scrolled by script makes its own inertia.
  - `overflow: hidden-scroll` scrolls by the wheel and the trackpad without a scrollbar.
  - An element with a native scroll (`overflow-y: auto`) runs a scroll animation of each real wheel step even
    at its limit (6.0.5.6, macOS, 2026-12-01): `scrollanimationstart`, `scrollanimationend` 10–30 ms later,
    `scrollTop` unchanged. For the run it takes `:hover` off the element under the mouse (`mouseleave`, then
    `mouseenter` after the end): a wheel turning on at the limit makes it blink. A `scrollTo` by script, smooth
    or not, and a WheelEvent dispatched by script don't do it. The `wheel` eaten at the limit (handler returns
    true) starts no animation (`wheelAtLimit` of `resources/geometry.js`), by a handler on the scrolled element
    itself: one delegated from a parent (`root.on("wheel", ".list", ...)`) comes too late, the row still blinks
    (6.0.5.8, the MCP page, 2026-12-13).
  - `SciterRequestAnimationFrameEvent(he, code, 0)` (6.0.5.5, macOS, 2026-11-18): the element gets the
    behavior event `code` at the next animation frame, and again every frame for as long as its handler
    returns true. Never ask again from that handler: each ask adds a chain of frames, they come back to back
    inside `view::do_animation` and the window hangs (`ui/sciter_table/frame_request`, `LogTableBehavior`).
  - A mouse wheel that spins freely (macOS, 2026-11-18) sends ~1100 px every ~16 ms for seconds; a trackpad pan's
    `gesturepan` of 10–40 px comes between them. The log table glides each wheel step over frames itself, does not
    count the wheel while the fingers move, and a spin begun before them does not break their coast (`ptable/scrollmotion`).
  - A touch of the trackpad without a move (a tap to stop the rows, macOS, 2026-11-18) comes as `gesturestart` and a
    `gesturepan` with zero deltas, then `gestureswipe` + `gestureend` on the release; no other event. A wheel that spins
    freely (a mouse) goes on sending steps through it: the table drops them (`wheelStale`) until the wheel is quiet.
  - The end of a pan comes as `gestureswipe` and `gestureend` together, with zero deltas, right after the
    last `gesturepan` (often of 0): a release to coast from.

## Popups, Tooltips, Menus

- 6.0.5.6 (macOS, 2026-11-26): the popup window of a `<select>` list or of a context menu Sciter opens itself was
  ordered **behind** its window (level 0, no parent). 6.0.5.5 showed them; worked around by making each popup a child
  window of its parent. Report: `docs/experiments/2026-11-26-sciter-popups-behind.md`.
- **6.0.5.7** (macOS, 2026-12-02): the first 6.0.5.7 put every popup (a list, a menu, a tooltip, `element.popup()`) at
  the floating level (CGWindow layer 3), **below a modal dialog** (layer 8), so the list of a `<select>` in a dialog opened
  behind it, and a popup shown and closed often crashed (`-[ContentView updateLayer]` on a NULL window). A rebuilt macOS
  library of the same version (from the author, 2026-12-03) fixed both: lists open over dialogs, the tooltips don't crash (the user's check). The workaround
  `popup_order` is removed. Letters: `docs/experiments/2026-12-02-sciter-6057-popups.md`, `...-tooltips.md`.
- 6.0.5.6, macOS (2026-11-28): a dialog of `Window.this.modal` was no child window and AppKit ran no modal session for
  it: the main window clicked or dragged covered the dialog, the main window got the mouse under it, and `terminate:`
  crashed once a modal dialog had been opened. a workaround (since removed) kept the dialogs at the modal panel level, withheld
  the mouse of the main window and replaced `terminate:`. **6.0.5.7 fixed all three** (the user's check, 2026-12-02:
  dialogs behave as macOS modals, no mouse under them, Quit exits with 0): those parts are removed. Sciter's windows are
  of the class `Window`, those AppKit observes (the titled ones seen) of `NSKVONotifying_Window`: compare both.
  `run.mjs` shows a crash as a silent exit code 1 (`result.status ?? 1`): run the binary or `lldb` to tell. Report:
  `docs/experiments/2026-11-28-sciter-modal-dialog.md`, the letter `docs/experiments/2026-11-29-sciter-follow-up.md`.
- `Window.this.modal({url, alignment})`: `alignment` is a number of the numpad, 1..9 on the
  screen, -1..-9 on the parent window (-5: its centre, `platform.showModal`). A string such
  as `"center"` is ignored: the dialog lands at the top left of the screen.
- A dialog of `Window.this.modal` is painted before its `ready` (6.0.5.8, macOS, 2026-12-14,
  measured on Settings: the first frame ~25 ms after the script ran, `ready` ~70 ms): what
  `ready` fills in (texts of `translateTree`, values, the section shown) appears a frame late and
  the dialog flickers. A module script runs after the markup is parsed: the dialogs of
  `resources/` fill themselves in its body. `focus()` and a selection made there hold (measured
  on Go to Message: in the first frame). Only the poll of `archive-progress.htm`, which may
  close the dialog, waits for `ready`.
- The `<title>` of a dialog becomes its caption once the document is loaded, over a `Window.this.caption` its script set
  before (6.0.5.9, macOS, 2026-12-23: English titles in a Russian interface); a later change of `<title>` doesn't.
  `platform.setDialogTitle` sets both.
- The Enter of the numeric keypad is a key of its own: `evt.code` is "NumpadEnter" (6.0.5.9, macOS, measured). A handler of
  `keydown` compares `pressedKey(evt)` (`resources/pressed-key.js`), which gives "Enter" for both; a `default-button` and a focused button take both themselves.
- A dialog's buttons take Enter and Escape by role, no `keydown` handler: `role="default-button"`
  is clicked on Enter (a focused button takes Enter itself; its handler checks it is enabled),
  `role="cancel-button"` on Escape (an open list of a select takes the first Escape). Their
  `click` handlers close the dialog. Driving it: `app.mjs key` reaches only the main window,
  a key of the system (`osascript ... key code 53`) reaches the dialog.
- macOS (6.0.5.5, 2026-11-14): a dialog of `Window.this.modal` drags with a lag (the window
  catches up with the mouse later), the system file dialog doesn't. Not the graphics layer:
  the same on ANGLE, Metal, CoreGraphics and Skia raster. Sciter makes the dialog a child
  window of its parent (`[parent childWindows]` holds it, it moves with the parent), and
  AppKit drags a child window on the app's main thread, busy with the modal loop and the
  repaints of the main window, instead of in the window server. Removing it from the parent
  (`removeChildWindow:`, tried with a timer after `modal`) makes the drag smooth, but the
  dialog is then no longer kept above the parent: a click on the parent hides it under it.
  Not acceptable as is; a fix has to keep it on top (not tried: a higher `level` of the
  dialog, ordering it above the parent on the parent's activation).
- macOS (6.0.5.5, 2026-11-18): the same child-window link is why a modal dialog dragged to
  another display vanishes (two displays with separate Spaces): it stays in `NSApp.windows`
  (isVisible 1, screen the other display, parentWindow the main window, no Visible bit in
  occlusionState), the modal loop keeps the main window blocked and nothing closes the dialog.
  After `[main removeChildWindow:dialog]` (from lldb, before the drag) it moves to the other
  display, stays visible and modal, and the main window moves independently, but it is no longer
  kept above the main window: a click on the main window makes it flicker (below, then back),
  dragging the main window over it puts it below until a click on it. Same dead end as the lag:
  the fix has to keep it on top without the child link. Looking at it: CGWindowListCopyWindowInfo
  (the windows of a pid, also off-screen ones) and lldb over `[[NSApplication sharedApplication] windows]`;
  the frame of a window in lldb needs a struct of four doubles declared in the same expression.
- Linux (6.0.5.5, Ubuntu 24.04), harmless noise: `gtk_widget_set_can_focus` failed on creating any window,
  `gtk_window_present` failed on closing a popup, `GtkPopover` children left on closing the window.
- Linux (6.0.5.6, arm64, seen by the user 2026-11-26): pasting into an input text copied in the
  same window hangs the app; that text pastes into a terminal, and text of another program pastes
  into the app. Not tried in `usciter`, so the cause is not proven; not worked around. Report:
  `docs/experiments/2026-11-26-sciter-linux-paste-hang.md`.

- Text cut with `text-overflow: ellipsis/path-ellipsis` gets an automatic tooltip
  `popup[role=overflow-tooltip]` (besides `title` → `popup[role=tooltip]`). Tooltip popups
  can't be found with `$$()`; give them a `prototype:` class (registered on `globalThis`) to
  track them, close with `popup.state.popup = false`. `path-ellipsis` cuts the end, as
  `ellipsis` does, a path with `/` too (6.0.5.9 on macOS, seen in the window 2026-12-26): what must keep its end is cut in the
  script, whole in `title` (`cutName` of `log-statistics.js`).
- Suspected, not checked with a real press (6.0.5.5, 2026-11-21): the mouse events of a context
  menu (`evt.source` of "contextmenu") go through the element the menu was asked for and its
  ancestors, so a capturing `mousedown` listener there that takes the press kills the item's
  "click" (the items of the search field's menu did nothing; its editor now lets presses on a
  `menu` pass: `resources/search-editor.js`, `ownMouseEvent`). An event made
  by the script (dispatched) has no `target` in a capturing listener: a mouse handler can't be tried so,
  and the debug channel can't press a button (`sendMouseMove`).
- Popups (`owner.popup(el, {anchorAt, popupAt})`) are "mouse modal": Sciter closes them on a
  press outside or when the app loses focus. `popupdismissing` comes to the popup element;
  `popupdismissed` comes to the **owner**, never to the popup. Don't remove the popup element
  inside its own event: defer it. `popup()` returns a PopupWindow, not the element.
- The popup pattern that works (SDK `samples.sciter/popup`): the owner is the control that
  toggles it; a persistent `<popup>` child of the owner, refilled on each show; toggle on the
  owner's mousedown by `owner.state.ownspopup`, skipping presses inside the popup
  (`evt.target.closest("popup...")`); listen for item clicks and `popupdismissed` on the owner.
  `owner.popup(el, {popupAt, x, y})` with window coords from
  `other.state.box("xywh","border","window")` places it under another element.
- Menus: `accesskey` on `behavior: menu-bar` / `menu` items does nothing for mnemonics:
  they'd be handled in script (the app has none). `li.popup(li.$("menu"), {anchorAt,
  popupAt})` opens an entry, `menu.state.popup = false` closes it; keydown with a menu open
  still reaches a capture listener on `document`.
- A combo box is `<select editable>` (6.0.5.6, macOS, 2026-11-28): `caption` (behavior `edit`,
  where the focus and the typing go), `button`, `popup`; its value is the caption's text. A
  `placeholder` on the select or the caption is not drawn, and the native one of an input is
  drawn only without the focus, in the color of a value: the examples of a value in empty fields are
  the attribute `hint`, drawn by `:empty::marker` in `style.css` (the Name of the rule editor
  and the search field have hints of their own kind). The caption's background (black in the dark
  theme), the marker and a line of the popup that isn't an option need `!important`, as the
  options do. An option chosen by a script's `click()` changes the value with no `change` event;
  what a press of the mouse sends was not checked. The list opens by
  `element.select.showPopup()`. Sciter's own style set pads the caption of either select by 3dip
  and borders the editable one's caption and button by 1dip: to level a select with a text
  input, take the select's padding off and set the caption's. All of it is done once for every
  `select` of the app in `style.css`.
- `<select>` dropdown: `select > popup.list > option`; `option:hover` matches, but Sciter's own
  style set wins over the document's rules on the options: they need `!important`.

## CSS and Layout

- There is no `pointer-events`. An element the mouse goes through: a negative `hit-margin` of half its size or more, in a
  length, on its children too; a percentage does nothing (`.notice-layer` of `style.css`, 6.0.5.9, macOS, 2026-12-25, by
  the hit test of the document; with half of the size the wheel scrolled the table under it, checked by hand). Handlers answering `false` don't do it: an event goes to the ancestors, not to what lies under.
  Its children are out of reach too: a layer over the page can't let the mouse through and keep its buttons.
- Buttons over a page that scrolls, the mouse reaching both: a line in the flow before the page with `position: relative` and
  `height: 0`, the buttons in it `position: absolute`; they are found outside its box and placed at once (`.statistics-buttons` of
  `style.css`). What fails: the line absolute (the buttons stand where the layout before put them); the line moved down by
  `margin-top` with the same `margin-bottom` negative (everything above it gets no mouse); a `transform` of the buttons (drawn in
  one place, pressed in another). By element from point in a hidden window of scapp 6.0.5.7 and 6.0.6.9, macOS, 2026-12-26.
- A `calc()` with a `var()` in a margin of the CSS is not counted again when the script changes the variable, on the element or
  on its parent; a margin or a border set by the script is taken at once (6.0.5.7, scapp in a
  hidden window, macOS, 2026-12-26). So the room of the scroll bar at `.statistics-buttons` is its transparent border.
- `min()` and `max()` don't work in `left`, `top` and margins; `clamp(0dip, 100%, X)` does, X a plain length or a variable
  of one: no `calc()`, no sum (the same versions).

- `:has()` matches (`element.matches` says so) but is not restyled when a class changes inside the element, and
  `:focus-within` is not known (6.0.5.8, 2026-12-17: the frame of the search field around its editor): the script sets
  a class on the outer element itself (`SearchEditor`'s `frame`).
- The `margin` of a rule as `.segmented > button` beat `* + *` and `:not(:first-child)` rules that gave the neighbours
  of a segment their overlap; the overlap went into the base rule with a `:first-child` exception. `position:
  relative` with `z-index` on a checked segment moved it 13px left (6.0.5.8, 2026-12-17): none on a segment.
- A space at an edge of an inline span is dropped: `<span>{", "}</span>` between two spans draws ","
  and the names touch (measured in 6.0.5.8, 2026-12-17). A separator is a text node between the
  spans (`", "` in the JSX array), which keeps its space and lets the line break there.
- A `<progress>` with its `value` attribute removed is drawn still, not running with no end (6.0.5.8, macOS,
  2026-12-16, seen by the user): a bar of no known share is hidden instead.
- The size of a window is set by the attributes of its `<html>` (`window-width`, `window-height`,
  `window-min-width`, `window-min-height`, `window-resizable`; `Window.this.minSize` from the
  script), not by CSS: `width`, `min-height` on `html` or `body` lay out the document inside the
  window and don't hold the window, which a dialog of `Window.this.modal` lets the user shrink
  by default. The one exception is the first size: `body { min-height: min-content; }` opens
  the window as high as its content. `window-height="max-content"` / `"min-content"` gave the
  About dialog a strip of no height instead (6.0.5.6, macOS, 2026-11-29).
- A `:before` with `position: absolute` and a width is not sized/positioned as in browsers:
  use a real child element. On `:before`, `visibility: hidden` and `opacity` are ignored;
  `color: transparent` hides it, `color: inherit` shows it. Changing its `content` relayouts
  the table and the rows below blink: keep the content, toggle the color.
- A child with `position: absolute` (`top`, `right`) inside an element itself `position:
  absolute` was placed by the positioned ancestor above both (6.0.5.5, 2026-11-15): place such
  a child in the flow (`margin-top`, `margin-left: *`) instead.
- An element with `overflow-x: hidden` still scrolls by `scrollTo` (and reports
  `scrollWidth`), but keeps its `scrollLeft` when its content gets narrower: the content stays
  shifted out of sight (`auto` brings it back); clamp it yourself.
- `element.paintBackground = gfx => ...` draws under the element's content, but the element's
  own CSS background is painted over it: give the element none and paint it too. `gfx` is in
  the element's box, in px as `getBoundingClientRect`; `element.style.variable("name")` gives a
  CSS variable for `gfx.fillStyle`; `requestPaint()` asks for it again. What it paints is not
  clipped to the element's box: cut it yourself.
- `:nth-child` styles are not updated for the siblings that stay when an element is prepended
  or removed (6.0.5.5): `matches(":nth-child(even)")` gives the new answer, the applied style
  is the old one. Any change of the document restyles them (a class toggled on the parent,
  an attribute set on each sibling), so a check of this bug must not write into the page (a
  status text heals it).
- A block is centred in its parent by `margin: 0 *` (flex units); `margin: 0 auto` leaves it
  at the left. Vertical `*` margins take all the free height: a block after it (an `:after`)
  goes down to the bottom of the cell.
- `style.display = "flex"` set by script overrides the `flow: vertical` of the stylesheet: the children stand in
  a row. Show an element hidden by `display = "none"` by `display = ""` (seen on the start screen, macOS, 2026-12-24).
- `outline` follows `border-radius`: a ring with a contrast around it is a round block with
  a `border` and an `outline` (tried for the found rows on `td.anchor:after`).
- Foreground layers (6.0.5.5, tried on the log rows): `foreground-color` with alpha is drawn
  over the background and the text of a `tr`, so it tints the letters too. `foreground-blend-mode`
  is ignored (`multiply`, `screen`, `darken`, `lighten`: the layer is drawn opaque, hiding the
  text). A `foreground-image` (an `icon()` or a gradient) on a `tr` is not drawn at all; on a
  `td` an `icon()` is drawn as a small square, not stretched by `foreground-size: 100% 100%`.
  To tint a row and keep its text: a translucent `background-color` on its cells, drawn over
  the background of the row (it shows through) and under the text.
- `:empty` is not re-evaluated when a script changes `innerText`: set `style.display` from the
  script instead.
- Hide and show the panes of a script-switched container (the sections of the Settings dialog) by
  `style.display` from the script, not by a `:not(.active) { display: none }` rule (6.0.5.5, macOS,
  2026-11-24): with three sections the dialog hung on a switch (its window waited in
  `-[CAMetalLayer nextDrawable]`, ~25% of a core); two sections were fine, what was in the sections
  made no difference. The cause inside Sciter is not known; `#mcp-restart:not(.shown)` of the same
  dialog is the same kind of rule and has not hung.
- While any CSS animation runs, Sciter redraws the whole window every frame (~60 a second on a 60 Hz display),
  the painted log tables with it, whatever the animation changes and however rarely: an opacity held by its
  keyframes and switched twice a period, `linear` (6.0.5.5, macOS, 2026-11-21). Sciter knows no `step-end` (the
  warning "keyframes: step-end not found"); `steps(2)` was not checked to be known either. `Element.animate(step,
  {FPS: 2})` does the same: its step comes twice a second, the window is redrawn every frame meanwhile, even by a
  step that changes nothing. An infinite one (the blinking caret of the search field) kept the app at ~35% of a
  core and made the popups lag: no infinite animations. A blink by a timer (`Element.timer(500, ...)`, or an
  interval of the script) costs 2 frames a switch, its ticks 499–508 ms apart (`SearchEditor.blinkCaret`).
  The author's answer (forum, "A step CSS animation of a tiny element repaints the whole window every frame",
  2026-11-22): by design, a GPU frame redraws the whole surface, and no partial repaint is planned. His advice for an
  expensive `paintContent` is a bitmap cache: draw it once into `new Graphics.Image(w, h, painter)`, redraw that only
  on a change, and `gfx.draw` it each frame; or a `<canvas>`, whose graphics "uses cached rendering". The first is
  our `imagePaint` measurement above (~3x a direct draw): it pays only for frames where the table didn't change.
  Left unanswered: frames in which an animation changes nothing, `step-end`, `FPS` of `Element.animate`. That the
  draw commands cost the CPU "almost nothing" doesn't hold for our tables: their ~1 ms a frame is the handler's own
  work (rows, text layouts), not the commands.
- A transition of `height` works on an inline style: set the element's own height in px, then
  `0px` in the next requestAnimationFrame, and it folds (the removed item of the search history,
  `SearchHistoryList.remove`; checked by the user, 2026-11-21).
- A transition doesn't delay `visibility` (`transition-delay` or a duration: it switches at
  once); keep an element shown for a while by an `animation` of `@keyframes` with `visibility:
  visible` in both, set on the hidden state (the sliding tab of a filter chip, till 2026-12-14). In `transform`,
  `translate(100%, 0)` is wrong: a zero needs a unit (`0dip`); a percentage of the element's
  own width works, on a block (a `span` needs `display: block`).
- `position: absolute` offsets are relative to the padding box (inside the border); calibrate
  by measuring `getBoundingClientRect()`. `position: absolute` with `height: 100%` gets height
  0 inside a `position: relative` block: pin it by `left/top/right/bottom: 0` with
  `size: auto`.
- Gradients: `background-image: linear-gradient(...)` is ignored, only the `background:`
  shorthand draws one. A CSS variable works inside the gradient
  (`linear-gradient(90deg, var(--rule-color), transparent 25%)`); a whole gradient stored in
  a variable doesn't. Write the direction as an angle: `to right` tilts the gradient downward in
  tall cells.
- Dark theme: `document.attributes["theme"] = "dark"` switches Sciter's own widgets (select,
  buttons, checkboxes, inputs) to dark and, by `:root[theme="dark"]`, our `theme-dark.css`
  (every page loads both theme files). The open list of a
  dark select is pure black: `select > popup { background-color: ... !important }`. The macOS
  title bar stays light.
- The room inside an element's paddings is `state.box(..., "inner")`. `"content"` is what the
  element holds, not CSS's content box: a field 861 wide with one chip in it told 76 there
  (6.0.5.8, 2026-12-09).
- `frameset` cols/rows size the **content** box of a frame: measure `state.box("width",
  "inner")` to save a size you will give back. `frameset.state` reads as Length values
  (`"120dip,1*"`); assigning an array of strings or another frameset's `state` works, also when
  hidden; plain numbers are ignored. After a drag it may fix the other side (`"512px,1*"`):
  don't read a panel's size from it.
- A `frameset` made just now takes its sizes from the attribute (`rows`, `cols`) once it is laid out, over a `state`
  set before that (6.0.5.9: a panel expanded in the turn its pane was made fell back to its minimum height): set
  the attribute too (`DocumentPane.setRows`).
- `min-width` on a `th` without `box-sizing: border-box` excludes the border: setting it from
  the measured width grows the column 1dip each round. In the fixed-layout log table the
  `width` attribute of a `th` has no effect at usual sizes; a CSS `width` is enforced.
  `box-sizing: border-box` on all headers shifted every column by 1dip: leave it off unless a
  width is set.
  A `th` with a padding of 9 px came out 14 px wider than its `min-width` (6.0.5.5), whether
  from the box's inner width or with `border-box`: learn the excess from what a `min-width`
  gave, don't derive it.
- `flow: vertical-wrap` (columns by the height; 6.0.5.8, the Filters page, 2026-12-14):
  - without `overflow-x` its max-content width is one column: the columns it wraps into run
    out of its box over the next element. With `overflow-x` (`auto`, `scroll-indicator`) its
    width is all the columns, the columns added to the right;
  - that width, nested in a `width: max-content` parent, is measured when a style or the DOM
    changes, not when the height changes: the columns follow the height, the width stays
    (`width: auto`, `min-content`, `max-content` on either change nothing). One wrapped list
    sized by its parent (`size: *`) follows the height both ways; `clear: before` on an
    item starts a column;
  - `border-spacing: a b`: `a` between the items of a column, `b` between the columns (the
    other way round from a table's); a `margin-bottom` of an item takes the place of the `a`
    under it, not added to it (6dip under a head with 2dip of spacing: 6);
  - a child whose text must not widen its item (cut at the item's width): `width: 0;
    min-width: 100%; box-sizing: border-box`; `width: *` or `100%` alone count its whole text;
  - items of one width in a column (the widest): `width: *; min-width: max-content`. `width: *`
    alone squeezes them below their content, `100%` is the width of the whole list;
  - an item with `clear: before; height: *` is a column of its own as high as the list (a line
    between groups); a negative `margin-top` lifts an item into the list's top padding, the
    column under it starting at the padding (a head over its columns, `.filter-set-head`);
  - `overflow: hidden` with `min-height: 0` on every box from the page down to a nested
    wrapped list hung the window when the page was shown.
- Sizing a chip by its text and cutting it at the room left (the Filters page, 6.0.5.5):
  - a `width: max-content` element counts a child with a `max-width` as that max-width, not
    its text: a cap on the name made every chip as wide as the cap. `max-width: max-content`
    on the name (with `width: *`) makes the chip's max-content its text;
    An editable text (`behavior: edit`) so sized, with `overflow-x: hidden`, is cut at the cap of its parent and
    scrolls after the caret (6.0.5.7, scapp, 2026-12-24; the like chip of `search-editor.css`);
  - a column of `flow: row()` grows to its widest item, whatever its `max-width`: use a
    `flow: horizontal` row with a `width: *` part instead;
  - a `width: *` part still grows to its content unless it has `overflow-x: hidden`;
  - `max-width: 100%` of a child with a margin sticks out by the margin, a padding of the parent doesn't help:
    `max-width: calc(100% - <the margin>)` (6.0.5.9, macOS, 2026-12-23);
  - `max-width: 100%` of a padded child needs `box-sizing: border-box`, or the padding and
    the border stick out; `calc(100% - …)` against a max-content parent doesn't
    work (circular). `min(…)` isn't supported, whatever the parent: `max-width: min(100%, 45em)` is no cap at all
    (6.0.5.7 and 6.0.5.9, scapp, 2026-12-25). A box as wide as its text, up to
    a cap, that also narrows with the room: `width: 1000*; max-width: max-content`, and by a class a `max-width` in em for
    a text longer than the cap (`chip-width.js`; told by `state.contentWidths()[1]` and `state.pixelsIn` of the cap, a CSS
    variable the script reads, both CSS pixels). The weight takes the room before a `width: *` sibling. In a
    `flow: horizontal-wrap` such boxes share a row down to their `min-width`, and only then go to another one: with
    none they shrink to nothing (6.0.5.9, scapp, 2026-12-25). A class toggled by
    the room on `sizechange` was toggled every frame when it resized what was measured;
  - a child's `min-width` is left out of the parent's max-content: two buttons with
    `min-width: 16dip` around 11dip glyphs cut every name by 10dip. Give them a `width`.
  - a block of text in a `width: max-content; max-width: 100%` parent keeps the width of its
    own text when the parent is capped: it doesn't wrap at the parent's width and runs out
    to the right. `width: *` on it wraps it there (the status views, `tab-content.css`).
- Chips flowing as text (6.0.5.7, scapp in a hidden window, 2026-12-25; for the search field, `docs/backlog.md`):
  - `behavior: edit` is refused on a `display: inline` element ("Wrong DOM model"); its border and padding aren't drawn,
    `getBoundingClientRect` gives a stub. A `::mark` of a text draws its background, no border;
  - an editable text wraps inside a chip (`white-space: pre-wrap` in a `flow: horizontal; width: max-content` chip) and
    the chip grows as it is typed, if the chip's `max-width` is in px, set by the script on every size change.
    `max-width: 100%` in a `flow: horizontal-wrap` parent of `width: *` widened the parent (462 to 710dip);
  - `max-height` with `overflow-y: auto` or `scroll-indicator` on that text shrinks it to one line.
- In a `flow: horizontal` row a child's own `vertical-align` (meant for its content) also
  places it in the row: `margin-bottom: *` keeps it at the top.
- `text-shadow` is faint (no halo that keeps a white glyph seen on white) and a list of
  shadows draws none; a glyph in a small box sits ~1px low. For a mark on any color draw an
  icon of `resources/icons/` (below).
- An `<img>` fitted to the rest of a part (6.0.5.6, File Info): `max-height: 100%` of a parent of
  `height: *` is 0 (the picture is gone); both sizes given stretch it out of its proportions. What
  works: the parent in an explicit `flow: vertical` (a `height: *` of a child isn't spread
  without it), the `<img>` `width: *; height: *; max-width: max-content; max-height: max-content;
  foreground-size: contain` (no larger than its own size). It caps each side apart: a picture taller than
  the rest is drawn narrower than its `<img>`, and a frame around the `<img>` is too wide. No CSS ties the
  two sides (no `aspect-ratio`): the script caps the `<img>` at the fitted size by `max-width`/`max-height`
  (`attachment-panel.js` `fitImage`, by `sizechange`). The picture's own size is
  `img.style.imageOf("foreground-image")` (`.width`/`.height`, null till it came); an `<img>` has no
  `naturalWidth`, its `state.contentWidths()` gives only the width and `state.contentHeight(w)` 0. A
  `margin: *` of a child in a vertical flow shares the height too (top and bottom): centre across by
  `margin: 0 *`. `state.box("dimension", "content")`
  of an `<img>` is 0x0 even when drawn: measure its `"rect", "border"`. A `flow` of a child of a
  `frameset` changed by a class at run time collapsed that child to 0x0: keep the flow fixed,
  switch only sizes.
- An SVG file as an image (`foreground-image: url(x.svg)`, `background-image`, `<img>`) takes
  the `fill` and `stroke` of its element (a variable and `:hover` too), but only where the file
  sets none: an attribute of the file wins over the CSS, `stroke-width` too. `currentColor`, in
  the file or as `fill: currentcolor` in the CSS, is black, not the element's `color`: a state
  that changes the color sets the fill or the stroke as well. Checked on 6.0.5.5: no `mask-image`
  (a plain square of the background), no `<use href="sprite.svg#id">` (nothing drawn); an inline
  `<svg>` in the DOM does take `currentColor`.
- An SVG file as an image hangs the window (6.0.5.5, macOS; scapp too): it repaints forever,
  input and timers stop, once 9+ elements in `flow: horizontal` with an SVG image inside each
  have their own values of a custom property (`style="--a: ..."`, even unread). Eight are fine;
  one value for all, no `flow: horizontal`, or no SVG are fine. Per-element colors go straight
  onto the elements (`background-color`, `fill`, `stroke` inline), never as custom properties
  (the rule rows of `filter-panel.js`).
- The native `imageLoad` (sciter-x-graphics.h) reads PNG but not SVG (`GRAPHIN_PANIC`, with or
  without a size or an XML declaration); the image of the script made of the same bytes reads SVG. A
  native behavior (the log table) can't draw an SVG file as an image: it draws glyphs, or a path
  of its own (`pathMoveTo`... `gDrawPath`).
- The layout of a text is as wide as its glyphs rounded up to a whole dip (`textGetMetrics`): a
  single glyph centered by it stands up to a dip left of the middle. The width of a glyph is
  read off a run of it (the anchor of `AnchorColumn`, the advance of a monospace font, `glyphWidth`). A line
  drawn by runs is as wide as its runs rounded up each: the wrap measures the runs, not the glyphs.
- No `contrast-color()` and no CSS function of one's own: `morph()` only shifts a color
  (`darken`, `lighten`, `sepia`, `mix`...; Sciter's name for the old `tint()`). It takes a
  `var()` as its base, in a variable too. A
  text on a color set by the script takes its color from the script too (`contrastText`
  of `resources/rule-colors.js`, the marks of the rules on the Filters page).
- A grey of a theme color is `morph(var(--x), saturation:0%)`:
  `filter: saturate(0)` on the element did nothing (the samples of the SDK write a filter's
  argument in percent, `saturate(50%)`).
- `getBoundingClientRect` of an inline span is 8dip wide whatever its text, a block's is right (6.0.5.7, scapp, 2026-12-24).
  A hint shown by a class on such a span was seen about a second late in the app, perhaps painted only in that box:
  the hints of the search editor are blocks.
- An empty element as a space in a line of text (the gaps of the Index): `display: inline`
  takes no width, padding or not; `inline-block` takes it but has no height (a background
  unseen) and with a height sits on the baseline, hanging below the text and growing the
  line: `height: 1.15em; vertical-align: top` lines it up with the text.
- An `inline-block` whose content is changed by the script keeps its old size, and what follows it its old place, even
  after its page was hidden and shown (6.0.5.8, the FIBEX line of File Info, 2026-12-23): a longer text runs over the
  next block. Take it out, ask for the `state.box` of its parent, put it back (`layOutAgain` of `document-pane.js`).
  Hiding and showing it is not enough: it keeps the old height while its width stays the same (at its `max-width`).
- `overflow: hidden` clips at the content box, not the padding box: a padding doesn't make
  room for an absolute child sticking out (the buttons of a filter chip).
- To diagnose a layout bug, compare `el.state.box("xywh","border","parent")` between a working
  and a broken element instead of guessing.
- `<button type="radio">` is drawn with the radio circle over its caption, whatever its
  background. For radio buttons that look like buttons (a toggle group), give a plain
  `<button name="...">` `behavior: radio` in CSS: one of the group checked, `:checked` set
  (`button.mcp-client` of `settings.htm`).
- An element moved to another parent with `append` (the content of the MCP Server page,
  `mcp-page.js`) is moved, not copied: its children and what they show stay (checked live
  2026-11-13; the scroll of a list in it is kept by the page itself). But once an element it was ever in is removed
  (`remove()` of the panel of a tab closed), it keeps its look and no handler of `on()` set before fires any more,
  though it was moved out first, and long before: moved into another panel, then into a hidden place, and only then
  that first panel removed (6.0.5.8, 2026-12-14, reproduced by the debug channel; moved out and back, or a panel it
  was never in removed, it works). Handlers set after that do fire. `McpPage.renew` makes the page's element anew
  before any panel it has been in (`McpPage.wasIn`) is removed.
- No frozen columns of a `<table>` in CSS (6.0.5.5, 2026-11-13): the attributes `fixedcols` and
  `fixedrows` (their names are in the library) change nothing, and `position: sticky` is
  unknown (`style.position` stays null). A cell with `position: relative` moves twice its
  `left` (`left: 100dip` → 200dip), and `transform: translate(...)` doesn't move a cell at all.
- `<button type="menu">` is `behavior: button popup-menu` (read by `getComputedStyle(el).behavior`):
  the `<menu>` child opens on a press and shuts on the next. A span that has the same behavior
  (`span[type=menu] { behavior: button popup-menu }`) does it too, and takes the font and the baseline
  of its line, which a `<button>` with its look taken off does not; `type="menu"` alone, with no
  behavior, does nothing. A list opened by `element.popup()` by hand is shut by a press outside it
  before the press is handled: a press on its own owner opens it again.
