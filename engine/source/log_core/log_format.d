//! What a log format is to the rest of the program: LogFormat (records of bytes, their
//! decoding) and what more a format may tell of its records (MarkedFormat, PartedFormat,
//! TransferringFormat, TimedFormat, ScanTimedFormat, DatedFormat, UnfinishedRecordFormat), with the columns of the table it declares (ColumnInfo), FormatDetector with what
//! it tells of a format (FormatInfo, Detection), and the format a file was opened with
//! (FormatChoice).
module log_core.log_format;

import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import log_core.text_encoding : TextEncoding;
import utils.tr_text : TrText, TrTextException;

//! Why a log could not be given a format: no format knows its data (`unrecognized`), or the
//! format asked for does not read it (`unreadable`). What the user can do about it differs from
//! a failure of the system (no file, no right): choose a format by hand.
class FormatException : TrTextException
{
    enum Kind : ubyte
    {
        unrecognized, //< detection found no format
        unreadable, //< the format asked for can't be made of the data
    }

    Kind kind;

    this(Kind kind, TrText text, string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(text, file, line);
        this.kind = kind;
    }
}

//! What a column of the log table shows and how
enum ColumnKind : ubyte
{
    Time, // core time: microseconds (since the epoch or boot, see timeKind)
    Level, // core level
    Payload, // core payload, always the last column
    Text, // text of a field
    Integer, // number of a field
    Hex, // number of a field, shown in hex
    Duration, // number of a field, in 1/unitsPerSecond of a second
    Enum, // number of a field, shown as labels[number]
}

//! @returns the name of a kind of column as a tool or a program writes it: lower case ("duration")
string columnKindName(ColumnKind kind) pure @safe
{
    import std.conv : to;
    import std.uni : toLower;

    return kind.to!string.toLower;
}

@("columnKindName: the name of a kind of column, lower case")
unittest
{
    assert(columnKindName(ColumnKind.Time) == "time" && columnKindName(ColumnKind.Duration) == "duration");
}

//! @returns how ColumnInfo.lineStart writes the column `id` that is no text one (the time, the level): the one place of
//!   it for who writes the start of a line and for the key of the kind of a log (layoutKey). Kept by the settings: not to be changed
string lineStartOf(string id) pure nothrow @safe
{
    return "{" ~ id ~ "}";
}

//! A column of the log table, as declared by a format. How it looks (its
//! width) is up to the style of the table, by the id of the format and the
//! column (resources/table.css).
struct ColumnInfo
{
    string id; // stable: the layouts in the settings and the style refer to it
    string title;
    ColumnKind kind;
    int field = -1; // LogMessage field for the field kinds
    // Time: the kind of the times of its records, how they are shown: a time of another kind is none to what reads
    // the log by time, with no error. Duration: None, or SinceBoot for a time since the device started
    TimeKind timeKind;
    long unitsPerSecond; // Duration
    string[] labels; // Enum
    bool byLevel; // the cell is colored by the level of its record (an HTTP status)
    string hint; // the full name of a short title ("Session ID" of "sId"), not translated; "": the title says it all
    bool shownByDefault = true; // shown in a table until the user's layout of the format says otherwise
    string[2][] aliases; // Enum: other names of its labels a filter takes too, [name, label] (["CONTROL", "CTRL"])
    //! Of a column each log tells (TemplateDetector): what a line begins with up to it, with it.
    //! The id alone doesn't tell it: "c2" of another log is another column. "": the id does. Stable: compared
    //! as it is with the one kept by the filters of the settings and the files, and by the column layouts and the pinned
    //! searches (layoutKey)
    string lineStart;
    bool isApp; // names the app that wrote the record (an application of DLT, a tag of logcat): one column at most
    //! The records are counted by its value for the File Info page (domain/index/statistics_counts), and can be filtered by it
    //! there. Of the kind Text or Enum only, maxStatisticsColumns of a format at most, and only of a format that has a column of
    //! the level: without one nothing is counted
    bool inStatistics;
    string noneText; // Text: what the format writes for a record without the value ("-"), besides no text at all

    //! @returns true if the column shows a field, not the core
    bool isField() const pure nothrow @nogc @safe
    {
        return kind >= ColumnKind.Text;
    }
}

//! @returns the id of the column of `columns` that names the app that wrote a record (ColumnInfo.isApp), null for none
string appColumnId(const(ColumnInfo)[] columns) pure nothrow @nogc @safe
{
    foreach (ref column; columns)
        if (column.isApp)
            return column.id;
    return null;
}

