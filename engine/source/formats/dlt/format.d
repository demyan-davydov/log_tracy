//! DltFormat: DLT logs, files and streams of protocol versions 1 and 2, as a LogFormat:
//! their columns, the split of the bytes into records and their decoding.
module formats.dlt.format;

import formats.dlt.protocol;
import formats.dlt.fibex : Fibex;
import formats.someip.services : SomeipServices;
import formats.dlt.parser : dltTimeOf, parseDltItem;
import formats.dlt.file_transfer : dltMayBeTransferAt, dltTransferOf;
import formats.dlt.parser : VerboseArgument, VerboseStart, findVerboseStart, readArgument, storageSizeOf;
import formats.dlt.parts : dltMayBePartAt, dltPartOf, parseDltParts;
import formats.dlt.header_v2 : HeaderV2, HeaderV2Status, baseHeaderV2Size, messageLengthV2,
    protocolVersion, readHeaderV2;

import log_core.log_format;
import log_core.log_message : LogMessage, TimeKind;
import formats.dlt.fields : DltField;

import std.algorithm.comparison : max, min;

//! How the user and the settings know DltFormat
enum FormatInfo dltFormatInfo = FormatInfo("dlt", "DLT", "DLT", takesDescriptions: true);

//! @returns true if the records of `format` can be decoded by a FIBEX (withFibex)
bool takesFibex(const(LogFormat) format) pure nothrow @nogc
{
    return cast(const(DltFormat)) format !is null;
}

//! @brief `format` decoding by `fibex` and the SOME/IP `services` of the same files (none for
//! null): the same records, the bytes split the same way, non-verbose messages and SOME/IP in
//! network traces decoded another way
//! @returns null if `format` takes no FIBEX (takesFibex)
LogFormat withFibex(const(LogFormat) format, immutable Fibex fibex, immutable SomeipServices services = null) pure nothrow
{
    const dlt = cast(const(DltFormat)) format;
    return dlt is null ? null : new DltFormat(dlt.hasStorageHeader, fibex, services);
}

//! DLT messages, with a storage header (DLT files) or without one (streams).
//! Record layout: [ Storage Header ] Standard Header [ ... ] where the
//! standard header holds the length of the message without the storage header.
//! Both versions of the protocol and of the storage header, mixed in any way.
//! A message its writer cut into numbered parts is one record (formats/dlt/parts); the
//! messages of a file sent in the log are told (formats/dlt/file_transfer). Non-verbose
//! messages are decoded by the FIBEX of the format, if it has one (formats/dlt/fibex), and the
//! payloads of SOME/IP in network traces by the services of it (formats/someip/payload).
final class DltFormat : LogFormat, PartedFormat, TransferringFormat, TimedFormat
{
    private immutable bool _hasStorageHeader;
    private immutable Fibex _fibex; // read concurrently: never changed
    private immutable SomeipServices _services; // likewise

    //! The most bytes scanRecords() skips looking for a storage header before
    //! returning control to the caller
    enum size_t maxHeaderScan = 1024 * 1024;

    this(bool hasStorageHeader = true, immutable Fibex fibex = null, immutable SomeipServices services = null)
        pure nothrow @nogc @safe
    {
        _hasStorageHeader = hasStorageHeader;
        _fibex = fibex;
        _services = services;
    }

    //! The SOME/IP services the payloads of network traces are decoded by, null if none
    immutable(SomeipServices) services() const pure nothrow @nogc
    {
        return _services;
    }

    //! The FIBEX non-verbose messages are decoded by, null if none
    immutable(Fibex) fibex() const pure nothrow @nogc
    {
        return _fibex;
    }

    bool hasStorageHeader() const pure nothrow @nogc @property
    {
        return _hasStorageHeader;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return dltFormatInfo;
    }

    //! The column of the type of a message, as columns() has it: of filters written for DLT (dlf)
    package static ref immutable(ColumnInfo) typeColumn() pure nothrow @nogc @safe
    {
        foreach (ref column; _columns)
            if (column.id == "type")
                return column;
        assert(false, "DLT has a column of the type");
    }

    private static immutable ColumnInfo[] _columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        // The time since its ECU started: of each ECU its own, from 0 again after a restart
        ColumnInfo("timestamp", "Timestamp", ColumnKind.Duration, DltField.Timestamp,
            TimeKind.SinceBoot, 10_000),
        ColumnInfo("counter", "Cnt", ColumnKind.Integer, DltField.Counter, hint: "Message counter",
            shownByDefault: false),
        ColumnInfo("ecu", "Ecu", ColumnKind.Text, DltField.EcuId, hint: "ECU ID", inStatistics: true),
        ColumnInfo("app", "App", ColumnKind.Text, DltField.AppId, hint: "Application ID", isApp: true,
            inStatistics: true, noneText: "-"), // parser: a message that names none, as of ctx
        ColumnInfo("ctx", "Ctx", ColumnKind.Text, DltField.CtxId, hint: "Context ID", noneText: "-"),
        ColumnInfo("session", "sId", ColumnKind.Integer, DltField.SessionId, hint: "Session ID",
            shownByDefault: false),
        ColumnInfo("type", "Type", ColumnKind.Enum, DltField.Type,
            TimeKind.None, 0, ["LOG", "APP", "NW", "CTRL"],
            aliases: [["APP_TRACE", "APP"], ["NW_TRACE", "NW"], ["CONTROL", "CTRL"]], // as the standard names them
            inStatistics: true),
        ColumnInfo("level", "Level", ColumnKind.Level, -1),
        ColumnInfo("msgid", "Msg", ColumnKind.Integer, DltField.MessageId, hint: "Message ID",
            shownByDefault: false),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
    {
        size_t pos = from;
        size_t count = 0;

        while (count < offsets.length && pos < data.length)
        {
            size_t start = pos;
            if (_hasStorageHeader)
            {
                const window = data[pos .. min(data.length, pos + maxHeaderScan)];
                const found = findNextStorageHeader(window);
                if (found.length == 0)
                {
                    // Keep the tail that may be the start of a header
                    const keep = min(window.length, StorageHeader.sizeof - 1);
                    if (pos + window.length < data.length)
                    {
                        pos += window.length - keep; // continue after the window
                        break; // a long run without headers: give control back
                    }
                    pos = final_ ? data.length : data.length - keep;
                    break;
                }
                start = found.ptr - data.ptr;
            }

            const layout = layoutOf(data[start .. $]);
            const length = layout.length;
            if (length == 0) // the record runs past the end of the data
            {
                if (!final_)
                {
                    pos = start; // it may still be growing
                    break;
                }
                if (!_hasStorageHeader)
                {
                    pos = data.length;
                    break;
                }
                // A truncated last record, or a corrupt length nothing proves broken
                // (endBeforeWholeRecord): look for the next header inside it
                pos = start + DLT_PATTERN.length;
                continue;
            }

            if (!layout.coversHeaders)
            {
                // A corrupt length: look for the next header inside this record,
                // a stream without storage headers can only trust the length
                pos = _hasStorageHeader ? start + DLT_PATTERN.length : start + length;
                continue;
            }

            offsets[count++] = start;
            pos = start + length;
        }

        return ScanResult(count, pos);
    }

    override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        // The header is checked in place, not searched for: a missing header
        // means the data is gone (a lost file reads as zeros), and searching
        // would scan the whole rest of the file.
        if (offset >= data.length)
            return null;
        const buffer = data[offset .. $];
        if (_hasStorageHeader && !startsWithStorageHeader(buffer))
            return null;

