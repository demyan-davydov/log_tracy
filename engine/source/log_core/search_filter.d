//! The search of a log: the chips of a query, the filter of the search view compiled
//! from them, and the ranges they found in a payload.
module log_core.search_filter;

import log_core.log_filter;
import log_core.log_message;

import utils.like_text : forEachValue, LikeText;
import utils.text_regex : PlainText, RegexSet, TextRegex;
import std.typecons : Nullable;

//! How the text of a chip is looked for in the payload
enum ChipKind
{
    text, //!< found as it is
    regex, //!< a regular expression
    like, //!< the whole payload like it but for the numbers in it (utils/like_text); its case always counts
}

//! One condition of a search query (a chip of the search editor): a text to look for in
//! the payload in the way of its kind, with its own letter case.
struct SearchChip
{
    string text;
    ChipKind kind;
    bool ignoreCase;
    bool withPrevious; /// joined with the chip before it: both are to be found (AND)
}

//! @returns the places of the non-empty chips of a query in their groups: a chip and the ones after it
//!   joined with the previous one (`SearchChip.withPrevious`); a message is found if all the chips of
//!   any group are. An empty chip is skipped: the chips around it stay joined only if it was joined with
//!   both. The window (SearchFilter.fromChips) and whatever retells its search read the query by it.
size_t[][] chipGroups(const(SearchChip)[] chips) pure nothrow
{
    size_t[][] groups;
    bool apart; // an empty chip skipped was not joined with what is before it
    foreach (i, const ref chip; chips)
    {
        if (chip.text.length == 0)
        {
            apart |= !chip.withPrevious;
            continue;
        }
        if (chip.withPrevious && !apart && groups.length)
            groups[$ - 1] ~= i;
        else
            groups ~= [i];
        apart = false;
    }
    return groups;
}

//! A fragment of the payload a chip found: [start, end) in UTF-16 code units of
//! the payload, `chip` is the place of the chip in the query (empty chips counted)
struct MatchRange
{
    uint start;
    uint end;
    uint chip;
}

//! @brief The most fragments of one payload shown highlighted, in the rows of
//! both tables. A payload with more matches shows the first ones in the order
//! of the chips (see SearchFilter.matchRanges) and the rest of it plain: this
//! bounds the work and the cell sent to the script for a row with thousands of
//! matches. Nothing else depends on the number: the script shows as many as
//! the row has, so it can be changed here alone (MatchBuffer follows it).
//! matchRanges itself has no limit of its own, the length of the buffer it is
//! given is: another use may pass a buffer of any size.
enum maxMatchRanges = 20;

//! The fragments of one payload: a caller keeps one (on the stack) and lets
//! SearchFilter.matchRanges write into it, so finding them allocates nothing
alias MatchBuffer = MatchRange[maxMatchRanges];

//! @brief Checks a regular expression of a chip with the engine the search uses.
//! @return the error message, "" for a valid one
string checkRegex(const(char)[] pattern, bool ignoreCase)
{
    import utils.text_regex : RegexError;
    import utils.utf : utf16Of;

    try
    {
        TextRegex(utf16Of(pattern), ignoreCase);
        return "";
    }
    catch (RegexError e)
        return e.msg;
}

//! Search over the message payload. The rules are in groups: a rule and the ones after it that
//! are joined with the previous one. A message matches if every rule of any group does.
//! Its rules are immutable once compiled: the copies of a filter share them and their joins.
final class SearchFilter : LogFilter!wchar
{
    private static struct Rule
    {
        PlainText text; // a text chip
        TextRegex regex; // a regex chip, compiled once when the rule is added
        LikeText like; // a like chip
        ChipKind kind;
        bool withPrevious; // in the group of the rule before it
        uint chip; // the place of its chip in the query

        //! Compiles the chip
        //! @throws RegexError if a regex chip is not a valid regular expression
        this(const(char)[] textUtf8, ChipKind kind, bool ignoreCase, bool withPrevious, uint chip)
        {
            import utils.utf : utf16Of;

            final switch (kind)
            {
            case ChipKind.text:
                text = PlainText(utf16Of(textUtf8), ignoreCase);
                break;
            case ChipKind.regex:
                regex = TextRegex(utf16Of(textUtf8), ignoreCase);
                break;
            case ChipKind.like:
                like = LikeText(utf16Of(textUtf8));
                break;
            }
            this.kind = kind;
            this.withPrevious = withPrevious;
            this.chip = chip;
        }
    }

