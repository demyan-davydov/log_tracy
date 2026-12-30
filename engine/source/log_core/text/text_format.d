//! TextFormat: the base of the line-oriented text formats.
module log_core.text.text_format;

import log_core.column_lookup : firstTimeColumn;
import log_core.log_format;
import log_core.log_message : LogMessage, TimeKind;
static import log_core.log_message;
import log_core.text_encoding : bomLength, TextEncoding, transcodeUtf16, unitAt;
import utils.utf : isHighSurrogate, utf8CutTail;

import core.stdc.string : memchr;

//! Base of the line-oriented text formats (UTF-8, and UTF-16 through inEncoding()).
//!
//! A record is a line. A multiline format glues the lines that don't start a
//! record (a stack trace, a continued message) to the record before them; a
//! record never grows longer than maxRecordLength bytes and a line break: a
//! continuation line that doesn't fit starts a record, and a line longer than
//! that is cut into records of that size, so any data has records of bounded size.
//! The first line of the data always starts a record.
//!
//! The last record is read before its end is known (UnfinishedRecordFormat): a line with no line break yet once its columns are
//! final (columnsAreFinal); a record of a multiline format, which the line after it may go on with, up to its last whole line. So
//! the lines after the first one must be of the payload alone (decodeText).
abstract class TextFormat : LogFormat, ScanTimedFormat, DatedFormat, UnfinishedRecordFormat
{
    //! A record longer than this is cut at its next line, a line longer than
    //! this is cut into records of this size (see log_core.log_message)
    enum size_t maxRecordLength = log_core.log_message.maxRecordLength;

    //! The most bytes scanRecords() looks at before returning control
    enum size_t maxScanBytes = 1024 * 1024;

    private immutable bool _multiline;

    this(bool multiline) pure nothrow @nogc @safe
    {
        _multiline = multiline;
    }

    //! @returns true if `line` (without its line break) starts a record.
    //! Called for every line when scanning: it should be cheap.
    protected bool isRecordStart(const(char)[] line) const nothrow @nogc
    {
        return true;
    }

    //! @brief Decodes the text of a record: its lines without the last line break. The time, the level and every field but the
    //! payload are told by the first line alone: the last record is shown before all of it came
    //! (shownEnd), and what is told of it then must not change (the contract test of formats/registry)
    protected abstract bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc;

    //! @brief The time of a record by the first line of its text (its continuation lines
    //! hold none): what decodeText puts into LogMessage.timeNs and timeKind, of the lines it takes
    //! alike (a short reader may read less of the line than decodeText, never decide otherwise:
    //! the contract test of formats/registry); a format of no time says so
    //! @param line - the first line of a record, without its line break
    //! @returns false if decodeText gives the record no time
    protected abstract bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc;

    //! @brief isRecordStart and, of a line that starts a record, timeOfText, for a log whose times are read as it loads
    //! (ScanTimedFormat). A format that reads the time to tell the start overrides it to do both at once
    //! @param kind - None: the record has no time
    //! @returns true exactly when isRecordStart does
    protected bool readRecordStart(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        if (!isRecordStart(line))
            return false;
        if (!timeOfText(line, ns, kind))
            kind = TimeKind.None;
        return true;
    }

    //! @brief Whether a line whose end has not come yet can be shown: it starts a record, and nothing that comes after, a line
    //! break included, changes its time, level or fields; the payload only goes on. That the line parses is not enough: the
    //! tag "sshd[812]:" is a host once it is "sshd[812]:x". False is always safe: the line waits for its end.
    //! Only the last line of the data is asked, not every record
    //! @param lineStart - as the format is given a line: no byte order mark, no "\r" at its end; not empty, no character cut
    protected bool columnsAreFinal(const(char)[] lineStart) const nothrow @nogc
    {
        return false;
    }

    //! What tells the date of a record is given of its text at most (DateKeysBy)
    protected enum size_t dateKeyRoom = 16;

    // The key of the date of a record by the start of its text, for text not in UTF-8 as its bytes (DateKeysBy)
    protected ulong dateKeyOfText(const(char)[] start) const nothrow @nogc
    {
        return 0;
    }

    override bool givesDateKeys() const pure nothrow @nogc
    {
        return false;
    }

    override void dateKeysOf(const(ubyte)[] data, scope const(size_t)[] offsets, scope ulong[] keys) const nothrow @nogc
    {
        keys[] = 0;
    }

    //! @brief Puts the whole text into the payload of a record begun: how a
    //! format shows a record it can't parse, and plain text all of them
    //! @returns true: the record is decoded
    protected static bool decodeAsPlainText(ref LogMessage!wchar msg, const(char)[] text) nothrow @nogc
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(text);
        return true;
    }

    // These are final: inEncoding() reads UTF-16 past them, by isRecordStart(), readRecordStart(), columnsAreFinal(), decodeText(),
    // timeOfText() and dateKeyOfText() only; what a format does differently goes into those
    final override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
    {
        return scanIn!(TextEncoding.utf8)(this, data, from, offsets, null, final_);
    }

    final override ScanResult scanTimes(const(ubyte)[] data, size_t from, size_t[] offsets, long[] times,
        bool final_) const nothrow @nogc
    {
        return scanIn!(TextEncoding.utf8)(this, data, from, offsets, times, final_);
    }

    final override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return recordIn!(TextEncoding.utf8)(this, data, offset);
    }

    final override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
    {
        if (record.length == 0)
        {
            msg.clear();
            return false;
        }
        return decodeText(msg, lineTextOf(cast(const(char)[]) record));
    }

    final override bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc
    {
        return timeIn!(TextEncoding.utf8)(this, data, offset, ns, kind);
    }

    final override size_t shownEnd(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return shownEndIn!(TextEncoding.utf8)(this, data, offset);
    }
}

