//! The state of the app the user shares with AI clients (docs/stories/mcp.md, «Состояние
//! программы — по разрешению пользователя», «Этап 11»): the tabs of the window, the filters
//! and the search of each, the records selected. The window gives it (ui/mcp_window); the core
//! reads what the user shares only while the user shares it: without a window there is none.
//! Two answers are no state of the user and are read whether shared or not: the ids of the tabs
//! (tabs(false), compared only, to tell a log that is a tab no more: mcp/logs keepFormerTabs),
//! and the document of the format remembered for a file (rememberedLog).
module mcp.app_state;

import log_core.rule_filter : FilterSet;
import log_core.search_filter : SearchChip;
import utils.interval_set : Interval;

//! What the model is to ask the user for the state of the app
enum string askToShare = "ask them to turn on sharing on the MCP Server page of Log Tracy";

//! What a tool answers while the user doesn't share the state of the app
enum string notSharedText = "the user hasn't shared the state of the app with you: " ~ askToShare;

//! A tab of the window, as the user shares it
struct SharedTab
{
    uint log; /// the id of its document: the log the tools take
    string path;
    bool active; /// the tab shown
    const(FilterSet)[] filters; /// its filter sets, as the Filters page has them
    const(SearchChip)[] search; /// the chips of its search; none: no search
    const(Interval)[] selected; /// the records selected in its tables, ascending
    size_t selectedCount; /// of the records selected: more than `selected` has if it was cut
}

//! @brief The state of the app, as the window gives it
interface AppState
{
    //! @returns true while the user shares the state of the app. Any thread
    bool sharing() nothrow;

    //! @returns the tabs of the window, in their order. On the store's thread, short
    //! @param selection - with the records selected in each (SharedTab.selected): the window
    //!   asks its script and reads rows for them; false: without, to find a tab by its log
    //!   or path
    SharedTab[] tabs(bool selection);

    //! @returns the log (the id of a document) of the file at `path` in the format the user chose for
    //!   it last (the window remembers it), 0 if no document reads it so: of several documents of
    //!   the file, the one to take (a tab moved to another format, an AI session holds the one
    //!   before). Not the state the user shares: the format is the file's. On the store's thread
    uint rememberedLog(string path);
}

version (unittest)
{
    //! The state of the app of a test: tabs it gives, shared or not
    final class TestAppState : AppState
    {
        private shared bool _on;
        SharedTab[] all;
        bool[] asked; /// `selection` of each call of tabs()

        bool sharing() nothrow
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_on);
        }

        SharedTab[] tabs(bool selection)
        {
            asked ~= selection;
            return all;
        }

        uint[string] remembered; /// what rememberedLog() tells, by path

        uint rememberedLog(string path)
        {
            return remembered.get(path, 0);
        }

        void share(bool on)
        {
            import core.atomic : atomicStore;

            atomicStore(_on, on);
        }
    }
}