        const layout = layoutOf(buffer);
        // The scan found a record here: one that goes on past the data is given up to its end (LogFormat.recordAt),
        // unless its headers are cut, which a length of 0 doesn't tell
        if (layout.length == 0)
            return _hasStorageHeader && coversItsHeaders(buffer) ? buffer : null;
        return layout.coversHeaders ? buffer[0 .. layout.length] : null;
    }

    override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
    {
        return parseDltItem!wchar(msg, record, _hasStorageHeader, _fibex, _services);
    }

    override bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc
    {
        // By the headers alone, not recordAt: the scan found the record sound (its length covers
        // its headers), and recordAt would look for the next header in all of its payload again
        if (offset >= data.length || !dltTimeOf(data[offset .. $], _hasStorageHeader, ns))
            return false;
        kind = TimeKind.Absolute; // the descriptions don't change it: decoding only
        return true;
    }

    override ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        // One walk over the header for both looks: asked of every record
        const record = data[offset .. $];
        const storage = _hasStorageHeader ? storageSizeOf(record) : 0;
        if (storage >= record.length)
            return RecordMark.none;
        const message = record[storage .. $];
        VerboseStart start;
        if (!findVerboseStart(message, start))
            return RecordMark.none;
        // A part has one argument, a message of a transfer three or more: one look or the other
        if (start.arguments == 1)
            return dltMayBePartAt(message, start) ? RecordMark.part : RecordMark.none;
        return dltMayBeTransferAt(message, start) ? RecordMark.transfer : RecordMark.none;
    }

    override RecordPart partOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return dltPartOf(data[offset .. $], _hasStorageHeader);
    }

    override bool decodeParts(ref LogMessage!wchar msg, const(ubyte[])[] parts) const nothrow @nogc
    {
        return parseDltParts!wchar(msg, parts, _hasStorageHeader);
    }

    override TransferMessage transferOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        // The record as recordAt cuts it: a length too long is not trusted, the data ends it at the latest
        return dltTransferOf(recordAt(data, offset), _hasStorageHeader);
    }

    //! @returns the layout of the record at the start of `buffer`. Versions 0
    //! (old loggers) and 1 share their headers; the length of a version 3..7
    //! message is taken where version 1 has it, its headers are left to the
    //! decoder, which says it can't show them. The length is the one its base header tells; with storage
    //! headers the bytes after the record may tell that it is broken, then it ends at the next storage header:
    //! a length that ends inside `buffer` by cutAtNextHeader, one that runs past it by endBeforeWholeRecord.
    //! 0 if nothing tells so of the latter: the record may still be being written, or go on past a window
    private RecordLayout layoutOf(const(ubyte)[] buffer) const nothrow @nogc
    {
        RecordLayout layout;

        size_t storage = 0;
        if (_hasStorageHeader)
        {
            storage = readStorageHeader(buffer).size;
            if (storage == 0)
                return layout; // cut
        }

        const message = buffer[storage .. $];
        const head = messageHeadOf(message);
        if (head.baseHeader == 0)
            return layout;
        // A corrupt length shorter than the base header still moves on
        size_t length = max(head.length, head.baseHeader);
        if (storage + length > buffer.length)
        {
            const end = _hasStorageHeader ? endBeforeWholeRecord(buffer, storage, storage + head.baseHeader) : 0;
            if (end == 0)
                return layout;
            length = end - storage;
        }
        else if (_hasStorageHeader)
            length = cutAtNextHeader(buffer, storage + head.baseHeader, storage + length) - storage;

        // Reserved values of version 2: shown as an invalid header, the length is right
        layout.coversHeaders = coversOf(message[0 .. length], head.version_) != Covers.no;
        layout.length = storage + length;
        return layout;
    }
}

//! The base header of a message (no storage header) at the start of a buffer: what both the
//! split into records (DltFormat.layoutOf) and the detection without storage headers
//! (headerlessChain) read a message by
private struct MessageHead
{
    ubyte version_; // of the protocol
    size_t baseHeader; // its size; 0: the buffer ends before it does
    size_t length; // of the message, as the base header tells it
}

//! @returns the base header of the message at the start of `message`. Versions 0 (old loggers)
//! and 1 share their headers; a version 3..7 is read as version 1
private MessageHead messageHeadOf(const(ubyte)[] message) pure nothrow @nogc
{
    MessageHead head;
    head.version_ = protocolVersion(message);
    const baseHeader = head.version_ == 2 ? baseHeaderV2Size : StandardHeader.sizeof;
    if (message.length < baseHeader)
        return head;
    head.baseHeader = baseHeader;
    head.length = head.version_ == 2 ? messageLengthV2(message)
        : (cast(const(StandardHeader)*) message.ptr).nativeLength;
    return head;
}

//! Whether the length of a message covers the headers it announces (coversOf)
private enum Covers
{
    no,
    yes,
    reserved, // version 2 with a reserved value: the headers are covered, their content unknown
}

//! @param record - a message (no storage header), as long as its length (or cut shorter)
//! @returns how its length covers its headers; a version 3..7 is left to the decoder: yes
private Covers coversOf(const(ubyte)[] record, ubyte version_) pure nothrow @nogc
{
    if (version_ == 2)
    {
        HeaderV2 header;
        const status = readHeaderV2(record, header);
        return status == HeaderV2Status.cut ? Covers.no : status == HeaderV2Status.reserved ? Covers.reserved : Covers.yes;
    }
    if (version_ > 1)
        return Covers.yes;
    auto standardHeader = cast(const(StandardHeader)*) record.ptr;
    // The length may have been cut short of the one in the header
    return min(standardHeader.nativeLength, record.length) >= standardHeader.fullHeaderAndExtendedHeaderSize()
        ? Covers.yes : Covers.no;
}

//! Where the record at the start of a buffer ends, and if it is sound
private struct RecordLayout
{
    size_t length; // with the storage header; 0: its headers are cut, or it may go on past the buffer
    bool coversHeaders; // the length covers the headers the record announces; tells nothing for a length of 0
}

//! Recognises DLT by its storage headers (files), or by messages without them that follow one
//! another (streams: a DLT daemon over TCP, an ECU over UDP)
final class DltDetector : FormatDetector
{
    //! Whether the records start with a storage header
    enum Variant : int
    {
        storageHeader = 0,
        noStorageHeader = 1,
    }

    override const(int)[] variants() const pure nothrow
    {
        return [Variant.storageHeader, Variant.noStorageHeader];
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return dltFormatInfo;
    }

    override Detection detect(string path, const(ubyte)[] head) const
    {
        import std.path : extension;
        import std.uni : sicmp;

        if (startsWithStorageHeader(head))
            return Detection(1.0f);
        const headerless = Detection(headerlessScore(head), Variant.noStorageHeader);
        // Messages without storage header that follow one another up to the end of the head
        // are surer than a storage header found after "garbage": that one is in a payload (a
        // DLT file sent in the log). But lengths alone may be chance: in a file whose start is cut in
        // a record, two or three read out of the rest of it may well reach the end
        if (headerless.score >= wholeChainScore && (namedBeforeStored(head) || storedChainToEnd(head) <= headerlessChain(head).messages))
            return headerless;
        if (findNextStorageHeader(head).length != 0)
            return Detection(0.8f); // garbage before the first message
        if (headerless.score > 0)
            return headerless;
        // Only decides for binary data: below the plain text fallback, so
        // text in a .dlt file opens as text
        if (sicmp(extension(path), ".dlt") == 0)
            return Detection(0.04f);
        return Detection(0);
    }

    override LogFormat create(int variant, const(ubyte)[] head) const
    {
        import std.conv : to;

        return new DltFormat(variant.to!Variant != Variant.noStorageHeader); // throws for a variant it has not
    }

    //! The least score of messages without storage header (two or more) that follow one another
    //! up to the end of the head
    private enum float wholeChainScore = 0.5f;

    //! @brief How sure `head` is messages without storage header: a format can only trust their
    //! lengths, so each is to be where the length of the one before ends. The first bytes of a
    //! stream are few (one message of a slow one is enough) and stop anywhere (a cut last one
    //! counts none). Text has no zero byte: its first byte may look like a header of version 1
    //! or 2 (a digit, a capital letter). Text in UTF-16 has them, and reads as short lengths
    //! @returns 0 if not; above the plain text fallback and below a storage header after garbage
    private static float headerlessScore(const(ubyte)[] head) pure nothrow @nogc
    {
        import log_core.text.text_format : looksLikeText;
        import log_core.text_encoding : TextEncoding, guessUtf16;

        if (head.length == 0 || looksLikeText(head) || guessUtf16(head) != TextEncoding.utf8)
            return 0;
        const chain = headerlessChain(head);
        if (!chain.reachesEnd)
            return chain.messages >= 3 ? 0.4f : 0; // a message broken later in the head
        static immutable float[4] byCount = [0, 0.3f, wholeChainScore, 0.7f];
        return byCount[min(chain.messages, byCount.length - 1)];
    }
}

//! Messages without storage header that follow one another from the start of a buffer
private struct HeaderlessChain
{
    size_t messages; // whole ones that tell something (Evidence.known, named)
    size_t named; // those of them that are surely messages (Evidence.named)
    bool reachesEnd; // up to the end of the buffer, the last one may be cut there
}