    alias Message = LogMessage!wchar;

    private immutable(Rule)[] _rules;
    private const(SearchChip)[] _chips; // of fromChips: the query as the user wrote it
    //! The text rules (their literals) and the regex rules that are alone in their group, each kind
    //! tried by `matches` in a few joins (utils/text_regex). Apart: joined with expressions,
    //! literals are often slower
    private RegexSet _literals, _regexes;
    //! The rules alone in their group that no join takes: the like chips, the texts too long for the engine
    private immutable(Rule)[] _unjoined;
    //! The groups of two rules or more, slices of _rules: a join of expressions can't say
    //! "all of them", so their rules are tried by turns
    private immutable(Rule[])[] _groups;

    this()
    {
    }

    //! A copy that shares the compiled rules and joins of `other`
    this(const typeof(this) other) pure
    {
        _rules = other._rules;
        _chips = other._chips;
        _literals = other._literals;
        _regexes = other._regexes;
        _unjoined = other._unjoined;
        _groups = other._groups;
    }

    //! @brief Builds the filter for the chips of a query: a message matches if all
    //! the chips of any group do (chipGroups).
    //! @return null if no chip is left, which means "no search"
    //! @throws RegexError if a regex chip is not a valid regular expression
    static SearchFilter fromChips(const(SearchChip)[] chips)
    {
        auto filter = new SearchFilter();
        foreach (group; chipGroups(chips))
            foreach (k, i; group)
                filter._rules ~= Rule(chips[i].text, chips[i].kind, chips[i].ignoreCase, k > 0, cast(uint) i);
        filter.join(); // once for the query, not once for each chip
        filter._chips = chips.dup;
        return filter._rules.length ? filter : null;
    }

    //! @returns the chips the filter was built from (fromChips), as they were given
    const(SearchChip)[] chips() const pure nothrow @nogc
    {
        return _chips;
    }

    //! The end of the group that starts at the rule `from`
    private size_t groupEnd(size_t from) const pure nothrow @nogc @safe
    {
        size_t to = from + 1;
        while (to < _rules.length && _rules[to].withPrevious)
            to++;
        return to;
    }

    //! Builds what `matches` tries the rules with: the sets of the rules alone, the groups
    private void join()
    {
        const(TextRegex)[] literals, regexes;
        _unjoined = null;
        _groups = null;
        for (size_t from = 0, to; from < _rules.length; from = to)
        {
            to = groupEnd(from);
            if (to - from > 1)
                _groups ~= _rules[from .. to];
            else if (_rules[from].kind == ChipKind.regex)
                regexes ~= _rules[from].regex;
            else if (_rules[from].kind == ChipKind.text && _rules[from].text.literal !is null)
                literals ~= *_rules[from].text.literal;
            else
                _unjoined ~= _rules[from];
        }
        _literals = RegexSet(literals);
        _regexes = RegexSet(regexes);
    }

    private static bool matches(scope ref const(Rule) rule, scope ref const(Message) msg)
    {
        final switch (rule.kind)
        {
        case ChipKind.text:
            return rule.text.foundIn(msg.payloadText);
        case ChipKind.regex:
            return rule.regex.foundIn(msg.payloadText);
        case ChipKind.like:
            return rule.like.foundIn(msg.payloadText);
        }
    }

    //! Whether every rule of a group matches: the likes first, most records differ at once, then the
    //! texts, they cost less than expressions
    private static bool allMatch(scope const(Rule)[] group, scope ref const(Message) msg)
    {
        static foreach (kind; [ChipKind.like, ChipKind.text, ChipKind.regex])
            foreach (const ref rule; group)
                if (rule.kind == kind && !matches(rule, msg))
                    return false;
        return true;
    }

