# UX Rules

## Scope

How the interface behaves and looks: the requirements the user stated or confirmed, gathered
since the tab strip redesign (2026-11-04). Visual standards (spacing scale, radii, typography)
are in `docs/ui-guidelines.md`; code rules in `.ai/rules/ui.md`.

An entry holds what an agent can't read from the code and would undo unknowing: behaviour,
relations ("free of the bottom", "more muted than"), a rejected variant with its reason, a
decision of the user, on looks too. Not values picked by eye, even ones the user
named while tuning, nor the names of the variables and constants that hold them: they live in
the code and drift apart from a copy. A value the user requires as such (by design, not to be
changed without them) is written with its number and says it is required. Names of shared classes and
modules stay: without them an agent makes its own.

## Keeping This File

- A requirement the user states that is general for the project (not a one-off fix) is added
  here in the same change, and the user is told in one line what was added. It is written
  without values, unless the user requires one (Scope).
- Before acting on a new requirement, check it against this file. If it contradicts an entry,
  ask the user at once which one wins, then update the file.
- General rules are defaults; an element with a special role can have its own rule, stated by
  the user.

## General Principles

1. **Follow common conventions.** Behaviour follows widely accepted standards; Chrome is the
   reference for tabs. The user's explicit decisions override the reference.
2. **Keep familiar positions.** Controls stay where the user is used to them: the "+" button is
   on the left of the tabs, though Chrome puts it on the right.
3. **No duplicate controls.** An action available in the app menu doesn't get a toolbar button
   too (there is no top toolbar). Exceptions: "+" in the tab strip, and the button that collapses
   the bottom panel (View → Hide/Show Bottom Panel). Actions that belong to a
   panel's content live in that panel (Load Filter next to the filters on their page; the
   button "FIBEX" with its list (Load file..., Load folder..., Unload) on the File Info page of a
   DLT log or a packet capture, before the path of the FIBEX on its line).
4. **Settings, not quick toggles.** Rarely changed preferences (the theme) live in Settings; no
   separate toggle button or menu item.
5. **Hide what can't be used.** Panels that only work with a document (filters, document view,
   search, results) are not shown without one; a single placeholder replaces all of them.
   Anything that must work before a document is opened needs a place visible without one,
   such as the menu, or a view of the placeholder (the MCP Server page, rule 24a).
6. **Show controls only where relevant.** The close button is shown only on the active tab,
   not on inactive ones, not even on hover.
7. **Editors imitate what they edit.** A setting about something visible is edited on a
   likeness of it (its real layout and style), not on an abstract list.
8. **Width is a resource.** No counters or extra text that would widen a narrow column (no
   "12/16" in the anchor header).
9. **A refused action says why.** When an action can't be done (e.g. the anchor limit), the
   control shows a "not possible" mark on hover instead of its usual one (a crossed circle).
   Trying anyway shows a short notice (rule 19) next to the element, sliding out from left to
   right: a few words read at a glance ("16 anchors at most").
9a. **Hints don't explain the obvious.** A placeholder or hint names what the control is for
   ("Search in payload") or, where that serves better, shows an example of a value to type (a
   host, a port in the stream dialog), and nothing more: no keys that do the expected thing
   (Enter runs, → moves on), no instructions for basic editing. Behaviour should be
   self-evident.

46. **A control that opens a dialog ends in three dots.** A button or a menu item that opens a
    window of its own (a modal dialog, a system file dialog) is written with `...` at the end,
    three dots as in the menu (`Open File...`, `Go to Message...`), or the `…` character, which
    is as good (user, 2026-12-14): New
    Filter..., Load Filter.... A control that acts at once has none (Remove, Close). If the
    same words mean something else elsewhere (a new set is named "New Filter"), the button
    gets a key of its own for the translation. Exceptions: a button that is a part of a
    phrase (the words "file" and "stream" of the hint of the start screen), one whose
    label is an icon, which has a tooltip instead, and the menu item "About" (on macOS too:
    not "About Log Tracy").
54. **Quit with a dialog open closes the dialog.** ⌘Q (Quit of the menu, of the Dock) while a
    dialog of the app is open closes that dialog as its close button does, and the app stays;
    the next ⌘Q quits. Quit stays enabled. The system's file dialog is the system's: Quit
    quits with it open.

69. **One monospace font.** Every monospace text of the app is in the font of the log tables
    (`monospaceFamily`, the built-in JetBrains Mono): the code and arguments of MCP calls,
    regex chips and the search history, the text preview of an attachment. No generic
    `monospace` or other list of its own (user, 2026-12-14). The levels of the table keep their thicker Medium.

70. **The MCP list sets its own items apart.** In the list of the MCP Server page the findings
    are pinned at the top and the calls outside investigations at the bottom, each parted from
    the investigations by a line and marked by an icon at the left of its title (a gem, a
    bolt: monochrome, of the theme; user, 2026-12-17, as the mockup); only the
    investigations between them scroll (user, 2026-12-14). The item selected has the one look of an
    item selected in a list of a page, as a section of Settings and a file of File Info: a pale accent
    ground, its text and icons in their own colors. It is not named
    again on the right: an investigation's detail begins with its head on a plate, as a call's,
    its text selectable: the goal, the line of its times, then "Logs:" and the names of the files
    of its logs in the font of the times, each its path in its title; no section of logs (user,
    2026-12-17). "Close Investigation"
    is a cross at the right of an open investigation's row in the list (under the mouse and on
    the item selected), not a button of the detail; a closed one has a bin there, "Remove from
    the list" (user, 2026-12-14: a cross closes, a bin removes). The summary of the server is short ("Server running · half of the cores ·
    low priority"), a grey bar between it and "Configure...", and after another such bar the
    clients of the last hour as before ("Clients: name (time) · ..."), in the same font (user,
    2026-12-14: not a line of their own, which grows with many clients).

71. **A range of a finding is one link that selects it.** On the MCP Server page each range of
    records of a finding is one link ("100–119"); a click selects the whole range in the main
    table, its first row current and brought into view; the anchor is its last row, so Shift+Down
    lets only the first row go (user, 2026-12-14). Nothing else of a finding is pressed: the
    findings are a numbered list of selectable text, each by its own number (they skip), its
    records and the name of its log at their right, its comment under them; copied as text
    selected, with no copy button, no hover, no focus or click of a finding (user, 2026-12-17). Rows of the range hidden by the filters are not selected;
    the first one hidden: the selection begins at the first one shown, with the notice that it
    is hidden; a range hidden whole: the nearest row, as Go to Message (user, 2026-12-14).
    A finding named by the result of an investigation is a link that scrolls the page to the
    finding; after it come the same links of its ranges as in the finding (user, 2026-12-21).

73. **The result of an investigation comes before its findings.** On the MCP Server page it is
    right under the head (user, 2026-12-21). It
    looks as a call of a script: a plate with the time and the outcome in its head, the answer on the line
    under them over the whole width, its conclusions parted by horizontal lines, its lists
    ("Checked", "Not checked") bulleted, their titles grey bars of the whole width. The client is in the head of the investigation, not in the result (user, 2026-12-21).

## Shapes and Drawing