//! @returns the chain of messages without storage header at the start of `data`: each read as
//! the split into records reads it (messageHeadOf, coversOf), and stricter: of version 0..2, a
//! length no shorter than the base header, no reserved value
private HeaderlessChain headerlessChain(const(ubyte)[] data) pure nothrow @nogc
{
    HeaderlessChain chain;
    size_t pos = 0;
    while (pos < data.length)
    {
        const message = data[pos .. $];
        const head = messageHeadOf(message);
        if (head.version_ > 2)
            return chain;
        if (head.baseHeader == 0)
            break; // cut by the end
        if (head.length < head.baseHeader)
            return chain;
        if (head.length > message.length)
            break; // cut by the end
        const record = message[0 .. head.length];
        if (coversOf(record, head.version_) != Covers.yes)
            return chain;
        final switch (evidenceOf(record, head.version_))
        {
        case Evidence.against:
            return chain;
        case Evidence.none:
            break; // goes on
        case Evidence.named:
            chain.named++;
            goto case;
        case Evidence.known:
            chain.messages++;
            break;
        }
        pos += head.length;
    }
    chain.reachesEnd = true;
    return chain;
}

//! What the headers of a message tell of a chain without storage headers (evidenceOf)
private enum Evidence
{
    named, // as known, and hardly chance: the ID of an ECU or an application in it, or a header of version 2
    known, // counts for the chain
    none, // odd headers, as some loggers write, or as other data has: the chain goes on, it counts for nothing
    against, // a reserved value: no message
}

//! @param record - a message of `version_` 0..2 whose length covers its headers (coversOf)
//! @returns against for a message type MSTP 4..7 or a flag no version 2 has yet (to detect only: a file with
//! storage headers may be of a later one); none for a type info out of the range of its type, an ID that is no text,
//! a header of zeros, which many a media file begins with; named or known for any other
private Evidence evidenceOf(const(ubyte)[] record, ubyte version_) pure nothrow @nogc
{
    if (version_ == 2)
        return (record[1] & 0xF0) != 0 || record[2] != 0 || record[3] != 0 ? Evidence.against : Evidence.named;
    auto standardHeader = cast(const(StandardHeader)*) record.ptr;
    const ecuId = standardHeader.withEcuId ? record[StandardHeader.sizeof .. $][0 .. 4] : null;
    if (standardHeader.headerType == 0 || !isId(ecuId))
        return Evidence.none;
    const ecuNamed = ecuId.length && ecuId[0] != 0;
    if (!standardHeader.useExtendedHeader)
        return ecuNamed ? Evidence.named : Evidence.known;
    const extended = record[standardHeader.fullHeaderSize() .. $][0 .. ExtendedHeader.sizeof];
    const info = MessageInfo(extended[0]);
    if (info.reservedType)
        return Evidence.against;
    if (!info.typeInfoKnown || !isId(extended[2 .. 6]) || !isId(extended[6 .. 10]))
        return Evidence.none;
    return ecuNamed || extended[2] != 0 ? Evidence.named : Evidence.known;
}

//! @returns true if `field` is an ID as loggers write it: printable ASCII, zeros after it
private bool isId(const(ubyte)[] field) pure nothrow @nogc
{
    size_t length = field.length;
    while (length && field[length - 1] == 0)
        --length;
    foreach (c; field[0 .. length])
        if (c < 0x20 || c > 0x7E)
            return false;
    return true;
}

//! @returns true if `data` begins with messages without storage headers, each surely one (Evidence.named), before the first
//! storage header in it: a rest of a cut record has its first length nearly always past that
private bool namedBeforeStored(const(ubyte)[] data) pure nothrow @nogc
{
    const chain = headerlessChain(data[0 .. $ - findNextStorageHeader(data).length]);
    return chain.reachesEnd && chain.messages != 0 && chain.named == chain.messages;
}

//! @returns how many records with storage headers follow one another from the first one in `data` up to its end,
//! where the last one may be cut (counted too); 0 if they don't
private size_t storedChainToEnd(const(ubyte)[] data) pure nothrow @nogc
{
    size_t records;
    for (auto rest = findNextStorageHeader(data); rest.length; ++records)
    {
        if (rest.length >= DLT_PATTERN.length && !startsWithStoragePattern(rest))
            return 0;
        const storage = readStorageHeader(rest).size;
        const head = messageHeadOf(rest[storage .. $]);
        const length = storage + head.length;
        if (storage == 0 || head.baseHeader == 0 || length > rest.length)
            return records + 1; // cut by the end
        if (head.length < head.baseHeader)
            return 0;
        rest = rest[length .. $];
    }
    return records;
}

//! @returns true if `buffer` starts with a storage header pattern and holds
//! at least a storage header of version 1
private bool startsWithStorageHeader(const(ubyte)[] buffer) pure @nogc nothrow
{
    return buffer.length >= StorageHeader.sizeof && startsWithStoragePattern(buffer);
}

//! @returns slice of original buffer starting from a storage header pattern
//! ("DLT\x01" or "DLT\x02") or empty slice reffered to bufferEnd
//! @note The result slice will have at least StorageHeader.sizeof bytes,
//! otherwise the empty slice is returned
private const(ubyte)[] findNextStorageHeader(const(ubyte)[] buffer) pure @nogc nothrow
{
    if (buffer.length < StorageHeader.sizeof)
        return buffer[$ .. $];

    const last = buffer.length - StorageHeader.sizeof;
    for (size_t i = 0; i <= last; ++i)
    {
        if (buffer[i] == DLT_PATTERN[0] && isPlausibleStorageHeader(buffer[i .. $]))
            return buffer[i .. $];
    }

    return buffer[$ .. $];
}

//! @returns where the record at the start of `buffer`, `end` bytes long by its
//! length, really ends. A corrupt length too long would cover the records
//! after it: when no storage header follows the record (nor the end of the
//! data, nor the start of a header still being written), the first storage
//! header inside it ends it. The check is O(1) for a sound record, which
//! every row pays (`recordAt`); only a broken record pays for the search.
//! A length too short isn't fixed here: the scan skips to the next header.
//! The search starts at `from`, after the record's own base header: the
//! bytes of its own headers (ECU ID, counter) don't cut it.
private size_t cutAtNextHeader(const(ubyte)[] buffer, size_t from, size_t end) pure @nogc nothrow
{
    if (mayFollowRecord(buffer[end .. $]))
        return end;
    // A header starting inside the message, whole in the buffer
    const area = buffer[from .. min(buffer.length, end + StorageHeader.sizeof - 1)];
    const found = findNextStorageHeader(area);
    return found.length == 0 ? end : found.ptr - buffer.ptr;
}

//! @returns where the record at the start of `buffer`, whose length runs past the end of it, really ends: at the
//! first storage header inside it; 0 if it may go on past the end, being written still or cut by the end of a window
//! (cutAtNextHeader, of a record whose end is in the data, needs no such proof: no header follows that end).
//! A sound record can hold headers too (a DLT file sent in the log), so two things are to be true: the message ends
//! before that header by its own arguments, and a whole record comes at that header or at a later one (the next may be
//! broken too). Any message but a verbose one with arguments tells nothing of its size and is waited for, the records
//! after it with it.
//! A length is 64 KB at most, so is the search
//! @param storage - the size of its storage header
//! @param from - where its base header ends
private size_t endBeforeWholeRecord(const(ubyte)[] buffer, size_t storage, size_t from) pure @nogc nothrow
{
    const next = findNextStorageHeader(buffer[from .. $]);
    if (next.length == 0)
        return 0;
    const end = next.ptr - buffer.ptr;
    if (!holdsItsArguments(buffer[storage .. end]))
        return 0;
    for (const(ubyte)[] rest = next; rest.length != 0; rest = findNextStorageHeader(rest[DLT_PATTERN.length .. $]))
        if (startsWithWholeRecord(rest))
            return end;
    return 0;
}

//! @returns true if the verbose message `piece` starts with (no storage header) has arguments and all of them are in
//! `piece`; false if one goes past it or is of an unknown type, and for any other message: nothing tells its size
private bool holdsItsArguments(const(ubyte)[] piece) pure @nogc nothrow
{
    VerboseStart start;
    if (!findVerboseStart(piece, start) || start.arguments == 0 || start.at > piece.length)
        return false;
    const(ubyte)[] payload = piece[start.at .. $];
    foreach (_; 0 .. start.arguments)
    {
        VerboseArgument argument;
        if (!readArgument(payload, start.msbf, argument))
            return false;
    }
    return true;
}

//! @returns true if the message of the record `record` (with its storage header) covers the headers it announces
private bool coversItsHeaders(const(ubyte)[] record) pure @nogc nothrow
{
    const storage = readStorageHeader(record).size;
    if (storage == 0)
        return false;
    const message = record[storage .. $];
    const head = messageHeadOf(message);
    return head.baseHeader != 0 && coversOf(message, head.version_) != Covers.no;
}