//! @brief The dates of the records of a text format as DatedFormat tells them, by `keyOf` of the start of a text: for a format
//! whose times have no year and that doesn't read them to tell where a record starts. Mixed into its class, not a virtual call
//! of each record: that costs more than the key itself. The class overrides givesDateKeys: every key is 0 while it is false
//! @param keyOf - ulong(const(char)[] start), a key of DatedFormat.dateKeysOf; `start` has no byte order mark and is dateKeyRoom bytes at most, which may
//!   go on past the end of the line
mixin template DateKeysBy(alias keyOf)
{
    override void dateKeysOf(const(ubyte)[] data, scope const(size_t)[] offsets, scope ulong[] keys) const nothrow @nogc
    {
        if (!givesDateKeys) // a log of dates with a year may hold a line without one: no key of it either
        {
            keys[] = 0;
            return;
        }
        foreach (i, offset; offsets)
        {
            const text = withoutByteOrderMark(cast(const(char)[]) data[offset .. $]);
            keys[i] = keyOf(text.length > dateKeyRoom ? text[0 .. dateKeyRoom] : text);
        }
    }

    protected override ulong dateKeyOfText(const(char)[] start) const nothrow @nogc
    {
        return givesDateKeys ? keyOf(start) : 0;
    }
}

//! @returns `format` reading its text in `encoding`: itself for UTF-8, else a
//! format of the same records and columns that reads UTF-16
LogFormat inEncoding(TextFormat format, TextEncoding encoding) pure nothrow @safe
{
    final switch (encoding)
    {
    case TextEncoding.utf8:
        return format;
    case TextEncoding.utf16le:
        return new Utf16TextFormat!(TextEncoding.utf16le)(format);
    case TextEncoding.utf16be:
        return new Utf16TextFormat!(TextEncoding.utf16be)(format);
    }
}

//! A text format reading UTF-16: it finds the lines and records in UTF-16 and
//! gives the format their text in UTF-8
private final class Utf16TextFormat(TextEncoding encoding) : LogFormat, ScanTimedFormat, DatedFormat, UnfinishedRecordFormat
{
    private const TextFormat _text;

    this(const TextFormat text) pure nothrow @nogc @safe
    {
        _text = text;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return _text.info;
    }

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _text.columns;
    }

    override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
    {
        return scanIn!encoding(_text, data, from, offsets, null, final_);
    }

    override ScanResult scanTimes(const(ubyte)[] data, size_t from, size_t[] offsets, long[] times,
        bool final_) const nothrow @nogc
    {
        return scanIn!encoding(_text, data, from, offsets, times, final_);
    }

    override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return recordIn!encoding(_text, data, offset);
    }

    override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
    {
        if (record.length == 0)
        {
            msg.clear();
            return false;
        }
        Utf8Line buffer = void;
        return _text.decodeText(msg, lineTextOf(buffer[0 .. transcodeUtf16(record, encoding, buffer[])]));
    }

    override bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc
    {
        return timeIn!encoding(_text, data, offset, ns, kind);
    }

    override size_t shownEnd(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return shownEndIn!encoding(_text, data, offset);
    }

    override bool givesDateKeys() const pure nothrow @nogc
    {
        return _text.givesDateKeys;
    }

    override void dateKeysOf(const(ubyte)[] data, scope const(size_t)[] offsets, scope ulong[] keys) const nothrow @nogc
    {
        char[TextFormat.dateKeyRoom] buffer = void;
        foreach (i, offset; offsets)
        {
            const text = data[offset .. $];
            const start = text.length > 2 * buffer.length ? text[0 .. 2 * buffer.length] : text;
            // Nearly every start is ASCII, and the transcoder is dear for so few characters; else as many whole ones as fit
            const length = start.length == 2 * buffer.length && narrowed!encoding(start[0 .. 2 * TextFormat.dateKeyRoom], buffer)
                ? buffer.length : transcodeUtf16(start, encoding, buffer[]);
            keys[i] = _text.dateKeyOfText(withoutByteOrderMark(buffer[0 .. length]));
        }
    }
}

// Writes the characters of UTF-16 text as ASCII. @returns false if they are not
private bool narrowed(TextEncoding encoding)(ref const ubyte[2 * TextFormat.dateKeyRoom] text,
    ref char[TextFormat.dateKeyRoom] ascii) pure nothrow @nogc @safe
{
    enum low = encoding == TextEncoding.utf16le ? 0 : 1;
    ubyte other;
    foreach (i, ref c; ascii)
    {
        c = text[2 * i + low];
        other |= text[2 * i + 1 - low] | (text[2 * i + low] & 0x80);
    }
    return other == 0;
}

// ─── Records in an Encoding ─────────────────────────────────────────────────

//! The most bytes of a line, without its line break, and of a record in
//! `encoding`: their text in UTF-8 never takes more than maxRecordLength bytes
private template maxBytes(TextEncoding encoding)
{
    static if (encoding == TextEncoding.utf8)
        enum size_t maxBytes = TextFormat.maxRecordLength;
    else // UTF-8 takes at most 3 bytes for 2 bytes of UTF-16
        enum size_t maxBytes = TextFormat.maxRecordLength * 2 / 3 & ~cast(size_t) 1;
}

private enum size_t unitSize(TextEncoding encoding) = encoding == TextEncoding.utf8 ? 1 : 2;

//! The UTF-8 of a UTF-16 record of maxBytes and its line break, on the stack
private alias Utf8Line = char[TextFormat.maxRecordLength + 8];

// The time of a line read to tell that it starts a record
private struct StartTime
{
    bool read;
    long ns;
    TimeKind kind; // None: the record has none
}

