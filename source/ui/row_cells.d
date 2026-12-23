//! The texts of the cells of a row as the log table shows them, written through log_core/column_values, and the label the
//! Payload shows of a record of a file sent in the log (`transferLabel`); free of Sciter.
module ui.row_cells;

import log_core.column_values : writeColumnValues;
import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.log_level : LogLevel;
import log_core.log_message : asWritten, LogMessage, TimeKind, timeSet;
import ptable.memory : Buffer, mallocAllocator;

import std.datetime : SysTime, TimeZone, UTC, unixTimeToStdTime;
import utils.date_order : DateOrder;
import utils.time_steps : floorDiv;
import utils.utf : putUtf16, utf16Of, writeUtf16;
import domain.attachments : RecordTransfer;
import domain.time_search : TimeRange;
import std.format : formattedWrite;

/// Appends `value` in decimal (a sign, then the magnitude: `long.min` too)
void putNumber(ref Buffer!wchar buffer, long value) nothrow
{
    if (value < 0)
        buffer.put('-');
    putMagnitude(buffer, value < 0 ? -cast(ulong) value : cast(ulong) value, 1);
}

/// Appends `value` in decimal, padded with zeros to `width` digits (a sign first if it is negative)
void putPadded(ref Buffer!wchar buffer, long value, size_t width) nothrow
{
    if (value < 0)
        buffer.put('-');
    putMagnitude(buffer, value < 0 ? -cast(ulong) value : cast(ulong) value, width);
}

private void putMagnitude(ref Buffer!wchar buffer, ulong magnitude, size_t width) nothrow
{
    wchar[20] digits;
    const written = decimalOf(digits, magnitude);
    foreach (_; 0 .. (width > written.length ? width - written.length : 0))
        buffer.put('0');
    buffer.put(written);
}

// `magnitude` in decimal, a slice of the end of `digits`
private const(wchar)[] decimalOf(return ref wchar[20] digits, ulong magnitude) pure nothrow @nogc @safe
{
    size_t at = digits.length;
    do
    {
        digits[--at] = cast(wchar)('0' + magnitude % 10);
        magnitude /= 10;
    }
    while (magnitude != 0);
    return digits[at .. $];
}

// The date in the order `order`, "/" between its parts
private void putDate(ref Buffer!wchar buffer, int year, int month, int day, bool withYear, DateOrder order) nothrow
{
    const yearFirst = withYear && order == DateOrder.ymd;
    if (yearFirst)
    {
        putPadded(buffer, year, 4);
        buffer.put('/');
    }
    const dayFirst = order == DateOrder.dmy;
    putPadded(buffer, dayFirst ? day : month, 2);
    buffer.put('/');
    putPadded(buffer, dayFirst ? month : day, 2);
    if (withYear && !yearFirst)
    {
        buffer.put('/');
        putPadded(buffer, year, 4);
    }
}

/// Appends the text of a time cell: `ns` since the epoch (Absolute: shown in `zone`; Local*: the
/// wall clock stored as if it were UTC, shown as is, a date with no year as written) or since the boot. The date in the order `order`. "-" for no time.
/// `fraction` false: to the second, the fraction not written (cut, not rounded)
void putTime(ref Buffer!wchar buffer, long ns, TimeKind kind, immutable TimeZone zone, DateOrder order = DateOrder.ymd,
    bool fraction = true) nothrow
{
    const us = floorDiv(asWritten(ns, kind), 1000);
    if (kind == TimeKind.SinceBoot) // a number: the sign, then what is far from the boot
    {
        const far = us < 0 ? -us : us;
        if (us < 0 && (fraction || far >= 1_000_000)) // no "-0"
            buffer.put('-');
        putNumber(buffer, far / 1_000_000);
        if (fraction)
        {
            buffer.put('.');
            putPadded(buffer, far % 1_000_000, 6);
        }
        return;
    }
    const seconds = floorDiv(us, 1_000_000); // before the epoch too the fraction goes on from the second before
    const micros = us - seconds * 1_000_000;
    if (!timeSet(ns, kind)) // the reads by time leave it out too
    {
        buffer.put('-');
        return;
    }
    try
    {
        const moment = SysTime(unixTimeToStdTime(seconds), kind == TimeKind.Absolute ? zone : UTC());
        if (kind != TimeKind.LocalNoDate)
        {
            putDate(buffer, moment.year, cast(int) moment.month, moment.day, kind != TimeKind.LocalNoYear, order);
            buffer.put(' ');
        }
        putPadded(buffer, moment.hour, 2);
        buffer.put(':');
        putPadded(buffer, moment.minute, 2);
        buffer.put(':');
        putPadded(buffer, moment.second, 2);
        if (fraction)
        {
            buffer.put('.');
            putPadded(buffer, micros, 6);
        }
    }
    catch (Exception)
    {
        buffer.put('-');
    }
}