//! @returns true if the record at the storage header `buffer` starts with is whole by its length, and the next record or
//! the end of the data comes after it
private bool startsWithWholeRecord(const(ubyte)[] buffer) pure @nogc nothrow
{
    const storage = readStorageHeader(buffer).size;
    if (storage == 0)
        return false;
    const message = buffer[storage .. $];
    const head = messageHeadOf(message);
    return head.baseHeader != 0 && head.length >= head.baseHeader && head.length <= message.length
        && coversOf(message[0 .. head.length], head.version_) != Covers.no && mayFollowRecord(message[head.length .. $]);
}

//! @returns true if `after`, the data from the end of a record on, is what comes after a record: a storage header, the start
//! of one still being written, or nothing
private bool mayFollowRecord(const(ubyte)[] after) pure @nogc nothrow
{
    return after.length >= DLT_PATTERN.length ? startsWithStoragePattern(after) : after == DLT_PATTERN[0 .. after.length];
}

//! @returns true if `buffer` starts with a storage header pattern followed by
//! what may be a message: false when the pattern is only bytes of a payload
//! (a message of an unknown version follows). A buffer that ends before the
//! message may still hold one.
private bool isPlausibleStorageHeader(const(ubyte)[] buffer) pure @nogc nothrow
{
    if (!startsWithStoragePattern(buffer))
        return false;
    const size = readStorageHeader(buffer).size;
    if (size == 0 || size >= buffer.length)
        return true;
    return protocolVersion(buffer[size .. $]) <= 2;
}

// ─── Test Helpers ──────────────────────────────────────────────────────────

version (unittest)
{
    import formats.dlt.testing_utils : BuildV1, buildDltMessage, bytesOf;

    /// All records of `data` scanned in one go, as the index does for a file
    private size_t[] scanAll(const(DltFormat) format, const(ubyte)[] data)
    {
        size_t[] result;
        size_t[4] offsets;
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
}

// ─── findNextStorageHeader tests ───────────────────────────────────────────

@("findNextStorageHeader: finds header at start of buffer")
unittest
{
    ubyte[StorageHeader.sizeof] buf;
    buf[0 .. 4] = DLT_PATTERN;
    auto result = findNextStorageHeader(buf[]);
    assert(result.ptr == buf.ptr);
    assert(result.length == StorageHeader.sizeof);
}

@("findNextStorageHeader: finds header after garbage bytes")
unittest
{
    ubyte[] buf;
    buf.length = 10 + StorageHeader.sizeof;
    buf[] = 'X';
    buf[10 .. 14] = DLT_PATTERN;
    auto result = findNextStorageHeader(buf[]);
    assert(result.ptr == &buf[10]);
}

@("findNextStorageHeader: returns empty slice when no header found")
unittest
{
    ubyte[StorageHeader.sizeof] buf = 'X';
    auto result = findNextStorageHeader(buf[]);
    assert(result.length == 0);
}

@("findNextStorageHeader: partial DLT pattern is not matched")
unittest
{
    ubyte[] buf;
    buf.length = StorageHeader.sizeof;
    buf[] = '\0';
    buf[0] = 'D';
    buf[1] = 'L';
    buf[2] = 'T';
    buf[3] = '\03'; // no storage header has version 3
    auto result = findNextStorageHeader(buf[]);
    assert(result.length == 0);
}

@("findNextStorageHeader: multiple headers — returns first")
unittest
{
    ubyte[] buf;
    buf.length = StorageHeader.sizeof * 2;
    buf[] = '\0';
    buf[0 .. 4] = DLT_PATTERN;
    buf[StorageHeader.sizeof .. StorageHeader.sizeof + 4] = DLT_PATTERN;
    auto result = findNextStorageHeader(buf[]);
    assert(result.ptr == buf.ptr);
}

@("findNextStorageHeader: buffer too small for StorageHeader")
unittest
{
    ubyte[3] buf = cast(ubyte[]) "DLT";
    auto result = findNextStorageHeader(buf[]);
    assert(result.length == 0);
}

@("findNextStorageHeader: header at the very end of buffer")
unittest
{
    ubyte[] buf;
    buf.length = 20 + StorageHeader.sizeof;
    buf[] = 'X';
    buf[20 .. 24] = DLT_PATTERN;
    auto result = findNextStorageHeader(buf[]);
    assert(result.ptr == &buf[20]);
}

// ─── DltFormat.scanRecords tests ──────────────────────────────────────────

@("DltFormat.timeOf: a record of a lost file, read as zeros, has no time, as decode gives it")
unittest
{
    import log_core.log_message : TimeKind;

    const zeros = new ubyte[64];
    long ns;
    TimeKind kind;
    LogMessage!wchar msg;
    foreach (storage; [true, false])
    {
        auto format = new DltFormat(storage);
        format.decode(msg, format.recordAt(zeros, 0));
        assert(msg.timeKind == TimeKind.None);
        assert(!format.timeOf(zeros, 0, ns, kind));
    }
}

@("DltFormat.scanRecords: finds every message at its offset")
unittest
{
    auto msg1 = buildDltMessage("ECU1", 100, 0, 0, 1, [0xAA, 0xBB]);
    auto msg2 = buildDltMessage("ECU2", 200, 0, 0, 2, [0xCC, 0xDD, 0xEE]);
    auto msg3 = buildDltMessage("ECU3", 300, 0, 0, 3);
    auto data = msg1 ~ msg2 ~ msg3;

    auto format = new DltFormat();
    assert(scanAll(format, data) == [0, msg1.length, msg1.length + msg2.length]);
}

@("DltFormat.scanRecords: stops when the offsets are full and continues from next")
unittest
{
    ubyte[] data;
    foreach (i; 0 .. 5)
        data ~= buildDltMessage("ECU1", i, 0, 0, cast(ubyte) i, [0x42]);
    const size = data.length / 5;

    auto format = new DltFormat();
    size_t[2] offsets;
    auto r = format.scanRecords(data, 0, offsets[], true);
    assert(r.count == 2 && offsets == [0, size]);
    assert(r.next == 2 * size);

    r = format.scanRecords(data, r.next, offsets[], true);
    assert(r.count == 2 && offsets == [2 * size, 3 * size]);
}

@("DltFormat.scanRecords: empty data has no records")
unittest
{
    size_t[4] offsets;
    const r = new DltFormat().scanRecords(null, 0, offsets[], true);
    assert(r.count == 0 && r.next == 0);
}

@("DltFormat.scanRecords: skips garbage before a message")
unittest
{
    ubyte[] garbage = [0xFF, 0xFE, 0xFD, 0xFC, 0xFB];
    auto msg = buildDltMessage("ECU1", 300, 0, 0, 1, [0x42]);
    assert(scanAll(new DltFormat(), garbage ~ msg) == [garbage.length]);
}

@("DltFormat.scanRecords: data without headers has no records")
unittest
{
    auto garbage = new ubyte[](100);
    garbage[] = 0xEE;
    assert(scanAll(new DltFormat(), garbage).length == 0);
}

@("DltFormat.scanRecords: scans for a header at most maxHeaderScan bytes per call")
unittest
{
    enum scan = DltFormat.maxHeaderScan;
    auto msg = buildDltMessage("ECU1", 1, 0, 0, 1, [0x42]);
    auto garbage = new ubyte[](3 * scan + 123);
    garbage[] = 0xFF;
    auto data = garbage ~ msg;

    auto format = new DltFormat();
    size_t[4] offsets;
    size_t pos = 0;
    size_t emptyCalls = 0;
    ScanResult r;
    while (true)
    {
        r = format.scanRecords(data, pos, offsets[], true);
        if (r.count)
            break;
        assert(r.next - pos <= scan, "one call scans at most maxHeaderScan bytes");
        assert(r.next > pos, "a call without records still makes progress");
        pos = r.next;
        ++emptyCalls;
    }

    assert(emptyCalls == 3, "the garbage is skipped over several calls");
    assert(r.count == 1 && offsets[0] == garbage.length, "message start is known");
}

@("DltFormat.scanRecords: finds a header crossing the end of the scan window")
unittest
{
    enum scan = DltFormat.maxHeaderScan;
    auto msg = buildDltMessage("ECU1", 1, 0, 0, 1, [0x42]);
    auto garbage = new ubyte[](scan - 5); // the header starts 5 bytes before the window end
    garbage[] = 0xFF;
    assert(scanAll(new DltFormat(), garbage ~ msg) == [garbage.length]);
}

@("DltFormat.scanRecords: a truncated last message is dropped at the end of data")
unittest
{
    auto msg1 = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3, 4]);
    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [1, 2, 3, 4]);
    auto data = msg1 ~ msg2[0 .. $ - 2];

    auto format = new DltFormat();
    assert(scanAll(format, data) == [0], "no crash, the complete message is kept");
}