// `times`: as ScanTimedFormat.scanTimes takes them; null: not wanted
private ScanResult scanIn(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t from,
    size_t[] offsets, long[] times, bool final_) nothrow @nogc
{
    // The kind of the times wanted
    const column = times is null ? -1 : firstTimeColumn(format.columns);
    const wanted = column < 0 ? TimeKind.None : format.columns[column].timeKind;
    StartTime start; // of the record at `pos`: read with the end of the one before
    size_t pos = from == 0 ? bomLength(data, encoding) : from;
    const size_t limit = pos + TextFormat.maxScanBytes;
    size_t count = 0;

    while (count < offsets.length && pos < data.length && pos < limit)
    {
        StartTime next;
        const end = recordEnd!encoding(format, data, pos, final_, times is null ? null : &next);
        if (end == 0) // the record may still grow: wait for more data
            break;
        if (times !is null)
        {
            TimeKind kind;
            if (start.read)
                kind = start.kind;
            else if (!timeIn!encoding(format, data, pos, start.ns, kind))
                kind = TimeKind.None;
            times[count] = kind == TimeKind.None || kind != wanted ? ScanTimedFormat.noTime : start.ns;
            start = next;
        }
        offsets[count++] = pos;
        pos = end;
    }
    return ScanResult(count, pos);
}

private const(ubyte)[] recordIn(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t offset) nothrow @nogc
{
    if (offset >= data.length)
        return null;
    return data[offset .. recordEnd!encoding(format, data, offset, true)];
}

//! @returns how far the unfinished record at `offset` is read (UnfinishedRecordFormat.shownEnd): its first line if that has no
//! line break yet (finalPartEnd); else the end of its last whole line. The scan stopped at `offset`, so every whole line after
//! the first goes on with it; the line after them, cut by the end of the data, may yet start another record: it is left out
private size_t shownEndIn(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t offset) nothrow @nogc
{
    enum unit = unitSize!encoding;
    if (lineEnd!encoding(data, offset) == incomplete)
        return finalPartEnd!encoding(format, data, offset);
    // From the end: the data after `offset` are less than two records
    for (size_t end = data.length - data.length % unit; end >= offset + unit; end -= unit)
    {
        static if (encoding == TextEncoding.utf8)
            const breaks = data[end - 1] == '\n';
        else
            const breaks = unitAt!encoding(data, end - 2) == '\n';
        if (breaks)
            return end;
    }
    return 0;
}

//! @returns the end of what is read of the line at `lineStart` that the end of the data cuts, `incomplete` to lineEnd: its whole
//! characters but a "\r", which may begin its line break; 0 if its columns are not final (TextFormat.columnsAreFinal), so it may
//! not start a record either
private size_t finalPartEnd(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t lineStart) nothrow @nogc
{
    const line = data[lineStart .. $];
    static if (encoding == TextEncoding.utf8)
        size_t length = line.length - utf8CutTail(cast(const(char)[]) line);
    else
    {
        size_t length = line.length - line.length % 2;
        if (length && isHighSurrogate(unitAt!encoding(line, length - 2)))
            length -= 2;
    }
    const end = withoutFinalLineBreak!encoding(data, lineStart, lineStart + length);
    static if (encoding == TextEncoding.utf8)
        const text = lineTextOf(cast(const(char)[]) data[lineStart .. end]);
    else
    {
        Utf8Line buffer = void;
        const text = lineTextOf(buffer[0 .. transcodeUtf16(data[lineStart .. end], encoding, buffer[])]);
    }
    return text.length && format.columnsAreFinal(text) ? end : 0;
}

//! @returns the time of the record at `offset` by its first line (TextFormat.timeOfText)
private bool timeIn(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t offset, out long ns,
    out TimeKind kind) nothrow @nogc
{
    if (offset >= data.length)
        return false;
    const line = data[offset .. firstLineEnd!encoding(data, offset)];
    static if (encoding == TextEncoding.utf8)
        return format.timeOfText(lineTextOf(cast(const(char)[]) line), ns, kind);
    else
    {
        Utf8Line buffer = void;
        return format.timeOfText(lineTextOf(buffer[0 .. transcodeUtf16(line, encoding, buffer[])]), ns, kind);
    }
}

//! @returns the end of the first line of the record starting at `start`, as recordEnd
//! finds it with final_ (a line too long cut, the last one ended by the data)
private size_t firstLineEnd(TextEncoding encoding)(const(ubyte)[] data, size_t start) nothrow @nogc
{
    const end = lineEnd!encoding(data, start);
    if (end == tooLong)
        return cutLine!encoding(data, start);
    return end == incomplete ? data.length : end;
}

//! @returns the end of the record starting at `start` (after its line
//! break), or 0 if it is not complete yet (only without final_). A line cut by the end of the data ends it too, once it
//! starts another record for good (finalPartEnd)
//! @param next - given the time of the whole line that starts the next record, if that line ended this one; null: not wanted
private size_t recordEnd(TextEncoding encoding)(const TextFormat format, const(ubyte)[] data, size_t start,
    bool final_, scope StartTime* next = null) nothrow @nogc
{
    const first = lineEnd!encoding(data, start);
    if (first == tooLong)
        return cutLine!encoding(data, start);
    if (first == incomplete)
        return final_ ? data.length : 0;
    size_t end = first;
    if (!format._multiline)
        return end;

    while (end < data.length)
    {
        const following = lineEnd!encoding(data, end);
        if (following == incomplete && !final_)
            return finalPartEnd!encoding(format, data, end) ? end : 0; // else it may yet go on with this record
        if (following == tooLong)
            return end; // a line that long is a record of its own
        const lineStop = following == incomplete ? data.length : following;
        if (startsRecord!encoding(format, data[end .. lineStop], next))
            return end;
        if (lineStop - start > maxBytes!encoding
            && withoutFinalLineBreak!encoding(data, start, lineStop) - start > maxBytes!encoding)
            return end; // the record would be too long with the line
        end = lineStop;
    }
    if (end == data.length && !final_)
        return 0; // the next lines may continue the record
    return end;
}

