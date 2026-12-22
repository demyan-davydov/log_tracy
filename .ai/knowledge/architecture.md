# Architecture

## Data Flow

From bytes to the table:

```
ByteSource (log_core/byte_source)          bytes of a log, addressed by offset (FileSource = mmap, grows; StreamSource = a stream spooled to a file;
                                           ArchiveSource = a file of an archive unpacked into a temporary file as it is read)
  └ LogFormat (log_core/log_format)        splits bytes into records, decodes one into a LogMessage,
       │                                   declares the table columns (ColumnInfo)
       ├ DltFormat (formats/dlt/format)    binary DLT; parser in formats/dlt/parser
       └ TextFormat (log_core/text/...)    line-based base: multiline records, record length limit,
            │                              UTF-16 through inEncoding (log_core/text_encoding)
            └ formats/*                    PlainTextFormat (fallback), LogcatFormat, ...
LogIndex (domain/log_index)                offset/filter/search indexes, built on a background thread
LogDocument (domain/log_document)          a log + its main view and search view, operation events
DocumentStore (domain/document_store)      open documents and who holds them, their events by id
AppSession (ui/app_session)                what the calls of the script do: files, tabs
                                           (ui/document_tabs), views, search, filters, settings
                                           (Sciter-free, tested); what detection picks for a file, for the
                                           marks of "Open as": ui/detected_formats (kept while the file stays)
MainWindow (ui/main_window)                Sciter window: xcall bridge to the session
resources/script.js, tabs.js               the window: tabs, placeholder, settings, backend callbacks
resources/document-pane.js                 a panel per document: its parts (view-table: the two tables,
                                           filter-panel, search-bar) and status-view
LogTableBehavior (ui/log_table_behavior)   the native behavior `log-table`: Sciter's events and drawing for a LogTable
  └ LogTable (ui/log_table/log_table)      a view of a document (DocumentRows) as a painted table of ptable,
                                           its cells by ptable_text, its look by ui/log_table
resources/log-table-view.js                 the log table of a view: the element of the behavior `log-table`, its menus, gestures and clipboard
```

## Packages

A package imports only the packages to its left (unittests may import more, e.g. a format to
build test data):

```
utils  ←  log_core  ←  formats  ←  domain  ←  log_algebra  ←  log_script  ←  mcp  ←  ui  ←  app.d
utils  ←  sciter  ←  ui
sciter-capi  ←  sciter     (a DUB subpackage, the C API of Sciter: imports only druntime and Phobos; only `sciter` imports it)
ptable  ←  ptable_text  ←  ui
```