@("DltFormat.scanRecords: without final_ an incomplete message waits for its rest")
unittest
{
    auto msg1 = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3, 4]);
    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [1, 2, 3, 4]);
    auto data = msg1 ~ msg2;
    auto format = new DltFormat();
    size_t[4] offsets;

    // Cut inside the payload, inside the standard header, inside the storage header
    foreach (cut; [data.length - 2, msg1.length + StorageHeader.sizeof + 1, msg1.length + 3])
    {
        auto r = format.scanRecords(data[0 .. cut], 0, offsets[], false);
        assert(r.count == 1 && offsets[0] == 0);
        assert(r.next <= msg1.length, "the incomplete message is not consumed");

        r = format.scanRecords(data, r.next, offsets[], false);
        assert(r.count == 1 && offsets[0] == msg1.length, "found once complete");
        assert(r.next == data.length);
    }
}

@("DltFormat.scanRecords: messages without storage header")
unittest
{
    auto msg1 = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3]);
    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [4, 5]);
    auto data = msg1[StorageHeader.sizeof .. $] ~ msg2[StorageHeader.sizeof .. $];
    const len1 = msg1.length - StorageHeader.sizeof;

    auto format = new DltFormat(false);
    assert(scanAll(format, data) == [0, len1]);
    assert(scanAll(format, data ~ cast(ubyte[])[0x01]) == [0, len1],
        "a tail shorter than a header ends the scan");
}

// ─── DltFormat.recordAt / decode tests ─────────────────────────────────────

@("DltFormat.recordAt: checks the header at the offset instead of searching")
unittest
{
    auto msg = buildDltMessage("ECU1", 1, 0, 0, 1, [0x42]);
    ubyte[] garbage = [0xFF, 0xFE, 0xFD];
    auto data = garbage ~ msg;

    auto format = new DltFormat();
    assert(format.recordAt(data, garbage.length) == msg, "a message at its offset");
    assert(format.recordAt(data, 0).length == 0, "garbage at the offset: no message");
    assert(format.recordAt(data, data.length).length == 0, "offset at the end");
    assert(format.recordAt(data[0 .. $ - 1], garbage.length) == msg[0 .. $ - 1], "its length past the data given: to the end of it");
    assert(format.recordAt(data[0 .. garbage.length + StorageHeader.sizeof + 3], garbage.length).length == 0, "its header cut");
}

@("DltFormat.decode: decodes a record with its extended header")
unittest
{
    import formats.dlt.fields;

    BuildV1 r; // verbose, with the extended header of APP1/CTX1
    r.storageEcu = "ECU1";
    r.storageSeconds = 400;
    r.protocolVersion = 0;
    r.msbf = false;
    r.typeInfo = 0;
    r.counter = 5;
    auto data = r.bytes();

    auto format = new DltFormat();
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 0)));
    assert(msg.ecuId == "ECU1"w);
    assert(msg.appId == "APP1"w);
    assert(msg.ctxId == "CTX1"w);
    assert(msg.timestampSeconds == 400);
}

@("DltFormat.decode: reuses the buffer of the message")
unittest
{
    auto data = buildDltMessage("ECU1", 1, 0, 0, 1, [0x42]);
    auto format = new DltFormat();
    LogMessage!wchar msg;

    assert(format.decode(msg, format.recordAt(data, 0)));
    const firstText = msg.text(0).ptr;
    foreach (_; 0 .. 3)
    {
        assert(format.decode(msg, format.recordAt(data, 0)));
        assert(msg.text(0).ptr is firstText, "no new buffer per decode");
    }

    assert(!format.decode(msg, null));
    assert(msg.text(0) is null, "a failed decode leaves no stale record");
}

@("DltFormat columns: a filter rule finds an ID by its trimmed value")
unittest
{
    import formats.dlt.fields : beginDltRecord;
    import log_core.rule_filter : Check, ColumnFilter, Condition, FilterRule, FilterSet;

    FilterSet set;
    set.rules = [FilterRule("", FilterRule.init.kind, true, "",
            [Condition("ecu", Check.Equals, "CU7"), Condition("app", Check.Equals, "APP1")])];
    auto filter = ColumnFilter.compile(new DltFormat().columns, [set]);
    LogMessage!wchar msg;
    msg.beginDltRecord("CU7 ", "APP1", "CTX1");
    assert(filter.matches(msg), "the padding is not part of the ID");
    msg.beginDltRecord("ECU1", "APP1", "CTX1");
    assert(!filter.matches(msg));
}

// ─── DltDetector tests ─────────────────────────────────────────────────────