//! @returns true if the line (with its line break) starts a record of `format`
//! @param time - given the time of the record it starts; null: not wanted
private bool startsRecord(TextEncoding encoding)(const TextFormat format, const(ubyte)[] line, scope StartTime* time) nothrow @nogc
{
    static if (encoding == TextEncoding.utf8)
        return startsRecord(format, lineTextOf(cast(const(char)[]) line), time);
    else
    {
        Utf8Line buffer = void;
        return startsRecord(format, lineTextOf(buffer[0 .. transcodeUtf16(line, encoding, buffer[])]), time);
    }
}

// A line or a record as a format is given it: without its line break and the byte order mark
private const(char)[] lineTextOf(return scope const(char)[] text) pure nothrow @nogc @safe
{
    return withoutByteOrderMark(withoutLineBreak(text));
}

//! @returns `text`, of a line or a record, without the byte order mark in front of it: it was the first of a file joined
//! to another
const(char)[] withoutByteOrderMark(return scope const(char)[] text) pure nothrow @nogc @safe
{
    return text[bomLength(cast(const(ubyte)[]) text, TextEncoding.utf8) .. $];
}

private bool startsRecord(const TextFormat format, const(char)[] line, scope StartTime* time) nothrow @nogc
{
    if (time is null)
        return format.isRecordStart(line);
    long ns;
    TimeKind kind;
    if (!format.readRecordStart(line, ns, kind))
        return false;
    *time = StartTime(true, ns, kind);
    return true;
}

private enum size_t incomplete = size_t.max; // lineEnd(): the data ends first
private enum size_t tooLong = size_t.max - 1; // lineEnd(): longer than maxBytes

//! @returns the end of the line starting at `start` (after its line break),
//! `incomplete` or `tooLong`: a line holds at most maxBytes and its line break,
//! "\n" or "\r\n". Looks at that many bytes at most.
private size_t lineEnd(TextEncoding encoding)(const(ubyte)[] data, size_t start) nothrow @nogc
{
    enum size_t room = maxBytes!encoding + 2 * unitSize!encoding;
    const limit = start + room < data.length ? start + room : data.length;
    const end = findLineEnd!encoding(data[0 .. limit], start);
    if (end != notFound && end - start <= maxBytes!encoding)
        return end; // every line but the longest
    // With no "\n" yet, a "\r" may be the start of the line break, and so may half a unit of UTF-16
    const whole = limit - (limit - start) % unitSize!encoding;
    const text = withoutFinalLineBreak!encoding(data, start, end == notFound ? whole : end);
    if (text - start > maxBytes!encoding)
        return tooLong;
    return end == notFound ? incomplete : end;
}

//! @returns `end` without the line break just before it ("\n", "\r\n", or a "\r" whose "\n" didn't come
//! yet), if there is one after `start`
private size_t withoutFinalLineBreak(TextEncoding encoding)(const(ubyte)[] data, size_t start, size_t end) pure nothrow @nogc @safe
{
    static if (encoding == TextEncoding.utf8)
    {
        if (end > start && data[end - 1] == '\n')
            --end;
        return end > start && data[end - 1] == '\r' ? end - 1 : end;
    }
    else
    {
        if ((end - start) % 2 != 0)
            return end; // half a unit
        if (end > start && unitAt!encoding(data, end - 2) == '\n')
            end -= 2;
        return end > start && unitAt!encoding(data, end - 2) == '\r' ? end - 2 : end;
    }
}

//! @returns where a line too long for a record is cut: maxBytes after
//! `start`, moved back to the start of a character.
private size_t cutLine(TextEncoding encoding)(const(ubyte)[] data, size_t start) pure nothrow @nogc @safe
{
    const size_t limit = start + maxBytes!encoding;
    static if (encoding == TextEncoding.utf8)
    {
        // A character takes 4 bytes at most: data that is not UTF-8 is cut 3 bytes back at most
        size_t cut = limit;
        while (cut > limit - 3 && (data[cut] & 0xC0) == 0x80)
            --cut;
        return (data[cut] & 0xC0) == 0x80 ? limit : cut; // not UTF-8: cut at the limit
    }
    else
    {
        return isHighSurrogate(unitAt!encoding(data, limit - 2)) ? limit - 2 : limit; // a surrogate pair stays whole
    }
}

private enum size_t notFound = size_t.max;

//! @returns the end of the first line break of `encoding` after `from`
//! (code units start at even offsets of the data), or notFound
private size_t findLineEnd(TextEncoding encoding)(const(ubyte)[] data, size_t from) nothrow @nogc
{
    size_t pos = from;
    while (pos < data.length)
    {
        const p = cast(const(ubyte)*) memchr(data.ptr + pos, '\n', data.length - pos);
        if (p is null)
            return notFound;
        const size_t i = p - data.ptr;
        // A UTF-16 character such as U+0A0A has a 0x0A byte too: only the unit U+000A ends a line
        static if (encoding == TextEncoding.utf8)
            return i + 1;
        else static if (encoding == TextEncoding.utf16le)
        {
            if (i % 2 == 0 && i + 1 < data.length && data[i + 1] == 0)
                return i + 2;
        }
        else
        {
            if (i % 2 == 1 && data[i - 1] == 0)
                return i + 1;
        }
        pos = i + 1;
    }
    return notFound;
}

//! @returns `text` without its trailing line break: "\n" and the "\r"s
//! before it ("\r\r\n" comes from an old `adb shell` on Windows)
const(char)[] withoutLineBreak(const(char)[] text) pure nothrow @nogc @safe
{
    if (text.length && text[$ - 1] == '\n')
        text = text[0 .. $ - 1];
    while (text.length && text[$ - 1] == '\r')
        text = text[0 .. $ - 1];
    return text;
}