10. **No overflow scrollbars.** Elements shrink to fit their container instead of causing a
    horizontal scrollbar; long text is cut in the middle, the full text available on hover
    (only the overflow tooltip, no `title` tooltip on tabs). Exceptions: the log table (rule 26),
    the mark of a stream's tab (rule 56), whose `title` says its state, the calls of the MCP
    journal (rule 68), and, scrolled sideways, the columns of the Filters page (rule 44), the
    column strip of Settings (rule 39) and the tabs (rule 11).
11. **Content decides the size, no artificial caps.** A tab is as wide as its full name, with
    no maximum width (unlike Chrome's equal tabs); it is cut only when the strip has no room.
    Tabs with no room even when cut scroll sideways with no scrollbar, never the window: the "+"
    stays, and the active tab comes into view when it is chosen, also if it was active already.
12. **Precise drawing.** Elements with the same role have the same geometry (the tab separator
    has exactly the width of the drop marker). An overlay covers what it replaces
    completely: no pixel may peek out (the strips of progress under a table are not covered:
    they stay over its status view, rule 21a). Controls are centred where they sit.
13. **Smooth, rounded shapes.** Rounded corners (the radii: `docs/ui-guidelines.md`), subtle hover backgrounds,
    thin low-contrast separators hidden next to the active/hovered item.
14. **Popups continue their owner.** A tooltip over an element looks like its continuation: a
    bit lower than the owner and rounded the same way.
15. **Animate appearing marks.** A mark that appears or disappears (the anchor) grows from its
    centre while becoming opaque and collapses back on removal. Simple, CSS first.
16. **Lists show what a click will pick.** An open dropdown list (and any list of choices)
    highlights the item under the mouse, only that item while the mouse is over the list, with
    the same grey as an item of a menu (rule 25).

58. **One look of the controls everywhere.** The buttons, text fields and dropdown lists (those
    that can be typed in too) of every window are set in the font of the text, not the engine's,
    and are as high as each other: one line height, the same padding and border above and below,
    no height in dip of their own, so the height follows the font on every platform and at every
    font size (the search field, the segmented controls, the command of MCP and its Copy button,
    the number of threads too). A button is flat,
    in the colors of the theme, not the engine's gradient. The style is shared (`style.css`:
    `button`, `input[type=text]`, `select`); a page sets only a width and the mark of a wrong
    value. A button with a look of its own (a round icon, a link, a switch) sets it itself.
61. **One color of links.** Every link (`.text-link`, the plates of the jump history) has one
    color of its own in each theme, bright enough to read on the dark grounds;
    not the color of a border or of the accent of a button.

## Direct Manipulation

17. **Z-order.** The dragged object is on top; helper indicators (drop marker) are under it.
18. **Feedback for drag and drop.** While dragging, the other items make room with animation
    and a marker shows where the item will land. Tooltips are hidden during a drag, including
    any already shown when it starts. A dragged tab and its marker stay in
    what is seen of the strip, and a tab its edge cuts keeps its place until it is pulled.

## Feedback and States

19. **Notices disappear by themselves.** An informational notice ("copied N of M rows") is a
    non-modal popup near the element it is about that hides itself after a few seconds; a
    modal message box only when a popup isn't feasible. One notice is shown at a time, whatever
    its kind: a new one makes the one shown go at once (user, 2026-12-25).
19a. **A truncated paste is told, not marked in the text** (user, 2026-12-25). A text pasted into the
    search field and cut gets no "…" at its end, which would be searched for: a plate in the
    middle of the main table says it was cut, on the usual background of the theme (not inverted, as
    the other notices are), and fades by itself; the mouse goes through it. It is as wide as its
    text. A table too low for it cuts it: accepted (user, 2026-12-25).
20. **Comfort margins yield to small panels.** A margin kept for context (rows above a row
    scrolled to) is given only while the panel has room; in a low panel the target itself
    must stay visible.
