//! The look of the log table apart from who draws it: its fonts (`LogFont`), its colors (`LogPalette`, named by a style through
//! `LogColor`), its spacing (`LogSpacing`) and the look that joins them (`LogLook`), the ink and the font of a level. The painter
//! and the columns of the log read it; the script fills it from the CSS of the themes (resources/log-table-look.js). Free of Sciter.
module ui.log_table.log_look;

import log_core.log_level : LogLevel;
import ptable_text.columnstyle : ColorId, noColor;
import ptable.ports : Color, FontId;
import ui.look : FontSpec, Look, TextLook;

/// The fonts of the table (`FontId`s): the family and the size by role; a host turns them into its fonts
enum LogFont : FontId
{
    level, /// the levels: 8pt as the other columns, `levelFamily`, always monospace
    aux, /// the other cells: 8pt `monospaceFamily`
    header, /// the titles: 10pt `monospaceFamily`
    levelBold, /// the louder levels: the level font made bold
    sign, /// the sign of a refusal pressed on: `symbolFamily` made big (19pt), the small sign grown
    groupHead, /// the head of a group of rows (the date) on its plate: the header font made bold
    payload, /// the Payload: 10pt, the font of the window (`bodyFamily`), or `monospacePayloadFont` when the settings ask for it
    headerNote, /// the note at the right of the header (`LogTable.headerNote`): 8pt `monospaceFamily`
    mark, /// the anchor and the sign of a refusal in a cell: 8pt `symbolFamily`
    markHeader, /// the anchor in the header: 10pt `symbolFamily`
    signHover, /// the sign of a refusal under the mouse: 14pt `symbolFamily`
    transfer, /// the glyph of a file sent in the log before the label of its record in the Payload: `transferFamily` at the Payload's size
}

/// The families of the fonts: the window's (the Payload; Manrope built in, resources/style.css names the same), the thin monospace one of the other columns, of the sign and of the
/// monospace Payload, and the monospace one of the levels, of thicker strokes (the Settings dialog sets the word of the
/// monospace Payload in the Payload's, resources/settings.htm `.monospace-word`)
/// The first of each monospace list is built into the program (resources/table.css, `@font-face`): JetBrains Mono, Regular for
/// the columns and Medium for the levels, Bold for both. After it, what the systems have; resources/table.css and
/// settings.htm name the same
/// `symbolFamily` is for the marks the monospace fonts lack or draw their own way: a few glyphs of DejaVu Sans Mono built in
/// (.ai/knowledge/ui.md says how one is added)
enum wstring bodyFamily = "'LogTracy Sans', system-ui, 'Segoe UI', 'Noto Sans', Ubuntu, Cantarell, 'DejaVu Sans', sans-serif"w,
    monospaceFamily = "'LogTracy Mono', 'Courier New', 'Liberation Mono', 'Nimbus Mono PS', Courier, monospace"w,
    levelFamily = "'LogTracy Mono Medium', Menlo, Consolas, 'DejaVu Sans Mono', 'Liberation Mono', monospace"w,
    symbolFamily = "'LogTracy Symbols', 'DejaVu Sans Mono', monospace"w,
    /// the glyphs of a file sent in the log: two glyphs of Noto Sans Symbols 2 built in, then the systems' fonts of symbols
    transferFamily = "'LogTracy Files', 'Segoe UI Symbol', 'Noto Sans Symbols 2', sans-serif"w;

/// The fonts by `LogFont`
immutable(FontSpec)[] logFonts = [
    FontSpec(levelFamily, 8, false, true),
    FontSpec(monospaceFamily, 8, false, true),
    FontSpec(monospaceFamily, 10, false, true),
    FontSpec(levelFamily, 8, true, true),
    FontSpec(symbolFamily, 19, false, true),
    FontSpec(monospaceFamily, 10, true, true),
    FontSpec(bodyFamily, 10, false, false),
    FontSpec(monospaceFamily, 8, false, true),
    FontSpec(symbolFamily, 8, false, true),
    FontSpec(symbolFamily, 10, false, true),
    FontSpec(symbolFamily, 14, false, true),
    FontSpec(transferFamily, 10, false, false),
];

/// The font of the Payload when the settings ask for a monospace one: the family of the other columns at the size of the Payload
immutable FontSpec monospacePayloadFont = FontSpec(monospaceFamily, 10, false, true);

enum Color textInk = Color(0x21, 0x21, 0x21);

/// The width of the frame of the row the keys move from (LogPainter.paintRowOver), in device pixels: what sits in that row inside its
/// frame (the bar of a filter rule, AnchorColumn) keeps clear of it
enum double currentRowFrame = 1;

/// The text of the log table for the Sciter layer: its fonts and ink
TextLook logTextLook()
{
    return TextLook(logFonts, textInk, LogFont.payload);
}

/// The look the log table has by default: the light theme
LogLook defaultLogLook()
{
    return new LogLook(logTextLook());
}

