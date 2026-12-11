//! The state of the app the user shares with AI clients (docs/stories/mcp.md, «Состояние
//! программы — по разрешению пользователя», «Этап 11»): the tabs of the window, the filters
//! and the search of each, the records selected. The window gives it (ui/mcp_window); the core
//! reads what the user shares only while the user shares it: without a window there is none.
//! Sharing decides what a program may take, not what a task keeps: a log a task took from a tab stays
//! the task's once sharing is off.
module mcp.app_state;

import log_core.rule_filter : FilterSet;
import log_core.search_filter : SearchChip;
import utils.interval_set : Interval;

//! What the model is to ask the user for the state of the app
enum string askToShare = "ask them to turn on sharing on the MCP Server page of Log Tracy";

//! The records selected in the tables of a tab, a part of them: from a record on, so many intervals at most
struct SharedSelection
{
    const(Interval)[] intervals; /// ascending, of the records from the one asked on
    bool more; /// records after them are selected too: asked from the end of the last, the next part
    size_t count; /// of the records selected from the one asked on (the rows not walked each counted as one)
    bool hasCurrent; /// a row of its tables is current: the one the user picked last
    size_t current; /// its record
}

//! A tab of the window, as the user shares it
struct SharedTab
{
    uint log; /// the id of its document: the log the tools take
    string path;
    bool active; /// the tab shown
    const(FilterSet)[] filters; /// its filter sets, as the Filters page has them
    const(SearchChip)[] search; /// the chips of its search; none: no search
    SharedSelection selection; /// the first part of the records selected in its tables, as tabs() was asked
}

//! @brief The state of the app, as the window gives it
interface AppState
{
    //! @returns true while the user shares the state of the app. Any thread
    bool sharing() nothrow;

    //! @returns the tabs of the window, in their order. On the store's thread, short
    //! @param selected - with the first `selected` intervals of the records selected in each (SharedTab.selection):
    //!   the window asks its tables for them; 0: none, to find a tab by its log
    SharedTab[] tabs(size_t selected);

    //! @brief The records selected in the tab of the log `log`, of it alone. On the store's thread; its tables walk
    //!   the rows of the part only (a row found by its record)
    //! @param fromRecord - the first record of the part: the end of the last interval of the part before
    //! @param max - intervals at most; 0: none, the current row and the count only
    //! @returns false if no tab has that log
    bool selection(uint log, size_t fromRecord, size_t max, out SharedSelection part);
}

version (unittest)
{
    //! The state of the app of a test: tabs it gives, shared or not; the selection of each as `all` has it, cut as
    //! asked
    final class TestAppState : AppState
    {
        private shared bool _on;
        SharedTab[] all;
        size_t[] asked; /// `selected` of each call of tabs()
        size_t[2][] parts; /// the record and the most intervals of each call of selection()

        bool sharing() nothrow
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_on);
        }

        SharedTab[] tabs(size_t selected)
        {
            asked ~= selected;
            SharedTab[] cut;
            foreach (tab; all)
            {
                tab.selection = selected ? partOf(tab.selection, 0, selected) : SharedSelection.init;
                cut ~= tab;
            }
            return cut;
        }

        bool selection(uint log, size_t fromRecord, size_t max, out SharedSelection part)
        {
            parts ~= [fromRecord, max];
            foreach (ref tab; all)
                if (tab.log == log)
                {
                    part = partOf(tab.selection, fromRecord, max);
                    return true;
                }
            return false;
        }

        // Of the selection `whole`, the part from the record `fromRecord`, `max` intervals at most; from the first
        // record, its count as given
        private static SharedSelection partOf(const SharedSelection whole, size_t fromRecord, size_t max)
        {
            import std.algorithm.comparison : maxOf = max;

            SharedSelection part;
            part.hasCurrent = whole.hasCurrent;
            part.current = whole.current;
            Interval[] taken;
            foreach (interval; whole.intervals)
            {
                if (interval.last < fromRecord)
                    continue;
                const piece = Interval(maxOf(interval.first, fromRecord), interval.last);
                part.count += piece.length;
                if (taken.length < max)
                    taken ~= piece;
                else
                    part.more = true;
            }
            part.intervals = taken;
            part.more = part.more || whole.more;
            if (fromRecord == 0 && whole.count > part.count)
                part.count = whole.count; // given whole: records past the intervals told counted too
            return part;
        }

        void share(bool on)
        {
            import core.atomic : atomicStore;

            atomicStore(_on, on);
        }
    }
}
