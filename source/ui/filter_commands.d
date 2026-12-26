//! The filters of the main view of a document, apart from the window so they
//! can be tested: the commands that change the filter sets of the log and the quick filters (ui/quick_filters),
//! and their state for the filter panel. The sets, and what a cancel goes back to, are kept by ui/viewed_filters. A set is a copy: a loaded file (a
//! filter file of Log Tracy, or a .dlf for a DLT log) is
//! copied, edited in place, remembered in the settings of the log and can be
//! exported to either kind of file; no file is referred to, so a file loaded
//! for two logs doesn't tie them together.
//! Each command returns a message for the user: an error, or what was lost or
//! may not fit when it was done; "" when there is nothing to say.
module ui.filter_commands;

import utils.tr_text : english, say, TextForUser, trText, trTextOf, TrText;
import std.algorithm.iteration : map;
import std.array : array;
import formats.dlt.dlf : canLoadDlf, fromDlf, readDlf, toDlf, writeDlf;
import log_core.column_lookup : firstLevelColumn;
import log_core.filter_file;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo, LogFormat;
import log_core.log_message : LogMessage;
import log_core.rule_filter;
import ui.app_settings : copyOf, KeptFilters, SavedFilter;
import ui.quick_filters : applicable, QuickFilters, quickFiltersToJson, quickSets;
import ui.viewed_filters : copyOfSets, filteringRules, ViewedFilters;

import std.json : JSONValue;

final class DocumentFilters
{
    // What the filters need of the format of the log, not the format: a document may decode
    // by another one later (Document.loadDescriptions), of the same columns
    private const(ColumnInfo)[] _columns;
    private bool _canDlf; // the log takes the filter files of DLT (canLoadDlf)
    private string _formatId; // FormatInfo.id of the log, written to the filter files
    private void delegate(LogFilter!wchar) _apply;
    private bool delegate() _dropWaiting;
    private ViewedFilters _viewed; // the sets and the quick filters; a quick one is kept too of a log that has no column for it
    private TrText[RuleId] _problems; // why a rule isn't applied, by its id: found as it comes in
    private RuleMatcher _matcher; // compiled from the sets by rematch(); null: no rules
    private RuleIdGenerator _ruleIds; // the rules get their ids when they come in

    // The commands return their messages as TrText, the session puts them; what is made as text
    // here (the JSON of the panel, the name of a new set or rule) is put by the TextForUser
    // given, english if none

    //! @param format - of the log; its id is written to the filter files
    //! @param apply - filters the main view of the document (null: no filter)
    //! @param dropWaiting - asked when the sets come back to the filter the complete view shows (asShown): drops a
    //! filter of other sets that waits for the sort; true if it did, which takes the place of apply
    this(const(LogFormat) format, void delegate(LogFilter!wchar filter) apply, bool delegate() dropWaiting)
    {
        _columns = format is null ? null : format.columns;
        _canDlf = canLoadDlf(format);
        _formatId = format is null ? "" : format.info.id;
        _apply = apply;
        _dropWaiting = dropWaiting;
        _viewed = new ViewedFilters(_columns);
    }


    const(FilterSet)[] sets() const
    {
        return _viewed.sets;
    }

    //! @returns the id of the first rule the record matches (see
    //! RuleMatcher), an invalid one if none
    RuleId ruleOf(scope ref const(LogMessage!wchar) item) const
    {
        return _matcher is null ? RuleId.init : _matcher.firstMatch(item);
    }

    //! @returns the color "#rrggbb" of the rule `id`, empty if it has none (or there is no such rule)
    string colorOf(RuleId id) const
    {
        foreach (ref s; sets)
            foreach (ref rule; s.rules)
                if (rule.id == id)
                    return rule.rowColor;
        return "";
    }

    //! @returns true if the log has columns to filter by
    bool canFilter() const
    {
        return _columns.length > 0;
    }

    //! @brief Appends a copy of the rules of a file and filters the view with
    //! them: a .dlf (DLT logs only) or a filter file of Log Tracy (any log;
    //! one made for another format, or for a text log with other lines, is taken with a note)
    TrText loadFile(string path)
    {
        import std.algorithm.searching : canFind;
        import std.file : readText;
        import std.path : baseName;

        if (!canFilter())
            return noColumns();
        if (sets.canFind!((ref s) => s.source == path))
            return trText("{file} is loaded already: remove it to load it again", "file", baseName(path));
        FilterSet set;
        TrText[] notes;
        try
        {
            if (isDlf(path))
            {
                if (!_canDlf)
                    return trText("DLT filters (.dlf) apply to DLT logs only");
                set.name = baseName(path);
                set.rules = fromDlf(readDlf(path), notes);
            }
            else
            {
                auto file = parseFilterFile(readText(path));
                set = file.set;
                if (set.name.length == 0)
                    set.name = baseName(path);
                if (file.logFormat.length && file.logFormat != _formatId)
                    notes ~= trText("made for {format} logs: the rules on columns this log doesn't have aren't applied",
                        "format", file.logFormat);
                else if (set.rules.canFind!((ref r) => r.conditions.canFind!((ref c) => isOnAnotherColumn(_columns, c))))
                    notes ~= trText("some rules are made for a log with other lines: they aren't applied, edit them to choose columns of this log");
            }
        }
        catch (Exception e)
            return trText("Can't load the filter: {reason}", "reason", trTextOf(e));
        set.source = path;
        identify(set);
        _viewed.addOnTop(set); // the newest on top
        rematch();
        if (filtersView(set))
            apply();
        else
            _viewed.alsoAdded();
        return noteOf(baseName(path), notes);
    }

    //! @brief Adds an empty set on top, to add rules to
    TrText newSet(TextForUser text = null)
    {
        if (!canFilter())
            return noColumns();
        FilterSet set;
        set.name = say(text, trText("New Filter")); // a name of the user's, in the language of now
        _viewed.addOnTop(set);
        _viewed.alsoAdded();
        return TrText.init;
    }

    //! @brief Writes a set to a file, with the switches of its rules (all off
    //! if the set is): a .dlf (DLT logs only; what it can't hold is dropped
    //! and named) or a filter file of Log Tracy. The set remembers the file.
    TrText exportSet(size_t set, string path)
    {
        import std.path : baseName;
        import utils.whole_file : writeWhole;

        if (set >= sets.length)
            return noSuchSet();
        auto exported = &_viewed.sets[set];
        // What filters is written: the rules of a set switched off are off
        auto written = *exported;
        written.rules = copyOf(exported.rules);
        if (!written.enabled)
            foreach (ref rule; written.rules)
                rule.enabled = false;
        TrText[] notes;
        try
        {
            if (isDlf(path))
            {
                if (!_canDlf)
                    return trText("DLT filters (.dlf) are for DLT logs only");
                writeDlf(path, toDlf(written.rules, notes));
                exported.name = baseName(path); // a .dlf has no name of its own
            }
            else
            {
                const text = filterFileJson(written, _formatId);
                writeWhole(path, (scope write) { write(cast(const(ubyte)[]) text); });
            }
        }
        catch (Exception e)
            return trText("Can't export the filter: {reason}", "reason", trTextOf(e));
        exported.source = path;
        _viewed.alsoChanged(set, (ref FilterSet shown) { shown.name = exported.name; shown.source = path; });
        return noteOf(baseName(path), notes);
    }

    //! The filters as they are saved for the log: copies of the rules of the sets, without
    //! their ids (a rule gets a new one when it is restored). The quick filters may be ones the view is not filtered
    //! by (quick): those a cancel took off it (ViewedFilters.quickToKeep)
    KeptFilters saved() const
    {
        KeptFilters result;
        result.quick = _viewed.quickToKeep;
        foreach (ref s; sets)
        {
            auto rules = copyOf(s.rules);
            foreach (ref rule; rules)
                rule.id = RuleId.init;
            result.sets ~= SavedFilter(s.name, s.source, s.enabled, rules);
        }
        return result;
    }

    //! The filters for a document opened anew in the same tab: saved, but the quick ones as the view has them or was
    //! asked to; those only kept for the log go after them (inherit)
    KeptFilters carried() const
    {
        auto result = saved();
        result.quick = _viewed.quick;
        return result;
    }

    //! @brief Takes over what `old`, the filters of the document this one is opened anew from, keeps for the log.
    //! After `restore` or `take` of what it carried
    void inherit(const DocumentFilters old)
    {
        _viewed.inherit(old._viewed);
    }

    //! @brief Takes the filters saved for the log and filters the view with them
    void restore(in KeptFilters filters)
    {
        // The view of a log just opened has no filter yet: a cancel of theirs goes back to it, the sets kept, off
        const opened = !_viewed.wasShown;
        const filtering = take(filters);
        if (opened)
            markUnfiltered();
        if (filtering)
            apply();
    }

    //! @brief Takes the filters saved for the log, without filtering the view by them (viewFilter). Of a log with no
    //! columns to filter by the quick ones only are taken, to be saved again
    //! @return whether they filter it
    bool take(in KeptFilters filters)
    {
        _viewed.takeQuick(filters.quick);
        if (!canFilter())
            return false;
        bool changed = quickSets(_columns, _viewed.quick).length > 0;
        foreach (ref saved; filters.sets)
        {
            FilterSet set;
            set.name = saved.name;
            set.source = saved.source;
            set.enabled = saved.enabled;
            set.rules = copyOf(saved.rules);
            identify(set);
            changed |= filtersView(set);
            _viewed.append(set);
        }
        rematch();
        return changed;
    }

    //! The filter of the view by the sets and the quick filters: null if they filter nothing
    LogFilter!wchar viewFilter() const
    {
        return ColumnFilter.compile(_columns, filteringSets);
    }

    //! What the view is filtered by, as sets of rules: those of the quick filters, then every set of the user as it is, with
    //! what filters nothing too (one switched off, a marker). Copies, for another thread too
    FilterSet[] filteringSets() const
    {
        return quickSets(_columns, _viewed.quick) ~ copyOfSets(sets);
    }

    //! The columns of the log the rules and the quick filters are of
    const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    //! The quick filters the view is filtered by, or is to be once a filter asked is done
    QuickFilters quick() const
    {
        return applicable(_columns, _viewed.quick);
    }