@("DltDetector: a storage header at the start is certain, the extension is a hint")
unittest
{
    import formats.plain_text : PlainTextDetector;

    auto detector = new DltDetector();
    auto msg = buildDltMessage();
    ubyte[] text = cast(ubyte[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n".dup;

    const certain = detector.detect("x.log", msg).score;
    const afterGarbage = detector.detect("x.log", cast(ubyte[])[0x01, 0x02] ~ msg).score;
    const hint = detector.detect("x.DLT", text).score;
    assert(certain == 1.0f);
    assert(afterGarbage < certain && afterGarbage > PlainTextDetector.fallbackScore && afterGarbage > hint);
    assert(hint > PlainTextDetector.emptyScore, "an empty .dlf stays DLT");
    assert(hint < PlainTextDetector.fallbackScore, "text in a .dlt file opens as text");
    assert(detector.detect("x.log", text).score == 0);
    assert(detector.detect("x.log", msg).variant == DltDetector.Variant.storageHeader);
}

version (unittest)
{
    /// `count` messages of version 1 without storage header, one after another
    private ubyte[] headerlessV1(size_t count, ubyte protocolVersion = 1)
    {
        ubyte[] data;
        foreach (i; 0 .. count)
        {
            BuildV1 b;
            b.storage = false;
            b.protocolVersion = protocolVersion;
            b.counter = cast(ubyte) i;
            b.payload = [0x42, 0x43];
            data ~= b.bytes();
        }
        return data;
    }

    /// `count` messages of version 2 (no storage header in it), one after another
    private ubyte[] headerlessV2(size_t count)
    {
        import formats.dlt.testing_utils : BuildV2;

        ubyte[] data;
        foreach (i; 0 .. count)
        {
            BuildV2 b;
            b.counter = cast(ubyte) i;
            b.ecuId = "ECU1";
            b.payload = [0x42, 0x43];
            data ~= b.bytes();
        }
        return data;
    }
}

@("DltDetector: messages without storage header that follow one another are the variant without it")
unittest
{
    import formats.plain_text : PlainTextDetector;

    auto detector = new DltDetector();
    ubyte[] garbage = [0x01, 0x02];
    const afterGarbage = detector.detect("x", garbage ~ buildDltMessage()).score;
    foreach (data; [headerlessV1(3), headerlessV2(3), headerlessV1(3, 0)])
    {
        const d = detector.detect("tcp://h:3490", data);
        assert(d.score > 0 && d.variant == DltDetector.Variant.noStorageHeader);
        assert(d.score < afterGarbage, "below a storage header after garbage");
        assert(d.score > PlainTextDetector.fallbackScore, "above the plain text fallback");
    }
    assert(detector.detect("", headerlessV1(3)) == detector.detect("x.log", headerlessV1(3)),
        "the path tells nothing");
}

@("DltDetector: without storage header, one whole message is enough, more are surer, a cut last one counts none")
unittest
{
    auto detector = new DltDetector();
    const one = detector.detect("x", headerlessV1(1));
    const two = detector.detect("x", headerlessV2(2));
    const three = detector.detect("x", headerlessV1(3));
    assert(one.score > 0 && one.variant == DltDetector.Variant.noStorageHeader, "a slow stream: one came");
    assert(one.score < two.score && two.score < three.score);

    auto four = headerlessV1(4);
    assert(detector.detect("x", four[0 .. $ - 3]) == three, "the bytes of a stream stop anywhere");
    assert(detector.detect("x", headerlessV1(1)[0 .. $ - 1]).score == 0, "no whole message");
}

@("DltDetector: text, zeros, a version above 2 and lengths that don't hold are no messages without storage header")
unittest
{
    auto detector = new DltDetector();
    // Text starts with bytes of versions 1 and 2 ("1", "N"): no zero byte in it
    assert(detector.detect("x", cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n").score == 0);
    assert(detector.detect("x", cast(const(ubyte)[]) "Nov  3 14:22:01 host sshd[812]: a\n").score == 0);
    assert(detector.detect("x", new ubyte[100]).score == 0, "zeros: a length of 0");

    auto v3 = headerlessV1(3);
    v3[0] = (v3[0] & 0x1F) | (3 << 5);
    assert(detector.detect("x", v3).score == 0, "version 3");

    BuildV1 short_; // the length doesn't cover the extended header the flags announce
    short_.storage = false;
    short_.length = 8;
    assert(detector.detect("x", short_.bytes() ~ headerlessV1(3)).score == 0);

    BuildV1 reservedType; // MSTP 4..7 are reserved
    reservedType.storage = false;
    reservedType.type = 5;
    assert(detector.detect("x", reservedType.bytes() ~ headerlessV1(3)).score == 0, "a reserved message type");
    BuildV1 noLevel; // a log message of no level: MTIN 0, as some loggers send
    noLevel.storage = false;
    noLevel.typeInfo = 0;
    assert(detector.detect("x", noLevel.bytes() ~ headerlessV1(3)) == detector.detect("x", headerlessV1(3)),
        "a message type info out of its range breaks nothing, and counts for nothing");
    assert(detector.detect("x", noLevel.bytes() ~ noLevel.bytes() ~ noLevel.bytes()).score == 0,
        "only such messages: nothing tells it is DLT");
    BuildV1 control;
    control.storage = false;
    control.type = MessageType.Control;
    control.typeInfo = ControlType.Response;
    assert(detector.detect("x", control.bytes() ~ headerlessV1(2)).score > 0, "a control message is one");

    auto reserved = headerlessV2(3);
    reserved[0] |= 0x03; // CNTI 3
    assert(detector.detect("x", reserved).score == 0, "a reserved value of version 2");

    ubyte[] garbage = [0x20, 0x00, 0x00, 0x02, 0x01, 0xFF, 0xFF]; // a length shorter than a header
    assert(detector.detect("x", headerlessV1(2) ~ garbage).score == 0, "a chain broken early");
    const broken = detector.detect("x", headerlessV1(3) ~ garbage);
    assert(broken.score > 0 && broken.score < detector.detect("x", headerlessV1(3)).score,
        "broken after three: less sure");
}

@("DltDetector: messages without storage header that cover the head win over a storage header inside them")
unittest
{
    BuildV1 carrier; // a file of DLT sent in the log: a storage header in its payload
    carrier.storage = false;
    carrier.payload = buildDltMessage();
    auto data = headerlessV1(1) ~ carrier.bytes() ~ headerlessV1(2);
    const d = new DltDetector().detect("tcp://h:3490", data);
    assert(d.variant == DltDetector.Variant.noStorageHeader && d.score > 0);

    import formats.plain_text : PlainTextDetector;

    ubyte[] garbage = [0x01, 0x02];
    const file = new DltDetector().detect("x", garbage ~ buildDltMessage());
    assert(file.variant == DltDetector.Variant.storageHeader && file.score > PlainTextDetector.fallbackScore,
        "garbage, then a storage header: still a file");
}

@("DltDetector.create: the variant without storage header splits messages without it, an unknown one is an error")
unittest
{
    import std.exception : assertThrown;

    auto detector = new DltDetector();
    assert(detector.variants() == [int(DltDetector.Variant.storageHeader), DltDetector.Variant.noStorageHeader]);
    auto stream = cast(DltFormat) detector.create(DltDetector.Variant.noStorageHeader, null);
    assert(!stream.hasStorageHeader && scanAll(stream, headerlessV2(3)).length == 3);
    assert((cast(DltFormat) detector.create(DltDetector.Variant.storageHeader, null)).hasStorageHeader);
    assertThrown(detector.create(2, null));
    assertThrown(detector.create(-1, null));
}

@("DltFormat.scanRecords: a record shorter than its own headers is skipped")
unittest
{
    // The length (4) doesn't cover the extended header (10) or the ECU ID (4) the flags announce
    auto shortExtended = buildDltMessage("ECU1", 1, 0, StandardHeader.Type.UseExtendedHeader, 1);
    auto shortEcuId = buildDltMessage("ECU1", 2, 0, StandardHeader.Type.WithEcuId, 2);
    auto good = buildDltMessage("ECU1", 3, 0, 0, 3, [0x42]);

    auto format = new DltFormat();
    assert(scanAll(format, shortExtended ~ good) == [shortExtended.length]);
    assert(scanAll(format, shortEcuId ~ good) == [shortEcuId.length]);
    assert(format.recordAt(shortExtended ~ good, 0).length == 0, "not a record to decode");

    auto streamed = new DltFormat(false);
    const stream = shortExtended[StorageHeader.sizeof .. $] ~ good[StorageHeader.sizeof .. $];
    assert(scanAll(streamed, stream) == [shortExtended.length - StorageHeader.sizeof]);
}

@("DltFormat columns: counter, session ID and message ID are shown as DLT viewers commonly show them")
unittest
{
    import std.algorithm : filter, map;
    import std.array : array;

    // docs/formats.md: hidden until turned on, under these titles
    auto hidden = new DltFormat().columns.filter!(c => !c.shownByDefault).array;
    assert(hidden.map!(c => c.id).array == ["counter", "session", "msgid"]);
    assert(hidden.map!(c => c.title).array == ["Cnt", "sId", "Msg"]);
    assert(appColumnId(new DltFormat().columns) == "app");
}

@("DltFormat.scanRecords: a length running past the end doesn't hide the records after it, in a growing file too")
unittest
{
    import formats.dlt.testing_utils : VerboseArgs;

    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
    auto msg3 = buildDltMessage("ECU1", 3, 0, 0, 3, [5]);
    auto broken = VerboseArgs().str("length too long").u32(7).record();
    broken[StorageHeader.sizeof + 2 .. StorageHeader.sizeof + 4] = [0xFF, 0xFF];
    const second = broken.length, third = broken.length + msg2.length;
    auto data = broken ~ msg2 ~ msg3;

    auto format = new DltFormat();
    assert(scanAll(format, data) == [0, second, third]);
    size_t[4] offsets;
    auto r = format.scanRecords(data, 0, offsets[], false);
    assert(offsets[0 .. r.count] == [0, second, third] && r.next == data.length, "no waiting for its rest");
    assert(format.recordAt(data, 0) == broken, "the row is cut where the scan cut it");
    assert(format.recordAt(data[0 .. second], 0) == broken, "so it is in the data up to the next record, as a row is read");

    // The last record is being written
    r = format.scanRecords(data[0 .. $ - 1], 0, offsets[], false);
    assert(offsets[0 .. r.count] == [0, second] && r.next == third);

    // No whole record after it yet: nothing tells that its length is wrong
    r = format.scanRecords(data[0 .. second + msg2.length - 1], 0, offsets[], false);
    assert(r.count == 0 && r.next == 0);

    // Two broken ones in a row
    r = format.scanRecords(broken ~ broken ~ msg2, 0, offsets[], false);
    assert(offsets[0 .. r.count] == [0, broken.length, 2 * broken.length]);
}

@("DltFormat.scanRecords: a record cut by the end of the data that holds DLT records waits for its rest")
unittest
{
    import formats.dlt.testing_utils : VerboseArgs;

    auto inner = buildDltMessage("ECU2", 1, 0, 0, 1, [1, 2, 3]);
    BuildV1 nonVerbose = { verbose: false, payload: cast(ubyte[]) [1, 0, 0, 0] ~ inner ~ inner ~ inner };
    BuildV1 noArguments = { payload: inner ~ inner ~ inner };
    // The first one: a piece of a DLT file sent in the log
    foreach (outer; [VerboseArgs().str("FLDA").raw(inner ~ inner ~ inner).str("FLDA").record(), nonVerbose.bytes, noArguments.bytes])
    {
        auto data = outer ~ buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
        auto format = new DltFormat();
        size_t[4] offsets;
        foreach (cut; 1 .. outer.length)
        {
            auto r = format.scanRecords(data[0 .. cut], 0, offsets[], false);
            assert(r.count == 0 && r.next == 0, "no record of what is inside it");
            r = format.scanRecords(data, r.next, offsets[], false);
            assert(offsets[0 .. r.count] == [0, outer.length]);
        }
    }
}

@("DltFormat.scanRecords: a length too long doesn't cover the records after it")
unittest
{
    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
    auto msg3 = buildDltMessage("ECU1", 3, 0, 0, 3, [5]);
    // Ends inside msg3: the data goes on after the broken record
    const sound = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3]);
    const tooLong = cast(int)(sound.length - StorageHeader.sizeof + msg2.length + 5);
    auto broken = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3], tooLong);
    auto data = broken ~ msg2 ~ msg3;
    const expected = [0, broken.length, broken.length + msg2.length];

    auto format = new DltFormat();
    assert(scanAll(format, data) == expected);
    size_t[4] offsets;
    const r = format.scanRecords(data, 0, offsets[], false);
    assert(offsets[0 .. r.count] == expected, "a growing file too");

    // Cut where the next record starts, the same for the scan and for every row
    assert(format.recordAt(data, 0) == broken);
    LogMessage!wchar msg, soundMsg;
    assert(format.decode(msg, format.recordAt(data, 0)));
    assert(format.decode(soundMsg, sound));
    assert(msg.payloadText == soundMsg.payloadText, "nothing of the next records in the payload");
}

