//! A log as the record sets see it (LogSource): its reading, its columns, and the records of a
//! tree of sets (log_algebra/record_node), with a limit and a direction. And its records by time: those in windows of time,
//! the time of each record of a set, the first and the last time, the least and the most time; the records of the
//! groups of some keys with the places of the templates of their texts summed up (placesOfKeys); the keys of some
//! records read one by one (keysAt). One implementation reads a
//! log of domain (log_algebra/leased_log); of domain the engine knows only what names a log
//! (DocumentId) and a window of time (TimeInterval); its records and leases are read by leased_log and, for the blocks
//! of a tree, by log_algebra/node_scan. What a run has computed of its trees is passed along with them (TreeCache). The operations
//! ask an evaluation for the log of their values (LogSources, log_algebra/evaluation).
module log_algebra.log_source;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.clock : LogClock;
import log_algebra.log_ref : LogReading;
import log_algebra.numbers : RecordNumbers;
import log_algebra.record_node : RecordNode;
import log_algebra.tree_cache : TreeCache;
import domain.time_search : TimeInterval;
import log_algebra.grouping : CompiledGrouping;
import log_algebra.key : CompiledKey;
import log_algebra.table : Cell;
import utils.key_table : KeyTable;
import log_algebra.utils.place_values : MessagePlaces;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

//! Which way a scan goes
enum Direction
{
    forward, //!< from the first record of the base: a limit takes the first ones
    backward, //!< from the last: a limit takes the last ones
}

//! No limit to a scan
enum size_t noLimit = size_t.max;

//! A record of a base marked (LogSource.mark): which filters matched it, the numbers of its
//! keys as an opening and as a closing record (in the table of keys of the mark), its time in
//! the log's own time (its clock not applied)
struct MarkedRecord
{
    uint record;
    uint matched; //!< bit i: the filter i matched it
    bool openKeyed; //!< it has a key as an opening record: openKey
    bool closeKeyed; //!< as a closing record: closeKey
    bool timed; //!< it has a time: ns
    uint openKey;
    uint closeKey;
    long ns;
}

//! The records of a base marked, of the reading the base shares with the log (log_ref.sharedReading)
struct MarkedRecords
{
    LogReading reading;
    MarkedRecord[] rows; //!< in the order of their numbers
}

//! A record, its time in the log's own time and the number of its key as an opening record
//! (keys numbered by their first records)
struct KeyedTime
{
    uint record;
    uint key; // before the time: 16 bytes, not 24 (a record each of a log, millions)
    long ns;

    //! @brief Made of its record, time and key, in that order, whatever the order of the fields
    this(uint record, long ns, uint key = 0) pure nothrow @nogc @safe
    {
        this.record = record;
        this.ns = ns;
        this.key = key;
    }
}

//! A group of the records of a set (LogSource.group): how many records, the first, how many bytes its key has, the
//! cells of its key; a group the caller didn't choose for cells (LogSource.group, `celled`) has none, a key of no
//! columns none
struct RecordGroup
{
    size_t count;
    uint first;
    size_t keyBytes;
    immutable(Cell)[] cells;
}

//! @returns a rough weight of what LogSource.keysAt and LogSource.placesOfKeys take for one key of `keyBytes` bytes
//!   whose records in a set are `records`, the places of their texts apart: its key read (KeyAt) and kept in the table
//!   of the keys asked, 4 bytes a record; what a page of topMessages is cut by before its keys are read
size_t keyedRecordsWeight(size_t keyBytes, size_t records) pure nothrow @nogc
{
    return KeyAt.sizeof + 2 * keyBytes + records * uint.sizeof;
}

//! The cells LogSource.group makes of none of its groups (CelledGroups): the counts alone
const(uint)[] noCells(const(RecordGroup)[] groups) pure nothrow @nogc
{
    return null;
}

//! The key of a record LogSource.keysAt read: none if the record has no key, is gone or can't be decoded
struct KeyAt
{
    bool found;
    immutable(ubyte)[] bytes; //!< found: the key (empty for a key of no bytes)
}

//! The records of a set of one key of a grouping and the places of the templates of their texts summed up
//! (LogSource.placesOfKeys)
struct KeyedPlaces
{
    RecordNumbers numbers; //!< in the reading of the log, in order
    MessagePlaces places;
}

//! What LogSource.group keeps besides the groups
enum GroupKeep
{
    counts, //!< the groups alone: memory a group
    records, //!< the group of each record of the set too: 4 bytes a record
}