    //! @brief Filters the view by the quick filters `chosen` in place of those of now (quick), of what the sets show. Those
    //! the log can't be filtered by (`applicable`; ViewedFilters.quick has them, of another format of it) stay as they are
    //! @return why nothing changed: `chosen` has one that is not `applicable` to the log; empty if it is done
    TrText setQuick(QuickFilters chosen)
    {
        import std.algorithm.searching : countUntil;

        const taken = applicable(_columns, chosen);
        if (taken.hiddenLevels != chosen.hiddenLevels)
            return trText("this log has no levels to filter by");
        foreach (ref values; chosen.values)
            if (taken.values.countUntil!((ref v) => v.columnId == values.columnId) < 0)
                return trText("no column \"{column}\" in this log", "column", values.columnId);
        if (_viewed.chooseQuick(chosen))
            apply();
        return TrText.init;
    }

    //! @brief Removes a set
    TrText remove(size_t set)
    {
        if (set >= sets.length)
            return noSuchSet();
        const changed = filtersView(sets[set]);
        foreach (ref r; sets[set].rules)
            _problems.remove(r.id);
        const id = _viewed.remove(set);
        rematch();
        if (changed)
            apply();
        else
            _viewed.alsoRemoved(id);
        return TrText.init;
    }

    //! @brief Switches a whole set on or off
    TrText enableSet(size_t set, bool enabled)
    {
        if (set >= sets.length)
            return noSuchSet();
        _viewed.sets[set].enabled = enabled;
        rematch();
        if (filtersView(sets[set], true))
            apply();
        else
            _viewed.alsoChanged(set, (ref FilterSet shown) { shown.enabled = enabled; });
        return TrText.init;
    }

    //! @brief Renames a set; the name is trimmed, an empty one (or one of
    //! spaces only) leaves the old name
    TrText renameSet(size_t set, string name)
    {
        import std.string : strip;

        if (set >= sets.length)
            return noSuchSet();
        if (name.strip.length)
        {
            _viewed.sets[set].name = name.strip;
            _viewed.alsoChanged(set, (ref FilterSet shown) { shown.name = name.strip; });
        }
        return TrText.init;
    }

    //! @brief Switches one rule of a set on or off
    TrText enableRule(size_t set, size_t rule, bool enabled)
    {
        if (set >= sets.length || rule >= sets[set].rules.length)
            return noSuchSet();
        auto target = &_viewed.sets[set].rules[rule];
        target.enabled = enabled;
        rematch();
        if (sets[set].enabled && filters(*target, true)) // markers don't change what is shown
            apply();
        else
            _viewed.alsoChanged(set, (ref FilterSet shown) { changeRule(shown, target.id, (ref r) { r.enabled = enabled; }); });
        return TrText.init;
    }

    //! Remembers the sets and the quick filters as the view shows them: they are what it shows, complete
    void markShown()
    {
        _viewed.markShown();
    }

    //! Remembers the sets and the quick filters the complete view is filtered by: those of the time its filter `shown` (Document.viewFilter) was
    //! asked, another may have been asked since.
    //! @returns false, nothing done, if it was not asked here (a document taken with it)
    bool markShownBy(const(LogFilter!wchar) shown)
    {
        return _viewed.markShownBy(shown);
    }

    //! Remembers the sets as a view with no filter shows them, no quick filter set: those that filter off, their rules with their boxes (switched on
    //! again, a set filters as it did), the others as they are. For sets taken whose filter is only asked for yet. The
    //! quick filters taken stay kept for the log: a cancel takes them off the view only
    void markUnfiltered()
    {
        _viewed.markUnfiltered();
    }

    //! Whether the sets and the quick filters filter as they did when the view was complete (markShown): their boxes and their rules,
    //! the names and the files of the sets aside. The view shows their filter. False before it was ever complete
    bool asShown() const
    {
        return _viewed.asShown;
    }

    //! Puts the sets and the quick filters back as the view shows them: as they were when it was complete (markShown), with what was changed
    //! since that filters nothing (a marker, a name, a file: alsoAdded, alsoChanged, alsoRemoved of ViewedFilters); filters nothing. For a filter the user cancelled
    //! while it waited (Document.CancelOutcome.dropped), which never touched the view. Before the view was ever
    //! complete (sets taken and nothing marked, take) they stay: the cancel leaves them as they are
    void restoreShown()
    {
        if (!_viewed.restoreShown())
            return;
        _problems = null;
        foreach (ref set; sets)
            findProblems(set);
        rematch();
    }

    //! Puts the filters back (restoreShown) and filters the view anew: for a running
    //! filter the user cancelled (Document.CancelOutcome.stopped), which left the view incomplete
    TrText restoreShownAndFilter()
    {
        if (!_viewed.wasShown)
            return TrText.init;
        restoreShown();
        apply();
        return TrText.init;
    }

    //! A new rule for the editor, as ruleJson gives a rule; named in the language of now
    JSONValue newRuleJson(TextForUser text = null) const
    {
        FilterRule rule;
        rule.name = say(text, trText("New Rule"));
        return rulesToJson([rule])[0];
    }

    //! A rule for the editor, as a filter file has it; null if there is no such rule
    JSONValue ruleJson(size_t set, size_t rule) const
    {
        if (set >= sets.length || rule >= sets[set].rules.length)
            return JSONValue(null);
        return rulesToJson(sets[set].rules[rule .. rule + 1])[0];
    }

    //! @brief Appends a rule (as a filter file has it) to a set
    TrText addRule(size_t set, string json)
    {
        if (set >= sets.length)
            return noSuchSet();
        return edit(set, json, RuleId.init);
    }

    //! @brief Replaces a rule of a set, as addRule takes it
    TrText updateRule(size_t set, size_t rule, string json)
    {
        if (set >= sets.length || rule >= sets[set].rules.length)
            return noSuchSet();
        return edit(set, json, sets[set].rules[rule].id);
    }

    //! @brief Checks a rule for the editor, as addRule takes it
    //! @returns {error, conditions: [what is wrong with each condition, "" if
    //! nothing], missing: [whether its column is one the log doesn't have: hasColumnOf]};
    //! error says why the rule can't be read at all, "" if it can. A
    //! condition on a missing column isn't a mistake: the rule isn't applied
    //! to this log, as when it is loaded.
    JSONValue checkRule(string json, TextForUser text = null) const
    {
        import std.json : parseJSON;

        const columns = _columns;
        FilterRule rule;
        try
            rule = ruleFromJson(parseJSON(json));
        catch (Exception e)
            return JSONValue(["error": JSONValue(say(text, trText("Invalid rule: {reason}", "reason", trTextOf(e)))),
                "conditions": JSONValue.emptyArray, "missing": JSONValue.emptyArray]);
        bool[] missing;
        foreach (ref c; rule.conditions)
            missing ~= !hasColumnOf(_columns, c);
        return JSONValue([
            "error": JSONValue(""),
            "conditions": JSONValue(conditionErrors(columns, rule).map!(error => say(text, error)).array),
            "missing": JSONValue(missing),
        ]);
    }

    //! @brief Removes a rule of a set
    TrText removeRule(size_t set, size_t rule)
    {
        import std.algorithm.mutation : remove;

        if (set >= sets.length || rule >= sets[set].rules.length)
            return noSuchSet();
        const changed = sets[set].enabled && filters(sets[set].rules[rule]);
        const id = sets[set].rules[rule].id;
        _problems.remove(id);
        _viewed.sets[set].rules = _viewed.sets[set].rules.remove(rule);
        rematch();
        if (changed)
            apply();
        else
            _viewed.alsoChanged(set, (ref FilterSet shown) { shown.rules = shown.rules.remove!(r => r.id == id); });
        return TrText.init;
    }

    //! The state of the filter panel: {canFilter, canDlf, active, quick: the quick filters that filter the log
    //! (quickFiltersToJson), quickColumns: {the id of each column they have values of: its title}, sets: [{name,
    //! source, fileName, enabled, rules: [{name, kind, enabled, color,
    //! error, id}]}]}. canFilter tells whether the log has columns to filter by,
    //! canDlf whether .dlf files apply to it; fileName is the file to offer
    //! on export: the source, or <name>.<format>.logfilter; kind is
    //! "include", "exclude" or "marker"; error says why a rule isn't
    //! applied, "" if it is. active tells whether any rule works on the log:
    //! filters the view or colors its rows (works()).
    JSONValue toJson(TextForUser text = null) const
    {
        JSONValue[] sets;
        foreach (ref s; this.sets)
        {
            JSONValue[] rules;
            foreach (ref rule; s.rules)
                rules ~= JSONValue([
                    "name": JSONValue(rule.name),
                    "kind": JSONValue(kindWords[rule.kind]), // as in a filter file
                    "enabled": JSONValue(rule.enabled),
                    "color": JSONValue(rule.rowColor), // the script uses it as it is
                    "error": JSONValue(say(text, problemOf(rule))), // see identify()
                    "id": JSONValue(cast(long) rule.id.toInt()), // a row refers to the rule it matches by it
                ]);
            sets ~= JSONValue([
                "name": JSONValue(s.name),
                "source": JSONValue(s.source),
                "fileName": JSONValue(s.source.length ? s.source : filterFileName(s.name, _formatId)),
                "enabled": JSONValue(s.enabled),
                "rules": JSONValue(rules),
            ]);
        }
        auto quickColumns = JSONValue.emptyObject;
        foreach (ref chosen; quick.values)
            foreach (ref column; _columns)
                if (column.id == chosen.columnId)
                    quickColumns.object[column.id] = JSONValue(column.title);
        return JSONValue([
            "canFilter": JSONValue(canFilter()),
            "canDlf": JSONValue(_canDlf),
            "active": JSONValue(active()),
            "quick": quickFiltersToJson(quick),
            "quickColumns": quickColumns,
            "sets": JSONValue(sets),
        ]);
    }

    private static TrText noSuchSet() => trText("no such filter");
    private static TrText noColumns() => trText("this log has no columns to filter by");

    private static bool isDlf(string path)
    {
        import std.path : extension;
        import std.uni : icmp;

        return icmp(extension(path), ".dlf") == 0;
    }

    //! The notes of a command on a file, one per line; none if there are none
    private static TrText noteOf(string file, const(TrText)[] notes)
    {
        if (notes.length == 0)
            return TrText.init;
        TrText lines = notes[0];
        foreach (note; notes[1 .. $])
            lines = trText("{lines}\n{line}", "lines", lines, "line", note);
        return trText("{file}: {notes}", "file", file, "notes", lines);
    }

