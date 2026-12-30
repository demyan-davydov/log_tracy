# The Window and the Script

Rules for this code: `.ai/rules/script.md`, `.ai/rules/ui.md`, `.ai/rules/ux.md`. Sciter
behaviour: `.ai/knowledge/sciter.md`.

## How the Script Is Split

- What the window shows is the state machine `resources/window-state.js` (the documents, the
  New Tab, the view of the start screen, the failed file); `script.js` only renders it, keeps the documents and the panels,
  the placeholder and the settings.
- The services of Sciter (dialogs, clipboard, window frame, OS) are reached through
  `resources/platform.js` only, as the backend is through `resources/backend.js`; the other
  modules render the DOM.
- Logic worth a test goes into a module free of both, tested by `tests/js` (it imports its
  neighbours with `./`).

## Opening a Stream

- File → Open Stream... and the link of the start screen open `resources/stream-dialog.htm`
  (a modal like Settings): a serial port, TCP or UDP (a local port), in this order, each kind a button of
  `#kinds` and a group of fields shown by the attribute `kind` of `main`. What its fields give is
  decided by the pure `resources/stream-form.js` (`streamAddress`: spaces cut, the host in lower
  case, what is wrong in which field), which also starts it with the stream opened last (the first address of the
  recent list). The window closes with the address, opened by `openFile` as a path is.
- The serial port is a combo box (`<select editable>`): typed or pasted, or chosen of the ports
  found. A dialog calls no backend, so the script gives it the list as a parameter
  (`backend.serialPorts`), taken once at each opening; the only port found is filled in when
  the last stream wasn't a serial one (`startDevice`).
- The recent list takes the name, the line under it and whether it is a stream from the backend
  (`recentFilesJson`); a stream has no "Show in Folder".
- The tab of a stream has a mark of its state before its name (`ux.md` 56): the document tells a
  kind-free `StreamStatus` (`StreamStatusChanged`, `domain.document`), `DocumentUi` keeps a
  `StreamMark` (`ui/stream_indicator`: the `StreamIndicator` of it, only for a stream by
  `isStreamAddress` of its path; its first mark is told too, the tab of a document opened anew
  shows the one before; a tab given to a document open for long, `DocumentUi` joined, starts
  from the status it told last, `DocumentState.streamStatus`, as its views start from where it
  is: `MainViewJoined`, `SearchViewJoined`),
  `AppSession` gives it in `workspaceInfoJson` (`"stream"`, null for a file) and tells a change by
  `onStreamStatusChanged`; the pane keeps it (`DocumentPane.stream`), `TabStrip.setStatus` draws
  `.tab-stream` (`icons/stream-*.svg`, fills by `[indicator]` in `style.css`, colors
  `--stream-*` of the themes) with its title from `resources/stream-status.js`. Its receiving hold
  ends on the rounds of `onIdle`, as the polls of the documents.