    //! @brief The fragments of the payload of `msg` the chips found, to show them:
    //! the chips in their order, each over the whole payload; the part of a match
    //! already found by an earlier chip is left out, the rest of it is kept. The
    //! chips of a group not found whole show nothing. Empty matches are skipped. A like
    //! chip shows the numbers of the payload, what may differ from its text.
    //! Takes no GC memory.
    //! @param buffer - where the fragments are written (usually a MatchBuffer);
    //! its length is the most fragments: once it is full the chips left and the
    //! matches left are not looked for, so it holds the first ones in the order
    //! of the chips. That is not an error: the rest of the payload is shown plain.
    //! @return the fragments by their start: the start of `buffer`
    MatchRange[] matchRanges(scope ref const(Message) msg, return scope MatchRange[] buffer) const
    {
        size_t count; // buffer[0 .. count], kept by start: they never overlap
        const text = msg.payloadText;

        // Adds the parts of [start, end) no fragment covers yet, each at its place
        // by start (no sort); false once the buffer is full
        bool add(size_t start, size_t end, uint chip)
        {
            size_t from = start, i = 0;
            while (from < end)
            {
                while (i < count && buffer[i].end <= from)
                    i++; // before the part left
                const covering = i < count && buffer[i].start < end;
                const gapEnd = covering ? buffer[i].start : end;
                if (gapEnd > from)
                {
                    foreach_reverse (j; i .. count)
                        buffer[j + 1] = buffer[j]; // room at i: count < buffer.length here
                    buffer[i] = MatchRange(cast(uint) from, cast(uint) gapEnd, chip);
                    i++;
                    if (++count == buffer.length)
                        return false;
                }
                if (!covering)
                    break;
                from = buffer[i].end; // the covered part is the earlier chip's
            }
            return true;
        }

        rules: for (size_t from = 0, to; from < _rules.length && count < buffer.length; from = to)
        {
            to = groupEnd(from);
            // the places a like chip shows are the numbers of any payload: they say nothing of whether it is found
            const mustMatch = to - from > 1 || _rules[from].kind == ChipKind.like;
            if (mustMatch && !allMatch(_rules[from .. to], msg))
                continue;

            foreach (const ref rule; _rules[from .. to])
            {
                if (count == buffer.length)
                    break rules;
                if (rule.kind == ChipKind.text && rule.text.isEmpty)
                    continue; // only empty places, every one of the payload

                bool full = false;
                scope sink = (size_t start, size_t end) {
                    full = end > start && !add(start, end, rule.chip);
                    return !full;
                };
                final switch (rule.kind)
                {
                case ChipKind.text:
                    rule.text.forEachMatch(text, sink);
                    break;
                case ChipKind.regex:
                    rule.regex.forEachMatch(text, sink);
                    break;
                case ChipKind.like:
                    forEachValue(text, sink);
                    break;
                }
                if (full)
                    break rules;
            }
        }
        return buffer[0 .. count];
    }

    // implement LogFilter. Every record of a search: the rules alone of a kind are
    // tried in joins, not by turns (utils/text_regex.RegexSet)
    bool matches(scope ref const(Message) item) const
    {
        const text = item.payloadText;
        if (_literals.foundIn(text) || _regexes.foundIn(text))
            return true;
        foreach (const ref rule; _unjoined)
            if (matches(rule, item))
                return true;
        foreach (group; _groups)
            if (allMatch(group, item))
                return true;
        return false;
    }

    //! The index of the first rule of the first group that matches, Nullable.init if none does
    Nullable!uint matchIndex(scope ref const(Message) item) const
    {
        for (size_t from = 0, to; from < _rules.length; from = to)
        {
            to = groupEnd(from);
            if (allMatch(_rules[from .. to], item))
                return Nullable!uint(cast(uint) from);
        }
        return Nullable!uint.init;
    }

    bool needsPayload() const pure nothrow @nogc => true;

    immutable(LogFilter!CharType) idup() const pure
    {
        return cast(immutable) dup();
    }

    LogFilter!CharType dup() const pure
    {
        return new SearchFilter(this);
    }
}

version (unittest)
{
    private LogMessage!wchar messageWithPayload(string payload)
    {
        LogMessage!wchar msg;
        msg.beginRecord();
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(payload);
        builder.storePayload();
        return msg;
    }

    /// The fragments matchRanges writes to a buffer of `size`, copied out of it
    private MatchRange[] matchesIn(const SearchFilter filter, ref const(LogMessage!wchar) msg,
        size_t size = maxMatchRanges)
    {
        auto buffer = new MatchRange[size];
        return filter.matchRanges(msg, buffer).dup;
    }
}