    //! @brief Changes the rules of a set by a rule parsed from `json`. A rule
    //! switched on must have no mistake in a condition on a column of the log;
    //! one switched off is taken with its errors, as a loaded one is, so it
    //! can be renamed or switched off before it is fixed. A condition on a
    //! column the log doesn't have (hasColumnOf) only keeps the rule from being applied.
    //! The conditions of the rows of the editor come with no start of a line: they are bound to the columns
    //! of the log here (bindToLog).
    //! The rule takes the place of the one of the id `known`, or comes last if that is invalid: a new one.
    private TrText edit(size_t set, string json, RuleId known)
    {
        import std.json : parseJSON;

        FilterRule rule;
        try
            rule = ruleFromJson(parseJSON(json));
        catch (Exception e)
            return trText("Invalid rule: {reason}", "reason", trTextOf(e));
        // A mistake in a condition on a column of the log is refused; one on a
        // column the log doesn't have only keeps the rule from being applied
        if (rule.enabled)
            foreach (i, error; conditionErrors(_columns, rule))
                if (!error.empty && hasColumnOf(_columns, rule.conditions[i]))
                    return error;
        bindToLog(_columns, rule);
        rule.id = known.isValid ? known : _ruleIds.popId();

        void put(ref FilterSet target, FilterRule own)
        {
            if (known.isValid)
                changeRule(target, known, (ref r) { r = own; });
            else
                target.rules ~= own;
        }

        const before = filteringRules(_columns, sets[set]);
        put(_viewed.sets[set], rule);
        findProblem(rule);
        rematch();
        if (filteringRules(_columns, sets[set]) != before) // a marker beside the rules that filter doesn't change what is shown
            apply();
        else
            _viewed.alsoChanged(set, (ref FilterSet shown) { put(shown, copyOf([rule])[0]); });
        return TrText.init;
    }

    //! Changes the rule `id` of a set, if it has it
    private static void changeRule(ref FilterSet set, RuleId id, scope void delegate(ref FilterRule) change)
    {
        foreach (ref rule; set.rules)
            if (rule.id == id)
                change(rule);
    }

    //! @returns why the rule can't be applied to this log (see ruleError), empty if it can
    TrText problemOf(ref const(FilterRule) rule) const
    {
        if (auto problem = rule.id in _problems)
            return *problem;
        return TrText.init;
    }

    //! The rules that can't be applied to this log get their error kept by their id, so it is
    //! found once, not each time the panel is shown
    private void findProblems(ref const(FilterSet) set)
    {
        foreach (ref rule; set.rules)
            findProblem(rule);
    }

    private void findProblem(ref const(FilterRule) rule)
    {
        const problem = ruleError(_columns, rule);
        if (problem.empty)
            _problems.remove(rule.id);
        else
            _problems[rule.id] = problem;
    }

    //! @returns true if the rule filters the view (or would, when `anyState`,
    //! were it switched on): an include or exclude rule that can be applied. Of a rule of now only, whose problem is
    //! found already; of any other, as those the view shows, filteringRules (ui/viewed_filters) asks anew
    private bool filters(ref const(FilterRule) rule, bool anyState = false) const
    {
        return (anyState || rule.enabled) && rule.kind != RuleKind.Marker && problemOf(rule).empty;
    }

    //! @returns true if the rule works on the log: it filters the view, or it
    //! is a marker the rows take the color of (RuleMatcher)
    private bool works(ref const(FilterRule) rule) const
    {
        return filters(rule) || (rule.enabled && rule.kind == RuleKind.Marker
            && rule.rowColor.length && problemOf(rule).empty);
    }

    //! @returns true if any rule of a set switched on works on the log, or a quick filter does
    private bool active() const
    {
        import std.algorithm.searching : any;

        return quick.any || sets.any!(set => set.enabled && set.rules.any!(r => works(r)));
    }

    //! @returns true if the set filters the view (or would, when `anyState`,
    //! were it switched on)
    private bool filtersView(ref const(FilterSet) set, bool anyState = false) const
    {
        import std.algorithm.searching : any;

        return (anyState || set.enabled) && set.rules.any!(r => filters(r));
    }

    //! Gives the rules of a set that comes in their ids and binds them to its columns
    //! and finds why the ones that can't be applied can't (findProblems)
    private void identify(ref FilterSet set)
    {
        foreach (ref rule; set.rules)
        {
            rule.id = _ruleIds.popId();
            bindToLog(_columns, rule);
        }
        findProblems(set);
    }

    //! Compiles the matcher of the records from the rules, after a change of them
    private void rematch()
    {
        _matcher = RuleMatcher.compile(_columns, sets);
    }

    //! Filters the view with the enabled rules
    private void apply()
    {
        if (asShown() && _dropWaiting())
            return;
        auto filter = viewFilter;
        _viewed.filterAsked(filter);
        _apply(filter);
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.fields : beginDltRecord;

    //! The filters of a DLT document whose view filter is kept in `applied`
    private final class Fixture
    {
        LogFilter!wchar applied;
        int applyCount;
        int backs; // the sets came back to the filter the view shows (dropWaiting)
        bool dropsWaiting; // what dropWaiting answers: a filter that waits is dropped in place of applying
        DocumentFilters filters;

        this(const(LogFormat) format = new DltFormat())
        {
            filters = new DocumentFilters(format, (f) { applied = f; ++applyCount; }, () { ++backs; return dropsWaiting; });
        }

        //! The first rule a record of the app matches
        RuleId ruleOf(string appId)
        {
            LogMessage!wchar msg;
            msg.beginDltRecord("ECU1", appId, "CTX1");
            return filters.ruleOf(msg);
        }

        //! The id of a rule
        RuleId idOf(size_t set, size_t rule)
        {
            return filters.sets[set].rules[rule].id;
        }

        //! Whether a record of the app is shown by the applied filter
        bool shows(string appId)
        {
            LogMessage!wchar msg;
            msg.beginDltRecord("ECU1", appId, "CTX1");
            return applied is null || applied.matches(msg);
        }
    }

    //! A temporary .dlf of the <filter> bodies; remove(path) after use
    private string makeDlf(string name, string[] filters...)
    {
        import std.file : tempDir, write;
        import std.path : buildPath;

        string xml = "<dltfilter>";
        foreach (f; filters)
            xml ~= "<filter>" ~ f ~ "</filter>";
        const path = buildPath(tempDir(), name);
        write(path, xml ~ "</dltfilter>");
        return path;
    }

    //! A temporary filter file of Log Tracy; remove(path) after use
    private string makeLogfilter(string name, string content)
    {
        import std.file : tempDir, write;
        import std.path : buildPath;

        const path = buildPath(tempDir(), name);
        write(path, content);
        return path;
    }

    //! A rule of the app, as a filter file and the editor have it
    private string appRule(string name, string appId, bool enabled = true)
    {
        import std.format : format;

        return format(`{"name": "%s", "enabled": %s, "conditions": [{"column": "app", "check": "equals", "value": "%s"}]}`,
            name, enabled, appId);
    }

    //! appRule of a marker
    private string markerRule(string name, string appId)
    {
        return coloredAppRule(name, appId)[0 .. $ - 1] ~ `, "kind": "marker"}`;
    }

    //! appRule with a color
    private string coloredAppRule(string name, string appId)
    {
        return appRule(name, appId)[0 .. $ - 1] ~ `, "color": "#00ff00"}`;
    }

    //! The body of an enabled filter of the app
    private string appFilter(string appId, int type = 0)
    {
        import std.format : format;

        return format("<type>%s</type><name>%s</name><enablefilter>1</enablefilter>"
                ~ "<applicationid>%s</applicationid><enableapplicationid>1</enableapplicationid>",
                type, appId, appId);
    }
}

@("DocumentFilters: a loaded .dlf filters the view; sets are appended")
unittest
{
    import std.file : remove;

    const first = makeDlf("filters_first.dlf", appFilter("APP1"));
    const second = makeDlf("filters_second.dlf", appFilter("APP2"));
    scope (exit)
    {
        remove(first);
        remove(second);
    }

    auto fx = new Fixture();
    assert(fx.filters.loadFile(first).empty);
    assert(fx.shows("APP1") && !fx.shows("APP2"));
    assert(fx.filters.loadFile(second).empty);
    assert(fx.shows("APP1") && fx.shows("APP2") && !fx.shows("APP3"));
    assert(fx.filters.sets.length == 2);
    assert(fx.filters.sets[1].name == "filters_first.dlf" && fx.filters.sets[1].source == first);
}

@("DocumentFilters: a filter file of Log Tracy is loaded for any log, one of another format with a note")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.algorithm.searching : canFind;
    import std.file : remove;

    const path = makeLogfilter("filters_native.dlt.logfilter", `{"type": "log-tracy-filter", "version": 1,
        "logFormat": "dlt", "name": "Apps", "rules": [` ~ appRule("One", "APP1") ~ `]}`);
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(fx.filters.sets[0].name == "Apps" && fx.filters.sets[0].source == path);
    assert(fx.shows("APP1") && !fx.shows("APP2"));

    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Threadtime));
    const note = logcat.filters.loadFile(path);
    assert(english(note).canFind("made for dlt"), english(note));
    assert(logcat.filters.sets.length == 1 && !logcat.filters.problemOf(logcat.filters.sets[0].rules[0]).empty,
        "logcat has no app column: not applied");
}

@("DocumentFilters: a set loaded already, a broken file, a .dlf for another log are refused")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.algorithm.searching : canFind;
    import std.file : remove;

    const path = makeDlf("filters_twice.dlf", appFilter("APP1"));
    const broken = makeLogfilter("filters_broken.logfilter", "{");
    scope (exit)
    {
        remove(path);
        remove(broken);
    }

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(english(fx.filters.loadFile(path)).canFind("filters_twice.dlf"), "names the file loaded already");
    assert(!fx.filters.loadFile("/nonexistent/filter.dlf").empty);
    assert(!fx.filters.loadFile(broken).empty);
    assert(fx.filters.sets.length == 1);

    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Threadtime));
    assert(english(logcat.filters.loadFile(path)).canFind("DLT"));
    assert(logcat.filters.sets.length == 0 && logcat.applyCount == 0);
    assert(logcat.filters.toJson()["canFilter"].boolean && !logcat.filters.toJson()["canDlf"].boolean);
}