//! @returns true if `head` looks like text: no zero bytes and no UTF-16 mark
bool looksLikeText(const(ubyte)[] head) pure nothrow @nogc @safe
{
    if (head.length >= 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)))
        return false; // UTF-16: the registry gives it to the detectors in UTF-8
    foreach (b; head)
        if (b == 0)
            return false;
    return true;
}

//! @brief The detection of a format whose best variant fits `fits` of the
//! `lines` sample lines: nothing below `minShare`, else above the plain text
//! fallback and a mere file extension
Detection detectionByShare(size_t fits, size_t lines, int variant, float minShare = 0.6f) pure nothrow @nogc @safe
{
    if (lines == 0)
        return Detection(0);
    const float share = cast(float) fits / lines;
    if (share < minShare)
        return Detection(0);
    return Detection(0.5f + 0.5f * share, variant);
}

//! @brief Calls `dg` for each complete line of `head` (a sample of the data),
//! without its line break; the last line is skipped if it may be cut
void forEachSampleLine(const(ubyte)[] head, scope void delegate(const(char)[] line) dg)
{
    size_t pos = bomLength(head, TextEncoding.utf8);
    while (pos < head.length)
    {
        const end = findLineEnd!(TextEncoding.utf8)(head, pos);
        if (end == notFound)
            break;
        dg(withoutLineBreak(cast(const(char)[]) head[pos .. end]));
        pos = end;
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    //! Records start with '#'; other lines continue them
    private final class HashFormat : TextFormat
    {
        this(bool multiline)
        {
            super(multiline);
        }

        override FormatInfo info() const pure nothrow @nogc
        {
            return FormatInfo("test", "Test", "TST");
        }

        override const(ColumnInfo)[] columns() const pure nothrow @nogc
        {
            return null;
        }

        override bool isRecordStart(const(char)[] line) const nothrow @nogc
        {
            return line.length && line[0] == '#';
        }

        override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
        {
            msg.beginRecord();
            return decodeAsPlainText(msg, text);
        }

        //! "#<digits>...": the digits, an absolute time; the line it got in `lastLine`
        override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
        {
            lastLine = line;
            if (line.length < 2 || line[0] != '#' || line[1] < '0' || line[1] > '9')
                return false;
            foreach (c; line[1 .. $])
            {
                if (c < '0' || c > '9')
                    break;
                ns = ns * 10 + (c - '0');
            }
            kind = TimeKind.Absolute;
            return true;
        }

        //! "#<a word> ": the word may go on until a space
        override bool columnsAreFinal(const(char)[] lineStart) const nothrow @nogc
        {
            if (lineStart[0] == '#')
                foreach (c; lineStart)
                    if (c == ' ')
                        return true;
            return false;
        }
    }

    // The line HashFormat.timeOfText was given last (one test thread)
    private static const(char)[] lastLine;

    import log_core.text_encoding : utf16Bytes;

    private size_t[] scanAll(const(LogFormat) format, const(ubyte)[] data)
    {
        size_t[] result;
        size_t[3] offsets;
        size_t pos = 0;
        while (pos < data.length)
        {
            const r = format.scanRecords(data, pos, offsets[], true);
            result ~= offsets[0 .. r.count];
            assert(r.next > pos || r.count > 0, "scanning must make progress");
            pos = r.next;
        }
        return result;
    }

    private const(ubyte)[] bytes(string s)
    {
        return cast(const(ubyte)[]) s;
    }
}

@("TextFormat: every line is a record")
unittest
{
    auto format = new HashFormat(false);
    auto data = bytes("#a\nb\r\n\n#c");
    assert(scanAll(format, data) == [0, 3, 6, 7]);
    assert(format.recordAt(data, 3) == "b\r\n");

    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 3)));
    assert(msg.payloadText == "b"w, "the line break is not part of the text");
    assert(format.decode(msg, format.recordAt(data, 7)) && msg.payloadText == "#c"w);
}

@("TextFormat.timeOf: the time of the first line of a record, without its line break")
unittest
{
    auto format = new HashFormat(true);
    auto data = bytes("#12 a\r\n#7 b\n  #99 continued\nno time\n#x\n#5");
    long ns;
    TimeKind kind;
    assert(format.timeOf(data, 0, ns, kind) && ns == 12 && kind == TimeKind.Absolute);
    assert(lastLine == "#12 a", "the line without its line break");
    assert(format.timeOf(data, 7, ns, kind) && ns == 7);
    assert(lastLine == "#7 b", "a continuation line is not read");
    assert(!format.timeOf(data, 36, ns, kind) && kind == TimeKind.None, "#x: no time");
    assert(format.timeOf(data, 39, ns, kind) && ns == 5, "the last line, with no line break");
    assert(!format.timeOf(data, data.length, ns, kind), "no record there");
}

@("TextFormat.timeOf: a line cut at maxRecordLength gives its first record only")
unittest
{
    import std.array : replicate;

    auto format = new HashFormat(false);
    auto data = bytes("#3" ~ "x".replicate(TextFormat.maxRecordLength) ~ "\n");
    long ns;
    TimeKind kind;
    assert(format.timeOf(data, 0, ns, kind) && ns == 3);
    assert(lastLine.length == TextFormat.maxRecordLength, "as recordAt cuts it");
}