@("appColumnId: the column marked as the app, null for a log without one")
unittest
{
    const columns = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("tag", "Tag", ColumnKind.Text, 0, isApp: true)];
    assert(appColumnId(columns) == "tag");
    assert(appColumnId(columns[0 .. 1]) is null);
}

//! Result of LogFormat.scanRecords()
struct ScanResult
{
    size_t count; // record offsets written
    size_t next; // offset to continue scanning from
}

//! A log format: splits bytes into records and decodes them.
//!
//! A format knows nothing about files: it gets the bytes of a ByteSource and
//! works with offsets in them. Its methods are called at once from the UI
//! thread, the indexing thread (scanRecords for the offset index) and the many
//! threads of a filter or a search (utils/parallel_scan), so an instance must
//! not change after creation.
interface LogFormat
{
    //! What the user and the settings know the format by (its id, name and badge): the
    //! info of its detector, the same for every variant and encoding
    FormatInfo info() const pure nothrow @nogc;

    //! Columns of the log table, in the order shown; Payload is the last one
    const(ColumnInfo)[] columns() const pure nothrow @nogc;

    //! @brief Finds records in data[from .. $] and writes their offsets.
    //! Stops when `offsets` is full, at the end of the data, or after skipping
    //! a long run of bytes that are not records, so the caller gets control
    //! back regularly (to check for cancellation). Call again from `next`.
    //! @param final_ - the source ended, no byte will ever come (ByteSource.State.ended): a
    //! record cut by the end is let out, taken as it is where the format can tell a
    //! record by its end alone (a text line), else dropped. Otherwise (a file, a stream that
    //! is connected) scanning stops before it (next is its start) and it is found by a later
    //! call, once its rest has arrived.
    //! @returns the number of offsets written and where to continue;
    //! with final_ the data is done once next == data.length
    //!
    //! `data` may be a window of the file, not the whole of it (domain/index/scan_window). Then the offsets
    //! and `next` are those of `data`, and a format keeps to two things. It takes a `from` near the start of
    //! its data (0, or below the size of its file header) for the start of the file: a window starts
    //! ScanWindow.lead bytes before `from` unless `from` is nearer the start, so it is true. And it
    //! decides about a record by the bytes after it as a file that grows gives them (`final_` false): the
    //! end of a window is no end of the file
    ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc;

    //! @returns the bytes of the record starting at `offset` (as found by
    //! scanRecords), or an empty slice if there is no record there.
    //! @param data - ends no further than the next record starts, where the caller knows it: a record whose own
    //!   length goes on past the end of `data` may be given up to that end
    const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc;

    //! @brief Decodes a record returned by recordAt(). With `msg.needsPayload` false it may leave the payload empty, but the
    //! fields, the time and the level are the same, those read from the payload too
    //! @returns false if the bytes are not a valid record
    bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc;
}

//! What a record is to a message its writer cut with no mark: at a limit of its text, the
//! next record of the writer going on with it (a piece). Told for the records of one text
enum PieceKind : ubyte
{
    unknown, // not told: whose it is is not known
    other, // a record of the writer not of one text: it goes on with no cut piece
    text, // a record of one text: it may go on with a cut piece of its writer
    cut, // a record of one text cut at its writer's limit: the next one of the writer goes on
}

//! What a record is as a part of a message its writer cut: into numbered parts ("1/2: ...",
//! "2/2: ..."), into pieces at a limit of its text (PieceKind), or into ranges of its bytes, as
//! PartedFormat.partOf tells it
struct RecordPart
{
    enum long noTime = long.min;

    ubyte[16] sender; // who wrote it: the parts of a message come from one writer
    uint number; // 1-based; 0: the record is not a numbered part
    uint count; // of the parts of the message
    uint counter; // the writer's message counter of the record (0 without one)
    uint nextCounter; // the counter the next part has: they follow one by one
    PieceKind piece; // what it is to a message cut at a limit
    // a piece: when its writer wrote it; a format with ranges: when the record was captured,
    // a range or not. In ns of that clock
    long time = noTime;
    uint room; // a cut piece: the bytes its writer left under the limit not to cut a character
    uint firstCharLength; // a piece of text: the bytes of its first character
    LogLevel level; // a piece: the level of the record (the pieces of a message have one)
    // A range: bytes of a message cut into ranges of its data (a fragment of an IP packet, a
    // segment of SOME/IP-TP), which come in any order; `sender` the key its ranges share,
    // `time` when it was captured
    bool isRange;
    bool rangeLast; // nothing follows it in the message
    // The sender's next message may have the same key (SOME/IP-TP without session handling): a
    // second range at the start then begins a new message
    bool rangeKeyRepeats;
    uint rangeAt; // where its bytes are in the message
    uint rangeLength; // of them, as captured