@("DltFormat.scanRecords: a length too long cut shorter than its headers is skipped")
unittest
{
    // The flags announce an extended header, the next record starts where it should be
    auto msg2 = buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
    auto msg3 = buildDltMessage("ECU1", 3, 0, 0, 3, [5]);
    const tooLong = cast(int)(StandardHeader.sizeof + msg2.length + 5);
    auto broken = buildDltMessage("ECU1", 1, 0, StandardHeader.Type.UseExtendedHeader, 1, [], tooLong);
    auto data = broken ~ msg2 ~ msg3;

    auto format = new DltFormat();
    assert(scanAll(format, data) == [broken.length, broken.length + msg2.length]);
    assert(format.recordAt(data, 0).length == 0);
}

@("DltFormat.scanRecords: a length is trusted when the data ends or a header may follow")
unittest
{
    // A regression guard: it passed before the cut too, it fails if the cut is too eager
    auto msg = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3]);
    auto format = new DltFormat();

    // Nothing after the record, or the start of a header still being written
    foreach (tail; [cast(ubyte[]) [], cast(ubyte[]) "D", cast(ubyte[]) "DLT"])
        assert(format.recordAt(msg ~ tail, 0) == msg);

    // A length too short: the bytes after it hold no header, the record keeps its length
    auto good = buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
    auto data = msg ~ cast(ubyte[]) "garbage" ~ good;
    assert(format.recordAt(data, 0) == msg);
    assert(scanAll(format, data) == [0, msg.length + "garbage".length]);
}

@("DltFormat.scanRecords: a length too long is cut at a storage header of version 2")
unittest
{
    import formats.dlt.testing_utils : BuildV2, storageV2;

    BuildV2 b;
    auto v2 = storageV2("S", 1, 0) ~ b.bytes();
    const sound = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3]);
    const tooLong = cast(int)(sound.length - StorageHeader.sizeof + v2.length);
    auto broken = buildDltMessage("ECU1", 1, 0, 0, 1, [1, 2, 3], tooLong);
    auto data = broken ~ v2 ~ cast(ubyte[]) "tail";

    assert(scanAll(new DltFormat(), data) == [0, broken.length]);
}

@("DltFormat.scanRecords: a record of an unknown protocol version")
unittest
{
    // Version 3 with the bits of an extended header and a length too short for it in version 1
    const ubyte version3 = 3 << 5 | StandardHeader.Type.UseExtendedHeader;
    auto record = buildDltMessage("ECU1", 1, 0, version3, 1);

    // After a storage header it is taken for bytes of a payload: no such version exists
    assert(scanAll(new DltFormat(), record).length == 0);
    // A stream has no choice: the record is kept, the decoder says it can't show it
    assert(scanAll(new DltFormat(false), record[StorageHeader.sizeof .. $]) == [0]);
}

// ─── Protocol and storage header version 2 ──────────────────────────────────

version (unittest)
{
    import formats.dlt.testing_utils : BuildV2, sampleV2Message;

    ubyte[] storageHeaderV2(const(char)[] ecuId)
    {
        ubyte[] bytes = cast(ubyte[]) "DLT\x02".dup;
        bytes ~= [0, 0, 0, 0, 1, 0, 0, 0, 0];
        bytes ~= cast(ubyte) ecuId.length;
        return bytes ~ cast(const(ubyte)[]) ecuId;
    }
}

@("DltFormat.scanRecords: version 2 records with storage headers of both versions")
unittest
{
    BuildV2 b;
    b.ecuId = "ECU1";
    b.payload = [1, 2, 3];
    auto v2 = storageHeaderV2("STORAGE") ~ b.bytes(); // a storage header of 21 bytes
    auto v1Storage = cast(ubyte[]) buildDltMessage("ECU1", 1, 0, 0, 1)[0 .. StorageHeader.sizeof] ~ b.bytes();
    auto v1 = buildDltMessage("ECU1", 2, 0, 0, 2, [4]);
    auto data = v2 ~ v1 ~ v1Storage ~ v2;

    auto format = new DltFormat();
    const offsets = [0, v2.length, v2.length + v1.length, v2.length + v1.length + v1Storage.length];
    assert(scanAll(format, data) == offsets);
    foreach (i, offset; offsets)
        assert(format.recordAt(data, offset).length == [v2, v1, v1Storage, v2][i].length);
}

@("DltFormat.scanRecords: version 2 records without storage header")
unittest
{
    BuildV2 b;
    b.payload = [9];
    auto data = sampleV2Message ~ b.bytes() ~ sampleV2Message;
    assert(scanAll(new DltFormat(false), data) == [0, 71, 71 + b.bytes().length]);
}

@("DltFormat.scanRecords: a version 2 record shorter than its header is skipped")
unittest
{
    BuildV2 broken;
    broken.ecuId = "ECU1";
    broken.length = 9; // ends inside the ECU ID
    BuildV2 good;
    auto data = storageHeaderV2("S") ~ broken.bytes() ~ storageHeaderV2("S") ~ good.bytes();

    const second = storageHeaderV2("S").length + broken.bytes().length;
    assert(scanAll(new DltFormat(), data) == [second]);
}

@("DltDetector: a version 2 storage header at the start is certain")
unittest
{
    BuildV2 b;
    assert(new DltDetector().detect("x.log", storageHeaderV2("ECU1") ~ b.bytes()).score == 1.0f);
}

@("DltFormat.scanRecords: a version 2 record with reserved values is kept and shown as invalid")
unittest
{
    import std.algorithm : canFind;

    auto reserved = sampleV2Message.dup;
    reserved[0] |= 0x03; // CNTI 3: the length is right, the content unknown
    auto data = storageHeaderV2("S") ~ reserved ~ storageHeaderV2("S") ~ sampleV2Message;

    auto format = new DltFormat();
    const first = storageHeaderV2("S").length + reserved.length;
    assert(scanAll(format, data) == [0, first]);

    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 0)));
    assert(msg.payloadText.canFind("invalid"w) && msg.payloadText.canFind("2"w));
}

@("findNextStorageHeader: a pattern not followed by a message of a known version is not a header")
unittest
{
    ubyte[] garbage = cast(ubyte[]) "text DLT\x02".dup ~ new ubyte[](9) ~ cast(ubyte[])[0, 0xE0, 0, 0, 0]
        ~ cast(ubyte[]) "DLT\x01".dup ~ new ubyte[](12) ~ cast(ubyte[])[0xE0, 0, 0, 4, 0, 0];
    assert(findNextStorageHeader(garbage).length == 0);
    assert(new DltDetector().detect("x.log", garbage).score == 0);

    auto msg = buildDltMessage("ECU1", 1, 0, 0, 1, [0x42]);
    auto data = garbage ~ msg;
    assert(findNextStorageHeader(data).ptr == &data[garbage.length]);

    // A header cut by the end of the data may still be one
    auto cut = garbage ~ msg[0 .. StorageHeader.sizeof];
    assert(findNextStorageHeader(cut).length == StorageHeader.sizeof);
}

@("DltFormat: a TransferringFormat, tells a message of a file sent in the log at its offset")
unittest
{
    import formats.dlt.testing_utils : VerboseArgs;

    const usual = buildDltMessage();
    const data = usual ~ VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
    const format = cast(const(TransferringFormat)) new DltFormat();
    assert(format !is null);
    assert(format.marksOf(data, 0) == RecordMark.none && format.transferOf(data, 0).kind == TransferKind.none);
    const m = format.transferOf(data, usual.length);
    assert(format.marksOf(data, usual.length) == RecordMark.transfer && m.kind == TransferKind.end && m.serial == 7);
}