/// The pattern of the date `date` as `putTime` writes it in the order `order` (the head the rows of a day go by); null for
/// what is no date of it
string datePattern(const(wchar)[] date, DateOrder order = DateOrder.ymd) pure nothrow @nogc @safe
{
    // the length says whether the year is written: "2026/11/18" and "11/18" in any order
    const withYear = date.length == 10;
    if (!withYear && date.length != 5)
        return null;
    final switch (order)
    {
    case DateOrder.ymd: return withYear ? "YYYY/MM/DD" : "MM/DD";
    case DateOrder.dmy: return withYear ? "DD/MM/YYYY" : "DD/MM";
    case DateOrder.mdy: return withYear ? "MM/DD/YYYY" : "MM/DD";
    }
}

/// The text of a time cell as a string (see `putTime`). `fraction` false: to the second, no
/// fraction written
wstring formatTime(long ns, TimeKind kind, immutable TimeZone zone, DateOrder order = DateOrder.ymd,
    bool fraction = true)
{
    auto buffer = Buffer!wchar(mallocAllocator());
    putTime(buffer, ns, kind, zone, order, fraction);
    return buffer[].idup;
}

/// The zone the log tables write an absolute time in (and File Info the time range of a log): the user's
immutable(TimeZone) tableZone() nothrow
{
    import std.datetime : LocalTime;

    return LocalTime();
}

/// The time range of a log as File Info shows it (timeRangeTexts)
struct TimeRangeTexts
{
    string from; /// the earliest time as a time cell writes it: a moment to the second
    string to; /// the latest
    long ms; /// the milliseconds between them as written: what the reader counts from the texts
}

/// The texts of `range` (domain.time_search.timeFactsOf) in `zone` and the order `order`: a moment to
/// the second, a time since the boot with its fraction
TimeRangeTexts timeRangeTexts(in TimeRange range, immutable TimeZone zone, DateOrder order)
{
    import std.conv : to;

    // A time since the boot keeps its fraction, as a cell writes it: whole seconds alone read as bare
    // numbers; a moment is written to the second
    const fraction = range.kind == TimeKind.SinceBoot;
    const long unit = fraction ? 1000 : 1_000_000_000; // ns of what is written: microseconds or seconds
    string text(long ns) => formatTime(ns, range.kind, zone, order, fraction: fraction).to!string;
    return TimeRangeTexts(text(range.min), text(range.max), (floorDiv(range.max, unit) - floorDiv(range.min, unit)) * unit / 1_000_000);
}

/// The name of a level, "" for None
wstring levelName(LogLevel level) pure nothrow @nogc @safe
{
    final switch (level)
    {
    case LogLevel.None: return "";
    case LogLevel.Fatal: return "Fatal";
    case LogLevel.Error: return "Error";
    case LogLevel.Warn: return "Warn";
    case LogLevel.Info: return "Info";
    case LogLevel.Debug: return "Debug";
    case LogLevel.Verbose: return "Verb";
    }
}

/// Appends a duration of `units` 1/`unitsPerSecond` of a second: "-" for 0
void putDuration(ref Buffer!wchar buffer, long units, long unitsPerSecond) nothrow
{
    if (units == 0 || unitsPerSecond <= 0)
    {
        buffer.put('-');
        return;
    }
    size_t digits = 0;
    for (long u = unitsPerSecond; u > 1; u /= 10)
        digits++;
    putNumber(buffer, units / unitsPerSecond);
    buffer.put('.');
    putPadded(buffer, units % unitsPerSecond, digits);
}

