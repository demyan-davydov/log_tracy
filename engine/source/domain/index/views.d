//! ViewIndexes: the rows of the two views of a log over its records. The main view shows
//! every record, or those of the filter index when it is filtered; the search view, those
//! of the search index. The views show the records in the order of the file, or sorted (by
//! time): by a RecordOrder.
//!
//! Three numbers: a position is a row of a view; a record, the number of a record in the file;
//! a rank, the place of a record in the order the views show (in the order of the file, the
//! record itself). Both indexes hold ranks, ascending. What this module takes and gives is
//! records and positions, but for the pass that fills the indexes (LogIndex): it appends ranks
//! (appendMain, appendSearch), reads them (recordsOfRanks, mainRanksOf, rankOf, filterRanksFrom, searchRanksFrom)
//! and the positions of ranks (mainPositionOfRank, searchPositionOfRank), and replaces them from one on
//! (replaceOrderTail). A new order comes
//! with the indexes translated into it (translateInto, exchange). As the log grows a sorted order grows in
//! place, worked out off the lock and put in under it: records after its last rank (appendOrderTail), or its
//! tail from a rank on replaced with the ranks of both indexes there (replaceOrderTail, built by
//! domain/index/order_growth mergeIntoTail): the positions of the rows after the rank show other records from then on.
//!
//! Not thread-safe: its holder (LogIndex) synchronizes it. A change of an index (appending,
//! the in-place changes for an anchor or a record whose text grew: listMain, unlistMain, listSearch, unlistSearch; clearing,
//! trim; a new order, exchange; a tail replaced, replaceOrderTail) may move what it holds (utils/sorted_numbers),
//! so another thread reads an index only under the holder's lock or while nothing changes it. A row read by its
//! position (mainRecordAt, searchRecordAt) moves the cursor of its view, a write: only under the holder's lock,
//! even with no writer; mainRecordsAt doesn't. The rows of the records before a cut go
//! from the top (trim), the positions of the others stay.
module domain.index.views;

import domain.index.filter_index : FilterIndex;
import domain.index.order_tail : applyTail, OrderTailPlan;
import domain.index.record_order : RankSpan, RecordOrder, RecordSpan;
import domain.index.search_index : SearchIndex;
import domain.index.time_sort : SortedTimes, TimesOfRecords;
import utils.big_memory : BigBuffer;
import utils.sorted_numbers : SortedNumbers;

//! @brief An order of the records and the indexes of the views in its ranks: what ViewIndexes.exchange takes and
//! gives back. Built off the lock (ViewIndexes.translateInto), exchanged under it, the old one let go after it
struct OrderedIndexes
{
    RecordOrder order; //!< of the records shown; of no use unless `sorted`
    bool sorted; //!< the views show the records by `order`, else in the order of the file
    FilterIndex filter; //!< the ranks the main view shows when it is filtered
    SearchIndex search; //!< the ranks the search view shows
    SortedTimes times; //!< what `order` was sorted by that may change

    //! The rows show the records in the order of the file, as ViewIndexes.rowsInFileOrder
    bool rowsInFileOrder() const pure nothrow @nogc
    {
        return !sorted || order.isIdentity;
    }
}

struct ViewIndexes
{
    private FilterIndex _filterIndex; // the ranks of the records the main view shows when it is filtered
    private SearchIndex _searchIndex; // the ranks of the records the search view shows
    private bool _filtered; // the main view shows the filter index, not every record
    private size_t _firstRecord; // the records before it are gone (trim): the main view without a filter starts at it
    // Where each view's rows were read last (SortedNumbers.Cursor), shared by every reader of the view: the
    // table reads them one after another
    private SortedNumbers.Cursor _mainCursor, _searchCursor;
    private RecordOrder _order; // of the records shown when sorted, by which the ranks are
    private SortedTimes _sortedTimes; // what _order was sorted by that may change: changed with it only
    private bool _sorted; // the views show the records by _order, else in the order of the file (rank = record)
    private RecordOrder.Cursor _mainOrderCursor, _searchOrderCursor; // where each view read the order last

    //! The main view shows the filter index from now on, every record if not `filtered`;
    //! both indexes are empty: what they showed goes
    void filterMain(bool filtered) nothrow @nogc
    {
        _filtered = filtered;
        _filterIndex.clear();
        _searchIndex.clear();
    }

    //! The search view is empty
    void clearSearch() nothrow @nogc
    {
        _searchIndex.clear();
    }

    //! The main view shows the filter index
    bool mainFiltered() const pure nothrow @nogc
    {
        return _filtered;
    }

    //! The rows of the main view over `records` records
    size_t mainLength(size_t records) const pure nothrow @nogc
    {
        return _filtered ? _filterIndex.length : recordsInOrder(records);
    }

    //! The rows of the search view
    size_t searchLength() const pure nothrow @nogc
    {
        return _searchIndex.length;
    }

    //! The record the main view shows at `position` < mainLength: the row after the one read last costs a step
    size_t mainRecordAt(size_t position) pure nothrow @nogc
    {
        assert(position >= mainFirst, "a row gone");
        const rank = _filtered ? cast(size_t) _filterIndex.at(position, _mainCursor) : position;
        return _sorted ? _order.recordAt(rank, _mainOrderCursor) : rank;
    }