@("DocumentFilters: restoreShownAndFilter puts the sets as the complete view had them and filters it anew")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_restore.dlf", appFilter("APP1"), appFilter("APP2"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    fx.filters.markShown();
    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.filters.enableSet(0, false).empty);
    assert(fx.filters.restoreShownAndFilter().empty);
    assert(fx.filters.sets[0].enabled && fx.filters.sets[0].rules[0].enabled && fx.filters.sets[0].rules[1].enabled);
    assert(fx.shows("APP2") && !fx.shows("APP3"), "the view shows what the boxes say");


    // A set that filters, removed since, comes back to its place: the sets filter as the view did
    assert(fx.filters.newSet().empty);
    fx.filters.markShown();
    assert(fx.filters.remove(1).empty);
    assert(fx.filters.restoreShownAndFilter().empty);
    assert(fx.filters.sets.length == 2 && fx.filters.sets[0].rules.length == 0 && fx.filters.sets[1].rules.length == 2);
    assert(fx.shows("APP2") && !fx.shows("APP3"));
}

@("DocumentFilters: restoreShown puts the sets whole as the complete view had them, rules edited too, and filters nothing")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_restore_shown.dlf", appFilter("APP1"), appFilter("APP2"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    fx.filters.markShown();
    const shown = fx.filters.saved();
    const ids = [fx.idOf(0, 0), fx.idOf(0, 1)];
    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.filters.updateRule(0, 0, appRule("Three", "APP3")).empty);
    const applies = fx.applyCount;
    fx.filters.restoreShown();
    assert(fx.filters.saved() == shown, "the panel as the view shows it");
    assert([fx.idOf(0, 0), fx.idOf(0, 1)] == ids, "the rules keep their ids: their colors");
    assert(fx.applyCount == applies, "the view shows them already");
    assert(fx.filters.restoreShownAndFilter().empty);
    assert(fx.shows("APP1") && fx.shows("APP2") && !fx.shows("APP3"), "the conditions of the rules as they were");
}

@("DocumentFilters: restoreShown keeps the names and the files the sets have now, and those removed that filtered nothing")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_restore_names.dlf", appFilter("APP1"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(fx.filters.newSet().empty);
    fx.filters.markShown(); // the new set on top, the one of the file under it
    assert(fx.filters.renameSet(1, "Renamed").empty);
    assert(fx.filters.enableSet(1, false).empty);
    assert(fx.filters.remove(0).empty);
    fx.filters.restoreShown();
    assert(fx.filters.sets.length == 1 && fx.filters.sets[0].enabled, "the empty set stays removed, the box as shown");
    assert(fx.filters.sets[0].name == "Renamed", "the rename stays");
    assert(fx.filters.sets[0].source == path);
}

@("DocumentFilters: what filters nothing is not undone by a cancel of a filter asked before it or after")
unittest
{
    auto fx = new Fixture();
    fx.filters.restore(KeptFilters.init); // a log just opened, with no filters
    fx.filters.markShown();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, markerRule("One", "APP1")).empty);
    assert(fx.filters.addRule(0, markerRule("Two", "APP2")).empty);
    const ids = [fx.idOf(0, 0), fx.idOf(0, 1)];
    assert(fx.filters.addRule(0, appRule("Only", "APP1")).empty); // filters
    // While it runs: a marker added, one edited, one removed, a set added, one renamed
    assert(fx.filters.addRule(0, markerRule("Three", "APP3")).empty);
    assert(fx.filters.updateRule(0, 0, markerRule("First", "APP1")).empty);
    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.filters.newSet().empty);
    assert(fx.filters.renameSet(1, "Marks").empty);

    fx.filters.restoreShownAndFilter();
    assert(fx.filters.sets.length == 2 && fx.filters.sets[1].name == "Marks");
    assert(fx.filters.sets[1].rules.map!(r => r.name).array == ["First", "Two", "Three"], "only the rule that filters goes");
    assert([fx.idOf(1, 0), fx.idOf(1, 1)] == ids);
    assert(!fx.filters.sets[1].rules[1].enabled, "switched off by the user");
    assert(fx.applied is null);

    assert(fx.filters.removeRule(1, 0).empty && fx.filters.remove(0).empty);
    assert(fx.filters.addRule(0, appRule("Only", "APP1")).empty);
    fx.filters.restoreShown();
    assert(fx.filters.sets.length == 1 && fx.filters.sets[0].rules.map!(r => r.name).array == ["Two", "Three"],
        "what was removed stays removed");
}

@("DocumentFilters: a change that filters nothing now but would change what the view shows is undone by a cancel")
unittest
{
    auto fx = new Fixture();
    fx.filters.restore(KeptFilters.init);
    assert(fx.filters.newSet().empty && fx.filters.addRule(0, appRule("Only", "APP1")).empty);
    fx.filters.markShown();
    assert(fx.filters.enableRule(0, 0, false).empty); // filters: the view is built anew
    assert(fx.filters.enableSet(0, false).empty); // nothing of it filters any more
    assert(fx.filters.remove(0).empty);
    fx.filters.restoreShownAndFilter();
    assert(fx.filters.sets.length == 1 && fx.filters.sets[0].enabled && fx.filters.sets[0].rules[0].enabled);
    assert(fx.shows("APP1") && !fx.shows("APP2"), "the boxes are what the view showed");
}

@("DocumentFilters: a cancel of the filters a log is opened with switches off the sets that filter alone, their rules keep their boxes")
unittest
{
    auto made = new Fixture();
    assert(made.filters.newSet().empty && made.filters.addRule(0, appRule("Only", "APP1")).empty);
    assert(made.filters.addRule(0, appRule("Off", "APP2", false)).empty);
    assert(made.filters.newSet().empty && made.filters.addRule(0, markerRule("Mark", "APP3")).empty);

    auto fx = new Fixture();
    fx.filters.restore(made.filters.saved);
    fx.filters.restoreShownAndFilter();
    assert(fx.applied is null, "the view as it was opened");
    const sets = fx.filters.sets;
    assert(sets[0].enabled && sets[0].rules[0].enabled, "markers don't change what is shown");
    assert(!sets[1].enabled);
    assert(sets[1].rules[0].enabled && !sets[1].rules[1].enabled, "switched on again, the set filters as it did");
}

@("DocumentFilters: sets back to the filter the complete view shows are told so (dropWaiting), its answer in place of the filter; a rule edited is another")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_back_to_shown.dlf", appFilter("APP1"), appFilter("APP2"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(fx.backs == 0, "no view complete yet");
    fx.filters.markShown();
    assert(fx.filters.renameSet(0, "Renamed").empty);
    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.backs == 0);
    auto applies = fx.applyCount;
    fx.dropsWaiting = true;
    assert(fx.filters.enableRule(0, 1, true).empty);
    assert(fx.backs == 1 && fx.applyCount == applies, "back, its name aside: what waited dropped, nothing filtered");
    fx.dropsWaiting = false;
    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.filters.enableRule(0, 1, true).empty);
    assert(fx.backs == 2 && fx.applyCount == applies + 2, "nothing waited: filtered as before");
    assert(fx.filters.updateRule(0, 0, appRule("Three", "APP3")).empty);
    assert(fx.backs == 2, "a rule edited, its boxes the same: another filter");
}

@("DocumentFilters: a set and a rule are switched off and on, a removed set stops filtering")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_toggle.dlf", appFilter("APP1"), appFilter("APP2"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(fx.shows("APP1") && fx.shows("APP2") && !fx.shows("APP3"));

    assert(fx.filters.enableRule(0, 1, false).empty);
    assert(fx.shows("APP1") && !fx.shows("APP2"));
    assert(!fx.filters.sets[0].rules[1].enabled);

    assert(fx.filters.enableSet(0, false).empty);
    assert(fx.applied is null, "no enabled rule: no filter");
    assert(fx.filters.enableSet(0, true).empty);
    assert(fx.shows("APP1") && !fx.shows("APP2"), "the rule states are kept");

    assert(fx.filters.remove(0).empty);
    assert(fx.filters.sets.length == 0 && fx.applied is null);
    assert(!fx.filters.remove(0).empty, "no such set");
    assert(!fx.filters.enableRule(5, 0, true).empty);
}

version (Posix)
@("DocumentFilters: an export that fails leaves the file there as it was")
unittest
{
    import core.sys.posix.signal : SIG_IGN, signal;
    import core.sys.posix.sys.resource : getrlimit, rlimit, RLIMIT_FSIZE, setrlimit;
    import std.file : readText, remove, tempDir, write;
    import std.path : buildPath;

    enum SIGXFSZ = 25; // druntime has no name for it
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty && fx.filters.addRule(0, appRule("One", "APP1")).empty);
    foreach (name; ["filters_export_full.dlt.logfilter", "filters_export_full.dlf"])
    {
        const path = buildPath(tempDir(), name);
        write(path, "the filters of before");
        scope (exit)
            remove(path);
        rlimit before;
        getrlimit(RLIMIT_FSIZE, &before);
        rlimit full = before;
        full.rlim_cur = 0; // not a byte more can be written, as on a full disk
        auto handler = signal(SIGXFSZ, SIG_IGN);
        setrlimit(RLIMIT_FSIZE, &full);
        const message = fx.filters.exportSet(0, path);
        setrlimit(RLIMIT_FSIZE, &before);
        signal(SIGXFSZ, handler);
        assert(!message.empty, "said");
        assert(readText(path) == "the filters of before");
        assert(fx.filters.sets[0].source.length == 0);
    }
}

@("DocumentFilters: a set is renamed, its name trimmed; an empty name or one of spaces leaves the old one")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.renameSet(0, "  Errors of APP1 ").empty);
    assert(fx.filters.sets[0].name == "Errors of APP1", fx.filters.sets[0].name);
    assert(fx.filters.saved().sets[0].name == "Errors of APP1", "kept for the log");
    assert(fx.filters.renameSet(0, "").empty && fx.filters.sets[0].name == "Errors of APP1");
    assert(fx.filters.renameSet(0, " \t ").empty && fx.filters.sets[0].name == "Errors of APP1");
    assert(!fx.filters.renameSet(3, "Other").empty, "no such set");
}