//! Of the groups LogSource.group found (counts and first records, no cells yet), the numbers of those whose cells
//! are made: distinct, below `groups.length`; an empty choice, none (noCells). Called once, on the thread of the pass, after the whole fold; the
//! pass may still be refused after it (its cells weighed), so what it keeps aside may be of a pass that throws.
//! `groups` are the array the pass returns, its cells written later: not to be kept as done
alias CelledGroups = const(uint)[] delegate(const(RecordGroup)[] groups);

//! The groups of the records of a set, of the reading the set shares with the log (log_ref.sharedReading); with
//! GroupKeep.records, the group of each position of the set too (the records of each group:
//! grouping.groupNumbers; those without a key: grouping.keylessNumbers)
struct RecordGroups
{
    LogReading reading;
    RecordGroup[] groups; //!< in the order of their first records: the number of a group is its place
    size_t keyless; //!< how many records have no key (a group of an expression not found), not counting those not decoded
    //! records: the numbers of the set in the reading of the log (computed_records.heldBy), the record of each
    //! position; counts: none
    RecordNumbers numbers;
    //! records: the group of each position of `numbers` (its place in `groups`) or a grouping.GroupMark, as long as
    //! `numbers`; counts: none
    immutable(uint)[] groupAt;
}

//! A step of time (utils/time_steps.stepOf) and how many records of a set are in it
struct StepCount
{
    long step;
    size_t count;
}

//! The records of a set a step of time, of the reading the set shares with the log (log_ref.sharedReading)
struct TimeCounts
{
    LogReading reading;
    StepCount[] steps; //!< the steps with records, in order
    size_t untimed; //!< how many records have no time
}

//! The least and the most time of the records of a set (LogSource.timeExtent), in the log's own time
struct TimeExtent
{
    LogReading reading; //!< the records of the log read: the reading the set and the log share (sharedReading)
    bool timed; //!< a record has a time; false: min and max mean nothing
    long min; //!< ns
    long max; //!< ns
}

//! A row of cells made from a record (LogSource.rowsOf)
struct RecordRow
{
    uint record;
    immutable(Cell)[] cells;
}

//! A record and its time, in the log's own time (its clock not applied)
struct TimedRecord
{
    uint record;
    long ns;
}

//! How many records a tree of sets has (LogSource.countTree), and of which reading of the log
struct TreeCount
{
    size_t count;
    LogReading reading; //!< the reading the tree was run by (node_reading.readingOf)
}

//! What the texts of the first records of a log were read as (LogSource.textsOf). The records of a log and their numbers stay;
//! their texts are others once the log is decoded another way, and the last record may get more text while it may still
//! grow (domain/index/record_store, the unfinished record). What is kept of the texts past an evaluation, a set chosen by
//! them or a ranking of them, holds while this is the same
struct TextsRead
{
    uint decoding; //!< which decoding of the records it is: another one once their format was replaced (descriptions taken or let go)
    //! Where the text of the last of them ended: all of the records before it are whole. Another text of the same end (the
    //! end mark of a file written over by as many bytes) is not told apart. 0 where no text can change so and
    //! the end of the bytes split may move with none: a binary format, whose records are whole once found; records all gone
    //! from the head of a stream
    size_t end;
}

//! @returns which decoding the texts of `log` are read by now: that of all its records, however many are asked of
uint decodingOf(const LogSource log)
{
    return log.textsOf(0).decoding;
}

//! @brief A log as the record sets see it. A scan reads the records of one reading of the log,
//! held for an evaluation
interface LogSource
{
    //! @returns the log, its generation and how many records it has for this evaluation
    LogReading reading() const;

    //! @returns the columns its records are decoded with
    const(ColumnInfo)[] columns() const;

    //! @returns what the texts of its first `records` records are read as now, `records` no more than it has: asked with the
    //!   snapshot of a value kept, not told by the value, which remembers what it was found by
    TextsRead textsOf(size_t records) const;

    //! @returns whether the last of its first `records` records is whole, as all before it are (of none: true); false: more text may come to
    //!   it (an unfinished record, domain/index/record_store), and so may what is chosen by it change
    bool settled(size_t records) const;

    //! @brief For a long rule over what its passes gave (log_algebra/changes_news): stops it as a cancel stops a pass
    //! @throws CoreException: cancelled, met by `where`, once the evaluation is stopped (ScanResources.cancelled)
    void stopIfCancelled(string where) const;

    //! @brief For a rule over what its passes gave: tells the room it is about to build, `bytes`, as a pass tells its
    //! growth (ScanResources.grown), before it builds it
    //! @throws CoreException: as a pass refused its growth is stopped (cancelled, met by `where`; logClosed,
    //!   roomNeeded as for scanTree)
    void willBuild(string where, size_t bytes);