    //! @brief The records the main view shows at the positions `position .. position + into.length`
    //! (mainFirst <= position, the last < mainLength) into `into`, read one after another: cheaper than as
    //! many mainRecordAt. Read off the holder's lock by the blocks of a search while nothing changes the view
    void mainRecordsAt(size_t position, size_t[] into) const pure nothrow @nogc
    {
        assert(position >= mainFirst, "a row gone");
        if (_filtered)
            _filterIndex.copyTo(position, into);
        else
            foreach (i, ref record; into)
                record = position + i;
        if (_sorted)
        {
            RecordOrder.Cursor cursor;
            foreach (ref record; into)
                record = _order.recordAt(record, cursor);
        }
    }

    //! @brief The records at the ranks `rank .. rank + into.length` (< recordsInOrder) into `into`: what the filter
    //! of the main view goes over. Read off the holder's lock as mainRecordsAt
    void recordsOfRanks(size_t rank, size_t[] into) const pure nothrow @nogc
    {
        RecordOrder.Cursor cursor;
        foreach (i, ref record; into)
            record = _sorted ? _order.recordAt(rank + i, cursor) : rank + i;
    }

    //! The record the search view shows at `position` < searchLength: the row after the one read last costs a step
    size_t searchRecordAt(size_t position) pure nothrow @nogc
    {
        const rank = cast(size_t) _searchIndex.at(position, _searchCursor);
        return _sorted ? _order.recordAt(rank, _searchOrderCursor) : rank;
    }

    //! Appends the ranks of the records the filter found to the main view, in order
    //! @return false if memory can't be taken (ranks are below RecordStore.maxRecords)
    bool appendMain(const(FilterIndex.Type)[] ranks) nothrow @nogc
    {
        return _filterIndex.append(ranks);
    }

    //! Appends the ranks of the records the search found to the search view, in order
    //! @return false if memory can't be taken
    bool appendSearch(const(SearchIndex.Type)[] ranks) nothrow @nogc
    {
        return _searchIndex.append(ranks);
    }

    //! @brief The position in the main view of the record `record` of `records`
    //! @return false if the view doesn't show it
    bool mainPositionOf(size_t record, size_t records, out size_t position) const pure nothrow @nogc
    {
        size_t rank;
        const ordered = rankOfLoaded(record, records, rank);
        if (!_filtered)
        {
            position = rank;
            return ordered && rank >= _firstRecord;
        }
        return sortedPositionOf(_filterIndex, rank, position) && ordered;
    }

    //! @brief The position in the search view of the record `record`
    //! @return false if the view doesn't show it
    bool searchPositionOf(size_t record, out size_t position) const pure nothrow @nogc
    {
        size_t rank;
        return rankOf(record, rank) & sortedPositionOf(_searchIndex, rank, position);
    }

    //! @brief The row of the main view nearest to the record `record`: its own, or of the
    //! first record after it (in the order shown) the view shows, else the last row
    //! @return false if the view is empty
    bool mainNearestOf(size_t record, size_t records, out size_t position) const pure nothrow @nogc
    {
        size_t rank;
        rankOfLoaded(record, records, rank);
        if (!_filtered)
            return nearestOf(rank, _firstRecord, recordsInOrder(records), position);
        return sortedNearestOf(_filterIndex, rank, position);
    }

    //! The row of the search view nearest to the record `record`, as mainNearestOf
    bool searchNearestOf(size_t record, out size_t position) const pure nothrow @nogc
    {
        size_t rank;
        rankOf(record, rank);
        return sortedNearestOf(_searchIndex, rank, position);
    }

    //! @brief Appends to the search view the anchored records `anchored` the main view shows at
    //! the positions [from, to), in the order shown: sorts `anchored` so (in place)
    //! @param listed - set if there were any
    //! @return false if memory can't be taken
    bool listAnchors(size_t[] anchored, size_t from, size_t to, size_t records, out bool listed) nothrow @nogc
    {
        import std.algorithm.sorting : sort;

        if (_sorted)
            anchored.sort!((a, b) => rankOrPast(a) < rankOrPast(b));
        foreach (record; anchored)
        {
            size_t position, rank;
            if (!mainPositionOf(record, records, position) || position < from || position >= to)
                continue;
            rankOfLoaded(record, records, rank);
            if (!_searchIndex.append(cast(SearchIndex.Type) rank))
                return false;
            listed = true;
        }
        return true;
    }

    //! @brief Lists `record` in place in the filtered main view (an anchor, a record whose text grew): the rows after
    //! it move down by one
    //! @param position - where the view shows it, also when it was shown already
    //! @return true if the view didn't show it and does now
    bool listMain(size_t record, out size_t position) nothrow @nogc
    {
        assert(_filtered, "every record is shown");
        size_t rank;
        if (!rankOf(record, rank) || rank > FilterIndex.Type.max
            || sortedPositionOf(_filterIndex, rank, position))
            return false;
        return _filterIndex.insertSorted(cast(FilterIndex.Type) rank);
    }