@("inEncoding: a UTF-16 format tells the time of the first line in UTF-8")
unittest
{
    import log_core.text_encoding : TextEncoding;

    foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
    {
        auto format = cast(const TimedFormat) inEncoding(new HashFormat(true), encoding);
        assert(format !is null, "a UTF-16 text format is a TimedFormat");
        auto data = utf16Bytes("#42 \u0A0Ax\r\n more\n#x\n", encoding);
        long ns;
        TimeKind kind;
        assert(format.timeOf(data, 0, ns, kind) && ns == 42 && kind == TimeKind.Absolute);
        assert(lastLine == "#42 \u0A0Ax", "the first line in UTF-8, without its line break");
        assert(!format.timeOf(data, 28, ns, kind), "#x: no time");
    }
}

@("TextFormat: multiline records glue the continuation lines")
unittest
{
    auto format = new HashFormat(true);
    auto data = bytes("lead\n#a\n x\n y\n#b\n#c\n z");
    assert(scanAll(format, data) == [0, 5, 14, 17], "the first line always starts a record");
    assert(format.recordAt(data, 5) == "#a\n x\n y\n");
    assert(format.recordAt(data, 17) == "#c\n z");

    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 5)));
    assert(msg.payloadText == "#a\n x\n y"w);
}

@("TextFormat: a multiline record is cut at maxRecordLength")
unittest
{
    auto format = new HashFormat(true);
    string data = "#start\n";
    while (data.length < 3 * TextFormat.maxRecordLength)
        data ~= "continuation line without a record start\n";
    auto offsets = scanAll(format, bytes(data));
    assert(offsets.length == 3 || offsets.length == 4);
    foreach (i; 1 .. offsets.length)
    {
        assert(offsets[i] - offsets[i - 1] <= TextFormat.maxRecordLength + 1,
            "at most maxRecordLength bytes and a line break");
        assert(data[offsets[i] - 1] == '\n', "cut at a line boundary");
        assert(format.recordAt(bytes(data), offsets[i - 1]).length == offsets[i] - offsets[i - 1],
            "recordAt agrees with the scan");
    }
}

@("TextFormat: without final_ a record waits until its end is known")
unittest
{
    auto lines = new HashFormat(false);
    auto multi = new HashFormat(true);
    size_t[4] offsets;

    // A line without its line break is not complete yet
    auto r = lines.scanRecords(bytes("#a\n#b"), 0, offsets[], false);
    assert(r.count == 1 && r.next == 3);

    // A multiline record is complete once the next record starts
    r = multi.scanRecords(bytes("#a\n x\n"), 0, offsets[], false);
    assert(r.count == 0 && r.next == 0, "more continuation lines may come");
    r = multi.scanRecords(bytes("#a\n x\n#b\n"), 0, offsets[], false);
    assert(r.count == 1 && offsets[0] == 0 && r.next == 6);
    r = multi.scanRecords(bytes("#a\n x\n#b\n"), r.next, offsets[], true);
    assert(r.count == 1 && offsets[0] == 6 && r.next == 9);
}

@("TextFormat.shownEnd: a multiline record that waits for its end is read up to its last whole line")
unittest
{
    import std.conv : text;

    // With characters whose UTF-16 has a 0x0A byte, no line break
    enum log = "#a\u0A0A\r\n \u0A0Ax\n\n goes on";
    enum wholeLines = "#a\u0A0A\r\n \u0A0Ax\n\n";
    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
    {
        const(ubyte)[] of(string s) => encoding == TextEncoding.utf8 ? bytes(s) : utf16Bytes(s, encoding);
        auto multi = cast(const UnfinishedRecordFormat) inEncoding(new HashFormat(true), encoding);
        const before = of("#0\n"), data = before ~ of(log);
        const first = before.length + of("#a\u0A0A\r\n").length, second = before.length + of("#a\u0A0A\r\n \u0A0Ax\n").length;
        const last = before.length + of(wholeLines).length;
        foreach (length; before.length .. data.length + 1)
        {
            const expected = length < first ? 0 : length < second ? first : length < last ? second : last;
            assert(multi.shownEnd(data[0 .. length], before.length) == expected, text(encoding, ", ", length));
        }
    }
}

@("TextFormat.shownEnd: a line with no line break is read once its columns are final, up to its last whole character")
unittest
{
    import std.conv : text;

    enum head = "#12 ", log = head ~ "\u00E9\u0A0A\U0001F600z\r";
    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
        foreach (multiline; [false, true])
        {
            const(ubyte)[] of(string s) => encoding == TextEncoding.utf8 ? bytes(s) : utf16Bytes(s, encoding);
            auto format = inEncoding(new HashFormat(multiline), encoding);
            const before = of("#0\n"), data = before ~ of(log);
            size_t expected = 0; // after the last whole character
            size_t[] ends;
            foreach (part; ["", "\u00E9", "\u00E9\u0A0A", "\u00E9\u0A0A\U0001F600", "\u00E9\u0A0A\U0001F600z"])
                ends ~= before.length + of(head ~ part).length;
            foreach (length; before.length .. data.length + 1)
            {
                foreach (end; ends)
                    if (end <= length)
                        expected = end;
                assert((cast(const UnfinishedRecordFormat) format).shownEnd(data[0 .. length], before.length) == expected,
                    text(encoding, multiline ? ", multiline, " : ", ", length));
            }
        }
}

@("TextFormat.shownEnd: of a byte order mark alone, whole or cut, there is nothing to read")
unittest
{
    auto format = new HashFormat(false);
    const mark = cast(const(ubyte)[])[0xEF, 0xBB, 0xBF];
    foreach (length; 1 .. 4)
        assert(format.shownEnd(bytes("#0\n") ~ mark[0 .. length], 3) == 0);
}