@("SearchFilter: a text chip, with and without case")
unittest
{
    auto msg = messageWithPayload("Connection Timeout after 30s");

    assert(SearchFilter.fromChips([SearchChip("Timeout", ChipKind.text, false)]).matches(msg));
    assert(!SearchFilter.fromChips([SearchChip("timeout", ChipKind.text, false)]).matches(msg), "case-sensitive by default");
    assert(SearchFilter.fromChips([SearchChip("timeout", ChipKind.text, true)]).matches(msg));
    assert(!SearchFilter.fromChips([SearchChip("refused", ChipKind.text, true)]).matches(msg));

    // Regex metacharacters are plain text in a text search
    assert(!SearchFilter.fromChips([SearchChip("Time.*", ChipKind.text, false)]).matches(msg));
    assert(SearchFilter.fromChips([SearchChip("30s", ChipKind.text, false)]).matches(msg));
}

@("SearchFilter: a regex chip, with and without case")
unittest
{
    auto msg = messageWithPayload("Connection Timeout after 30s");

    assert(SearchFilter.fromChips([SearchChip(`Time\w+ after \d+s`, ChipKind.regex, false)]).matches(msg));
    assert(!SearchFilter.fromChips([SearchChip(`^Timeout`, ChipKind.regex, false)]).matches(msg), "anchors work");
    assert(!SearchFilter.fromChips([SearchChip(`timeout`, ChipKind.regex, false)]).matches(msg), "case-sensitive by default");
    assert(SearchFilter.fromChips([SearchChip(`timeout`, ChipKind.regex, true)]).matches(msg));
    assert(SearchFilter.fromChips([SearchChip(`refused|timeout`, ChipKind.regex, true)]).matches(msg));
}

@("SearchFilter: an invalid regex is reported when the filter is built")
unittest
{
    import std.exception : assertThrown;
    import utils.text_regex : RegexError;

    assertThrown!RegexError(SearchFilter.fromChips([SearchChip("(unclosed", ChipKind.regex, false)]));
    assert(SearchFilter.fromChips([SearchChip("(unclosed", ChipKind.text, false)]) !is null, "fine as plain text");
}

@("SearchFilter: a like chip finds the whole payload the same but for its numbers, whatever its case flag")
unittest
{
    foreach (ignoreCase; [false, true])
    {
        auto filter = SearchFilter.fromChips([SearchChip("Retry 3 of 5", ChipKind.like, ignoreCase)]);
        auto copy = cast(SearchFilter) filter.dup();
        const payloads = ["Retry 3 of 5", "Retry 41 of 50", "Retry 3 of 5 done", "retry 3 of 5", "a Retry 3 of 5", ""];
        const expected = [true, true, false, false, false, false];
        foreach (i, payload; payloads)
        {
            auto msg = messageWithPayload(payload);
            foreach (one; [filter, copy])
            {
                assert(one.matches(msg) == expected[i], payload);
                assert(one.matches(msg) == !one.matchIndex(msg).isNull, payload);
            }
        }
    }
}

@("SearchFilter: a like chip beside others and joined with one")
unittest
{
    static bool found(const SearchFilter filter, string payload)
    {
        auto msg = messageWithPayload(payload);
        return filter.matches(msg);
    }

    const like = SearchChip("job 1 done", ChipKind.like);
    const any = SearchFilter.fromChips([SearchChip("error"), like, SearchChip(`^x\d`, ChipKind.regex)]);
    foreach (payload; ["an error", "job 72 done", "x1"])
        assert(found(any, payload), payload);
    assert(!found(any, "job done"));

    const both = SearchFilter.fromChips([like, SearchChip("7", ChipKind.text, false, true)]);
    assert(found(both, "job 72 done") && !found(both, "job 1 done") && !found(both, "7"));
}