    //! @brief Takes `record` out of the filtered main view in place: the rows after it move
    //! up by one
    //! @param position - where the view showed it
    //! @return true if the view showed it
    bool unlistMain(size_t record, out size_t position) nothrow @nogc
    {
        assert(_filtered, "every record is shown");
        size_t rank;
        if (!rankOf(record, rank) || !sortedPositionOf(_filterIndex, rank, position))
            return false;
        return _filterIndex.removeSorted(cast(FilterIndex.Type) rank);
    }

    //! Lists `record` in place in the search view. @return true if it wasn't listed
    bool listSearch(size_t record) nothrow @nogc
    {
        size_t position, rank;
        if (!rankOf(record, rank) || rank > SearchIndex.Type.max
            || sortedPositionOf(_searchIndex, rank, position))
            return false;
        return _searchIndex.insertSorted(cast(SearchIndex.Type) rank);
    }

    //! Takes `record` out of the search view in place. @return true if it was listed
    bool unlistSearch(size_t record) nothrow @nogc
    {
        size_t rank;
        return rankOf(record, rank) && rank <= SearchIndex.Type.max
            && _searchIndex.removeSorted(cast(SearchIndex.Type) rank);
    }

    //! The first row left of the main view (trim): those before it are gone, the positions stay
    size_t mainFirst() const pure nothrow @nogc
    {
        return _filtered ? _filterIndex.first : _firstRecord;
    }

    //! The first row left of the search view (trim)
    size_t searchFirst() const pure nothrow @nogc
    {
        return _searchIndex.first;
    }

    //! @brief The records before `record` are gone: so are their rows, from the top of both views
    //! (the positions of the others stay), a view without a filter starts at `record`. Nobody
    //! reads a row gone from now on: called while no other thread reads the indexes
    void trim(size_t record) nothrow @nogc
    {
        assert(!_sorted, "the records of a sorted view are never let go");
        if (record <= _firstRecord)
            return;
        if (_filtered)
            releaseBelow(_filterIndex, record);
        releaseBelow(_searchIndex, record);
        _firstRecord = record;
    }

    //! @returns true if the views show the records sorted (exchange), not in the order of the file
    bool sorted() const pure nothrow @nogc
    {
        return _sorted;
    }

    //! The rows of the views show the records in the order of the file: not sorted, or sorted of records in order
    //! already (an identity order)
    bool rowsInFileOrder() const pure nothrow @nogc
    {
        return !_sorted || _order.isIdentity;
    }

    //! How many of `records` records the order holds: all of them in the order of the file, those of the order
    //! when sorted (the others wait for a batch: LogIndex.Unshown)
    size_t recordsInOrder(size_t records) const pure nothrow @nogc
    {
        return _sorted ? _order.length : records;
    }

    //! @brief How many records of the order are where their times of now (`times`) put them: those from it on were sorted by a
    //! day that turned out another (SortedTimes.keptOf), to be merged anew; all of them if none. Sorted only
    size_t recordsKept(TimesOfRecords times) const nothrow @nogc
    {
        return _sortedTimes.keptOf(times, _order.length);
    }

    //! The order the views show the records in when sorted (rank → record)
    ref const(RecordOrder) order() const pure nothrow @nogc return
    {
        return _order;
    }

    //! @brief The first position of the main view whose rank is `rank` or after it: where its positions from `rank` on
    //! begin.
    //! Under the holder's lock, or of its writer
    size_t mainPositionOfRank(size_t rank) const nothrow @nogc
    {
        return _filtered ? positionOfRank(_filterIndex, rank) : rank;
    }

    //! The first position of the search view whose rank is `rank` or after it: see mainPositionOfRank
    size_t searchPositionOfRank(size_t rank) const nothrow @nogc
    {
        return positionOfRank(_searchIndex, rank);
    }

    private static size_t positionOfRank(ref const SortedNumbers index, size_t rank) nothrow @nogc
    {
        return rank > uint.max ? index.length : index.lowerBound(cast(uint) rank);
    }

    //! @brief Puts in the tail of the order `plan` was worked out for off the lock (order_tail.planTail: records
    //! added to the log after its last rank, in the order shown): the rows of the main view without a filter grow;
    //! the indexes get their ranks from the stages of the pass. Takes no memory. Sorted only
    void appendOrderTail(ref OrderTailPlan plan) nothrow @nogc
    {
        assert(_sorted, "the order of the file grows by itself");
        _order.applyTail(plan);
    }

    //! @brief Appends to `into` the ranks from `rank` on the filter index holds, ascending. Read off the holder's
    //! lock while nothing changes the index
    void filterRanksFrom(size_t rank, ref BigBuffer!uint into) const nothrow @nogc
    {
        ranksFrom(_filterIndex, rank, into);
    }

    //! Likewise of the search index: see filterRanksFrom
    void searchRanksFrom(size_t rank, ref BigBuffer!uint into) const nothrow @nogc
    {
        ranksFrom(_searchIndex, rank, into);
    }

    private static void ranksFrom(ref const SortedNumbers index, size_t rank, ref BigBuffer!uint into) nothrow @nogc
    {
        if (rank > uint.max)
            return;
        size_t[4096] chunk = void; // copied a bucket at a time (SortedNumbers.copyTo), not a rank at a time
        auto position = index.lowerBound(cast(uint) rank);
        into.reserve(into.length + (index.length - position));
        while (position < index.length)
        {
            const n = index.length - position < chunk.length ? index.length - position : chunk.length;
            index.copyTo(position, chunk[0 .. n]);
            foreach (value; chunk[0 .. n])
                into.append(cast(uint) value);
            position += n;
        }
    }