    //! @returns true if the record is a numbered part of a message
    bool isPart() const pure nothrow @nogc @safe
    {
        return number != 0;
    }
}

//! What a record may be besides a record of its own, by a look at a few of its bytes
//! (MarkedFormat.marksOf): bits
enum RecordMark : ubyte
{
    none = 0,
    part = 1, // a part of a message (numbered, a piece, a range): PartedFormat.partOf tells
    transfer = 2, // a message of a file sent in the log: TransferringFormat.transferOf tells
}

//! A format some of whose records may be more than records of their own (PartedFormat,
//! TransferringFormat, which are MarkedFormats too): the index asks it of every record
//! once, as the offset index grows, and the full question only of the records marked.
//! Asked of a format by a cast; immutable like the LogFormat it is.
interface MarkedFormat
{
    //! @returns the RecordMark bits of what the record at `offset` of the data (as
    //! scanRecords found it) may be: an unset bit rules it out surely, a set one leaves
    //! it to the full question (but for a record going on with a piece cut at a limit,
    //! which has no mark: PartedFormat.partOf). Asked of every record: keep it cheap, one
    //! look for all
    ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc;
}

//! The most parts the index joins into one record: what PartedFormat.decodeParts gets at most
enum uint maxJoinedParts = 64;

//! A LogFormat whose writers may cut a long message into numbered parts, into pieces at a
//! limit of its text or into ranges of its bytes, written as records of their own: the index
//! joins them into one record (domain/index/part_joiner). It marks the records that may be
//! such parts (MarkedFormat). Asked of a format by a cast; immutable like the LogFormat it is.
interface PartedFormat : MarkedFormat
{
    //! @returns what the record at `offset` of the data (as scanRecords found it) is as
    //! a part: a numbered one, a range (RecordPart.isRange), or what it is to a piece cut at a
    //! limit (RecordPart.piece, with its sender); RecordPart.init if whose it is is not known.
    //! Asked of the records marked RecordMark.part, of every record while a cut piece waits for
    //! the next (PartJoiner.followsPieces: what goes on with it has no mark), and of some while
    //! a message of ranges is open: a format with ranges gives the time of any record then
    RecordPart partOf(const(ubyte)[] data, size_t offset) const nothrow @nogc;

    //! @brief Decodes the parts of one message (as recordAt gives them, maxJoinedParts at most,
    //! in the order of the file, the head first) into one record: of numbered parts and pieces
    //! the fields of the first and the texts of all; ranges came in any order, the format lays
    //! them out by their places. Its time is the time
    //! of the first part (TimedFormat.timeOf of it): the time summary of the index takes a
    //! joined message by its head. With `msg.needsPayload` false it may leave the payload empty, as LogFormat.decode: the
    //! fields, the time and the level are the same, those read from the payload too
    //! @returns false if the first part is not a valid record
    bool decodeParts(ref LogMessage!wchar msg, const(ubyte[])[] parts) const nothrow @nogc;
}

//! A LogFormat that tells the time of a record without decoding it, for the time summary the
//! index builds as it loads the records (domain/index/time_summary), asked of every record: a short reader of the
//! time, no decoding. Every format with a Time column is
//! one (the contract test of formats/registry); one of none may be (every text format is),
//! and is asked nothing: the index asks a format with a Time column only. Asked of a format
//! by a cast; immutable like the LogFormat it is.
interface TimedFormat
{
    //! @returns true and in `ns` and `kind` what decode puts into LogMessage.timeNs and
    //!   timeKind of the record at `offset` of the data (as scanRecords found it); false if
    //!   decode gives it no time (TimeKind.None). An unset time (a moment of 0, timeSet) is given
    //!   as decode gives it: Records.timeOf leaves it out. Asked of every record of a log whose summary
    //!   is asked for, in parallel: keep it cheap
    bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc;
}