@("matchRanges: a like chip shows the numbers of a payload like it, nothing of any other")
unittest
{
    auto msg = messageWithPayload("Retry 41 of 50");
    const filter = SearchFilter.fromChips([SearchChip("Retry 3 of 5", ChipKind.like)]);
    assert(matchesIn(filter, msg) == [MatchRange(6, 8, 0), MatchRange(12, 14, 0)]);
    auto other = messageWithPayload("Retry 41 of 50 done");
    assert(matchesIn(filter, other).length == 0);
    assert(matchesIn(filter, msg, 1) == [MatchRange(6, 8, 0)], "as many as the buffer holds");

    // an earlier chip keeps what it found
    const after = SearchFilter.fromChips([SearchChip("41 of"), SearchChip("Retry 3 of 5", ChipKind.like)]);
    assert(matchesIn(after, msg) == [MatchRange(6, 11, 0), MatchRange(12, 14, 1)]);

    auto still = messageWithPayload("Service started");
    const plain = SearchFilter.fromChips([SearchChip("Service started", ChipKind.like)]);
    assert(plain.matches(still) && matchesIn(plain, still).length == 0, "found, no number to show");
}

@("SearchFilter: a chip query matches a message if any chip does")
unittest
{
    auto msg = messageWithPayload("Connection Timeout after 30s");
    const chips = [SearchChip("refused"), SearchChip(`time\w+`, ChipKind.regex, true), SearchChip("Conn")];
    auto filter = SearchFilter.fromChips(chips);
    assert(filter.matches(msg));
    assert(filter.matchIndex(msg).get == 1, "the first chip that matches");
    assert(filter.chips == chips && new SearchFilter(filter).chips == chips, "the query as given, a copy too");

    assert(!SearchFilter.fromChips([SearchChip("timeout"), SearchChip("^after", ChipKind.regex)]).matches(msg),
        "each chip keeps its own case and type");
    assert(SearchFilter.fromChips([SearchChip("timeout", ChipKind.text, true)]).matches(msg));
    assert(!SearchFilter.fromChips([SearchChip("Time.*")]).matches(msg), "a text chip is plain text");
}

@("SearchFilter: empty chips are skipped, no chips means no search")
unittest
{
    auto msg = messageWithPayload("disk error");
    assert(SearchFilter.fromChips(null) is null);
    assert(SearchFilter.fromChips([SearchChip(""), SearchChip("", ChipKind.regex)]) is null);

    auto filter = SearchFilter.fromChips([SearchChip(""), SearchChip("error")]);
    assert(filter.matchIndex(msg).get == 0, "the empty chip is not a rule");
    assert(!SearchFilter.fromChips([SearchChip(""), SearchChip("warning")]).matches(msg),
        "an empty chip doesn't match everything");
    auto spaced = messageWithPayload("a b");
    assert(SearchFilter.fromChips([SearchChip(" ")]).matches(spaced),
        "a chip of spaces is not empty");
}

@("SearchFilter: an invalid regex chip is reported when the filter is built")
unittest
{
    import std.exception : assertThrown;
    import utils.text_regex : RegexError;

    assertThrown!RegexError(SearchFilter.fromChips([SearchChip("ok"), SearchChip("(unclosed", ChipKind.regex)]));
}

@("SearchFilter: several regex chips, each in its case, also in a copy; matches agrees with matchIndex")
unittest
{
    const chips = [SearchChip(`err\w+ \d`, ChipKind.regex), SearchChip("FAIL", ChipKind.regex, true), SearchChip("plain"),
        SearchChip(`(a)\1`, ChipKind.regex), SearchChip(`^Start`, ChipKind.regex)];
    auto filter = SearchFilter.fromChips(chips);
    auto copy = cast(SearchFilter) filter.dup();
    const payloads = ["error 1", "Error 1", "a fail", "plain text", "aa", "Start here", "start here",
        "nothing"];
    const expected = [true, false, true, true, true, true, false, false];
    foreach (i, payload; payloads)
    {
        auto msg = messageWithPayload(payload);
        foreach (one; [filter, copy])
        {
            assert(one.matches(msg) == expected[i], payload);
            assert(one.matches(msg) == !one.matchIndex(msg).isNull, payload);
        }
    }
}

@("SearchFilter: a copy shares the rules and their joins, compiled once")
unittest
{
    auto filter = SearchFilter.fromChips([SearchChip(`err\w+`, ChipKind.regex), SearchChip("plain")]);
    auto copy = cast(SearchFilter) filter.dup();
    auto frozen = cast(immutable SearchFilter) filter.idup();
    foreach (const other; [cast(const SearchFilter) copy, frozen])
    {
        assert(other._rules.ptr is filter._rules.ptr);
        assert(other._literals == filter._literals && other._regexes == filter._regexes);
    }
    auto msg = messageWithPayload("an error");
    assert(copy.matches(msg) && copy.matchIndex(msg).get == 0 && frozen.matches(msg));
}