@("TextFormat.scanRecords: a line with no line break ends the record before it once it starts another one for good")
unittest
{
    size_t[4] offsets;
    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
    {
        const(ubyte)[] of(string s) => encoding == TextEncoding.utf8 ? bytes(s) : utf16Bytes(s, encoding);
        auto format = inEncoding(new HashFormat(true), encoding);
        const first = of("#1 a\n more\n");
        foreach (part; ["#", "#2", " goes on"])
            assert(format.scanRecords(first ~ of(part), 0, offsets[], false) == ScanResult(0, 0));
        const data = first ~ of("#2 ");
        assert(format.scanRecords(data, 0, offsets[], false) == ScanResult(1, first.length) && offsets[0] == 0);
        assert(format.scanRecords(data, first.length, offsets[], false) == ScanResult(0, first.length), "and waits for its own end");
    }
}

@("TextFormat: the UTF-8 byte order mark is skipped")
unittest
{
    auto format = new HashFormat(false);
    auto data = cast(const(ubyte)[])[0xEF, 0xBB, 0xBF] ~ bytes("#a\n#b\n");
    assert(scanAll(format, data) == [3, 6]);
}

@("TextFormat: a byte order mark inside the text, of a file joined to another, is no part of its line")
unittest
{
    import log_core.text_encoding : TextEncoding;

    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
    {
        enum text = "#1\n more\n\uFEFF#2\n more\n";
        auto data = encoding == TextEncoding.utf8 ? bytes(text) : utf16Bytes(text, encoding);
        auto format = inEncoding(new HashFormat(true), encoding);
        const offsets = scanAll(format, data);
        assert(offsets.length == 2, "the line after the mark starts a record");
        long ns;
        TimeKind kind;
        assert((cast(const TimedFormat) format).timeOf(data, offsets[1], ns, kind) && ns == 2);
        LogMessage!wchar msg;
        assert(format.decode(msg, format.recordAt(data, offsets[1])));
        assert(msg.payloadText == "#2\n more"w);
    }
}

@("TextFormat: text detection and sample lines")
unittest
{
    assert(looksLikeText(bytes("plain\ntext\n")));
    assert(!looksLikeText(cast(const(ubyte)[])[0x41, 0x00, 0x42]));
    assert(!looksLikeText(cast(const(ubyte)[])[0xFF, 0xFE, 0x41, 0x00]));

    const(char)[][] lines;
    forEachSampleLine(bytes("a\r\nb\ncut"), (const(char)[] line) { lines ~= line; });
    assert(lines == ["a", "b"], "the last line may be cut by the sample");
}

@("TextFormat: a line longer than maxRecordLength is cut at a character boundary")
unittest
{
    import std.array : replicate;

    enum max = TextFormat.maxRecordLength;
    // "é" takes 2 bytes, starting at odd offsets: a cut at max bytes would split one
    const string data = "#" ~ "é".replicate(max + max / 4); // ~2.5 * max, no line break

    foreach (multiline; [false, true])
    {
        auto format = new HashFormat(multiline);
        auto offsets = scanAll(format, bytes(data));
        assert(offsets.length == 3, "a long line is several records");
        foreach (i, offset; offsets)
        {
            assert((data[offset] & 0xC0) != 0x80, "a record starts at a character");
            const record = format.recordAt(bytes(data), offset);
            assert(record.length <= max);
            const next = i + 1 < offsets.length ? offsets[i + 1] : data.length;
            assert(offset + record.length == next, "recordAt agrees with the scan");
        }
    }

    // In a stream, the cut parts are complete before the line break arrives
    size_t[4] found;
    const r = new HashFormat(false).scanRecords(bytes(data), 0, found[], false);
    assert(r.count == 2, "the last part may still grow");
}

@("TextFormat: every carriage return before the line break is dropped")
unittest
{
    auto format = new HashFormat(false);
    auto data = bytes("#a\r\r\n#b\n");
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 0)));
    assert(msg.payloadText == "#a"w);
}

@("TextFormat: a record of maxRecordLength fits in the buffer of a message")
unittest
{
    import std.array : replicate;

    // A UTF-8 byte makes at most one UTF-16 character: the longest record is one of ASCII
    enum max = TextFormat.maxRecordLength;
    auto format = new HashFormat(false);
    const data = "#" ~ "x".replicate(max - 1) ~ "\n";
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(bytes(data), 0)));
    assert(msg.payloadText.length == max && msg.payloadText[$ - 1] == 'x', "decoded whole, not cut");
}

@("TextFormat: a line of maxRecordLength bytes and its line break is one record")
unittest
{
    import std.array : replicate;

    enum max = TextFormat.maxRecordLength;
    auto format = new HashFormat(false);
    foreach (line; ["#".replicate(max) ~ "\n", "#".replicate(max - 1) ~ "\r\n", "#".replicate(max) ~ "\r\n"])
    {
        const data = line ~ "#next\n";
        assert(scanAll(format, bytes(data)) == [0, line.length], "no empty record after it");
        assert(format.recordAt(bytes(data), 0).length == line.length);
    }
}

@("TextFormat: a line a byte longer than maxRecordLength is cut there, whatever its line break")
unittest
{
    import std.array : replicate;

    enum max = TextFormat.maxRecordLength;
    auto format = new HashFormat(false);
    foreach (lineBreak; ["\n", "\r\n", ""])
        assert(scanAll(format, bytes("#".replicate(max + 1) ~ lineBreak)) == [0, max]);
}

@("inEncoding: a UTF-16 line as long as a record may be is one with its line break, a character more is cut")
unittest
{
    import std.array : replicate;

    enum units = maxBytes!(TextEncoding.utf16le) / 2;
    const format = inEncoding(new HashFormat(false), TextEncoding.utf16le);
    foreach (lineBreak; ["\n", "\r\n"])
    {
        const whole = utf16Bytes("#".replicate(units) ~ lineBreak, TextEncoding.utf16le);
        assert(scanAll(format, whole ~ utf16Bytes("#next", TextEncoding.utf16le)) == [0, whole.length]);
        const longer = utf16Bytes("#".replicate(units + 1) ~ lineBreak, TextEncoding.utf16le);
        assert(scanAll(format, longer) == [0, 2 * units]);
    }
}

