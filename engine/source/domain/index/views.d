//! ViewIndexes: the rows of the two views of a log over its records. The main view shows
//! every record, or those of the filter index when it is filtered; the search view, those
//! of the search index. Both indexes hold record numbers, ascending.
//!
//! Not thread-safe: its holder (LogIndex) synchronizes it. A change of an index (appending,
//! the in-place changes for an anchor: listMain, unlistMain, listSearch, unlistSearch; clearing,
//! trim) may move what it holds (utils/sorted_numbers), so another thread reads an index only
//! under the holder's lock or while nothing changes it. A row read by its position (mainRecordAt,
//! searchRecordAt) moves the cursor of its view, a write: only under the holder's lock, even with
//! no writer; mainRecordsAt doesn't. The rows of the records before a cut go
//! from the top (trim), the positions of the others stay.
module domain.index.views;

import domain.index.filter_index : FilterIndex;
import domain.index.search_index : SearchIndex;
import utils.sorted_numbers : SortedNumbers;

struct ViewIndexes
{
    private FilterIndex _filterIndex; // the records the main view shows when it is filtered
    private SearchIndex _searchIndex; // the records the search view shows
    private bool _filtered; // the main view shows the filter index, not every record
    private size_t _firstRecord; // the records before it are gone (trim): the main view without a filter starts at it
    // Where each view's rows were read last (SortedNumbers.Cursor), shared by every reader of the view: the
    // table reads them one after another
    private SortedNumbers.Cursor _mainCursor, _searchCursor;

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
        return _filtered ? _filterIndex.length : records;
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
        return _filtered ? cast(size_t) _filterIndex.at(position, _mainCursor) : position;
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
    }

    //! The record the search view shows at `position` < searchLength: the row after the one read last costs a step
    size_t searchRecordAt(size_t position) pure nothrow @nogc
    {
        return cast(size_t) _searchIndex.at(position, _searchCursor);
    }

    //! Appends records the filter found to the main view, in order
    //! @return false if the index can't grow (2^32 entries, not enough memory)
    bool appendMain(const(FilterIndex.Type)[] records) nothrow @nogc
    {
        return _filterIndex.append(records);
    }

    //! Appends records the search found to the search view, in order
    //! @return false if the index can't grow
    bool appendSearch(const(SearchIndex.Type)[] records) nothrow @nogc
    {
        return _searchIndex.append(records);
    }

    //! @brief The position in the main view of the record `record` of `records`
    //! @return false if the view doesn't show it
    bool mainPositionOf(size_t record, size_t records, out size_t position) const pure nothrow @nogc
    {
        if (!_filtered)
        {
            position = record;
            return record >= _firstRecord && record < records;
        }
        return sortedPositionOf(_filterIndex, record, position);
    }

    //! @brief The position in the search view of the record `record`
    //! @return false if the view doesn't show it
    bool searchPositionOf(size_t record, out size_t position) const pure nothrow @nogc
    {
        return sortedPositionOf(_searchIndex, record, position);
    }

    //! @brief The row of the main view nearest to the record `record`: its own, or of the
    //! first record after it the view shows, else the last row
    //! @return false if the view is empty
    bool mainNearestOf(size_t record, size_t records, out size_t position) const pure nothrow @nogc
    {
        if (!_filtered)
            return nearestOf(record, _firstRecord, records, position);
        return sortedNearestOf(_filterIndex, record, position);
    }

    //! The row of the search view nearest to the record `record`, as mainNearestOf
    bool searchNearestOf(size_t record, out size_t position) const pure nothrow @nogc
    {
        return sortedNearestOf(_searchIndex, record, position);
    }

    //! @brief Appends to the search view the anchored records `anchored` (ascending) the
    //! main view shows at the positions [from, to)
    //! @param listed - set if there were any
    //! @return false if the index can't grow
    bool listAnchors(const(size_t)[] anchored, size_t from, size_t to, size_t records, out bool listed) nothrow @nogc
    {
        foreach (record; anchored)
        {
            size_t position;
            if (!mainPositionOf(record, records, position) || position < from || position >= to)
                continue;
            if (!_searchIndex.append(cast(SearchIndex.Type) record))
                return false;
            listed = true;
        }
        return true;
    }

    //! @brief Lists `record` in place in the filtered main view (an anchor): the rows after
    //! it move down by one
    //! @param position - where the view shows it, also when it was shown already
    //! @return true if the view didn't show it and does now
    bool listMain(size_t record, out size_t position) nothrow @nogc
    {
        assert(_filtered, "every record is shown");
        if (record > FilterIndex.Type.max || sortedPositionOf(_filterIndex, record, position))
            return false;
        return _filterIndex.insertSorted(cast(FilterIndex.Type) record);
    }

    //! @brief Takes `record` out of the filtered main view in place: the rows after it move
    //! up by one
    //! @param position - where the view showed it
    //! @return true if the view showed it
    bool unlistMain(size_t record, out size_t position) nothrow @nogc
    {
        assert(_filtered, "every record is shown");
        if (!sortedPositionOf(_filterIndex, record, position))
            return false;
        return _filterIndex.removeSorted(cast(FilterIndex.Type) record);
    }

    //! Lists `record` in place in the search view. @return true if it wasn't listed
    bool listSearch(size_t record) nothrow @nogc
    {
        size_t position;
        if (record > SearchIndex.Type.max || sortedPositionOf(_searchIndex, record, position))
            return false;
        return _searchIndex.insertSorted(cast(SearchIndex.Type) record);
    }

    //! Takes `record` out of the search view in place. @return true if it was listed
    bool unlistSearch(size_t record) nothrow @nogc
    {
        return record <= SearchIndex.Type.max && _searchIndex.removeSorted(cast(SearchIndex.Type) record);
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
        if (record <= _firstRecord)
            return;
        if (_filtered)
            releaseBelow(_filterIndex, record);
        releaseBelow(_searchIndex, record);
        _firstRecord = record;
    }

    //! Memory the indexes have taken, in bytes
    size_t reservedBytes() const pure nothrow @nogc
    {
        return _filterIndex.reservedBytes + _searchIndex.reservedBytes;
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