    //! @brief Replaces the ranks of the order from `rank` on by the tail worked out off the lock (`order`:
    //! order_tail.planTail) and those of both indexes from the bucket of `rank` on by `filterTail` and `searchTail`
    //! (SortedNumbers.replaceFrom: their buckets taken): the filter index only while the main view is filtered.
    //! `times`: what the order is sorted by now (SortedTimes). Costs the spans of the tail and the buckets, no rank. The cursors of both views start anew. Sorted only
    //! @return false if the directory of an index can't grow: the indexes maybe replaced, the order not (fatal for
    //!   the caller: utils/fatal)
    bool replaceOrderTail(size_t rank, ref OrderTailPlan order, ref SortedNumbers filterTail,
        ref SortedNumbers searchTail, SortedTimes times) nothrow @nogc
    {
        assert(_sorted, "the order of the file grows by itself");
        assert(rank <= uint.max);
        if (_filtered && !_filterIndex.replaceFrom(cast(uint) rank, filterTail)
            || !_searchIndex.replaceFrom(cast(uint) rank, searchTail))
            return false;
        _order.applyTail(order);
        _sortedTimes = times;
        _mainCursor = _searchCursor = SortedNumbers.Cursor.init;
        _mainOrderCursor = _searchOrderCursor = RecordOrder.Cursor.init;
        return true;
    }

    //! @brief Fills `next.filter` and `next.search` with the ranks in `next.order` (`next.sorted`) of the records
    //! the filter index and the search index hold. Read off the holder's lock while nothing changes the indexes.
    //! The records they hold are in `next.order` (< its length) when it is sorted.
    //! @param stops - asked as it goes (RecordOrder.ranksOf): true gives up; null: never
    //! @return false if memory can't be taken, or given up
    bool translateInto(ref OrderedIndexes next, scope bool delegate() nothrow @nogc stops = null) const nothrow
        @nogc
    {
        return translateIndex(_filterIndex, next, next.filter, stops)
            && translateIndex(_searchIndex, next, next.search, stops);
    }

    //! @brief Takes the order and the indexes of `next`, giving back its own in it: the cursors of both views
    //! start anew. The filter of the main view (filterMain) stays
    void exchange(ref OrderedIndexes next) nothrow @nogc
    {
        import std.algorithm.mutation : swap;

        assert(!next.sorted || _firstRecord == 0, "the records of a trimmed log aren't sorted");
        swap(_order, next.order);
        swap(_sorted, next.sorted);
        swap(_sortedTimes, next.times);
        swap(_filterIndex, next.filter);
        swap(_searchIndex, next.search);
        _mainCursor = _searchCursor = SortedNumbers.Cursor.init;
        _mainOrderCursor = _searchOrderCursor = RecordOrder.Cursor.init;
    }

    //! @brief The ranks of the rows `positions` of the main view (ascending, each < mainLength) into `ranks`,
    //! as many: what the search stores of the rows it found. Read off the lock as mainRecordsAt
    void mainRanksOf(const(uint)[] positions, uint[] ranks) const pure nothrow @nogc
    {
        assert(positions.length == ranks.length);
        if (!_filtered)
        {
            ranks[] = positions[];
            return;
        }
        SortedNumbers.Cursor cursor;
        foreach (i, position; positions)
            ranks[i] = _filterIndex.at(position, cursor);
    }

    //! @returns true if the search view shows the record of the row `position` (< mainLength) of the main view: by
    //!   its rank, no search of the record
    bool mainRowInSearch(size_t position) pure nothrow @nogc
    {
        const rank = _filtered ? cast(size_t) _filterIndex.at(position, _mainCursor) : position;
        size_t found;
        return sortedPositionOf(_searchIndex, rank, found);
    }

    //! @brief Tells `run(record, count)` the records of the rows [positionFirst, positionLast] of the main view
    //! (mainFirst <= positionFirst, positionLast < mainLength) as runs of records that follow one another, in the
    //! order of the rows: ascending only in the order of the file. A false from `run` stops it. Costs a few
    //! searches of the index a run of rows of ranks one after another, and a step a span of the order of them
    void mainRecordRuns(size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run) const nothrow
    {
        if (_filtered)
            indexRecordRuns(_filterIndex, positionFirst, positionLast, run);
        else
            rankRecordRuns(positionFirst, positionLast + 1, Runs(run));
    }

    //! mainRecordRuns of the search view (searchFirst <= positionFirst, positionLast < searchLength)
    void searchRecordRuns(size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run) const nothrow
    {
        indexRecordRuns(_searchIndex, positionFirst, positionLast, run);
    }

    //! @brief Tells `run(position, count)` the rows of the main view of `records` records that show the records
    //! [recordFirst, recordLast], as runs of rows, in the order of the records (one run in the order of the file,
    //! many when sorted). A false from `run` stops it. A binary search a span of the order, in a filtered view
    void mainPositionRuns(size_t recordFirst, size_t recordLast, size_t records,
        scope bool delegate(size_t position, size_t count) nothrow run) const nothrow
    {
        if (_filtered)
            return indexPositionRuns(_filterIndex, recordFirst, recordLast, records, run);
        const first = recordFirst > _firstRecord ? recordFirst : _firstRecord;
        eachRankSpan(first, recordLast, records, (size_t rankFrom, size_t rankTo) => run(rankFrom, rankTo - rankFrom));
    }