@("inEncoding: the longest UTF-16 line of a file being written waits for its line break, cut in a character too")
unittest
{
    import std.array : replicate;

    enum units = maxBytes!(TextEncoding.utf16le) / 2;
    const format = inEncoding(new HashFormat(false), TextEncoding.utf16le);
    const data = utf16Bytes("#".replicate(units) ~ "\r\n", TextEncoding.utf16le);
    size_t[4] offsets;
    foreach (end; data.length - 5 .. data.length)
        assert(format.scanRecords(data[0 .. end], 0, offsets[], false).count == 0);
    assert(format.scanRecords(data, 0, offsets[], false).count == 1);
}

@("TextFormat: a multiline record with long continuation lines stays within the limit")
unittest
{
    import std.array : replicate;

    enum max = TextFormat.maxRecordLength;
    const continuation = " ".replicate(40 * 1024 - 1) ~ "\n";
    const data = "#start\n" ~ continuation.replicate(3);

    auto format = new HashFormat(true);
    auto offsets = scanAll(format, bytes(data));
    foreach (i, offset; offsets)
    {
        const record = format.recordAt(bytes(data), offset);
        assert(record.length <= max + 1, "a record holds at most maxRecordLength bytes and a line break");
        const next = i + 1 < offsets.length ? offsets[i + 1] : data.length;
        assert(offset + record.length == next, "recordAt agrees with the scan");
    }
}

@("TextFormat: a long line of bytes that are not UTF-8 is cut into records of the limit")
unittest
{
    enum max = TextFormat.maxRecordLength;
    auto data = new ubyte[](3 * max);
    data[] = 0x80; // continuation bytes only: no character starts anywhere

    auto offsets = scanAll(new HashFormat(false), data);
    assert(offsets.length <= 4, "not thousands of tiny records");
}

@("inEncoding: UTF-16 lines, a character with a 0x0A or 0x0D byte ends none")
unittest
{
    foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
    {
        auto format = inEncoding(new HashFormat(false), encoding);
        const data = utf16Bytes("#a\u0A0A\r\n#\u0D0Ab\n\n#c", encoding, true);
        assert(scanAll(format, data) == [2, 12, 20, 22], "after the byte order mark, a record per line");

        LogMessage!wchar msg;
        assert(format.decode(msg, format.recordAt(data, 2)) && msg.payloadText == "#a\u0A0A"w,
            "the line break is not part of the text");
        assert(format.decode(msg, format.recordAt(data, 12)) && msg.payloadText == "#\u0D0Ab"w);
        assert(format.decode(msg, format.recordAt(data, 20)) && msg.payloadText == ""w);
        assert(format.decode(msg, format.recordAt(data, 22)) && msg.payloadText == "#c"w);
    }
}

@("inEncoding: UTF-16 multiline records")
unittest
{
    foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
    {
        auto format = inEncoding(new HashFormat(true), encoding);
        const data = utf16Bytes("lead\n#a\n x\n#b", encoding);
        assert(scanAll(format, data) == [0, 10, 22]);

        LogMessage!wchar msg;
        assert(format.decode(msg, format.recordAt(data, 10)) && msg.payloadText == "#a\n x"w);
    }
}

@("inEncoding: without final_ a UTF-16 line waits for its line break")
unittest
{
    auto format = inEncoding(new HashFormat(false), TextEncoding.utf16le);
    size_t[4] offsets;
    auto r = format.scanRecords(utf16Bytes("#a\n#b", TextEncoding.utf16le), 0, offsets[], false);
    assert(r.count == 1 && r.next == 6);
    r = format.scanRecords(utf16Bytes("#a\n", TextEncoding.utf16le) ~ cast(ubyte) '\n', 0, offsets[], false);
    assert(r.count == 1 && r.next == 6, "half a code unit is no line break");
}

@("inEncoding: a long UTF-16 line is cut between characters, its text within the limit")
unittest
{
    import std.algorithm : canFind;
    import std.array : replicate;
    import utils.utf : utf16Of;

    enum max = TextFormat.maxRecordLength;
    // A surrogate pair at every odd unit: a cut at any even unit count splits one
    const line = "#" ~ "\U0001F600".replicate(max);
    const data = utf16Bytes(line, TextEncoding.utf16le);

    foreach (multiline; [false, true])
    {
        auto format = inEncoding(new HashFormat(multiline), TextEncoding.utf16le);
        auto offsets = scanAll(format, data);
        assert(offsets.length > 1, "a long line is several records");
        LogMessage!wchar msg;
        wstring joined;
        foreach (i, offset; offsets)
        {
            const record = format.recordAt(data, offset);
            const next = i + 1 < offsets.length ? offsets[i + 1] : data.length;
            assert(offset + record.length == next, "recordAt agrees with the scan");
            assert(format.decode(msg, record));
            assert(!msg.payloadText.canFind('\uFFFD'), "no surrogate pair is split");
            assert(msg.payloadText.length * 3 / 2 <= max, "its UTF-8 fits a record of UTF-8");
            joined ~= msg.payloadText;
        }
        assert(joined == utf16Of(line), "the parts hold the line, every character once");
    }
}

@("detectionByShare: nothing below the share, a score above the fallbacks")
unittest
{
    assert(detectionByShare(0, 0, 1).score == 0, "no lines");
    assert(detectionByShare(5, 10, 1).score == 0, "below 0.6");
    const d = detectionByShare(8, 10, 3);
    assert(d.variant == 3 && d.score > 0.5f && d.score < 1.0f);
    assert(detectionByShare(10, 10, 0).score == 1.0f);
}