/// A duration of `units` 1/`unitsPerSecond` of a second: "-" for 0
wstring formatDuration(long units, long unitsPerSecond)
{
    auto buffer = Buffer!wchar(mallocAllocator());
    putDuration(buffer, units, unitsPerSecond);
    return buffer[].idup;
}

/// A writer of the values of the columns (isColumnValueWriter) that keeps their texts
struct CellTexts
{
    const(ColumnInfo)[] columns;
    immutable TimeZone zone;
    wstring[] texts; // per column; the Index is not in it

    this(const(ColumnInfo)[] columns, immutable TimeZone zone)
    {
        this.columns = columns;
        this.zone = zone;
        texts.length = columns.length;
    }

    void nothing(size_t column) { texts[column] = ""; }
    void time(size_t column, long ns, TimeKind kind) { texts[column] = formatTime(ns, kind, zone); }
    void level(size_t column, LogLevel level)
    {
        const name = levelName(level);
        texts[column] = name.length ? name : "";
    }

    void text(size_t column, const(wchar)[] value) { texts[column] = value.idup; }
    void hex(size_t column, const(wchar)[] digits) { texts[column] = digits.idup; }
    void number(size_t column, long value)
    {
        import std.conv : to;

        auto info = &columns[column];
        final switch (info.kind)
        {
        case ColumnKind.Duration:
            texts[column] = formatDuration(value, info.unitsPerSecond);
            break;
        case ColumnKind.Enum:
            texts[column] = value >= 0 && value < info.labels.length ? utf16Of(info.labels[cast(size_t) value]) : "unknown";
            break;
        case ColumnKind.Time:
        case ColumnKind.Level:
        case ColumnKind.Payload:
        case ColumnKind.Text:
        case ColumnKind.Integer:
        case ColumnKind.Hex:
            texts[column] = value.to!wstring;
            break;
        }
    }
}

/// Appends the text of a numeric value of a column as the column's kind shows it (a duration, a label of an
/// enum, a number)
void putNumberOf(ref Buffer!wchar buffer, ref const ColumnInfo info, long value) nothrow
{
    final switch (info.kind)
    {
    case ColumnKind.Duration:
        putDuration(buffer, value, info.unitsPerSecond);
        break;
    case ColumnKind.Enum:
        if (value >= 0 && value < info.labels.length)
            putUtf16!((piece) { buffer.put(piece); })(info.labels[cast(size_t) value]); // UTF-8 to UTF-16
        else
            buffer.put("unknown"w);
        break;
    case ColumnKind.Time:
    case ColumnKind.Level:
    case ColumnKind.Payload:
    case ColumnKind.Text:
    case ColumnKind.Integer:
    case ColumnKind.Hex:
        putNumber(buffer, value);
        break;
    }
}

// Writes the value of one column into a buffer
private struct ColumnWriter
{
    Buffer!wchar* buffer;
    const(ColumnInfo)[] columns; // the one column
    immutable TimeZone zone;
    DateOrder dateOrder;

    void nothing(size_t column) {}
    void time(size_t column, long ns, TimeKind kind) { putTime(*buffer, ns, kind, zone, dateOrder); }
    void level(size_t column, LogLevel level) { buffer.put(levelName(level)); }
    void text(size_t column, const(wchar)[] value) { buffer.put(value); }
    void hex(size_t column, const(wchar)[] digits) { buffer.put(digits); }
    void number(size_t column, long value) { putNumberOf(*buffer, columns[0], value); }
}

/// Appends the text of the cell of `column` of the record `msg` (nothing for a value it has none of)
void putColumnText(ref Buffer!wchar buffer, ref const(LogMessage!wchar) msg, ref const ColumnInfo column, immutable TimeZone zone,
    DateOrder dateOrder = DateOrder.ymd)
{
    auto writer = ColumnWriter(&buffer, (&column)[0 .. 1], zone, dateOrder);
    writeColumnValues(writer, msg, (&column)[0 .. 1]);
}