@("DocumentFilters: switching a marker rule, or a set of markers only, doesn't filter the view again")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_marker.dlf", appFilter("APP1", 2));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    const count = fx.applyCount;
    assert(fx.filters.enableRule(0, 0, false).empty);
    assert(fx.filters.enableSet(0, false).empty && fx.filters.enableSet(0, true).empty);
    assert(fx.filters.remove(0).empty);
    assert(fx.applyCount == count);
}

@("DocumentFilters: every rule that comes in gets a new id; an edited rule keeps its own")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_ids.dlf", appFilter("APP1"), appFilter("APP2"));
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.newSet().empty && fx.filters.loadFile(path).empty);
    assert(fx.filters.addRule(1, appRule("Three", "APP3")).empty);
    const ids = [fx.idOf(0, 0), fx.idOf(0, 1), fx.idOf(1, 0)];
    foreach (i, id; ids)
    {
        assert(id.isValid());
        foreach (other; ids[0 .. i])
            assert(id != other, "unique among the sets");
    }
    assert(fx.filters.updateRule(1, 0, appRule("Four", "APP4")).empty);
    assert(fx.idOf(1, 0) == ids[2], "the same rule, edited");

    auto restored = new Fixture();
    restored.filters.restore(fx.filters.saved());
    assert(restored.idOf(0, 0).isValid() && restored.idOf(0, 0) != restored.idOf(0, 1));

    const json = fx.filters.toJson()["sets"][0]["rules"][1];
    assert(json["id"].integer == ids[1].toInt(), "the panel knows the ids");
}

@("DocumentFilters: the panel is told whether any rule works on the log, as the view and the rows take the rules")
unittest
{
    auto fx = new Fixture();
    bool active() => fx.filters.toJson()["active"].boolean;
    assert(fx.filters.newSet().empty);
    assert(!active(), "an empty set");

    const marker = appRule("Marker", "APP1")[0 .. $ - 1] ~ `, "kind": "marker"}`;
    assert(fx.filters.addRule(0, marker).empty);
    assert(!active(), "a marker without a color neither filters nor colors");
    assert(fx.filters.updateRule(0, 0, marker[0 .. $ - 1] ~ `, "color": "#00ff00"}`).empty);
    assert(active(), "a marker with a color colors the rows");
    assert(fx.filters.enableSet(0, false).empty);
    assert(!active(), "in a set switched off");

    auto other = new Fixture();
    assert(other.filters.newSet().empty);
    assert(other.filters.addRule(0, appRule("Include", "APP1")).empty);
    assert(other.filters.toJson()["active"].boolean, "an include rule filters");
    assert(other.filters.enableRule(0, 0, false).empty);
    assert(!other.filters.toJson()["active"].boolean, "a rule switched off");
    const missing = `{"name": "Missing", "conditions": [{"column": "nosuch", "check": "equals", "value": "x"}]}`;
    assert(other.filters.addRule(0, missing).empty);
    assert(!other.filters.toJson()["active"].boolean, "a rule not applied");
}

@("DocumentFilters: the panel gets the colors that color the rows, #rrggbb only")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, appRule("Green", "APP1")[0 .. $ - 1] ~ `, "color": "#00ff00"}`).empty);
    assert(fx.filters.addRule(0, appRule("Red", "APP2")[0 .. $ - 1] ~ `, "color": "red"}`).empty);
    const rules = fx.filters.toJson()["sets"][0]["rules"];
    assert(rules[0]["color"].str == "#00ff00");
    assert(rules[1]["color"].str == "", "a color the rows can't take: none");
    assert(fx.filters.updateRule(0, 0,
        appRule("Green", "APP1")[0 .. $ - 1] ~ `, "color": "#00ff00", "colorEnabled": false}`).empty);
    assert(fx.filters.toJson()["sets"][0]["rules"][0]["color"].str == "", "switched off");
    assert(fx.filters.ruleJson(0, 0)["color"].str == "#00ff00", "kept for the editor");
}

@("DocumentFilters: a marker with its color switched off doesn't work on the log")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    const marker = `{"name": "m", "kind": "marker", "color": "#00ff00", "colorEnabled": false,
        "conditions": [{"column": "app", "check": "equals", "value": "APP1"}]}`;
    assert(fx.filters.addRule(0, marker).empty);
    assert(!fx.filters.toJson()["active"].boolean);
}

@("DocumentFilters: a record refers to the first rule with a color it matches, after every change of the rules")
unittest
{
    import std.file : remove;

    enum red = "<filterColour>#ff0000</filterColour>";
    const path = makeDlf("filters_match.dlf", appFilter("APP1", 2) ~ red, // a marker colors
        appFilter("APP2") ~ "<enableMarker>1</enableMarker>" ~ red, appFilter("APP5") ~ red);
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(!fx.ruleOf("APP1").isValid(), "no rules yet");
    assert(fx.filters.loadFile(path).empty);
    assert(fx.ruleOf("APP1") == fx.idOf(0, 0) && fx.ruleOf("APP2") == fx.idOf(0, 1));
    assert(!fx.ruleOf("APP5").isValid(), "an include filter without enableMarker has no color");
    assert(!fx.ruleOf("APP3").isValid());

    assert(fx.filters.enableRule(0, 0, false).empty);
    assert(!fx.ruleOf("APP1").isValid(), "a rule switched off");
    assert(fx.filters.enableRule(0, 0, true).empty);
    assert(fx.filters.enableSet(0, false).empty);
    assert(!fx.ruleOf("APP1").isValid(), "a set switched off");
    assert(fx.filters.enableSet(0, true).empty);

    assert(fx.filters.addRule(0, coloredAppRule("Three", "APP3")).empty);
    assert(fx.ruleOf("APP3") == fx.idOf(0, 3), "an added rule");
    assert(fx.filters.updateRule(0, 3, coloredAppRule("Four", "APP4")).empty);
    assert(!fx.ruleOf("APP3").isValid() && fx.ruleOf("APP4") == fx.idOf(0, 3), "an edited rule");
    assert(fx.filters.updateRule(0, 3, appRule("Four", "APP4")).empty);
    assert(!fx.ruleOf("APP4").isValid(), "its color taken away");
    assert(fx.filters.removeRule(0, 0).empty);
    assert(!fx.ruleOf("APP1").isValid(), "a removed rule");

    auto restored = new Fixture();
    restored.filters.restore(fx.filters.saved());
    assert(restored.ruleOf("APP2") == restored.idOf(0, 0), "restored sets");
    assert(fx.filters.remove(0).empty);
    assert(!fx.ruleOf("APP2").isValid(), "a removed set");
}

@("DocumentFilters: the sets are saved as copies and restored without their files")
unittest
{
    import std.file : remove;

    const first = makeDlf("filters_save_1.dlf", appFilter("APP1"), appFilter("APP2"));
    const second = makeDlf("filters_save_2.dlf", appFilter("APP3"));

    auto fx = new Fixture();
    assert(fx.filters.loadFile(second).empty && fx.filters.loadFile(first).empty);
    assert(fx.filters.enableRule(0, 1, false).empty && fx.filters.enableSet(1, false).empty);
    assert(fx.filters.addRule(0, appRule("Four", "APP4")).empty);
    const saved = fx.filters.saved();
    assert(saved.sets.length == 2 && saved.sets[0].name == "filters_save_1.dlf" && saved.sets[0].source == first);
    assert(saved.sets[0].rules.length == 3 && !saved.sets[0].rules[1].enabled && !saved.sets[1].enabled);

    remove(first);
    remove(second); // a copy doesn't need them
    auto again = new Fixture();
    again.filters.restore(saved);
    assert(again.filters.saved() == saved);
    assert(again.shows("APP1") && !again.shows("APP2") && !again.shows("APP3") && again.shows("APP4"));
}

@("DocumentFilters: New Filter is an empty set without a file, for any log with columns")
unittest
{
    import formats.logcat : LogcatFormat;

    auto fx = new Fixture(new LogcatFormat(LogcatFormat.Variant.Threadtime));
    assert(fx.filters.newSet().empty);
    assert(fx.filters.sets.length == 1 && fx.filters.sets[0].name == "New Filter");
    assert(fx.filters.sets[0].source == "" && fx.filters.sets[0].rules.length == 0);
    assert(fx.filters.toJson()["sets"][0]["fileName"].str == "New Filter.logcat.logfilter");
    assert(fx.applyCount == 0);
}

@("DocumentFilters: rules are added, edited and removed, and filter the view at once")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, appRule("One", "APP1")).empty);

    auto rule = fx.filters.ruleJson(0, 0);
    assert(rule["name"].str == "One" && rule["kind"].str == "include");
    assert(rule["conditions"][0]["column"].str == "app" && rule["conditions"][0]["value"].str == "APP1");
    assert(fx.filters.ruleJson(0, 5).isNull, "no such rule");
    assert(fx.shows("APP1") && !fx.shows("APP2"));

    assert(fx.filters.addRule(0, appRule("Two", "APP2")).empty);
    assert(fx.shows("APP1") && fx.shows("APP2") && !fx.shows("APP3"));

    assert(fx.filters.updateRule(0, 0, appRule("Three", "APP3")).empty);
    assert(fx.filters.sets[0].rules[0].name == "Three");
    assert(!fx.shows("APP1") && fx.shows("APP3"));

    assert(fx.filters.removeRule(0, 0).empty);
    assert(fx.filters.sets[0].rules.length == 1 && !fx.shows("APP3") && fx.shows("APP2"));
    assert(!fx.filters.removeRule(0, 3).empty && !fx.filters.updateRule(2, 0, `{}`).empty);
}

@("DocumentFilters: a new rule is switched on, without conditions")
unittest
{
    import std.algorithm.searching : startsWith;
    import utils.tr_text : marked;

    auto rule = (new Fixture).filters.newRuleJson(t => marked(t));
    const name = rule["name"].str;
    assert(name.startsWith("«") && name.length > "«»".length && rule["enabled"].boolean, "named by the text given: " ~ name);
    assert(rule["kind"].str == "include" && rule["conditions"].array.length == 0);
}

