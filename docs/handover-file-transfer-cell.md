# Plan v4: a record of a DLT file transfer drawn as a glyph and a label in the Payload (branch file-transfer-cell)

Changed from v1 by the user (shownText as a @nogc function returning a slice; a text rectangle and pre/post
paint in place of a list of ornaments) and by the reviews (architecture, clarity, performance).

## What the user wants

- FLST, FLDA, FLFI, FLER show in the Payload a glyph of a file and a label instead of their decoded text:
  FLST `trigger_79_....tar.lz4, 113.9 MB`; FLDA `3 / 116681, 1024 B` (`3, 1024 B` when the total is not known);
  FLFI `end`; FLER `error -400` and the name if any. Not localized, parts joined by commas. Changed after the review
  (user, 2026-12-21): the marker of the record first (`FLDA 3 / 116681, 1024 B`), and FLST ends with its date as written; the unit
  stands next to the number (`113.9MB`, `1024B`; MCP keeps the space).
- The glyph is not selected or copied; the label is text, selected and copied as text.
- Copy rules as for every cell: a part copies that part of what is shown; a cell selected whole on Cmd+C, a row,
  a cell from the menu copy the full text (the hex dump).
- No search highlight inside such a cell.

## Words (written once in the `//!` of ptable/model.d, kept by every comment)

- text: the model's text of a cell (what a whole-cell copy gives; the head is cut from it). `full` only where it
  contrasts with a part in copying.
- head / body: only the two parts `CellPartsExtractor` cuts.
- shown: what the cell shows: the column's shown text, else the body. Positions, layout, drawing, hit tests and
  copied parts are in it.

## 1. ptable: the shown text

- `Column!Row` gets `shownText`: `const(wchar)[] delegate(ref const Row, const(wchar)[] text, wchar[] scratch)
  nothrow @nogc`: returns a slice of `text` or of `scratch` (a buffer of a fixed size the model keeps, given ready;
  a longer text is cut in it; valid until the next call: the model copies it into its row buffer); `null`: none for
  this row (the body is shown, the fragments asked as today); an empty non-null slice: an empty shown text. Not set:
  none for every row.
- `CellData` gets the shown text and a flag that it is the column's own.
- One function gives what a cell shows (`shownOf`: its own shown text, else the body by `CellPartsExtractor`); both
  `RowReader` (the entry) and `RowCopier` call it: selection offsets and copied parts can't drift apart.
- `RowReader` puts the shown text in the entry; copies the full text only when a head is cut from it. The entry's
  `CellData.text` / `CellInput.data` documented as "what the cell shows".
- `ColumnarModel` asks no fragments of a cell that has a shown text of its own (no matching over the hex of FLDA).
- `CopyCell` holds `CellTexts { full; shown; }`; `copyPart(in CellTexts, from, to, inFull)`,
  `copyCell(in CellTexts, inFull)`. The default rule then does what the user asked; no override in the log.