The engine, `log_core` … `mcp`, is the DUB subpackage `log_tracy:engine` (`engine/source/`), the
utilities it needs `log_tracy:utils` (`utils/source/utils/`): what reads the logs and answers about
them builds and runs without a window (`dub test log_tracy:engine` links neither Sciter nor a
framework of macOS). The utilities only the program uses stay in `source/utils/`, the same package
`utils` (Objective-C, keys of the window, a single instance, state machines and the rest): a module
of `utils` the engine imports lives in `utils/source/utils/`, any other in `source/utils/`, and
`tests/js/engine-boundary.test.mjs` fails an import of the engine that reaches the program (the
program's build has every folder of sources, so it would not). Both subpackages are source libraries
(`targetType "sourceLibrary"`): compiled with the program in one call of ldc2, under the program's
flags, versions and build type, so nothing across the boundary loses inlining. Built alone (its runner of
tests), a subpackage takes the versions of its own `dub.selections.json`: kept in the repository, the
same as the program's (`tests/js/dub-selections.test.mjs`); each has a configuration
`unittest` of its own (unit-threaded's runner of its modules only). The engine tells the program
what it needs by callbacks, never by an import: `AgentScans.BusyChanged` (the window keeps the
program at full speed meanwhile, `ui/full_speed`). Its texts for the user are English templates
(`utils/tr_text`), translated by the window where it shows them.

- `ptable/`: a table that draws its rows itself, a package of its own (the log table of the
  application; the story: `docs/stories/painted-table.md`): `ptable/table` (`Table`: the layout of rows, scrolling, the selection; it calls the units below and the interfaces; `TablePorts` are what a host gives it), `ptable/tablespace` (`TableSpace`: the size, the fonts and the regions that follow from them and from the host's margins left and right, stale together; the margins above the first row and under the last one are the painter's `TableGeometry.marginTop`/`marginBottom`, scrolled with the rows (`RowViewport.margins`: inside the viewport the first and the last row are that much taller, the slots it gives are the rows' own; `ptable/edgemargins`: `EdgeMargins` cuts a margin to the room a low window leaves its row, `marginsInView` the parts in the window; the viewport alone knows them: `endTop` for `Table.scrollToEnd`, `revealPlan` brings the first and the last row with their margins, End too): the window on the rows is the whole body less the margins at its sides, `FramePainter` has the painter fill the parts of the margins in view (`paintEmpty`, by `RowViewport.marginsInView`), and the scroll bars stay the table's, along the body (`Table.bodyArea`)) with `ptable/tablefonts` (the geometry the painter asks and the metrics of the body font; what the painter leaves to the fonts is made of them), `ptable/scrollmotion` (`ScrollMotion`: the scrolls the table makes by itself on the frames the host gives through `Table.tick`, one tick for all; the table has no timers; who moves the rows is a `Scroll` state and `next` the table of its changes and of what the glide does (`Move`), a plain enum and a pure function on purpose: `ptable` imports no `utils/fsm`; the newest input takes over, the wheel is not counted while the fingers move, a wheel spinning since before them does not break their coast, a step along a coast speeds it up; a glide to a place the table shows itself (`glideTo`, a shape given) is no input: none of those rules apply to it, and a press lands it at once or stops it where it is, as the glide was told (`press`); `Table` brings a row or a place in by `RowViewport.jumpToGlide` and `Table.approach`, aimed where the row can stand (`RowViewport.reachableTop`, the ends of the rows): a row near and out of view peeks in at its edge, glides as a step of the wheel and a press lands it; a place more than `lead` windows off begins `lead` windows before it, glides quickly (`farShape`) and a press stops it; near or far is chosen by distance, not by the caller; the numbers are trials, in `Table.approach` and `farShape`; `revealMargin` is the host's) with `ptable/dragscroll` (the scroll of a drag past the rows), `ptable/inertia` (`Inertia`: how far the rows coast after a pan of the trackpad, by the speed of the last moves; `Table.coastPolicy`, a delegate of the host like `anchorPolicy`, may change that distance, a row start) and `ptable/glide` (`Glide`: the rows going over a distance, slower and slower, to land on it; the coast, the step of the wheel and the glides to a place are glides of their own `GlideShape`), `ptable/tableports` (`TablePorts`: what a host gives a table), `ptable/framepainter` (`FramePainter`: draws one frame from the slots, the places of the columns and what is picked, changes nothing; a cell is told the part of its text selected, `DrawState.hasSelection`, a column may draw it in another ink), `ptable/rowstore` (`RowStore`: the rows kept with the model's columns, the fonts and the layout, brought up to date in the order they depend on each other; knows no window), `ptable/subscriptions` (the store's ears: its model and layout and the listening to them, let go of by `RowStore.dispose`), `ptable_text/columnstyle` (the style of a text column as data, one type `CellStyle` whose every field may be unset: `font`, `ink`, `back` (ids: the painter resolves colors by the theme, the core only fonts), `halign`, `valign`, `padLeft`, `padRight`; `a.over(b)` merges field by field. `ColumnDef.style` is a `ColumnStyle`: three `CellStyle` slots (`cell`, `group` for the heads of a group, `header` for the title) and what is the column\'s own: `minWidth` (`ColumnDef`\'s third constructor argument), `minHeight`, `wrap` (the flex column only; false: one line cut at its cell and at a hard break, the log table without the wrap of the Payload, `LogTable.wrapPayload`). The column owns its style: the table reads none of it.), `ptable/rowranges` (`RowRanges`: the rows selected as sorted ranges, a Shift range over millions of rows is one entry, `has` is a binary search the painter asks for every row; a set only) and `ptable/rowpicks` (`RowPicks`: the set with the anchor and the current row, `Pick` = replace / extend / toggle / extendAdd that the host chooses by its keys, a drag over rows, a context click, a range a script picks (`range`: the current row its first, the anchor its last), `click(i, deselect)` lets go of all rows on a click on a picked one (the table does not use it for now); the core knows no key: `ui/sciter_table/input` has `pickMode`), `ptable/column` (`TableColumn`: a column is an object that measures (`measure`, `measureHeader`, `measureGroup`), lays out (`layout`), draws (`draw`, `drawBack`, `drawHeader`, `drawGroup`) and hit-tests (`hitTest`: the caret nearest to a point, `rects`, `expand`: what a double click takes) its cells, title and group heads by its own style and fonts; the table gives it the cell (`CellInput`), its area and the state (`DrawState`); the row is as high as its tallest wanted cell; `ui/log_table/text_column` (`TextColumn`) is the text column of the log, `ptable_text/textcell` (`TextCell`) the text column both are made of, `ptable/testing` (`BoxColumn`) the one of the tests of `ptable`), `ptable/rowpicker` (`RowPicker`: the rows picked and how the input picks them: a pick by a `Pick` mode, a click, a press with a mode that picks at once and drags over rows, Escape (the text first, then the rows), telling the host the current row; what it needs of the table (is an item virtual, the row at a height, show a row, tell the host) it gets through `PickPorts`; owns the `TableSelection` of the text, the press and the copy), `ptable/rowhits` (`RowHits`: what a point hits in the rows on the screen: the text position, where a drag reaches, the word or the cell; reads the store, the viewport and the row view, the table lays the rows out before it asks and passes the selected row and the press row as parameters), `ptable/testing` (`BoxColumn`, a column of fixed boxes, `DatedModel` and `TwoHeadsModel`, rows grouped by day, and by a day and a shift), `ptable/rowview` (`RowView`: the context of a row and of a cell, the text of a cell as it lies in the table, the cells in focus for `texthit`), `ptable/tableselection` (`TableSelection`: the text selected, the press of the mouse and the copy of the text or of the rows given), `ptable/texthit` (the position under a point and the rectangles of a selection, over any cells with `length`, `right(col)` and `cell(col)`: `FocusedRow` of `ptable/rowview`), `ptable/lookchange` (`LookChange`: colors repaint, metrics measure again), `ptable/listeners` (`Listeners!Change`: ordered, safe to unsubscribe while told), `ptable/columnset` (the columns now: definitions, flex, wanted mask, placements), `ptable/pointer` (`PressTracker`, `SelectionState`), `ptable/tablepointer` (`TablePointer`: the mouse of a table, the point, the press, what the host is to hear) over `ptable/pointerdispatch` (`PointerDispatch`: what the mouse did to the titles and the cells, told to its listeners; any press holds the mouse; `.ai/knowledge/ui.md`, Table Rows), `ptable/navigation` (`Key`, `navigate`), `ptable/hitregion` (`areaAt`: header / footer / rows / around, by the regions alone), `ptable/tablehit` (`TableHit`: the answer of `Table.hitTest(x, y)`: `HitKind` header / footer / cell / free, the column by its id, of a cell the row, whether it is picked and the characters under the point with their word, whether text is selected; JSON for the script; `CopyTarget`: what `Table.textToCopy(target, row, column)` gives for the clipboard (the table writes none: the host puts the text there, `LogTableBehavior` hands it to the script; an empty one is nothing to copy; `copyText` is for the script's checks), the text, the rows or a cell by its address; the table builds no menu: the host's script owns it, asks `hitTest`, calls `contextPick`, and passes an item's address to `copy`), `Table.updateRow(item)` / `updateCell(item, defIndex)` (a row or a cell looks another way, not its data: only its area is painted again through `TableEvents.invalidateArea`, the whole table through `invalidate` when the host tells no areas; the hover and the press of a clickable cell use them, an animation will), `ptable/rowcopy` (the text for the clipboard: each cell a `CopyCell` of `CellTexts`, its full text and what it shows by `shownOf`, cut by its column, `TableColumn.copyPart` / `copyCell`: a part copies a part of what it shows, a whole cell its full text when asked), `ptable/columnar` (the second layer, optional: `Column!Row` with extractors that write into a reused buffer, `RowSource!Row`, `ColumnarModel!Row : TableModel`; `Column.shownText`, nothrow @nogc, gives what a cell shows apart from its text, a slice of the text or of the model's scratch of `shownScratch` units, copied into the row's buffer; a cell with one has no fragments asked), `ptable/layout`
  (`ColumnLayout`: widths, visibility, pinning and the horizontal scroll by column id, given to all the
  tables of a column host; `placeColumns`), `ptable/columnhost` (`ColumnHost`: the columns the tables of one list share, one host per
  document (`LogTables.hostOf`): the definitions, the layout, the margins left and right of the rows (`setMargins`, the same for its tables), the room of the
  columns (the least body its attached tables have less those margins: a wider one leaves its edge empty, none cuts a column; a table
  never sized, never drawn, tells none: `TableSpace.sized`), their places (`ColumnHost.places`), and `settle`, the fit
  of the widths to the rows of all its tables: each client (`ColumnClient`, the `RowStore` of a table) lays out its rows and tells what
  they need, a column takes the most, the clients lay out again while a width widens, one `LayoutChange.Kind.fit` at the end; a table
  settles only when its own window, rows or columns changed (`RowStore.fitStart`), never because of a fit of the host, so two tables
  never argue over a width; `Table.detach`/`attach` leave the host for a while and come back where the rows stood; `Table.detachSilently` leaves it asking nothing of the other tables, for tables torn down together: `LogTable.dispose`), `ptable/model` (`TableModel`, `RowData`: what a table is
  given), `ptable/cellparts` (`CellPartsExtractor` of `TableColumn.parts`: what a cell of a column consists of, a head the rows are grouped by and the body it shows; the words of the texts of a cell (text, head / body, shown) are in the `//!` of `ptable/model`: a cell shows its own shown text (`CellData.shown`, `ownShown`) if the model gives one, else its body, by one rule, `shownOf`, of `ptable/rowreader` and of `ptable/rowcopy`; the row cache keeps what the cell shows as the cell's text (the text copied whole only when a head is cut from it) and the head apart, `ptable/rowgroups` (`RowGroups`) says which columns group (every one whose cells have heads) and which heads of a row changed (`Entry.heads`, `Entry.changed`), a row whose head differs from the row's above has a margin over it (`TableGeometry.groupHeight`) where `Painter.paintGroupBand` draws the room and `Painter.paintGroup` each head that changed, in its column's cell, the heads are painted after the header (`FramePainter.paintGroups`): a margin going up covers the header, the head of the rows on top stands where the header is; what a column draws over its title (a sort mark, `TableColumn.drawOverTitle`, given the part of the title seen) comes over the heads, the note and the rows, under the shadows of the pinned strips only, clipped to its strip and the rows' bottom: whoever changes what a column draws there tells the table how far under the header it reaches (`Table.updateHeader(below)`), or what it left in the rows stays; only the rows near the screen and the row above them are read (the room they take is kept near the window, their content only for the pass), never the whole log; `Table.copyText(wholeCellsInFull)` gives a cell selected whole with its head), `ptable/painter` (`Painter`: how its parts look; the note of the header, `Table.setHeaderNote`: the painter measures and draws it (`headerNoteSize`, `paintHeaderNote`), the column of its cell finds its place (`TableColumn.placeHeaderNote`; `TextCell.titleX` is where the title stands, for both), `ptable/headernote` (`HeaderNote`) keeps its text and size, its height is a minimum of an auto header; the record counts written there come of `Document.viewCounts`, read under one lock of `LogIndex`), `ptable/ports` (the canvas a host implements, with its `drawText` and `drawParagraph`
  (no timer: the host gives frames to `Table.tick`)), `ptable/viewport` (the lowest level: a window on a list of rows of different heights, knows no columns and no scroll bar; `ScrollMetrics` (a fraction and the part shown, no unit) and `scrollToFraction` are what any outside bar uses), `ptable/scrollscale` (the fraction of a bar for the rows and back: the point p·count of the list at p of the window, exact at both ends, measuring only the rows on the screen; a list of a few rows (`exactRows`) or with fewer rows than a window of empty rows is measured whole and scrolled by pixels; it moves forward all the way because no row is lower than an empty one, `RowGeometry.floor`), `ptable/rowcache` (`RowCache`: the facade of the rows over the units below; no content of a row lives from one frame to the next, the model is asked again each pass: a memory-mapped file gives a record in ~150 ns and its cells formatted in ~1.3 us, measured), `ptable/rowwindow` (`RowWindow`: the rows read for the pass of a frame, each once, let go by `beginPass` at the start of the next; the `Entry*` it gives live until then. A pass is a frame: `Table` begins it at the paint, or at the tick of the frame that moves the rows, whose rows the paint then draws; the hits between two frames read into the last pass, and a change of the model lets its rows go), `ptable/cellmemo` (`CellMemos`: what a column noted of a cell from frame to frame, a `CellMemo` of marks (a place, its x) per long cell of a row near the window, in a ring of `RowGeometry`'s size, let go with the room of the rows (`RowCache` clears both); `CellInput.memo` carries where to find it, the column takes it in the ring only for a long line and alone reads it: a text column marks every `markEvery` runs of a line of `memoFrom` units or more, `ptable_text/runs`), `ptable/rowgeometry` (`RowGeometry`: the room the rows near the window take, a ring whose size follows the window: four windows of rows, at least 64, no fixed limit; a row not in it is measured: read, its row above read for the heads of the groups, then the texts are let go; no row is lower than an empty one; a list scrolled by pixels has all its rows in it; a ring made anew keeps the rows known; a new width of a wrapping flex column makes the heights known estimates (`estimate`, what a sum over a list scrolled by pixels takes), measured again only when a row's own height is asked), `ptable/rowreader` (`RowReader`: the accessor, one row from the model as the table lays it out, into an arena the caller owns), `ptable/rowwrap` (`RowWrap`: the flex cell laid out by its column, `CellLayout.height`; the table keeps no lines, a text column wraps again where it draws and hit-tests), `ptable/rowgrow` (`RowGrow`: what the rows need of the column widths; `RowStore.measure` tells the column host what the rows on the screen and the titles need (the needs measured last again, no row measured, while its window shows the same rows and nothing they are fit to changed: a table standing while the other of its host scrolls), and `ColumnHost.settle` sets each column to the most its tables need when the window, the rows or the columns of one of them change: a column grows to a long text and narrows when it is out of sight; the user's width is not touched), `ptable/rowspec` (`RowSpec`: what those units are told of the columns and the look), `ptable/rowentry` (`Entry`: above the row, parts of its height, the `margin` of a group and the `separator`, the room of the line between it and the row above (`TableGeometry.rowBorder`): none above the first row nor above a group's first, none under the last), `ptable/lines` (`eachDash`: the dashes of a `LineStyle.dashed` line of `Canvas.fillLine` for a canvas that has none of its own), `ptable/regions`
  (header, body, footer, padding, thumb strip; `Panes`, `panesOf` (once a frame, from where `Placements` put the columns: `originX`, `viewportWidth`, the host's room), `seenOf`: the part of a cell seen, under no pinned strip and in the rows, which the table gives a column as `DrawState.clip` and as the `view` of `hitTest` and `rects`), `ptable/memory` (arena, buffer, hash map on an `RCIAllocator` the host gives),
  `ptable/scrollbar` (an optional layer: `ScrollBar` along the rows or along the columns (`Orientation`), its painter; `enabled` turns it off, it is shown only while there is something to scroll, it widens under the mouse, while its thumb is held or while it is `pinned` over the frames of the host (`ptable/transition`, `ScrolledTable.tick` with the table's own), the painter told how far (`wide`, 0 .. 1); the thumb keeps its size from a press to the release, and `ScrolledTable` holds the table's scale (`Table.holdScale`: by pixels or by the anchor) for as long), `ptable/scrolledtable` (`ScrolledTable`: the table with its bars over the edges of its body, taking no room from it: one at the right and, only while the columns do not fit, one at the bottom; neither runs under the other; under the bar at the right (the corner where they meet when both are there) the badge of following the end, for a table that may follow it (alone, without the bar, while all the rows are in view; `ScrollBar.paint` draws only the badge then): a press toggles `Table.setFollowingEnd`, the thumb dragged onto it and held `dwellMs` (counted on the host's frames, `tick`) turns it on; the bar is `pinned` meanwhile (its thumb held under a drag until pulled `snapOff` up, from where the mouse was when it got pinned) and the painter draws the badge (`ScrollBarPainter.paintBadge`), or the pinned thumb and the badge as one (`paintPinned`); without the badge the corner is nobody's; a host may connect its own bars to `scrollMetrics`/`scrollMetricsX` and `scrollToFraction`/`scrollToFractionX` instead), `ptable/rowlayout`, `ptable/selection` (pure logic), `ptable/endfollow` (`EndFollow`: whether a table follows the end of its rows as a terminal does: only a command turns it on (`Table.setFollowingEnd`, the badge of `ScrolledTable`), while it is on the table puts the end in view again at every paint, a move of another's than the table's own that leaves the end out of view or a new list turns it off; where the rows stand never turns it on; `Table.followEnd(true)` allows it, `mayFollowEnd`, `isFollowingEnd`, `scrollToEnd` (moves only), the event `followingEnd`; off by default, `LogTable` allows it for the views of a document), `ptable/scrollplace` (`CellPosition`: a cell and where its left top corner stands from the corner of the room of the rows; `Table.firstVisible` and `lastVisible` report it for the first and the last row and column in sight, `partlyVisibleRows` is `[first, past the last)`, `size` the room of the rows, `rowHeight(index)`, and `Table.scrollToPosition(CellPosition, timestampMs)` is told where to stand, by a glide on the frames of the host (by the same approach as a row shown) or at once; the rows far off have no pixel position, their heights are not known until they come near; `ui/view_json` writes it as JSON for the script, `ptable` knows no JSON). The table never reads the `Extra` data a model attaches to rows and
  cells (`ui/log_table/marks`: `LogMarks`, the level, found, anchored, the filter rule and the glyph of a record of a file sent (`TransferGlyph`) of a row, found once when the row is read (`LogRow`, `DocumentRows.fetch`) and read by the columns by their fields; only `marks` knows how they are packed into `Extra`), and uses no garbage collector memory in a steady frame (a test).
  Imports only `std`; `tests/js/ptable-boundary.test.mjs` keeps it so, and keeps the names of the text out of it.
- `ptable_text/`: the text columns of the log table, over `ptable` (it imports only `ptable` and `std`, nothing imports it but `ui`): `ptable_text/safetext` (what the text engine is given: `safeText` cleans a text 1:1 in UTF-16 units into a scratch, `safeGlyph` the same for one glyph; a NUL in a Sciter layout faults it, `.ai/knowledge/sciter.md`; `ui/sciter_table/host` `SciterTextCache` applies it on a miss, the model and the payload keep the original text, `runs.drawnGlyph` takes its rule), `ptable_text/columnstyle` (`ColumnStyle`, `CellStyle`, `Halign`, `Valign`, `alignedX`,
  `alignOffset`: how a text column looks, as data; `CellStyle.keepInViewX`/`keepInViewY`: a text cut by the edge of the rows aligns in the part of its cell seen, each axis on its own, by `alignedXInView`/`alignedTopInView` over `Span` (`ptable/ports`, with `Rect.across`/`down`), never out of its paddings; `TextCell.spotOf` takes the view, so drawing, the hit test and the selection agree; `TextCell.alignedAcross` places a column's own marks (the anchor) the same way; `TextCell.textInsets(cell)` (none by default) narrows the room of the text of a cell left and right, one room (`roomOf`: the paddings of the style and the insets) for every path, measure, layout, the lines, the paragraph, the cut line, the hit tests and the selection, so a column draws something of its own beside its text by overriding `draw` (`super.draw`, then its own: `PayloadColumn`) and no paint hook is needed; a paragraph the host wraps is kept by all of its lines), `ptable_text/measurer` (`TextMeasurer`: metrics of a font, the width of a text, the lines the host wraps itself; the host implements it), `ptable_text/wrap`
  (`LineSpan`, `wrapLines` by the widths its runs are drawn with, a long word cut by the advances of the glyphs at the end of a grapheme (`graphemeCut` of `ptable_text/runs`), `glyphWidth` read off a run of the glyph, `firstLineWidth`), `ptable_text/wordpick` (`caretAt`, `charAt`, `wordAt`, `wholeText`: where a point or a click falls in a text), `ptable_text/utf16` (UTF-16 a character at a time by the rule of `utils/utf`, a copy of its own under the same names for the rule of packages: `decodeUtf16`, `isPairAt`, `isSurrogate`, `unitsOf`),
  `ptable_text/runs` (a line as runs, a word or a gap of spaces or of tabs (a tab as wide as a space, drawn as one), at most `maxRun` units, a long word cut only at the end of a grapheme (`std.uni.graphemeStride`): a text cell draws a line run by run, each by a layout of its own, only those that cross the part seen (`eachRun`), and places a match, a selection or the caret by the same widths (`xAt`, `placeAt`): the start of a long line is never laid out, only its words, whose widths the host keeps; a long line walks from the marks of its cell's memo), `ptable_text/texthit` (`TextSpot`, `caretInText`, `rectsInText`, `unitInText`: what a text column answers the hit tests by), `ptable_text/textcell` (`TextCell : TableColumn`: the column of text,
  which measures, lays out, draws, hit-tests, answers a double click; its lines are wrapped again at each call, the last wrap kept; `ui/log_table/text_column` (`TextColumn`) adds the colors of the log),
  `ptable_text/testing` (`FakeMeasurer`, `TestText`, `withText`). A new kind of column (a picture, a chip) is a `TableColumn` of its own and needs none of it. The log table on it (the host
  side, `ui/`): `ui/log_table/marks` (`LogMarks`: what the model attaches to a row and the cells that draw by it, packed and read only there; the glyph of a file sent in the log, `TransferGlyph`, too), `ui/log_table/sort_mark` (`SortMark`: whether the table is sorted by a column, kept by `LogTable` by the ids of the columns, drawn by `TextColumn` over the title), `ui/log_table/document_model` (`DocumentRows`: a view of a document as a `RowSource` that hears the document through `AppSession.subscribeViews` (`ui/view_listeners`: what is told, `ViewListener` and `ViewVersion`, and the list of the listeners by document; it knows no table, so the session imports nothing of `ui/log_table` nor of `ptable`), the views turned into the changes of its model by the rule of `ui/log_table/view_events`, which also keeps where its rows begin among the positions of the view (a stream's head gone: `headGone`); the rows look another way (`ModelChange.Kind.looks`: read again at the next paint, nothing measured anew) when the search view is shown anew (the main rows mark what it found) or the filter rules of the document changed (`ViewListener.rulesChanged`, told by `AppSession.filterCommand`): the script tells the tables nothing of it; `documentColumns`: the Payload's cell carries the marks too and shows the label of a record of a file sent in the log (`Column.shownText`, `transferLabel` of `ui/row_cells`), drawn by `PayloadColumn` of `ui/log_table/log_columns` after the glyph of a file in the band its `textInsets` leave (`LogFont.transfer`, a subset of Noto Sans Symbols 2 built in); `documentTableModel`: the model of the main and of the search table, returned with its rows), `ui/look` (`Look!(Palette, Spacing)`: the text, the palette and the spacing of the layer (the log's is `LogLook`: `LogPalette`, `LogSpacing` in dips), one source for the painters, the scroll bar and the text cache; the script reads them from CSS variables (`resources/log-table-look.js`: colors of the themes, lengths of `.log-table` in any unit, Sciter gives dips: the table takes every size in dips, it knows no unit of CSS) and sends them by `setLook`; a change tells `ptable.LookChange`: `colors` repaints, `metrics` (fonts, spacing) drops what was measured, and the host drops its own caches first, through `LogTable.beforeMetrics`; the order is `applyLookChange`), `LogTables` of `ui/log_table/log_tables` (the log tables of the window: what the script asks of them is done there, the window only converts the values of Sciter; the painted tables the script talks to, in a `TableRegistry` of `ui/table_script`, by the number the script wrote on the element of each (the attribute `table`, read with `doc` and `search` by `tableAttributesOf` when the behavior attaches, and `hears`, the kinds of
  things the script hears the mouse enter and leave, by `hearsOf`: `LogTables.attached` tells the table them; `logTableCall(tableId, method, ...)` uses it), a detach takes away only its own; `logTableSetLook` and `logTableSingleLine` are the application's and reach every table; no static in the behavior), `ui/log_table/log_table` (`LogTable` and `TableSource`: the model of a view of a document, the table in the look of the log and its scroll bar, made and let go of together, no Sciter), `ui/sciter_table/frame_request` (one frame event on its way at a time, a request waited for too long is taken for lost), `ui/sciter_table/input` (what the events of Sciter mean for the table: the wheel step, the keys, the main button, copy; plain functions with tests), `ui/sciter_table/sciter_host` (`SciterHost`: the element, the cache of text layouts, the measurer and the canvas as one unit; a change of the fonts is one call), `ui/frame_stats` (the times of the frames and the JSON of the measurements), `ui/table_messages` (what a log table tells the script and answers it, as the JSON the script parses: a row chosen, the mouse over the titles and the cells (enter, leave, down, up, click, cancel) as the script asked for it, a copy cut, the current row, what is at a point with its message; Sciter-free) and `ui/table_script` (the script's calls to the log table as commands over a `TableControl`, Sciter-free, and `TableRegistry`; the behavior converts the values; the calls of the checks and the measurements only in a build with the debug channel), `ui/log_table/log_tables` (`LogTables` above; what a table shows, read off its element, and what the log tables share: the column host of a document, which goes with the tab (`AppSession.subscribeDocumentClosed`), the look, the setting of the wrap of the Payload). The views are heard by `AppSession.subscribeViews` on the window thread only, in `takeScriptCalls` at the moment the script is told (the columns, from `setColumnLayouts`, by every listener of every document; the head of a stream's log gone, at the dispatch of the trim, before the views of its round), `ui/log_table/painter` (the
  painter of the log table: rows, borders, group plates), `ui/log_table/column_widths` (the least widths of the columns from CSS: the variables `--column-min-width`, `-anchor`, `-index`, `-payload` and `--column-min-width-<format>-<column>`; D lists their names for every column of every format (`logTableMinWidthNames`), the script reads them in dips into `look.minWidths`, D multiplies them by the scale of the text and the columns of `DocumentColumns` take them as `ColumnDef.minWidth`, the least width of the content of a cell: `TextCell` adds the paddings, the table the line between the columns (`TableGeometry.columnBorder`); a name `table.css` gives that D does not list fails a test), `ui/log_table/log_look` (the look of the log table apart from who draws it: `LogFont`, `LogPalette`, `LogColor`, `LogSpacing`, `LogLook`, the ink and font of a level (`LogFont.level`, always monospace); the Payload has a font of its own, `LogFont.payload`, the system's or
  `monospacePayloadFont` (the font of the other columns, `monospaceFamily`) as `ui/log_table/look_json` (`scaledTextLook`) makes it by the settings; the painter and the columns read it), `ui/sciter_table/host` (canvas and text measurer over the graphics API
  of Sciter), `ui/sciter_table/generations` (the cache of two generations both its layouts and its widths are kept in, Sciter-free: a hit in the older moves to the current, bounded by count, what goes is released `releasedPerKeep` at each `keep` after it), `ui/log_table_behavior` (the native behavior `log-table`: events of Sciter into a `ScrolledTable`).
- `utils/`: what knows nothing of logs and could move to another project as it is: chunked
  array, a set of numbers as intervals (`utils/interval_set`), sorted numbers read by position,
  in buckets of a sorted array or a bitmap (`utils/sorted_numbers`), mapped file, lock guard, background slot, state machines (`utils/fsm`), event buses
  (`utils/event_bus/`), parallel scan, single instance, `tr_text`, regular expressions and texts
  found as they are (`utils/text_regex`: `TextRegex`, `RegexSet`, `PlainText`; the only module that
  uses PCRE2; no `std.regex` left in the sources),
  the portable dialect of expressions (`utils/portable_regex`), substrings by code units for a text too long for the engine (`utils/text_search`),
  the template of a text (`utils/text_template`), UTF-16 and UTF-8 into each other by one rule,
  whatever is broken U+FFFD and a text never refused (`utils/utf`: `utf8Of`/`utf16Of`, `writeUtf8`/`writeUtf16`
  into a buffer as many whole characters as fit, `putUtf16` in pieces, `isUtf8`, `utf8StartLength`, `repairedUtf8`, one character by `encodeUtf8`; the
  record decoder of `LogMessage` and the UTF-16 logs go through it; the cold code and what talks to Sciter
  stay on `std.utf`), a 64-bit hash of a
  stream (`utils/hash64`), actions run later at their time on one thread (`utils/alarms`), counts by group without the GC (`utils/group_table`), steps of time from an origin
  rounded down and saturated (`utils/time_steps`: `stepOf`, `stepStart`, `floorDiv`), a time in
  nanoseconds as ISO 8601 text (`utils/iso_time`: `isoTimeText`, `isoUtcText`, `fractionText`), arithmetic
  of times saturated at the ends of long (`utils/saturated`: the steps, the clock of the record
  sets, the time of a key), a descriptor
  of the process taken for one writer (`utils/stdio_divert`), the kind of
  a file by its magic bytes or name (`utils/file_kind`), a file written whole or not at all, or
  its owner's only besides (`utils/whole_file`), what tells a file changed (`utils/file_stamp`:
  there, size, time written; of any source, a file of an archive or a stream,
  `log_core/stream_address.sourceStamp`), a request to a server of this machine and
  its response, whole or event by event (`utils/http_client`), reads and writes of a
  socket that a signal (EINTR) doesn't end and whether its peer closed it (`utils/socket_io`), whether a process runs
  (`utils/process_alive`), a work posted to another thread's queue and waited for, given up
  for good if not started in time (`utils/posted_work`), keys by name (`utils/keys`,
  whatever the system) and their codes of macOS (`utils/mac_keys`), Objective-C calls
  (`utils/objc`), the boundary of callbacks of foreign code (`utils/foreign_callback`), what is
  done with an `Error` where the program can't go on (`utils/fatal`), the
  program's own log (`utils/app_log`), the path of a `file://` URL of Sciter's dialogs
  (`utils/file_url`), a short text made on the stack with numbers in decimal and hex
  and IPv6 addresses (`utils/short_line`), the size of some bytes as people read it, "113.9 MB", over it
  (`utils/byte_size`: MCP and the Payload's labels), standard streams a program started without
  (`utils/std_streams`), a serial port read with a timeout (`utils/serial_port`: 8N1 raw,
  a tty or a COM port), the serial ports there are now (`utils/serial_port_list`: `cu.*` of
  macOS without the system's own, the ttys of Linux with a device, the COM ports of the
  registry of Windows; no names of the devices), a temporary file with no name (`utils/anon_file`), what one thread fires
  to wake another out of `select` or `poll` (`utils/wake_signal`), archives read by zlib and the
  path of a file in one (`utils/archive/`, see Archives).
- `log_core/`: what doesn't depend on a format (LogMessage, LogFormat, filters, ByteSource,
  column layout, `transport`, `tcp_transport`, `uart_transport`, `udp_transport` (with `datagram_framer`), `stream_address`, `source_open`, `shared_source`, `stream_source` (a stream spooled to a file), `archive_source` (a file of an archive unpacked as it is read) and `temp_folder` (where their temporary files go), the values of the columns of a record (`column_values`: the one place the
  columns of a record are read as values to show; the log table writes the texts of its cells
  through it, `ui/row_cells`), the key of a record, what records
  are grouped by: `column_key` (the bytes of a key, `KeyBytes`: the values of some columns, or the
  template of the text and the values of the sender, as they are shown, a tag before each value
  and a length before each text, `writeColumnsKey` / `writeMessageKey`; two keys are equal when
  their bytes are, the hash of the bytes only picks a place; `messageText`, the one place that says
  which text of a record is its message, for the key and for the values of its places), the values of a condition as a model writes them:
  `condition_values`, the encodings of text logs, which one and UTF-16 of either byte order to UTF-8 by `utils/utf`: `text_encoding`); `log_core/text/` the base of the text
  formats.
- `formats/`: every format, one module (`formats/logcat.d`) or a package when it has several
  (`formats/dlt/`, `formats/can/`, `formats/syslog/`). `formats/registry.d` lists them.
  `formats/someip/` is not a format: SOME/IP messages as text and their payloads by the
  service descriptions of a FIBEX, for the network traces of DLT and the pcap format; `formats/net/` neither: a captured frame read layer by layer, for
  `formats/pcap/` (`.ai/knowledge/formats.md`, Packet Captures).
  `formats/descriptions.d` and `formats/fibex_xml.d` are not formats either: the walk over the
  files of descriptions a format decodes by and what its FIBEX readers share
  (`.ai/knowledge/formats.md`).
  `formats/generator/` is not a format: the test log generator, compiled only for the
  unittests and the `gen_log` tool (`.ai/knowledge/formats.md`, The Log Generator).
- `domain/`: documents, indexes, anchors, the files of an archive a log can be opened of
  (`archive_members`); `Records.columns` (of the format the records were
  given with); stores of records in memory for the tests of readers (`domain/index/test_store`,
  unittests only: a source that grows and may be lost, `RingMemory` of a stream's ring, `storeOf`); the time of a record in a time column
  (`domain/time_column`: `TimeColumn.find` by id or the first Time column, `log_core/column_lookup.firstTimeColumn`, why there is none
  as `NoTimeColumn`); the search
  of records by their time (`domain/time_search.TimeSearch`: in order or not, the first record at
  or past a time; on the axis, the first
  Time column, `axis`: `edgeTime` (of the first or the last record with a time of a run, `Edge`:
  its whole blocks by the summary, the records around them by `timeOf`), and `spanRuns`,
  the runs holding windows of time (`TimeInterval {first, last}`, both of its times in: a window [from, end) is
  kept [from, end - 1]), found by search only by a summary of
  records in order, `TimeRun.sure` where every record has a time; out of order the blocks that
  cross a window; without a summary all to check: no sample trusted), over the time summary
  of the records when it is of the column asked (`Records.timeBlocks`, the times by
  `Records.timeOf`, no decoding), over a sample and decoded records otherwise. What reads
  records by time (the record sets) calls it. `Records.growing` of a lease:
  more records could come after these when it was taken (bytes not split yet, a source not
  complete), taken by `RecordStore.lease` on the holder's thread, which polls the source: the
  one definition of a growing log. Knows formats only through `LogFormat`,
  `detectFormat` and the interfaces a format may add, asked by a cast (`PartedFormat`,
  `TransferringFormat`, both a `MarkedFormat`; `TimedFormat`, and of it `ScanTimedFormat` and `DatedFormat`).
- `log_algebra/`: the engine of the record sets (`docs/stories/record-sets.md`, being built
  by the stages of its plan): pure D, no JS, Sciter or MCP. Its values so far: `LogRef` (a
  document and its generation, no lease) and `LogReading` (with the length of the log then, its first record left
  (`first`: the head of a stream goes, `heldBy` cuts the numbers of a set by it), the
  clock of the log (a set keeps none: its numbers hold by any clock, and whatever reads a time
  asks the log for its clock now) and whether the log was growing),
  `numbers` (`RecordNumbers`, sorted and each once, written out or as runs (`Run`, counted:
  `at` and `rank` by a binary search; every record of a log is one run); `NumberCursor.advance`
  leaps by an exponential search; `unite`, `intersect`, `subtract`, `complement` take either
  form and give the lighter one; `cut`; a slice shares the array of its set), `spans` (`Span` of one log with its records as `first` and `length`,
  [first, first + length), so that a span of none can be written; `last()` and `records()` (a
  `utils/interval_set` `Interval`) are for a span with records, and the script's span has no `last`:
  one way to say it; and the parts its computation puts beside them: `SpanTime`, in the log's own time
  (no clock: put on the axis when compared; `known`), `Block` (`SpanStatus`, `depth` of a nested
  block; `Block.init` for a run by gaps); no key: `SpanSet` keeps the `Key` it was made by, nested
  spans apart and the reading of each of its logs (`withSpans`: some of its spans, its readings
  and key kept), `mergedIntervals` joins them), `table` (`Table` of typed `Field`s, a `Cell`
  may be a set, never spans (no operation gives a table of them: the variant made every cell
  224 bytes); `total`: the rows of the list it is a page of (`topMessages` with `from`), its own rows if it is no
  page, the answer of MCP says it; `TableBuilder`; immutable, as every value: it may go to another thread),
  `computed_records` (`ComputedRecords`: numbers with the reading of their log, of no clock, `bytes` its weight, `compacted` in memory of its own: a cut of a written-out set shares the array of the whole), `value`
  (`Value` = `Caveated!Datum`: one wrapper of caveats outside records, spans, windows of
  time, a table, a scalar; `Scalar` with `NoValue`, the null of a question that has no answer
  for the data; `toValue` makes one of what an operation gives: a `Nullable` without a value
  is `NoValue`; `Real`, a number with a fraction a program computed; `bytesOf`, `logsOf` (the
  `LogRef` of a set or a record, of the sets of a table; none for a value of its own and for
  windows, which are times), `readingsOf` (the snapshots of the records a value holds, none for windows:
  `run_script` notes those of what a field of the investigation read as it was kept, and names no range of a log past them,
  `mcp/tools/script_logs.keptRead`; a set kept with its query goes on with its log and bounds none),
  `compacted` of a value kept by a caller: sets, scalars, tables and windows, their sets compacted
  (`Table.bytes`), spans by `Span.sizeof` and their readings (an empty set of spans keeps the log
  it was found in: `SpanSet.of`), windows by their
  intervals and readings; `operations.rebound` of a table
  rebinds each set of its cells, of spans each reading like a set (generation, `mayGrow`:
  undecided, records gone from the head marked; the spans as they were, the operations cut what
  is gone)), `key` (`Key`: none, columns, or a group extracted from the opening and
  the closing record, checked when made; `compile` against a log's columns and clock → `CompiledKey`,
  the bytes of the key of a record as an opening and as a closing one, `log_core/column_key`: the
  values as cells show them, a time on the axis; two keys are one when their bytes are, a hash
  never their equality), `core_error` (`CoreError`; `CoreException` inside,
  made by `badArgument`, `internalFault`, `logClosed`, `cancelled`; `coreErrorOf` turns the
  errors of the layers below into one: a text for the window by the kind its caller gives, it
  may mean a wrong argument or a log no longer there); `log_ref.sharedReading` (the reading
  of a result of two values: one log, one generation, whatever their clocks and of none, the later
  first record and the shorter snapshot);
  `clock` (`LogClock`: how the time of a log is read, a `TimeKind`, none: as its time column;
  the offset to the common axis; checked; `aligned`: one log, or both UTC or checked; `zoned`, the
  clock of a zone given, `zoneMinutes` read back, `takesZone`: a log of UTC or a local time with a
  year);
  `caveats` (`Caveats`: logs related by clocks not aligned, a flag of days or years counted apart, a flag of records left undecided,
  logs whose head was gone (`trimmed`: every record of such a log, or a set that lost records since);
  `Caveated!T`, a value with its caveats beside it: what every operation of `operations`,
  `time_operations` and `span_operations` takes and gives (`Caveated!ComputedRecords`,
  `Caveated!SpanSet`, `Caveated!TimeWindows`, `Caveated!Table`),
  joining its operands' (the values themselves and `LogSource` know none; a set in a cell of a
  table has none: the table's cover it); the exact type of an operation says whether it always
  answers (`Caveated!Number`) or may have no value (`Caveated!(Nullable!RecordRef)` of `at`
  past the end, `rank` of a record not in the set)); `plus` of
  `clock`: times and durations added saturated; `clock.axisClock`: a clock read as the first Time
  column of a log (`LeasedLog`); `LogClock.bootTimeOnly` and `valueTime`: the one decision whether a
  time a value gives is on the axis of dates or since boot (a log whose time is since boot, no boot
  of its device given): `histogram`, `durations`, the start of a span in `spans.at(k)` and in the
  answer of MCP, `firstTimeUtc`, `timeExtentUtc` and `timeRange` of a program; `time_windows`
  (`TimeWindows`, a kind of `Value`: `TimeInterval`s of the common axis, joined where they
  overlap or touch; a program and the model see each as [from, end), `upTo` and `endOf` turn one
  into the other, `inOwnTime` lays them on a log's own time (an end of the axis stays an end of it), a window of `around` [t - before, t + after), one of a span ending a microsecond
  past its last record (`through`: a time the model sees and gives back as it is, on the grid of
  microseconds; the relations of spans keep a span from its first time to its last), with the
  readings of the logs that made them, by the clock they were made by: `within` refuses them,
  `logClosed`, once the clock of such a log changed: times found before a zone is given stay as
  they were; windows of a log no longer open are taken as they are, and of an open one only its
  clock is asked, `LogSources.outline`); `time_join` (`nearestOf`: the nearest records of a set at or before and at
  or after a time, a record not its own: neighbours, clock offsets, later ASOF); `log_source`
  (`LogSource`: reading, columns, `reclock` (its time read by another clock from then on: a zone
  given in the middle of a program), `scanTree` and `countTree` of a tree of sets (with a limit and a
  `Direction`, named by the operation of the script that scans; what the run has computed in a `TreeCache`);
  by time on the axis, the
  log's own time: `inTimes` (windows in order and apart, else `internalFault`), `timesOf`
  (`TimedRecord`), `group` (`RecordGroups`: one fold, keys told apart by their bytes in a
  `KeyTable` a block, merged in order into one: groups numbered by their first records, the cells
  of a key read back from its bytes after the fold (`cells.keyCells`) of the groups the caller
  chooses (`CelledGroups`: `changes` the messages of 3 records or more, `topMessages` none; null: all), the bytes
  of each key told (`RecordGroup.keyBytes`), with `GroupKeep.records` the
  group of each position of the set (`groupAt`, a `grouping.GroupMark` for no key or not decoded)
  in one array the blocks write at their positions (`foldRecordsAt`) and their merges renumber),
  `timeCounts` (`TimeCounts`: the records of a set a step of time from
  an origin, `utils/time_steps.stepOf`, by `foldTimes` into a `GroupTable`, no record decoded;
  those without a time a count), `rowsOf` (`RecordRow`: a row of cells a record of a set, made
  by a delegate on the threads of a fold from the record decoded, given in the order of the
  numbers), `placesOfKeys` (`KeyedPlaces` a key of a grouping, by its bytes as `keysAt` reads them: the records of the set
  of that key and the places of the templates of their texts summed up, `log_algebra/utils/place_values.MessagePlaces`,
  in one fold, a block finding the key of a record in a `KeyTable` of the keys asked, looked into from every thread;
  the first keys alone within a budget its caller gives, weighed as its growth is told, the last ones left out when
  the merges go past it, the first one kept whatever it takes; the text of a record is `column_key.messageText`, as
  for the key of a message), `keysAt` (`KeyAt`: the keys of some records by number, each read alone, the bytes
  read told as growth; one the log no longer holds, of no key or not decoded, not found), `inOrder` (by the time summary only), `edgeTime` (of the first or the last
  record of a set with a time: its runs by `TimeSearch.edgeTime`, written numbers one by one;
  the last below a record is `edgeTime` of `ComputedRecords.allBelow`), `timeExtent` (`TimeExtent`:
  the least and the most time of a set, exact: the whole blocks of the time summary within its runs
  by the summary (`TimeBlocks.wholeBlocks` and `extent`, however far behind it is: `time_search.blocksOf`),
  the positions around them (`summary_positions.PositionsLeft`, segments of the set's positions, its
  numbers not copied) in one `foldTimes`; with the reading it read: a record of a lost file read is
  `logClosed`, an answer by the blocks alone stands);
  `LogSources`: the logs of an evaluation by document), `evaluation` (`Evaluation`, the
  `LogSources` of one evaluation: each log leased once, when first asked for, by the caller's
  `LogOpener` (a lease taken with the time summary asked for, its generation and the clock the
  caller keeps for the log, `OpenedLog`; it throws only a `CoreException`), held to `close()`
  by the owner
  of the evaluation: one snapshot per log for every operation until `release`, which lets every log go
  before a wait of the program (the next `of` reads it as it is by then; one read anew since is
  `logClosed`); before a lease a log is described once
  between releases (`LogDescriber`, `outline`), its clock may be given (`reclock`); `TestEvaluation` for the
  unittests), `leased_log` (`LeasedLog`: a `RecordsLease` taken with its generation by the
  caller, scanned by `scanMatches` (by time: `TimeSearch.spanRuns` and `foldTimes`, records of
  runs not sure checked by `timeOf`) on the `ScanResources` of an evaluation: a pool of its own (or `turns`: the scans of AI agents run in
  portions, each on the pool of its own turn of `mcp/agent_scans`; `utils/parallel_scan` `ScanTurns`/`Portions`),
  progress, cancel, and `grown`: the passes that build a value a record or a group (`group`,
  `timeCounts`, `timesOf`, `keyedTimesOf`, `mark`, `rowsOf`, `placesOfKeys`, `keysAt`) tell it their growth (`PassGrowth`:
  groups, rough bytes) after each block, on the thread of the pass, and stop as for a cancel on
  false; `group` tells too before the fold what it is about to take (4 bytes a record, `ofRecords`: the refusal
  then suggests `distinct()`) and after it the cells it is about to make (`cells.keyCellsWeight`): what the pass builds itself, not what its caller makes of it
  (the layout of `groupNumbers`, the rows of a table). The engine keeps no limit: the caller weighs the growth (`ScriptStop.grown`); a scan holds its own copy of the lease; a scan cut short is no error at
  its limit, `logClosed` for records lost or closing or the log let go by `close`, `roomNeeded` for a
  lease asked for its room (`Records.yields`), else `cancelled`), `predicate` (`Predicate`, a description: and, or, not over conditions
  (`ModelCondition`) and regexes of the portable dialect, checked when made and again by
  `compile`, which resolves it against a log's columns into `CompiledPredicate`, a
  `LogFilter`: the cheap checks first in and and in or), `record_node` (`RecordNode`: a set of records of
  one log described, not computed: leaves (every record of the log, of no snapshot; the numbers of a
  computed set, frozen, with its reading and caveats), `where`, and, or, minus, `range` (numbered
  [from, to)) and `sliceByCount` (`count` records by position, from its start or end: a barrier; `slice`
  over it by positions [from, to), as an array's). A node knows
  its log and generation only, so a tree runs on a later reading of its log and finds what was written
  since. A frozen set is a list of records and cuts nothing but itself: the reading of a tree goes as far
  as it can have records (`node_reading.readingOf`: and the less, or the more, minus the first side);
  `node_reading.caveatsOf` says what the operations over computed sets would have marked in the result, and the
  records gone of a frozen set asked as it is or cut. For a wait: a range of the set from the record waited from
  (never counted as built on it, run with `TreeCache.ofTail`, which computes no shared set whole),
  `node_reading.mayGain` and `RecordNode.sliced` (what can be waited for)) and the run of a tree: `node_scan` (`node_bind.bind` to the reading and the
  columns, a chain of `where` bound as one filter, then `scanNode` (all numbers, or the first or last few)
  and `countNode` over blocks of the numbers; the stretch the numbers of a tree can be in is run only),
  `node_plan` (a bound tree, `BoundNode`, planned once: the candidates, the numbers it can have by its sets
  alone, and the check of a candidate, one formula of its filters and of membership of sets; joins of one
  kind are one term and their sets one set) and `node_block` (a block computes its candidates and runs the
  check on each, `BlockRun`: a record is read only if no set rules it out, and decoded once; of the filters
  of a join the one that settles it more often is run first; a check of one filter, or of a set or a filter,
  is a loop of its own). In `node_scan`
  `runNode` / `countRun` are what a run asks (the tree bound and what is computed apart decided by `node_bind`'s
  `Binder`; `node_scan.computed` computes it): a node more than one node was built on and a slice are
  computed first (the nodes are immutable; how many each is built on is `node_uses.NodeUses`, each edge counted
  once: of a program, every set it makes a value of, `ScriptRun.uses`, given to each `TreeCache` of the run;
  otherwise the cache's own, of the trees it is asked about), once for the run (`TreeCache`, a module of its own, `log_algebra/tree_cache`, so that `log_source` passes it along without the engine; the sets it keeps, their room and the order they give way in are `kept_sets.KeptSets`), unless it reads records, is no slice and the whole tree
  can have a few records only (a sixteenth of the log at most, in all the trees the node is left in): then
  it stays in the tree, nothing of it cached; a node asked for a part of twice is computed whole; a set past
  the room of the cache (`TreeCache.allow`: what is left of the program's memory, the sets kept for asking again
  counted as room) is not kept and stays in the tree, but for the set asked whole; past the program's memory the
  sets kept for asking again are dropped (`TreeCache.shed`, but those lent to `snapshot()` and the one asked),
  so the cache never ends a program; one of no `where` that may have no room is not computed apart, nor is one
  built on several sets of no room one on another (`Binder.tries`); what a slice took is remembered for the
  one question (`NodeScanEnv`), in the cache's room or not; a
  tree of no `where` is told by its numbers, each node of it made once however many ways it is reached, no record
  read and no turn taken), `operations` (eager: run at once
  over computed values, what a script's set is once computed; no state of their own:
  `rebound` (a set kept from an earlier evaluation as this one reads its log: another generation
  is `logClosed`, another clock is none (a set keeps no clock), the records before the first left are cut and marked, undecided if the log may have
  grown past it), `all` (one run) asks the `LogSources` for the log it is given; the algebra of one log, `within`, `below` / `after` / `before`, slices and positions
  are pure; a set is a list: unite takes the longest snapshot of its operands, intersect the shortest,
  subtract the first one's; `unite` / `intersect` / `subtract` / `complement` of computed sets are under
  `version (unittest)`, for the tests alone: what the trees of `node_scan` are held to),
  `cells` (`columnFields`, `columnCells`: the values of the columns of a record as cells,
  `values.<id>` a field (`columnFieldPrefix`; a row of a program and of an answer has them under `values`, as a
  record: `columnOfField`), typed by the kind of the column (a time since boot a duration), times on the axis by the clock, read back
  from the bytes of a key, `keyCells`: `column_key` is the one writer of values as shown), `grouping`
  (`Grouping`: by columns, a group of an expression (a `Key` in one role) or the template of the
  text with the columns of a sender `per`, checked when made; `compile` → `CompiledGrouping`:
  `keyOf`, the bytes of the key of a record, and the fields of its cells; `groupNumbers`, the
  records of every group laid out from the group of each position of a set and
  its numbers, one buffer, and `keylessNumbers`, pure),
  `aggregates` (`count` of records or spans, the log not read; `groupBy` / `distinct` by a
  `Grouping` (rows by first records, the records without a key a last row of no key; `distinct`
  keeps no records), `topMessages` (templates, the most or the least, ties by first records; a page of that ranked
  list, `TopPage`: from a rank, the rows within a budget, one at least, `Table.total` the messages in all; one path:
  the ranking of the set, a count, a first record and the bytes of the key a message (`RankedMessage`), found in a
  `log_algebra/message_ranks.MessageRankings` its caller gives (by the set, its reading, `log_ref.sameRecords`, and
  the digest of its numbers, `RecordNumbers.digest`: none of them held; `per` and the order) or counted as `distinct` counts, no record kept, no cell made, and kept there; then the page cut by the
  ranking to what is within the budget before a key is read, the keys of its messages read from their first records
  (`keysAt`), and a second pass, `placesOfKeys`, for the records of those messages and `filled` and `varying`: the
  values of their places put back, the places of many values, the last messages left out past the budget; the cells
  made of the keys of the rows kept. The script gives the page the bytes a pass may build, so that a page too big
  comes short, not refused. A ranking found whose first record of the page is gone (the head of a stream) is counted
  anew, once, as one counted whose first message is gone; the page ends before a message gone, so that `from` plus its
  rows is the next `from`; the weight of a row before its key is read is `log_source.keyedRecordsWeight`. MCP keeps one per
  investigation, `ScriptHost.ranks`, within a budget, the one asked for longest ago going first), `extract` (a row a record with the group found),
  `histogram` (steps of the axis from an origin, by `timeCounts` in the log's own time; of a log
  of a time since boot, the start of a step since boot, a duration, as `cells.columnFields`),
  `firstTime` / `lastTime` (`Nullable!Moment` by `edgeTime`), `timeExtent` (`MomentExtent`: the
  least and the most time by `LogSource.timeExtent`, and the records of the log read, [from, end)), `materialize` (a page by `sliceByCount`,
  read by `rowsOf`), `sortBy` (stable, no value last) and `slice` / `sliceByCount` of a table, in memory; no
  limit on an aggregate that needs every record: a cut one is a wrong answer),
  `log_algebra/utils/key_table` (`KeyTable`: keys by their bytes, exactly: the hash only picks a place;
  numbers from 0 in the order keys come, counts, first and last items (in order only when items
  come in order: `blocks` merges its two scans into one for the numbers); `merge` of a later part
  gives its numbers in this table; memory of its own, malloc, its bytes in an arena of blocks;
  the utilities of the engine only live in `log_algebra/utils/`), `log_algebra/utils/place_values`
  (`PlaceSummary`: the first 8 distinct values of a place of a template, their counts, the least and the
  most of numbers; `MessagePlaces`: the template of the first text cut at its places, the summaries,
  the texts of another count of places left out; blocks merged in order; `filled`, `varying`),
  `time_operations` (`range`, `window`, `around`, `within` of windows, `precededBy` /
  `followedBy` / `notPrecededBy` / `notFollowedBy` with `Verdict` and the undecided flag
  marked, `y` read only in the windows of `x` (`inTimes`) when `x` is small for it
  (`recordsAWindow`) and its log in order by the time summary, `clockOffsets` → `Caveated!Table` (the caveats of its operands, of its own only `datesCounted` (days or years counted from each log's first record): it is
  what aligns the clocks): times put on the common axis by the clocks of the
  evaluation, a record without a time in no result), `span_operations` (`blocks`, `gapRuns`,
  `unclosed` / `orphans` / `overLimit` / `atDepth`, `slice` / `sliceByCount`, `starts` / `ends`, `spanWindows` (the
  windows of time of spans), `durations` (its start by `LogClock.valueTime`; the time of a span
  on the axis for the relations and the windows in one place, `axisTime`; the caveats
  of its spans; with the key of their set, its cells as groupBy has them, read by `rowsOf` from
  the first record of each span, of a closing alone by the closing expression),
  `overlapping` / `containing` / `during`: a log scanned once into a small table of marked
  records, `LogSource.mark` (`MarkedRecords`: the filters that matched, the numbers of the keys
  in a `KeyTable` of the caller, the time, of the shorter reading; `blocks` marks its openings and
  closings in one scan with two filters: bit 1 and bit 2 of a row) or `keyedTimesOf` (the time and the number of the opening key of
  each record, keys numbered by first records: `gapRuns` by a key), the spans built by pure
  functions over the numbers of keys, their state in arrays by number: `blocks.pairBlocks` (by a
  stack a key; anomalies of the log are statuses, never errors), `gap_runs.gapRunsOf`,
  `span_relations` (sorted once and searched); `within` over a block takes all the records of
  its run, of other keys too: the records of its key are a `where` by the key's columns over
  it; "undecided" when the log may grow past the value, `log_ref.mayGrow`). `LogSource` grows
  by a method per kind of fold (`scan`, `inTimes`, `timesOf`, `mark`, `keyedTimesOf`, `group`,
  `timeCounts`, `rowsOf`, `placesOfKeys`, `keysAt`; `edgeTime` and `inOrder` by time), not one `fold`: a template fold
  doesn't go into an interface. Besides the folds, a rule over what its passes gave (`changes_news`) has
  `stopIfCancelled` (stopped as a cancel stops a pass) and `willBuild` (its room told before it builds it, as a
  pass tells its growth: refused, it stops as such a pass).
  `changes` (what started, stopped, changed of the messages of a set, silent, paused, restarted of its
  programs) combines folds rather than adding one: `group` by program and process and by template, both
  with `GroupKeep.records` (the program of a message by the position of its first record), and `timesOf`;
  what the passes gather is `changes_gathered` (`Gathered`: tallied, joined, walked; `Quiet`: the rule of
  `gap_runs` kept as it goes, a gap of its own a program; `ProgramTemplate`: a template of a program against the
  rest of it, the two-sample test), read by pure rules, a module each: `changes_news` (started, stopped; the
  others near a message by sorted edges, its kin worked out once in groups of templates a word apart (one
  sorted array of a hole a word, a group a run of it, a large group by its sorted edges), no pair of all the
  messages nor of a group weighed; `willBuild` before, `stopIfCancelled` as it goes), `changes_changed`, `changes_quiet`
  (silent, paused, restarted); `significance` and `pace` once, in `changes_gathered`.
- The API of a program keeps one shape and one name for one thing (`docs/stories/top-messages-pages.md`): a range of
  `from`/`to` excludes `to`, of `first`/`last` has both (`Span {from, to}`, `TimeInterval {first, last}` of D too);
  intervals of records are pairs `[from, to)` as arrays (answers, `add_finding`, `recordsAt`, `tab(id).selected()`); the values
  of columns are under `values` (a record, a row of a table, an answer); a duration is named so (`durationMs`,
  `timeoutMs`) and given in milliseconds, in a condition too; an old name stays only as a form models write (`neq`,
  `gte`, `lte`), and a rename keeps its reason in a comment.
- `log_script/`: the programs of AI over the record sets (`docs/stories/scripts.md`, being
  built by its stages; `mcp/tools/run_script` calls it): pure D over `log_algebra` and QuickJS-NG (the DUB
  package `quickjs_ng`), no MCP, sessions or output. `script_run` (`runScript`: the body of a JS
  function on a thread and a runtime of its own, answering what it returns with the
  caveats of all it asked, or a `ScriptError`), `script_result` (`ScriptResult`: any structure of
  arrays and objects, its leaves values of the engine, texts and booleans; what is answered, kept
  and read back as a field of the investigation; its weight, logs and compaction; `packed`: a field keeps each array and
  object of plain values (`isPlain`: texts, booleans, null, numbers) as one node of JSON, `packedArray` or
  `packedObject`, written by `script_result` alone (the names in their order) and parsed by `script_kept`, never in
  an answer; a set that may gain records carries the
  query it was found by, `RecordNode.rebuiltWith` of its tree with the queries kept it was built on in place of their
  sets of the run), `script_return` (reads what the
  program returned into it before the program ends, its sets computed; refuses what can't be a
  result, with the path to it, and cycles; a field of the investigation by the same `Walk`, its own texts, `fieldResult`; the
  `Snapshot` of a field read, D values alone, that `unchanged` compares it with), `script_api` (what a program calls; a record set of a program is a
  `RecordNode`: a method that gives a set builds on it, one that gives a value runs it (`force` all of
  its records, `counted`, `recordAt`), `set.snapshot()` is the one way to fix it; a predicate is checked
  against the columns where it is written; a set returned is run before the program ends, under its
  limits; every call
  goes through `guarded`: a wrong argument may be caught by the program, any other error ends the
  run past every catch; the place of an error of an operation is moved to its call, `aimAtCall`:
  QuickJS places it on the last call among its arguments), `script_kinds` (the time, the record and the table of a program and the
  calls that give them, through the same `guarded`; `toJSON` of its classes: a time as UTC text, a
  record as `{log, record}`, a value of many records a wrong argument), `script_stop` (`ScriptStop`: the time and the cancel of a run, the room its logs
  need back (`roomWanted`, asked after the cancel: `ScriptLogs.yields` of `mcp/tools/script_logs`, any lease of the
  run whose ring of a stream asks its room, read without a lock from a snapshot), and the limits of
  the passes of the engine (`passGroups`, `passBytes` of `ScriptLimits`): `grown` past them stops
  the run for memory and keeps the growth for the error; for the scans of the evaluation too; `endProgram` when the program has ended: what renders its answer
  is stopped by a cancel only, a log of the answer by its own ring), `script_limits`, `script_error`. A stop is kept: the handler of
  the interrupt and `halted` ask for the next check (`JS_RequestInterruptPoll`), because a
  promise turns an interrupt into a rejection; the stop is looked at after the program too. A
  string of a program is measured before it is copied to D (`stringBytes`) and counted in
  `valueBytes`.
  The global `investigation` (`log_script/script_investigation`) is the investigation of the run: its fields those the host keeps
  (`ScriptHost.investigation`, `InvestigationHost`: delegates, `log_script` knows no store, MCP, session or version). A field is
  an accessor read once, as the program first asks (`readField`: it becomes a plain property, its `Snapshot` taken;
  the state of each field is D's, `FieldState`); what the program wrote is told at its end (`investigationWrites`, in
  `ScriptOutcome.writes`): a field assigned before it was read, one read that changed, one deleted or undefined; a
  value no field keeps refuses them all, the program still answering. A value kept is read as it was
  (`log_script/script_kept`, `keptNode`): a set is judged by the log of this run when read
  (`log_algebra/operations.rebound`, through the run's own evaluation: its lease, its generation); one kept
  with its query is that set united with its query over the records written since (`RecordNode.tailOf`:
  every `all` of the tree narrowed to them, so a node built on twice reads them alone; made once a run,
  `KeptQueries`), or the query alone if it is cut by a slice; such a union stays in the tree, its other side
  shared in its place (`node_bind` `computedApart`: computed whole, the numbers kept would be copied), and its
  caveats are the query's, not those its program had; it may be `KeptQueries.steps` deeper than `setDepth`,
  a record by `operations.reboundRecord` (its generation; gone from the head: null, trimmed), a
  number, a time and a table of values as they were, a table of sets rebound set by set; the sets and tables it gives count in `valueBytes`.
  `set.slice(from, to)` pages a set, as an array's slice (below 0 from the end). Stage 4: `set.at(k)`, `set.select(columns)` (a
  table, `tableRows` rows at most, the log's columns at most; a time since boot a duration:
  `cells.columnFields`), `set.firstTimeUtc()` / `lastTimeUtc()` (a time
  of the axis, an object whose `valueOf` is milliseconds (`log_algebra/value.milliseconds`): `t2 - t1`; null for a log whose time is
  since boot alone), `set.timeExtentUtc()` (`{min, max, first, last}`: the least and the most time, exact, and
  the first and the last record of the log read, not of the set: what tells the model the log grew or lost
  its head; null for a log whose time is since boot alone), `firstBootMs()` / `lastBootMs()` (a plain number of a log of time
  since boot, or by its column of a time since boot: `log_core/column_lookup.bootDurationColumn`, the
  timestamp of DLT, read by a `where` of the column (and a slice for the first or the last) and one cell
  of `materialize`, no operation of its own; `timeRangeBootMs` likewise, [from, to), both bounds up to whole units of the column),
  `isTimeComparable(a, b)` (`log_algebra/clock.aligned`; `LogClock.utc`). Time slices given by
  two times (`timeRange`, `timeRangeBootMs`, `timeWindow`) and the windows
  of `around` are [from, to), and so are slices by record numbers (`records(from, to)`): one rule in the
  whole API. Lists of records, in and out (`add_finding`, `list_findings`, the intervals of a record set
  answered, "Selected:" of `list_tabs`), are `[1200, 1211), 1300` (`utils/interval_set`: an
  interval is written half-open, inside it stays closed; the dash, a lone `[a, b]` and a list in brackets
  are refused with the form to write; `add_finding` reads what models write: a pair `[a, b]` and a JSON
  array of pairs `[[a, b], ...]` as [a, b), as the data of the answers writes them and models copy them
  (`docs/stories/script-api.md`), and a text quoted once more: `mcp/tools/finding_tools.intervalText`). Names say it: `from`/`to` a half-open slice, `first`/`last`/`length` and
  `min`/`max` take their bounds in; only the bounds of a check of values (the filter's `range`,
  `col().range`) take both. The distance of `precededBy` and the like takes in its bound. A plain
  number or null made of a value hands its caveats to the run (`ScriptTally`). `script_logs`:
  `openLog(path[, format])` gives a log (`Log`, `JsLog`), not a set, once the host opened it
  (`ScriptHost.openLog`: its format detected, or the format of that id), `openLogById(id)` once the host took
  it (`ScriptHost.openLogById`: a tab of the user, a log of an investigation); a log is a value of the answer and of the
  fields of an investigation (`ScriptResult.Kind.log`, kept by its id). `script_tabs`: `tab(id)` (`JsTab`) reads a tab
  of the user through `TabHost` (`ScriptHost.tabs`): `filter()` the predicate of its rules
  (`Predicate.rules`, compiled as the window's filter by `RuleFilter`), `selected()` and
  `anchored()` the intervals of the records selected and anchored as pairs [from, to) (`TabHost.selection`, `anchors`:
  `UserTabs.intervalsLimit` at most, `hasMore` past them), read once a run (`ScriptRun.tabSelections`,
  `tabAnchors`: a snapshot), and `active()` the record of the current row (`TabHost.current`); numbers
  only, the log not taken. `log.recordsAt(intervals)` (`script_logs`) makes any intervals a set of the log, a
  balanced union of ranges (a selection cut is told by `hasMore` of the array alone, no caveat follows the set).
  `script_attachments`: `log.attachments()` (an array of plain objects, `AttachedFile`, the fields known only) and
  `log.openAttachment(id)` (a log of the investigation) through `AttachmentHost` (`ScriptHost.attachments`), as `script_tabs`
  through `TabHost`: `log_script` knows no catalog of a document and no MCP. The log is asked about at once (`LogSources.outline`, a log
  not open stops the program there) but not leased: a description takes only its columns and
  clock (`LogOutline`, a node of a log not read is of no generation), the snapshot is taken by the
  first value (`LogSources.of`); `log.waitLoaded` / `waitRecords`
  (`ScriptHost.waitLog`), and `log.loading` (`ScriptHost.loading`). Every wait of a program, these and
  `set.waitFirst` (`script_wait`, which then looks at the records written since only), first lets the logs
  go and drops what was computed of their sets (`script_api.letLogsGo`): the program sees them anew after
  it, the values it has stay (a `snapshot()` that is a slice of a bigger set's numbers
  (`RecordNumbers.isPart`) is a copy of its own, so that set is let go); its records are `log.records()` (or `records(from, to)`,
  one check with `set.records` in `script_sets.numbered`), its properties its methods (`id`,
  `count` as `records().count()`, `growing`, `firstRecordNumber`, `columns` (with the `values` of a level
  or an enumeration) and `timeKind`, named by `log_core/log_format.columnKindName`, `log_core/log_message.timeKindName`),
  and a method of a set called on it a wrong argument that says `records()` (`setOnlyMethods`, held to
  the class of a set by a test); `set.log()` is the log of a set; a log returned or written as
  JSON is refused. `log.setTimeZone(minutes)` gives the log the zone its times are written in
  (`LogClock.zoned`; only a log whose clock `takesZone`), told to the host
  (`ScriptHost.zoneGiven`, a delegate) before the log reads its times by it (`LogSource.reclock`:
  from then on); `log.timeZone()` reads it (`LogClock.zoneMinutes`). Whatever a program reads a
  time or a clock of (`isTimeComparable`, `firstTimeUtc`, `timeExtentUtc`, `firstBootMs`, `timeRange`) asks the
  log for its clock now (`script_api.clockNow`): a set keeps none.
  `script_sets`: the methods that give a set of the same log, each one call of
  `log_algebra/operations` or `time_operations.range` (`firstWhere` / `lastWhere`, `union` / `intersection` /
  `difference`, `after` / `before`, `records` (none: the set itself), `indexOf` (−1 if not in it), `timeRange` / `timeRangeBootMs`); a record
  of an argument is a record of the set's log or its number, a time a `Time`, milliseconds UTC or
  a `Date`. What the engine checks (sets of two logs, bounds out of order) is checked there only:
  `guarded` names every error by the call of the program (`union`, not the engine's `unite`).
  `script_tables`: the aggregates of a set (`groupBy` / `distinct` by a key of a column, columns
  or a regular expression and its group; `topMessages`, `extract`, `histogram` from the first
  record of the set or an origin) and the methods of a table (`count`, `at`: a row an object of
  JS, a set of a cell a `RecordSet`, a time a `Time`, a duration milliseconds; `sortBy`, `slice`).
  A time of an argument (`momentOf`, `bootNsOf`, `nsOf`), the columns of an argument (`columnsOf`),
  the bound of rows of a table made of every record (`withinTableRows`: `select`, `extract`)
  and a table of rows made anew (`tableOfRows`, its array of rows counted) are in `script_kinds`.
  A field read rebinds a table of sets like a set (`operations.rebound`, through
  `log_algebra/table.withSets`; `eachSet` walks the sets of the cells for `logsOf`).
  `script_changes`: the global `changes(set, {per, top})`, one call of `log_algebra/changes` (what
  started, stopped, changed of the messages, silent, paused, restarted of the apps (the values of `per` under
  `row.values`): three passes, the
  groups by template, program and level and by program and process (`LogSource.group`), the times
  (`timesOf`), judged by pure rules), its rows plain objects of JS; it was JS of `script_library` until
  2026-12-19, which keeps the forms of JS (`familiarForms`) alone: a table and a record set as arrays
  (for...of, spread, `map`, `filter`, `find`, `findIndex`, `some`, `every`, `reduce`, `forEach`, `flatMap`,
  `length`, `toArray()`, a new array each time; a table's `rows` built once and kept on it, a change of that
  array its own), a record's values kept once read (`r.values`) and its row
  (`r.row`), a time with the methods of a string over its text, and a property a set, a record or a table
  lacks an error saying what it has, the nearest names it has, the value that has the name and the column of a
  record of that id (a `Proxy` under their prototypes; `then` stays undefined); `at(-1)` and
  `slice(from, to)` counted from the end below 0 are the engine's own (`script_api`), as an array's. Where an
  argument may be of either shape, the engine takes both: a column as its id or `col(id)` (`columnIdsOf`),
  `text()` a regular expression or a string as it is (`Check.Contains` in the text of the record), a regular
  expression `re()` or a literal of JS `/…/` (its `source` and `flags` read as re's, by the portable dialect:
  `regexOfValue`), a predicate one too or a regular expression as the predicate of the text (`predicateOfValue`);
  `set.first` / `set.last` the numbers of its ends, as `JSON.stringify` of a set (`{count, first, last}`) and a row have them
  (a call of one by its old name, `first(p)`, gets a hint: the old names are data of `script_sets`, `renamedSetMethods`,
  which `script_run` applies to the call at the place of a TypeError, never by the text of the error), a
  number not finite an answer of null; options are plain objects (`optionsOf`). Other names of levels and
  labels are of the filters (filters.md).
  `script_times`: time across logs, each one call of `log_algebra/time_operations`: windows of time
  (`around`, the global `timeWindow`; the class `TimeWindows` of `script_kinds`, its methods `count`, `at` and
  `slice` here, a part made anew by `TimeWindows.of` with every log of the windows; their times counted in `valueBytes`), `within`, the neighbourhoods (`precededBy`, `followedBy`,
  `notPrecededBy`, `notFollowedBy`; `{undecided: true}` is `Verdict.undecided`), `clockOffsets`
  (a table). Windows are answered (`mcp/tools/script_answer`: each kind of value by `mcp/tools/script_answer_kinds`, an array or an object by `mcp/tools/script_answer_structure`; its rows by `AnswerRows` like those of a
  set and a table) and kept in a field of an investigation like every value. An option true or false of a
  call is read by `script_api.flagOf`.
  `script_spans`: spans, each one call of `log_algebra/span_operations` (`blocks` with
  `{key, group, column, maxSpanMs}`, `gapRuns`; the class `SpanSet` of `script_kinds`, `JsSpans`,
  its spans counted in `valueBytes`: `count`, `at` (a span a plain object of JS: from, to (its records [from, to)),
  startTime a `Time` or milliseconds since boot, durationMs, status, depth; `Span` of D is `{from, to}` too), `slice`, `unclosed`,
  `orphans`, `overLimit`, `atDepth`, `starts` / `ends`, `durations` (refused above `tableRows`),
  `overlapping` / `containing` / `during`, `windows`), and `withinSpans`, the branch of `within`
  `script_times` takes for spans (refused for spans of another log, with the hint to `windows()`).
  The key of `groupBy`, `blocks` and `gapRuns` is one parse, `script_kinds.keyOf` (its regular
  expression, group and column `regexKeyOf`, `extract`'s too; a grouping of a key
  `Grouping.byKey` (`log_algebra/grouping`)); the options of every call are checked by
  `script_api.optionsOf`. A set of spans of a program is of one log (`SpanSet.onlyLog`, an internal
  fault else); its answer (`mcp/tools/script_answer.valueAnswer`) reads the clock of that log from the
  evaluation of the run (`ClockOf`: the answer is written before it is closed); it is kept by
  in a field like a set and read again (`operations.rebound`).
- `mcp/`: the core of the MCP server (`docs/stories/mcp.md`): a session over a stream of
  JSON-RPC messages (`mcp/session`, `mcp/json_rpc`: what it writes is valid UTF-8, a half of a
  surrogate pair of a program string as U+FFFD) that knows no transport and speaks both eras of the protocol (a
  session agreed by `initialize`, or a request of revision 2026-07-28 served alone: its version, client and
  capabilities in `_meta`, read and checked by `mcp/request_meta`, which also names the headers of HTTP such a request
  carries, writes the answer to server/discover and marks the results; `docs/stories/mcp-stateless.md`; a session is a
  channel and owns its calls and their tasks alone, never the work: a legacy client has a session of its own, while
  every request of 2026-07-28 of a transport goes to one session shared by those clients (over HTTP
  `mcp/http_stateless`; over stdio the one session of the process, both eras), which owns their calls and tasks; the
  investigations, their logs and fields, their results, the findings and the journal are the server's, shared by every client, below), and its tools
  (`mcp/tools/` holds the modules of the tools and of what only tools use: `run_script` with `script_logs`,
  `log_waits`, `script_answer`, `script_answer_kinds`, `script_answer_structure`, `record_text`; `script_reference`, the
  reference of the API of programs apart from the description of run_script, which clients cut past 2048 bytes
  (`describe_script_api`: the TypeScript declarations of the names asked, a file of `engine/source/mcp/texts/api/` a
  name; its list of names the one place they are named: a method added to a class of `log_script` is written in the
  text of its object, held by the test «apiReference: the text of each object names every method of its class» of
  `run_script`); `tab_tools` with
  `tab_words`; `investigation_tools`; `finding_tools`; `result_tools`; `record_range` and `arguments` of several tools; the transport, the session, the server, the stores the window or the
  server use too (findings, investigations, their results, logs) and what they share with the tools stay in `mcp/`;
  the logs are opened and read by the programs of `run_script` alone, held for the investigation of the run
  (`InvestigationLogs`: each log with the investigations that hold it, let go once the investigation is closed and no run of it goes on,
  `InvestigationLogs.release`, or one log of an open investigation by `close_log`, `InvestigationLogs.releaseOne`; both called by
  `Investigations` alone); `mcp/log_texts` writes all the tools say of a log (its summary, how far it loaded, records gone, read anew, a file sent in a log, why an id is no log any more: `pastText`; `InvestigationLogs` and
  `UserTabs` import it, not the other way), `mcp/tools/tab_tools` the tool `list_tabs`; the files sent in a log are
  a program's (`log.attachments()`, `log.openAttachment(id)`: `log_script/script_attachments` through its
  `AttachmentHost`, `ScriptLogs` in `mcp`): listed by `Document.attachments` of a log of the server only, their
  first bytes read through `Document.openAttachment` (`InvestigationLogs.openAttachments`: a hold of the log from the start
  of each file, closed once read) for their kind (`domain/attachment_kind`: `utils/file_kind`, an archive by
  `utils/file_type`, one file compressed by gzip none: `utils/archive` reads it, a log by
  `formats/registry.detectStructuredFormat`); one opened as a log
  (`InvestigationLogs.openAttachedLog`: the third way an investigation takes a log, beside `open` and `take`) is written by
  `mcp/attachment_files` (a folder of the process and the work of the server under a root of the user's alone in the temp
  folder, `ownRoot`: 0700, the files 0600, by `utils/whole_file`; the folders of processes gone swept at a start)
  and opened as a file is, the log knowing where it came from (`AttachedFrom`, the key of one log per file of a
  reading of its parent and a format; named by `attachedText`, not its file, in every text and the status);
  its file goes once the store closed it;
  `mcp/findings`
  (the notes of the model: `Findings` of the server, `LogServer.findings`, shared by its clients and kept by
  `WindowMcpHost` over a restart of the server, its lock a leaf; a finding keeps its
  `FindingLog`: path, `FormatChoice`, generation and the `FileStamp` of the file when the
  server opened it, so it leads to that reading after the log is let go, and the name of the investigation the model
  gave; its id is the number the user sees, "5.", and names to the model (`Findings.get`); in memory only, the ids
  start again with Log Tracy; its tools, `mcp/tools/finding_tools`: `add_finding` reads the records and checks the
  investigation as it adds one, `list_findings` with `id` gives that one),
  `mcp/investigation_results`
  (what an investigation came to, as the model says it: `InvestigationResults` of the server, `LogServer.results`, one a
  name, a later one in its place, kept as the findings are and so past the close of the investigation; `wentOn`, a
  program started or an investigation made again under the name since, is marked in the result by
  `Investigations.onWork` (`markWentOn`), as the investigation may be gone; the result keeps the goal too, that of the
  investigation made last under the name (the same call rewrites it): by it a result is replaced and shown once the
  server remembers the investigation no more; its tool, `mcp/tools/result_tools`, checks the form alone,
  every fault in one refusal, and writes what `list_investigations`, `create_investigation` and `close_investigation`
  say of a result; the page of the window has a JSON of its own, `WindowMcpHost.resultsJson`, so what the model reads
  changes apart from it; `docs/stories/investigation-result.md`),
  `mcp/tools/run_script`
  (`run_script`: a program of `log_script` run while the call waits, under `ScriptSettings` of
  `LogServer`; it is admitted as a run of the agent scans from the start of the program to its answer, its
  scans taking turns by portions, its time counted from its admission; no job, no progress), with `mcp/tools/script_logs` (`ScriptLogs`:
  the `LogOpener` and `LogDescriber` of its evaluation over `InvestigationLogs.lease` /
  `describe`; what a program opens (`openPath`, `maxOpenedByProgram`, the logs named in every
  answer by `noteOpened`) and waits for (`wait`: lets its leases go, so the run holds nothing of a
  stream meanwhile, then `mcp/tools/log_waits.LogWaits` polls `InvestigationLogs.info`, one wait of a log a poll at most; up to
  `AgentScans.maxWaiting` waiting runs leave their places among the admitted to others and go on at once after, so
  for a while that many more run, `AgentScans.waiting`); the errors of the logs of the server told
  from their types, `NoSuchLog` and `StoreRefused`, never from their text; a lease of its own per log
  for the answer (a log not read again after a wait is leased for it by `leaseAgain`, its range of the
  answer still what the program computed over; what names records of a log closed or read anew meanwhile (a set, a
  record, spans, a table of sets) is `logClosed`, `mcp/tools/script_answer_kinds`; one read again that grew meanwhile is said up to where it was read
  first, `beforeWaitTo`); `yields`: the ring of a stream read needs its room back, asked by the stop of
  the run from any thread, read without a lock from a snapshot of the leases `open` publishes;
  a log still loading is read as far as it is loaded, `whileLoading` (the answer says so, of an error too: `mark`
  by `RunEnd`; a field saved of it is said, `noteSaving`); each log read by the
  zone the program gave its file, else the one its investigation did, `mcp/log_zones` (`LogZones`, one per investigation, by path;
  nothing keeps it past the investigation and the window doesn't see it: an AI changes nothing of the
  app); the zones a program gives are its run's (`GivenZones`, `ScriptLogs.givenZones`) until `run_script` saves
  them with the fields, without the versions of the fields read when it wrote none) and
  `mcp/tools/script_answer`
  (what was returned or the error as text and data, a structure as an outline and `parts`, within
  one budget of characters, the caveats as notes once; written before the evaluation is closed: a
  set is read from the leases; the records each log was computed over, `ScriptLogs.mark`); what the programs of a server keep between calls
  (of every client) are its investigations, `mcp/investigations` (`Investigations`: an investigation of a question, its name, goal and zones;
  a run holds it from `begin`, after its admission, to `end`, out of the queue of the scans; closed, its name is free
  and its logs let go (the delegate `ReleaseLogs`, outside its lock: it may wait for the store's thread) once its last
  run ends; it alone closes an investigation; one log of an investigation (`closeLog`, the delegate `ReleaseLog`) is let go the same way:
  now, or as the last run ends, unless the investigation takes it again meanwhile: `InvestigationLogs.onTaken` → `taken`), and
  their fields (`Investigations.fields`), `mcp/investigation_fields` (`InvestigationFields`: the fields of all investigations of the server by `InvestigationId` and name, each
  with a version, its lock a leaf; one number and weight limit for all, none dropped to make room; a value
  packed (`ScriptResult.packed`, cheap) and weighed so before its values of the engine are copied; a set kept
  compacted (`log_algebra/value.compacted`, `bytesOf`, `logsOf`: the engine says what a value weighs and which
  logs it is of), a set that may gain records with its query too (`ScriptResult.follows`, its weight
  `bytesOfTree`); it knows no log: a set or a record is judged when read). `run_script` takes a `investigation`; its
  `InvestigationReads` read the fields for the program and note the versions it saw; once its answer is built without an
  error, what the program wrote and the zones it gave are saved at once by `InvestigationFields.commit` (versions the same,
  the investigation not closed, the limit kept) or none (`mcp/tools/script_answer.noteSaving` says which; `noteRest` how to read
  the rest of a field returned as it is). `create_investigation`, `list_investigations` (stale by `logsOf`: a set, a record or a
  table of sets of a log closed or read anew), `close_investigation` and `close_log` are `mcp/tools/investigation_tools`; records named in answers,
  `mcp/tools/record_range` (`recordsText` writes a slice of records as `[#from, #to)`, `rangesData` intervals as
  `[[from, to], ...]`); arguments read by `mcp/tools/arguments` (a path of the model too: `resolvePath`), a
  record written as a line of text by `mcp/tools/record_text` over `log_core/column_values`, times
  written by `mcp/time_text` (a time of the axis as UTC for the answers of
  `run_script` is `utils/iso_time.isoUtcText`, which `Time.toJSON` of a program calls too, and an
  absolute time of `timeText` is written by `utils/iso_time` as well: one writer, so the model reads one time one way; the rules, markers and search of a tab of the user
  told in words by `mcp/tools/tab_words`: `rulesText`, `markersText`, `chipsText`, a program filtering as the tab does
  with its own `where`); the state of the app
  the user shares (`mcp/app_state.AppState`: the tabs of the window, their filters, search and
  records selected, given by the window, read on the store's thread only while shared, by `mcp/user_tabs`
  (`UserTabs`, `InvestigationLogs.userTabs`: the list, rules, selection and anchors of a tab, the ids shown as tabs written to the history of the ids;
  what both tell of a log, `LogInfo`, `NoSuchLog`, `NotShared`, in `mcp/log_info`; the selection of the table the user
  chose a row in last, `LogTables.chosen`):
  a tab's id is a log of `InvestigationLogs`, the same document, taken by a program (`openLogById`) only while shared and then its
  investigation's till the investigation is closed; findings look at a tab without taking it
  (`InvestigationLogs.look`); the files sent in a log are read of a log of the server only. Sharing tells the model what the user has open, not which documents an investigation may keep:
  sharing off, a tab closed or moved to another format lets no log of an investigation go. Why an id is no log (let go
  with its investigation, or a tab `list_tabs` showed that is a tab no more) is what happened to it last
  (`mcp/id_history.IdHistory`: one object of `InvestigationLogs` and `UserTabs`, both write it, the last thing written
  wins; `InvestigationLogs` reads the tabs, never the other way), and `NoSuchLog` says so; the store's thread of the server,
  `mcp/store_access.StoreAccess`, is shared by both too: a work run there for a call, a refusal `StoreRefused`); what their tests
  share in `mcp/tool_testing`). An answer is a text and the same as data; a client may give
  the model the data alone (Claude Code does), so what the text says besides its rows is in
  the `notes` of the data too: a tool builds its answer with `notedResult` (head, rows,
  tail), a line added later goes through `addNote` (`mcp/session`). A session sends through
  a `MessageSink`, which is told the request a message belongs to: a transport with a channel
  per request uses it. Two transports, both adapters outside the core: lines of JSON
  (`mcp/line_connection`, stdio) and Streamable HTTP (`mcp/http_transport.StreamableHttp`,
  no socket of its own: requests read by `utils/http_message`, served by `utils/http_server`
  on 127.0.0.1, session ids from `utils/secure_random`; every request carries the token of
  the server, `Authorization: Bearer`, compared by `utils/secure_random.sameSecret`, else
  401; a session without requests for an hour is ended by `endIdle`; a session of the transport, between its MCP
  session and the POSTs waiting for their answers, is `mcp/http_session.HttpSession` (why it ended: `SessionEnd`); a request of revision
  2026-07-28 carries no session: `mcp/http_stateless.StatelessRequests` serves them all in one session, each under
  an id of its own given back in its answer, and checks its headers against what it says; its connection closed by
  the client cancels it, seen through `HttpReply.clientGone`, `utils/socket_io.peerClosed`). `mcp/server`
  (`McpServer`) is the HTTP server over a store it doesn't own: the transport, the listener,
  the thread that ends idle sessions; its owner finishes the agent scans, stops the store's
  thread and closes the documents after `stop`. `mcp/endpoint_file`: the file a window
  serving MCP writes next to its settings (pid, port, token, owner only) for `--mcp` of the
  same folder; a file of a process gone counts as none. `mcp/relay`: `log_tracy --mcp`
  with a window running relays the lines of stdio to its HTTP server (`utils/http_client`):
  `initialize` alone first, notifications in order, each request in a POST of its own; 404 or
  401 ends it (exit code 1); a request of 2026-07-28 goes apart without a session, its cancel (or the end of the
  input) closing its connection (`httpCall`'s abort), the window looked for anew when it is gone or refuses the token, the relay
  going on; `--mcp --headless` is the stdio server without a window.
  `readLines` (`mcp/line_connection`) reads the descriptor itself and reads again on EINTR:
  the GC of macOS suspending a thread ends its blocking read so, and the reading of the C
  library lost the input. `mcp/headless` runs either without a window
  (`serveHeadless`, `serveHttp` over `McpServer`) on one loop of the store's thread. A call of a tool runs apart (its
  own thread by default) and sends its answer from there: the session goes on reading, so
  a cancel of the client reaches it (`CallContext.cancelled`). The life of the calls is
  `mcp/running_calls.RunningCalls` (made by the owner of the session and given to `McpSession`): one registry of the
  calls running, the fate of each (`CallFate`: answering its request, cancelled, a task, its task cancelled,
  answered; each change one compare-and-swap), `end` (cancel all, wait), `keepsWork`; the session makes and marks
  the answers (`CallResponder`; a task by `request_meta.markTask`), a message to a request (progress) goes only while
  its call still answers it (`Call.whileAnswering`). A call of a client that takes
  tasks of MCP (the extension io.modelcontextprotocol/tasks of revision 2026-07-28 in its `_meta`, a request
  without a session) of a tool that may become one (`Tool.taskLimit`: run_script, its turn and program) and that
  gives no answer within `TaskSettings.answerWithin` becomes a task: its request is answered by the task at once,
  the id of the request is free again (notifications/cancelled doesn't reach a task), its answer goes to
  `mcp/mcp_tasks.McpTasks` (the records of the tasks alone, no thread, its clocks parameters; an unguessable id;
  a result kept `TaskSettings.keep` after the call ends, at most `maxEnded`), asked for by tasks/get, cancelled by
  tasks/cancel. The time of a call is given by `utils/alarms` (one thread for the calls of a session, made by
  the first; a test runs the alarms itself). A task has no progress: its `statusMessage` tells how long it runs.
  The tasks are those of an MCP session (the stateless requests: the one session of the server): ending it (idle, the
  server) ends them and forgets them (`McpTasks.forgetAll`); a result so let go unfetched before its time, or evicted
  past `maxEnded`, is told the journal (`CallObserver.taskDropped`). An HTTP session is not idle
  while its MCP session keeps work (`Served.keepsWork`: a call running, a result kept). The logs of the server
  (`mcp/logs.InvestigationLogs`, thread-safe, with what a tool says of a log loading or read anew, of a
  stream going on (`goesOn`) and of its records gone (`markGone`): a tool reads from `Records.first`)
  are held in the `DocumentStore` through a `StoreThread`: only holding and short reads of a
  document run on the store's thread; `run` (`mcp/store_thread`) either runs the work or
  throws `StoreUnavailable` and never runs it (`StoreStopping`: it stops and closes the
  documents itself; `QueueStoreThread` without a window, `DirectStoreThread` for tests only).
  A hold the server lets go for good is tried by `run` first (a wait up to its budget), then left to `later`; out of
  the lock of the logs (`closerOf`: the calls of every client would wait for it).
  In the window (`ui/mcp_window`, the only module of `ui` that knows the core) the store's
  thread is the window's: `WindowStoreThread` posts a work to its event loop
  (`postToWindowThread`, waited for by `utils/posted_work`), runs one of the window's thread at
  once, refuses others at once once stopped. `WindowMcp` runs the `McpServer` over the
  window's `DocumentStore` (a log an agent holds without a tab gets the tab when the user opens it:
  `AppSession.open`, `findBySourcePath(path, accept)`) and writes the endpoint file. The user sees no session, only the
  work of the server: the journal of the calls, the logs held, the findings and the results of the investigations (`SharedWork.journal`,
  `SharedWork.heldLogs` (`mcp/logs.HeldLog`) with the investigations that hold each, `LogServer.findings`, `LogServer.results`, one subscriber each,
  `WindowMcpHost`), the journal kept up to date by `LogSession` from the threads of its calls: `RunningCalls` tells a `CallObserver` of each call, by
  the call's own number, on the call's thread (started before the tool runs, with its client, `clientText`; became a
  task of MCP, maybe twice, always before it ended; ended done, failed or cancelled; its task's result fetched, once,
  told by `McpTasks.get` out of its lock; its result let go unfetched, once, by `McpTasks` out of its lock). The journal is `mcp/work_journal.WorkJournal` of the server (its leaf lock,
  the clients with the time of their last call for the page) over `mcp/call_journal.CallJournal` (a new one each start
  of a server; the last 800 to 1000 calls of every client: past 1000 the oldest go at once, down to 800, so the window
  lays out its top anew once in 200 calls; a call that became a task waits for its client till `keptUntil`, then
  is fetched, or dropped before it; each change gives the journal a revision of the process, `WorkJournal.revision`:
  the page asks for the journal, megabytes with its code, only when that changed; where the script of a failed run_script failed
  is `CallEntry.errorPlace`, read by `LogSession.callEnded` from the answer with `mcp/tools/script_answer.errorPlaceOf` (the reader of what `errorAnswer`
  writes: one place, tested together), the journal keeps it of a failed call only; the arguments as a short line by
  `argumentsText`; the investigation of run_script a call is of apart, `callArguments`, by the argument its
  `Tool.investigationArgument` names, the code it ran apart, up to `maxCode` (16 KB, cut past it), by `Tool.codeArgument` (the script of run_script,
  shown under its row), and what a call answered without an error did to it, `Tool.investigationStep`:
  `LogSession`'s observer reads them from its tools, `McpSession` only keeps them). The same observer tells
  `mcp/investigation_costs.InvestigationCosts` of `SharedWork` (`SharedWork.costs`, its leaf lock) of each call of an
  investigation: the characters the model wrote and read (`mcp/call_size`: the arguments as JSON, the texts of the
  content of the result, told at `callEnded`; none of a call cancelled), counted to the investigation open as it
  started by its `InvestigationId` (`Investigations.openId`; of `create_investigation`, as it ended): from the start of
  its first call to the end of its latest and the time while any of its calls ran (calls together counted once). A closed one is found by `ClosedName.id`; the
  window gives them in `investigationsJson` (`totals`), the page shows them with an estimate of tokens
  (`investigationCost`). An investigation the user closes is
  closed by `McpServer.closeInvestigation` on a thread of its own. The window reads only the work of the server, never
  a session: its locks may be held while it waits for the window's thread. A change only marks a flag (`takeChanged`); the
  session's idle round turns it into `onMcpChanged` of the script. `WindowMcpHost` owns it for
  the window's life: made once by `app.d`, given to the session as `ui/mcp_control.McpControl`
  (the session doesn't know the core), it starts, restarts or stops it as the settings saved
  say (`apply`: a restart only for on/off, port, token; the agent pool goes to
  `AgentScans.reconfigure`, the next scan runs as it says), tells its state, checks a port,
  builds the commands that connect a client (`connectCommands`), shares the tabs as the user
  allows (`share`: its `AppState` over `McpTabs` of the session, `AppSession.sharedTabs`; the
  records selected asked of the log tables, `LogTables.pickedIn`: `tabs(n)` with the first n intervals of each
  tab for `list_tabs`, `tabs(0)` to find a tab by its log (no table asked), `selection(log, max)` the
  first `max` intervals of one tab, the rows of those walked only), writes the endpoint file of a
  server turned off (`Endpoint.off`: `--mcp` says so). Its `stop` is the session's exit hook
  (`setBeforeExit`), whether a server runs or not: executor refusing → server → agent scans →
  endpoint file, then the tabs and the store close.
  The store's thread calls nothing of `InvestigationLogs` but `closeAll` after `refuse`: a call holds
  its lock while it waits for the store, but for the logs it lets go. A program waits for the turn of `mcp/agent_scans.AgentScans`, a pool apart from
  the window's (its threads and priority from `AgentPool`, the `mcp` section of
  the settings: half the cores, the lowest priority by default; it tells when it is busy, `AgentScans.BusyChanged`, and
  the window keeps the program at full speed meanwhile if the settings say, `ui/full_speed`: App Nap of macOS, power
  throttling of Windows), the scans of every
  run taking turns a portion (about 50 ms) at a time, in the order they asked, at most 4 runs
  admitted at once (`maxRuns`; up to 2 more while runs wait for a log: `AgentScans.maxWaiting`, above): its program is
  a run of its own, its call waiting; a scan of a run takes a turn per portion, so a short question doesn't wait for a
  long scan. A call goes on past its request only as a task of MCP, for a client that takes them (above); for any
  other, what does not end in the call's time answers an error.

  `mcp/shared_work.SharedWork` is what the sessions of one start of a server share (docs/stories/mcp-stateless.md,
  stage 5): it makes the parts (`StoreAccess`, `IdHistory`, `UserTabs`, then `InvestigationLogs` given them, then
  `Investigations` given `InvestigationLogs.release` and `releaseOne`, its `onWork` the `markWentOn` of the results); `runStore` (headless) and `WindowMcp.start`
  make it beside `LogServer`, and it keeps the order of the end, `end(endSessions)`: refuse the calls waiting for the
  store, end the sessions (`McpServer.stop`, or the one session of stdio), let the logs go. `mcp/log_session.LogSession`
  is one session over it: its tools, its `McpSession`; its `end` ends its calls, then closes the investigations whose
  last call was its own (`Investigations.closeLastCalledBy`: a call knows its client and legacy session,
  `CallContext.caller`, `Caller`; the investigation keeps that of its last call, `lastCaller`); not on the store's
  thread, since it takes the lock of the logs. The idle look of `McpServer` closes the investigations idle past
  `McpServerSettings.investigationIdle` too (`Investigations.closeIdle`, by `lastActivity`; one whose program runs is
  never idle); a name closed is remembered with why and when (`closedNames`: `mcp/closed_names.ClosedNames` under the lock of
  `Investigations`, the last `maxClosedNames`) for the
  answer to a call that names it; `set_investigation_result` alone is taken of a closed name too, closed by the user as
  well, and is noted as its last call (`Investigations.noteResultCall`). The user closes an investigation from the window (`McpServer.closeInvestigation`,
  on a thread of its own: its logs let go wait for the store's thread; `ClosedBy.user`): its programs stop
  (`InvestigationRun.stopped`, asked by the stop of run_script) and their calls answer `userClosedText`, a later call
  naming it (but `set_investigation_result`) is told the same words, `create_investigation` of the name makes it with a note to check the user wants
  it (`closedByUser`); there is no channel from the server into the model's conversation, so the server stops and
  tells. The window reads `Investigations` (`list` and `closing` with the programs running, `closedNames`): its lock is
  never held while a call waits for the window. Locks: `add_finding` reads `InvestigationLogs`, then
  adds to `Findings`, never one under the other; `IdHistory`'s lock is a leaf (`InvestigationLogs` writes it under its own,
  `UserTabs` under none); `Investigations` calls `InvestigationFields`, `InvestigationLogs.release` and `releaseOne`, and
  `onWork` (`InvestigationResults.markWentOn`, its lock a leaf), outside its own lock.
  `mcp/log_server` (`LogServer`: what the owner gives a server over the logs, `LogSession` serves over it; `newLogServer` makes the
  server of this machine: home folder, zone, the instructions for the model, `serverInstructions`). The texts the server gives the model
  (its instructions, the description of each tool, the texts of the API of programs in its folder api) are files of `engine/source/mcp/texts/` (`mcp/tool_texts`: `toolText`, built in;
  `filled` puts a value of the settings in place of a `{{name}}`): edit them as text, a rebuild takes them in. Without a window (`mcp/headless.serveHeadless`) the caller's thread is the store's:
  its loop waits for a work (`QueueStoreThread.pump(wait)`, woken by `run` and `wake`) and
  dispatches the events of the documents; one session over lines of JSON
  (`mcp/line_connection`: over a pair of `File`s, a write that fails ends it) until the end of
  the input or of the output.
  Nothing to its left knows of MCP: what the core needs of the documents is added to `domain`
  as a general ability. Sciter-free, tested.
- `sciter/`: the D wrapper over Sciter (window, application, value, ...); the C API it calls is the DUB subpackage `sciter-capi/` (`log_tracy:sciter-capi`), which knows nothing of the
  program. Only `sciter/` imports `sciter.capi.*`; `ui/` and `app.d` take its types from `sciter.types` and its
  calls from thin functions (`sciter.element`, `sciter.application`) and `SciterWindow` (`setOption`). A test of `tests/js` keeps it so.
- `ui/`: the window and the logic behind it; the Sciter-free part of it is unit-tested.
- `scripts/`: the build script (`build.mjs`: build, test (`--module` for one D module), dist,
  Windows check, `gen-log` that builds and runs the test log generator `gen_log.d`, `bench`
  that measures the tree against a ref, its pure part in `bench.mjs`; `--brief` filters the
  output of every step through `build-output-filter.mjs`), `run.mjs`,
  `check-ai-context.mjs` (the names of `.ai/` the code lost), `backtrace.mjs` (the stacks of
  a running app),
  `app.mjs` (drives a copy of the app through the debug channel), `mcp-smoke.mjs` (the MCP
  adapter over stdio, as a client), `mcp-client.mjs` (`McpClient`: the client of the MCP scripts
  over stdio; `startMcpServer` starts a server with its client), `mcp-eval.mjs` (the test logs of MCP against their answers, the runs of an agent on
  each and their score; its pure part tested by `tests/js/mcp-eval.test.mjs`; `docs/stories/mcp-eval.md`),
  `mcp-recorder.mjs` (a stub server writing down what a client sends), `screenshot.mjs`,
  i18n extraction, benchmarks (`bench_rows.d`, `bench_index.d`, those of the record sets:
  `bench_exact_keys.d`, `bench_group_extract.d`, `bench_time_summary.d`). They run from the project
  root wherever they are called from (`gen-log` runs the generator in the caller's folder:
  the path of a log is the user's). The pure part of `build.mjs` is tested by
  `tests/js/build-script.test.mjs`, the filter of `--brief` by `tests/js/build-output-filter.test.mjs`; Linux and Windows `dist` were not tried on those systems
  yet (`docs/backlog.md`).

## The content of a cell (log table)

`ptable.column` has `TableColumn`: the interface of what a column does with its cells, its title and the head of a group (measure, draw, hit test, the rectangles of a range, the text of a range,
the calls of changes) and `Position`, a place in the table whose number inside a cell only its content reads. The direction decided with the owner
(docs/stories/painted-table.md, "Содержимое ячейки выходит из ядра"): the core knows no text and no style, a column is an object that measures and draws its cells,
its title and its group head; the table has no overrides, the model, the columns, the painter of row chrome and the format of copying come in as objects.
The text code (wrapping, line layout, text hit tests, column styles) is in `ptable_text`, over `ptable`: the core holds none of it.

## Script ↔ Backend

- The script asks the backend through `resources/backend.js`, one function per
  `Window.this.xcall(name, ...)`, read in `MainWindow.handleEvent` and done by `AppSession`.
  A new call gets its function there; the script calls nothing else
  (`.ai/workflows/add-backend-call.md`). The calls of the log tables are the exception for now:
  `logTableSetLook`, `logTableMinWidthNames` and `logTableSingleLine` are
  done by `LogTables` (`ui/log_table/log_tables`), which the window owns, not the session: they
  hold `ptable`'s column hosts, and the session knows no `ptable`; the window only converts the
  values of Sciter. `logTableCall` hands a call to the table of that number: `runScript`
  (`ui/log_table_behavior`) converts the values, `dispatch` (`ui/table_script`) does it over the
  table's `TableControl`. The settings of the tables (the wrap of the Payload: `logTableSingleLine` of the script is its opposite, turned over in `ui/main_window`; the text scale and the
  monospace Payload, inside the look the script makes of CSS, `collectLook`) are the script's, as every setting is: the script tells D, which
  keeps one copy in `LogTables`; the session has them only when the settings are written.
- The backend tells the script what changed by `callScript` of a global function
  (`onMainViewChanged(docId, json)`, `onSearchViewChanged`, `onDocumentOpened`, ...). A change
  the script is told of comes as an event of the document's bus (`AttachmentsChanged` gives
  `onAttachmentsChanged`), never by the session polling the document. The
  session only queues those calls; `MainWindow.onIdle()` sends them (`takeScriptCalls`) after
  the document events of the indexing thread were dispatched on the UI thread, never from
  inside an `xcall`. A log table tells the script the same way (`logTableRowChosen`,
  `logTableEvent`, `logTableCopy`, `logTableCopyCut`): its behavior hands the call to
  `TableHooks.tell`, the window queues it (`ui/script_queue`) and `onIdle()` sends it with the
  calls of the session, in a few rounds while the script's answers queue more.
- A modal dialog (`Window.this.modal`) runs a loop of its own inside the one of the window:
  `onIdle()` isn't called till it closes. `platform.showModal` sets a timer meanwhile
  (`resources/modal-processing.js`, the call `processDocuments`): the documents are polled, their
  events delivered and a stream's log trimmed, while what the script is told waits for
  `onIdle()`. The file dialogs of the system run no timer of the script (`docs/backlog.md`).
- The resources are built into the executable (`ui/app_resources`, string imports) and served
  to Sciter at `this://app/<path>` (`SciterWindow.onLoadData`). The one other address it serves:
  `this://attachment/<doc>/<generation>/<file>/<version>`, a picture sent in a log (`<img src>`):
  built by the session into the list of the files (`preview`; the script never makes one), parsed
  by `ui/attachment_url`, read whole by `AppSession.attachmentBytesOfUrl` on the UI thread, no limit
  of size; the window only hands it on. The icons of the program are not built in:
  `resources/app-icons/`, made of its `logo.png` by `scripts/utils/make-icons.mjs`, are taken by `dist`.
- The script's `console.log` goes to the program's log (`appLog` of `utils/app_log`, which never
  throws) as `info [script]: ...` lines (errors as `error [script]: ...`): stdout, next to the
  backend's `writeln`.
- A Windows program run from Explorer has no stdout and stderr (`/SUBSYSTEM:WINDOWS`), a
  launcher elsewhere may close them, and std.stdio throws once a write to one fails. The module
  constructor of `utils/std_streams` points each missing one at the null device (`NUL`,
  `/dev/null`): the log of such a run is dropped (no log file yet: `docs/backlog.md`). It runs
  before the constructor of `sciter/api`, which writes as it loads Sciter, because that module
  imports it: a new module that writes in its constructor imports it too. Each stream is
  checked by its own handle, not by a console: a stream the program was given (a file, the
  pipe of an MCP client) stays. CI starts the Windows distribution as Explorer does and waits
  for its window (`.github/workflows/build.yml`).

## Foreign Callbacks

- Nothing thrown in D may unwind through the frames of foreign code (Sciter, Cocoa): its state
  is undefined after it, and LDC's exceptions on Windows do unwind through C++ frames. Every
  `extern (C)` function such code calls is `nothrow` and runs its body through `guardCallback`
  (`utils/foreign_callback`): an `Exception` is logged by `appLog` and the callback answers
  its fallback, an `Error` (a bug) is fatal (`utils/fatal`). A new callback does the
  same, with a unittest that it is `nothrow`. What each callback answers on a failure:
  `.ai/knowledge/sciter.md` (Native Side).
- The guard keeps Sciter whole whatever throws; the missing stdout of a Windows program is
  handled before, at start (`utils/std_streams`, above).

## Fatal Errors

- An `Error` (an assert, a range, the memory) thrown while a lock is held may leave it held: D
  doesn't promise the cleanups, and LDC skips them in `nothrow` frames (a `LockGuard`, a
  `synchronized` there). The thread that threw dies or goes on, and the next take of the lock
  hangs the window without a word. Where such an `Error` may come, it is fatal: `dieOn`
  (`utils/fatal`) logs it, the first line without the GC (an `OutOfMemoryError`: then only that
  line), flushes stdout and aborts. It is so in the callbacks of foreign code (above), in a pass of
  `LogIndex` and its end (`runPass`: its mutex), in a work posted to the window's thread
  (`utils/posted_work`: MCP and the debug channel read the documents so), in a work of
  `QueueStoreThread` and in the events of the documents on its thread (`mcp/headless`), and in an
  MCP call once it is answered (`RunningCalls.run`: a `RecordHold` let go on its thread). The one
  way to die on an `Error`: a new place calls `dieOn`, not `abort`. Tests catch it (`fatalsOf`):
  `dieOn` returns there, and the caller goes on as if its work had failed.
- The other `BackgroundSlot`s (the works over files sent in a log, the descriptions, the listings
  of archives) hold no lock of the documents and live through an `Error`: they end failed, told
  whatever ended them (a `scope (exit)` or `onFinished`).
- The thread of a stream's spool (`SpoolWriter`) holds no lock either: anything thrown ends the
  stream as a closed transport would, and `logError` (`utils/fatal`, the log of `dieOn` without
  the abort) writes why, last, once the stream is ended.

## Settings and Lifetime

- `settings.json` sits next to the executable and is rewritten on exit, whole and its
  owner's only (`writeWholeOwnerOnly`: it holds the token of the MCP server). Run a copy of
  the binary from another folder to keep the developer's own settings.
- The distribution is another build type, `dist` (`dub.sdl`): a release with
  `version (Installed)`, whose settings live in the user's folder (`settingsDir` of
  `ui/app_settings`: `~/Library/Application Support/Log Tracy`, `%APPDATA%\Log Tracy`,
  `$XDG_CONFIG_HOME/log_tracy`). Every build of our own, release included, keeps them next
  to itself.
- The MCP server of the window (`McpSettings`: on, port, token): on as the build unless the
  settings say (a debug build on, a release one off; `mcpEnabled`); a server on gets its
  token once (`ensureMcpToken`), kept from then on. Edited in the MCP section of Settings
  (`resources/mcp-settings.js`); the section offers the `--mcp` command of each client
  (`ConnectCommands`: Claude Code, Codex, Gemini CLI, VS Code; `opencode`, the block of `mcp.servers` for
  OpenCode's file, and `json`, the Universal block of `mcpServers` to paste for the rest). HTTP clients are not offered
  for now and the port is not shown (`--mcp` finds it): the HTTP command, the token and the
  port field are gone, while `ConnectCommands.http`, `newMcpToken`, `checkMcpPort`,
  `maskedToken` and `maskedCommand` stay, unused by the UI. `AppSession.setMcpSettings` keeps "on as the build" while that is what was
  chosen and applies them to the running server (`WindowMcpHost.apply`).
- The settings are only marked changed: the next `onIdle()` writes them (`settingsDue`), with
  the script's `getAppState()` merged in. `saveAppState` on closing writes them at once; from
  then on the script is not called any more (its view is being torn down), and what changes
  after that is written on exit (`finish`).
- On macOS Quit (Cmd+Q, the Dock, logging out) closes the window without `closerequest` and
  exits inside the event loop: the application delegate's `applicationShouldTerminate:`
  (`ui/main_menu_loader`) writes the settings first (`MainWindow.terminate`). What must stop
  before the documents close, whichever way the app exits, is a hook of the session
  (`AppSession.setBeforeExit`): `terminate` runs it, `main()` runs it after the event loop
  (`runBeforeExit`, once).
- The window frame is written when the user is done moving or resizing it
  (`replacementend`) and restored by the script (`resources/window-frame.js`): `main.htm`
  sizes the window, not the creation rect.
- A release build runs one copy per `settings.json` (`utils/single_instance`, a lock on
  `settings.lock` next to it): a second one brings the first forward and exits. Debug builds
  run side by side.
- A recent file (`ui/recent_files`) keeps its format choice, its filter sets, its search history
  and its anchors (message indexes: restored when the file is opened or retried, dropped when
  it is opened anew otherwise).
- `main()` (`app.d`) puts the application together: it makes the `DocumentStore` and the
  `AppSession` over it with its factory of documents (`LogDocument`), so `ui/` doesn't create
  documents itself, gives the session to `MainWindow`, and closes the store after the window
  (on macOS Quit the loop never returns: `AppSession.terminate` closes the store then).
- A document lives while someone holds it (`DocumentStore.hold`/`release`; `add` holds it for
  the caller): a tab of the window (`AppSession`: a tab is a holder, `ui/document_tabs` the
  order and the active one), the investigations of the MCP server (`mcp/logs.InvestigationLogs`). A hold is a token (`DocumentHold`), released
  once: a holder releasing its own twice doesn't take another's. The last `release` closes it;
  closing a tab doesn't close a document another still holds. Ids are the store's, the tabs
  know only theirs, and a tab's may change: a document is a file and the format of its records
  (`FormatChange.records`), so a tab that changes that moves to another document under another
  id (`AppSession.reopenAs`, below), while every other holder keeps the one it has.
  The views, filters, search and anchors of a document are its tab's: another holder only holds
  it, reads records (`Document.leaseRecords`) and the files sent in it
  (`Document.attachments`, `Document.openAttachment`) and asks how far its load has got (`Document.state`: the
  bytes and records loaded, the files sent in it, the end of the load, its error). An AI
  session opens files too, and keeps a tab's document after the tab closed, so a document may have
  no tab. Opening its log gives it the tab (`AppSession.open`, `heldToJoin`, `joinTab`) if it
  may be taken (`DocumentState.mayBeTaken`: not done for, `doneFor`, its tab could only be closed;
  its source not lost, the file may be readable again: a new document reads it) and reads the log as
  asked, the descriptions too, a format detected for an open that detects it again (or has nothing remembered)
  (`ui/format_request`: `FormatRequest.readBy`, `Document.formatDetected`): its views start from
  where it is (`DocumentUi.joined`: `MainViewJoined`, `SearchViewJoined`, the stream's mark and
  wait from what it told last, `DocumentState.streamWait`, `streamStatus`), the tab shows it as a
  log just opened: the anchors of the file (a stream's are its document's), its filters and no
  search, in one request (`DocumentFilters.take`, `Document.filterAnew`: what a tab before
  filtered and searched goes, a view a cancel or a failure left stopped is built anew, nothing
  is built again where there was nothing and is nothing; the boxes are marked applied then). In another format a document of its own is read beside it, over
  its bytes where they can't be had again (`Document.reopenedOver`: a stream is not connected
  again), by its path otherwise; the agent's stays as it is. A document opened anew as it asked
  (`ReopenWanted`) with no tab gets no `DocumentUi`. An agent's `openLog(path[, format])` takes the
  document the store has of that file read as asked (a tab's too, shared or not: a file is no state of the
  app; `InvestigationLogs.takeStored`, by the window's rule `FormatRequest.readBy`: detection asked takes one whose
  format was detected, a format picked one of that id), only one that may be taken (`DocumentState.mayBeTaken`,
  the window's rule too: never one done for or lost; MCP has no Retry, a missing file is "no file"): an
  optimization, the program sees the log it asked for. Its investigation holds it until it is closed, as a tab taken by
  its id while the user shares the tabs. `log.loading()` is `DocumentState.loadGoesOn` (`LogWaits.loading`): false
  for a log lost or failed while loading, which loads no further; `waitLoaded()` refuses such a log at once.
  The store is of the UI thread: `add`, `hold`, `release` (its `destroy` cancels and joins the
  indexing), `doc` are called there, so a holder on another thread (the MCP core) hands its
  calls over to it. Its events are pumped by the window's idle loop
  (`AppSession.dispatchEvents`); a subscriber may release documents meanwhile. A holder keeps
  the id, not the `Document`: a Retry replaces the object for every holder, and takes
  `doc(id)` each time. A Retry numbers the records anew: `DocumentStore.generation(id)` is one
  more after each `replace`, so a holder that keeps numbers of records compares it with the
  one they were taken in. A document may decode its records by another format of the same
  records (`Document.loadDescriptions`: a FIBEX loaded or dropped, read in the background,
  the last request winning): the numbers, the anchors and the generation stay, the values
  change; `FormatReplaced` tells any change of the choice, and a guess confirmed by the first bytes (`decodedAnew`: the records decoded
  anew; false for a document that can't be read, or descriptions dropped that weren't
  taken), and the filter and the search are built again (a request of its own,
  `LogDocument._pendingFormat`, given to the index once no pass runs). `DescriptionsChanged`
  tells a read started, failed or taken (`Document.descriptions`). The session writes the
  choice to the recent list on `FormatReplaced` and tells the File Info page on both
  (`onFileInfoChanged`). What a holder computed from the values (AppId, text) is stale
  then. A holder keeps what it needs of the format (`DocumentFilters`: its columns), not the
  format.
- Environment variables for trying things, read in `main()` (`newSession` of `app.d`) and
  passed to the session and the window: `OPEN_AT_START` (logs opened at start, `backend.startFiles()`), `UI_PLATFORM`,
  `PSEUDO_LOCALE`, `SCITER_DEBUG_MODE` (the debug mode of Sciter, for its inspector). The table of them: `docs/building.md`, "Environment variables for
  development"; a new one goes there.
- The debug channel (only a build with `--debug-channel`, version `DebugChannel`, debug or release; `SCITER_DEBUG_PORT`): `ui/debug_channel` is a TCP
  server on 127.0.0.1 that runs the requests of `ui/debug_protocol` (JavaScript to evaluate,
  `resources/debug-eval.js` making its value plain JSON; a render of the window into a PNG,
  and of each open popup into a PNG beside it; the mouse moved and keys pressed as events of
  the system) on the window's thread (waited for by `utils/posted_work`: a request the
  window didn't start in time never runs) through `postToWindowThread`, `evalInWindow`,
  `sendMouseMove` and `sendKeyPress` (`sciter/window`: `SciterPostCallback`, `SciterEval`,
  `NSEvent` on macOS with the codes of `utils/mac_keys`). The parsing of every request (a
  key's name by `utils/keys`), the order of the events handed (`sendInput`) and the response
  lines are in `ui/debug_protocol` only: `debug-eval.js` gives the value or what was thrown,
  not a line of the protocol; the channel only runs things on the window's thread.
  Kept apart on purpose: `main()` starts and stops it, nothing else knows of it; a new command
  is a request kind of the protocol, not a hook in the window or the session: a member of
  `RequestKind` with its parsing, script and response in `ui/debug_protocol`, and its case of
  the `final switch` of `Server.answer` in `ui/debug_channel` (the compiler asks for it). Its
  client is `scripts/utils/app.mjs`.
- MCP over stdio (`log_tracy --mcp`, `docs/mcp-debug.md`): `runMcpRelay` (to the window
  running, release builds too) and `runMcpHeadless` (`--mcp --headless`, debug builds only)
  of `app.d`; `main()` calls them first, before Sciter is loaded (`loadSciter` is on the
  window's path: the modes need neither the library nor its output). `protocolOutput` points
  descriptor 1 at stderr and keeps a copy for the protocol (`utils/stdio_divert.divert`): the
  protocol writes only to that copy, whatever else writes to stdout goes to the log. Then
  `mcp/relay.relay` or `mcp/headless.serveHeadless` over stdin and the copy.
  `scripts/utils/mcp-smoke.mjs` checks the one without a window as a client would.

## Indexing and Threads

- A document reads its descriptions (a FIBEX: `Document.loadDescriptions`, the opening of a
  choice with them too) on a `BackgroundSlot` of its own, `LogDocument._descriptionsSlot`:
  the slot of the index is busy with its passes. The end of a read, whatever it was, is a
  `DescriptionsLoaded` of the document's bus, published once the slot is idle; taken on the
  UI thread if it is of the last request (`_descriptionsRequest`), else dropped and the read
  asked after it started. A request gives the running read up (`withDescriptions`' `stop`),
  so closing a document doesn't wait for a long read.
- A work over a file sent in a log runs as an `AttachmentJob` (`ui/attachment_job`: a
  `BackgroundSlot` of its own, a field of its owner): it reads an `AttachmentBytes` opened on the UI
  thread (a hold of the log), so it needs neither the document nor its lock; it ends done, cancelled
  or failed (an Error too), the file closed. The session polls the ends in `takeScriptCalls` (a slot's
  `onFinished` runs on the worker, where the script can't be called). Its works: the save
  (`ui/attachment_save`), one at a time in the application (`ui/attachment_saves`), cancelled and
  joined only when the application ends; the read of the text (`ui/attachment_text_read`), one read
  wanted a document (`ui/attachment_text_reads`): a new read, the tab closing or its log opened anew
  (`AppSession.reopen`) cancels the one before and never tells it; a read given up is joined once it
  ended (never waited for on the UI thread), every read when the application ends. The worker makes
  the text in UTF-16 (`ui/dom_text`, `safeForDomUtf16`); it goes to the script apart from the JSON
  (`ScriptCall.text`, `onAttachmentText(docId, {read}, text)`): the UI thread neither converts nor
  escapes it, the script parses only `{read}` and takes the read it waits for.
- `LogIndex` runs one pass at a time in a `BackgroundSlot` (`runPass`; an `Error` in it is fatal,
  Fatal Errors above). A pass brings the
  indexes up to date, each over the range it doesn't cover yet: the offset index over the new
  bytes of the source, the filter index over the new records, the search index over the new
  rows of the main view; the stages take turns until none has anything left, a part at a time
  (`followRecords`) while another follows. A rebuild is the same pass from zero
  (`setViewFilter`, `setSearchFilter` clear and reset). A cancelled pass leaves what it did:
  a request that comes while one runs stops it and the next pass goes on, so a filter and a
  search asked for while the file loads run with the load. With the source lost no pass comes
  next: what the stopped pass ran fails (`LogDocument.endRunning`). While the first bytes of
  an empty file or a stream are told the pass is put off (`detectPending`): a filter or search
  asked meanwhile waits for it, or ends at once on a cancel, a loss or a `ReopenWanted`. Don't add an operation that builds
  an index whole, apart from a pass.
- The offset index of a source that is read into a buffer (`ReadableSource`: a file,
  `FileSource` over `MappedFile.readAt`) is built through a `ScanWindow` (`domain/index/scan_window`),
  not through the mapping: a file bigger than the memory left to it comes through `data()` a page
  fault at a time, about a tenth of the speed of its disk, and in blocks it keeps up with the disk
  (`docs/experiments/2026-12-16-dlt-read-window.md`). The window is a buffer the worker of the index
  owns (`LogIndex._window`): `findRecords(store, source, tail, final_)` reads the next block when
  fewer than `ahead` bytes are left past the scan, carries the unfinished record to the start of the
  buffer (nothing is read twice) and calls `RecordStore.findRecords(window, base, final_)`, which gives
  the offsets of the source. Three things it keeps to: the bytes of the window end at the tail of the
  source (`final_` goes to the format only when the window reaches it: a record cut by the end of the
  window waits as one cut by the end of a growing file does, so a format must decide by the bytes after
  a record as a source that grows gives them); it never starts at the place of the scan but `lead`
  bytes before it (a format takes a `from` near the start of its data, 0 or the size of a header of the
  file, for the start of the file: `LogFormat.scanRecords`); a record longer than the window makes it
  grow, up to `ScanWindow.defaultLimit` past the place of the scan: beyond it (a format that waits at
  a length it can't believe, a block of a capture of hundreds of megabytes) the window lets its buffer
  go and that bunch is split from the mapping, as it was before the window, so the memory never holds
  a file. `LogIndex` gives the window the source once (`RecordStore.readableSource`, null for a stream
  or an archive: `ScanWindow` then serves from `data()` as before) and lets its buffer go at the end of
  a pass. A format that decides by bytes that the window moves out (more than `lead` before the place
  of the scan, bytes of a file rewritten in place) would break it: a log only grows. The other
  stages (filter, search, the rows, the time summary) read through the mapping, the pages the scan
  just read being in the cache of the system. A read that fails (its medium is gone) gives zeros and
  loses the file, as a fault of the mapping does (`enforceSourceAvailable` ends the pass).
- An anchor is taken while a pass runs too, as a request: `LogDocument.setAnchor` changes
  `_anchors` at once (the rows show the mark), queues the message (`_pendingAnchors`), stops
  the pass and gives the change to the index when it ends (`applyPendingAnchors`); the views
  built anew by a filter or a format asked for meanwhile take every anchor anyway.
  `LogIndex.updateAnchor` lists or unlists a message only where an index covers it (the
  `scanned` of its `MatchStage`): the pass lists the rest by its snapshot of the anchors. A
  row it adds or takes out of the filtered main view moves the positions the search covers
  with it. It tells the rows it changed (`AnchorRows`): in the answer of `setAnchor` when no
  pass ran, by `AnchorApplied` (the script's `onAnchorApplied`) when it was pending, so the
  tables edit their rows by what changed, not by counting rows that grow meanwhile. With
  anchors and no search the search stage still follows the load (`LogIndex.partOf`), not a
  filter alone, which would scan slower in parts: the search view
  lists them while the file loads (the machine's `ListingAnchors`).
  The anchors a file had last time (`importAnchors`, at open) are listed so too: a `quiet`
  search request (`PendingRequest`) builds the search stage anew with no operation told, so the
  view shows them as they come (`ContentGrown`) instead of a "Searching" it wasn't asked for.
- The operations the views see (`OperationStarted / Progress / Finished` of the load, the
  filter, the search) overlap. They are the document's: `LogIndex` reports only its own
  facts, `PassProgress` (its positions: bytes split, records the filter covers, rows the
  search covers; throttled, and every time the load reaches the end of its bytes or the
  filter covers the records after it), `IndexGrown` (rows its positions don't tell of) and
  `PassFinished`. `LogDocument`, which knows which operations run, makes them their
  progress and their ends on the UI thread (`domain/operation_progress`: a stage is as far
  as the one it follows) and decides when a view no operation fills is told
  `ContentGrown`; nothing about the operations is kept in the index. `OperationProgress`
  carries all of them in one event (events of one type override each other in the queue). `Document.dispatchEvents()` delivers
  the events on the UI thread. The load and the filter tell their end apart, as soon as they
  have nothing left: the file may be loaded while its filter still fills the main view (the
  main view machine goes on as `Filtering`, the same content). A failure is of a stage
  (`PassFinished.failed`): a filter or a search that fails leaves the file loading; a cancel
  names its operation (`Document.requestCancel(Operation)`).
- A source may grow (its bytes don't move): every open file does, `FileSource` follows it
  (`docs/stories/growing-file.md`). It is a `PolledSource`: `LogDocument.dispatchEvents()`
  polls it every `pollInterval` while no pass runs, through `LogIndex.poll` (the store owns
  the source; the index asserts no pass runs), then starts a pass when the index is
  `behind`; the views stay ready and `ContentGrown` tells them to count their rows.
  What a source tells of itself is one value, `ByteSource.state()` (`ByteSource.State`:
  `tail` where its bytes end, `received` how many came to it, taken or not, `flow` idle / expectsMore / ended, `link` online / retrying /
  disconnected, `unreadable` the bytes can't be read any more, `spoolFailed` a stream ended
  because its spool can't be written, `State.spoolLost`); a pass takes it once and the
  bytes up to its `tail`. A connection gone is not an unreadable source: what a stream gave
  stays readable, only `unreadable` (a file whose disk is gone) stops the index. Whether a log
  is a stream is told by its source alone, once for its life (`ByteSource.isStream`): by it the
  document shares the capture and tells the waits of a stream, a loss is worded as a stream's,
  and a log that numbers no more records ends full instead of failing; `RingSource` says only
  that the source can be trimmed and stopped, and `SharedSource` only that the capture can be
  held twice. The UI asks the path instead (`isStreamAddress`: whether it is an address, known
  with no document open, as in the recent list). A file is
  never expected to grow and never ended: it is found grown when it is
  polled, and a record cut by its end waits for its rest where it is (the scan stops at its
  start, `LogIndex._tailWaitedAt`), a text line without its line break and the last record of a
  multiline format (dmesg kmsg) included. A source that ended (a stream whose connection is
  gone for good, a source whole in memory) lets the record out (`final_`: a text line is
  taken as it is, an incomplete DLT record dropped, the open messages of a `PartedFormat`
  closed), and `LogIndex.behind` starts a pass for it without new bytes. What was taken
  stays: `Records.decode` gives the format the data up to the next record (the last one: up
  to the bytes split when the `Records` was given), so a text record doesn't take the bytes
  written after it. The document is complete (`DocumentState.complete`, computed:
  `!expectsMore && indexed`, no event yet: the interface will tell it when it shows it) when
  nothing is on its way and every record of the bytes taken is found; `loaded` is once for good,
  complete is not. A DLT record whose length runs past the end of the data waits for its rest,
  a corrupt length too: a damaged file hides the records after it until it grows past that
  length. A stream (`log_core/stream_source`: `StreamSource`) is a
  `Transport` (`log_core/transport`: blocking `read`, `link`, `stop`; it reconnects by itself,
  and `stop` must break every wait of it) read by a thread of the source into a spool file,
  which the reader maps as a growing file (`PolledSource`). The writing side is `SpoolWriter`
  (the thread, the file, two atomics `_written` and `_done`, set whatever ends the thread; a thread that ends by itself, on a spool it can't write too, stops its transport and reads it to the 0 where it lets its port go);
  `state()` tells the bytes counted (`tail` = the least of the mapping and `written`: a write
  that failed halfway leaves bytes past it), is `ended` only once the last bytes are polled in.
  A mapping that can never follow the spool (`MappedFile.room`, `StreamSource.spoolRoom`: used
  up or never there; a failed map that may pass is tried again by the next poll) stops the
  stream taking bytes (`RingSource.stopTaking`): it ends with what is mapped, readable. A stream
  is to keep about `spoolLimit` bytes (`RingSource`, `docs/stories/stream-ring.md`): its document
  trims the head of the log between passes (`domain/ring_trim`: the policy, `LogIndex.trim`),
  and `RecordStore.trim` releases the bytes of the records gone. It cuts up to the bytes split
  into records (`trimBound`; not past the last record while a message is open, nor past the lowest
  offset held: `RecordHold`, RAII, its offset kept by the store while it lives, a lease holding from
  its first record, a file opened to be read from its start; while a file of a stream is saved,
  the spool may grow past `spoolLimit`, a decision: the file is not lost). Leases give way: once the
  bytes outgrew the limit by much and only leases keep the head (`ring_trim.roomWanted`),
  `RecordStore.askRoom` sets an offset; a lease from before it is asked
  (`Records.yields`, seen by `givesUp`), one taken later begins past it. It doesn't grow while a
  lease asked is held, and is taken back by `lease()` with none left if another hold keeps the room. The last record
  stays unless more bytes without a record follow it than a record can be (`lastRecordRoom`),
  an open message closes after that many too (`RecordStore.append`),
  and a log that makes no record (a format that doesn't read the stream) lets its bytes go too,
  or its spool would have no limit. So a trim may take bytes and no record (`StoreTrim.moved`),
  and the live bytes may begin inside what a format would call a record; every reader of the bytes
  stops at the head (`State.head`: the format detection reads `data[head .. tail]`, the index and
  the catalog of transfers only what they hold; a reader that holds the log reads from its hold on:
  below the head nothing can be read, on Windows a read there faults). The holders of a
  `SharedSource` (documents read over one capture: one opened anew in the place of the other, or
  read beside it) each tell where they let the head go, the source releases as far as all of them
  did (a hold of another store could read below: a store reads down to its own head, not the
  source's), at a release or a poll on the thread that polls, not when one closes (a store
  closes on any thread), and takes no more once all of them asked; the policy decides by
  the first live record, which a trim moves either way. A document that will trim no more (it
  failed, its source is lost) tells its stream to take no more bytes (`RingSource.stopTaking`),
  and so does a holder that follows a document no more: `AppSession` tells one whose reopen
  failed (`Document.giveUp`), or its spool would grow with no limit; such a document says its
  source lost itself, so that its views and the mark of its tab agree and Retry opens it anew. Such a
  holder that lives on would keep the head while another holder takes on, and it can't be left out
  of the minimum (it reads down to its own head), so it follows the others: between passes its
  document trims to the least head they let go (`SharedSource.followPoint`, 0 for a holder that
  didn't ask to stop or with nobody to follow) instead of by its own policy, past what it split
  too (`RecordStore.trim` with `pastScanned`: every record before the cut goes, the last one and
  an open message too; the holds and leases still bound it, the leases asked for their room as
  usual). A full store's document follows the same way, though it hasn't failed. The head is
  released at the start of a record (or among bytes of none),
  `State.head` tells it at once, the thread of the writer punches the hole between its writes
  and as it ends (`AnonFile.release` through `SpoolHoles`; a file system without holes keeps
  every byte), on Windows the private memory of the head goes too (`MappedFile.dropHead`: a
  read below the head there is a fault nobody catches). The spool is an
  `AnonFile` (`utils/anon_file`): a file made in `sourceTempFolder()` of `log_core/temp_folder` whose name is
  removed at once on Posix (`mkstemp`, `unlink`), deleted on the close of the last handle on
  Windows (`FILE_FLAG_DELETE_ON_CLOSE`), so that nothing is left on the disk after a crash or a
  kill and nothing is cleaned at the start; the writer writes at offsets (`pwrite`, `WriteFile`
  with an offset) and the reader maps a copy of the handle (`MappedFile.of`). A closed source
  keeps its last tail. A transport keeps its `TransportState` (stop asked, link told) and
  `RetryPace` (one attempt per delay at most) from `log_core/transport`, and a `WakeSignal`
  (`utils/wake_signal`: a pair of sockets, fired once for good) that its `stop()` fires: every
  wait of the thread that reads waits on it too (`waitForAttempt`, `select`, `poll`), so a stop
  breaks it at once, with no slices to wait out.
  `close()` stops and joins the thread: the holder calls it once no pass reads `data()` (the
  slices are gone), never from a finalizer, and always (a source not closed leaves a thread, and
  its spool until the process ends). It waits `SpoolWriter.stopWait` at most (the UI thread
  calls it): a thread that doesn't end by then (a resolver, the open of a device) is left, a
  daemon, and it closes the spool itself as it ends: who closes it is decided once
  (`SpoolWriter.Life`, changed by a `cas` only), so the descriptor is never closed under a write.
  `TcpTransport` (`log_core/tcp_transport`, `std.socket`) is the first transport: a client that
  connects again at every loss (`retrying`, at most one attempt per retry delay) and never ends
  by itself; `stop()` shuts the connection down and fires the signal that the wait of a connection
  under way and the pause wait on (not the resolver of a host name).
  `UartTransport` (`log_core/uart_transport`, over `utils/serial_port`: a tty of Posix, a COM
  port of Windows, 8N1 raw) opens the port again when it is gone or not there yet, with the same
  rate of attempts; a read of the port waits on the port and the signal (`SerialPort.read` with a
  wake handle, `poll`), on Windows in slices of 50 ms (a `ReadFile` the signal can't break), and
  the port is closed by the thread that reads it.
  `UdpTransport` (`log_core/udp_transport`, `std.socket`, IPv4) listens on a local port of every
  address (`UdpEndpoint`; the tests bind the loopback): `online` once the port is bound (whether
  anyone sends can't be told), `retrying` while it can't be (another program holds it), with the
  same rate of attempts; a non-blocking socket waited on with the signal by the thread that
  reads (all three pause by `waitForAttempt` of `log_core/transport`). A datagram is made bytes by `DatagramFramer`
  (`log_core/datagram_framer`, socket-free): an empty one is skipped (a read of 0 ends a
  stream), the stream is text or binary by its first datagram with more than NULs
  (`looksLikeText`, decided once), a text one loses its trailing NULs and gets a "\n" when it
  has none (else its last line waits and the next datagram glues to it); a read takes every
  datagram already there that fits. The boundaries of binary datagrams are lost in the spool.
  Multicast is not there yet: where it goes is in `docs/backlog.md`.
  A stream is a document by its address, written as a "path" (`log_core/stream_address`:
  `tcp://host:port`, `serial://<port>?baud=N`, `udp://:port`; a bad one is refused with a reason), so tabs,
  recent files, the format chosen for it and `findBySourcePath` take it as they take a file;
  what differs between a file and an address is in `sourceKey` (the spelling used as a key: the
  recent list, the open documents), `sourceExists` and `sourceDisplayName` (the name of a tab),
  and the same address opened twice shows its tab, not a second capture.
  `log_core/source_open.openByteSource(path)` is the one place that makes a source of a "path"
  (`LogDocument` opens through it): a file, a file of an archive (below), or a stream with its transport and an anonymous spool
  (`sourceTempFolder()` of `log_core/temp_folder`: a disk, `/var/tmp` on Linux unless TMPDIR is set, the temp folder of the user
  elsewhere; the temp folder of some Linux systems is memory). The format
  of a stream is detected by its first bytes, as of a file empty when opened. Opened anew in another format (the first
  bytes tell it, "Reopen as") a stream keeps its capture, which can't be had again:
  `Document.reopenedOver` gives a document over the same source (`log_core/shared_source`:
  closed by the last holder); Retry (the source lost) has the source anew, a new capture. A format
  guessed before the first bytes, or by few lines (`Document.formatTentative`), is not remembered for the log; a
  format chosen (by hand, or remembered) for a source with no byte yet is, but its variant is a
  guess till the first bytes tell it, each time the source is opened empty (`domain/first_bytes`). The
  mark "auto-detected" of a stream's list of formats comes from the bytes taken
  (`Document.detectedStreamFormat`, kept by `domain/detected_stream_format`), of a file from its path (`ui/detected_formats`); a stream
  of the recent list has none. The anchors (numbers of records) of an address are not kept
  (`isStreamAddress`). What the tab of a stream shows is a kind-free `StreamStatus` the document
  tells (`domain/stream_report`: what is told and when, the wait of a stream without a record
  too; `domain.document.streamStatusOf`: link, ended, failed = `spoolFailed`, `sourceLost` or
  the document done for (`DocumentState.error`),
  receiving = the bytes that came to it (`ByteSource.State.received`, told with no poll, so while a pass runs too) grew within `StreamReport.receivingHold` by the document's clock: time
  for what is shown, not a guess about records), told when it changes and the first time
  (`StreamStatusChanged`, forwarded by `DocumentStore`); the ui decides which documents are
  streams (`ui.md`). A stream had from a port of this machine instead of a connection
  (udp, serial: `StreamAddress.byPort`, `byPort(path)`) is told to its main view machine by `DocumentUi`
  (`makeMainViewFsm`, `MainViewContext.byPort`), which only carries it into
  `StreamConnectingView` / `StreamWaitingView`: `resources/status-view.js` words them (the
  title "Opening the port..." instead of "Connecting...", the details of both by the port); `domain`, `StreamWait` and `Transport` don't
  know the kind. A new kind of stream is:
  `StreamAddress.Kind` with its scheme in `parseStreamAddress`, `isStreamAddress`, `toString`,
  `sourceDisplayName` (its kind as the dialog names it, then where it comes from) and maybe
  `byPort` (`log_core/stream_address`), the `final switch` of
  `openByteSource` (`log_core/source_open`) and of `streamFields` (`ui/recent_files`), and the
  window: `resources/stream-form.js` and `resources/stream-dialog.htm` (a button of `#kinds`, a
  group of fields shown by the attribute `kind` of `main`).
  A file truncated (`PolledSource.truncated`), or empty
  when opened and of another format (or, a format chosen, another variant) than it was opened
  with by its first bytes (`LogDocument.detectAnew` over `domain/first_bytes.FirstBytes`: told
  once enough came or after `detectWait`, again while no format reads them and they come, given up
  when the head is full, nothing more came for `detectWait`, or `detectLimit` (5 s) passed; passes wait for them unless a
  format was chosen; a format chosen the bytes don't show, another one does, stays as chosen, its
  variant too; one whose columns the lines tell, custom text, waits for them however long and is offered as `BetterFormatFound`), is opened anew: the document publishes
  `ReopenWanted` (with the format the bytes tell) and builds nothing more, going on as it is, so
  that `AppSession` sees the format change; it opens it in its tab (`reopen`; a stream keeps its
  capture, above; the script's `onDocumentReopened`). First bytes that confirm the format of a log
  chosen publish `FormatReplaced`; of a format whose creation reads the head
  (`FormatInfo.readsHead`: pcap, its interfaces) they publish `ReopenWanted` with the same choice
  instead, so the format is made by the head and its descriptions are read the usual way (a format
  swapped under a FIBEX still being read would lose the head when the FIBEX comes).
  A format detected by few lines (plain or custom text: `registry.linesToTell`) stays a guess (`formatTentative`), and
  `LogDocument` detects it again as lines come (`domain/format_recheck.FormatRecheck`, which waits for lines while the records are
  shown; `FirstBytes` waits by time before there are any): by enough of them for good, before that once a log shown as plain text went
  quiet. The same answer by enough lines publishes `FormatReplaced` (to be remembered), another one `BetterFormatFound`,
  which the holder may leave: the document goes on as it is, unlike after `ReopenWanted`. `AppSession.takeBetterFormat` opens
  the log anew in its tab, unless an anchor or another holder (`DocumentStore.holders`) has numbers of its records, the
  source is lost, it can't be opened or the path has another file by now (`Document.isSameLog`): nothing changes then.
  No pass starts while the holder answers it. A guess left so (`Document.formatOutdone`) is no longer joined by an open that
  detects the format, of the window or of an agent (`Document.isAsDetected`), and no guess is joined for a format remembered (`AppSession.documentReading`).
  Custom text chosen stays chosen, but columns told by few lines are a guess too (`Document.columnsTentative`): detected again
  likewise (the template only), the format remembered without the template till then.
  A guess makes the file forget the format it had, but is remembered with the anchors of a file, whose numbers are of its
  records: from the first to the last of them (`AppSession.rememberedChoice`, `rememberFormat`: only a tab changes it).
  `AppSession.reopenAs` (Reopen as of a tab): a format of the same records (`FormatChange.decoding`)
  is read anew into the same document (`reopen` over `DocumentStore.replace`, as Retry); other
  records are another document, in the place of the tab (`DocumentTabs.replace`: its place and
  whether it is active): one another holder holds already if it reads them (`heldToJoin` with
  `FormatRequest.pick`, `joinTab`'s `filterJoined`: the filters of the tab, no anchors of the file
  added), else one opened now (`openAnew`: over the capture of a stream or of a file still
  unpacked, `reopenedOver`, which works beside a document still held). The tab before is let go
  by the code of closing it (`letTabGo`: its UI side, its hold, the window told the id closed; on a
  document that lives on, what it filtered and searched goes, `Document.filterAnew(null, null)`,
  amid a load and on a stream too, where `requestCancel` leaves a filter running with the load); a save of a file sent in the
  log goes on for the new id (`AttachmentSaves.moved`). It answers the id the tab shows then
  (`ReopenResult`); the script moves the panel to it (`ui.md`, Document Panels).
  The user may pick a format (`AppSession.reopenAs`, `openFileAs(path, formatId)`, an empty id
  detects the format again, `openFile(path)` opens as it was last time: the factory
  gets `ChoiceOrigin.picked` (`detected` when the document a reopen replaces was detected, its first bytes telling the format or not; the variant they tell of a chosen one stays chosen; `Document.formatDetected`), `LogDocument` takes the variant and encoding of `registry.choiceFor` and no
  other format stands in for one that can't read the file; a `FormatException` says why:
  `unrecognized` (detection) or `unreadable` (the format asked for), the failure of the system
  is any other exception; `OpenResult.failureJson` carries the `kind`). Opened anew but by
  Retry (a format picked, a file truncated or told another format) the file loses its anchors,
  in the document and in the recent list: a record number may name another message now. Retry
  keeps them while the records stay the same (`formatChangeOf`); the filters stay always. One
  predicate of `reopen` decides it (`AnchorsOnReopen`, given by the caller); the handler of
  `ReopenWanted` drops the saved ones at once, so a reopen that fails and a Retry after it
  don't bring them back.
  A document is never given a format of other records in place: its holders keep the
  columns of the format they opened it with (`DocumentFilters`). But an id outlives its
  document when the file is read anew as it is (Retry, `ReopenWanted`: a file truncated, or told
  its format by its first bytes): `DocumentStore.replace` may put a document with other columns under it, and
  whoever keeps state by that id (the rows and the column set of its tables) is told by
  `AppSession.reopen` (`ViewListeners.columnsChanged(docId)`, for the records changed only):
  a holder added later is told by it too, or paints the new rows by the old columns (a crash
  once). If it can't be opened, it
  is shown lost, with Retry. Room to grow: `utils/mapped_file` reserves address space after the file
  (`roomFor`, or the room asked for: `MappedFile.of`, a stream's `spoolRoom`, the usual one
  when that much can't be had) and maps the new pages there (`MappedFile.grow`), the slot of
  the fault handler growing with it. On Posix a grow maps a step (`growStep`) past the end of
  the file at once, every growing file alike: macOS keeps each mapping a region of its own, a
  piece a poll would make millions in days; data() never reaches the pages past the end (they
  fault), and a file system that refuses to map past it gets what the file has. On Windows (placeholders, Windows 10 1803+) whole 64K pieces of
  the file at its open are a view, the rest and what is written later are read into private
  memory after it (`readTo`, at most `readPerGrow` a grow), and the fault handler guards the
  view only. Without room (an address space limit, an older Windows) a file is mapped as it
  is and doesn't grow.
- The filter and search indexes are built in parallel blocks on `std.parallelism`'s task pool
  (`utils/parallel_scan`), appended in order as the blocks before them are done; the offset
  index is built sequentially. A format and a filter are called from several threads. A block
  checks a cancel, a lost file, records closing, a lease asked for its room (`Records.yields`) and the stop of the scan (`ScanStop`: a
  failed delivery) every `stopCheckRecords` records, and all but the stop again before it is
  delivered (`Records.givesUp`): a block cut short is never delivered,
  the scan returns false. The index grows block by
  block while the scan runs: keep it so, the results are shown before the scan ends.
- `LogIndex` is the holder of its parts (`domain/index/`), which are not thread-safe: it owns
  the mutex, the worker and their lifetime. The parts:
  - `RecordStore` (`record_store`): the source, the format (with what else it is, asked once:
    `FormatFacets`) and the offset index, which grows at its end; the ring of a stream lets its
    head go (`trim`), the numbers of the records left stay. The format may be replaced by one of the same records (`replaceFormat`, while no
    pass runs); a `Records` decodes by the format it was given with, so a reader of a lease
    goes on with the format of before. A format that is a `PartedFormat` (`log_core/log_format`: its records may be
    numbered parts of one message, pieces of a text cut at a limit, or byte ranges of one) has its parts joined into one record as they are found
    (`message_parts`, each record placed by `part_joiner`): `findRecords` asks the format, without the lock, what each record may
    be (`MarkedFormat.marksOf`, once a record for every question: a `RecordMark` byte a
    record of its `Bunch`), `append` asks `partOf` of those marked a part only, and of
    every record while a message of pieces is open (`PartJoiner.followsPieces`: what goes
    on with a cut piece has no mark), and of every 32nd while one of ranges is (its time
    gives a message up). Every
    record goes to the offset index at once
    but the later parts of a message: they are fragments of its head (the joined bit of
    its `OffsetIndexItem`), a list in the tables of `MessageParts` (`message_parts`: the
    joins and the fragments, placed by `PartJoiner`; byte ranges of a message, many of them open
    at once, by its `RangeJoiner`), which `Records.decode` follows
    (`Records.partsOf`: how many parts a record is joined of). A `Records` reads the joins
    of the messages closed when it was given (`JoinsSeen`).
    `length()` and `records()` stop before the head of the oldest message still open
    (`RecordStore.holding`): its text may still grow, and its join and fragments still
    change. The end of the data closes every message (a source
    may tell its end without more bytes: `LogIndex.behind` counts what is held then). A
    file never tells it: the document gives the messages of ranges up once one has held the
    rows for a second (`domain/held_wait`; `LogIndex.rangesHeldFrom`, `closeRanges`, which a
    pass does). An
    `append` that fails halfway leaves the store refusing every later one. A format that
    is a `TransferringFormat` (files its writers send in the log, the file transfer of
    DLT) has them cataloged as their records are appended (`transfers`): `append`
    asks `transferOf` of the records marked a transfer and gives the catalog the message
    with the number and offset of the record. A format with a Time column (a `TimedFormat`)
    may have the times of its records summarized by blocks (`time_summary.TimeSummary`, of the
    first Time column, `TimeSummaryOptions`), kept by the store (its life is the store's, its
    readers' the leases') and built by its holder on request (below: the time summary stage);
    the load reads no time, but of a log whose times have no date or no year (`TimeKind.LocalNoDate`, `LocalNoYear`): the store counts the
    days or years of its records as they are appended (`counted_periods.CountedPeriods` by the rules of `clock_days.ClockDays` and
    `calendar_years.CalendarYears`, over a `period_list.PeriodList`; one writer, in order), by the times the scan itself gives
    (`ScanTimedFormat.scanTimes`) or those read where the bytes of the date change (`DatedFormat.dateKeysOf`: syslog, logcat; `times_to_count.CountedTimes` chooses, off the lock),
    and `Records` adds the day or year to every time
    it reads, `timeOf` and `decode` alike (24:01 after midnight, written 00:01). The day after the last step back may be
    another in `Records` taken later, so no block of the summary goes past it (`CountedPeriods.decided`). Switched off in one place:
    `FormatFacets.counted` not set. A date with no year is written out by `log_message.asWritten` (a year added is 366 days). The store gives the blocks to build (`timesBehind`,
    `timesCovered`) and takes them built (`appendTimeBlock`, under the holder's lock). A summary
    that can't grow is of no use from then on. A reader reads the blocks built below the length
    of its `Records`, counted with them under the lock (`Records.timeBlocks`, a `TimeBlocks`:
    none, or none yet), and the time of a record by `Records.timeOf` (`TimedFormat`, the
    column's kind only: one place), and what a record is to a file sent in the log by
    `Records.transferOf` beside `timeOf` and `partsOf` (none at once while no record of the log was marked a transfer,
    `RecordStore`'s marks of all its records taken with the `Records`, not the catalog: a lone end is marked though never
    cataloged; then `marksOf`, then `TransferringFormat.transferOf`; none for a joined record), asked by `LogIndex` with each row it fetches (`fetched`, after the decode, outside the lock:
    only the table fetches items, so only the rows on the screen and those copied pay; nothing of it goes through
    the decode or `LogMessage`) into `DocumentItem.transfer` (`RecordTransfer` of `domain/attachments`: its numbers;
    the name copied, `DocumentItem.transferName`), with the count of packets the start of the transfer of a packet told,
    read of the catalog for a packet only, under the lock taken once more (`LogIndex.packetsOfPacketAt`,
    `Transfers.packetsOfTransferAt`, a binary search of the packets in turn by offset: a packet keeps the index of its
    transfer, 16 bytes still; between the two locks the catalog only grows: the UI thread fetches and trims). What a `Records` reads of the format (`FormatFacets`: the
    format, parted, transferring, marked, timed, counted) is taken with it. The catalog keeps numbers only (the record
    that opened each transfer, the offsets of its packets in turn); `LogIndex.attachments`
    reads the opening record and the first packet of each (on the UI thread, without a hold: the
    trim is on that thread too) and `attachmentOf` makes the file of them, its name and its type, and `openAttachment` opens one to be read on any
    thread (`domain/attachments`: what a transfer is to the user; `AttachmentBytes`): the offsets
    of its packets in turn taken under the lock, the log held from the record that opened it
    (`RecordHold`), read after its document is closed or replaced too, closed explicitly once read.
    A pass publishes `AttachmentsChanged` when the catalog or its loaded state changed; the session
    writes a file of the bytes in the background (`AppSession.startSaveAttachment`,
    `ui/attachment_saves`: one save at a time, what the script is told; `ui/attachment_save`: an
    `AttachmentJob`, beside the file, then in its place), cancelled and joined only when
    the application ends; it reads the text of a file in the background too (`AppSession.startAttachmentText`,
    `ui/attachment_text_reads`: one read a document, a new one, the tab closing or the log opened anew
    gives the one before up; `ui/attachment_text_read`: an `AttachmentJob` reads and decodes it into
    UTF-16 for the script). Its promises across threads: the records below the length of a `Records`
    a reader was given are read by any number of threads while one writer appends after them, and
    while a trim cuts no further than the bytes held. The holder gives a
    reader its `Records` (under the mutex, or by starting the thread or task that reads)
    and lets the store go (`release()`) only once no scan reads it: `LogIndex` joins its
    worker first, and a scan returns only when its blocks are done. Closing the store (the
    last `release()`) frees the offset index too: it is a class, and the GC doesn't see that
    memory. A reader on a
    thread of its own (another holder of the document) leases the records instead
    (`Document.leaseRecords`, `RecordsLease`, taken under the mutex: a `RecordHold` from their
    first record, which may be past the store's (`askRoom`), so the ring cuts before them and not after; a lease of no records holds no
    bytes): the store is counted, `LogIndex` and each hold, and the last to let it go closes it, on
    any thread (a stream's source waits for its writer there). Records are read only under a hold at
    or before their first record. A hold kept by an object the GC finalizes never lets go (its
    destructor can't touch the store then): the ring cuts no further for good. Closing the document only
    marks the store closing (`Records.closing`) and doesn't wait for the leases: a reader of
    one may be waiting for the thread that closes it. A scan checks the mark with a cancel
    and a lost file, and whether the ring of a stream needs the room of the lease
    (`Records.yields`: it stops halfway);
  - `ViewIndexes` (`views`): the filter and search indexes, the rows of the two views;
  - `MatchStage` (`match_stage`): how far the filter or the search of a pass has got;
  - `scanMatches` (`match_scan`): the parallel scan of a range for the anchored and
    matching records, over `Records` only: what another reader of the records (a search
    of its own, apart from the views) scans with too. It takes the pool its blocks run
    on (the shared one by default): a reader that shouldn't slow the window down scans on a
    pool of its own, and folds likewise. An optional `ScanProgress` counts the positions of
    the blocks scanned to their end in any order, ahead of what is delivered in order (a block
    waits for the ones before it): the MCP tools report it as `looked_at` beside the in-order
    range, which alone sets `next` and what is shown. A scan's blocks have one frame with the folds
    (`block_loop`: the loop of positions, the check of a stop every `stopCheckRecords`, the
    progress; `scanMatches`, `foldRecords` and `foldTimes` give it the body of a block as a template
    argument); the scans of trees (`log_algebra/node_scan.blockNumbers`) take its constants only and
    have a loop of their own: a change of the stop or the progress goes to both. A scan in portions drains the blocks in flight at the end of a portion and starts none
    (`utils/parallel_scan.portioned`): no block is scanned twice, a portion runs over its time by the
    blocks in flight;
  - `foldRecords` (`record_fold`): the parallel fold of a range over `Records`, for another
    reader (a count by a value, the first and the last record of a group): each block folds
    into an accumulator of its own, merged in the order of the blocks (`parallelFold` of
    `utils/parallel_scan`), so nothing is decoded again on one thread; `foldRecordsAt` tells the
    fold the position of each record too, and a block may write the caller's memory of its own
    positions, which the merges of it and the blocks after it see (the contract of `parallelFold`:
    no block writes once it returns). A reader apart from
    the window scans and folds on a pool of its own: on the shared one its blocks queue
    before those of an index, and closing a document waits for its index's scan;
  - `ProgressReporter` (`progress`): publishes the `PassProgress` of a pass, throttled;
  - the time summary stage (`LogIndex.buildTimes`, over `foldTimeBlocks` of `time_scan`, on
    its `foldTimes`, the times of records by positions folded without decoding: a
    block of the summary folded from the times of its records, `Records.timeOf`, in parallel
    (a time unset, `log_message.timeSet`: a moment of 0, as a DLT record without a storage time, is no
    time there, in `TimeColumn.timeOf` and in the values of a record, `column_values.writeColumnValues`:
    "-" in a cell, no value in the answers of MCP and the keys of the engine),
    delivered in order, a block of a lost file never). Only once asked for
    (`Document.wantTimeSummary` → `LogDocument`, told to `LogIndex.wantTimes` between passes:
    the MCP tool run_script asks it with its lease, `InvestigationLogs.lease`; the File Info page
    asks it for the time range of the log, `AppSession.timeRangeJson` over `time_search.timeRangeOf`), and only in a
    pass started with nothing else behind (`LogIndex.onlyTimesBehind`, decided by `runPass`:
    `buildsTimesOnly`): a pass of its own after theirs ended, so their end is told at once; the
    document keeps the kind of the pass running (`LogDocument.PassKind`). No operation of the
    user: no progress, no operation told; its end, however it ended, is told by
    `TimeSummaryPassEnded` (the File Info page shows the range anew); a summary that can't grow ends it,
    only a lost file fails the pass. A poll of the source due goes first: such a pass doesn't start until the source
    was polled, and one running is stopped by it while the source is still written (not
    complete: a quiet one has nothing new), the next pass of the summary going on from its
    blocks. The summary grows with the log a pass of its
    own after each load of new bytes, by whole blocks; a reader reads the records after them
    by their time alone (`domain/time_search.summaryTail`, past it a sample and decoding).
- The offset index grows over `utils/chunked_array` (`domain/index/`):
  - it grows by chunks (mmap / VirtualAlloc) up to 2^32 entries;
  - entries never move, which is what lets the indexing thread read the offset index without
    the mutex while the UI thread reads under it;
  - its head may be let go (`releaseBefore`, whole chunks), the numbers of the entries left
    staying: only a ring's trim does, while the readers that hold the log read the entries after
    the cut (the chunk of the cut stays; `first` is read by them only in the asserts of a debug build);
  - the filter and search indexes (`FilterIndex`, `SearchIndex`) are `utils/sorted_numbers`
    (`SortedNumbers`): the record numbers found, in buckets of 65 536 records, each a sorted
    array of their lower 16 bits (2 bytes a record) up to `arrayLimit` and a bitmap of 8 KB past
    it, never back. A change may move what a bucket holds: another thread reads them only under
    the mutex of `LogIndex`, or while nothing writes them (the blocks of the search stage read the
    filter index, which only the filter stage, done before it, and anchors with no pass running
    write). The n-th number is a search (`opIndex`), a step from where a `SortedNumbers.Cursor` read last (each view keeps
    one in `ViewIndexes`, so the table's rows read one after another are cheap; reading a row moves it,
    a write: `mainRecordAt` / `searchRecordAt` only under the mutex, even with no writer): a scan over the rows of a view reads them a
    run at a time (`ViewIndexes.mainRecordsAt`, `copyTo`; the `recordsOf` form of `scanMatches`
    and `eachDecoded`), and whether a record is found is a bit (`positionOf`). Their head is let
    go by whole buckets, the positions staying;
  - the offset index (`OffsetIndex` = `CompactOffsets`, `offset_index`) is an array of
    `OffsetIndexItem` to `RecordStore`, 4 bytes a record inside: blocks of 4096 records keep
    their first offset once (`_bases`), a record its distance from it in 30 bits, the joined
    bit and a far bit; a record over 1 GB past its block's start keeps its full offset in
    `_far` and its place there. An append writes the far offsets and the block starts first
    and the records last, at once: a failed one changes nothing a reader sees, and a block
    start it left is replaced. At most `maxAppend` records an append (a bunch). A template,
    so that reads are inlined into `record_store`.
- `scanRecords` can resume and leaves an incomplete last record for a later call, unless
  `final_` (the source ended: `ByteSource.State.ended`): a growing file and a stream rely on
  it, so keep that contract.
- The view status shown to the user comes from the state machines `ui/main_view_fsm` and
  `ui/search_view_fsm` (on `utils/fsm`), free of Sciter so they can be unit-tested.
- A view shows its rows while an operation fills it. The contract is `dataVersion` of the
  view models: it changes when the content is replaced (a load, a filter, a search starts);
  under one version the content only grows at its end, rows appended in order, none moved, so
  the table keeps its rows, scroll and selection and counts the new ones. The end of an operation keeps
  the version. The script grows a table on any view event of the same version, `ready` too:
  meant for sources that never end (story: `docs/stories/live-results.md`). One exception:
  an anchor adds or takes out the row of its message in place under the same version, while
  the view grows too. The script learns it from the answer of `setAnchor` (`rows`) or from
  `onAnchorApplied`, which the session queues before the view events of the same round
  (`AppSession.takeScriptCalls`): the table reads that row again (`anchorApplied`) before it counts
  the rows the view grew by. Another exception: the ring of a stream lets rows go from the top
  of the views under the same version (their positions are absolute: the rows left keep theirs).
  The document tells it by `HeadTrimmed`, published before any event that follows the trim (the
  ends of the operations a pass ends with, the events of later passes) and delivered in the round
  of the trim (the document dispatches its events again while a trim is to tell: in such a round
  the events published in its first dispatch come a round earlier, after it); where each view begins now is read of it (`DocumentView.firstPosition`: a view
  built anew begins at its own first, 0 after a filter or a search, the first record left with
  no filter). The session tells the tables at once (`ViewListener.headTrimmed`, before the views
  shown of the round). The same log opened anew in its tab by the format its first bytes tell is
  told likewise (`ViewListener.reread`, before its views): `DocumentRows` marks the new lists till
  a view has content `ModelChange.keepsFollowing`, so a table that followed its end follows on
  (rule 30 of `.ai/rules/ux.md`); a table's rows are the positions of its view less the first it was told
  (`ViewChangeTracker`), and the rows gone reach `ptable` as `ModelChange.Kind.headGone`: the
  window, the rows picked, the text selected and a press stay with the rows left. So a row of a
  table is valid only at the moment it is told: the script keeps messages, never rows, and asks
  the table for the row of a message when it uses it (`rowOf`; the items of a context menu carry
  the message).

## Archives

An archive is a folder in a path: `/logs/bundle.zip/dir/trace.dlt` is one string in the recent
list, on the command line and for MCP (`utils/archive/archive_path`: split at the first existing
file up the path; a file has no files under it, so no path is both). A gz is its one file, by its
own path, its format told by the name of its log (`withoutGz`: `trace.dlt.gz`). Read by zlib only
(`etc.c.zlib`): zip (stored, deflate, zip64), tar (ustar, GNU long names, pax), tar.gz, gz
(`utils/archive/`: knows nothing of logs; the metadata macOS puts in archives, the "._" files and
the folder "__MACOSX", is no file). Which kinds hold files and which is one file: `holdsFiles`,
the one place. The tests make their archives with `utils/archive/samples`.

- Where a path is a file of the disk, it is that of its archive (`diskFileOf`): whether it is
  there (`sourceExists`, the recent list), the folder shown (`AppSession.showInFolder`), the size
  and time `ui/detected_formats` keeps its detection by. That detection reads the head of the file
  unpacked only where it is cheap (`cheapMemberHead`: zip, tar, gz; not a file of a tar.gz, which
  would be unpacked up to it on the window's thread): nothing is marked then.

- MCP: `openLog` takes a file of an archive by its path in it, checks it is there by its archive
  (`InvestigationLogs.open`), and refuses an archive that holds files with the way to write a path in it;
  a file not in the archive opens and fails to load, as in the window. A finding is stamped by the
  archive (`log_core/stream_address.sourceStamp`, the window's jump too): a change of any file of
  the archive counts as a change of each.

- Opening a file of an archive is loading it: `log_core/archive_source.ArchiveSource` unpacks it on
  a thread of its own into an `AnonFile` (in `sourceTempFolder()`), the reader maps it (see the Windows item below).
  Its state is `filling` till the thread is done (`ByteSource.State.filling`, `expected`: the
  size of the file), so the load of the index goes on till it ended and its progress is of the
  whole file (`LogIndex`: `loadReached`, the pass keeps `loading` while the source fills); a file
  that couldn't be unpacked to its end ends with `State.failure`, which fails the load with it
  (the tab: "Failed to load the file" and why). Nothing else changes for a source that doesn't fill.
  The thread (`Unpacking`) is asked to stop where it unpacks and where it looks for the file in the
  archive (`memberStream`'s `stopped`, every MB): a close doesn't wait a tar.gz read to its file.
  A source that fills is shared as a stream is (`SharedSource`, `LogDocument.reopenedOver`): its
  first bytes telling another format, or Open as, open it anew over the bytes unpacked; Retry
  unpacks it again.
- On Windows a file that grows after it was mapped is read into private memory, at most 16 MB a
  poll (`MappedFile.grow`, `readPerGrow`). So the thread sets the temporary file to the size the
  archive tells (`AnonFile.setSize`, in whole 64K pieces: a hole, the file is sparse) before it
  writes, and `ArchiveSource` maps it in the first poll after that (`Unpacking.sized`), the whole
  of it a view of the file; `data()` is what is written (`min` of the mapping and `written`),
  zeros past it. Till then `data()` is empty; a mapping that fails ends the source with why. A
  size the bytes of the file can't hold (`plausibleSize` in `memberStream`: of a zip more than
  deflate makes of its own compressed bytes, or than they are if stored; more than a tar has)
  isn't told: the file then grows as it is written, as one of a gz of 4 GB or more may (its
  trailer tells the size modulo 4 GB) or one the archive told too small. A mapping that can't
  grow to what was written (no room: `cantTakeRest`) ends the source with what it took and why.
- What reads an archive checks its mapping after reading (`MappedFile.lost`): a disk gone gives
  zeros, which are no file's bytes. The thread of `ArchiveSource` then ends with
  `archiveGone()`, so do `openableMembers` and `cheapMemberHead`.
- `archiveKindAt` reads only a regular file: a pipe or a device given as a path would hold the UI
  thread (`AppSession.openFile` asks it of every path). Of a name of a volume it lists the folder
  (`volumesOf`), on the UI thread too: the names only, a stat only of those of its stem. An open
  lists it a few times (`mainPathOf`, `archiveKindAt`, `MappedVolumes`): not cached.
- An archive cut into volumes is read as one (`utils/archive/volumes`): `x.z01…` with `x.zip` last
  (a zip of volumes: `PK\x07\x08` first, the offsets in their volume with its number), and `.001…`
  (numbers of one width, at least two digits, from 0 or 1, one of them led by a zero) or `.aa…`
  (2 to 4 lowercase letters) after `.zip`, `.tar`, `.tar.gz`, `.tgz`, `.gz` (one file cut anywhere,
  a zip too: its offsets of the whole). `app.log.1`, `x.gz.1`, `trace.dlt.001` are no volumes, nor
  a file alone past the first (`x.tar.gz.ab`). `volumesOf` finds the set by any of them from the
  names of its folder, and the first missing (a `.zip` lists it only beside a `.z01` or if it
  starts no zip; a `.zip` that is no regular file is never opened to look); `archiveKindAt` is the kind its first volume starts,
  or by the name if one is missing (the open then names it). `MappedVolumes` maps every volume
  (`MappedFile.fixed`: no room to grow, no descriptor kept on Posix; at most `maxVolumes`), once for
  all that read the archive at once (counted holders; shared only while every volume is still the
  file mapped: path, the file itself on Posix, size, time written), all of them read as one by `VolumeSet`
  (`utils/archive/volume_set`): what reads an archive takes a `VolumeSet` (`eachMember`,
  `memberStream`, `zipEntries`; one slice is a set of one). Its bytes are never copied whole: a
  stream reads the parts of the volumes one after another (`VolumeSet.slices`, `SliceStream`,
  `InflateStream`), only a header across two volumes is a copy (`bytesAt`, at most `maxCopied`).
  `lost` is of every volume. Every volume takes a slot of the fault handler (`maxSlots`, shared with
  the open logs; none left is a `TrTextException`): `Unpacking` lets its volumes go once it
  unpacked, `cheapMemberHead` maps none of a tar.gz. A set cut short (`ArchiveEndsTooEarly`, no end
  record of a zip) is told as its last volume may be missing; a zip of volumes with fewer than its
  end record counts, by both numbers.
- An archive of volumes is known by one path, of any of them (`mainPathOf`, in `AppSession.open`):
  its first volume, of a set of .z01 its `.zip` (the last one on the disk); the path chosen if that
  one is missing (the open names it). In the recent list, a tab, a path in one
  (x.zip.001/dir/a.log), and so `diskFileOf`. The name of the log of a gz of
  volumes is without the number (`withoutGz`: `trace.dlt.gz.002` → `trace.dlt`).
- The script keeps the archives it lists by the path the backend lists them by (`openFile`'s
  `{listing, archive}`, `OpenResult.archive`: its first volume, whichever was opened), not by the
  file URL a dialog gives: `onArchiveListed` tells that path.
- Opening an archive of files (zip, tar, tar.gz): `AppSession.open` answers `listing` and lists it
  in the background (`ui/archive_listings`, one at a time; `domain/archive_members.openableMembers`:
  the first 64 KB of each file through `detectFormat`, in memory). The script is told by
  `onArchiveListed`: the paths to open, cancelled, or a failure as of a file that can't be opened
  (the archive then in the recent list with why). `archiveListing(path)` answers how far it got
  for the window of progress, which asks itself: a modal dialog holds the news. The files listed
  are opened as the archive was: in the format picked for it (Open as), or each as it was last time
  (`resources/archive-open.js`).
- Opening an archive itself through `openByteSource` (MCP, a path given) refuses it with
  "{path} is an archive: open a file in it".

## If You Need X, Start Here (backend)

- Opening a file, tabs, views, search, settings as the script sees them: `ui/app_session`
- The xcall dispatch: `ui/main_window`; the columns as JSON: `ui/columns_json`; the
  value of each column of a record by its kind, for any reader: `log_core/column_values`
- Columns of the table for a document: `ui/table_columns`, `log_core/column_layout`
- The log table: the core `ptable` (`Table`, `ColumnHost`), text columns `ptable_text`, the log's
  model, columns and look `ui/log_table/`, Sciter `ui/log_table_behavior` and `ui/sciter_table/`,
  the script's calls `ui/table_script` (`docs/stories/painted-table.md`)
- Settings model and recent files: `ui/app_settings`, `ui/recent_files`
- Filter panel commands: `ui/filter_commands`; search chips: `ui/search_chips`
- The menu: `ui/app_menu` (model), `ui/main_menu_loader` (native macOS)
- Indexes and background work: `domain/log_index`, `domain/index/`, `utils/background_slot`,
  `utils/parallel_scan`
- A document and its views, anchors: `domain/log_document`, `domain/document`,
  `domain/anchors`; the progress of its operations from the positions of the index:
  `domain/operation_progress`
- Formats and detection: `formats/registry` (see `.ai/knowledge/formats.md`)
- Archives (above): reading them `utils/archive/`, a file of one as a source `log_core/archive_source`,
  their logs `domain/archive_members`, their listing for the window `ui/archive_listings`
- Files sent in a log (the file transfer of DLT): `formats/dlt/file_transfer`,
  `domain/index/transfers` (the catalog), `domain/attachments`, `AppSession.attachmentsJson`,
  the save `ui/attachment_save` (`AppSession.startSaveAttachment`), the type of a file by its first
  packet `utils/file_type` (it knows nothing of logs), its text for the DOM `ui/attachment_text`
  (decoded), read in the background by `ui/attachment_text_read` (`AppSession.startAttachmentText`), every text of a log for the DOM `ui/dom_text` (cleaned as the table's text:
  `ptable_text/safetext`); in the script
  `resources/attachment-list.js` and `resources/attachment-panel.js` (File Info). For a program of MCP:
  `log_script/script_attachments` (`AttachmentHost`), `mcp/tools/script_logs` (`ScriptLogs` the host),
  `domain/attachment_kind` (the kind and the format of a file by its first bytes), `InvestigationLogs.openAttachedLog`
  and `mcp/attachment_files` (a file opened as a log, written to the temp folder)
- Backend texts for the user: `utils/tr_text`, `ui/translations` (see `.ai/knowledge/i18n.md`)
- Looking inside the running app (builds with `--debug-channel`): `ui/debug_channel`, `ui/debug_protocol`,
  `resources/debug-eval.js`, the client `scripts/utils/app.mjs` (`.ai/workflows/preview-ui.md`)