//! A TimedFormat that reads the time of a line to tell whether a record starts there, and gives it with the records
//! found: a time read again would nearly double the load. A format whose times have no date (LocalNoDate) must be
//! one: the index counts their days as the log loads (domain/index/counted_periods); one whose times have no year is a
//! DatedFormat or gives them so. Every text format is
interface ScanTimedFormat : TimedFormat
{
    //! No time, in the times scanTimes writes
    enum long noTime = long.min;

    //! @brief scanRecords, with the time of each record
    //! @param times - as long as `offsets`: what timeOf gives of each record found; noTime where it gives none, or one of
    //!   another kind than that of the first Time column
    ScanResult scanTimes(const(ubyte)[] data, size_t from, size_t[] offsets, long[] times, bool final_) const nothrow @nogc
    in (times.length == offsets.length);
}

//! A TimedFormat that shows the date of a record without reading its time. The year of a log whose dates have none
//! (LocalNoYear) may turn only where the date changes, so the index reads the times of those records only: each time read
//! would make the load many times slower
interface DatedFormat : TimedFormat
{
    //! A key: the record has no time of the kind of the first Time column (its date has a year, it has no time)
    enum ulong noDate = ulong.max;

    //! @returns false if dateKeysOf tells nothing of any record: the times are read as ScanTimedFormat gives them
    bool givesDateKeys() const pure nothrow @nogc;

    //! @brief Tells the dates of the records at `offsets` of the data (as scanRecords found them) as keys: two records with a
    //! time and one key are of one date, and their times of the kind of the first Time column. 0: not told, the time is to
    //! be read; noDate. The key of a record with no time means nothing else. Cheap: asked of every record as the log loads
    void dateKeysOf(const(ubyte)[] data, scope const(size_t)[] offsets, scope ulong[] keys) const nothrow @nogc
    in (keys.length == offsets.length);
}

//! A LogFormat whose last record can be read before its end is known: scanRecords stops before it, since the lines still to
//! come may go on with it, yet all of it but the payload is final (an unfinished record, domain/index/record_store). Not asked of
//! a MarkedFormat: what a part or a message of a transfer is to the others is told once, of a whole record. Asked of a
//! format by a cast, which tells no more than that it may answer: every text format does, one of a line a record always
//! by 0. Immutable like the LogFormat it is.
interface UnfinishedRecordFormat
{
    //! @brief How far the unfinished record can be read now. scanRecords, given the data up to there and `final_`, finds that
    //! one record. The record cut there and the whole one, whatever comes after, start at one place and have one time, level
    //! and fields; the payload of the whole one begins with that of the part. Only an end mark of the log ("]",
    //! "</log4j:events>") written over by what comes takes back what was told: the end may be an earlier one then. That
    //! the part ends with a line break is not promised. Asked once a pass, not of every record
    //! @param data - up to the end of what the source has: not a window short of it. It may begin amid the log, as that
    //!   of scanRecords (domain/index/scan_window): only one from the start of the log has its byte order mark
    //! @param offset - where in `data` scanRecords stopped without `final_`, finding nothing and passing nothing over
    //! @returns the end of the part to read, counted in `data` as `offset` is; 0: nothing of it can be read yet, or
    //!   never: the format shows whole records only
    size_t shownEnd(const(ubyte)[] data, size_t offset) const nothrow @nogc;
}

//! What a record is to a file its writer sends in the log (TransferringFormat.transferOf)
enum TransferKind : ubyte
{
    none, // not a message of a transfer
    start, // the file: its name, size, date, packets
    data, // a packet of its bytes
    end, // the last packet was sent
    error, // the file can't be sent: with its serial, or none when it could not be read
}

//! A message of a file sent in the log. The texts and bytes are slices of the data the
//! record was read from.
//!
//! What the catalog of the index (domain/index/transfers) takes of the messages, whatever
//! the protocol: the messages of one transfer have one serial, a start opens a transfer
//! (another start of the serial leaves the one before as it is), a packet or an end goes to
//! the newest open transfer of its serial (a packet of none opens one: the log began during
//! the transfer), an error closes it as failed (one without a serial, or of none open, is a
//! failed transfer of its own), packets are numbered from 1 and the file is read from those
//! that came in turn. A protocol of other rules needs them in the catalog first.
struct TransferMessage
{
    TransferKind kind;
    bool hasSerial; // the transfer it belongs to is known: all but an error without a file
    uint serial; // of the file: the messages of one transfer have the same