- Comments that become false are fixed: cellparts.d, rowreader.d, rowcopy.d, selection.d (`rangeText`: offsets "in
  what the cells show"), model.d (`Fragment`: units of which text).

## 2. ptable_text: insets of the text of a cell; the drawing around it by `draw` (v4)

- `TextCell` asks the column for the insets of the text of a cell, left and right (`textInsets(cell)`; none by
  default): the rectangle of the text is the cell's narrowed across by them, the same for any width (measure and
  layout get a width, not a rectangle; a rectangle-to-rectangle hook would make them call it on a made-up one). One
  function of `TextCell` gives the room of the text (the style's paddings + the insets) and every path uses it:
  measure, layout, `linesOf`/wrap, `spotOf`, the paragraph width, the cut line, hit tests, selection rectangles;
  `alignedAcross` takes the cell for it.
- No new paint hooks: they exist. `drawBack` (under the selection) and `draw` (over it) of `TableColumn`; a column
  draws around its text by overriding `draw` (`super.draw`, then its own), as `LevelColumn` and `AnchorColumn` do.
- The insets are answered from the data of the cell only; the width of a glyph is measured once per look
  (`lookChanged`); nothing allocated per frame (the no-GC steady-frame test stays green).
- A click on the band puts the caret at the start of the label by itself (`caretInText`).

## 3. domain: what a record is to its transfer, asked with the row (v4)

- Not through the decode (v3 rejected by the second review): the name can't be written once the payload builder has
  started (LogMessage's order), log_core would get a cycle (TransferKind in log_format imports log_message), every
  decode would pay (filters, search, MCP, scripts: +4 ns a usual record, +24 ns a record whose first argument is a
  named string), and it would be a second channel beside the facet the format already has.
- Through the facet, as `timeOf`/`partsOf`: `Records.transferOf(record)` (record_store.d): none for a joined record or
  a format that is no `TransferringFormat`; else `marksOf & RecordMark.transfer`, then `transferOf(data, offset)`.
  Called in `LogIndex.fetched` after the decode, outside the lock by the contract of `Records.decode`; only the table
  calls `fetchItem`, so only rows on screen and copied rows pay.
- Done after the review (2026-12-21, plan v2 of the checks): `Records.transferOf` answers none at once while no record of
  the log was marked a transfer (`RecordStore`'s marks of all its records, taken with the `Records`).
- The total of packets (the count its start announced; 0: not known) for FLDA only: `fetched` takes the lock once more
  (`LogIndex.packetsOfPacketAt`), by the offset of the record (plan v2; the first code took it under the fetch's lock for
  every row while the catalog was not empty). The catalog: a packet in turn keeps the index of its transfer (`uint`, with `next` as `uint`: `Packet`
  stays 16 bytes), found by a binary search by offset from `_packets.first`, equal offset only.
- `DocumentItem` gets the result: numbers (kind, serial, packet, packet size, file size, the total, error) and the
  name copied before `fetched` returns (TransferMessage's texts are slices of the data); reset on every fetch. Its
  type in domain/attachments.d beside `Attachment`.

## 4. ui: the label and the glyph

- The label: a nothrow @nogc writer into the scratch slice, in ui/row_cells.d beside the other cell texts. The size
  of a file by the rule of `bytesText` of MCP (`113.9 MB`; the Attachments list rounds the same way): the rule moves
  to utils as a @nogc writer (tenths by integer arithmetic), `bytesText` is built on it; a packet in exact bytes
  (`1024 B`).
- "shown" of ptable_text/runs.d (`shown(run)`, a run with its tabs as spaces) is renamed: one meaning of the word.
- The kind of glyph goes into `LogMarks` (packed by `packMarks`: marks.d keeps one encoding of `Extra`).
- The Payload cell gets `extra = marks` too (today it has none: a test and the comment of `documentColumns` change);
  its `Column!Row.shownText` (document_model.d) gives the label for a transfer row, `null` for the others.
- A `PayloadColumn : TextColumn` in ui/log_table/log_columns.d (as `LevelColumn`): its `textInsets` leave the band of
  the glyph for a transfer row; its `draw` draws the text (`super.draw`) and then the glyph in a font of symbols, in
  its own color (`LogPalette.transferGlyph`, `--transfer-glyph` of the themes: blue, user 2026-12-21; first it was the
  ink of the text). Only the Payload draws it, though the Anchor, Index and Level cells carry the same marks.
- Glyphs: 🗎 (U+1F5CE) for FLST, FLFI, FLER, 🗋 (U+1F5CB) for FLDA: trial, easy to change.

## 5. The font

- A subset of Noto Sans Symbols 2 (OFL) with these glyphs beside DejaVu's (resources/fonts, the license with it), a
  family of its own in table.css, a `LogFont` of the Payload's size that scales with it, the file in
  ui/app_resources.

## 6. Tests, measurements, docs

- Tests first: `shownOf` and the copy rules; the text rectangle in `TextCell` (hit, rects, measure); the catalog's
  "transfer of the packet"; `Records.transferOf`; the transfer and the total on the row; the labels.
- bench_rows against master on a DLT of gen-log (ordinary rows: noise expected); FLDA rows on the user's log with
  a transfer (gen-log writes none).
- Docs: .ai/knowledge/ui.md, architecture.md (cellparts, columnar, rowcopy, textcell, the catalog and LogIndex,
  `Records.transferOf` beside `timeOf`/`partsOf`), formats.md (`marksOf`/`transferOf` asked at the read of a row
  too), docs/stories/painted-table.md, docs/stories/file-transfer.md, the `//!` of every module whose responsibility
  grows (log_columns.d, document_model.d, marks.d, document_item.d, transfers.d, cellparts.d, rowreader.d, model.d).
- bench: also `--bench index` against master (passes must not change: nothing on the decode).

## Known, accepted

- After a stream's ring lets an FLST go, its FLDA labels lose the total (`3 / N` → `3`); a selection inside the
  longer label keeps offsets that no longer fit.
- `shownText` has a shape of its own (returns a slice, @nogc) while `text`/`extra`/`fragments` are plain delegates
  writing into a Buffer: by the user's choice; the others may follow later.