    //! mainPositionRuns of the search view
    void searchPositionRuns(size_t recordFirst, size_t recordLast, size_t records,
        scope bool delegate(size_t position, size_t count) nothrow run) const nothrow
    {
        indexPositionRuns(_searchIndex, recordFirst, recordLast, records, run);
    }

    //! Memory the indexes have taken, in bytes
    size_t reservedBytes() const pure nothrow @nogc
    {
        return _filterIndex.reservedBytes + _searchIndex.reservedBytes + _order.reservedBytes;
    }

    // The runs of records told, joined where one follows the one before; told on to `run` until it says stop
    private static struct Runs
    {
        bool delegate(size_t record, size_t count) nothrow run;
        size_t record, count; // the run being joined; count 0: none
        bool stopped;

        //! @return false once `run` said stop
        bool add(size_t from, size_t to) nothrow
        {
            if (stopped)
                return false;
            if (count && record + count == from)
            {
                count += to - from;
                return true;
            }
            if (count && !run(record, count))
            {
                stopped = true;
                return false;
            }
            record = from;
            count = to - from;
            return true;
        }

        void end() nothrow
        {
            if (count && !stopped)
                run(record, count);
        }
    }

    // The records of the ranks [from, to) into `runs`, ended
    private void rankRecordRuns(size_t from, size_t to, Runs runs) const nothrow
    {
        if (_sorted)
            _order.recordSpansOf(from, to, (RecordSpan span) nothrow => runs.add(span.from, span.to));
        else
            runs.add(from, to);
        runs.end();
    }

    // The records of the rows [positionFirst, positionLast] of a view by `index` (its ranks), as runs: a run of
    // rows of ranks one after another at a time
    private void indexRecordRuns(ref const SortedNumbers index, size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run) const nothrow
    {
        auto runs = Runs(run);
        for (size_t p = positionFirst; p <= positionLast && !runs.stopped;)
        {
            const rank = index[p];
            const end = rankRunEnd(index, p, positionLast);
            spansOfRanks(rank, rank + (end - p), runs);
            p = end;
        }
        runs.end();
    }

    // The row after the last of the rows [position, last] of `index` whose ranks follow that of `position` one after
    // another: by steps that double, then a binary search (the ranks rise, so the rows that follow are a prefix)
    private static size_t rankRunEnd(ref const SortedNumbers index, size_t position, size_t last) pure nothrow @nogc
    {
        const rank = index[position];
        bool follows(size_t p) => index[p] - rank == p - position;
        size_t good = position, step = 1;
        while (step <= last - good && follows(good + step))
        {
            good += step;
            step *= 2;
        }
        size_t bad = step <= last - good ? good + step : last + 1; // the first row known not to follow, or past
        while (bad - good > 1)
        {
            const middle = good + (bad - good) / 2;
            if (follows(middle))
                good = middle;
            else
                bad = middle;
        }
        return good + 1;
    }

    private void spansOfRanks(size_t from, size_t to, ref Runs runs) const nothrow
    {
        if (_sorted)
            _order.recordSpansOf(from, to, (RecordSpan span) nothrow => runs.add(span.from, span.to));
        else
            runs.add(from, to);
    }

    // The ranks of the records [recordFirst, recordLast] of `records` records the order holds, as spans
    // [rankFrom, rankTo) in the order of the records, until `span` says stop
    private void eachRankSpan(size_t recordFirst, size_t recordLast, size_t records,
        scope bool delegate(size_t rankFrom, size_t rankTo) nothrow span) const nothrow
    {
        const end = recordsInOrder(records) < recordLast + 1 ? recordsInOrder(records) : recordLast + 1;
        if (recordFirst >= end)
            return;
        if (!_sorted)
            return cast(void) span(recordFirst, end);
        _order.rankSpansOf(recordFirst, end, (RankSpan ranks) nothrow => span(ranks.from, ranks.to));
    }

    // The rows of a view by `index` (its ranks) that show the records [recordFirst, recordLast], as runs
    private void indexPositionRuns(ref const SortedNumbers index, size_t recordFirst, size_t recordLast,
        size_t records, scope bool delegate(size_t position, size_t count) nothrow run) const nothrow
    {
        eachRankSpan(recordFirst, recordLast, records, (size_t rankFrom, size_t rankTo) {
            const first = rankFrom > uint.max ? index.length : index.lowerBound(cast(uint) rankFrom);
            const end = rankTo > uint.max ? index.length : index.lowerBound(cast(uint) rankTo);
            return first >= end || run(first, end - first);
        });
    }

    //! @brief The rank of `record`, for the pass that fills the indexes (LogIndex), which
    //! compares it with what a stage covers. In the order of the file the rank is the record: no search
    //! @return false if the order doesn't hold it (a record added since the sort; `rank` past the order)
    bool rankOf(size_t record, out size_t rank) const pure nothrow @nogc
    {
        if (!_sorted)
        {
            rank = record;
            return true;
        }
        if (record >= _order.length)
        {
            rank = _order.length;
            return false;
        }
        rank = _order.rankOf(cast(uint) record);
        return true;
    }