@("SearchFilter: several text chips, each plain and in its case; matches agrees with matchIndex and the highlights")
unittest
{
    const chips = [SearchChip("(a.b)"), SearchChip("ошибка", ChipKind.text, true), SearchChip(`\1`), SearchChip("s", ChipKind.text, true),
        SearchChip("Timeout")];
    auto filter = SearchFilter.fromChips(chips);
    auto copy = cast(SearchFilter) filter.dup();
    // ſ is an s in another case, by the simple case folding of Unicode
    const payloads = ["x (a.b)", "aXb", "ОШИБКА", `\1`, "ſ", "Timeout", "timeout", "nothing"];
    const expected = [true, false, true, true, true, true, false, false];
    foreach (i, payload; payloads)
    {
        auto msg = messageWithPayload(payload);
        foreach (one; [filter, copy])
        {
            assert(one.matches(msg) == expected[i], payload);
            assert(one.matches(msg) == !one.matchIndex(msg).isNull, payload);
            assert(one.matches(msg) == (matchesIn(one, msg).length > 0), payload);
        }
    }
}

@("SearchFilter: text chips too long for the engine, alone or together, are found and highlighted all the same")
unittest
{
    import std.array : replicate;

    const alone = "a".replicate(40_000) ~ "!";
    const first = "b".replicate(20_000), second = "c".replicate(20_000);
    auto filter = SearchFilter.fromChips([SearchChip(alone), SearchChip(first, ChipKind.text, true), SearchChip(second)]);
    foreach (i, payload; [alone, "B".replicate(20_000), second])
    {
        auto msg = messageWithPayload(payload);
        assert(filter.matches(msg));
        assert(filter.matchIndex(msg).get == i);
        assert(matchesIn(filter, msg) == [MatchRange(0, cast(uint) payload.length, cast(uint) i)]);
    }
    auto other = messageWithPayload("abc");
    assert(!filter.matches(other));
}

@("SearchFilter: chips joined with the previous one match only all together, the groups any of them")
unittest
{
    // (connect AND fail\w+) OR timeout
    const chips = [SearchChip("Connect", ChipKind.text, true), SearchChip(`fail\w+`, ChipKind.regex, false, true), SearchChip("timeout")];
    auto filter = SearchFilter.fromChips(chips);
    auto copy = cast(SearchFilter) filter.dup();
    const payloads = ["connect failed", "failed to connect", "connect refused", "send failed", "a timeout", "nothing",
        "connect Failed"];
    const expected = [true, true, false, false, true, false, false];
    foreach (i, payload; payloads)
    {
        auto msg = messageWithPayload(payload);
        foreach (one; [filter, copy])
        {
            assert(one.matches(msg) == expected[i], payload);
            assert(one.matches(msg) == !one.matchIndex(msg).isNull, payload);
        }
    }
}

@("SearchFilter: an empty chip skipped joins the chips around it only if both its sides were joined")
unittest
{
    auto one = messageWithPayload("alpha");
    SearchFilter of(bool emptyJoined, bool lastJoined)
    {
        return SearchFilter.fromChips([SearchChip("alpha"), SearchChip("", ChipKind.text, false, emptyJoined),
            SearchChip("beta", ChipKind.text, false, lastJoined)]);
    }

    assert(of(false, true).matches(one), "alpha | [empty & beta] is alpha | beta");
    assert(of(true, false).matches(one), "alpha & empty | beta is alpha | beta");
    assert(!of(true, true).matches(one), "alpha & empty & beta is alpha & beta");
    assert(SearchFilter.fromChips([SearchChip(""), SearchChip("alpha", ChipKind.text, false, true)]).matches(one),
        "nothing before the first chip left to join");
}