/// The cells of the row of `msg`: the Index (`messageIndex`), then a text per column
wstring[] rowTexts(ref const(LogMessage!wchar) msg, size_t messageIndex, const(ColumnInfo)[] columns, immutable TimeZone zone)
{
    import std.conv : to;

    auto cells = CellTexts(columns, zone);
    writeColumnValues(cells, msg, columns);
    return [messageIndex.to!wstring] ~ cells.texts;
}

/// The label the Payload shows of a record of a file sent in the log in place of its text, written into `into` (cut where it ends):
/// the marker of the record, then a start `FLST trigger_79.tar.lz4, 113.9MB, <its date>`; a packet `FLDA 3 / 116681, 1024B`
/// (`FLDA 3, 1024B` while the count of its transfer is not known); an end `FLFI end`; an error `FLER error -400`, with the name
/// of the file if it tells one. Its parts joined by commas, not translated: they are the words of the protocol. `name`: the name the
/// record tells (DocumentItem.transferName); `date`: the date a start tells, as the writer wrote it (DocumentItem.transferDate), last. A slice of
/// `into`; null for a record of no transfer
const(wchar)[] transferLabel(ref const RecordTransfer transfer, const(char)[] name, const(char)[] date, wchar[] into) nothrow @nogc
{
    import log_core.log_format : TransferKind;
    import utils.byte_size : byteSizeText, UnitGap;

    auto label = LabelWriter(into);
    final switch (transfer.kind)
    {
    case TransferKind.none:
        return null;
    case TransferKind.start:
        label.putMarker("FLST");
        label.putUtf8(name);
        label.putPart(byteSizeText(transfer.fileSize, "B", UnitGap.none).text); // B as a packet's size, next to the number
        label.putPart(date);
        break;
    case TransferKind.data:
        label.putMarker("FLDA");
        label.putNumber(transfer.packet);
        if (transfer.packets != 0)
        {
            label.putUtf8(" / ");
            label.putNumber(transfer.packets);
        }
        label.putUtf8(", ");
        label.putNumber(transfer.packetSize);
        label.putUtf8("B"); // a packet in exact bytes, the unit next to the number
        break;
    case TransferKind.end:
        label.putMarker("FLFI");
        label.putUtf8("end");
        break;
    case TransferKind.error:
        label.putMarker("FLER");
        label.putUtf8("error ");
        label.putNumber(transfer.error);
        label.putPart(name);
        break;
    }
    return label.written;
}

// Writes a label into a slice, cut where the slice ends: a character of two units whole or not at all
private struct LabelWriter
{
    wchar[] into;
    size_t at;
    size_t partsFrom; // where the parts begin, after the marker

    const(wchar)[] written() const pure nothrow @nogc @safe
    {
        return into[0 .. at];
    }

    // The marker of the record and a space: the parts begin after it
    void putMarker(const(char)[] marker) nothrow @nogc
    {
        putUtf8(marker);
        putUtf8(" ");
        partsFrom = at;
    }

    // `text`, after ", " unless it is the first part; nothing for an empty one
    void putPart(const(char)[] text) nothrow @nogc
    {
        if (text.length == 0)
            return;
        if (at != partsFrom)
            putUtf8(", ");
        putUtf8(text);
    }

    void putUtf8(const(char)[] text) nothrow @nogc
    {
        at += writeUtf16(text, into[at .. $]).written;
    }

    void putNumber(long value) nothrow @nogc
    {
        wchar[20] digits;
        if (value < 0)
            putUtf8("-");
        const written = decimalOf(digits, value < 0 ? -cast(ulong) value : cast(ulong) value);
        const fits = written.length < into.length - at ? written.length : into.length - at;
        into[at .. at + fits] = written[0 .. fits];
        at += fits;
    }
}

version (unittest)
{
    import log_core.log_message : LogMessage;
}