- A stream with no record says why over its empty table: states of the main view
  (`ui/main_view_fsm`: `streamConnecting`, `streamWaiting`, `streamUnkept` for one whose bytes
  can't be kept, texts in `status-view.js`), told by
  the document (`domain.document.streamWaitOf`, `StreamWaitChanged`); the states with a cover of
  their own (a cancelled or failed filter, a lost source) stay on top. A stream had from a
  port (udp, serial: `byPort` of the views and of the mark, from `StreamAddress.byPort`) is
  worded by its port: "Opening the port..." while it can't be opened, "The port is open, no complete message yet" under the
  title of the wait. The texts of a lost source, a failed load and a refused anchor say the
  stream for a stream: the script knows it by the mark of the tab (`DocumentPane.stream`,
  `ViewTable.isStream`), a refused anchor by its answer (`stream`; `gone`: the message went
  with the earlier records). File Info tells what went by `documentInfo.firstRecord` and
  `openedTrimmed` (`file-info.js` `droppedText`).

## Document Panels

- Every open document has its own panel, `DocumentPane` (`resources/document-pane.js`): it
  puts the parts together and keeps what both tables share (columns, look, anchors, how each
  follows the other's selection), the bottom panel's pages (Search, Filters, File Info on the
  left; MCP Server, of the whole application, on the right) and the buttons of
  the lost file (Retry reopens the whole document, Close its tab).
  The MCP Server page has no content of its own: `McpPage` (`mcp-page.js`, what it shows
  decided by `mcp-page-model.js`) is one for the window, and `script.js` puts its element into
  the page of the panel shown (`DocumentPane.mcpSlot()`), into `#placeholder-mcp` of the start screen while none is shown (`mcpSlot`): the
  start screen and the New Tab have two views, the files and this page, chosen by the buttons `#start-views` under them
  (`startView` of `window-state.js`); a file opened over the page gets it in its bottom panel (`mcpFollows`), the last
  document closed over it leaves it on the start screen (docs/stories/mcp-start-screen.md);
  before a panel it has been in is destroyed (`McpPage.wasIn`), made anew in `#placeholder-mcp` (never removed) and put back into the panel
  shown, rendered once shown, its scroll put back then too (`McpPage.renew`, `scrollBack`: Sciter drops the handlers of an element when any element it was in is
  removed, `.ai/knowledge/sciter.md`); the item selected stays. `onMcpChanged` (the backend: the
  server, its investigations, their results or its journal changed) makes it ask `backend.mcpState()` again (with the logs held,
  each with the names of the investigations that hold it, and `investigations`: open and closing ones with their
  programs running, the names closed, the clients of the last hour, and `journal` and `results`, the revisions of the journal and of the results) and marks the tab of every panel (`markMcpTab`:
  the mark while the server runs). The page is built around the investigations (docs/stories/mcp-stateless.md, 5d):
  the clients at the end of the summary's line, after a bar; a list on the left (`listItems`: the findings, the investigations
  open and closing as created, the closed ones of this start of the server greyed, and those the server forgot of
  which a result is left (`itemState`), the latest first, a bin removing one
  from the page only till it is closed or gets a result later, `closedOrConcludedAt`; the calls outside investigations if any; the findings pinned at its top and the
  calls outside at its bottom, each with an icon at the left of its title (`icons/gem.svg`, `icons/bolt.svg`) and
  parted by a line, only the investigations scrolled in
  `.mcp-items-scroll`, while `.mcp-items` keeps the focus and the arrows; an open investigation's row has its
  "Close Investigation", a cross, `canClose` (a closed one's "Remove from the list", a bin); `backend.closeMcpInvestigation`: its programs stop and the model
  is told so), keyed by the name, so an investigation
  closed stays selected (`selectedAfter`: at the start the first open one, else the findings); on the right the item
  selected: of an investigation its head on a plate (goal, times and what its calls came to, `investigationCost`, its hint on that part alone, "Logs:" with the names of their files, the backend's `sourceDisplayName`),
  its result (`resultView`, `backend.mcpResults`, asked once their revision changed, `mcpState` "results"; the findings it names are looked for among
  all of them and are links, `.mcp-result-finding`, which scroll the page to the finding, `McpPage.showFinding`, each followed by the ranges of its records; a notice of a range is by the place pressed: its `place` goes with the jump, `McpPage.noticeElement`),
  findings and calls; all the findings, each with whose it is (`findingOwner`); the calls outside. A finding shows
  its number first (`findingNumber`, "5.": the id of the server, which the user names to the AI). Of the item
  selected four parts are `selectable` each on its own (the head, `.mcp-result`, `.mcp-findings`, `.mcp-calls`), not the whole
  item; the findings are a numbered list copied as selected text, with nothing pressed but the links of their
  ranges: a selectable element keeps the click, so a link is pressed and released in the sinking phase
  (`linkClicked`, a drag selects text instead). The arrows move the selection of the list, scrolled to it. The line
  under an investigation (`itemLine`) says the first that applies: closing, a program runs, till when a result of its task waits
(`waitingTasks`, one pass of the journal for the whole list), the outcome of its result (not one
of the past), else who called last or why it was closed. The page hears the press in the sinking phase (`^mousedown`, `^mouseup`); the wheel past the
  limit of either part is eaten by a handler on the element itself (`geometry.wheelAtLimit`). The findings (`backend.mcpFindings`, the file of each is looked at) and the
  journal of the server (`backend.mcpJournal`, of every client; a call that became a task of MCP says so, till when
  its result waits for the client, or that it was fetched or let go: `callText`) are asked again on a change only
  while the page is shown, the journal only once its revision changed,
  its size not 0: hidden, the start screen on its files, a page not selected or a collapsed panel, only `mcpState` is asked, and what
  it missed is asked and rendered once, by `sizechange` of its element: `HiddenUpdates`); the page is patched
  (`Element.patch`, the calls keyed by their ids and starts: the ids begin anew with a server restarted), not made
  anew, and keeps the scroll on the call read
  while the oldest go above it (`scrollAnchor`, `anchoredTop`). Under a call of run_script the code it ran, up to
  16 KB, colored by `code-marks.js` (`tokenMark` over Sciter's `Tokenizer`, `platform.js markTokens`) only within a
  screen of the view (`codeToColor`), each block once. Where a failed script failed is marked in its code: the engine tells the
  place (`CallEntry.errorPlace`, from the structured error of the answer), the page carries it as the attribute `error-place` of the block, and
  `McpPage.markError` marks the line and the character (`platform.js markRanges`, `::mark(error-line/error-char)`). The calls of an investigation have no name of their own (it is in the head
  of the item); the call that closed it in the color of a thing done, those after it
  (refused) grey but for the one that set its result ("concludes"), the calls of each time it was made apart, a line between them (`mcp-page-model.journalGroups` and its `marks`, by what the backend says each
  call did to its investigation: `investigationStep`). A finding leads where `ui/finding_jump.findingJump` says
  (`AppSession.mcpFindingsJson`, `goToMcpFinding`): the tab that still shows the reading its numbers are of (the document
  and its generation), though the file grew since; else the tab of its file read in its format, else
  the file opened in that format, else nowhere and why (another format, the file changed or
  gone: grey, a notice on a click; gone: with its tab open too). A finding of a stream leads only to the tab of its document
  in the same generation (`streamJump`), never to a new connection; grey too once the ring cut
  all its records; with some left only those are shown (`recordsLeft`). Each range is one link (`recordLinks`, rule 71) whose
  jump selects the range: `record`..`last` (`goToMcpFinding` gives the document alone). A jump waits in `script.js` (`pendingJump`) until its
  first record is in the main view and, of a range, its last too or the view is ready (`findingJumpStep` of `mcp-page-model.js`:
  else the range would be cut where the load or the filter is; a record a sorted log doesn't show yet waits too,
  `unshown` of `backend.viewCounts`), dropped when another
  panel is shown; then `DocumentPane.goToMessage(record, last)` (the keys to the table; the jump remembered by its first), a notice if the
  first record is filtered out (the nearest row) or not in the log. `MainViewTable.goToMessage` selects the rows of the records of
  the range the table shows (`LogTableView.pickRecords`: `LogTable.pickRecords`, `DocumentRows.rowRunsOf`,
  `DocumentView.positionRunsOf`), quietly by `Table.pickRanges` (`RowPicks.assign`: the first row current, the last the anchor): one
  piece in the order of the file, several when the records are sorted by time apart; the table goes to the topmost of them (a virtual
  one picks nothing: one row is gone to then, as `showRow`). The state of the app is shared with the AI clients from the start: the page has no switch
  (`backend.setMcpSharing` is left, unused; never saved; docs/backlog.md); the records selected are asked of the
  log tables in D (`LogTables.pickedIn`) when an AI client reads the tabs: intervals of records, a row's record
  found without reading it (`DocumentView.recordAt`), the end of a run of rows by steps 1, 2, 4… then halves
  (`pickedRecordsOf`; sorted by time, the records don't rise with the rows: `DocumentView.recordRunsOf` tells the runs, sorted
  and joined then), of the table the user chose a row in last (`LogTables.chosen`), else of both joined
  (`selectedRecords`); so many intervals at most (`AppSession.sharedSelection`, `McpSelection.hasMore`): only
  the rows of those are walked. The data of the page and of the MCP section of Settings are written as JSON by `ui/mcp_json` (its shapes
  are told there; the page gets no token), the answer of a jump to a finding by `AppSession.goToMcpFinding`. `McpSelection` (`ui/mcp_control`) is the window's own copy of the core's
  `SharedSelection`, turned into it by `ui/mcp_window` as `McpTab` into `SharedTab`.
  Its parts: the filters, `FilterPanel` (`filter-panel.js`, the sets and their rules one list wrapped into columns on the Filters page,
  `.filter-page`; the tab's mark: `active` of `DocumentFilters.toJson`, decided by the
  backend with the predicates the view and the rows use),
  the search bar, `SearchBar` (`search-bar.js`, on `.search-bar`; the tab's mark:
  `searchActive` of `pane-commands.js`, a query run, whatever it found), and its two tables,
  `MainViewTable` and `SearchViewTable` (`view-table.js`): each a `ViewTable`, a table with
  the view of its machine, the status views covering it, the progress under it (its Cancel
  too) and the focus the covers take (`update()` over `tableStep`: the table when the view
  has content, its `dataVersion`; the progress under it when it can be cancelled). What only one of them has
  stays in its subclass (the lost file and Go to Message of the main one, the empty view
  before a search); what ties the two (the found rows of the main table, following a
  selection) stays in the panel. A part binds the events of its own element and asks the
  panel through a `host` of callbacks; the skeleton of the whole panel, the elements of the
  parts too, is built by `renderPane` of `document-pane.js`. A new piece of the panel is a
  part of its own, not more members of `DocumentPane`; its decisions that can be tested go
  into a pure module (`pane-commands.js`, `pane-state.js`). `status-view.js` is not a part:
  the texts of the statuses (`covers`: of a status view; `progress`: of the strip under a
  table) and their filling; the tables bind the Cancel of the strip, the panel the
  buttons of the lost file (Retry, Close). Only the panel of the active tab is shown, the others
  are `display: none` and keep their rows, scroll, selection and draft as they are; a hidden
  panel renders what changed when it is shown. A tab whose format changes to one of other
  records shows another document (`backend.reopenAs` answers its `docId`): the panel is not made
  anew but moves to it (`DocumentPane.retarget`: the id in the panel and its parts, which read
  `this.docId` at each event, never keep it in a closure bound once (a modal dialog may: no tab
  moves under it); the two log tables made anew, as D binds each by its element to its document,
  `ViewTable.retarget`, the keys given to the new one if the old had them; the history of Go to
  Message goes; `host.moved` moves it in `panes` of `script.js` and updates the MCP Server page),
  then `reopened()` and `refreshTabs()`, which finds it in place; its page and layout stay.
- The tab strip (rendering, pressing, dragging, tooltips) is `resources/tabs.js`; what a tab
  does is decided by `script.js`. The tabs share the room of the window down to stubs, then `#tabs-container` scrolls
  sideways with no scrollbar, by the wheel and to the active tab (`TabStrip.bringActiveIn`, `geometry.scrollToShow`:
  when it changed, and called by `script.js` when a file or the New Tab active already is opened again),
  at the end of a press, not under it; not at all while a tab is dragged, which stays in what is seen (`clampShift`).
  The "+" beside it stays.
- The focus a panel asks for when shown goes through its host (`host.focus(take)`): given at
  once, or, when a press on a tab showed it, when the press ends (`resources/press-focus.js`,
  `TabStrip` host `released()`; a press lost outside the window is dropped by the next one
  without it, or ended by a key). The placeholder asks the same way. A press on the active tab asks again (`DocumentPane.takeKeys()`). The strip
  itself is focusable and holds the focus during the press (`.ai/knowledge/sciter.md`,
  Events). A panel remembers its focus by `focus`/`focusin`, not in `hide()`: the press has moved it to
  the strip by then.
- The calls of a document's views, filters and search take its id first
  (`backend.columns(docId)`, ...); only the menu and Settings use the active document. The row of
  a message in a table is the table's (`LogTableView.rowOf`): the rows of a stream's table move
  when the head of its log goes, so the script keeps messages, never rows.
- The panel has one splitter, between the main table and the bottom panel (no side panel
  since the filters moved to the Filters page). Its size follows from the panel shown before
  and is written with the rest of `getAppState()` (`AppSettings.searchPanelHeight`; the
  mapping is `resources/panel-sizes.js`), not on each move of the splitter, and the first panel
  starts with it.
- The bottom panel collapses to the strip of its tabs and expands to the height it had
  (`DocumentPane.setBottomPanelCollapsed`: the button left of its tabs, View → Hide/Show Bottom
  Panel, a click on the active tab collapses it; a click on a tab or Find expands it). What a collapse or an expansion does is decided by
  `collapseStep`, `activeTabOf` and `tabClickCollapses` of `panel-sizes.js` (tested): the rows of the frameset, the height
  remembered, the order (the pages are shown before the row gets its height back: a tall panel
  without them puts the strip at its top), no tab active while collapsed. Collapsed, the panel has
  the class `collapsed`: its row is 0, the CSS keeps the strip's height and hides the splitter; the
  pages, all in `.bottom-pages`, are hidden by the display of that container, set on it by the script
  as a page's own is (a class on the pane that hid them by the CSS now and then left the panel laid
  out without them once expanded, until a click); whether a page is shown is `DocumentPane.pageHidden`.
  The search table is out of the column host while its page isn't shown, collapsed or another page
  selected (`DocumentPane.hostSearchTable`, by `selectBottomPage` and the collapse): not seen, it
  would set the room of the columns of the main one (a pane opened on the Filters page or collapsed
  showed its main table empty, its rows blown up). `LogTableView.detach`/`attach` write the attribute `detached` on the
  element and call the table (`logTableCall(id, "detach")`, `TableControl.detach`/`attach`:
  `Table.detach`/`attach`); a table attached later reads the attribute (`detachedOf`), as the call
  reached no table then. The state goes with the splitter from panel to panel (`splitters.collapsed`,
  `DocumentPane.sizesNow`) and is saved with it (`savedSizesOf`, `panelSizesOf`: a collapsed panel needs
  no measure, so a minimized window saves it too; `AppSettings.bottomPanelCollapsed`;
  `searchPanelHeight` is then the height it expands to). The script tells the backend
  (`backend.setBottomPanelShown`), whose menu labels the command by it; the menu of Windows and
  Linux is drawn again once the event is done.
- The log table is the native behavior `log-table` (`ui/log_table_behavior`, over `ptable`): the panel puts one in a slot for each view
  (`LogTableView` in `resources/log-table-view.js`, which writes on the element what it shows, `doc`, `search` and `table`, the number the script talks to it by,
  `logTableCall(tableId, method, ...)`, `ui/table_script`). It hears the views of its document itself (a new content version starts at the top,
  rows added to the same one are appended, a table at its end follows it, rule 30), so the script tells it nothing of a reload or a growth.
  What the script does with the views is `resources/pane-state.js` (`tableStep`: which status or table a view shows, the progress under it) and
  `resources/pane-commands.js` (the flows of its search and rule commands).
- The row the user selects in one table is shown in the other (rule 28): D tells the row chosen (`logTableRowChosen`, with `delayed` for a drag and
  the keys), `SelectionFollower` (`row-selection.js`) waits where it must, `jumpStep` decides where to scroll, `scrollTo` and the quiet
  `pickRow` do it (`ViewTable.showMessage`). Go to Message is `MainViewTable.goToMessage`.
- A document opened anew in its tab (Retry, a file truncated or of a format its first bytes or
  more lines tell: the backend's `onDocumentReopened`) resets the tab by `DocumentPane.reopened()`, the history of Go to Message too; told that the log is the same, read another way (its bytes told the format), it runs the search again (`SearchBar.rerun`). The progress and Cancel of a filter or a search filling a table
  are in the strip under it (`.view-progress`, `showProgress` of `status-view.js`).

## Table Columns

- The columns of the log table come from the format's `ColumnInfo` schema as the user's layout of that format arranges it
  (`log_core/column_layout`, `AppSettings.columnLayouts` by `layoutKey`, edited in the Table section of Settings, `ui/columns_json`): the
  table makes them in `ui/log_table/document_model` (`DocumentColumns`) and hears when they change. The value of each column, by its
  kind, is read by `log_core/column_values` (`ui/row_cells`).
- Index (not a format column) stays first and Payload last; the others can be moved and hidden. A layout is one per format id, for all
  its variants; where each log tells its columns (`FormatInfo.columnsByLog`, custom text) one for each set of them: the key has the columns too
  (`layoutKey`), and the Settings show those of the active document (`CurrentFormat`) with the values of its first record (`ui/column_samples`).
- Without a layout of the user a column is shown as its `ColumnInfo.shownByDefault` says (`defaultLayout`); so is a column a layout
  doesn't know. A layout equal to that default is dropped on saving (`withColumnLayouts`, by the defaults the dialog gives back), so the default must count the flag.
- Dragging to reorder (tabs, columns in Settings) shares `resources/drag-strip.js` (the elements: shifts, classes, marker) over
  `resources/drag-order.js` (the math).
- How a column looks (its width, its ink) is the column's style in the table (`ptable_text/columnstyle`, the look `ui/log_table/log_look`
  from the CSS variables of the theme, `resources/log-table-look.js`), not the format.

## Table Rows

- A row is read from the document when the table draws it (`DocumentRows`: the message, the marks of found, anchored, its level and the id of its colored rule), cell by cell by the columns; nothing of it is kept for the next frame.
  - Found: the current search found the record (`DocumentItem.found`; an anchor the search doesn't match is listed in the results but not
    found); its background is `--bg-row-found` (rule 27 of `.ai/rules/ux.md`), its matches are in the chips' own colors (`.ai/knowledge/filters.md`, Search).
  - The rule id: see `.ai/knowledge/filters.md`.
  - A time cell shows the time by the kind of the record, not of the column. Hex cells are formatted by the backend.
  - The level colors the cells of columns with `ColumnInfo.byLevel` (an HTTP status shown as it is).
  - A record of a file sent in the log (FLST, FLDA, FLFI, FLER) shows in the Payload the glyph of a file and a label (`transferLabel`
    of `ui/row_cells`: the marker of the record first: `FLST name, 113.9MB, <its date>`, `FLDA 3 / 116681, 1024B` (the unit next to the number), `FLFI end`, `FLER error -400`; not translated), not its text: the label is the
    cell's shown text (`Column.shownText`), the glyph is drawn by `PayloadColumn` in the band its `textInsets` leave, selected and
    copied never. A part of the label copies as the label; the cell selected whole on Cmd+C, its row, the cell from the menu copy the
    record's text, as a time cell gives its date. No search highlight inside it (no fragments asked). Glyphs: U+1F5CE for a file,
    U+1F5CB for a packet (a trial).
- The records shown in another order (a sort by time, `OrderReplaced`): the machine of each view shows a new version marked by its
  `reordering` (`ui/reordering`: `Reorder.sameRows`, or `tailMerged` of records merged into a sorted log as it grew, with the first
  position replaced; `ReadyView`/`SearchResultsView`, each view of that version: `reorderedVersion` of the context; `@ForTablesOnly` of
  `ui/view_state_json`: not in the JSON of the script), carried by `ViewVersion`;
  several shown before the tables are told (a modal dialog lets only the events through) are told as one (`UntoldView`,
  `ViewVersion.steps`);
  `ViewChangeTracker` tells `ModelChange.Kind.reordered` only for a version reordered from the one heard, of as many rows or more from the same
  first (more: records that waited for a batch come with the order of the file; `tailMerged` is told as `ModelChange.Kind.tailReplaced` with `first` the first row replaced:
  `RowChanges.tailReplaced` keeps the window where it was, a scroll under way goes on, and all that is picked if none of it is at
  that row or below, else the current row alone; a table that captures the mouse, a press or a drag, holds the merges of
  its document till it lets go, and they wait anew after it: `LogTable.captured` (`PressHold`) → `AppSession.tableHolds`,
  `tableLetsGo` → `Document.holdMerges`, `releaseMerges`; the press lets go of the document it held, and
  asks nothing if it is gone meanwhile: destroyed by a tab closed or a document opened anew in its place), else `everything` (a filter that waited for the sort, in the same round). The table (`RowChanges.reordered`) keeps the current row
  by its id (`RowData.id`, read by `PickPorts.moved` whenever it moves), alone, not shown and not told the host (it would take it
  for a pick of the user's: the other table would follow), and puts the row the user saw first
  (`firstSeenAnchor`: seen whole, else its top seen, else the first) where it stood; following the end goes on. The rest of the
  selection is let go (docs/backlog.md).
- A table made on a view that is there starts from the version it shows (`AppSession.viewVersion`, `ViewChangeTracker.begin`) and hears
  only what comes after. A document opened anew in its place has versions of its own: `ViewListener.replaced` makes its tables take
  the next view for another list.
- Text is selected across cells and rows by the table (`ptable`), not by Sciter: a plain drag selects text, a plain click selects the row,
  Shift/Cmd work on rows (rule 29). Positions are (row, cell, caret).
- Drawing a row is hot: see `.ai/rules/ui.md`; the table keeps no content of a row from one frame to the next.
- The mouse of a table is one unit, `ptable/tablepointer` (`TablePointer`): where the mouse was last seen, the dispatcher of what it
  did to the titles and the cells (`ptable/pointerdispatch`, `PointerDispatch`), whether a clickable cell holds the press, what the host is
  still to hear. The table hit-tests (`Table.targetAt`, the one hit test of the titles and the cells: `clickableCellAt` is it and a column's
  `ColumnDef.clickable`, `Table.hitTest` of the menus builds on it), decides who owns a press and whether it became a drag (`TableSelection`), and feeds it: a move from
  `Table.hoverAt` and from the paint (the rows moved under a still mouse: the thing under the point kept), a press, a release, a cancel;
  it answers when the host takes or lets go of the mouse (`Capture`): any press holds it until the release or a cancel. A reset of the
  rows (`Table.forgetPicks`) cancels the press and leaves the mouse over nothing until the next paint asks again. The dispatcher's
  listeners either hold (a leave at the press, nothing until the release, then the thing under the mouse again) or track
  (`ListenerWants.track`); one listener's wants change nothing of what the others hear. The host holds: `TableEvents.pointer`, told
  after the input that made it (a move, a press, a release, a cancel, a reset of the rows) or the paint; an enter and the leave of the
  same thing not yet told cancel out; a press on nothing holds the mouse but is told nothing of; it hears the enters and leaves only
  of the kinds it asks for (`Table.hostHearsOver` with `OverKinds`: titles, cells; the script's
  `LogTableView.onPointer(handler, { over: ["header"] })` writes the attribute `hears` on the table's element, which a table attaching
  later reads (`hearsOf`), and calls `hearOver`: the cells' come at every frame of a scroll under the mouse).
  `ui/log_table_behavior` sends `logTableEvent` (`ui/table_messages`: `readsOf` says what is read for it, `pointerJson`) and the script
  hands it to the handlers of the view (`pointer-handlers.js`: who hears, the union of the kinds asked); the anchor's click is one of them (`isAnchorClick`). A release of another button alone ends no
  press (`endsPress`). The table's own work with the mouse (selecting text and rows, the drag past the rows, double and triple clicks by
  `selectAt`) is not a listener: it is the table's, and goes on whatever a handler does. The scroll bars of `ScrolledTable` take their
  presses before the table: those are no presses of the dispatcher; whether the table is pressed is `Table.pressed` (no bar widens under it). A new thing (a mark, a part of a cell) is a new `TargetKind` and
  `Table.targetAt`/`targetRect` of it (`targetRect`: the part seen, not under a pinned column); a drag of a thing (a column by its title) would be a listener of the table's own that tracks.
- A note at the right of the header (`LogTableView.setHeaderNote(text)`, `""` for none): one line in a font of its own
  (`LogFont.headerNote`, `--text-table-header-note`) in the title's cell of the column whose seen part ends rightmost (a wide Payload scrolled
  sideways too), at the right of that part with the right padding of the header, shown only while all of it fits past the title and the
  head of a group stuck over it (drawn after the heads). It takes no room of a column; a change measures the note alone and paints the header again
  (`Table.setHeaderNote`). The header is as high as the note's font needs from the start. The element keeps the note (`header-note`)
  for a table attached later. The panel of a document writes the numbers there (`view-counts.js` over `backend.viewCounts`, on
  every change of a view): the total, or what the filter shows of it and the percent; found (or anchored) of the main table's rows and the percent.
- Sort marks on the titles (`LogTable.showOrder(OrderShown)`): any number of columns, all drawn
  alike: a corner, a right triangle (`Canvas.fillPolygon`) in the top right corner of the part of the title seen, inside the header,
  so the title is no wider; nothing while a sort goes on (`SortMark.sorting`, user, 2026-12-17) (`--bg-table-header-sort`,
  `LogPalette.headerSortMark`). The marks are the `LogTable`'s, by the ids of the columns: the columns ask them (`TextColumn.sortMarkOf`,
  given through `LogColumnLook`), so columns made anew show them. They are drawn over the titles (`TableColumn.drawOverTitle`) over all
  but the shadows of the pinned strips: the date's plate over the Time title, the rows; a change repaints the header (`Table.updateHeader`). They show the order the views of the document show
  (`ui/log_table/order_marks`, `orderMarksOf`): the order of the file marks the Index, by time the column a sort by time goes by
  (`Document.timeSortColumnId`, the first Time column of the format), records that go by time already both
  (`OrderUnavailable.alreadyByTime`, the one fact the menu's checks and the File Info read too); a change asked marks the column of
  the order to come `sorting` from the moment it is asked, waiting too (nothing is drawn for it), while the rows keep theirs. Each `LogTable`, the main and the
  search table alike, hears it itself (`ViewListener.orderChanged`, its own subscription) and starts from
  `AppSession.lastOrderShown`; a tell replaces the whole set (no mark left on a column of another format). The session reads
  `Document.orderState` once in a round whose `DocumentUi.orderChanged` was set (a document opened in its tab, then
  `OrderStateChanged` alone: the document says so itself, no other event is guessed from) and tells it after the views of the
  round (`takeScriptCalls`), so a reorder comes after the rows. `OrderShown.changing` is all it tells of a change under way.

## Zoom of the Tables

- There is one size, the font size of the Settings (`tableFontSize` of `script.js`, saved with the state of the
  script): the zoom is a quick way to change it, so every document follows.
- The input is all in `script.js` (`setupZoomInput`, `zoomTables`): the keys the menu doesn't run
  itself, the wheel on the document, before the table scrolls by it, only over a log table
  (`wheelZooms`; the fingers of a trackpad don't zoom). The steps and what a key asks are `zoom.js` (pure), the plate
  `showZoomPlate` of `notice-plate.js`: the mouse goes through it (`hit-margin`, `.ai/knowledge/sciter.md`). The native menu of
  macOS sends its commands while a dialog is open too, and they zoom: left so (`docs/backlog.md`).
- The size is written once it settles: when the plate goes, the script says the settings changed
  (`backend.settingsChanged`), if the size did (`deferredZoomSave`), so a turning wheel writes no file.
- What is shown changes in one place, `setShownPane` of `script.js`: the plates said of the page go
  (`hidePagePlates`), that of the window stays. The menu enables
  its commands of a document or not by `tellDocumentShown`, at the end of `showDocument`, once what
  is shown is settled.

## Menu

- A command of the document on the screen is disabled while there is none (`MenuState.documentShown`,
  told by `AppSession.setDocumentShown`; `appMenu` lists those commands): `MenuItem.disabled`, which the
  drawn menu greys and gives no key, and the native one answers in `validateMenuItem:`.
- The main menu is described once in the Sciter-free `ui/app_menu` (`appMenu`; commands reach
  the script as `onMenuCommand(id)` on every platform). `ui/main_menu_loader` builds the native
  macOS menu from it; on Windows and Linux the script gets it as JSON (`windowMenuJson`,
  `backend.menu()`: what the items are, not how they look, and `platform`, the interface of
  which platform) and draws it (`resources/main-menu.js`, `showMainMenu`): one flat list behind
  a round button at the right of the tabs, as GNOME's main menu; the two differ only in the
  way out (Exit Alt+F4, Quit Ctrl+Q). No mnemonics anywhere. On every platform the script takes
  the texts of shortcuts in hints from it (`resources/menu-shortcuts.js`).
- `initApp` sets the media variable `ui-platform` (`mac` | `windows` | `linux`) to that
  `platform`, once: styles of one platform's interface go under `@media ui-platform == "..."`
  (not Sciter's `platform`, which a try on macOS doesn't change). Only in the main window
  (`main.htm`): the dialogs are windows of their own and nobody sets it there. `main-menu.css`
  shows the button by it; the look of every menu (GNOME's, the context menus and the open lists
  of a `<select>` too) is the same on every platform.
- About (`MenuCommand.about`) opens `resources/about-dialog.htm`, one window on every platform:
  first in the application menu of macOS, where `ui/main_menu_loader` takes the About item of
  the system out; after Settings in the list of the button. The version it shows is the file
  `VERSION` built in (`ui/app_version`, `backend.appVersion`). It names Sciter and PCRE2 as their
  licenses ask; the full licenses of the libraries are `THIRD-PARTY-NOTICES.txt`, which `dist`
  puts into every distribution (`noticesFile` of `scripts/build.mjs`). "Check for Updates" there,
  only when pressed (never at start), asks GitHub's API for the latest release
  (`platform.fetchJson`, Sciter's `fetch`) and shows right of the button what
  `resources/update-check.js` makes of it: the latest is installed, a newer one with a link to the
  page of its tag (made of the tag, not of the answer's URL), or a failure.
- A label that follows the state of the window is given by `MenuState` (`appMenu(platform, tr,
  state)`, kept by `AppSession`): the native item is retitled (`refreshAppMenu`), the list of the
  button drawn again from `backend.menu()`.
- `UI_PLATFORM=windows|linux` shows the interface of that platform on macOS too, to try it: the
  menu and the styles of `ui-platform`, not the OS (Cmd or Ctrl, the native menu stay).

## If You Need X, Start Here (resources/)

- The window, its documents, the start screen: `script.js`, `window-state.js`, `new-tab.js`
  (`failureNote`: the note under a file that failed to open, by its kind; `unlistedFailure`: that of a file not in the
  recent list, shown above it)
- Opening a log in a format picked by hand ("Open as"; the backend: `openFileAs`, `reopenAs`,
  `formats`, and `ui/detected_formats` for the mark "auto-detected"): `open-as.js` (the list, Sciter-free),
  `open-as-menu.js` (its items as markup), used by the Format row of File Info
  (`document-pane.js`), the menu of a tab and the menu of a recent file (`script.js`,
  `recent-file-menu.js`: when the item is on)
- Tabs: `tabs.js`, `drag-strip.js`, `drag-order.js`
- Sorting a log by time (the backend: `startTimeSort`, `showFileOrder`, `cancelOrderChange`, `orderState`, the event
  `onOrderChangeEnded`): the two items of the menu of a tab (`script.js` `orderMenuElements`; a check at the right of the one shown;
  hidden for a log that never can be sorted (a stream, no Time column) or is lost, off with their reason in a tooltip while it
  can't yet), the decisions in `time-sort.js` (Sciter-free: the items, whether a change is under way, the text and
  share of its strip, `OrderWatch`, the notice of its end). A change still under way after `orderStripDelay` shows its
  strip under the main table (`.order-progress`, `DocumentPane.showOrderChange`; one watch for a document, polling
  `orderState` every `orderPollPeriod` till it ends, null once the tab or the window closes; Cancel cancels it; no
  share known: no bar, the text only); the strips under a table go in the order they began (`status-view.js`
  `stackStrip`, rule 21a). The window stays live: a filter, a search or a format asked meanwhile waits for the sort
  (only its own cancel or the closing stops it); a filter and a search are told waiting (`OperationWaits`): their
  strip says "Filtering: waiting" / "Searching: waiting" with no bar (`nobar`: Cancel stays at the right), under the
  sort's, which goes above a strip that waits (`waiting`); the sort's says "Sorting by time: waiting" while it waits
  ("Showing in file order: waiting" for the way back to the order of the file), whatever it waits for (the pass of
  the load building the time summary of its last part too); a text too long for a `nobar` strip is cut with an ellipsis (`tab-content.css`);
  the strips are drawn over the status view of the table (`.view-progress` `z-index`); a Cancel of a filter that
  waits leaves the table as it was, the filter sets put back whole to it (`DocumentFilters.restoreShown`: boxes, rules,
  sets; their names and files as they are now), nothing filtered anew (sets changed back so drop it too), a search
  asked with it still waits; a Cancel of a search that waits keeps the search before, its results and its query in
  the bar in its colors (`cancelSearchView` gives its chips, `pane-commands.js` `keptSearch`), no status, or the status of one stopped before
  with its query to run again (`Document.stoppedSearch`); the items of the order are off while a change runs or
  waits, the strip's text as their tooltip, and both off for records that go by time already (`unavailable`
  "alreadyByTime": the time summary tells it, both items checked, the text of the `inOrder` notice as their
  tooltip; a checked item is off (`checked` of `orderMenuItems`, `.menu-check` of `main-menu.css`); a "Sort by Time" from a menu opened before that ends `inOrder` at once, with the notice); a format waits
  untold; one that could not be done, or a sort that found the records in order (`inOrder`: "The records are already
  in time order.", the table in the order of the file), is
  told by a notice under its tab (`showNotice` at "under", the tab by `TabStrip.tabOf`). How the tables keep their place: the log table, below.
- Opening an archive (`script.js` `opened`, `onArchiveListed`, the decisions in `archive-open.js`:
  one window of progress per archive, its files opened as it was, one at once, of more a choice):
  the window of progress of a long listing `archive-progress.htm` (shown after
  `listingDialogDelay`, never over another dialog: it waits till that one is closed; asks `backend.archiveListing` itself by a timer, closes itself), the files
  to choose `archive-dialog.htm` over `archive-tree.js` (the tree that doesn't fold, the files
  chosen in its order: the last one's tab is shown)
- One document's panel: `document-pane.js`, `view-table.js`, `filter-panel.js`,
  `search-bar.js`, `status-view.js`, `pane-state.js`, `pane-commands.js`, `panel-sizes.js`
- The log table: `log-table-view.js` (the table of a view), `log-table-look.js`, `log-table-gesture.js`, `table.css`, `row-selection.js`,
  `rule-colors.js`
- Search: `search-editor.js`, `search-query.js`, `search-editing.js`, `edit-history.js`,
  `match-colors.js`, `match-colors.css`, `search-editor.css`, `chip-width.js`; the history of a file's queries
  (`backend.searchHistory`, `backend.removeSearch`; `withSearch`/`withoutSearch` of
  `ui/recent_files`) and the ones pinned for the logs of its kind (`backend.setSearchPinned`,
  `ui/pinned_searches`) are the list of `search-history-list.js`, which the
  editor opens and gives its keys to
- Filters and the rule editor: `rule-editor.htm`, `rule-form.js`
- Marks the monospace fonts lack (the anchor, the sign of a refusal) are drawn in `symbolFamily` (`LogFont.mark`,
  `markHeader`, `sign`): `resources/fonts/DejaVuSansMono-Symbols.ttf`, a subset of DejaVu Sans Mono 2.37. To add a
  symbol, make the file again from the full font with fonttools, listing every code point it has and the new one:
  `pyftsubset DejaVuSansMono.ttf --unicodes=U+0030,U+2298,U+2693 --name-IDs='*' --notdef-outline --drop-tables+=FFTM`.
  Keep U+0030: the table reads the metrics of a font off a run of zeros.
  The glyphs of a file sent in the log (`LogFont.transfer`, `transferFamily`, the Payload's size): `resources/fonts/NotoSansSymbols2-Files.ttf`,
  a subset of Noto Sans Symbols 2 2.008 (OFL, `NotoSansSymbols2-OFL.txt`, `THIRD-PARTY-NOTICES.txt`), made the same way:
  `pyftsubset NotoSansSymbols2-Regular.ttf --unicodes=U+0030,U+1F5CB,U+1F5CE --name-IDs='*' --notdef-outline --drop-tables+=FFTM`.
- Settings: `settings.htm`, `settings-sections.js`, `column-settings.js`, `mcp-settings.js` (its
  MCP section); the font size is a `Slider`
  (`slider.js`, the values in `slider-value.js`, the look `.slider` in `style.css`): a reusable
  flat slider (a thin track, a white knob), with marks under it, a faint circle at the value it opened with (`initial`); its `RangeSlider` (two knobs) sets the
  levels of a rule (`rule-editor.htm`); the places to levels are `levels.js`
- A checkbox of a color of its own: the element `<color-checkbox>` (`color-checkbox.js`, which the page imports; `color-checkbox` in
  `style.css`): Sciter's `behavior: check` with a class by `prototype` that draws the check mark. Its color is its `background-color`,
  the mark is black or white by it (`contrastText`)
- A chart of a few values: `Chart` (`chart.js`, the geometry in `chart-shapes.js`), reusable, of a `kind`, `pie`, `stacked` (one bar of segments) or `bars` (a new one: a painter in `painters`, its shapes with tests): it takes values with the names of theme colors and
  knows nothing of what they are; the legend is its owner's. Painted (`paintBackground`), the colors read at each paint
- The MCP Server page of the bottom panel: `mcp-page.js` (one for the window, put into the
  panel shown), `mcp-page-model.js` (what it shows, without Sciter), `code-marks.js` (the marks
  of the tokens of the code under a call)
- Go to Message (Navigation menu, Cmd+G / Ctrl+G): `go-to-message.htm`, `go-to-message.js`
  (the indexes from the first message left, `documentInfo.firstRecord`); the row it lands on (the
  nearest shown when filtered out) is the table's (`LogTableView.rowOf` with `RowOf.nearest`),
  `MainViewTable.goToMessage`
- Find (Navigation menu, Cmd+F / Ctrl+F): `DocumentPane.focusSearch` shows the Search page and
  puts the caret at the end of the query (`SearchEditor.focusAtEnd`)
- Recent files and folders: `recent-time.js`, `recent-file-menu.js` (the menus of both), drawn by `renderPlaceholder` and
  `renderRecentFolders` of `script.js`: a row of either is a `.recent-item`, with `.recent-file` or `.recent-folder`
- Files dropped on the window: `setupFileDrop` and `openDropped` in `script.js` (the events, the layer, the opening),
  `file-drop.js` (what of the drag is taken, `maxDropped`, what is said of it, `dropOutcome`; Sciter-free)
- Whether a dialog of the window is open: `open-dialogs.js` (`dialogOpen`), told by `platform.js`
- File Info page: a list on the left and what is selected on the right, for every log (`attachment-panel.js`
  `AttachmentPanel`, one per pane): the Summary pinned at the top of the list, the caption of the files
  (`filesCaption`, none at 0) and the files, which alone scroll; the selection is `summary` (`attachment-list.js`)
  or the id of a file, never none (`selectionAfter` goes back to the Summary, `selectionByKey` goes through the
  Summary then the files). The panel shows the Summary or the file by `style.display` and moves the keys from a
  part that hides to the list. The Summary: `file-info.js` (`fileSummary`, three lines: the path; the size,
  the format and, of a DLT log or a packet capture (`takesDescriptions`), the FIBEX: what decodes it and, as notes under it, the files of its folder left out, a read going on or why one failed;
  the format and the FIBEX are `<button type="menu">`s with a list each: the formats to reopen in,
  Load file... / Load folder... / Unload, kept in place by `renderFormat` / `renderDescriptions` and
  their lists made anew only when they change; the last line is the time range of the log:
  `timeRangeText` of `backend.timeRange`, `AppSession.timeRangeJson`: the earliest and the latest time of its first Time
  column, as its tables write them (a moment to the second, a time since the boot with its fraction), and the duration, then "times in order" or "times out of order" (`inOrder` of the answer, absent while the time summary doesn't tell it);
  no line while it isn't known), rendered in place by `DocumentPane.updateFileInfo` while the page
  is shown (not on a collapsed panel: filled when expanded), also while a file hides it (up to date when selected again), refreshed by `onFileInfoChanged`. Under it the blocks of the levels and of the columns summed up (`statistics-panel.js` `StatisticsPanel`: for each a bar of segments and its legend of checkboxes, for all of them one Apply and
  Cancel, out of the scrolled part, right of the first bar (across by the styles alone, `.statistics-buttons`, to follow it during a resize; how far down by `placeButtons`; the wheel over them scrolls nothing, left so by the user; shown and hidden by `StatisticsPanel` alone, told by `summarySelected` whether a file is shown in place of the Summary; on a low page they stand by the lines of the facts, which leave them their room, the class `summed`), or a wait while the log is loaded (`statisticsView`, by `loadProgress` of `backend.statistics`, not by the status of the main view); how much is counted stands on the line of the name of the first bar, under the legend of an only one; what they show, with the places of the values, `log-statistics.js`; the choice not applied yet, `legend-choice.js`; `backend.statistics`, `backend.setQuickFilters`); the pane tells
  the backend to count while the page is shown (`DocumentPane.tellStatisticsWanted`). The files
  sent in the log (`attachment-panel.js` renders `attachment-list.js`: the rows, the selection
  kept by id; the state of a file by a mark, `mark` and `stateTip` of its row; its type on a plate
  of the class `formatClass`, a look of a type of its own in `file-formats.css`): read on show, on a language change, on reopen, and by `onAttachmentsChanged`
  at most every 250 ms (`throttle.js`), never by `updateFileInfo`. The tab of the page has its mark while
  the log has files (`host.setHasFiles`): the list is read for it also while the page is hidden. Save... (an icon button) of the file selected, in its row:
  its name with `.incomplete` (`saveName`), refused with its reason (`saveRefusal`), the save in the
  background of the backend, one in the application (the module's `save`): its line under the files
  (`saveStatus`) is the same on the File Info page of every document, followed by the pane shown
  (`onAttachmentSaveProgress`, `onAttachmentSaved`), not tied to a row (a log opened anew numbers its
  files anew). Under the facts of the file selected, what it is (`viewerOf`): its picture by the
  address the list gives (`preview`: anew when its state changes), its text (`backend.startAttachmentText`,
  read in the background when another file or state is shown, taken by `onAttachmentText` if it is the read
  the page waits for; one state, `noText` and its functions in `attachment-list.js`: put into its element
  once, then let go by the script; the note said at every render; no frame and "Reading..." at its place only
  while the page has no text of the file and its read runs past `textReadDelay`, by a timer, not a CSS animation;
  Copy takes the text from the element, `copyRefusal`), or a note ("Binary file"). The width of the list is the
  same on every page (the module's `listWidth`, `attachmentListWidth` of the settings)
- Zoom of the tables: `zoom.js` (the sizes, the keys, the wheel), `notice-plate.js` (the plate); the slider of Settings
  takes its range from `zoom.js` (`fontSizeRange`)
- Notices: by an element `notice.js`; with no element to stand by, a plate that fades (`notice-plate.js`): the zoom in the
  middle of the window, a message in the middle of a table (a paste into the search field truncated, `SearchBar`) or of the
  window (`showWindowPlate`: files dropped; it stays when the page changes and under a dialog, `held` of `FadingNotice`). One is
  shown at a time in a window, whatever shows it: `takeTurn` of `notice-turn.js` (pure; `FadingNotice`, the life of a
  plate, too), which a new kind of notice goes through as well. A popup by a place of the painted table, with no element of its own (`popupAtRect`): `rect-popup.js`
- The tip of a column title: the full name of a short one (`hint` of `getColumns`), or the order of the date stuck over it
  (`hint` of the event: `Table.stuckHead`, `ui.row_cells.datePattern` beside `putTime`; no tip on the dates between rows):
  `column-tip.js` (when it shows and hides, pure), shown by
  `LogTableView.makeTip` through `onPointer` (`hintsOf`); it hides on a wheel, a pan, a key, a context menu, a zoom (`logTableDismissTips`), the window losing the focus
- The order of the dates of the log tables (Settings, Table: system / ymd / dmy / mdy): the names in `utils/date_order`
  (which asks the OS for its order) and `date-order.js` (the choices of the window); the script tells D by
  `logTableDateOrder`, `LogTables` keeps it for the tables there are and the next ones, a table makes its columns again;
  `putTime` writes the date by it and `datePattern` says it in the tip
- The menu button (Windows, Linux), the look of every menu: `main-menu.js`, `main-menu.css`, `menu-shortcuts.js`
- Theme and window frame: `theme.js`, `theme-light.css`, `theme-dark.css`, `window-frame.js`,
  `osx-frame.css`, `win-frame.css`
- Icons of the interface: `icons/*.svg`, the shape only (no `fill`/`stroke` of a color; a
  stroked path says `fill="none"` and its `stroke-width`), built in like every file
  (`ui/app_resources`). The CSS puts one on an element (`foreground-image: url(icons/x.svg)`;
  the buttons by a class `icon-close`, `icon-edit`, `icon-export`, `icon-plus`, `icon-menu`,
  `icon-chevron-down`, `icon-bottom-panel-shown`, `icon-bottom-panel-hidden` of `style.css`) and colors it by `fill` or `stroke` with the variables of
  the theme (`.ai/knowledge/sciter.md`: no currentColor). No glyphs as icons. The icons of the
  program itself are `app-icons/` (not built in); `icons/hat.png`, the hat of the start screen and
  of About, keeps its own colors; the light theme shows `icons/hat-light.png`, the same hat with its
  cream darker. Both are rendered from `app-icons/hat.svg` and `app-icons/hat-light.svg`. The icons
  of the program are the same hat on a rounded square (`app-icons/logo.svg`), with a plain band on
  the small ones (`app-icons/logo-small.svg`), drawn by hand at 16 px (`app-icons/logo-16.png`);
  `scripts/utils/make-icons.mjs` says which size takes which. The log table draws its marks as glyphs.
- File dialogs' type filters: `file-types.js`; OS services: `platform.js`
- Translations: `i18n/` (see `.ai/knowledge/i18n.md`)
- Visual standards (spacing, radii, typography): `docs/ui-guidelines.md`