@("DocumentFilters: a rule switched on must apply; one switched off is taken with its error")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, appRule("One", "APP1")).empty);
    const count = fx.applyCount;
    const broken = `{"name": "Broken", "conditions": [{"column": "payload", "check": "regex", "value": "(unclosed"}]}`;
    assert(!fx.filters.addRule(0, broken).empty);
    assert(!fx.filters.updateRule(0, 0, `not json`).empty);
    assert(fx.filters.sets[0].rules.length == 1 && fx.filters.sets[0].rules[0].name == "One");
    assert(fx.applyCount == count);

    const off = `{"name": "Broken", "enabled": false, "conditions": [{"column": "payload", "check": "regex", "value": "(unclosed"}]}`;
    assert(fx.filters.addRule(0, off).empty);
    assert(!fx.filters.problemOf(fx.filters.sets[0].rules[1]).empty);
}

@("DocumentFilters: a rule is checked for the editor, condition by condition")
unittest
{
    auto fx = new Fixture();
    auto result = fx.filters.checkRule(`{"name": "x", "conditions": [
        {"column": "app", "check": "equals", "value": "APP1"},
        {"column": "level", "check": "range", "min": "verbose", "max": "error"}]}`);
    assert(result["error"].str == "");
    assert(result["conditions"].array.length == 2);
    assert(result["conditions"][0].str == "" && result["conditions"][1].str.length);
    assert(!result["missing"][0].boolean && !result["missing"][1].boolean);
    assert(fx.filters.checkRule(`not json`)["error"].str.length);

    auto header = fx.filters.checkRule(`{"conditions": [{"column": "header", "check": "contains", "value": "X"}]}`);
    assert(header["conditions"][0].str.length && header["missing"][0].boolean,
        "a column this log doesn't have: not applied, but not a mistake to fix");
}

@("DocumentFilters: a rule switched on with a condition on a column the log doesn't have is taken, not applied")
unittest
{
    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, `{"name": "Header", "conditions": [{"column": "header", "check": "contains", "value": "X"}]}`).empty);
    assert(fx.filters.sets[0].rules[0].enabled && !fx.filters.problemOf(fx.filters.sets[0].rules[0]).empty);
}

@("DocumentFilters: a set is exported to a filter file or a .dlf, with its switches")
unittest
{
    import formats.dlt.dlf : readDlf;
    import std.algorithm.searching : canFind;
    import std.file : exists, readText, remove, tempDir;
    import std.path : buildPath;

    const native = buildPath(tempDir(), "filters_export.dlt.logfilter");
    const dlf = buildPath(tempDir(), "filters_export.dlf");
    scope (exit)
    {
        if (exists(native))
            remove(native);
        if (exists(dlf))
            remove(dlf);
    }

    auto fx = new Fixture();
    assert(fx.filters.newSet().empty);
    assert(fx.filters.addRule(0, appRule("One", "APP1")).empty);
    assert(fx.filters.addRule(0, appRule("Two", "APP2")).empty);
    assert(fx.filters.enableRule(0, 0, false).empty);

    assert(fx.filters.exportSet(0, native).empty);
    auto file = parseFilterFile(readText(native));
    assert(file.logFormat == "dlt" && file.set.name == "New Filter" && file.set.rules.length == 2);
    assert(!file.set.rules[0].enabled && file.set.rules[1].enabled);
    assert(fx.filters.sets[0].source == native);

    assert(fx.filters.addRule(0, `{"name": "Session", "conditions": [{"column": "session", "check": "equals", "value": 3}]}`).empty);
    assert(fx.filters.enableSet(0, false).empty);
    const note = fx.filters.exportSet(0, dlf);
    assert(english(note).canFind("Session"), "a .dlf can't hold the session id: " ~ english(note));
    const filters = readDlf(dlf);
    assert(filters.length == 3 && filters[1].appId == "APP2" && !filters[1].enabled,
        "a set switched off is exported off");
    assert(fx.filters.sets[0].name == "filters_export.dlf" && fx.filters.sets[0].rules[1].enabled);

    assert(!fx.filters.exportSet(0, "/nonexistent/dir/x.logfilter").empty);
    assert(!fx.filters.exportSet(3, native).empty);
}

@("DocumentFilters: the panel state of the sets and their rules")
unittest
{
    import std.file : remove;

    const path = makeDlf("filters_json.dlf", appFilter("APP1", 1),
        "<type>2</type><name>Header</name><enablefilter>1</enablefilter><enableheadertext>1</enableheadertext>");
    scope (exit)
        remove(path);

    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    auto json = fx.filters.toJson();
    assert(json["canFilter"].boolean && json["canDlf"].boolean);
    assert(json["sets"].array.length == 1);
    auto set = json["sets"][0];
    assert(set["name"].str == "filters_json.dlf" && set["source"].str == path);
    assert(set["fileName"].str == path && set["enabled"].boolean);
    assert(set["rules"].array.length == 2);
    assert(set["rules"][0]["name"].str == "APP1" && set["rules"][0]["kind"].str == "exclude");
    assert(set["rules"][0]["enabled"].boolean && set["rules"][0]["error"].str == "");
    assert(set["rules"][1]["kind"].str == "marker" && set["rules"][1]["error"].str.length);
}

@("DocumentFilters: its messages are texts for the user; what it makes as text is put by the text given")
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.file : exists, remove, tempDir, write;
    import std.path : buildPath;
    import utils.tr_text : marked;

    // A translation of every template: it marks what was put by it
    auto filters = new DocumentFilters(new DltFormat(), (f) {}, () => false);
    const broken = buildPath(tempDir, "log_tracy_filters_broken.logfilter");
    scope (exit) if (exists(broken)) remove(broken);
    write(broken, "not json");
    const error = filters.loadFile(broken);
    assert(marked(error).startsWith("«"), "a template, translated by the session: " ~ marked(error));
    assert(error.values.length == 1 && !error.values[0].empty, "with its reason");

    const TextForUser byMark = t => marked(t);
    assert(filters.newSet(byMark).empty);
    assert(filters.sets[0].name == "«New Filter»", filters.sets[0].name);
    assert(filters.newSet().empty && filters.sets[0].name == "New Filter", "no text given: english");
    assert(filters.addRule(0, `{"name": "x", "enabled": true, "conditions": [{"column": "nosuch", "check": "equals", "value": "1"}]}`).empty);
    const put = filters.toJson(byMark)["sets"][0]["rules"][0]["error"].str;
    assert(put.startsWith("«") && put.canFind("nosuch"), put);
    const unmarked = filters.toJson()["sets"][0]["rules"][0]["error"].str;
    assert(unmarked.canFind("nosuch") && !unmarked.canFind("«"), unmarked);
}

@("DocumentFilters: a rule fixed by an edit has no problem any more, one broken by it has")
unittest
{
    auto fx = new Fixture;
    assert(fx.filters.newSet().empty);
    const broken = `{"name": "x", "enabled": false, "conditions": [{"column": "nosuch", "check": "equals", "value": "1"}]}`;
    assert(fx.filters.addRule(0, broken).empty, "taken switched off, with its error");
    assert(!fx.filters.problemOf(fx.filters.sets[0].rules[0]).empty);
    assert(fx.filters.updateRule(0, 0, appRule("x", "APP1")).empty);
    assert(fx.filters.problemOf(fx.filters.sets[0].rules[0]).empty, "fixed");
    assert(fx.filters.updateRule(0, 0, broken).empty);
    assert(!fx.filters.problemOf(fx.filters.sets[0].rules[0]).empty, "broken again");
}

@("DocumentFilters.restore: filters the view only when the sets do")
unittest
{
    auto fx = new Fixture();
    fx.filters.restore(KeptFilters.init);
    assert(fx.applyCount == 0, "nothing to filter by");

    // A set switched off and a set of markers filter nothing
    auto made = new Fixture();
    assert(made.filters.newSet().empty && made.filters.addRule(0, appRule("x", "APP1")).empty);
    const filtering = made.filters.saved;
    assert(made.filters.enableSet(0, false).empty);
    assert(made.filters.newSet().empty && made.filters.addRule(0, `{"name": "m", "kind": "marker", "color": "#00ff00",
        "conditions": [{"column": "app", "check": "equals", "value": "APP2"}]}`).empty);
    auto idle = new Fixture();
    idle.filters.restore(made.filters.saved);
    assert(idle.filters.sets.length == 2 && idle.applyCount == 0, "sets that filter nothing");

    auto restored = new Fixture();
    restored.filters.restore(filtering);
    assert(restored.applyCount == 1 && !restored.shows("APP2"));
}

@("DocumentFilters.take: the sets taken, the view not filtered by them; viewFilter is their filter")
unittest
{
    auto made = new Fixture();
    assert(made.filters.newSet().empty && made.filters.addRule(0, appRule("x", "APP1")).empty);
    const saved = made.filters.saved;

    auto fx = new Fixture();
    assert(!fx.filters.take(KeptFilters.init) && fx.filters.viewFilter is null, "none: nothing filters");
    assert(fx.filters.take(saved) && fx.filters.sets.length == 1, "they filter the view");
    assert(fx.filters.viewFilter !is null && fx.applyCount == 0, "the view is filtered by whoever took them");
}

@("DocumentFilters.restoreShownAndFilter: nothing applied yet, the boxes stay as they are")
unittest
{
    auto made = new Fixture();
    assert(made.filters.newSet().empty && made.filters.addRule(0, appRule("x", "APP1")).empty);

    auto fx = new Fixture();
    assert(fx.filters.take(made.filters.saved));
    assert(fx.filters.restoreShownAndFilter().empty);
    assert(fx.filters.sets[0].enabled && fx.filters.sets[0].rules[0].enabled, "kept: the view never showed others");
    assert(fx.applyCount == 0, "nothing to go back to");

    // Restored with a log just opened: its view had no filter before them, a cancel goes back to it
    auto opened = new Fixture();
    opened.filters.restore(made.filters.saved);
    assert(opened.applied !is null);
    assert(opened.filters.restoreShownAndFilter().empty);
    assert(!opened.filters.sets[0].enabled && opened.applied is null, "the boxes and the view as the log opened");
}