@("transferLabel: a start, a packet, an end and an error of a file sent in the log as the Payload shows them, after the marker of the record")
unittest
{
    import log_core.log_format : TransferKind;

    wchar[64] scratch;
    wstring of(RecordTransfer t, string name = null, string date = null) { return transferLabel(t, name, date, scratch[]).idup; }

    assert(of(RecordTransfer(TransferKind.start, true, 7, 119_437_516, 116_681), "trigger_79.tar.lz4") == "FLST trigger_79.tar.lz4, 113.9MB");
    assert(of(RecordTransfer(TransferKind.start, true, 7, 119_437_516, 116_681), "a.tar", "Mon Nov  3 10:16:27 2025")
        == "FLST a.tar, 113.9MB, Mon Nov  3 10:16:27 2025", "the date as the writer wrote it");
    assert(of(RecordTransfer(TransferKind.start, true, 7, 500, 1), "a.bin") == "FLST a.bin, 500B", "below a kilobyte in B, as a packet");
    assert(of(RecordTransfer(TransferKind.start, true, 7, 0, 0)) == "FLST 0B", "no name: no comma after the marker");
    RecordTransfer packet;
    packet.kind = TransferKind.data;
    packet.packet = 3;
    packet.packetSize = 1024;
    packet.packets = 116_681;
    assert(of(packet) == "FLDA 3 / 116681, 1024B");
    packet.packets = 0;
    assert(of(packet) == "FLDA 3, 1024B", "the count not known");
    assert(of(RecordTransfer(TransferKind.end, true, 7)) == "FLFI end");
    RecordTransfer error;
    error.kind = TransferKind.error;
    error.error = -400;
    assert(of(error) == "FLER error -400" && of(error, "/no/such") == "FLER error -400, /no/such");
    const none = RecordTransfer.init;
    assert(of(packet, "x", "today") == "FLDA 3, 1024B", "a date is only of a start");
    assert(transferLabel(none, "x", null, scratch[]) is null, "no message of a transfer");
}

@("transferLabel: a name in UTF-8 is written in UTF-16, and a label longer than its room is cut there")
unittest
{
    import log_core.log_format : TransferKind;

    wchar[64] scratch;
    const start = RecordTransfer(TransferKind.start, true, 7, 2048, 2);
    assert(transferLabel(start, "журнал.dlt", null, scratch[]) == "FLST журнал.dlt, 2.0KB"w);
    wchar[8] small;
    assert(transferLabel(start, "a_long_name.bin", null, small[]) == "FLST a_l"w, "cut where the room ends");
    wchar[16] two;
    assert(transferLabel(start, "a.bin", null, two[]) == "FLST a.bin, 2.0K"w);
}

@("datePattern: the order of the date putTime writes, with the year or without it")
unittest
{
    import std.datetime : UTC;

    enum long ns = 1_795_017_016_873_000_000L;
    assert(datePattern(formatTime(ns, TimeKind.Local, UTC())[0 .. 10]) == "YYYY/MM/DD");
    assert(datePattern(formatTime(ns, TimeKind.LocalNoYear, UTC())[0 .. 5]) == "MM/DD");
    assert(datePattern("-"w) is null && datePattern(""w) is null);
}

@("formatTime: the date in the order asked, with the year or without it, and datePattern says that order")
unittest
{
    import std.datetime : UTC;

    enum long ns = 1_795_017_016_873_000_000L; // 2026-11-18 15:50:16.873000 UTC
    enum long noYear = 974562616_873_000_000L; // the same in 2000, where a date with no year is stored
    string written(TimeKind kind, DateOrder order)
    {
        import std.conv : to;

        return formatTime(kind == TimeKind.LocalNoYear ? noYear : ns, kind, UTC(), order).to!string;
    }

    assert(written(TimeKind.Local, DateOrder.dmy) == "18/11/2026 15:50:16.873000");
    assert(written(TimeKind.Local, DateOrder.mdy) == "11/18/2026 15:50:16.873000");
    assert(written(TimeKind.LocalNoYear, DateOrder.dmy) == "18/11 15:50:16.873000");
    assert(written(TimeKind.LocalNoYear, DateOrder.mdy) == "11/18 15:50:16.873000");
    assert(datePattern("18/11/2026"w, DateOrder.dmy) == "DD/MM/YYYY" && datePattern("18/11"w, DateOrder.dmy) == "DD/MM");
    assert(datePattern("11/18/2026"w, DateOrder.mdy) == "MM/DD/YYYY" && datePattern("11/18"w, DateOrder.mdy) == "MM/DD");
}

