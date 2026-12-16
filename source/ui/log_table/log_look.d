//! The look of the log table apart from who draws it: its fonts (`LogFont`), its colors (`LogPalette`, named by a style through
//! `LogColor`), its spacing (`LogSpacing`) and the look that joins them (`LogLook`), the ink and the font of a level. The painter
//! and the columns of the log read it; the script fills it from the CSS of the themes (resources/log-table-look.js). Free of Sciter.
module ui.log_table.log_look;

import log_core.log_level : LogLevel;
import ptable_text.columnstyle : ColorId, noColor;
import ptable.ports : Color, FontId, Rect;
import ui.look : FontSpec, Look, TextLook;

/// The height of the line of the color of a filter rule under a row, in dips (a trial): the line and the anchor column joining it
enum double ruleLineHeight = 2;
/// The room between that line and the bottom of its row, in dips (a trial)
enum double ruleLineGap = 1;

/// Where that line runs in `band`: a row, or a cell of it as high as the row
Rect ruleLineOf(Rect band) pure nothrow @nogc @safe
{
    return Rect(band.x, band.y + band.h - ruleLineGap - ruleLineHeight, band.w, ruleLineHeight);
}

/// The fonts of the table (`FontId`s): the family and the size by role; a host turns them into its fonts
enum LogFont : FontId
{
    level, /// the levels: 8pt as the other columns, `levelFamily`, always monospace
    aux, /// the other cells: 8pt `monospaceFamily`
    header, /// the titles: 10pt `monospaceFamily`
    levelBold, /// the louder levels: the level font made bold
    sign, /// the sign of a refusal pressed on: `symbolFamily` made big (19pt), the small sign grown
    groupHead, /// the head of a group of rows (the date) on its plate: the header font made bold
    payload, /// the Payload: 10pt, the system's font, or `monospacePayloadFont` when the settings ask for it
    headerNote, /// the note at the right of the header (`LogTable.headerNote`): 8pt `monospaceFamily`
    mark, /// the anchor and the sign of a refusal in a cell: 8pt `symbolFamily`
    markHeader, /// the anchor in the header: 10pt `symbolFamily`
    signHover, /// the sign of a refusal under the mouse: 14pt `symbolFamily`
}

/// The families of the fonts: the system's (the Payload), the thin monospace one of the other columns, of the sign and of the
/// monospace Payload, and the monospace one of the levels, of thicker strokes (the Settings dialog sets the word of the
/// monospace Payload in the Payload's, resources/settings.htm `.monospace-word`)
/// The first of each monospace list is built into the program (resources/table.css, `@font-face`): JetBrains Mono, Light for
/// the columns and Medium for the levels, Bold for both. After it, what the systems have; resources/table.css and
/// settings.htm name the same
/// `symbolFamily` is for the marks the monospace fonts lack or draw their own way: a few glyphs of DejaVu Sans Mono built in
/// (.ai/knowledge/ui.md says how one is added)
enum wstring bodyFamily = "system-ui, 'Segoe UI', 'Noto Sans', Ubuntu, Cantarell, 'DejaVu Sans', sans-serif"w,
    monospaceFamily = "'LogTracy Mono', 'Courier New', 'Liberation Mono', 'Nimbus Mono PS', Courier, monospace"w,
    levelFamily = "'LogTracy Mono Medium', Menlo, Consolas, 'DejaVu Sans Mono', 'Liberation Mono', monospace"w,
    symbolFamily = "'LogTracy Symbols', 'DejaVu Sans Mono', monospace"w;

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
];

/// The font of the Payload when the settings ask for a monospace one: the family of the other columns at the size of the Payload
immutable FontSpec monospacePayloadFont = FontSpec(monospaceFamily, 10, false, true);

enum Color textInk = Color(0x33, 0x33, 0x33);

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
    Color ink = Color(0x33, 0x33, 0x33), selectedInk = Color(0, 0, 0); // the text, and the text of a selected row
    Color row = Color(255, 255, 255), selected = Color(0xc4, 0xdd, 0xfa); // every row one color: no stripes (ux.md 27)
    Color found = Color(0xff, 0xf7, 0xe3), header = Color(0xff, 0xe4, 0xc4);
    Color headerNote = Color(0x66, 0x66, 0x66); // the note at the right of the header (--text-table-header-note)
    Color headerSortMark = Color(0xd9, 0xb1, 0x85); // the circle of a sort mark on a title (--bg-table-header-sort)
    Color border = Color(0xd0, 0xd0, 0xd0), textSelected = Color(0x7f, 0xdc, 0x94);
    Color hover = Color(0, 0, 0, 13); // a translucent layer over the background of the row under the mouse (--bg-row-hover)
    Color currentRow = Color(0x3b, 0x82, 0xd6); // the frame of the row the keys move from (--border-row-current)
    Color currentRowInactive = Color(0x8a, 0xa4, 0xc2); // the same while the table has not the focus (--border-row-current-inactive)
    Color fatalBg = Color(0xc2, 0x12, 0x3a), fatalText = Color(255, 255, 255), error = Color(255, 0, 0);
    Color warn = Color(0xff, 0x8c, 0x00), info = Color(0, 0x80, 0), debug_ = Color(0x88, 0x88, 0x88);
    // a group of rows (a day): the ground of its margin, its lines, the plate of its head and the plate's ink
    Color groupBand = Color(255, 255, 255), groupLine = Color(0xd0, 0xd0, 0xd0);
    Color groupPlate = Color(0xff, 0xe4, 0xc4), groupInk = Color(0x33, 0x33, 0x33);
    // the circle of an anchor (--bg-anchor, --anchor-border-color)
    Color anchorFill = Color(0xd6, 0xd6, 0xd6), anchorLine = Color(0xb0, 0xb0, 0xb0);
    Color anchorFaint = Color(0xb0, 0xb0, 0xb0); // the anchor shown over a cell with none (--anchor-faint), no circle
    Color anchorRefused = Color(0xc7, 0x5b, 0x5b); // the sign shown over a cell with none when no anchor can be set (--anchor-refused)
    /// The colors of the search chips, by the color of a chip (--match-color-N, `matchColorCount` of them, a chip's color repeats them).
    /// Not in `LogColor`: a style never names one, the data of a fragment does (its `extra`)
    Color[matchColorCount] match = [
        Color(0xff, 0xb2, 0xb2), Color(0xa4, 0xec, 0xd9), Color(0xff, 0xeb, 0x8c), Color(0xfb, 0xab, 0xd9), Color(0xac, 0xeb, 0xb8),
        Color(0xff, 0xd0, 0xa2), Color(0xa2, 0xde, 0xfa), Color(0xab, 0xc2, 0xff), Color(0xc0, 0xaf, 0xfa), Color(0xe0, 0xb0, 0xf5),
        Color(0xe2, 0xfa, 0x97), Color(0xf2, 0xc7, 0xa8), Color(0xd4, 0xe0, 0xb3), Color(0xb8, 0xdb, 0xe3), Color(0xd2, 0xc5, 0xe6),
        Color(0xea, 0xd6, 0xb7)];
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
    case LogLevel.Debug:
    case LogLevel.Verbose: return palette.debug_;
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