@("DltFormat.marksOf: a part, a message of a transfer, a usual record, in either version")
unittest
{
    import formats.dlt.header_v2 : ContentInfo;
    import formats.dlt.testing_utils : BuildV2, VerboseArgs, storageV2;

    const format = new DltFormat();
    ubyte marks(const(ubyte)[] record) => format.marksOf(record, 0);

    assert(marks(VerboseArgs().str("1/2: he").record()) == RecordMark.part);
    assert(marks(VerboseArgs(false).str("2/2: llo").record()) == RecordMark.part, "little-endian");
    assert(marks(VerboseArgs().str("FLFI").u32(7).str("FLFI").record()) == RecordMark.transfer);
    assert(marks(VerboseArgs().str("a text").record()) == RecordMark.none);
    {
        import std.array : replicate;
        import formats.dlt.parts : dltPieceLimits;

        const cut = "a".replicate(dltPieceLimits[$ - 1]);
        assert(marks(VerboseArgs().str(cut).record()) == RecordMark.part, "a piece cut at the limit");
        assert(marks(VerboseArgs().str(cut[0 .. $ - 1] ~ "\n").record()) == RecordMark.none, "a whole one");
        assert(marks(VerboseArgs().str(cut ~ "a").record()) == RecordMark.none, "over the limit");
    }
    assert(marks(VerboseArgs().str("FLFI").u32(7).record()) == RecordMark.none, "two arguments");
    assert(marks(buildDltMessage()) == RecordMark.none, "not verbose");

    BuildV2 part;
    part.appId = "APP1";
    part.ctxId = "CTX1";
    part.numberOfArguments = 1;
    part.payload = VerboseArgs(false).str("1/3: a").bytes;
    assert(marks(storageV2("ECU1", 1, 0) ~ part.bytes()) == RecordMark.part, "version 2");
    BuildV2 transfer = part;
    transfer.numberOfArguments = 3;
    transfer.payload = VerboseArgs(false).str("FLFI").u32(7).str("FLFI").bytes;
    assert(marks(storageV2("ECU1", 1, 0) ~ transfer.bytes()) == RecordMark.transfer, "version 2");
}

@("DltFormat: non-verbose messages decoded by the FIBEX of the format, if it has one")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu, valuePdu;
    import formats.dlt.testing_utils : BuildV1, bytesOf;

    const fibex = parseFibex(fibexOf(textPdu("P_T", "Free size:") ~ valuePdu("P_U16", "S_UINT16", 2),
            logFrame("ID_11", "APP1", "CON1", "P_T", "P_U16")));
    BuildV1 r;
    r.extended = false;
    r.payload = bytesOf(11u) ~ bytesOf(cast(ushort) 42);
    const record = r.bytes();

    LogMessage!wchar msg;
    assert(new DltFormat(true, fibex).decode(msg, record));
    assert(msg.payloadText == "Free size: 42"w, "described by the FIBEX");
    // A regression guard: a format without FIBEX shows the message as before
    assert(new DltFormat().decode(msg, record));
    assert(msg.payloadText == "[11] 002A |.*"w, "no FIBEX: the ID and the bytes");
}

@("withFibex: the same storage header choice, decoding by the FIBEX given or by none")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
    import formats.dlt.testing_utils : BuildV1, bytesOf;
    import formats.plain_text : PlainTextFormat;

    const fibex = parseFibex(fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")));
    BuildV1 r;
    r.extended = false;
    r.payload = bytesOf(3u);
    const record = r.bytes();

    assert(takesFibex(new DltFormat()) && !takesFibex(new PlainTextFormat()));
    auto described = cast(DltFormat) withFibex(new DltFormat(true), fibex);
    assert(described !is null && described.hasStorageHeader && described.fibex is fibex);
    LogMessage!wchar msg;
    assert(described.decode(msg, record) && msg.payloadText == "Started"w);

    auto stream = cast(DltFormat) withFibex(new DltFormat(false), fibex);
    assert(!stream.hasStorageHeader, "a stream stays a stream: the records are split the same way");

    auto plain = cast(DltFormat) withFibex(described, null);
    assert(plain.fibex is null && plain.decode(msg, record) && msg.payloadText == "[3]"w);
    assert(withFibex(new PlainTextFormat(), fibex) is null, "a format that takes no FIBEX");
}

@("DltDetector: media files and other binary data, whose first bytes pass for headers, are no messages without storage header")
unittest
{
    auto detector = new DltDetector();
    ubyte[] box(uint size, string type)
    {
        return bytesOf(size) ~ cast(ubyte[]) type.dup ~ new ubyte[size - 8];
    }

    // A video: the sizes of its boxes stand where the length of a message is, the first byte is 0
    assert(detector.detect("x.mp4", box(24, "ftyp") ~ box(8, "free") ~ box(0x2000, "mdat")[0 .. 100]).score == 0);

    foreach (at; [1, 2, 3])
    {
        auto data = headerlessV2(3);
        data[at] |= 0x80; // no version of the protocol has flags there yet
        assert(detector.detect("x", data).score == 0);
    }

    BuildV1 b;
    b.storage = false;
    b.appId = "A\0B\xFF"; // no ID: a text, zeros only after it
    assert(detector.detect("x", b.bytes() ~ b.bytes() ~ b.bytes()).score == 0);
    b.appId = "AB\0\0";
    b.ctxId = "\0\0\0\0";
    b.ecuId = "ECU\0";
    assert(detector.detect("x", b.bytes() ~ b.bytes() ~ b.bytes()).score > 0, "a short one, an empty one");
    b.ecuId = "\x01\x02";
    assert(detector.detect("x", b.bytes() ~ b.bytes() ~ b.bytes()).score == 0);

    b.ecuId = "ECU1"; // messages without the extended header: told by the flags of what they have
    b.extended = false;
    assert(detector.detect("x", b.bytes() ~ b.bytes() ~ b.bytes()).score > 0);
}

@("DltDetector: text in UTF-16 without a byte order mark is no DLT")
unittest
{
    import std.array : replicate;
    import log_core.text_encoding : TextEncoding, utf16Bytes;

    auto detector = new DltDetector();
    foreach (line; ["2024-05-12 10:00:24 INFO Timeout: Start\r\n", "Error: ok\nError: net\n", "0123\n"])
        foreach (count; [1, 3, 50])
            foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
                assert(detector.detect("x.log", utf16Bytes(line.replicate(count), encoding)).score == 0, line);
}

@("DltDetector: a file whose start is cut in a record is still one with storage headers")
unittest
{
    import std.conv : to;

    ubyte[] log;
    uint noise = 1;
    foreach (i; 0 .. 600)
    {
        BuildV1 b;
        b.storageSeconds = 1_700_000_000 + i;
        b.storageMicroseconds = i * 1373;
        b.counter = cast(ubyte) i;
        b.extended = b.verbose = false;
        b.withTimestamp = true;
        b.timestamp = i * 977;
        foreach (_; 0 .. 20 + i % 40)
        {
            noise = noise * 1_103_515_245 + 12_345;
            b.payload ~= cast(ubyte)(noise >> 16);
        }
        log ~= b.bytes();
    }
    foreach (cut; 1 .. 400)
        assert(new DltDetector().detect("x.dlt", log[cut .. $]).variant == DltDetector.Variant.storageHeader, cut.to!string);

    // Digits pass for headers of version 1 with IDs of text
    ubyte[] digits;
    foreach (i; 0 .. 600)
    {
        BuildV1 b;
        b.payload = cast(ubyte[]) (i * 7_654_321L).to!string.dup ~ cast(ubyte[]) " 0123 4567 89 5\0".dup;
        digits ~= b.bytes();
    }
    foreach (cut; 1 .. 400)
        assert(new DltDetector().detect("x.dlt", digits[cut .. $]).variant == DltDetector.Variant.storageHeader, cut.to!string);
}

@("DltDetector: a stream whose last message holds records with storage headers is still one without them")
unittest
{
    import std.conv : to;

    ubyte[] sent; // a piece of a DLT file
    foreach (i; 0 .. 40)
        sent ~= BuildV1().bytes();
    BuildV1 own;
    own.storage = false;
    auto carrier = own;
    carrier.payload = sent;
    foreach (before; [2, 3, 6])
    {
        ubyte[] stream;
        foreach (_; 0 .. before)
            stream ~= own.bytes();
        const length = stream.length + 600;
        stream ~= carrier.bytes();
        foreach (head; [stream, stream[0 .. length]])
            assert(new DltDetector().detect("x", head).variant == DltDetector.Variant.noStorageHeader, before.to!string);
    }
}