@("formatTime: an absolute time in the zone given, to the microsecond")
unittest
{
    // 2026-01-02 03:04:05.000678 UTC
    const ns = (1_767_323_045L * 1_000_000 + 678) * 1000;
    assert(formatTime(ns, TimeKind.Absolute, UTC()) == "2026/01/02 03:04:05.000678");
    assert(formatTime(ns, TimeKind.Local, UTC()) == "2026/01/02 03:04:05.000678", "Local is shown as it is stored");
    assert(formatTime((946782245L * 1_000_000 + 678) * 1000, TimeKind.LocalNoYear, UTC()) == "01/02 03:04:05.000678",
        "stored in 2000");
}

@("formatTime: to the second, no fraction, of every kind of time")
unittest
{
    import std.datetime : UTC;

    enum long ns = 1_795_017_016_873_000_000L; // 2026-11-18 15:50:16.873000 UTC
    assert(formatTime(ns, TimeKind.Absolute, UTC(), DateOrder.dmy, false) == "18/11/2026 15:50:16");
    assert(formatTime(974562616_873_000_000L, TimeKind.LocalNoYear, UTC(), DateOrder.ymd, false) == "11/18 15:50:16");
    assert(formatTime(ns, TimeKind.LocalNoDate, UTC(), DateOrder.ymd, false) == "15:50:16", "a time of day alone");
    assert(formatTime(12_945_678_000, TimeKind.SinceBoot, UTC(), DateOrder.ymd, false) == "12", "not rounded");
    assert(formatTime(0, TimeKind.Absolute, UTC(), DateOrder.ymd, false) == "-");
}

@("formatTime: since the boot, no time and an unset time")
unittest
{
    assert(formatTime(12_345_678_000, TimeKind.SinceBoot, UTC()) == "12.345678");
    assert(formatTime(5, TimeKind.None, UTC()) == "-");
    assert(formatTime(0, TimeKind.Absolute, UTC()) == "-");
}

@("formatTime: a time before the epoch, and before the boot, with a fraction")
unittest
{
    assert(formatTime(-17_993_877_000_000L, TimeKind.Local, UTC()) == "1969/12/31 19:00:06.123000");
    assert(formatTime(-17_994_000_000_000L, TimeKind.Local, UTC()) == "1969/12/31 19:00:06.000000", "a whole second");
    assert(formatTime(-17_993_877_000_000L, TimeKind.Absolute, UTC(), DateOrder.ymd, false) == "1969/12/31 19:00:06");
    assert(formatTime(-500_000_000, TimeKind.SinceBoot, UTC()) == "-0.500000");
    assert(formatTime(-1_500_000_000, TimeKind.SinceBoot, UTC()) == "-1.500000");
    assert(formatTime(-500_000_000, TimeKind.SinceBoot, UTC(), DateOrder.ymd, false) == "0");
    const range = timeRangeTexts(TimeRange(-17_993_877_000_000L, -17_992_000_000_000L, TimeKind.Local), UTC(), DateOrder.ymd);
    assert(range == TimeRangeTexts("1969/12/31 19:00:06", "1969/12/31 19:00:08", 2000));
}