    // start, an error with a file (name alone for an error without one)
    const(char)[] name;
    ulong size; // bytes
    const(char)[] date; // as the writer wrote it
    uint packets;
    uint bufferSize; // the bytes of a packet, the last one may have fewer

    // data
    uint packet; // 1-based
    const(ubyte)[] bytes;

    // error
    long error; // the code of the writer
    long osError; // errno of its system, negative
}

//! A LogFormat whose writers may send files as records of the log (the file transfer of
//! DLT): the index keeps a catalog of them (domain/index/transfers). It marks the
//! records that may be messages of a transfer (MarkedFormat). Asked of a format by a
//! cast; immutable like the LogFormat it is.
interface TransferringFormat : MarkedFormat
{
    //! @returns what the record at `offset` of the data (as scanRecords found it) is to a
    //! transfer: kind none if it is not a message of one. Asked only of the records
    //! marked RecordMark.transfer
    TransferMessage transferOf(const(ubyte)[] data, size_t offset) const nothrow @nogc;
}

//! How well some bytes fit a format
struct Detection
{
    float score = 0; // 0 - not this format, 1 - certainly this format
    int variant; // format-specific, passed to FormatDetector.create()
    string lineTemplate; // of a TemplateDetector: how the lines are written, passed to createBy()
}

//! What the user and the settings know a format by
struct FormatInfo
{
    string id; // stable, saved in the settings: never change it
    string name; // shown to the user, e.g. "Android logcat"
    string shortName; // three capital letters, e.g. "ADB": the badge of a file
    // FormatDetector.create reads more of the head than the variant tells (the interfaces of a
    // capture): a format created with no head decodes less, so a document opened empty is opened
    // anew once its first bytes confirm the choice (domain/log_document)
    bool readsHead;
    // Reads any text, so that it fits a log says little of the log, the less the fewer lines there are (registry.linesToTell)
    bool readsAnyText;
    // Each log tells its columns (TemplateDetector): no two logs need have the same ones, so nothing about them is
    // known by the id alone (column_layout.layoutKey, registry.formatColumns)
    bool columnsByLog;
    // Its records can be decoded by a file of descriptions (FormatChoice.descriptions, registry.withDescriptions)
    bool takesDescriptions;
}

//! Where the format choice a log is opened with comes from. With a choice that is not set the format is detected,
//! whatever the origin
enum ChoiceOrigin : ubyte
{
    given, //< a finding's, or that of the document it is opened anew in place of: taken as it is, for the numbers of
           //< its records to hold; one that can't read the log gives way to detection
    remembered, //< from the last time: as given, but the variant of a text format is told again by its lines
                //< (registry.withVariantOf)
    picked, //< by the user (its id only): the variant and the encoding are the log's, no other stands in
    detected, //< detected before: the document it is opened anew in place of was (its first bytes
              //< telling the format, or not), as a choice chosen stays chosen
}

//! The format a file was opened with, to open it the same way again:
//! the detector (FormatInfo.id), the variant it created, the encoding of
//! the text it read and the template of its lines
struct FormatChoice
{
    string id; // empty: none, the format is to be detected (with descriptions still: toDetect)
    int variant;
    TextEncoding encoding; // of a text format; utf8 for a binary one
    // The file (or folder) of the descriptions the records are decoded by, empty for none:
    // a FIBEX for DLT or a packet capture (formats/registry: withDescriptions)
    string descriptions;
    // How the lines are written, of a format whose columns the log tells (TemplateDetector); empty for the others
    string lineTemplate;

    //! No format: it is to be detected, and its records decoded by `descriptions` if it takes any
    static FormatChoice toDetect(string descriptions) pure nothrow @nogc @safe
    {
        FormatChoice none;
        none.descriptions = descriptions;
        return none;
    }

    bool isSet() const pure nothrow @nogc @safe
    {
        return id.length != 0;
    }
}

//! What a change of the format choice of a document asks of it (formatChangeOf)
enum FormatChange : ubyte
{
    none, //< the same choice
    decoding, //< the same records, decoded another way: the views are built again
    records, //< other records: the file is read anew, its records numbered anew
}