/// The colors, by default those of the light theme (resources/theme-light.css): the script gives the theme's
struct LogPalette
{
    Color ink = Color(0x21, 0x21, 0x21), selectedInk = Color(0x21, 0x21, 0x21); // the text, and the text of a selected row
    Color auxInk = Color(0x50, 0x50, 0x50); // the muted text of the auxiliary cells: the Index, times, ids (--aux-text)
    Color row = Color(255, 255, 255), selected = Color(0xdb, 0xe6, 0xf8); // every row one color: no stripes (ux.md 27)
    Color selectedInactive = Color(0xe9, 0xe9, 0xe9); // a selected row while the table has not the focus (--row-selected-inactive)
    Color found = Color(0xfc, 0xf4, 0xe1), header = Color(0xee, 0xee, 0xee);
    Color headerNote = Color(0x61, 0x61, 0x61); // the note at the right of the header (--text-table-header-note)
    Color headerSortMark = Color(0x8c, 0x8c, 0x8c); // the corner of a sort mark on a title (--bg-table-header-sort)
    Color border = Color(0xdf, 0xdf, 0xdf), textSelected = Color(0x98, 0xbc, 0xf5);
    Color hover = Color(20, 30, 45, 11); // a translucent layer over the background of the row under the mouse (--bg-row-hover)
    Color currentRow = Color(0x21, 0x60, 0xc4); // the frame of the row the keys move from (--border-row-current)
    Color currentRowInactive = Color(0x97, 0xa3, 0xb4); // the same while the table has not the focus (--border-row-current-inactive)
    Color fatalBg = Color(0xc4, 0x26, 0x2e), fatalText = Color(255, 255, 255), error = Color(0xdc, 0x1f, 0x2e);
    Color warn = Color(0xe5, 0x6f, 0x00), info = Color(0x0c, 0x9a, 0x45), debug_ = Color(0x55, 0x5c, 0x67);
    Color verbose = Color(0x5d, 0x64, 0x70);
    // a group of rows (a day): the ground of its margin, its lines, the plate of its head and the plate's ink
    Color groupBand = Color(255, 255, 255), groupLine = Color(0xc7, 0xc7, 0xc7);
    Color groupPlate = Color(0xe9, 0xe9, 0xe9), groupInk = Color(0x50, 0x50, 0x50);
    // the disc of an anchor and its outline (--bg-anchor, --anchor-border-color), the glyph on it (--anchor-ink)
    Color anchorFill = Color(0x50, 0x50, 0x50), anchorLine = Color(0x50, 0x50, 0x50), anchorInk = Color(255, 255, 255);
    Color anchorFaint = Color(0x9f, 0x9f, 0x9f); // the anchor shown over a cell with none (--anchor-faint), no disc
    Color anchorRefused = Color(0xc4, 0x26, 0x2e); // the sign shown over a cell with none when no anchor can be set (--anchor-refused)
    Color transferGlyph = Color(0x21, 0x60, 0xc4); // the glyph of a record of a file sent in the log, left of its label (--transfer-glyph)
    // the parts of a text of the Payload its parser tells apart (ui/log_table/log_syntax): they are read on every row and on every color of
    // `match` (--syntax-number and the others)
    Color syntaxNumber = Color(0x00, 0x57, 0xd9), syntaxString = Color(0x00, 0x53, 0x12), syntaxKey = Color(0x69, 0x3c, 0x00);
    Color syntaxAddress = Color(0x04, 0x57, 0x7a), syntaxLiteral = Color(0x82, 0x01, 0x7e);
    /// The colors of the search chips, by the color of a chip (--match-color-N, `matchColorCount` of them, a chip's color repeats them).
    /// Not in `LogColor`: a style never names one, the data of a fragment does (its `extra`)
    Color[matchColorCount] match = [
        Color(0xf8, 0xb6, 0x9c), Color(0xa3, 0xef, 0xf7), Color(0xe7, 0xd5, 0xff), Color(0xef, 0xe0, 0xa7), Color(0x8a, 0xda, 0xc4),
        Color(0xe2, 0xb5, 0xe9), Color(0xff, 0xcd, 0xc7), Color(0xc0, 0xd0, 0x91), Color(0xc1, 0xee, 0xc1), Color(0xf8, 0xb1, 0xc0),
        Color(0xe7, 0xc1, 0x88), Color(0xff, 0xcc, 0xeb), Color(0xff, 0xd5, 0xae), Color(0x8a, 0xd3, 0xf2), Color(0xb7, 0xc4, 0xff),
        Color(0xba, 0xe4, 0xff)];
}

/// How many colors the chips of a search have: resources/match-colors.js (`matchColorCount`) says the same, a test compares them
enum size_t matchColorCount = 16;

/// The colors of `LogPalette` a style names (a `ColorId`): 0 is none
enum LogColor : ColorId
{
    none = noColor,
    ink,
    selectedInk,
    row,
    selected,
    found,
    header,
    border,
    textSelected,
    currentRow,
    fatalBg,
    fatalText,
    error,
    warn,
    info,
    debug_,
    groupBand,
    groupLine,
    groupPlate,
    groupInk,
    aux,
    syntaxNumber,
    syntaxString,
    syntaxKey,
    syntaxAddress,
    syntaxLiteral,
}