@("chipGroups: the places of the non-empty chips by groups; an empty chip joins its neighbours only if joined with both")
unittest
{
    SearchChip chip(string text, bool joined = false)
    {
        return SearchChip(text, ChipKind.text, false, joined);
    }

    assert(chipGroups([chip("a"), chip("b", true), chip("c")]) == [[0, 1], [2]]);
    assert(chipGroups([chip("a"), chip("", true), chip("b", true)]) == [[0, 2]], "both sides joined");
    assert(chipGroups([chip("a"), chip(""), chip("b", true)]) == [[0], [2]]);
    assert(chipGroups([chip("a"), chip("", true), chip("b")]) == [[0], [2]]);
    assert(chipGroups([chip(""), chip("a", true)]) == [[1]], "nothing before the first chip left to join");
    assert(chipGroups([chip("")]).length == 0 && chipGroups(null).length == 0);
}

@("SearchFilter: a text chip too long for the engine is a part of its group, not a find of its own")
unittest
{
    import std.array : replicate;

    const long_ = "a".replicate(40_000);
    auto filter = SearchFilter.fromChips([SearchChip(long_), SearchChip("end", ChipKind.text, false, true)]);
    auto alone = messageWithPayload(long_);
    auto both = messageWithPayload(long_ ~ " end");
    assert(!filter.matches(alone) && filter.matchIndex(alone).isNull);
    assert(filter.matches(both) && filter.matchIndex(both).get == 0);
}

@("checkRegex: the error of an invalid regex, nothing for a valid one")
unittest
{
    assert(checkRegex(`time(out|d)\s+\d`, false) == "");
    assert(checkRegex(`(?=.*a)(?!.*b)`, true) == "", "lookarounds express AND and NOT");
    assert(checkRegex("(unclosed", false).length > 0);
    assert(checkRegex("[a-", true).length > 0);
}

@("matchRanges: every match of every chip, by its start")
unittest
{
    auto msg = messageWithPayload("error: disk error, net ok");
    const filter = SearchFilter.fromChips([SearchChip("error"), SearchChip(`n\w+`, ChipKind.regex)]);
    assert(matchesIn(filter, msg) == [MatchRange(0, 5, 0), MatchRange(12, 17, 0), MatchRange(19, 22, 1)]);
}

@("matchRanges: an earlier chip wins, a later one keeps only what is left")
unittest
{
    auto msg = messageWithPayload("timeout after 30s");
    // "time" first; "timeout" is shown only for "out"; "after 30s" is whole
    const filter = SearchFilter.fromChips([SearchChip("time"), SearchChip("timeout"), SearchChip(`after \d+s`, ChipKind.regex)]);
    assert(matchesIn(filter, msg) == [MatchRange(0, 4, 0), MatchRange(4, 7, 1), MatchRange(8, 17, 2)]);

    // a later match covered in the middle is split around it
    const inside = SearchFilter.fromChips([SearchChip("out"), SearchChip("timeout after")]);
    assert(matchesIn(inside, msg) == [MatchRange(0, 4, 1), MatchRange(4, 7, 0), MatchRange(7, 13, 1)]);

    // a later match covered whole is not shown
    const covered = SearchFilter.fromChips([SearchChip("timeout"), SearchChip("time")]);
    assert(matchesIn(covered, msg) == [MatchRange(0, 7, 0)]);
}

@("matchRanges: a regex sees the whole payload, its anchors too")
unittest
{
    auto msg = messageWithPayload("foo bar foo");
    // "bar" is found first; ^foo is still the foo at the start only
    const filter = SearchFilter.fromChips([SearchChip("bar"), SearchChip("^foo", ChipKind.regex)]);
    assert(matchesIn(filter, msg) == [MatchRange(0, 3, 1), MatchRange(4, 7, 0)]);
}

@("matchRanges: the case of each chip, empty regex matches skipped")
unittest
{
    auto msg = messageWithPayload("Error ERROR error");
    assert(matchesIn(SearchFilter.fromChips([SearchChip("error", ChipKind.text, true)]), msg)
        == [MatchRange(0, 5, 0), MatchRange(6, 11, 0), MatchRange(12, 17, 0)]);
    assert(matchesIn(SearchFilter.fromChips([SearchChip("error")]), msg) == [MatchRange(12, 17, 0)]);
    assert(matchesIn(SearchFilter.fromChips([SearchChip("x*", ChipKind.regex)]), msg).length == 0, "only empty matches");
}

@("matchRanges: the chip is its place in the query, empty chips counted")
unittest
{
    auto msg = messageWithPayload("abc");
    const filter = SearchFilter.fromChips([SearchChip(""), SearchChip("b")]);
    assert(matchesIn(filter, msg) == [MatchRange(1, 2, 1)]);
}