//! @brief What changing the format choice of a document `from` to `to` asks of it. The records
//! a format splits the data into, joins the parts of and catalogs the files of are told by its
//! id, variant, encoding and template of lines; its descriptions change the decoding only, not the records nor
//! their time (TimedFormat): a format that takes them must keep them so (formats/registry,
//! withDescriptions). The descriptions are compared by their path: `none` doesn't tell their
//! content is the same (a FIBEX written again at its path), so loading descriptions again
//! replaces the format all the same
FormatChange formatChangeOf(const FormatChoice from, const FormatChoice to) pure nothrow @nogc @safe
{
    if (!from.isSet || from.id != to.id || from.variant != to.variant || from.encoding != to.encoding
        || from.lineTemplate != to.lineTemplate)
        return FormatChange.records;
    return from.descriptions == to.descriptions ? FormatChange.none : FormatChange.decoding;
}

//! Recognises one log format by the start of the data
interface FormatDetector
{
    //! The format this detector recognises
    FormatInfo info() const pure nothrow @nogc;

    //! @param path - name of the source, a hint only (its extension)
    //! @param head - the first bytes of the data
    Detection detect(string path, const(ubyte)[] head) const;

    //! @brief Creates the format for a detected variant. `head` (empty for a log that has no bytes
    //! yet) may change how records are decoded (FormatInfo.readsHead), never how the data is split
    //! into records: a format created with no head splits the data as one created with it. Of a
    //! TemplateDetector: the format with no template, a record a line; createBy makes the one to read by
    LogFormat create(int variant, const(ubyte)[] head) const;

    //! Every variant create() takes: the columns of a format are those of
    //! all its variants (the layout of the columns is kept per format), but of a TemplateDetector,
    //! whose columns each log tells
    const(int)[] variants() const pure nothrow;
}

//! Whether a log has the lines to detect its format again by
enum LinesToTell
{
    tooFew, //!< not yet: too few to find columns by, or columns found already, which only `enough` lines tell better
    early, //!< more may tell another one, but the log shows no columns and has lines to look for them: worth a try if no more come
    enough, //!< more tell nothing new: lines enough, all the bytes detection looks at, or a format with signs of its own
}

//! A detector of a format whose columns are not known beforehand: the log tells them, as a template of its
//! lines, kept in the choice so that the log is opened with the same columns again. Asked of a detector by a cast
interface TemplateDetector : FormatDetector
{
    //! @brief Creates the format by the template of a detection or of a choice; create() makes the one with none
    //! @param lineTemplate - Detection.lineTemplate; empty: none is known
    //! @param head - the lines the template is checked by; empty: not checked (a log that has no bytes yet, a
    //!   template just told by them)
    //! @throws FormatException (unreadable) if `lineTemplate` is no template, or the whole lines of `head` are not
    //!   written so, or it is empty and `head` is not
    LogFormat createBy(string lineTemplate, const(ubyte)[] head) const;

    //! @param columnsFound - the log is shown by a template already
    //! @param head - all the lines there are, in UTF-8
    //! @returns whether they are enough to tell a template by, or to try
    LinesToTell linesToTell(bool columnsFound, const(ubyte)[] head) const;
}

@("formatChangeOf: the descriptions change the decoding only, the id, variant, encoding or template the records")
unittest
{
    const dlt = FormatChoice("dlt");
    FormatChoice described = dlt;
    described.descriptions = "/fibex/ecu.xml";
    FormatChoice other = described;
    other.descriptions = "/fibex/other.xml";

    assert(formatChangeOf(dlt, dlt) == FormatChange.none);
    assert(formatChangeOf(described, described) == FormatChange.none);
    assert(formatChangeOf(dlt, described) == FormatChange.decoding, "a FIBEX loaded");
    assert(formatChangeOf(described, dlt) == FormatChange.decoding, "a FIBEX dropped");
    assert(formatChangeOf(described, other) == FormatChange.decoding, "another FIBEX");

    assert(formatChangeOf(dlt, FormatChoice("text")) == FormatChange.records, "another format");
    assert(formatChangeOf(FormatChoice("logcat", 0), FormatChoice("logcat", 1)) == FormatChange.records,
        "another variant");
    assert(formatChangeOf(FormatChoice("text"), FormatChoice("text", 0, TextEncoding.utf16le))
        == FormatChange.records, "another encoding: other bytes per line");
    FormatChoice byTemplate = FormatChoice("custom-text"), byAnother = byTemplate;
    byTemplate.lineTemplate = "{level} {rest}";
    assert(formatChangeOf(byTemplate, byAnother) == FormatChange.records, "another template: other columns and records");
    assert(formatChangeOf(FormatChoice.init, dlt) == FormatChange.records, "a format chosen for none");
}