21. **Status views are uniform and fit any panel.** Failure / cancel / lost-file / waiting
    views share one layout (`.status-view`: title, detail line, buttons), centered by
    flexible margins so a low panel never pushes content out of view. They have no progress:
    an operation running shows its progress under the table (21a). Errors from the core are
    shown; after a cancel or failure the detail says what to do next. A log that was read whole but may be wrong (a
    damaged archive) is no failure: its rows are shown, a strip under the table says so till closed, File Info goes on
    saying it (the user's, 2026-12-24).
21a. **Tables show rows before an operation ends.** A file being loaded shows the records
    found so far (those its filters let through), with no progress and no Cancel by the table:
    its tab shows the progress (File Info has a wait of its own for the levels, rule 43), closing the tab stops the load. A filter or a search shows
    what it found so far, with its progress and Cancel in a strip under the table
    (`.view-progress`), no row covered; before the first row is found too, the table empty:
    the progress of a filter or a search is always under the table, never over it (a file
    whose anchors or matches come at once and one where they don't look the same). After
    a cancel or a failure: the status view. A cancel of a filter or a search that only waited
    (for the sort by time) leaves no status: the view as it was, the search before kept with
    its query in the bar, the filter panel put back to what the table shows (its boxes, rules
    and sets; the names and the files of the sets as they are now) (the user's, 2026-12-16).
    A cancel of a filter gives back only what started it: the markers, the names and the sets that
    filter nothing stay as they are now, and the search done before goes on being shown. A
    cancelled search says so till another is asked, also when the view is filtered meanwhile (the
    user's, 2026-12-23).
    The strips under a table stay seen over its status view: a sort under "Filter cancelled"
    keeps its Cancel. A sort by time, which shows nothing until it
    ends, shows its progress and Cancel in a strip under the table too when it takes long,
    the window live meanwhile (the user's, 2026-12-16: a modal window froze the rest); its
    commands are in the menu of the tab. Several strips under a table: in the order they
    began, the one running on top, one that began later (waiting for it) under it (the
    user's, 2026-12-16).
21b. **A sorted log grows without noise.** Records written to a log shown sorted by time that
    come in time are shown at once; those that go back wait unshown and are merged a batch at
    a time, with no message about them. So do, in a log whose times have no date, those whose
    day the next records are yet to tell; once the day of rows shown turns out another, all
    that is added waits for the batch that moves them (2026-12-22). A merge keeps the table's window and its scroll bar
    where they were, and a scroll under way; what is picked stays if the merge touched none of
    it, else only the current row stays. A press or a drag in a table holds the merges until
    it is let go, and they wait anew after it, so that what it picked stays a while. A
    keyboard pick (Shift+arrows) holds nothing. A clock that jumps back recomputes the rows
    after it, the window stays (the user's, 2026-12-16).
22. **Empty states are useful and calm.** Centered; an accented title, a one-line hint with the
    shortcut, then something actionable (recent files that open on click); no decorative
    emoji, muted secondary text via theme variables. A title that only names the state ("No
    file open") is not written: on the start screen the hint is the title (rule 24). The one
    exception, the user's (2026-12-14): the empty MCP Server page keeps its title "No
    investigations" over its hint.
    Both empty views of that page (the server off, no work yet) warn under the button that what the
    model reads is sent to it unfiltered: a sign in the color of a warning before plain text, not
    red, no ground (the user's, 2026-12-26).
23. **Prominent in the empty state, compact at work.** A control needed first is labelled while
    there's nothing else and shrinks to its compact form in place once work starts, animated;
    the compact form gets a tooltip instead of the label.

## Tabs and the Menu

24. **"+" opens a New Tab, not a dialog.** With files open, "+" opens a "New Tab" (last in the
    strip, one at most; "+" again shows it) with the start screen: the program's
    hat, centered, under it the title, one line: "Open a file (⌘O) or a stream (UART, TCP,
    UDP)", whose words "file" and "stream" are links opening their dialogs, then the recent
    files, the recent folders right of them (rule 38b). A file opened from it takes its place; ⌘O /
    File → Open open the dialog directly. Without files the start screen stays tabless and without "+"; the New Tab
    isn't saved between sessions.
    The hat, the title and why a file not in the list failed to open are always on screen: when
    the recent files don't fit under them, only the files scroll, the folders with them, and their scrolling part is as
    wide as the window; the gap over them doesn't scroll away. The files start from the first one
    when the screen is entered and on "+", keep their place after "Remove from Recent", and a file
    that has just failed to open is brought into view (the user's, 2026-12-24).
24a. **MCP works without a file.** The start screen and the New Tab have two views, "Files" (rule 24)
    and "MCP Server", the page of the bottom panel in the whole window. They are chosen by two buttons
    at the bottom, one always checked, as radio buttons: pills with fully round ends, centered, near each
    other, not tabs (the user's, 2026-12-24). The page stays with the user: a file or a finding
    opened over it leaves it in the bottom panel of the document, expanded; the last document closed
    with the page below it leaves it on the start screen. Else the start screen begins on Files, "+"
    always does, and a file that failed to open is told there; the next file opened, if the user has chosen no
    view since, still takes the page below it. A document gone back to by its tab is as it was left.
25. **One menu, drawn as GNOME's main menu.** The menu is described once in D (`ui/app_menu`);
    macOS gets it native; Windows and Linux get one flat list behind a round button at the
    right of the tabs, drawn by the script from its JSON model, no menu bar, no mnemonics, no
    key that opens it (F10 is the system's on Windows). On Windows this is the user's choice
    over the platform's convention (rule 1). Only the way out follows the platform: Windows
    Exit Alt+F4, Linux Quit Ctrl+Q. Every menu drawn by Sciter, the context menus too, on every
    platform, looks as GNOME's: roomy items, a grey rounded highlight, round corners. Shortcut texts in hints come from the same model (⌘O / Ctrl+O).
    D gives the model, the script renders: D builds no Sciter markup.
45. **After a tab is switched, the keys go to its document.** A click on a tab leaves the
    keyboard in that document's panel (its table, or what had the focus there) once the button
    is released, as opening a file does; never nowhere. A switch shows the panel at once, the
    focus follows the release: it must not slow the switch down (`press-focus.js`).
47. **Context menus open by the mouse only.** A right click (Control+click on macOS) opens a
    context menu; the keyboard (the Menu key, Shift+F10) opens none, anywhere (`menu-gate.js`).
    An item shows its key as the window's menu does (`⌘C`, `Ctrl+C`), but only when that key
    always does what the item does: a key that does one item or another by the state shows on
    neither.

## Log Table

26. **Payload readable, auxiliary columns single-line.** Payload is always shown whole and
    wraps. The auxiliary columns (index, times, ids, type, level) are on one line, never cut,
    no ellipsis; their widths are minimums so the layout is recalculated rarely. An exception
    to rule 10. The font size setting scales the font only. Settings → Table → "Single-line
    rows" (off by default) makes every row one line high, Payload not wrapped and not cut: it
    runs on to the right and the table scrolls sideways (chosen over an ellipsis). Settings →
    Table → "Monospace font for the payload" (off by default) sets Payload in the family of the
    levels, at once; the levels are monospace with it off too. Its label has no negation and is
    all the setting shows: the word "Monospace" set in that font, no sample plate, no hint. The one
    exception: a line wider than the widest column (`maxFitWidth`) is cut and ends in `…`;
    selecting, copying and searching still take the whole record. Settings → Table → "Syntax
    highlighting in the payload" (on by default) tells the parts of the text of Payload apart by
    color, or leaves it in one, at once in every table (user, 2026-12-26). A URL in it is
    underlined, a drawing only: no click, no hand cursor, no color of links (rule 61).
    The values of the auxiliary columns matter less than the Payload: they are smaller than the
    titles of the header and more muted than the Payload on purpose,
    on a selected row too; the levels keep their own colors.
27. **Rule colors mark, they don't paint.** A record matching a filter rule with a color is not
    painted whole, and no cell of it is filled. Its anchor cell has a bar of the color at its left
    edge: wider with the font, as high as the row but free at its bottom, inside the frame of the
    current row. A selected row has
    it too; the row keeps its own background (the row's, the selection). An anchor is a glyph
    on a disc that stands out against the theme (dark in the light theme, light in the dark
    one), over the bar.
    The rows are not striped: every row has one background, the found ones theirs. With the colors
    of the rules and of the search the stripes only made the table motley; the rows stand apart
    only by the room above and under the text of every cell, a bit more under than above: no line
    between two rows and no room for one.
    A row the search found, in both tables, has a background a bit darker than a row
    (lighter in the dark theme), slightly warm in the light theme: the only warm ground of the
    table, its header and the surroundings are a neutral grey; in the dark theme a teal (a dark sand
    read as muddy; user, 2026-12-17); the text keeps its
    contrast (no layer over it), the selection stays above it, its matches are in the colors
    of their chips.
    The row under the mouse is marked, in the table the mouse is over, a selected or a found one
    too: a translucent layer over its background, darkening in the light theme,
    lightening in the dark one, at once (no fade); the text and the badges keep their colors.
    The level cell keeps the color of its level on a selected row too, and a Fatal one its
    badge (a rounded plate behind the text).
28. **The other table follows the selected row.** A row selected in the main or the search
    table is shown in the other one if it has that message: selected there, scrolled only if
    not already wholly on screen: a row from below comes in with about 24 dips of room under it,
    one from above with the same over it, a row that does not fit the window with that room goes
    to the top of the window, one taller than the window that covers it stays, one taller than
    the window that comes from above (only its bottom seen) ends at the bottom of the window
    (the far part of the way is jumped over, the last screen or so scrolls animated, so the eye
    sees which way the rows went; Go to Message and the keys bring a row into view the same
    way). Multiple selection: the last clicked/dragged-to/arrowed row. The other table follows as the
    user selects: a record that comes into it later (a new search, more text of the last record) is not selected there by
    itself. A click follows at once; a drag and the arrow keys only
    after the row rests 500 ms. The keyboard focus stays in the table where the user selects.
29. **Text is selected across cells and rows.** A plain drag in any cell (not the anchor)
    selects text from the press to the mouse, across cells and rows, auto-scrolling at the
    edges; a plain click selects the row; Shift/Cmd click and drag work on rows. A double click
    selects a word, a triple click the whole text of its cell; Escape clears the text first,
    then the rows; Cmd+C copies the selected text if any, else the rows (cells by tabs, rows by
    new lines); Cmd+A (Ctrl+A elsewhere) picks all rows without scrolling and lets go of the text;
    the row context menu offers "Copy" while text is selected (with its key: Cmd+C), "Copy
    Cell" and "Copy Row" (a
    right click on a row not picked picks it, on one picked keeps the rows; the text stays).
    Apart from the copies it offers "Find Similar" (rule 79).
    Selected text is painted over the match colors, and a cell whose text is
    selected is all in the main ink (a level, an auxiliary value): their own colors are pale on the
    selection; a Fatal keeps the white of its badge. The selected rows of a table without the
    keyboard focus are grey.
30. **A table follows its end only when the user asks.** A badge "A" stands under the vertical scroll
    bar (in the corner where the bars meet when both are there); while all the rows are in view there
    is no bar, only the A at the bottom right, so following can be turned on before the rows need the
    bar; the A lights under the mouse, and while following is on it is circled and the bar that
    comes later is pinned to it. A click on it
    turns following on, and so does the thumb dragged onto the badge and held there for a moment: the
    table goes to its end and keeps its last row in view whatever comes (a file being written, a load,
    a filter or a search filling it), as a terminal does; the thumb is pinned to the bottom, takes the
    color of the badge and runs down into it, the A at its bottom, and the bar stays wide away from
    the mouse. A second click turns it off. A drag of the pinned thumb
    up comes off only past a small distance, then follows the mouse and following ends; scrolling
    away from the end (the wheel, the bar, the keys, a jump) ends it too. Reaching the end by
    scrolling (End, the wheel, the bar) does not turn it on, and a new list (another filter or search,
    a file opened anew), however short, starts at its top and not following: a load never starts it
    by chance. The same log read anew (a file opened empty or with few lines, opened again once its first
    bytes, or more lines, tell its format) is no new list: a table that followed its end follows on. The selection has nothing to do with it. The other table doesn't follow these moves. A
    file emptied by a rotation is opened anew in its tab.

## Search

31. **Queries apply only on explicit commit.** Editing a query and its modes (text, Regex,
    Ignore case) doesn't change the results; only Enter or the Search button commits it. While
    the controls differ from the committed query, the panel shows it (tinted toolbar
    and a stronger tint of the field itself and of its border, tints of the accent: the query and
    the results are out of step, not an error, and yellow read as half an
    error (user, 2026-12-17); the Search button becomes primary, and the field shows the
    Enter symbol instead of the faint check of a matching query, the chips never going under
    either). The draft (with its error) and
    the committed query belong to the document: each tab shows its own.
32. **Match colors: one shared set of pale colors.** 16 pale colors on which the theme's text
    reads well (light: pastels under dark text; dark: muted tones of the same hues under light
    text), called "match colors" (`resources/match-colors.css`). Search chips and their matches
    use them.
    Regex chips are in a monospace font.
48. **The search field has a context menu.** A right click in it offers Cut, Copy, Paste and
    Select All, doing what their keys do: Cut and Copy take the chips selected or the text
    selected in a chip, Paste makes chips of a query; an item with nothing to act on is
    disabled. Each item shows its key. The right click moves neither the caret nor the selection.
49. **Double and triple clicks in the search field select chips.** A double click between chips
    selects the chip left of it whole (none before the first chip); in a chip it selects a word
    of its text. A triple click on a chip selects that chip whole, as chips are selected (not its
    text: the text selection goes); between chips it selects every chip.
50. **A query is removed from the history by its "×".** The item of the history list under the
    mouse (not one marked by the arrows) shows a "×" at its right, in a slot of its own (nothing
    moves); a click on it removes that query from the history of the file, without confirmation,
    undo or tooltip, and doesn't take it. The item folds up and goes, the list stays open, the
    next query is marked. No key removes a query.
80. **A query is pinned by hand for the logs of a kind.** The history list has two parts: the queries pinned, then,
    under a line, those searched in the file; the pinned ones stay in view while the history scrolls (user, 2026-12-24).
    Nothing gets into the pinned ones by itself: most queries are of one file. The kind is what a layout of columns is
    of (rule 40). An item of the history under the mouse shows a "×" and, at the right edge, a pin; a click on the pin pins the query:
    it goes to the end of the pinned ones, whose order no search changes. The list stays open and nothing in it moves by
    a pin: the query pinned or unpinned is in its part when the list is opened next (user, 2026-12-25). A pinned query is shown once,
    its pin, a filled one, seen without the mouse too, with no "×": a click on the pin unpins it, and it is in the
    history of the file, on top if it was not searched there, so a click by mistake doesn't lose the query (the oldest one of a full history goes). The pinned ones of a kind have a limit (user, 2026-12-25): none goes to make room,
    the pins of the others are pale then and their tooltip says to unpin one first. They take no place among the queries
    the history of a file keeps. As the list opens the latest query of the history is
    marked (the first pinned one if there is none), and the arrow up goes to the pinned ones. While the format or its
    columns are not told for good (too few lines) there are no pins: a query pinned would be lost from the log once they
    are told, one unpinned couldn't be pinned back; the pinned ones are shown still.

63. **`&` joins search chips (AND).** Typed between two chips it joins them and the caret stays
    on the sign, typed again it takes them apart; at an end of the query it starts a joined
    chip. Inside a chip it is a character. A click on the sign (pressed and released on it,
    wherever the pointer went between; a drag started there selects chips as from any gap),
    Backspace or Delete on it take the chips apart too; arrows stop on it, which lights it (no blink). Chips joined have one
    match color, and are highlighted only when all of them are found. While the caret is after
    the last chip a pale hint "& — and" stands by it, moving nothing and adding no row (cut
    where the field has no room): the
    key is not the expected one, so rule 9a doesn't forbid it. A space typed between chips
    starts an empty chip.
79. **A word typed in a chip is a text until Tab takes it as a function.** While a chip holds exactly the
    word of a function (`like`), the word is bold and a pale hint in the place of that of "&" names
    the key and what it does ("Tab — find similar"), both at once as the word is typed; Tab makes the chip an
    empty one of the function with the caret in it, one undo step. Enter goes on searching the word as a text, and with no hint Tab moves the focus as anywhere.
    Other functions of the search come in the same way. The chip has the word at its left in the place of
    the switches `.*` and `Aa`. Any chip is as wide as its text, up to a cap (the rest is cut to the eye only); one of a
    long text narrows with the field, down to a width it can still be told by, and then the chips take another row
    (user, 2026-12-25).
    A `like` chip finds the messages of the same text but for their numbers (hex and base64 too); in the
    chip these are shaded, in the rows found they are what is highlighted. "Find Similar" of the row
    context menu replaces the query by such a chip of that message and searches at once, on the Search
    page, the keys staying with the table; undo in the search field brings the query back.

## Filters

33. **The filters of a log live on the Filters page.** Another place may give quick access to one (the
    levels and the values of some columns on the File Info page, rule 43): what it hides is told on the Filters page too, under the buttons,
    with a cross that removes it and no switch, apart from the sets (user, 2026-12-24). The line names all it
    hides (the records with no level too); once Rest is hidden it names what alone is shown. Filter files are
    added on top of the list (no "replace" load); each loaded filter has a delete (×) button. A whole
    filter and each of its rules can be switched on and off. Loaded filters are copied into the
    settings of the log, not referenced by path: a `.dlf` shared by two logs must not tie them
    together. The design allows filters for every format.
34. **The filter editor is a modal window.** A rule is edited in a modal window (like Settings),
    not inline in the panel. Edits apply and are remembered at once (no
    Save, no unsaved prompts); a set can be exported to a `.dlf`. "New
    Filter" creates an empty set without asking for a file and opens the editor of its first
    rule. The DLT rule editor offers exactly the conditions a `.dlf` can hold. The levels of a
    rule are a range slider drawn like the font size slider (flat, user, 2026-12-17): verbose at
    the left, fatal at the right, two knobs that may meet (one level) but not pass each other;
    the level of the left knob is written above the track, of the right one under it, so they
    never cover each other.
    Rows edited alike are together: the payload first, then the other texts (ECU, App, Ctx),
    the numbers (Cnt, sId, Msg), and last the type and the level (user, 2026-12-14).
    The color of a rule is one of a row of swatches: first "No color" (a checkerboard, as on the
    Filters page), then the ten colors of rules (seen on the light and the dark rows alike), and
    the field for any other; the one chosen is ringed. No color keeps nothing of a color chosen
    before (user, 2026-12-17: in place of a Color box that kept it, of 2026-12-14). The second
    field of a range of numbers says "optional" in grey while empty (user, 2026-12-17).

## Recent Files

35. **Immediate and forgiving.** A file joins the recent list (newest first, max 10) as soon as
    it opens, and the list is saved at once. A file open past the ten isn't shown, but keeps what
    is remembered of it (filters, anchors, searches, format) (the user's, 2026-12-23). A file Log Tracy itself
    removes at its exit (a copy of a file sent in a log), however it is opened, is neither listed nor saved; what is
    remembered of it is kept till the exit, however many there are (the user's, 2026-12-24). It failed to open: the reason
    is by the finding it was opened from, else on the New Tab above the recent files, with its name. A file that no longer exists stays listed, grayed,
    with a "File not found" note; a file that failed to open goes on top, marked "Failed to
    open" (or by its kind, rule 52) with the reason under it (error color), and the New Tab is brought up if a document
    was shown (of several files dropped: rule 82); the reason disappears after a successful open or "+".
36. **A file remembers its format.** A recent file opens in the format it was opened with last
    time, not by detection; with no saved format it is detected and then remembered, unless it was
    told by too few lines: such a file is detected at each open till it has enough (or an anchor), and
    anew when it is written again from its start while open. The
    format is shown left of the name as a badge; all badges look uniform (three-letter
    abbreviations of the same shape). A file with no saved format has the same square, dashed
    and empty (user, 2026-12-17), not an empty place.
37. **Recent files tell when they were used.** Right of the name, at the right edge of the row
    (as far from it as the format badge is from the left one): "Opened" for an open file
    (clicking it switches to its tab), otherwise when it was worked with last: "Just now",
    "N minutes/hours ago" within 24 h, "Yesterday, 14:05", "2 days ago, 14:05",
    "3 Nov, 14:05", the year only if not this one. Notes go on a line under the path. No live
    refresh while the screen is shown.
38. **Actions in a per-row menu.** Hovering a recent file shows a "⋮" button at the bottom
    right of its row, under the time, in a slot of its own beside the lines under the name
    (nothing moves); it stays while its menu is open. The menu acts on that file only: Show in
    Folder, Copy Path, Open as (a submenu, rule 51), then apart Remove from Recent. The labels are
    the same on every system. An open file has no Remove and no Open as (its tab has it); a file not
    found has Show in Folder and Open as disabled. No "Clear all recent". Remove has no confirmation
    and no undo for now.
38a. **The recent files work from the keyboard.** Each file takes the focus itself (a Tab stop), and the one with the
    focus is the one selected, in the pale accent of the other lists; under the mouse it is lit as any other file (the
    user's, 2026-12-24). The first file has the focus when the start screen is entered, a file that has just failed to
    open once it did. Up and Down move the focus, Enter opens the file as a click does (one scrolled out of sight is
    shown first, the next Enter opens it); Down enters the list when a press beside the files took the focus.
38b. **Recent folders beside the files** (the user's, 2026-12-30). Right of the recent files is a list of the folders
    files were opened from (newest first, max 10): the name, under it where the folder is. It is a list of its own:
    it grows when a file is opened (of a file in an archive, the folder of the archive), is never made of the recent
    files, and removing from one list leaves the other. A stream, a copy Log Tracy removes at its exit and a file that
    failed to open add none. A click opens the dialog of File → Open in that folder. The menu "⋮" has Show in Folder,
    Copy Path, then apart Remove from Recent; a folder not found is grayed with "Folder not found"; a click looks for it
    again and opens the dialog if it came back, else does nothing (a folder found is not checked on a click: a
    network share that does not answer would hold the window). After Remove from Recent the focus stays in the folders. The files stay in the middle of the window and the folders stand right of them, not the two centered
    together: the folders are the emptier column. The folders keep their full width while there is empty room at the left: as the window narrows the files move left first, and only then the folders get
    narrower, never touching its edge (the user's, 2026-12-30).
    Without folders the screen is as it was; without files the folders stand in the middle. Right and Left move the
    focus between the lists, the rest of the keys as in rule 38a.

## Settings

39. **Settings has sections.** The dialog lists its sections on the left like vertical tabs
    (Appearance: language, theme; Table: the font size first, then the order of the dates, the
    columns, single-line rows, the monospace payload, the syntax highlighting); one
    Save/Cancel for all. The theme is the system's (the one of a new installation), light or
    dark; the system's is followed as soon as the system changes, and its sample is one table, half light
    and half dark. The font size is a flat slider (a thin track, the accent left of a white knob), by steps
    of 5% from 80% to 200%: a tick under every step, longer every 10%, a label every 20% (100%
    stronger); the size the dialog opened with is a faint circle at its place on the track, no
    text saying it (user, 2026-12-17); no snapping to the marks.
    The column strip keeps the normal font: grown with the font size it got too big. The
    strip may grow wider than the dialog and scroll.
40. **Table columns are arranged per format.** For each format (by its id, all variants
    together) the user orders the columns and hides some; the layout is global for every log
    of that format. Custom text, whose columns each log tells, is listed while the active tab is
    of it, with the columns of that log; its layout is of the logs whose lines have the same
    ones (user, 2026-12-21). Index stays first and Payload last. Columns are reordered by dragging with
    the feedback of rule 18. The editor shows the columns as they look: a strip of headers
    styled exactly like the table header, the visibility checkbox under each; a hidden
    column's header is faded.
41. **Settings start from the current document.** A per-format setting opens on the format of
    the active tab and marks it in the list ("DLT (current file)").

## Bottom Panel

42. **Tabs below the pages.** The panel under the main table is a set of pages with a tab strip
    at its bottom (IDE-like; the active tab merges with its page above). No title header inside
    a page when its tab already names it. The strip under the tabs stays grey.
    Every page and its active tab have one color, that of the results table of Search:
    no color of its own per page (a colored page each was tried and dropped as
    gaudy). Inactive tabs stay on the grey of the strip.
    Tabs of the current document (data source) are on the left, in this order: "Search",
    "Filters", "File Info"; tabs of the whole application are on the right: "MCP Server" (without a document: rule 24a).
    A round button left of the tabs (before "Search") collapses the panel to its strip of tabs and
    expands it to the height it had; its icon shows the state (the band of a panel filled or empty),
    its tooltip names the action with its key. View → Hide/Show Bottom Panel (Cmd+J / Ctrl+J) does the
    same, its label by the state. A click on the active tab
    collapses the panel too (user, 2026-12-17). Collapsed, no tab is active and the splitter is gone; a click on a
    tab or Find expands the panel with that page. The state and the height are kept for every
    document and over a restart.
    **A mark of a tab says that its page holds data worth attention** (user, 2026-12-23). The tab
    keeps its width.
43. **File Info.** The page is a list on the left and what is selected on the right, for every
    log (user, 2026-12-15). The first item of the list is "Summary", one line, pinned at its top; after a
    gap the caption "Files (N)" (smaller, grey, bold as the header of the recent files; no highlight, no
    click) and the files sent in the log, which alone scroll. No caption while there are no files (0, or
    a format that sends none). Something is always selected: a new document, a log opened anew and a file
    gone (the ring of a stream) are on the Summary, silently; each document keeps its own selection in
    memory. The list on a log with no files holds the Summary alone and still takes its width: on purpose,
    against rules 6 and 8 (asked so). The facts of the Summary are three lines with no labels (the pane has room for
    them: not squeezed into two, user, 2026-12-15), the values tell what they
    are (only "FIBEX" has its label: its path would read as the log's), at the padding of the right part
    as a file's facts, a piece wider than the part cut, never scrolled. The first line is the path (a stream's address), one line cut in its middle,
    whole in the tooltip. The last line is the time range of the log: the earliest time, the latest
    and the duration between them; no line while it is not known or the log has no time. Its last piece, one that never breaks, tells whether the times of the log go in order (" · times in order", " · times out of order"; no count: it would depend on the size of the blocks of the summary), only once the time summary tells it, also for a log of one time. The second
    line has the pieces below, separated by commas (user, 2026-12-24), each going to the
    next line whole on a narrow page (the FIBEX path may wrap); a note of the FIBEX goes under it.
    Under these lines, for a log with levels, one bar of segments, its records by level (as the space of a disk
    is shown; user, 2026-12-25), with a legend under it. An item of the legend is a checkbox of the color of the level
    (always filled, a check mark of the contrasting color on it while the level is shown) and the name with a capital, and
    under the name, in a smaller font, the count and after a comma its share, none for a count of zero (user, 2026-12-25).
    The records with no level are an item too, while there are some or they are hidden. While a choice waits to be applied no item
    of a legend goes, whatever came or went in the log. The checkboxes choose
    the levels shown, a filter of its own, in force by Apply and taken back to the levels shown by Cancel: icons with
    tooltips, one under the other right of the bar, off till a checkbox changes and when it is back as it was. Enter on a checkbox applies,
    Escape takes back.
    While the log is loaded for the first time, whatever its filters do, the bar is empty and in place of the legend and
    the buttons stand the words that the records by level appear once the log is loaded, with a progress bar without a
    number: no numbers and nothing to choose till then (user, 2026-12-25).
    A DLT log has such a bar and legend for the ECU, the app and the type too, each under the name of its column (user,
    2026-12-26). Of many values the six most frequent are shown by name, the most frequent first, the others are one item, Rest, the last (a seventh alone is shown by name, it takes the place of Rest): hidden, it
    leaves only the values shown by name, a value that comes later is hidden too. No value is an item always, with a count of zero too, right before
    Rest. The places are given by frequency once the log is counted whole, and stay from then on, whatever the counts: a new value stands
    at the end, before No value and Rest, or takes the place of the one it pushed out (user, 2026-12-26). A long name is cut in its middle, whole in
    its tooltip. A value of the filter whose records can't be told from those of Rest (too many different values) has a question
    mark in place of the count, why in its tooltip, and is not grey: grey means no records (user, 2026-12-26). One Apply and one Cancel for all the bars: right of the first one, they
    stay in place while the page is scrolled, seen with every checkbox, and follow the end of the bar as the window is
    narrowed (user, 2026-12-26).
    An item with no records is chosen as any other: any log may grow, and one hidden beforehand hides the records that come
    (user, 2026-12-26).
    The pieces: the size (physical size with the record count next to it, of what is kept;
    for a stream whose earliest records its ring let go, "N earlier records removed" after it,
    muted, wrapped as one piece; "earlier records removed" with no count for a log opened anew
    over such a capture, which counts its records from 0), the format (a button
    with the list of the formats, rule 51; none for a log with no format, its file lost), and for a DLT
    log or a packet capture the FIBEX last: a menu button "FIBEX" (Load file..., Load folder...: the
    system dialogs pick files or folders, not both; Unload), then on a grey plate the path of the
    FIBEX with "file" or "folder" after it (or "None"; the remembered one muted while it is read or if
    it can't be), notes under the line: reading, or why it can't be read (the one before stays; in the
    color of an error), and what files of the folder taken were left out and why (one bad file doesn't fail a folder; the
    FIBEX works, so in the color of what is incomplete, and it stays beside a note of another read). No name
    (the tab shows it). The facts are one selectable text: one selection goes across their lines and
    pieces, none has a selection of its own (user, 2026-12-24); the bars and their legends are no part of it. The list of the files and
    the file selected look as the sections and a section of Settings, but both on the ground of the
    window, as every page of the panel: the list has a line on its right edge. A file of the list: its
    full name as the log gave it (cut in its middle: the end tells files apart), under it a smaller line (`.details`, rule 62) of its state by a mark of a shape and a color (receiving,
    complete, incomplete, failed; the state and how much came in its tooltip), its size and its type
    on a plate (the plate of the format of the log; no "·" between them), and
    Save... (an icon button, `export.svg`, its name in the tooltip) on the right while it is selected. The file selected on the right: no title (its name is in the list), one smaller line of what the list does not say: the size of a picture in pixels,
    how much of the file came (an incomplete one) and the date (no type, size or state in words: they are in its row),
    the links to its first and last message; what it holds takes the rest of the height.
    A click on the Summary or a file gives the list the keys (no frame of the focus: it overlapped the scroll bar and the frames of the neighbours): Down and Up select
    the next item and the one before at once (no rest, unlike the log table), the Summary then the files,
    the caption skipped, the file kept in view; at an end nothing moves. Only the arrows. When the part
    that hides holds the keys (a file gone), they go to the list.
44. **Filters in columns** (user, 2026-12-14). The Filters page is a row of columns. The
    leftmost holds New Filter and Load Filter, plain buttons one under the other, and under them the line
    of the levels hidden and one for each column with values hidden (rule 33); it stays in
    place. Then the filter sets in columns: a set's head (switch, name, buttons) starts a
    column and its rules follow under it, one in a row (switch, a circle of the rule's color with its kind in it (+, −, ⚡),
    name). The circle is outlined whatever its color (a white one is seen on the light theme);
    a rule without a color has a checkerboard in it. A rule row is not filled with the color
    and has no border. The buttons of a set and of a rule (edit, then remove)
    are right of the name, shown only while the mouse is on that row, at their place (no
    animation, nothing slides out); a row under the mouse is in the tabs' hover grey. No
    scrolling down: rules that don't fit the height go on in the next column to the right,
    and the columns follow the height of the panel both ways; the row of them scrolls
    sideways, its scroll bar over the rows. The head of a set stands over its columns, on a
    grey plate that tells it from the rules: the
    rules start on one line in every column, the columns that go on with a set too (they
    have no head of their own). The rows of a column are as wide as its widest one, a name
    whole, never cut (rule 11); a line from the heads to the bottom between two sets. A double-click on a set's name edits it in place (Enter
    or a click elsewhere applies, Escape cancels; an empty name or one of spaces is not
    applied, without a message), and a new set opens its name so, selected, once its first
    rule is added. A rule not applied has its name in red and a red triangle after it; why
    ("Not applied: error") is in the tooltip of its row, so it takes no width (user, 2026-12-17:
    in place of the line under the rule of 2026-12-15). The message of a command is a line under the
    columns. A set switched off fades. Only the switch toggles a set or a rule, not a click on the name:
    the double-click there edits (user, 2026-12-15). A switch toggled keeps the focus and the scroll.
74. **Cells of a tall row stay in view.** When the Payload makes a row taller than the text of
    the other cells, the text of every other column (the anchor, the Index, the columns of the
    format; their marks with it) stays aligned in the part of its cell on the screen while the
    row is cut by the top or the bottom of the rows, never out of its cell's paddings. The
    Payload does not move. That text is centered in the part of its cell on the screen (in the
    whole cell while the row is all seen), not at the top by the first line of the Payload:
    on purpose.
75. **Scroll bars of the log tables.** Both (down the rows and, with single-line rows, sideways)
    behave the same and lie over the edge of the rows, taking no room from them. Either can be
    turned off. A bar is not shown while there is nothing to scroll that way; otherwise it is
    shown at rest too, as a thin strip at the edge. The mouse over its hover area at the edge
    widens it to the thickness of that area and shows its track, semi-transparent, under the
    thumb (only then); the bar down the rows of a table that follows its end stays wide (rule 30).
    Its thumb is taken by the mouse and dragged anywhere, held outside the window too; a press on
    its track puts the thumb there at once. How it comes, goes and widens is made smooth last
    (the user, 2026-11-20).
51. **Open as: one choice everywhere.** A log can be opened in another format by hand where
    its format is told or its file is: the Format row of File Info (a button with the format's
    name and a small triangle, its list without a title, "Reopen as" in the button's tooltip), the context menu of its tab ("Reopen as",
    a submenu; none for a log with no format, its file lost) and the menu of a file of the
    recent list ("Open as", a submenu: the file is not open). One action in three places is on
    purpose: each is where the user is looking at that log or file. The list is the same in all
    three: "Detect automatically" first, then the formats by their own names, the one the log is
    open in bold (no check here), the one detection picks for the file marked
    "auto-detected" at the right, in the grey of a shortcut. Custom text is disabled where no
    columns are found in the lines of the log, a binary one too (user, 2026-12-21), and says
    why in its tooltip, not in the item (user, 2026-12-21); not where nothing is known of the log (no byte yet, a file of
    an archive not unpacked) and not where the log is open so. In the recent list it is for a file
    that is there and not open (an open one has its tab), and not for a file the system refused
    (no right, no disk: the format is not the matter), the item is disabled then. Picking opens
    the file anew in its tab (a file not open: in a new one), the filters stay (a rule of a
    column the new format lacks, or of the same id in a text log whose lines are written
    otherwise, is not applied), the anchors go (they number the messages of the
    old records), the choice is remembered for the file (rule 36). The FIBEX is the user's choice, no part of
    what the log tells: it stays unless another format is picked (user, 2026-12-23). A format that can't read the
    file leaves the log as it was, with a notice (rule 19) or, from the list, a note under the
    file.
52. **A failed open says what failed.** The note under a file of the recent list that did not
    open, or by its name above the list if it isn't there (rule 35), tells which: "Failed to open: <reason>" when the system refused (no file, no right),
    "Format not recognized" when no format knew the data, "Failed to open as <format>: <reason>"
    when the format the user picked did not read it (a remembered one that fails is detected
    again, so it is "Format not recognized" if nothing fits). The last two are where Open as
    helps (rule 51). The kind is kept with the note (until the file opens or "+"), never in the
    settings, and a failed try never replaces the format a file was last opened with.
53. **A link in a line of text is the text.** A "button" that reads as a link ("Configure..." of
    the MCP page, "Go to first message" of a file sent in the log) takes the font, the size, the line and
    the baseline of what is around it, and adds only its color and the underline on hover (no
    outline of the focus). It is
    a `<span class="text-link">` (`behavior: button`: the click, the focus, Enter and Space), not
    a `<button>` with its look taken off: what is left of a button's style (the height, the font
    of the control, the baseline) shows as a link that does not sit in its line.
60. **The last record of a text log is shown before its end comes, once only its message may still grow.** A line with no line
    break yet is shown as soon as its columns but the message are told for good (plain text at once), and grows in its row (the
    user, 2026-12-29). It waits for its line break where they are not: a format whose columns need the whole line (access log, CAN
    traces), a line not written as its format is, custom text whose template can't tell. A file is never taken as finished, so
    what waits does for as long as the file does not grow; so does a record of a binary format, shown once whole. The last record of a
    format whose record ends where the next begins (kmsg, custom text with stack traces) is shown at once by its whole
    lines, and the whole lines that come go on with it in its row: the filter and the search are asked of it again, so the row
    may come, or go (a rule of what a message must not have), while the table keeps its place and the other rows picked (the
    user, 2026-12-29: the last message of a program that crashed is often the one looked for). When the row that goes is the
    current one, the row nearest to it takes its place: the keys go on from there and never jump over the log. If it was the only
    one picked, the main table picks that nearest row; the search table picks none, or the two would have different
    records picked (the user, 2026-12-29). A stream that ended shows what it has.
55. **A log read another way keeps its search.** When a log opens anew by itself because its first
    bytes, or the lines that came since, told another format (a stream, a log empty or short when opened), the query it was searched by
    runs again on the new rows; the user did nothing and loses nothing. The reopens the user asks
    for or a rotation makes (Retry, Reopen as, a file truncated) start with no search, as before.
56. **The tab of a stream shows its state by a mark before its name.** A shape and a color:
    a green triangle (play) while bytes come, kept a while after the last ones so that a stream
    sending in bursts doesn't flicker; a green dot when connected (a port open) and nothing
    comes; a yellow dot while the connection (the port) is tried again; a grey square (stop)
    when the stream has ended, what came kept; a red square when what comes can't be kept or
    seen (its spool can't be written, its source can't be read, a pass over what came failed). Its `title` says the state only
    (no address, no counts); a held tab shows no title. A tab of a file has no mark.
57. **A stream is named by its kind, then where it comes from**, the kind as the stream dialog
    names it and not translated: `TCP host:port`, `UDP :port`, `UART ttyUSB0 @ 9600`. So tabs of
    two kinds on one port differ, and every name has the same form. Its menus say what it has:
    Copy Address and Copy Name, not Copy Path and Copy File Name (a stream has no file); the
    head of its File Info page shows its address where a file has its path. Its failures say the stream too ("The stream is no
    longer available"); an empty one whose bytes can't be kept says so and what to do.
59. **The kinds of streams go in one order: UART, TCP, UDP**, wherever they are listed (the
    buttons of the stream dialog, the hint of the start screen): TCP and UDP side by side, as
    the related ones.
62. **Text sizes in points, by meaning.** A size of text is in points, not in em: em is for a
    space or a size that follows the text around it (a key in a line of a title). Every
    size is a variable of `style.css`, one of a short list: the name of the app (About), a
    title (subheadings too: of the MCP page, of the bars of File Info), the body (the text, the controls, the menus),
    small, tiny. Two hard requirements of the user: the list stays short, so that sizes and
    their variety don't spread, and it is not changed at random: no size of its own for one case,
    no step added or value moved in passing, only on purpose, as a change of the scale. The
    sizes themselves are picked by eye. The text smaller than the body's
    takes its variable mostly through a shared class of what the text is: `.hint` (what a
    setting or a field does, an empty state), `.error-note` (what is wrong, under a field or a
    rule), `.details` (the size, format, date, folder of a file), `.flag-mark` (the `.*` and `Aa`
    of a chip). Related elements share the class, never a copied number. A note that stands in
    the place of content (a binary file, a status view) is in the body's size,
    not a hint.
64. **A page shows its settings, Settings edits them.** Settings of a feature that are set once
    and rarely changed (the MCP server's port, agent pool) are edited only in their
    section of the Settings dialog. The feature's page (in the bottom panel, on the start screen) shows a short
    summary of them ("running · low priority …") followed in its line by a link
    "Configure..." (rule 53, not a button: user, 2026-12-14) opening Settings at that section,
    and why the feature isn't working (server off, port busy) with the same link; what is live (investigations, findings, calls, a permission asked for
    in the middle of work) stays on the page.
65. **Few choices are all on the screen.** When the choices are few and known to stay few (two
    to four), show them all at once, each one click away, not in a drop-down list, which hides
    them and takes two clicks. In this radio buttons and a segmented control are the same thing:
    either will do (user, 2026-12-23). Radio buttons (threads, priority) stand in one row, far
    enough apart that a circle doesn't read as part of the label before it. A segmented control
    (`.segmented`, style.css: the clients of MCP, the order of the date, the kind of a rule, the
    values of an enum column of the rule editor) is a row of buttons joined into one group, the
    checked one in the primary color (user, 2026-12-17: the mockup's segment raised on a grey
    ground read worse than the primary color). The two views of the start screen (rule 24a) are
    pills apart, not joined (`.segmented.apart`).
    A segment of the kind shows its sign before its text (+, −, ⚡, as on the Filters page; user,
    2026-12-17). Checkboxes stay Sciter's own, black in the dark theme too (user, 2026-12-17); those of the legends of File Info, each of the color of its segment, are the exception (rule 43, user, 2026-12-25). A drop-down stays for long or growing lists (languages, formats).
66. **A control says what it does: a verb.** The text of a button, of a switch, of a menu item
    is the action it takes ("Turn On", "Copy", "Load Filter"), not a state or a noun. A switch
    says what clicking it does now: "Turn Off" while on, "Turn On" while off; its look (the
    knob, the color) shows the state.
67. **Sharing with AI decides what it is told, not what it may keep.** Sharing the state of
    the app governs what the model learns of the user's state: which tabs are open, their
    filters, search, anchors and selection. It is on from the start and the MCP Server page has
    no switch for it (user, 2026-12-14; whether to remove sharing or bring a switch back is in
    docs/backlog.md). A document the user and an AI session can safely share (a file, its
    index, its numbers) is shared either way: turning sharing off, closing a tab or reopening
    it in another format lets no log an AI session holds go (user, 2026-12-07).
68. **The calls of the MCP journal are read whole.** A call's arguments and the name of an investigation
    wrap onto as many lines as they need, never cut by the layout (an exception to rule 10;
    the text of the arguments is the backend's short one, long values and
    a long line cut); the time, the tool and how the call ended stay on its first line. The
    code a call ran (the script of run_script) is shown under its row, with the lines and
    indents the model wrote, not folded, past the journal's limit cut with "…". Each
    call with its code is on a card of its own, so the calls are told apart (user, 2026-12-14):
    an edge, rounded corners, its row on a light grey ground, the code under it on the ground
    of the page past a line (user, 2026-12-17, as the mockup). A
    failed call's error is under its row, on lines of its own, wrapped, not cut by the layout: the
    journal keeps it with its lines, cut only past its limit, in the monospace font: the caret under
    the column it points at is set by spaces (user, 2026-12-17, as the mockup, in
    place of one line after the arguments of 2026-12-12). Right after its tool every call shows how it stands as a
    small plate of a word, an icon and a color on a pale ground of it: Running (a triangle, the
    accent), Done (a check, green), Failed (a cross, red), Cancelled (a grey square); what the
    plate doesn't say: how long a done call took stays after the arguments, a failed one's error
    is a line under the row (below) (user, 2026-12-17, as the mockup, in place of the icon alone of 2026-12-14).
76. **Choices go from the most convenient to the least.** Among options side by side (the AI
    clients of the MCP Server page), the one that works at once comes first and the one that
    asks most of the user comes last: the Universal block, pasted in a file by hand, after the
    clients that take one command (user, 2026-12-16).
72. **The arrow of a drop-down is inside its field.** A field with a list to drop (the search field
    and its history, an editable list) draws its arrow inside its own frame, on its ground, as a
    part of it: not a button beside it. The focus ring goes round the whole field, the arrow too,
    and the list drops as wide as the field (user, 2026-12-17).
77. **A switch of two menu items shows a check and turns the applied one off.** Sort by Time and
    Show in File Order: a check at the right of what is true of the log as shown, both for a log
    whose file order goes by time already; a checked item is disabled, drawn as any disabled item,
    check and all; no bold (user, 2026-12-16).
78. **The sort marks of the titles show the order of the log as shown.** The order of the file
    marks the Index, a sort by time the Time column; records that go by time already (the two checks
    of rule 77) mark both; a change asked or going on draws no mark on the column of the order to come,
    the rows shown keep theirs (user, 2026-12-17).

## Zoom of the Tables

81. **The text of the tables zooms as in a browser** (user, 2026-12-24). Cmd (Ctrl elsewhere) with
    plus, minus and zero, anywhere on the page of a document, and with the wheel over a log table
    (the fingers of a trackpad don't zoom); the menu has the three commands. It is a quick way to
    change the one size of Settings, for every file alike, not a size of a file; zero returns to 100%.
    While it changes, the size is told by a plate in the middle of the whole window that goes by
    itself, and at once when the page is left; the mouse goes through it. Without a document nothing zooms, and the commands of
    a document are disabled in the menu (Find, Go to Message, the bottom panel too).

## Files Dropped on the Window

82. **A file is opened by dropping it on the window** (user, 2026-12-26): anywhere in it, the start
    screen or over an open log, the same way as by Open File; of several, each in a tab of its own.
    While files are over the window, all of it says that a drop opens them, and nothing under it
    moves. What can't be opened so (a folder, a text) is not taken and shows nothing (a folder
    among files is left out without a word); nor is anything while a dialog is open. One drop takes the first 10 files at most; of more, a plate
    in the middle of the window (it looks as that of rule 19a) says at once how many of how many were
    taken (user, 2026-12-26). It stays while the tabs come and till a dialog over it is closed, the longer
    the more lines it has. Of several files the plate names those that failed, with the reasons (some
    by name, the rest by number). Once a file got a tab, only the plate tells of the failures: the New Tab isn't
    brought up and the recent files don't mark them (rule 35). An archive that fails is told later, by rule 35.