@("matchRanges: as many fragments as the buffer holds, the earlier chips first")
unittest
{
    auto msg = messageWithPayload("a a a b");
    const filter = SearchFilter.fromChips([SearchChip("a"), SearchChip("b")]);
    assert(matchesIn(filter, msg, 2) == [MatchRange(0, 1, 0), MatchRange(2, 3, 0)]);
    assert(matchesIn(filter, msg, 0).length == 0, "no room, nothing found");
    assert(matchesIn(filter, msg).length == 4);

    // a later chip found earlier in the payload is inserted before the rest:
    // what is left out is still the end of the order of the chips
    auto late = messageWithPayload("b a a");
    assert(matchesIn(filter, late, 2) == [MatchRange(2, 3, 0), MatchRange(4, 5, 0)]);
    assert(matchesIn(filter, late, 3) == [MatchRange(0, 1, 1), MatchRange(2, 3, 0), MatchRange(4, 5, 0)]);
}

@("matchRanges: a payload with more matches than maxMatchRanges shows the first of them")
unittest
{
    import std.array : replicate;

    auto msg = messageWithPayload("x ".replicate(maxMatchRanges + 5));
    MatchBuffer buffer;
    const found = SearchFilter.fromChips([SearchChip("x")]).matchRanges(msg, buffer[]);
    assert(found.length == maxMatchRanges);
    assert(found[$ - 1] == MatchRange(2 * (maxMatchRanges - 1), 2 * maxMatchRanges - 1, 0), "the first ones, in order");
    assert(found.ptr == buffer.ptr, "written to the caller's buffer");
}

@("matchRanges: text chips allocate nothing")
unittest
{
    import core.memory : GC;

    auto msg = messageWithPayload("error: disk error, net ok");
    // a chip alone and a group, whose rules are tried before its matches are looked for
    const filter = SearchFilter.fromChips([SearchChip("error"), SearchChip("ok"),
        SearchChip("disk", ChipKind.text, false, true)]);
    MatchBuffer buffer;
    const before = GC.stats().allocatedInCurrentThread;
    const found = filter.matchRanges(msg, buffer[]);
    assert(GC.stats().allocatedInCurrentThread == before, "no GC memory");
    assert(found.length == 4);
}

@("matchRanges: positions in UTF-16 code units, as the script counts them")
unittest
{
    LogMessage!wchar wide;
    wide.beginRecord();
    auto builder = wide.payloadBuilder();
    builder.appendUtf8("щит 😀 ok");
    builder.storePayload();
    // "щит " is 4 units, the emoji 2, then a space
    assert(matchesIn(SearchFilter.fromChips([SearchChip("ok")]), wide) == [MatchRange(7, 9, 0)]);
}

@("SearchFilter: dup keeps the rules")
unittest
{
    auto msg = messageWithPayload("disk error");
    const filter = SearchFilter.fromChips([SearchChip("ERROR", ChipKind.regex, true)]);
    assert(filter.dup().matches(msg));
}

@("matchRanges: a group not found whole shows nothing, even for its chips that are there")
unittest
{
    auto filter = SearchFilter.fromChips([SearchChip("connect"), SearchChip("failed", ChipKind.text, false, true),
        SearchChip("timeout")]);
    auto partly = messageWithPayload("connect timeout");
    assert(matchesIn(filter, partly) == [MatchRange(8, 15, 2)]);
    auto whole = messageWithPayload("connect failed");
    assert(matchesIn(filter, whole) == [MatchRange(0, 7, 0), MatchRange(8, 14, 1)]);
}

@("matchRanges: a chip of a group found with nothing to show still counts as found")
unittest
{
    auto msg = messageWithPayload("timeout");
    // an empty match, and a match covered by an earlier chip
    const empty = SearchFilter.fromChips([SearchChip("x*", ChipKind.regex), SearchChip("out", ChipKind.text, false, true)]);
    assert(matchesIn(empty, msg) == [MatchRange(4, 7, 1)]);
    const covered = SearchFilter.fromChips([SearchChip("timeout"), SearchChip("time", ChipKind.text, false, true)]);
    assert(matchesIn(covered, msg) == [MatchRange(0, 7, 0)]);
}