    // The rank of `record` of the `records` loaded, as rankOf: false for one past them too
    private bool rankOfLoaded(size_t record, size_t records, out size_t rank) const pure nothrow @nogc
    {
        return rankOf(record, rank) && (_sorted || record < records);
    }

    private size_t rankOrPast(size_t record) const pure nothrow @nogc
    {
        size_t rank;
        rankOf(record, rank);
        return rank;
    }

    // Fills `into` with the ranks in `next` of the records `index` (of this order) holds
    private bool translateIndex(ref const SortedNumbers index, ref const OrderedIndexes next, ref SortedNumbers into,
        scope bool delegate() nothrow @nogc stops) const nothrow @nogc
    {
        static immutable RecordOrder fileOrder; // identity: a copy
        if (!_sorted)
            return (next.sorted ? next.order : fileOrder).ranksOf(index, into, stops);
        if (!next.sorted)
            return _order.recordsOf(index, into, stops);
        SortedNumbers records;
        return _order.recordsOf(index, records, stops) && next.order.ranksOf(records, into, stops);
    }
}

//! `position` (a row of those from `first` to `count`, the rows before it gone), the last row
//! past them, the first below them; false if there are none
private bool nearestOf(size_t position, size_t first, size_t count, out size_t nearest) pure nothrow @nogc @safe
{
    if (count <= first)
        return false;
    nearest = position < first ? first : position < count ? position : count - 1;
    return true;
}

//! Lets the rows of an index below the record `record` go
private void releaseBelow(ref SortedNumbers index, size_t record) nothrow @nogc
{
    index.releaseBefore(record > uint.max ? index.length : index.lowerBound(cast(uint) record));
}

//! The nearest position of the record `record` in an index
private bool sortedNearestOf(ref const(SortedNumbers) index, size_t record, out size_t position) pure nothrow @nogc
{
    const bound = record > uint.max ? index.length : index.lowerBound(cast(uint) record);
    return nearestOf(bound, index.first, index.length, position);
}

//! The position of the record `record` in an index; of one it doesn't hold, the row it would take: where listMain
//! inserts it, and tells it
private bool sortedPositionOf(ref const(SortedNumbers) index, size_t record, out size_t position) pure nothrow @nogc
{
    if (record > uint.max)
    {
        position = index.length;
        return false;
    }
    return index.positionOf(cast(uint) record, position);
}

version (unittest)
{
    // Sorts `views` by `spans`, the filter and search indexes translated
    private void sortViews(ref ViewIndexes views, const(RecordSpan)[] spans)
    {
        OrderedIndexes next;
        assert(next.order.build(spans));
        next.sorted = true;
        assert(views.translateInto(next));
        views.exchange(next);
    }

    // Shows `views` in the order of the file again, the indexes translated back
    private void unsortViews(ref ViewIndexes views)
    {
        OrderedIndexes next;
        assert(views.translateInto(next));
        views.exchange(next);
    }

    private size_t[] mainRows(ref ViewIndexes views, size_t records)
    {
        size_t[] r;
        foreach (p; views.mainFirst .. views.mainLength(records))
            r ~= views.mainRecordAt(p);
        return r;
    }

    private size_t[] searchRows(ref ViewIndexes views)
    {
        size_t[] r;
        foreach (p; views.searchFirst .. views.searchLength)
            r ~= views.searchRecordAt(p);
        return r;
    }

    // Ranks: 5 6 7 | 0 1 2 | 8 9 | 3 4
    private immutable testSpans = [RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)];
}

@("ViewIndexes: sorted, a row shows the record of its rank and a record is found at its rank")
unittest
{
    ViewIndexes views;
    sortViews(views, testSpans);
    assert(views.sorted);
    assert(views.recordsInOrder(12) == 10 && views.mainLength(12) == 10, "records added since wait for the order");
    assert(mainRows(views, 12) == [5, 6, 7, 0, 1, 2, 8, 9, 3, 4]);
    size_t position;
    assert(views.mainPositionOf(0, 12, position) && position == 3);
    assert(!views.mainPositionOf(10, 12, position), "after the order: not shown yet");
    assert(views.mainNearestOf(11, 12, position) && position == 9, "after the order: the last row");
    size_t[3] records;
    views.mainRecordsAt(2, records[]);
    assert(records == [7, 0, 1]);
    assert(!views.mainRowInSearch(0), "no search");
}

@("ViewIndexes: sorted and filtered, the filter and the search show their records in the order, and back")
unittest
{
    ViewIndexes views;
    views.filterMain(true);
    assert(views.appendMain([0u, 2, 6, 9]) && views.appendSearch([2u, 9]));
    sortViews(views, testSpans); // records 0, 2, 6, 9 at ranks 3, 5, 1, 7
    assert(mainRows(views, 10) == [6, 0, 2, 9]);
    assert(searchRows(views) == [2, 9]);
    size_t position;
    assert(views.mainPositionOf(2, 10, position) && position == 2);
    assert(views.searchPositionOf(9, position) && position == 1);
    assert(views.mainNearestOf(1, 10, position) && position == 2, "record 1, at rank 4: the next row by the order");
    assert(views.mainRowInSearch(2) && views.mainRowInSearch(3) && !views.mainRowInSearch(0), "by the rank of the row");
    uint[2] ranks;
    views.mainRanksOf([1u, 3], ranks[]);
    assert(ranks == [3, 7]);

    unsortViews(views);
    assert(!views.sorted && mainRows(views, 10) == [0, 2, 6, 9] && searchRows(views) == [2, 9]);
}