version (unittest)
{
    private LogFormat customText(string lineTemplate)
    {
        import formats.registry : createFormat;
        import log_core.log_format : FormatChoice;

        FormatChoice choice = FormatChoice("custom-text");
        choice.lineTemplate = lineTemplate;
        return createFormat(choice, null);
    }

    private enum threads = "{time:ymd} [{word}] {level} {rest}";
    private enum modules = "{time:ymd} {word}: {level} {rest}";
    private enum threadRule = `{"name": "Main", "conditions": [{"column": "c2", "check": "equals", "value": "main"}]}`;
    private enum levelRule = `{"name": "Bad", "conditions": [{"column": "level", "check": "range", "min": "fatal", "max": "error"}]}`;
}

@("DocumentFilters: a rule on a column of one text log isn't applied to the column of the same id of another")
unittest
{
    auto made = new Fixture(customText(threads));
    made.filters.newSet();
    assert(made.filters.addRule(0, threadRule).empty && made.applied !is null);
    const saved = made.filters.saved;

    auto same = new Fixture(customText("{time:mdy} [{text}] {rest}"));
    same.filters.restore(saved);
    assert(same.applied !is null, "the same place of a line, though the rest is another");

    auto other = new Fixture(customText(modules));
    other.filters.restore(saved);
    assert(other.applied is null && !other.filters.toJson()["active"].boolean);
    assert(other.filters.toJson()["sets"][0]["rules"][0]["error"].str.length, "says why");
    assert(other.filters.saved == saved, "kept as it is");
}

@("DocumentFilters: a rule on the level or the message is applied to any text log")
unittest
{
    auto made = new Fixture(customText(threads));
    made.filters.newSet();
    assert(made.filters.addRule(0, levelRule).empty);
    auto other = new Fixture(customText(modules));
    other.filters.restore(made.filters.saved);
    assert(other.applied !is null);
}

@("DocumentFilters: a rule of another text log is edited with its condition kept, or made on a column of this one")
unittest
{
    import std.array : replace;

    auto made = new Fixture(customText(threads));
    made.filters.newSet();
    made.filters.addRule(0, threadRule);
    auto other = new Fixture(customText(modules));
    other.filters.restore(made.filters.saved);

    const kept = other.filters.ruleJson(0, 0).toString;
    const checked = other.filters.checkRule(kept);
    assert(checked["missing"][0].boolean && checked["conditions"][0].str.length);
    assert(other.filters.updateRule(0, 0, kept.replace("Main", "Renamed")).empty, "not a mistake");
    assert(other.applied is null && other.filters.sets[0].rules[0].name == "Renamed");

    assert(other.filters.updateRule(0, 0, threadRule).empty);
    assert(other.applied !is null, "chosen on the column of this log");
}

@("DocumentFilters: a filter file made on another text log is loaded with a note")
unittest
{
    import std.file : remove, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "filters_other_lines.logfilter");
    scope (exit)
        remove(path);
    auto made = new Fixture(customText(threads));
    made.filters.newSet();
    made.filters.addRule(0, threadRule);
    assert(made.filters.exportSet(0, path).empty);

    auto same = new Fixture(customText(threads));
    assert(same.filters.loadFile(path).empty && same.applied !is null);
    auto other = new Fixture(customText(modules));
    const note = english(other.filters.loadFile(path));
    assert(note.length && other.filters.sets.length == 1, "loaded, and told of: " ~ note);
    assert(other.applied is null, "not chosen by itself");
}

@("DocumentFilters: a filter file with a column the log just doesn't have gives no note about its lines")
unittest
{
    import std.file : remove;

    const path = makeLogfilter("filters_no_column.logfilter", `{"type": "log-tracy-filter", "version": 1, "logFormat": "dlt",
        "name": "Header", "rules": [{"name": "H", "conditions": [{"column": "header", "check": "contains", "value": "X"}]}]}`);
    scope (exit)
        remove(path);
    auto fx = new Fixture();
    assert(fx.filters.loadFile(path).empty);
    assert(!fx.filters.problemOf(fx.filters.sets[0].rules[0]).empty, "the rule says it");
}

version (unittest)
{
    import log_core.log_level : LogLevel;
    import ui.quick_filters : LevelSet;

    private enum calmLevels = LevelSet(LogLevel.None, LogLevel.Info, LogLevel.Debug, LogLevel.Verbose);

    //! Whether a record of the app and the level is shown by the filter applied last
    private bool showsLevel(Fixture fx, string appId, LogLevel level)
    {
        LogMessage!wchar msg;
        msg.beginDltRecord("ECU1", appId, "CTX1");
        msg.level = level;
        return fx.applied is null || fx.applied.matches(msg);
    }
}

@("DocumentFilters.setQuick: the levels narrow what the sets show; none hidden again filters by the sets alone")
unittest
{
    auto fx = new Fixture();
    fx.filters.newSet();
    fx.filters.addRule(0, appRule("One", "APP1"));
    assert(fx.filters.setQuick(QuickFilters(calmLevels)).empty && fx.filters.quick.hiddenLevels == calmLevels);
    assert(fx.applyCount == 2 && fx.showsLevel("APP1", LogLevel.Error));
    assert(!fx.showsLevel("APP1", LogLevel.Info) && !fx.showsLevel("APP1", LogLevel.None), "hidden, no level too");
    assert(!fx.showsLevel("APP2", LogLevel.Error), "the sets filter still");

    assert(fx.filters.setQuick(QuickFilters(calmLevels)).empty && fx.applyCount == 2, "shown already: nothing is filtered anew");
    assert(fx.filters.setQuick(QuickFilters.init).empty && fx.applyCount == 3);
    assert(fx.showsLevel("APP1", LogLevel.Info) && !fx.showsLevel("APP2", LogLevel.Info));
}

@("DocumentFilters.setQuick: a log with no level says so and stays")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto fx = new Fixture(new PlainTextFormat());
    assert(!fx.filters.setQuick(QuickFilters(calmLevels)).empty && fx.filters.quick.hiddenLevels.empty && fx.applyCount == 0);
}

@("DocumentFilters.setQuick: values of the columns summed up narrow the view, told with the titles of the columns; of a column the log hasn't: said so")
unittest
{
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    auto fx = new Fixture();
    const quick = `{"hiddenLevels": ["info"], "values": {"app": {"hidden": ["APP2"]}}}`;
    assert(fx.filters.setQuick(quickFiltersOf(parseJSON(quick))).empty && fx.applyCount == 1, "filtered once");
    assert(fx.showsLevel("APP1", LogLevel.Error) && !fx.showsLevel("APP1", LogLevel.Info) && !fx.showsLevel("APP2", LogLevel.Error));
    const json = fx.filters.toJson();
    assert(json["quick"] == parseJSON(quick) && json["quickColumns"] == parseJSON(`{"app": "App"}`));

    assert(!fx.filters.setQuick(quickFiltersOf(parseJSON(`{"values": {"tag": {"hidden": ["T"]}}}`))).empty);
    assert(fx.applyCount == 1 && fx.filters.toJson()["quick"] == parseJSON(quick), "as it was");
}

@("DocumentFilters.setQuick: the filter by a column another format of the log has stays while the levels are chosen in this one")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : ColumnValues, quickFiltersOf;

    auto dlt = new Fixture();
    assert(dlt.filters.setQuick(quickFiltersOf(parseJSON(`{"values": {"app": {"hidden": ["APP2"]}}}`))).empty);
    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Brief)); // it has levels, and no column "app"
    logcat.filters.restore(dlt.filters.saved);
    assert(logcat.filters.quick.values.length == 0);
    assert(logcat.filters.setQuick(QuickFilters(calmLevels)).empty && logcat.filters.quick.hiddenLevels == calmLevels);
    assert(logcat.filters.saved.quick.values == [ColumnValues("app", false, ["APP2"])]);
}

@("DocumentFilters.restoreShown: the filter by a column the log hasn't stays through a cancel, with the levels kept till others are shown")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    auto dlt = new Fixture();
    dlt.filters.setQuick(quickFiltersOf(parseJSON(`{"hiddenLevels": ["error"], "values": {"app": {"hidden": ["APP2"]}}}`)));
    const made = dlt.filters.saved;
    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Brief)); // it has levels, and no column "app"
    logcat.filters.restore(made);
    logcat.filters.restoreShown();
    assert(!logcat.filters.quick.any && logcat.filters.saved == made, "off the view, not off the log");
    logcat.filters.markShown(); // the view with no filter is complete
    assert(logcat.filters.saved == made, "it shows no levels chosen");

    logcat.filters.setQuick(QuickFilters(calmLevels));
    logcat.filters.restoreShown();
    assert(logcat.filters.saved == made, "cancelled once more");

    logcat.filters.setQuick(QuickFilters(calmLevels));
    logcat.filters.markShown();
    assert(logcat.filters.saved.quick == QuickFilters(calmLevels, made.quick.values));
    auto back = new Fixture();
    back.filters.restore(logcat.filters.carried);
    assert(!back.showsLevel("APP2", LogLevel.Fatal) && back.showsLevel("APP1", LogLevel.Fatal), "DLT again");
}

@("DocumentFilters.inherit: a choice asked last in a format that has its column is the one kept in a format that hasn't")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    // A regression guard: it held before a format without the column kept other filters beside the choice
    auto dlt = new Fixture();
    dlt.filters.setQuick(quickFiltersOf(parseJSON(`{"values": {"app": {"hidden": ["APP1"]}}}`)));
    dlt.filters.markShown();
    const asked = quickFiltersOf(parseJSON(`{"values": {"app": {"hidden": ["APP2"]}}}`));
    dlt.filters.setQuick(asked);
    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Brief));
    logcat.filters.restore(dlt.filters.carried);
    logcat.filters.inherit(dlt.filters);
    assert(logcat.filters.saved.quick == asked);
}

@("DocumentFilters.inherit: the levels a cancel took off the view stay kept for the log through its other format, filtered by the values")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    auto made = new Fixture();
    made.filters.setQuick(quickFiltersOf(parseJSON(`{"hiddenLevels": ["info"], "values": {"app": {"hidden": ["APP2"]}}}`)));
    const all = made.filters.saved;
    auto logcat = new Fixture(new LogcatFormat(LogcatFormat.Variant.Brief)); // it has levels, and no column "app"
    logcat.filters.restore(all);
    logcat.filters.restoreShown();

    auto dlt = reopened(logcat);
    assert(!dlt.showsLevel("APP2", LogLevel.Info) && dlt.showsLevel("APP1", LogLevel.Info), "the app was not cancelled, the levels were");
    assert(dlt.filters.saved == all);
    dlt.filters.markShownBy(dlt.applied);
    assert(dlt.filters.saved == all, "shown, it is no choice of the user");

    dlt.filters.setQuick(QuickFilters(LevelSet(LogLevel.Error)));
    assert(dlt.filters.saved.quick == QuickFilters(LevelSet(LogLevel.Error)), "a choice is in place of all of them");
}