@("timeRangeTexts: a moment to the second in the order asked, a time since the boot with its fraction; the milliseconds of what is written")
unittest
{
    import domain.time_search : TimeRange;
    import log_core.log_message : noYearStart;

    enum long from = 1_795_017_016_873_000_000L; // 2026-11-18 15:50:16.873 UTC
    const day = timeRangeTexts(TimeRange(from, from + 86_400_123_456_789L, TimeKind.Absolute), UTC(), DateOrder.dmy);
    assert(day == TimeRangeTexts("18/11/2026 15:50:16", "19/11/2026 15:50:16", 86_400_000));
    enum long second = 1_000_000_000;
    const cut = timeRangeTexts(TimeRange(11 * second + 900_000_000, 13 * second + 100_000_000, TimeKind.SinceBoot), UTC(),
        DateOrder.ymd);
    assert(cut.from == "11.900000" && cut.to == "13.100000" && cut.ms == 1200,
        "since the boot with its fraction, as a cell: bare numbers read as numbers");
    const moments = timeRangeTexts(TimeRange(from + 100_000_000, from + 1_300_000_000, TimeKind.Absolute), UTC(), DateOrder.ymd);
    assert(moments.ms == 2000, "16.973 to 18.173: 2 s as written, not 1.2");
    enum long hour = 3600 * second;
    const night = timeRangeTexts(TimeRange(22 * hour, 27 * hour, TimeKind.LocalNoDate), UTC(), DateOrder.ymd);
    assert(night == TimeRangeTexts("22:00:00", "03:00:00", 5 * 3_600_000), "past midnight, no date");
    enum long daily = 24 * hour, december31 = noYearStart + 365 * daily;
    const newYear = timeRangeTexts(TimeRange(december31, december31 + 61 * daily, TimeKind.LocalNoYear), UTC(), DateOrder.ymd);
    assert(newYear == TimeRangeTexts("12/31 00:00:00", "03/01 00:00:00", 61 * 86_400_000L), "past the New Year, the dates of the log");
}

@("formatDuration: seconds and the fraction of the unit, - for zero")
unittest
{
    assert(formatDuration(0, 1000) == "-");
    assert(formatDuration(1234, 1000) == "1.234");
    assert(formatDuration(5, 1_000_000) == "0.000005");
}

@("rowTexts: the Index, then a text per column as the table shows it")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.timeNs = 1_500_000;
    msg.timeKind = TimeKind.SinceBoot;
    msg.level = LogLevel.Warn;
    msg.setText(0, "TAG");
    msg.setNumber(1, 42);
    msg.setNumber(2, 1);
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("hello");
    }
    const ColumnInfo[] columns = [
        ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0),
        ColumnInfo("pid", "Pid", ColumnKind.Integer, 1),
        ColumnInfo("mode", "Mode", ColumnKind.Enum, 2, TimeKind.None, 0, ["off", "on"]),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    const cells = rowTexts(msg, 77, columns, UTC());
    assert(cells == ["77"w, "0.001500", "Warn", "TAG", "42", "on", "hello"], "got " ~ cells.to!string);
}

version (unittest)
    import std.conv : to;

@("putNumber, putPadded: the smallest long and negative values are written, not looped on or garbled")
unittest
{
    auto buffer = Buffer!wchar(mallocAllocator());
    putNumber(buffer, long.min);
    buffer.put(' ');
    putPadded(buffer, -7, 3);
    assert(buffer[] == "-9223372036854775808 -007"w);
}

@("putNumber, putPadded: signs, zeros and width")
unittest
{
    auto buffer = Buffer!wchar(mallocAllocator());
    putNumber(buffer, -305);
    buffer.put(' ');
    putPadded(buffer, 7, 3);
    buffer.put(' ');
    putPadded(buffer, 12345, 3);
    buffer.put(' ');
    putNumber(buffer, 0);
    assert(buffer[] == "-305 007 12345 0"w);
}

@("putColumnText: the text of one column is the one rowTexts gives")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.timeNs = 1_500_000;
    msg.timeKind = TimeKind.SinceBoot;
    msg.level = LogLevel.Warn;
    msg.setText(0, "TAG");
    msg.setNumber(1, 42);
    msg.setNumber(2, 1);
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("hello");
    }
    const ColumnInfo[] columns = [
        ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0),
        ColumnInfo("pid", "Pid", ColumnKind.Integer, 1),
        ColumnInfo("mode", "Mode", ColumnKind.Enum, 2, TimeKind.None, 0, ["off", "on"]),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    const expected = rowTexts(msg, 77, columns, UTC())[1 .. $];
    auto buffer = Buffer!wchar(mallocAllocator());
    foreach (i, ref column; columns)
    {
        buffer.clear();
        putColumnText(buffer, msg, column, UTC());
        assert(buffer[] == expected[i], "column " ~ column.id);
    }
}
