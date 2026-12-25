//! The filters of a document against what its view shows of them: the sets and
//! the quick filters as they are now, those the view was complete by and those
//! asked since, which a cancel of a filter goes back to, and the quick filters
//! remembered of the log. It filters nothing and knows no command
//! (ui/filter_commands does).
//! Whoever changes the filters of now tells what came of it: filterAsked if the
//! view is to be filtered by them, else alsoAdded, alsoChanged or alsoRemoved, or
//! a cancel would undo the change. Once the view is complete, markShownBy (or
//! markShown) makes those asked the ones a cancel goes back to.
module ui.viewed_filters;

import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import log_core.rule_filter;
import ui.quick_filters : QuickFilters;

import std.algorithm.searching : countUntil;
import std.array : array;

//! @returns a copy of `sets` whose rules (their conditions) the copy doesn't share: the ids of the rules kept
FilterSet[] copyOfSets(const(FilterSet)[] sets)
{
    FilterSet[] result;
    foreach (ref set; sets)
        result ~= set.dup;
    return result;
}

//! @returns the rules of a set that filter the view of a log of these columns: those of a set switched on, themselves
//! switched on, no markers, that can be applied (asked of the rules given, which may be older than those of now:
//! DocumentFilters.filters answers the same of a rule of now, by its problem found already)
const(FilterRule)[] filteringRules(const(ColumnInfo)[] columns, ref const(FilterSet) set)
{
    import std.algorithm.iteration : filter;

    if (!set.enabled)
        return null;
    return set.rules.filter!((ref r) => r.enabled && r.kind != RuleKind.Marker && ruleError(columns, r).empty).array;
}

final class ViewedFilters
{
    private const(ColumnInfo)[] _columns; // of the log: what of a set filters depends on them
    private IdentifiedFilters _now;
    private uint _lastSetId;
    private IdentifiedFilters* _shown; // those of the complete view; null: it was never complete, nothing to go back to
    private Asked[] _asked; // the filters asked since, in order: which of them the view got to is told by its filter (markShownBy)
    // The quick filters of the log as it was opened, while no view has shown others: kept while those of now set none, as
    // after a cancel of their filter. Gone once a view shows a choice, or the user asks for none (forgetRemembered)
    private QuickFilters _remembered;

    this(const(ColumnInfo)[] columns)
    {
        _columns = columns;
    }

    //! The sets as they are now. A set is changed in place; one comes or goes by addOnTop, append and remove only.
    //! Each change is followed by filterAsked or one of also* (the comment of the module)
    inout(FilterSet)[] sets() inout
    {
        return _now.sets;
    }

    //! The quick filters of now as they were chosen: the log may have no column for one (applicable of ui/quick_filters)
    QuickFilters quick() const
    {
        return _now.quick;
    }

    void quick(QuickFilters quick)
    {
        _now.quick = quick;
    }

    //! The quick filters to keep for the log: those of now, or those remembered of it while they set none
    QuickFilters quickToKeep() const
    {
        return _now.quick.any ? _now.quick : _remembered;
    }

    void addOnTop(FilterSet set)
    {
        _now.addOnTop(set, ++_lastSetId);
    }

    void append(FilterSet set)
    {
        _now.sets ~= set;
        _now.ids ~= ++_lastSetId;
    }

    //! Removes a set from those of now @returns who it was (alsoRemoved)
    uint remove(size_t set)
    {
        const id = _now.ids[set];
        _now.remove(set);
        return id;
    }

    //! Whether the view was ever complete
    bool wasShown() const
    {
        return _shown !is null;
    }

    //! The view shows the filters of now, complete
    void markShown()
    {
        _shown = new IdentifiedFilters;
        *_shown = _now.dup;
        _asked = null;
        dropRememberedIfShown();
    }

    //! The view is asked to be filtered by `filter`, made of the filters of now (null: none)
    void filterAsked(const(LogFilter!wchar) filter)
    {
        _asked ~= Asked(filter, _now.dup);
    }

    //! The view is complete by the filter `shown`: it shows the filters of the time that one was asked
    //! @returns false, nothing done, if it was not asked here
    bool markShownBy(const(LogFilter!wchar) shown)
    {
        foreach_reverse (i, ref asked; _asked)
            if (asked.filter is shown)
            {
                _shown = new IdentifiedFilters;
                *_shown = asked.filters;
                _asked = _asked[i + 1 .. $];
                dropRememberedIfShown();
                return true;
            }
        return false;
    }

    //! The view shows the filters of now with no filter, no quick filter set: the sets that filter off, their rules with
    //! their boxes. The quick filters of now are remembered: a cancel takes them off the view, not off the log
    void markUnfiltered()
    {
        markShown();
        if (_now.quick.any)
            _remembered = _now.quick;
        _shown.quick = QuickFilters.init;
        foreach (ref set; _shown.sets)
            if (filteringRules(_columns, set).length)
                set.enabled = false;
    }

    //! The set on top came and filters nothing: the view shows it already
    void alsoAdded()
    {
        eachShown((ref IdentifiedFilters shown) {
            shown.addOnTop(copyOfSets(_now.sets[0 .. 1])[0], _now.ids[0]);
        });
    }