@("ViewIndexes: sorted, records are listed and unlisted in place at their ranks, anchors in the order")
unittest
{
    ViewIndexes views;
    views.filterMain(true);
    assert(views.appendMain([0u, 2, 6, 9]));
    sortViews(views, testSpans);
    size_t position;
    assert(views.listMain(8, position) && position == 3, "rank 6: between ranks 5 and 7");
    assert(mainRows(views, 10) == [6, 0, 2, 8, 9]);
    assert(views.unlistMain(0, position) && position == 1);
    assert(mainRows(views, 10) == [6, 2, 8, 9]);
    assert(views.listSearch(8) && views.listSearch(6) && searchRows(views) == [6, 8]);
    assert(views.unlistSearch(6) && searchRows(views) == [8]);

    ViewIndexes all;
    sortViews(all, testSpans);
    bool listed;
    size_t[] anchored = [9, 0, 6];
    assert(all.listAnchors(anchored, 0, 10, 10, listed) && listed);
    assert(searchRows(all) == [6, 0, 9], "in the order of the view");
}

@("ViewIndexes.recordsOfRanks: the records of a run of ranks, by the order when sorted")
unittest
{
    ViewIndexes views;
    size_t[3] records;
    views.recordsOfRanks(4, records[]);
    assert(records == [4, 5, 6], "the order of the file");
    sortViews(views, testSpans);
    views.recordsOfRanks(2, records[]);
    assert(records == [7, 0, 1]);
}

@("ViewIndexes.mainRecordRuns: the records of rows as runs that follow one another, in the order of the rows")
unittest
{
    size_t[2][] runsOf(ref ViewIndexes views, size_t first, size_t last, bool search = false, size_t most = 99)
    {
        size_t[2][] runs;
        auto take = (size_t record, size_t count) nothrow {
            runs ~= [record, count];
            return runs.length < most;
        };
        if (search)
            views.searchRecordRuns(first, last, take);
        else
            views.mainRecordRuns(first, last, take);
        return runs;
    }

    ViewIndexes views;
    assert(runsOf(views, 2, 6) == [[2, 5]], "the order of the file: one run");
    sortViews(views, testSpans); // rows: 5 6 7 0 1 2 8 9 3 4
    assert(runsOf(views, 1, 7) == [[6, 2], [0, 3], [8, 2]]);
    assert(runsOf(views, 1, 7, false, 2) == [[6, 2], [0, 3]], "stopped by `run`");
    assert(runsOf(views, 2, 3) == [[7, 1], [0, 1]]);

    ViewIndexes filtered;
    filtered.filterMain(true);
    assert(filtered.appendMain([0u, 1, 2, 6, 7, 9]) && filtered.appendSearch([1u, 2]));
    sortViews(filtered, testSpans); // rows: 6 7 0 1 2 9 (ranks 1 2 3 4 5 7)
    assert(runsOf(filtered, 0, 5) == [[6, 2], [0, 3], [9, 1]]);
    assert(runsOf(filtered, 0, 1, true) == [[1, 2]], "the search view");
}

@("ViewIndexes.mainPositionRuns: the rows of a range of records as runs, in the order of the records")
unittest
{
    size_t[2][] runsOf(ref ViewIndexes views, size_t from, size_t last, bool search = false)
    {
        size_t[2][] runs;
        auto take = (size_t position, size_t count) nothrow {
            runs ~= [position, count];
            return true;
        };
        if (search)
            views.searchPositionRuns(from, last, 10, take);
        else
            views.mainPositionRuns(from, last, 10, take);
        return runs;
    }

    ViewIndexes views;
    assert(runsOf(views, 2, 6) == [[2, 5]], "the order of the file: one run");
    assert(runsOf(views, 8, 20) == [[8, 2]], "past the records: up to the last");
    sortViews(views, testSpans); // rows: 5 6 7 0 1 2 8 9 3 4
    assert(runsOf(views, 1, 6) == [[4, 2], [8, 2], [0, 2]]);

    ViewIndexes filtered;
    filtered.filterMain(true);
    assert(filtered.appendMain([0u, 1, 2, 6, 7, 9]) && filtered.appendSearch([1u, 7]));
    assert(runsOf(filtered, 2, 7) == [[2, 3]], "the order of the file: the rows of 2, 6 and 7");
    sortViews(filtered, testSpans); // rows: 6 7 0 1 2 9
    assert(runsOf(filtered, 2, 7) == [[4, 1], [0, 2]], "records 3 to 5 hidden: no row");
    assert(runsOf(filtered, 3, 5).length == 0);
    assert(runsOf(filtered, 0, 9, true) == [[1, 1], [0, 1]], "the search view: 1, then 7");
}