    //! @brief Reads its time by `clock` from now on (a zone given in the middle of a program;
    //! LogClock.of its time column): what was read by the clock before stays as it was
    void reclock(LogClock clock);

    //! @returns the records of the tree `tree` (log_algebra/record_node), up to `limit` of them from its start
    //!   (`forward`) or from its end (`backward`), found by running the tree (node_scan.runNode); their reading the
    //!   one the tree is run by (node_reading.readingOf)
    //! @param cache - what the run has computed of its trees; null: nothing is kept
    //! @param where - the operation of the script that runs the tree, named by its errors
    //! @throws CoreException: badArgument for a tree of another log or a predicate the log can't take; logClosed
    //!   for a tree of another generation, or the log closed or lost while scanning; roomNeeded if the ring of a
    //!   stream needed the room of the records meanwhile; cancelled
    ComputedRecords scanTree(const RecordNode tree, TreeCache cache, size_t limit, Direction direction,
        string where);

    //! @returns how many records the tree `tree` has, and its reading; nothing of the records is kept
    //! @throws CoreException: as for scanTree
    TreeCount countTree(const RecordNode tree, TreeCache cache, string where);

    //! @returns the records of `base` with a time in one of `intervals`, in the log's own time
    //!   (in order, apart); a record without a time is never one. Time is of
    //!   the first Time column of the log, the axis
    //! @throws CoreException: badArgument for a log without a time column or a base of another
    //!   log; logClosed, roomNeeded, cancelled as for scanTree
    ComputedRecords inTimes(const ComputedRecords base, const(TimeInterval)[] intervals, string where);

    //! @returns each record of `set` that has a time, with it, in the order of their numbers; ditto
    TimedRecord[] timesOf(const ComputedRecords set, string where);

    //! @returns the records of `base` some of `filters` (32 at most) matches, marked: the mask of
    //!   the filters, the numbers of their keys by `key` in `keys`, the time on the axis; each
    //!   record decoded once
    //! @param keys - the keys met, told apart by their bytes; of the same log and `key` for every
    //!   mark given it: a key has one number in all of them (marks of the same records by other
    //!   filters, one after another). Its first and last items are not kept in order across marks
    //! @throws CoreException: internal for more than 32 filters; badArgument, logClosed,
    //!   roomNeeded, cancelled as for scanTree
    MarkedRecords mark(const ComputedRecords base, const(LogFilter!wchar)[] filters, const CompiledKey key,
        ref KeyTable!() keys, string where);

    //! @returns each record of `set` with a time and a key as an opening record by `key`, with
    //!   them (keys told apart by their bytes, numbered by their first records), in the order of
    //!   their numbers; each record decoded once
    //! @throws CoreException: badArgument for a log without a time column; logClosed, roomNeeded,
    //!   cancelled as for scanTree
    KeyedTime[] keyedTimesOf(const ComputedRecords set, const CompiledKey key, string where);

    //! @returns the groups of the records of `set` by `grouping`, keys told apart by their bytes
    //!   (utils/key_table: the hash only picks a place): counts, first records and
    //!   the cells of their keys, read from the bytes after the fold, of the groups `celled` chooses
    //!   (null: of every group); `keep` says what else it keeps (GroupKeep). Each record decoded once.
    //!   It tells its growth (ScanResources.grown) before the fold of what it is about to take
    //!   (GroupKeep.records: 4 bytes a record), after each block, and after the fold of the cells it
    //!   is about to make
    //! @throws CoreException: badArgument, logClosed, roomNeeded, cancelled as for scanTree
    RecordGroups group(const ComputedRecords set, const CompiledGrouping grouping, GroupKeep keep, string where,
        scope CelledGroups celled = null);

    //! @returns how many records of `set` are in each step of time `step` long from `origin`, in
    //!   the log's own time (its clock not applied), and how many have no time; no record
    //!   decoded, memory a step only
    //! @throws CoreException: badArgument for a log without a time column; logClosed, roomNeeded,
    //!   cancelled as for scanTree
    //! A step above 0 (its operation refuses others): in the implementations too, or theirs
    //! checks nothing
    TimeCounts timeCounts(const ComputedRecords set, long step, long origin, string where)
    in (step > 0);

    //! @returns a row a record of `set` (of the reading it shares with the log), made by
    //!   `rowOf` from it decoded, in the order of their numbers; a record that can't be decoded
    //!   has none. The records are decoded in parallel blocks: `rowOf` is called from many
    //!   threads at once
    //! @throws CoreException: badArgument, logClosed, roomNeeded, cancelled as for scanTree
    RecordRow[] rowsOf(const ComputedRecords set,
        scope immutable(Cell)[] delegate(ref const(LogMessage!wchar) msg) rowOf, string where);