    //! The set `id`, removed (remove), filtered nothing: it goes from what a cancel goes back to, where it filtered
    //! nothing either
    void alsoRemoved(uint id)
    {
        eachShown((ref IdentifiedFilters shown) {
            const at = shown.ids.countUntil(id);
            if (at >= 0 && filteringRules(_columns, shown.sets[at]).length == 0)
                shown.remove(at);
        });
    }

    //! A command changed the set `set` and filtered nothing anew: the view shows that already, so the sets a cancel goes back
    //! to take it too (`change`, given their copy of the set). Not what would make them filter otherwise than the view they are
    //! of: its filter may be another than the one asked since
    void alsoChanged(size_t set, scope void delegate(ref FilterSet shown) change)
    {
        eachShown((ref IdentifiedFilters shown) {
            const at = shown.ids.countUntil(_now.ids[set]);
            if (at < 0)
                return;
            auto changed = copyOfSets(shown.sets[at .. at + 1])[0];
            change(changed);
            if (filteringRules(_columns, changed) == filteringRules(_columns, shown.sets[at]))
                shown.sets[at] = changed;
        });
    }

    //! Whether the filters of now filter as those of the complete view do: their boxes and their rules, the names and the
    //! files of the sets aside. False before it was ever complete
    bool asShown() const
    {
        import std.algorithm.comparison : equal;

        static bool same(ref const(FilterSet) a, ref const(FilterSet) b) => a.enabled == b.enabled && a.rules == b.rules;
        return _shown !is null && _shown.quick == _now.quick && equal!same(_now.sets, _shown.sets);
    }

    //! Puts the filters of now back as the view shows them, with what was changed since that filters nothing (alsoAdded,
    //! alsoChanged, alsoRemoved). The filters asked stay so: the view may get to one yet (markShownBy)
    //! @returns false, nothing done, if it was never complete
    bool restoreShown()
    {
        if (_shown is null)
            return false;
        _now = _shown.dup;
        return true;
    }

    //! The user asks for no quick filters: what was remembered of the log goes
    void forgetRemembered()
    {
        _remembered = QuickFilters.init;
    }

    //! Takes over what `old`, of the document this one is opened anew from, remembers of the log, or the quick filters its
    //! view showed if those of now were only asked there. After the filters `old` had are set here: it goes by `quick`
    void inherit(const ViewedFilters old)
    {
        // A choice carried that no view has shown is remembered of nothing: a cancel of it goes back to what `old`
        // remembers, or to what its view showed
        if (old._remembered.any || !_now.quick.any)
            _remembered = old._remembered;
        else
            _remembered = old._shown is null ? QuickFilters.init : old._shown.quick;
    }

    // The view shows a choice of quick filters: it takes the place of what was remembered
    private void dropRememberedIfShown()
    {
        if (_shown.quick.any)
            forgetRemembered();
    }

    // The filters a cancel goes back to, now or once a filter asked since is what the view shows
    private void eachShown(scope void delegate(ref IdentifiedFilters shown) change)
    {
        if (_shown !is null)
            change(*_shown);
        foreach (ref asked; _asked)
            change(asked.filters);
    }
}

// The filters of one moment: the quick ones and the sets of the user, each set with who it is
private struct IdentifiedFilters
{
    FilterSet[] sets;
    uint[] ids; // by the place in `sets`
    QuickFilters quick;

    // A copy that shares no set, no rule
    IdentifiedFilters dup() const
    {
        return IdentifiedFilters(copyOfSets(sets), ids.dup, quick);
    }

    void addOnTop(FilterSet set, uint id)
    {
        sets = set ~ sets;
        ids = id ~ ids;
    }

    void remove(size_t at)
    {
        import std.algorithm.mutation : remove;

        sets = sets.remove(at);
        ids = ids.remove(at);
    }
}

// A filter asked and the filters it was made of
private struct Asked
{
    const(LogFilter!wchar) filter; // null: none
    IdentifiedFilters filters;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

@("ViewedFilters: a set added after a cancel is no set of a filter asked before it")
unittest
{
    auto viewed = new ViewedFilters(null);
    viewed.markShown(); // no sets
    viewed.addOnTop(FilterSet("Asked"));
    viewed.filterAsked(null);
    assert(viewed.restoreShown() && viewed.sets.length == 0);

    viewed.addOnTop(FilterSet("New"));
    viewed.alsoChanged(0, (ref FilterSet shown) { shown.name = "Renamed"; });
    assert(viewed.markShownBy(null) && viewed.restoreShown());
    assert(viewed.sets.length == 1 && viewed.sets[0].name == "Asked");
}

@("ViewedFilters: before the view was ever complete there is nothing to go back to")
unittest
{
    auto viewed = new ViewedFilters(null);
    viewed.addOnTop(FilterSet("Kept"));
    viewed.alsoAdded();
    assert(!viewed.wasShown && !viewed.asShown && !viewed.restoreShown());
    assert(viewed.sets.length == 1);
}