/// The color a style names by its `id`; `fallback` for none or an id that is not a `LogColor`
Color pick(ref const LogPalette palette, ColorId id, Color fallback)
{
    if (id == noColor || id > LogColor.max)
        return fallback;
    final switch (cast(LogColor) id)
    {
    case LogColor.none: return fallback;
    case LogColor.ink: return palette.ink;
    case LogColor.selectedInk: return palette.selectedInk;
    case LogColor.row: return palette.row;
    case LogColor.selected: return palette.selected;
    case LogColor.found: return palette.found;
    case LogColor.header: return palette.header;
    case LogColor.border: return palette.border;
    case LogColor.textSelected: return palette.textSelected;
    case LogColor.currentRow: return palette.currentRow;
    case LogColor.fatalBg: return palette.fatalBg;
    case LogColor.fatalText: return palette.fatalText;
    case LogColor.error: return palette.error;
    case LogColor.warn: return palette.warn;
    case LogColor.info: return palette.info;
    case LogColor.debug_: return palette.debug_;
    case LogColor.groupBand: return palette.groupBand;
    case LogColor.groupLine: return palette.groupLine;
    case LogColor.groupPlate: return palette.groupPlate;
    case LogColor.groupInk: return palette.groupInk;
    case LogColor.aux: return palette.auxInk;
    case LogColor.syntaxNumber: return palette.syntaxNumber;
    case LogColor.syntaxString: return palette.syntaxString;
    case LogColor.syntaxKey: return palette.syntaxKey;
    case LogColor.syntaxAddress: return palette.syntaxAddress;
    case LogColor.syntaxLiteral: return palette.syntaxLiteral;
    }
}

/// The ink of a level: the color of the level, on a selected row too
Color levelInkOf(ref const LogPalette palette, LogLevel level)
{
    final switch (level)
    {
    case LogLevel.Fatal: return palette.fatalText;
    case LogLevel.Error: return palette.error;
    case LogLevel.Warn: return palette.warn;
    case LogLevel.Info: return palette.info;
    case LogLevel.Debug: return palette.debug_;
    case LogLevel.Verbose: return palette.verbose;
    case LogLevel.None: return palette.ink;
    }
}

/// The font of a level: the louder ones are bold; it is the level of the row, not the name of it, that tells
FontId levelFontOf(LogLevel level)
{
    return level == LogLevel.Fatal || level == LogLevel.Error || level == LogLevel.Warn ? LogFont.levelBold : LogFont.level;
}

/// The room of the parts of the log table, in dips (the CSS variables of `.log-table`, resources/log-table-look.js): above
/// and under the plate of the heads of a group of rows
struct LogSpacing
{
    double groupPadTop = 6, groupPadBottom = 0;
    double payloadPadLeft = 5.33; /// the room left of the Payload text and of its title (4pt), the other columns have the text column's own 3
    double payloadPadRight = 7; /// the room right of the Payload text and of its title (5.25pt), the other columns have the text column's own 3
    double rowPadTop = 2, rowPadBottom = 3; /// the room above and under the text of every cell (1.5pt, 2.25pt): the rows stand apart by it, not by stripes
    double[string] minWidths; /// the least widths of the columns in dips, by the keys of `ui.log_table.column_widths`, times the scale of the text
    /// The room above the first row and under the last one, always there (none by default)
    double rowsMarginTop = 0, rowsMarginBottom = 0;
    /// The room left and right of the rows: the column host's (`LogTable` gives it), the same for the tables of a document (none by default)
    double rowsMarginLeft = 0, rowsMarginRight = 0;
}

/// The look of the log table: its text, its colors and its spacing
alias LogLook = Look!(LogPalette, LogSpacing);

@("pick: every color a style can name is a color of the palette, none and an unknown id are the fallback")
unittest
{
    import std.traits : EnumMembers;

    LogPalette palette;
    const fallback = Color(1, 2, 3);
    palette.ink = Color(10, 0, 0);
    palette.groupInk = Color(0, 0, 20);
    assert(pick(palette, LogColor.ink, fallback) == Color(10, 0, 0) && pick(palette, LogColor.groupInk, fallback) == Color(0, 0, 20));
    foreach (id; EnumMembers!LogColor)
        if (id != LogColor.none)
            assert(pick(palette, id, fallback) != fallback || id == LogColor.none, "every member is mapped");
    assert(pick(palette, noColor, fallback) == fallback && pick(palette, 999, fallback) == fallback);
}

@("levelInkOf: Verbose has its own color, apart from Debug")
unittest
{
    LogPalette palette;
    palette.debug_ = Color(1, 0, 0);
    palette.verbose = Color(2, 0, 0);
    assert(levelInkOf(palette, LogLevel.Debug) == Color(1, 0, 0) && levelInkOf(palette, LogLevel.Verbose) == Color(2, 0, 0));
}

@("logFonts: a font for every LogFont")
unittest
{
    assert(logFonts.length == LogFont.max + 1);
}
