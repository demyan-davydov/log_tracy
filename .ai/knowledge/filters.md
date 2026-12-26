# Filters and Search

## Filters

- Filters implement `LogFilter!wchar` (`log_core/log_filter`). `matches` is called from many
  threads at once (the blocks of `utils/parallel_scan` and the UI thread): a filter doesn't
  change once built. `needsPayload()` tells whether it reads the payload (`ColumnFilter` and the `CompiledPredicate` of a program: if a
  condition of theirs is on it; the others: always, which is safe, true meaning only that it may) and goes with the scan to the message (`LogMessage.needsPayload`): false, DLT leaves the payload
  undecoded, the fields being the same; other formats decode it as ever. The count for the statistics asks for none either,
  nor do the folds of a program whose key needs none (`CompiledKey`, `CompiledGrouping`; `LeasedLog.mark`: its filters too).
  Two folds of `LeasedLog` ask for the payload always, on purpose: `placesOfKeys` reads the text of the records whatever the
  grouping is by, and what `rowsOf` makes of a record is its caller's.
- Regular expressions go through `utils/text_regex` only (`TextRegex`, `RegexSet`): it is the one
  module that imports the engine (PCRE2 by the `pcre2` package of DUB, the 16-bit library with
  the JIT; what was found about it: `docs/experiments/2026-11-25-pcre2-d.md`), so the engine can be replaced there
  alone. Its settings, the same for every expression, are ours: UTF mode, `\d \w \s \b` by the properties of Unicode (UCP: a
  Cyrillic letter is of a word; a search led by them costs about twice the ASCII one), `.` any
  but `\n`, `$` only at the very end of a text, `i` by simple case folding of Unicode.
  One `MatchData` serves a whole thread and any expression (`threadScratch`, freed when the thread
  ends; a nested call from a `sink` gets a temporary one), so expressions tried by turns don't
  rebuild anything and nothing is allocated on the GC at a match.
  A compiled expression is immutable and the GC owns it (pcre2-d 0.3.0: a `Regex` is a pointer to a
  GC block whose finalizer frees the PCRE2 code), so `TextRegex`, `PlainText` and `RegexSet` are
  plain values: mutable, const or immutable with no cast. The filters keep what they compile immutable
  (the rules of `SearchFilter`, the conditions of `ColumnFilter`, the joins of a `RegexSet`), and their
  copies (`dup`, `idup`) share it as it is, nothing compiled again. A pattern no filter holds is freed
  by a collection, not at once: under 1 MB while a search is retyped (measured in
  `docs/experiments/2026-11-25-pcre2-d.md`). A block of `std.array.array` over a range of unknown
  length (an appender's) is never finalized: before 0.3.0 a list of `TextRegex` built so kept every
  search's expressions for good; now the GC frees them all the same, and `SearchFilter.join` keeps
  building its lists by `~=`.
  A search has two `RegexSet`s, alternations with the case of each chip, of the chips joined
  with no other (see the search chips below): its text chips
  as literals of the engine (`PlainText.literal`) and its regex chips; the two are not joined
  together, joined with expressions literals are often slower
  (`docs/experiments/2026-11-29-joined-text-chips.md`). A `RegexSet` joins its expressions in
  groups that keep the fast start of the JIT (`startsFast`: a first place of at most 2 units, or 4
  in a row of at most 5, MAX_DIFF_CHARS of PCRE2 10.49): three words in any case of other letters
  hold 6 units at every place and joined fell to a pass that stops at each of their first letters.
  At most two such groups (`mostGroups`): words that would need more are all joined into one
  pass. Expressions of no known start (`startUnits` gives none) are joined among themselves. Recheck the
  rule when the engine is updated (`docs/experiments/2026-11-29-regex-join-start.md`). A text found as it is, a text chip or a
  substring of a rule (`Check.Contains`), is a `PlainText` of `utils/text_regex`: a literal of the
  engine, or a `TextPattern` for a text longer than the engine compiles (some 30 thousand units),
  which folds a few letters otherwise (`ſ` is no `s`, `İ` is an `i`); `PlainText` alone knows that
  limit. So, short of that length, in any case both fold letters as PCRE2 does (`ſ` is an `s`, `ς` a `σ`,
  `İ` no `i`). On a payload a literal is about a third cheaper than `TextPattern`; a value of up to 16
  units (an AppId, a CtxId) is matched by code units without a call of the engine (`ByUnits`, 1–4 ns
  against 15): in its case a text without surrogates and U+FFFD, in any case an ASCII one, folding
  `ſ` to `s` and the Kelvin sign to `k` as PCRE2 does, which a test over every unit of the BMP holds
  against the engine (`docs/experiments/2026-11-29-joined-text-chips.md`).
  `Check.Equals` in any case is `sicmp`: the same simple case folding, without a call of the engine. Expressions
  saved before PCRE2 (`std.regex`) that write a character as `\uXXXX` no longer compile: PCRE2
  writes it `\x{XXXX}`. Kept so on purpose: such a rule shows its error (`ruleError`), a chip is
  refused; nothing rewrites them. The regex conditions of the rules are tried by turns, which
  costs no more than a join since one `MatchData` serves any expression. A text with a lone
  surrogate (no record gives one since its decoding by `utils/utf` makes a broken byte U+FFFD; a string
  of a script still may) is matched as if each were U+FFFD,
  the places in it the same (`matchLossy`); the cells of the record sets write such a text the
  same way (`utils/utf.utf8Of`), never `to!string`, which throws. An expression that runs out of the stack of the JIT
  (1 MB, a group repeated by the character on a text past some 40 thousand units) is matched again by
  the interpreter (`Compiled.interpreted`); a runaway one ends at the limit of the engine
  (`Limits.match`, some 25 ms a text) as "not found" (`docs/backlog.md`).
- The portable dialect (`utils/portable_regex`): `PortableRegex.parse` checks a pattern and its
  flags (`i s m`) and refuses, with its position (`PortableRegexError.refusal`, `position` in
  code points), what JS, Python, PCRE, Java and .NET read differently; a pattern or flags not
  UTF-8 (a lone half of a surrogate pair from a script) too, `invalid` / `badFlag`, while
  `eq`/`contains` take such a text as utils/utf reads it (U+FFFD). Its meaning is ours,
  fixed in the tree: `.` any but `\n`, `^ $` the ends of the text (of a line under `m`), `i` by
  simple case folding of Unicode, `\d \w \s \b` by the properties of Unicode, as in the
  expressions of the window (`Shorthand`: `\d` Nd; `\w` L, N, Mn, Pc; `\s` Z and the white-space
  controls). The shorthands are the one place the dialects differ and ours takes a side; ASCII
  is written out (`[0-9]`). A class keeps its shorthands (`Node.shorthands`) apart from its
  ranges (`Node.items`). `TextRegex.of` translates the tree into the engine's syntax (named
  groups become numbered, `PortableRegex.groupNumber` maps a name) and compiles it as any
  expression: a shorthand alone is written bare (`[^\w]` as `\W`: a class of one runs up to
  1.5 times slower), `.` under `s` is `\p{Any}`, `^ $` under `m` are `(?:^|(?<=\n))` and
  `(?:$|(?=\n))` (PCRE2's own `m` gives no `^` after a last line break, the dialect does). A
  `RegexSet` joins its expressions with those of the window.
  `TextRegex.capture` gives a group of the first match, or not found if the group took no part.
  The engine of the record sets (`docs/stories/record-sets.md`) takes only this dialect; the
  filters of the window still take the engine's own syntax. One exception: `tab(id).filter()` of a program
  (`Predicate.rules`) is the filter of a tab as the window compiles it (`ColumnFilter.compile`), its regular
  expressions in the window's dialect, so that a program keeps the records the tab shows; a rule switched on
  that the log can't take refuses it (`ruleError`).
- The filters of the main view are rules, the same for every format
  (`log_core/rule_filter`):
  - a `FilterRule` (include / exclude / marker) is a set of `Condition`s on **column ids** of
    the format; a condition on a column the log doesn't have makes the rule "not applied"
    (`ruleError`), it is kept, never dropped silently. Where each log tells its columns (custom
    text) the id is not enough: a `Condition` keeps the `lineStart` of its column (`ColumnInfo.lineStart`,
    what a line begins with up to it), and one of another start is as of a missing column (`hasColumnOf`).
    `bindToLog` gives it to the rules that come into a document without one;
  - the checks a condition on a column of each kind may make are those `compileCondition` accepts;
    the rule editor of the window has its own list in `resources/rule-form.js`;
  - one condition compiled alone is a `ColumnCondition` (`compileCondition`, its regular
    expression in the engine's own syntax; `regexCondition` takes one compiled by the caller,
    `TextRegex.of` for the portable dialect; `regexSetCondition` any of several on one column
    in one pass; a condition holds its expressions as a `RegexSet`, of one or several): for whoever builds its own tree of conditions, the record sets
    (`docs/stories/record-sets.md`, `log_algebra/predicate`); its errors are texts of the
    window (`TrTextException`). A condition as a model writes it is read apart, in
    `log_core/condition_values`, with English errors (`ConditionValueError`):
    `modelCondition` of a `ModelCondition` (a value is a text or a JSON number, read by the kind of the column:
    milliseconds of a duration, a decimal number in a hex column, a level by name; an open bound of a range for
    `ge`/`le`) over `readBound`, `millisecondsToUnits`, `hexDigits`; the predicates of the record sets
    (`log_algebra/predicate`) call it. A column is found by its id by
    `log_core/column_lookup` (`columnIndex`; `columnIdsText` lists them for an error);
    a level by name and a label of an enum are found by `levelByName` and `labelIndex` (`rule_filter`),
    their other names too: of levels common ones (`warning`, `critical`, `err`, `trace`), of labels those a format
    gives (`ColumnInfo.aliases`); the rules, the conditions of a model and the export to .dlf use them alike;
  - a `FilterSet` is what one filter file holds; `ColumnFilter.compile` builds the view filter
    from the enabled rules of the enabled sets (shown: an include rule matches, or there is
    none, and no exclude rule does; markers don't filter);
  - a rule has a `RuleId` while its document is open (given by `DocumentFilters`, not saved);
    `RuleMatcher` finds the first rule *with a color* a record matches, of any kind: it
    colors the row. It runs for every row shown on the UI thread: keep matching
    cheap (the conditions of a rule are checked cheapest first; a substring on a short field is
    a few compares of code units, on a payload a call of the engine).
    A fallback idea if it gets slow is in `docs/backlog.md`.

## Filter Files

- Our own JSON format (`log_core/filter_file`, `<name>.<format id>.logfilter`, the format is
  also written inside) for any log; a `.dlf` (`formats/dlt/dlf`) for DLT logs
  only, converted to rules and back (`fromDlf`, `toDlf`), naming what is lost.
- `ui/filter_commands.DocumentFilters` does the panel commands of a document; its sets, and what the view shows of them,
  are in `ui/viewed_filters.ViewedFilters`. A
  set is a **copy**: a loaded file is copied into the settings of the log
  (`RecentFile.filters`, rules as in a filter file), edits are remembered at once, and a set
  can be exported. No file is referred to, so a file loaded for two logs doesn't tie them
  together.

- A filter set by a control of the interface, not by rules, is a quick filter (`ui/quick_filters`: `QuickFilters`, now the
  levels hidden, a `LevelSet`, and the values hidden or the only ones shown of the columns summed up, `ColumnValues`, set on the File Info page
  by `DocumentFilters.setQuick`, all at once). It is kept as what the control says, next to the sets
  (`KeptFilters`; the key `quickFilters` of the settings of a log beside `filterSets`), and becomes rules only when the filter is
  compiled (`quickSets`): rules that exclude, as include rules are joined by "or" and one more would show more. The records
  with no level are one of the set (`LogLevel.None`, "none"). Values are one rule a column, `Check.OneOf` or `Check.NoneOf` (with "" for no value), checks
  no set of the user nor a filter file has (`ofControls`). Those of columns the log has not stay as they are when others are set (`inPlaceOf`): it
  may be opened in another format again. MCP gets those rules with the sets (`filteringSets`). A log whose format has
  no level column keeps the set and doesn't filter by it. To add another: a field of `QuickFilters`, its key in
  `quickFiltersToJson` / `quickFiltersOf`, its part of `any` and `applicable`, its rules in `quickSets`, its part of `inPlaceOf`, the refusal of one the log
  can't be filtered by in `DocumentFilters.setQuick`, and its line with a cross on the Filters page (`quickLines` of
  `quick-filters.js`). `backend.setQuickFilters` replaces them all, so a page sends back those it doesn't show as it got them
  (`withChosen` of `quick-filters.js`, for File Info). A saved label the enum column no longer has is passed over, the others of the rule work.
- Every command on the filters goes through `AppSession.filterCommand`, a cancel too: it saves them and tells the script
  `onFiltersChanged`, and each place that shows filters (the Filters page, File Info) reads them again.
- The quick filters saved for a log may differ from those the view is filtered by: a cancel of the filter restored as the
  log is opened takes them off the view, not off the log, so they apply at the next open. Each state `ViewedFilters` keeps (of
  now, shown, asked) has both: `quick`, and `quickToKeep`, saved for the log, so a cancel gives both back. Only a choice of the
  user (`chooseQuick`) takes the place of what is kept, and only of those the log can be filtered by (`applicable`): the others
  (`notApplicable`) wait for the format that has their columns, through a cancel too. A document opened anew in the same tab
  (Retry, another format, a file replaced) is filtered as the view was (`carried`) and keeps the same (`inherit`). Sets need
  none of this: a cancel leaves them listed, switched off.
- Cancel of a running filter gives back only what started it (`AppSession.cancelMainView`):
  `ViewedFilters` keeps a copy of the sets and the quick filters as the view shows them (`_shown`; none before it was ever complete), taken when a load or a
  filter ended (`markShownBy`, else `markShown`, called by `DocumentUi.eventsProcessed` once the events of the turn are all processed): the
  sets of the time the filter of the view (`Document.viewFilter`) was asked, another may be asked since;
  a command that filters nothing (a name, a marker, a set of markers, a rule switched off) changes the copy too
  (`alsoAdded`, `alsoChanged`, `alsoRemoved`), so a cancel keeps it. `restoreShownAndFilter` takes the copy and filters anew, and the search asked
  last (`Document.searchAsked`) is asked again. Rules are found by id, sets by the id of the set, which a
  cancel never gives out again.
- A cancelled or failed search stays told so when the view is filtered (`ui/search_view_fsm`: only a search ends it),
  and the filter doesn't run it again (`LogDocument.stoppedSearch`). The clearing of the search is a search too, of
  nothing: a filter repeats it until it completes (`LogDocument._clearingSearch`), or an empty bar would say "cancelled".
- An export over a file writes that file (`utils/whole_file`): a link stays, its file keeps its mode, a read-only one is refused.

## Rule Editor and Colors

- The rule editor (`resources/rule-editor.htm`) has a row per column of the format it can edit (`editableColumns`: no times or durations;
  taken from all the columns, `backend.columns(docId)`, not the layout); the mapping of conditions to
  rows is the Sciter-free `resources/rule-form.js`, tested by `tests/js`. The rows are shown
  grouped by how they are edited (`rowColumns`), the conditions of a rule keep the order of the
  columns (`editableColumns`).
- A rule may hold a color switched off (`FilterRule.colorEnabled`), from an older filter file: the
  rule editor no longer makes one (no color keeps nothing, `colorFields` of `rule-form.js`) and
  opens it as no color; whoever colors reads `FilterRule.rowColor`, not `color`. A rule is copied by `FilterRule.dup`.
- A row carries the id of the first colored rule it matches (`LogMarks.rule`); the log table
  asks the document for its color (`AppSession.ruleColor`) and shows it as rule 27 of
  `.ai/rules/ux.md` says (`ui/log_table/log_columns`, `ui/log_table/painter`).

## Search

- The search is a query of chips (`ui/search_chips`, `log_core/search_filter`; script side
  `resources/search-editor.js`, `search-query.js`, `search-editing.js`, `edit-history.js`).
  A chip joined with the one before it (`SearchChip.withPrevious`, AND) makes a group with it;
  a record is found when all chips of any group are. `chipGroups` splits a query into its
  groups, for `SearchFilter.fromChips` and the MCP's words for a tab's search (`chipsText`)
  alike. Only the chips alone in their group go to the `RegexSet`s above; the groups are tried
  rule by rule.
  Each group has a match color (`resources/match-colors.*`), a chip alone being one; a chip keeps its color while the query
  is edited, until it is joined with chips at its left or taken apart from them (`assignColors`). It goes to the backend with
  the chip (`"color"` in the JSON of `startChipSearch`, `queryFromJson`), not as the chip's place in the query.
- The kind of a chip (`ChipKind`: text, regex, like) is a name in the JSON of the chips (`"kind"`); a query kept in the
  settings before it says `"isRegex"`, still read (`ui/search_chips`, `kindOf`). A like chip holds the text of a message
  and finds the payloads of the same template (`utils/like_text` over `utils/text_template`), white space folded, case told
  apart. The template of a payload is compared as it is made, up to the first unit that differs, so it costs no more than a
  text chip (`docs/stories/like-chip.md`); no join takes it (`SearchFilter._unjoined`). It holds the text, not the number of
  a message: a query outlives the log it was asked in (the history, the clipboard). `AppSession.likeTextOf` gives the text
  of a message in one line, `likeValuesJson` the places of its values, which the editor shades.
- A function of the search is a word that Tab makes a chip of its kind (`functionKinds` of `search-editing.js`,
  `functionTyped`, `takeFunction`); its hint is a `.function-hint` of `SearchEditor.render`.
- What a chip finds is colored by its chip's color: `AppSession.searchColors` (kept per search by `SearchColors` in
  `DocumentUi`) maps `MatchRange.chip` to it for the search the document runs, so the matches of an old search keep their
  colors until the new search starts; the color is the `extra` of a match fragment (`DocumentColumns.matchesOf`).
- `SearchFilter.matchRanges` writes what the chips found in the payload (`MatchRange`: start and end in UTF-16 units, chip)
  into the caller's buffer, a table row shows at most `maxMatchRanges` of them, by the same engine `matches` finds them with; `AppSession.matchesOf` computes nothing for a row the search didn't find.
- PCRE2 supports lookaheads `(?=…)`, `(?!…)` (and lookbehinds of a fixed length).
- The search runs in parallel blocks like the filter (`utils/parallel_scan`); its results are
  the search index of the document. Both indexes hold ranks, the places of the records in the order the views
  show (by time, or the order of the file, where a rank is the record's number: `domain/index/views`); a filter
  or a search asked while the records are sorted waits for the sort and runs over the new order.