@("nearestOf: none in an index whose rows all went, the last row left past them, the first below them")
unittest
{
    size_t position;
    assert(!nearestOf(5, 4, 4, position), "every row went");
    assert(nearestOf(9, 2, 4, position) && position == 3, "past the end: the last row");
    assert(nearestOf(0, 2, 4, position) && position == 2, "below the first: the first left");
}

@("sortedNearestOf: an index whose entries all went has no row, not a freed one")
unittest
{
    import domain.index.filter_index : FilterIndex;

    size_t position;
    FilterIndex index;
    assert(index.append([1u, 4, 7, 9]));
    index.releaseBefore(4); // every entry went
    assert(!sortedNearestOf(index, 8, position), "no row, not a freed one");
}

@("ViewIndexes: the main view shows every record until it is filtered")
unittest
{
    ViewIndexes views;
    size_t position;
    assert(views.mainLength(5) == 5 && views.mainRecordAt(3) == 3);
    assert(views.mainPositionOf(4, 5, position) && position == 4);
    assert(!views.mainPositionOf(5, 5, position));
    assert(views.mainNearestOf(9, 5, position) && position == 4, "past the end: the last row");

    views.filterMain(true);
    assert(views.appendMain([1u, 4, 7]));
    assert(views.mainLength(10) == 3 && views.mainRecordAt(1) == 4);
    assert(views.mainPositionOf(7, 10, position) && position == 2);
    assert(!views.mainPositionOf(5, 10, position), "filtered out");
    assert(views.mainNearestOf(5, 10, position) && position == 2, "the first shown after it");
}

@("ViewIndexes.mainRecordsAt: the records of a run of positions, filtered or not, as mainRecordAt reads them")
unittest
{
    ViewIndexes views;
    size_t[3] records;
    views.mainRecordsAt(4, records[]);
    assert(records == [4, 5, 6], "every record: the positions");

    views.filterMain(true);
    assert(views.appendMain([1u, 4, 7, 70_000, 70_002]));
    views.mainRecordsAt(2, records[]);
    assert(records == [7, 70_000, 70_002], "the filter index");
}

@("ViewIndexes: a filter or a reset of the main view empties both views")
unittest
{
    ViewIndexes views;
    views.filterMain(true);
    assert(views.appendMain([1u]) && views.appendSearch([1u]));
    views.filterMain(false);
    assert(views.mainLength(3) == 3 && views.searchLength == 0);
    views.filterMain(true);
    assert(views.mainLength(3) == 0, "the rows of the filter before are not those of the new one");
}

@("ViewIndexes: the anchors of a range of the main view are listed in the search view")
unittest
{
    ViewIndexes views;
    views.filterMain(true);
    assert(views.appendMain([2u, 5, 8, 9]));
    bool listed;
    // 5 and 9 are shown at positions 1 and 3, 6 isn't shown
    assert(views.listAnchors([5, 6, 9], 0, 3, 10, listed));
    assert(listed && views.searchLength == 1 && views.searchRecordAt(0) == 5);
    listed = false;
    assert(views.listAnchors([5, 6, 9], 3, 4, 10, listed));
    assert(listed && views.searchLength == 2 && views.searchRecordAt(1) == 9);
}

@("ViewIndexes: a record is listed and unlisted in place, telling whether its row came or went")
unittest
{
    ViewIndexes views;
    views.filterMain(true);
    assert(views.appendMain([2u, 8]) && views.appendSearch([8u]));
    size_t position;
    assert(views.listMain(5, position) && position == 1);
    assert(views.mainLength(10) == 3 && views.mainRecordAt(1) == 5);
    assert(!views.listMain(8, position) && position == 2, "shown already: where it is");
    assert(views.listSearch(5) && views.searchRecordAt(0) == 5);
    assert(!views.listSearch(8));

    assert(views.unlistMain(5, position) && position == 1 && views.mainLength(10) == 2);
    assert(!views.unlistMain(5, position), "not shown");
    assert(views.unlistSearch(5) && !views.unlistSearch(5));
    assert(views.searchLength == 1);
}

@("ViewIndexes.trim: the rows of the records before the cut go from the top of both views")
unittest
{
    ViewIndexes views;
    size_t position;
    views.trim(3);
    assert(views.mainFirst == 3);
    assert(!views.mainPositionOf(2, 10, position), "a record gone");
    assert(views.mainPositionOf(3, 10, position) && position == 3);
    assert(views.mainNearestOf(0, 10, position) && position == 3, "the first row left");
    assert(views.mainRecordAt(4) == 4);

    views.filterMain(true);
    assert(views.appendMain([3u, 5, 8, 9]) && views.appendSearch([5u, 9]));
    views.trim(8);
    assert(views.mainFirst == 2 && views.searchFirst == 1);
    assert(views.mainLength(10) == 4 && views.mainRecordAt(2) == 8 && views.searchRecordAt(1) == 9);
    assert(views.mainNearestOf(4, 10, position) && position == 2, "a record gone: the first row left");
    views.trim(8);
    assert(views.mainFirst == 2 && views.searchFirst == 1, "nothing more goes");

    views.filterMain(false);
    assert(views.mainFirst == 8 && views.mainLength(10) == 10, "every record left");
}