@("DocumentFilters.inherit: a filter by a column cancelled stays kept for the log while the levels are chosen in a format without it")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    auto made = new Fixture();
    made.filters.setQuick(quickFiltersOf(parseJSON(`{"values": {"app": {"hidden": ["APP2"]}}}`)));
    const app = made.filters.saved.quick.values;
    foreach (chosen; [QuickFilters(calmLevels), QuickFilters.init])
    {
        auto dlt = new Fixture();
        dlt.filters.restore(made.filters.saved);
        dlt.filters.restoreShown();
        auto logcat = reopened(dlt, new LogcatFormat(LogcatFormat.Variant.Brief));
        logcat.filters.setQuick(chosen);
        assert(logcat.filters.saved.quick == QuickFilters(chosen.hiddenLevels, app));
        logcat.filters.markShown();
        assert(logcat.filters.saved.quick == QuickFilters(chosen.hiddenLevels, app));

        auto back = reopened(logcat);
        back.filters.markShown();
        assert(back.filters.quick == chosen, "it was cancelled: the view has none of it");
        assert(back.filters.saved.quick == QuickFilters(chosen.hiddenLevels, app));
    }
}

@("DocumentFilters.inherit: levels the user shows again, choosing values in their place, are not kept hidden by a format without the column")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    auto dlt = new Fixture();
    dlt.filters.setQuick(QuickFilters(LevelSet(LogLevel.Error)));
    dlt.filters.markShown();
    const asked = quickFiltersOf(parseJSON(`{"values": {"app": {"hidden": ["APP2"]}}}`));
    dlt.filters.setQuick(asked);
    auto logcat = reopened(dlt, new LogcatFormat(LogcatFormat.Variant.Brief));
    assert(logcat.filters.saved.quick == asked);
    logcat.filters.markShown();
    assert(logcat.filters.saved.quick == asked);
}

version (unittest)
{
    //! The log of `old` opened anew in its tab, by `format` (DLT if null), as AppSession.restoreCarried does
    private Fixture reopened(Fixture old, LogFormat format = null)
    {
        auto fresh = format is null ? new Fixture() : new Fixture(format);
        fresh.filters.restore(old.filters.carried);
        fresh.filters.inherit(old.filters);
        return fresh;
    }
}

@("DocumentFilters.toJson: the quick filters apart from the sets; the panel is active by them")
unittest
{
    import std.json : parseJSON;

    auto fx = new Fixture();
    assert(fx.filters.toJson()["quick"] == parseJSON("{}") && !fx.filters.toJson()["active"].boolean);
    fx.filters.setQuick(QuickFilters(calmLevels));
    const json = fx.filters.toJson();
    assert(json["quick"] == parseJSON(`{"hiddenLevels": ["none", "info", "debug", "verbose"]}`));
    assert(json["active"].boolean && json["sets"].array.length == 0);
}

@("DocumentFilters.saved: the levels are kept for the log and filter it when it is opened again; a log with no level keeps them unused")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto fx = new Fixture();
    fx.filters.setQuick(QuickFilters(calmLevels));
    const saved = fx.filters.saved;
    auto again = new Fixture();
    again.filters.restore(saved);
    assert(again.applyCount == 1 && !again.showsLevel("APP1", LogLevel.Info) && again.filters.saved == saved);

    auto other = new Fixture(new PlainTextFormat());
    other.filters.restore(saved);
    assert(other.applyCount == 0 && other.filters.quick.hiddenLevels.empty && other.filters.saved == saved);
}

@("DocumentFilters.restoreShown: a cancel of the filter by levels goes back to the levels the view shows")
unittest
{
    auto fx = new Fixture();
    fx.filters.restore(KeptFilters.init);
    fx.filters.setQuick(QuickFilters(calmLevels));
    fx.filters.markShown();
    fx.filters.setQuick(QuickFilters(LevelSet(LogLevel.Error)));
    assert(!fx.filters.asShown);
    fx.filters.restoreShownAndFilter();
    assert(fx.filters.quick.hiddenLevels == calmLevels && fx.filters.asShown && !fx.showsLevel("APP1", LogLevel.Info));
}

@("DocumentFilters.restore: a cancel of the levels kept for a log just opened leaves it unfiltered")
unittest
{
    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));
    auto fx = new Fixture();
    fx.filters.restore(made.filters.saved);
    fx.filters.restoreShownAndFilter();
    assert(fx.filters.quick.hiddenLevels.empty && fx.showsLevel("APP1", LogLevel.Info));
}

@("DocumentFilters.filteringSets: what the view shows with the levels, as rules")
unittest
{
    auto fx = new Fixture();
    fx.filters.newSet();
    fx.filters.addRule(0, appRule("One", "APP1"));
    fx.filters.setQuick(QuickFilters(calmLevels));
    const sets = fx.filters.filteringSets;
    assert(sets.length == 2 && sets[1].name == fx.filters.sets[0].name);
    assert(sets[0].rules.map!(r => r.kind).array == [RuleKind.Exclude, RuleKind.Exclude]);
}

@("DocumentFilters: a cancel of the restored filter keeps the levels hidden for the log, the view having none of them")
unittest
{
    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));

    auto fx = new Fixture();
    fx.filters.restore(made.filters.saved);
    fx.filters.restoreShown();
    assert(fx.filters.quick.hiddenLevels.empty, "the view shows every level");
    assert(fx.filters.saved.quick.hiddenLevels == calmLevels, "kept for the next open");

    fx.filters.setQuick(QuickFilters(LevelSet(LogLevel.Info)));
    fx.filters.markShown();
    assert(fx.filters.saved.quick.hiddenLevels == LevelSet(LogLevel.Info), "a choice of the user takes their place");
    fx.filters.setQuick(QuickFilters.init);
    assert(fx.filters.saved.quick.hiddenLevels.empty, "shown all by the user: nothing kept");
}

@("DocumentFilters.take: a log with no columns to filter by keeps the levels it had")
unittest
{
    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));

    auto filters = new DocumentFilters(new NoColumns(), (f) {}, () => false);
    assert(!filters.canFilter && !filters.take(made.filters.saved));
    assert(filters.saved.quick.hiddenLevels == calmLevels);
}

version (unittest)
{
    //! A format with no columns to filter by
    private final class NoColumns : LogFormat
    {
        import log_core.log_format : FormatInfo, ScanResult;

        FormatInfo info() const pure nothrow @nogc { return FormatInfo.init; }
        const(ColumnInfo)[] columns() const pure nothrow @nogc { return null; }
        ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc { return ScanResult.init; }
        const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc { return null; }
        bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc { return false; }
    }
}

@("DocumentFilters: the levels of a cancelled restore stay saved through another choice cancelled, till one is shown or all are asked")
unittest
{
    const chosen = LevelSet(LogLevel.Info);
    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));

    Fixture cancelled()
    {
        auto fx = new Fixture();
        fx.filters.restore(made.filters.saved);
        fx.filters.restoreShown();
        return fx;
    }

    auto again = cancelled();
    again.filters.markShown(); // the view with no filter is complete
    again.filters.setQuick(QuickFilters(chosen));
    again.filters.restoreShown();
    assert(again.filters.saved.quick.hiddenLevels == calmLevels);

    auto shown = cancelled();
    shown.filters.setQuick(QuickFilters(chosen));
    shown.filters.markShown();
    shown.filters.setQuick(QuickFilters.init);
    shown.filters.restoreShown();
    assert(shown.filters.saved.quick.hiddenLevels == chosen, "the one shown took their place");

    auto all = cancelled();
    all.filters.setQuick(QuickFilters.init);
    assert(all.filters.saved.quick.hiddenLevels.empty, "all asked: nothing kept");
}

@("DocumentFilters.inherit: a choice no view has shown takes the place of nothing, also through a reopen")
unittest
{
    const shownLevels = LevelSet(LogLevel.Info), chosen = LevelSet(LogLevel.Debug);

    // The levels saved after `old` is reopened before its filter is done, and that filter cancelled
    LevelSet savedAfterReopenAndCancel(Fixture old)
    {
        auto fresh = new Fixture();
        fresh.filters.restore(old.filters.carried);
        fresh.filters.inherit(old.filters);
        fresh.filters.restoreShown();
        return fresh.filters.saved.quick.hiddenLevels;
    }

    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));
    auto cancelled = new Fixture();
    cancelled.filters.restore(made.filters.saved);
    cancelled.filters.restoreShown();
    cancelled.filters.setQuick(QuickFilters(chosen));
    assert(savedAfterReopenAndCancel(cancelled) == calmLevels, "those of the restore cancelled");

    auto shown = new Fixture();
    shown.filters.setQuick(QuickFilters(shownLevels));
    shown.filters.markShown();
    shown.filters.setQuick(QuickFilters(chosen));
    assert(savedAfterReopenAndCancel(shown) == shownLevels, "those the view showed");

    auto first = new Fixture();
    first.filters.markShown();
    first.filters.setQuick(QuickFilters(chosen));
    assert(savedAfterReopenAndCancel(first).empty, "none before it");

    auto none = new Fixture();
    none.filters.setQuick(QuickFilters(shownLevels));
    none.filters.markShown();
    none.filters.setQuick(QuickFilters.init);
    assert(savedAfterReopenAndCancel(none).empty, "none asked");
}

@("DocumentFilters.carried: a document opened anew in the tab is filtered as the view is, and keeps the levels remembered")
unittest
{
    auto made = new Fixture();
    made.filters.setQuick(QuickFilters(calmLevels));
    auto old = new Fixture();
    old.filters.restore(made.filters.saved);
    old.filters.restoreShown();

    auto fresh = new Fixture();
    fresh.filters.restore(old.filters.carried);
    fresh.filters.inherit(old.filters);
    assert(fresh.filters.quick.hiddenLevels.empty && fresh.applyCount == 0);
    assert(fresh.filters.saved.quick.hiddenLevels == calmLevels);
}