    //! @returns of each key of `keys` (bytes of keys of `grouping`, distinct, as LogSource.keysAt reads them),
    //!   in their order, the records of `set` (of the reading it shares with the log) of that key and the places of
    //!   the templates of their texts summed up (log_core/column_key.messageText, utils/text_template; the template of
    //!   its first text, the values of each place: log_algebra/utils/place_values); a key no record has, none of
    //!   either; a record that can't be decoded not counted. Of the first keys alone while what the pass builds (4 bytes a record of theirs, their places, the table of the keys)
    //!   is within `budget` bytes, as its growth tells it, and of the first one whatever it keeps: once it goes past it
    //!   in the pass, the last keys are left out.
    //!   One pass, in parallel blocks, each record decoded once; it tells its growth after each block
    //! @throws CoreException: badArgument for a set of another log; logClosed, roomNeeded, cancelled as for scanTree
    KeyedPlaces[] placesOfKeys(const ComputedRecords set, const CompiledGrouping grouping,
        const(immutable(ubyte)[])[] keys, size_t budget, string where);

    //! @returns the keys by `grouping` of the records numbered `records` of the log (as LogSource.group tells keys
    //!   apart: their bytes), in the order of `records`; one of a record of no key, gone or that can't be decoded not
    //!   found. Each record read alone (a page of topMessages: the first record of each of its messages); it tells
    //!   its growth, the bytes of the keys read, after each block
    //! @throws CoreException: logClosed, roomNeeded, cancelled as for scanTree
    KeyAt[] keysAt(const CompiledGrouping grouping, const(uint)[] records, string where);

    //! @returns true if the times of the records of the log never decrease, as known by its
    //!   time summary; false if they do, or without the summary (no sample is trusted); ditto
    bool inOrder(string where);

    //! @returns true and the time of the first (`forward`) or the last (`backward`) record of `set`
    //!   with one (not the least or the most) in `ns`, of its records in the reading it
    //!   shares with the log; false if none has one. Whole blocks of its runs by the time
    //!   summary, its other records read by their time alone; ditto
    bool edgeTime(const ComputedRecords set, Direction direction, out long ns, string where);

    //! @returns the least and the most time of the records of `set` (not the first or the last), of its
    //!   records in the reading it shares with the log: whole blocks of its runs by the time summary,
    //!   however far behind the log it is, its other records read by their time alone, in parallel
    //!   blocks. Exact
    //! @throws CoreException: badArgument for a log without a time column; logClosed for a log closed, or lost
    //!   when a record outside the whole blocks has to be read (those within them are not read: an answer by
    //!   them alone stands); cancelled
    TimeExtent timeExtent(const ComputedRecords set, string where);
}

//! What a description of a set needs of its log, none of its records
struct LogOutline
{
    const(ColumnInfo)[] columns;
    LogClock clock; //!< of the log, read as the first Time column of `columns`
}

//! @brief The logs of an evaluation, by their documents: an operation asks for the log of its
//! values here (several logs for an operation across logs)
interface LogSources
{
    //! @returns what a description of a set needs of the log `log`, its records not read: no snapshot is taken
    //! @throws CoreException: as of()
    LogOutline outline(DocumentId log, string where);

    //! @brief Lets every log go, before a wait: the next of() of each reads it anew, as it is by then (a later
    //! snapshot, what is gone of its head gone), and the next outline() of each asks again. The LogSources given
    //! before are closed. Not while a scan runs
    void release();

    //! @brief Reads the times of the log `log` by `clock` from now on (LogSource.reclock), its snapshot taken or not
    //! @throws CoreException: as of(), when the snapshot is taken
    void reclock(DocumentId log, LogClock clock, string where);

    //! @returns the log `log` as this evaluation reads it: the same reading for every operation until release()
    //! @param where - the operation that asks, named by its errors
    //! @throws CoreException: logClosed for a log no longer there, read anew since it was let go, or the evaluation over;
    //!   cancelled
    LogSource of(DocumentId log, string where);
}

@("KeyedTime: made of its record, time and key, in that order whatever the order of its fields; 16 bytes")
unittest
{
    const timed = KeyedTime(3, 7, 2);
    assert(timed.record == 3 && timed.ns == 7 && timed.key == 2);
    assert(KeyedTime(3, 7).key == 0, "no key: 0");
    assert(KeyedTime.sizeof == 16 && MarkedRecord.sizeof == 32, "millions of them: no padding");
}
