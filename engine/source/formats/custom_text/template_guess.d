//! The template of the lines of a text log (formats/custom_text/line_template) told by its first
//! lines: column by column from the left, each taken when nearly every line has it. The columns end
//! where the lines stop being alike: a column sure by itself (a time, a level, a bracket, a separator)
//! keeps those before it; words with nothing sure after them are the message.
module formats.custom_text.template_guess;

import formats.custom_text.line_signs : beginsWith, blankRun, isBlank, isDigit, isLetter, isSoftSign, signsAt, trimmed, wordLength;
import formats.custom_text.line_template : LineFields, LineTemplate, numberEnd, readLevel;
import formats.custom_text.line_time : DateNumbers, isOfOrder, readTime, TimeStyle, TimeTail, usualKind;
import log_core.log_level : LogLevel;
import log_core.log_message : TimeKind, timeKindName;

import std.algorithm : canFind, count, filter, map, maxElement, min, sort;
import std.array : array;

//! What the lines tell
struct TemplateGuess
{
    string text; //!< of the template; "" if the lines have no columns
    LineTemplate made; //!< of `text`, set when it is
    size_t lines; //!< looked at, the empty ones left out
    size_t records; //!< of them those that begin a record: with the time at its place, all if they have none
    size_t matched; //!< of the lines those the template splits; 0 without one
    //! No line tells the order of the date: the style is dmy after `.` and `-`, mdy after `/` (yymd if there is no such
    //! month), md with no year, which may be wrong
    bool dateOrderUnknown;
}

//! @param head - the first bytes of the log, meant as UTF-8 (any will do); a line cut by their end is left out
TemplateGuess guessTemplate(const(char)[] head)
{
    TemplateGuess guess;
    auto lines = linesOf(head);
    guess.lines = lines.length;
    auto records = recordsOf(lines);
    guess.records = records.lines.length;
    if (records.lines.length < minLines)
        return guess;

    auto walk = Walk(records);
    const text = walk.run();
    if (!text.length)
        return guess;
    const made = LineTemplate.parse(text);
    LineFields fields;
    const matched = lines.count!(line => made.split(line, fields));
    if (matched < minLines || matched < nearly(guess.records))
        return guess;
    guess.text = text;
    guess.made = made;
    guess.matched = matched;
    guess.dateOrderUnknown = records.dateOrderUnknown;
    return guess;
}

//! The fewest lines that tell columns
enum size_t minLines = 3;

//! The lines that tell nearly as well as the whole head does: of 296 real logs 257 are told as by the head by 3 lines, 272 by 20, and
//! more add little (docs/experiments/2026-12-22-few-lines.md)
enum size_t enoughLines = 20;

//! @returns the lines of `head` a guess looks at: the whole ones that hold anything
size_t lineCount(const(char)[] head)
{
    return linesOf(head).length;
}

// How many of `n` lines are nearly all: 9 of 10
private size_t nearly(size_t n) pure nothrow @nogc @safe
{
    return n - n / 10;
}

// The lines of `head` that hold anything, whole
private const(char)[][] linesOf(const(char)[] head)
{
    import std.string : indexOf;

    const(char)[][] lines;
    if (head.length >= 3 && head[0 .. 3] == "\xEF\xBB\xBF")
        head = head[3 .. $];
    for (;;)
    {
        const end = head.indexOf('\n');
        if (end < 0)
            return lines; // cut, or written still
        auto line = head[0 .. end];
        if (line.length && line[$ - 1] == '\r')
            line = line[0 .. $ - 1];
        if (blankRun(line) < line.length)
            lines ~= line;
        head = head[end + 1 .. $];
    }
}

// ─── The Time ───────────────────────────────────────────────────────────────

// The lines that begin a record: those with the time at the place most have it, all if they have none
private struct Records
{
    const(char)[][] lines;
    bool timed;
    TimeStyle style;
    size_t words; // before the time
    bool dateOrderUnknown;
}

private enum size_t maxTimeAt = 80; // a time further in a line is of its message
private enum size_t maxWordsBefore = 5;

private bool isTimeAt(const(char)[] s, TimeStyle style) pure nothrow @nogc @safe
{
    long ns;
    TimeKind kind;
    return readTime(s, style, TimeTail.any, ns, kind);
}

private Records recordsOf(const(char)[][] lines)
{
    import std.traits : EnumMembers;

    static struct Place
    {
        TimeStyle style;
        size_t words; // before it
    }

    const(char)[][][Place] byPlace;
    foreach (line; lines)
    {
        size_t words;
        search: foreach (i; 0 .. min(line.length, maxTimeAt))
        {
            if (i > 0 && isBlank(line[i - 1]) && !isBlank(line[i]))
                ++words;
            if (words > maxWordsBefore)
                break;
            if (i > 0 && (isDigit(line[i - 1]) || isLetter(line[i - 1]) || line[i - 1] == '-' || line[i - 1] == '.'))
                continue;
            foreach (style; EnumMembers!TimeStyle)
            {
                // Digits alone are a time only at the start: elsewhere they are any number
                if (style == TimeStyle.epoch && words > 0)
                    continue;
                if (!isTimeAt(line[i .. $], style))
                    continue;
                // Told apart below
                const kept = style == TimeStyle.mdy || style == TimeStyle.yymd ? TimeStyle.dmy
                    : style == TimeStyle.dm ? TimeStyle.md : style;
                byPlace.require(Place(kept, words), null) ~= line;
                break search;
            }
        }
    }

    Records found = {lines: lines};
    size_t most;
    foreach (place, of; byPlace)
        // Of two places as good the one nearer the start: a table of D has no order of its own
        if (of.length > most || (of.length == most && place.words < found.words))
        {
            most = of.length;
            found.style = place.style;
            found.words = place.words;
            found.lines = of;
        }
    // Few times inside the lines are named by a text; at the start of a line they begin the records of a
    // log, however long the stack traces between them are
    if (most < minLines || (found.words > 0 && most < lines.length / 20))
        return Records(lines);
    found.timed = true;
    if (found.style == TimeStyle.dmy)
        tellDateOrder(found);
    else if (found.style == TimeStyle.md)
        tellShortDateOrder(found);
    return found;
}

// The dates of `lines`, each from its first digit on: one a line, the time looked for as recordsOf does
private const(char)[][] datesOf(const(const(char)[])[] lines, scope bool delegate(const(char)[]) isDate)
{
    const(char)[][] dates;
    foreach (line; lines)
        foreach (i; 0 .. min(line.length, maxTimeAt))
        {
            if (i > 0 && (isDigit(line[i - 1]) || isLetter(line[i - 1])))
                continue;
            if (!isDate(line[i .. $]))
                continue;
            dates ~= line[i .. $];
            break;
        }
    return dates;
}

// The order of a date with its year: by the dates that are none in the other order
private void tellDateOrder(ref Records found)
{
    const dates = datesOf(found.lines, s => isTimeAt(s, TimeStyle.dmy) || isTimeAt(s, TimeStyle.yymd));
    size_t asDmy, asMdy;
    char sign;
    foreach (date; dates)
    {
        DateNumbers numbers;
        const dmy = isOfOrder(date, TimeStyle.dmy, numbers), mdy = isOfOrder(date, TimeStyle.mdy, numbers);
        asDmy += dmy && !mdy;
        asMdy += mdy && !dmy;
        sign = date[isDigit(date[1]) ? 2 : 1];
    }
    found.dateOrderUnknown = asDmy == 0 && asMdy == 0;
    found.style = asDmy > asMdy ? TimeStyle.dmy : asMdy > asDmy ? TimeStyle.mdy
        : sign == '/' ? TimeStyle.mdy : TimeStyle.dmy;

    // Two digits in front may be the year: the days change more often than the years
    bool[uint] years, days;
    size_t asYearFirst;
    foreach (date; dates)
    {
        DateNumbers numbers;
        if (!isOfOrder(date, TimeStyle.yymd, numbers))
            continue;
        ++asYearFirst;
        years[numbers.year] = true;
        days[numbers.day] = true;
    }
    if (!asYearFirst || asYearFirst < nearly(dates.length))
        return;
    if (days.length > years.length)
    {
        found.style = TimeStyle.yymd;
        found.dateOrderUnknown = false;
    }
    else if (days.length == 1 && years.length == 1 && found.style == TimeStyle.dmy && sign == '/')
    {
        // One day, 26/10/24: so write Spark and Hadoop, the day first is rare with a year of two digits
        found.style = TimeStyle.yymd;
        found.dateOrderUnknown = true;
    }
}

// The order of a date with no year: by the dates that are none in the other order, else the day is what changes
private void tellShortDateOrder(ref Records found)
{
    size_t asMd, asDm;
    bool[uint] firsts, lasts;
    foreach (date; datesOf(found.lines, s => isTimeAt(s, TimeStyle.md)))
    {
        DateNumbers numbers;
        const dm = isOfOrder(date, TimeStyle.dm, numbers), md = isOfOrder(date, TimeStyle.md, numbers);
        asMd += md && !dm;
        asDm += dm && !md;
        if (md)
        {
            firsts[numbers.month] = true;
            lasts[numbers.day] = true;
        }
    }
    found.dateOrderUnknown = asMd == asDm && firsts.length == lasts.length;
    found.style = asDm > asMd || (asDm == asMd && firsts.length > lasts.length) ? TimeStyle.dm : TimeStyle.md;
}

// ─── The Columns ────────────────────────────────────────────────────────────

// What is not read yet of the lines; a line that lacks what nearly all have is left out
private struct Rests
{
    const(char)[][] lines;
    size_t need; // the lines that are nearly all, of those at the start

    this(const(char)[][] all)
    {
        lines = all.dup;
        need = nearly(all.length);
    }

    bool mostHave(scope bool delegate(const(char)[]) has) const
    {
        return lines.count!(s => has(s)) >= need;
    }

    void keep(scope bool delegate(const(char)[]) has)
    {
        lines = lines.filter!(s => has(s)).array;
    }

    // Goes past what `length` gives of each line
    void skip(scope size_t delegate(const(char)[]) length)
    {
        foreach (ref s; lines)
            s = s[length(s) .. $];
    }

    // Goes past a column that ends at `end` (0: the line has none); false, nothing changed, if too few lines have it
    bool take(scope size_t delegate(const(char)[]) end)
    {
        if (!mostHave(s => end(s) > 0))
            return false;
        keep(s => end(s) > 0);
        skip(end);
        return true;
    }
}

// The text of the template as it grows
private struct Draft
{
    private string _text;
    private size_t _sureEnd; // the length of _text up to its last sure column
    size_t unsure; // the columns since then
    size_t textColumns; // of LineFields.maxFields

    // `columns` of text in the rules of `text`; something always parts it from the column before
    void add(string text, size_t columns = 0)
    {
        if (_text.length && _text[$ - 1] == '}')
            blank();
        _text ~= text;
        textColumns += columns;
    }

    // What parts two columns; `{sep:}` is all there is between them
    void part(string text)
    {
        _text ~= text;
    }

    void blank()
    {
        if (!_text.length || _text[$ - 1] != ' ')
            _text ~= " ";
    }

    // The last column added is one, and so are those before it
    void sure()
    {
        _sureEnd = _text.length;
        unsure = 0;
    }

    bool hasRoom(size_t columns) const
    {
        return textColumns + columns <= LineFields.maxFields;
    }

    // Whether `sign` is what parts the last column from the next
    bool endsWith(char sign) const
    {
        const text = trimmed(_text);
        return sign == '\t' ? _text.length > 1 && _text[$ - 2 .. $] == `\t` : text.length && text[$ - 1] == sign;
    }

    // Returns: the template up to the last sure column, "" if there is none
    string finished() const
    {
        if (_sureEnd == 0)
            return "";
        const sure = _text[0 .. _sureEnd];
        const parted = separatorAtStart(_text[_sureEnd .. $]);
        return sure ~ (parted.length || sure[$ - 1] != '}' ? parted : " ") ~ "{rest}";
    }
}

// How a column of the lines was found
private enum Found : ubyte
{
    no,
    unsure, // a word: maybe of the message
    oneBefore, // sure with one unsure word before it at most (a host): more are a message alike in all the lines
    sure, // with all before it
}

// Reads the columns of all the lines at once, one after another. A `try` method reads a column nearly
// every line has next, past it in every line, into the draft; Found.no: nothing changed
private struct Walk
{
    private Rests _rests;
    private Draft _draft;
    private TimeStyle _style;
    private bool _timed; // the lines have a time, read yet or not
    private bool _timeAhead, _levelAhead = true; // not read yet
    private size_t _table; // the columns parted by a hard sign

    private enum size_t maxUnsure = 4;
    private enum size_t maxColumnLength = 80;

    this(Records records)
    {
        _rests = Rests(records.lines);
        _style = records.style;
        _timed = _timeAhead = records.timed;
    }

    // Returns: the text of the template, "" if the lines have no columns
    string run()
    {
        readBlanks();
        while (_draft.unsure < maxUnsure)
        {
            const found = next();
            if (found == Found.no)
                break;
            if (found == Found.sure || (found == Found.oneBefore && _draft.unsure <= 1))
                _draft.sure();
            else
                ++_draft.unsure;
            readSeparator();
        }
        // The lines were told by their time: a template that didn't come to it is not theirs
        if (_timeAhead || (!_timed && _levelAhead && _table < 2))
            return "";
        return _draft.finished;
    }

    private Found next()
    {
        foreach (found; [&tryTime, &tryLevel, &tryBracket, &tryNumbered, &tryTable, &tryBeforeSign, &tryNumber, &tryWord])
            if (const how = found())
                return how;
        return Found.no;
    }

    // ── Columns ──

    private size_t timeEnd(const(char)[] s, TimeTail tail = TimeTail.any) const
    {
        long ns;
        TimeKind kind;
        auto left = s;
        return readTime(left, _style, tail, ns, kind) ? s.length - left.length : 0;
    }

    private static size_t levelEnd(const(char)[] s)
    {
        LogLevel level;
        auto left = s;
        return readLevel(left, level) ? s.length - left.length : 0;
    }

    private Found tryTime()
    {
        if (!_timeAhead || !_rests.mostHave(s => timeEnd(s) > 0))
            return Found.no;
        TimeTail tail;
        _draft.add(timeRule(_rests.lines, tail));
        _rests.take(s => timeEnd(s, tail));
        _timeAhead = false;
        return Found.sure;
    }

    // The rule of the time `lines` begin with: its kind and its `tail` those most of them have
    private string timeRule(const(const(char)[])[] lines, out TimeTail tail) const
    {
        import std.conv : to;

        size_t[TimeKind.max + 1] kinds;
        size_t timed, halfDays;
        foreach (s; lines)
        {
            long ns;
            TimeKind kind;
            const(char)[] left = s;
            if (!readTime(left, _style, TimeTail.any, ns, kind))
                continue;
            ++kinds[kind];
            ++timed;
            halfDays += timeEnd(s) != timeEnd(s, TimeTail(zone: true, year: true));
        }
        auto most = usualKind(_style);
        foreach (kind, n; kinds)
            if (kind != TimeKind.None && n > kinds[most]) // None: of years that are no time
                most = cast(TimeKind) kind;
        const halfDay = halfDays * 2 > timed, commaParts = commaPartsCells(lines);
        tail = TimeTail.of(_style, most, halfDay, commaParts);
        return "{time:" ~ _style.to!string ~ (most == usualKind(_style) ? "" : ":" ~ timeKindName(most))
            ~ (halfDay ? ":12h" : "") ~ (commaParts ? ":comma" : "") ~ "}";
    }

    // Whether the digits after "07:56:46," are the next cell of a table, not a fraction of the second: another comma
    // follows them in most lines, and they are not of the length of one (ms, us, ns) in nearly all
    private bool commaPartsCells(const(const(char)[])[] lines) const
    {
        enum TimeTail parted = { zone: true, halfDay: true, year: true, commaParts: true };
        size_t[10] byLength; // the lines by the digits of the cell, 9 and more together
        size_t cells;
        foreach (s; lines)
        {
            const end = timeEnd(s, parted);
            if (!end || end >= s.length || s[end] != ',')
                continue;
            size_t digits;
            while (end + 1 + digits < s.length && isDigit(s[end + 1 + digits]))
                ++digits;
            if (!digits || end + 1 + digits >= s.length || s[end + 1 + digits] != ',')
                continue;
            ++cells;
            ++byLength[min(digits, 9)];
        }
        const alike = nearly(cells);
        return cells * 2 > lines.length && byLength[3] < alike && byLength[6] < alike && byLength[9] < alike;
    }

    private Found tryLevel()
    {
        // One letter is a level in a log with a time (or in brackets, tryBracket): in a table it may mean anything
        const least = _timed ? 1 : 2;
        if (!_levelAhead || !_rests.take((s) { const n = levelEnd(s); return n >= least ? n : 0; }))
            return Found.no;
        _draft.add("{level}");
        _levelAhead = false;
        return Found.sure;
    }

    // name[123], name(123): a process and its number
    private Found tryNumbered()
    {
        static size_t endOf(const(char)[] s, char open, char close)
        {
            const token = s[0 .. wordLength(s)];
            for (size_t i = token.length; i-- > 1;)
                if (token[i] == open)
                {
                    const digits = numberEnd(token[i + 1 .. $]);
                    const at = i + 1 + digits;
                    return digits && at < token.length && token[at] == close ? at + 1 : 0;
                }
            return 0;
        }

        if (!_draft.hasRoom(2))
            return Found.no;
        foreach (pair; ["[]", "()"])
            if (_rests.take(s => endOf(s, pair[0], pair[1])))
            {
                _draft.add("{word}" ~ pair[0] ~ "{number:PID}" ~ pair[1], 2);
                return Found.sure;
            }
        return Found.no;
    }

    // A column in brackets: what is in them is a time, a level, a number, a word or any text
    private Found tryBracket()
    {
        foreach (pair; ["[]", "()", "<>"])
        {
            size_t endOf(const(char)[] s)
            {
                if (!s.length || s[0] != pair[0])
                    return 0;
                foreach (i, c; s[0 .. min(s.length, maxColumnLength)])
                    if (c == pair[1])
                        return pair == "<>" || endsBracket(s[i + 1 .. $]) ? i + 1 : 0;
                return 0;
            }

            if (!_rests.mostHave(s => endOf(s) > 0))
                continue;
            const(char)[][] inside;
            bool before, after; // spaces inside the brackets
            foreach (s; _rests.lines)
                if (const end = endOf(s))
                {
                    const all = s[1 .. end - 1];
                    before |= all.length && isBlank(all[0]);
                    after |= all.length && isBlank(all[$ - 1]);
                    inside ~= trimmed(all);
                }
            size_t columns;
            Found how = Found.sure;
            const rule = ruleOf(inside, columns, how);
            if (!rule.length || !_draft.hasRoom(columns))
                return Found.no;
            _rests.take(s => endOf(s));
            _draft.add(pair[0] ~ (before ? " " : "") ~ rule ~ (after ? " " : "") ~ pair[1], columns);
            return how;
        }
        return Found.no;
    }

    // "[a]/b" and "[a]b" are words that have a bracket; after <> anything goes ("<30>Oct 24")
    private static bool endsBracket(const(char)[] after)
    {
        return !after.length || !(isLetter(after[0]) || isDigit(after[0]) || after[0] == '/' || after[0] == '.');
    }

    // The rule of what the brackets of the lines hold; "" if they hold a time and more, which is no column
    private string ruleOf(const(char)[][] inside, out size_t columns, ref Found how)
    {
        bool whole(scope size_t delegate(const(char)[]) end)
        {
            return inside.count!(s => s.length && end(s) == s.length) >= _rests.need;
        }

        if (_timeAhead && whole(s => timeEnd(s)))
        {
            _timeAhead = false;
            TimeTail tail;
            return timeRule(inside, tail);
        }
        if (_timeAhead && inside.count!(s => timeEnd(s) > 0) >= _rests.need)
            return "";
        if (_levelAhead && whole(s => levelEnd(s)))
        {
            _levelAhead = false;
            return "{level}";
        }
        columns = 1;
        how = Found.oneBefore;
        return whole(s => numberEnd(s)) ? "{number}"
            : inside.canFind!(s => !s.length || wordLength(s) < s.length) ? "{text}" : "{word}";
    }

    // The next cell of a table: up to a hard sign, spaces in it too, empty too. Commas part cells only
    // after a comma: one alone is of a message
    private Found tryTable()
    {
        foreach (sign; "|\t;,")
        {
            static size_t signAt(const(char)[] s, char sign)
            {
                foreach (i, c; s[0 .. min(s.length, maxColumnLength)])
                    if (c == sign)
                        return i;
                return size_t.max;
            }

            const goesOn = _draft.endsWith(sign);
            if (!_draft.hasRoom(1) || (!goesOn && (sign == ',' || (sign == '\t' && !tabsPart)))
                || !_rests.mostHave(s => signAt(s, sign) != size_t.max))
                continue;
            _rests.keep(s => signAt(s, sign) != size_t.max);
            _rests.skip(s => signAt(s, sign));
            _draft.add("{text}", 1);
            ++_table;
            return Found.oneBefore;
        }
        return Found.no;
    }

    // Tabs part cells, not align columns: hardly any line has two in a row, or some do, about an empty
    // cell, and every line has as many tabs
    private bool tabsPart() const
    {
        size_t[size_t] counts; // the lines by their tabs
        size_t tabbed, doubled;
        foreach (s; _rests.lines)
        {
            size_t tabs;
            bool twice;
            foreach (i, c; s)
                if (c == '\t')
                {
                    ++tabs;
                    twice |= i > 0 && s[i - 1] == '\t';
                }
            if (tabs)
            {
                ++counts.require(tabs, 0);
                ++tabbed;
            }
            doubled += twice;
        }
        if (tabbed < _rests.need)
            return false;
        return tabbed - doubled >= _rests.need || (doubled * 2 < tabbed && counts.byValue.maxElement >= _rests.need);
    }

    // A word with a sign after it: "main: ", "main - "
    private Found tryBeforeSign()
    {
        static size_t endOf(const(char)[] s)
        {
            const n = wordLength(s);
            const signs = n && isEndSign(s[n - 1]);
            size_t cut = n;
            while (cut > 0 && isEndSign(s[cut - 1]))
                --cut;
            if (cut > maxColumnLength)
                return 0;
            return signs || signsAt(s[n .. $]).length ? cut : 0;
        }

        if (!_draft.hasRoom(1) || !_rests.take(s => endOf(s)))
            return Found.no;
        _draft.add("{word}", 1);
        return Found.oneBefore;
    }

    private static bool isEndSign(char c)
    {
        return isSoftSign(c) || c == ',' || c == ';' || c == '|';
    }

    private Found tryNumber()
    {
        static size_t endOf(const(char)[] s)
        {
            const n = numberEnd(s);
            return n == s.length || isBlank(s[n]) ? n : 0;
        }

        if (!_draft.hasRoom(1) || !_rests.take(s => endOf(s)))
            return Found.no;
        _draft.add("{number}", 1);
        return Found.oneBefore;
    }

    private Found tryWord()
    {
        if (!_draft.hasRoom(1) || !_rests.mostHave(s => wordLength(s) > 0))
            return Found.no;
        const how = wordsKeepPlace ? Found.sure : Found.unsure;
        _rests.take(s => wordLength(s));
        _draft.add("{word}", 1);
        return how;
    }

    // Whether the lines keep a place for their next word: what follows it starts at one place though the
    // words are not of one length. Enough of them must differ: one message in nearly all the lines keeps it too
    private bool wordsKeepPlace() const
    {
        size_t[size_t[2]] byShape; // the lines by the length of the word and the place after it
        size_t[size_t] byPlace;
        foreach (s; _rests.lines)
        {
            const n = wordLength(s);
            if (!n || n == s.length)
                continue;
            const place = n + blankRun(s[n .. $]);
            const size_t[2] shape = [n, place];
            ++byShape.require(shape, 0);
            ++byPlace.require(place, 0);
        }
        foreach (place, lines; byPlace)
        {
            if (lines < _rests.need)
                continue;
            size_t most; // the lines of the most common word there
            foreach (shape, n; byShape)
                if (shape[1] == place && n > most)
                    most = n;
            return (lines - most) * 10 >= _rests.lines.length && lines > most;
        }
        return false;
    }

    // ── Between the Columns ──

    private void readBlanks()
    {
        if (_rests.lines.canFind!(s => blankRun(s) > 0))
            _draft.blank();
        _rests.skip(s => blankRun(s));
    }

    // What follows a column: spaces, a sign nearly all lines share, or signs that differ from line to line
    private void readSeparator()
    {
        if (_rests.mostHave(s => s.beginsWith("\t")) && tabsPart)
        {
            _rests.keep(s => s.beginsWith("\t"));
            _rests.skip(s => 1);
            _draft.part(`\t`);
            return;
        }

        size_t[const(char)[]] seen;
        size_t signed;
        foreach (s; _rests.lines)
            if (const signs = signsAt(s))
            {
                ++seen.require(signs, 0);
                ++signed;
            }
        const(char)[] common;
        foreach (signs, n; seen)
            if (n >= _rests.need)
                common = signs;
        if (common !is null)
        {
            _rests.keep(s => signsAt(s) == common);
            readBlanks();
            _rests.skip(s => common.length);
            _draft.part(common == "\t" ? `\t` : common.idup);
            if (common != "\t")
                readBlanks();
        }
        else if (signed * 2 > _rests.lines.length && _rests.mostHave(s => blankRun(s) || signsAt(s).length))
        {
            _draft.part("{sep:" ~ signsOf(seen.keys) ~ "}");
            _rests.skip((s) { const n = blankRun(s) + signsAt(s).length; return n + blankRun(s[n .. $]); });
        }
        else
            readBlanks();
    }
}

// Every sign of `seen` once, in the order of their codes
private string signsOf(const(char)[][] seen)
{
    bool[128] has;
    foreach (signs; seen)
        foreach (c; signs)
            has[c] = c != '\t'; // a {sep} has tabs anyway
    string all;
    foreach (c, there; has)
        if (there)
            all ~= cast(char) c;
    return all;
}

// The separator at the start of a text of a template
private string separatorAtStart(string text)
{
    import std.string : indexOf;

    if (text.beginsWith("{sep:"))
        return text[0 .. text.indexOf('}') + 1];
    size_t n;
    while (n < text.length && text[n] != '{')
        ++n;
    // The brackets of the column left out go with it
    while (n > 0 && "[(<".canFind(text[n - 1]))
        --n;
    return text[0 .. n];
}

version (unittest)
{
    private void check(string want, string[] lines, string file = __FILE__, size_t line = __LINE__)
    {
        import core.exception : AssertError;
        import std.array : join;

        const got = guessTemplate(lines.join("\n") ~ "\n");
        if (got.text != want)
            throw new AssertError("wanted " ~ want ~ "\n   got " ~ got.text, file, line);
    }
}

@("guessTemplate: signs, a process and its number, a logger, a level")
unittest
{
    check("{time:ymd} - {word}({number:PID}) - {word} - {word} - {level} :: {rest}", [
        "2025-03-29 05:20:56,735 - Main(6125) - Dummy-1 - acme.svc.update - INFO :: Loading the list of parts",
        "2025-03-29 05:20:56,735 - Main(6125) - Dummy-1 - acme.svc.manifests - INFO :: Reading the parts at: x",
        "2025-03-29 05:20:57,001 - Worker(6126) - Dummy-22 - acme.svc - ERROR :: Can't open - gone",
        "2025-03-29 05:20:58,101 - Worker(6126) - Dummy-22 - acme.svc - DEBUG :: ok",
    ]);
}

@("guessTemplate: brackets, continued lines left out")
unittest
{
    check("[{time:ymd}] [{level}] {rest}", [
        "[2026-09-25 20:03:37.411] [info]  Update for the build 7.31.0",
        "[2026-09-25 20:03:37.412] [info]  [SelfRefresh] Up to date",
        "{", "  url: null,", "  frame: null", "}",
        "[2026-09-25 20:03:38.412] [error] Failed",
    ]);
}

@("guessTemplate: a sign that parts every field")
unittest
{
    check("{time:ymd}|{text}|{text}|{text}|{text}|{level}| {rest}", [
        "2023-01-01 13:50:13:487|MainServer|57014|0x10c40a7f0|Journal|Info| Journal is ready",
        "2023-01-01 13:50:13:526|MainServer|57014|0x10c40a7f0|ItemManager|Warning| Peer org.example",
        "2023-01-01 13:50:14:526|MainServer|57014||Item Manager|Error| Peer | org.example",
    ]);
}

@("guessTemplate: a separator that is not the same in every line")
unittest
{
    check("{time:clock} {level} {word}{sep:-:>}{rest}", [
        "12:00:01 INFO my-net - link up", "12:00:02 WARN disk: slow", "12:00:03 INFO my-net -> 10.0.0.1",
        "12:00:04 INFO cpu: hot", "12:00:05 ERROR disk - gone", "12:00:06 INFO gpu: ok",
    ]);
}

@("guessTemplate: fields before the time, columns told by their places")
unittest
{
    check("{word} {number} {time:ymd} {level} {word} {word} {rest}", [
        "3.1.0.20417 1519 2026-02-10 19:47:01.202 INFO  pool-thread-9 SessionStorageImpl        Saving the items",
        "3.1.0.20417 1519 2026-02-10 19:47:01.215 INFO  main          SettingsReader            build_number = 2",
        "3.1.0.20417 1519 2026-02-10 19:47:01.215 WARN  main          Kt                        no file at all",
    ]);
}

@("guessTemplate: the words of a message are no columns")
unittest
{
    check("{time:ymd} {rest}", ["2026-02-10 19:47:01 the app has started", "2026-02-10 19:47:02 loading files from disk",
        "2026-02-10 19:47:03 no more files", "2026-02-10 19:47:04 done"]);
    check("", ["the app has started", "loading files", "no more files", "done"]);
    check("", ["Dear all,", "", "it is late: 12:30:45 already", "the end"]);
    check("", []);
}

@("guessTemplate: words before a sign are of the message when there are more than one")
unittest
{
    check("{time:ymd} [{level}] {rest}", [
        "2026-12-18 19:00:00.001 [warning] Painter spent TOO MUCH TIME (227ms), starting",
        "2026-12-18 19:00:00.002 [warning] Painter spent TOO MUCH TIME (164ms), starting",
        "2026-12-18 19:00:00.003 [warning] Painter spent TOO MUCH TIME (3271ms), starting",
    ]);
    check("{time:month} {word} {word}: {rest}", ["Oct 24 07:56:46 host sudo: root", "Oct 24 07:56:47 host cron: go now",
        "Oct 24 07:56:48 host-2 kernel: up"], );
}

@("guessTemplate: one message in nearly all the lines is not a table")
unittest
{
    string[] lines;
    foreach (i; 0 .. 20)
        lines ~= "2026-12-18 19:00:00.001 [info] Painter spent a long time, starting";
    check("{time:ymd} [{level}] {rest}", lines ~ ["2026-12-18 19:00:00.001 [info] Another module has started now, good"]);
}

@("guessTemplate: no columns when the time the lines were told by is out of reach")
unittest
{
    check("", ["  message: 'a b', timestamp at 2026-11-01 10:00:00", "  message: 'a c', timestamp at 2026-11-01 10:00:01",
        "  message: 'a d', timestamp at 2026-11-01 10:00:02"]);
}

@("guessTemplate: a number in <> with nothing after it")
unittest
{
    check("<{number}>{time:month} {word} {word}[{number:PID}]: {rest}", ["<30>Nov 20 08:00:01 gate app[712]: up",
        "<30>Nov 20 08:00:02 unit app[712]: down now", "<4>Nov 20 08:00:03 gate net[7]: up"]);
}

@("guessTemplate: the day told from the month by any line, asked for when none tells")
unittest
{
    static TemplateGuess of(string date, string other)
    {
        return guessTemplate(date ~ " 10:00:00 a\n" ~ other ~ " 10:00:01 b\n" ~ date ~ " 10:00:02 c\n");
    }

    auto g = of("03/04/2025", "03/29/2025");
    assert(g.text == "{time:mdy} {rest}" && !g.dateOrderUnknown);
    g = of("03/04/2025", "29/04/2025");
    assert(g.text == "{time:dmy} {rest}" && !g.dateOrderUnknown);
    g = of("03/04/2025", "03/05/2025");
    assert(g.text == "{time:mdy} {rest}" && g.dateOrderUnknown);
    g = of("03.04.2025", "03.05.2025");
    assert(g.text == "{time:dmy} {rest}" && g.dateOrderUnknown);
}

@("guessTemplate: a year of two digits in front told by the days that change after it")
unittest
{
    static string of(string[] dates...)
    {
        string head;
        foreach (date; dates)
            head ~= date ~ " 10:00:00 a\n" ~ date ~ " 10:00:01 (b)\n";
        const text = guessTemplate(head).text;
        return text.length ? text[0 .. $ - " {rest}".length] : "";
    }

    assert(of("26/10/24", "26/10/25") == "{time:yymd}" && of("26-10-24", "26-10-25") == "{time:yymd}");
    assert(of("25/12/30", "25/12/31", "26/01/01") == "{time:yymd}", "over the New Year");
    assert(of("26/10/24", "27/10/24") == "{time:dmy}" && of("10/24/26", "10/25/26") == "{time:mdy}");
    assert(of("26/10/24", "26/10/24") == "{time:yymd}", "one day: as Spark and Hadoop write it");
    assert(of("26.10.24", "26.10.24") == "{time:dmy}" && of("05/03/26", "05/03/26") == "{time:mdy}");
}

@("guessTemplate: the day told from the month with no year: by a number that is no month, by the one that changes")
unittest
{
    static string of(string a, string b)
    {
        return guessTemplate(a ~ " 10:00:00 a\n" ~ b ~ " 10:00:01 (b)\n" ~ b ~ " 10:00:02 c\n").text;
    }

    assert(of("05/10", "13/10") == "{time:dm} {rest}" && of("10/05", "10/13") == "{time:md} {rest}");
    assert(of("05/10", "06/10") == "{time:dm} {rest}" && of("10-05", "10-06") == "{time:md} {rest}");
    assert(of("05/10", "05/10") == "{time:md} {rest}", "as most write it");
}

@("guessTemplate: a number after a comma is a cell of a table unless it is as long as a fraction in all the lines")
unittest
{
    check("{time:ymd:comma},{text},{level},{rest}", ["2026-10-24 07:56:46,370,INFO,up", "2026-10-24 07:56:47,1407,WARN,slow",
        "2026-10-24 07:56:48,370,INFO,on"]);
    check("{time:ymd},{level},{rest}", ["2026-10-24 07:56:46,370,INFO,up", "2026-10-24 07:56:47,407,WARN,slow",
        "2026-10-24 07:56:48,370,INFO,on"]);
    check("{time:ymd} {level} {rest}", ["2026-10-24 07:56:46,37 INFO up", "2026-10-24 07:56:47,407 WARN slow",
        "2026-10-24 07:56:48,370 INFO on"]);
}

@("guessTemplate: a line cut by the end of the head is left out, line breaks of Windows")
unittest
{
    const g = guessTemplate("10:00:00 [a] x\r\n10:00:01 [b] y\r\n10:00:02 [c] z\r\n10:00");
    assert(g.text == "{time:clock} [{word}] {rest}" && g.lines == 3 && g.matched == 3);
}

@("guessTemplate: lines that end with a field")
unittest
{
    check("{time:clock} {number} {rest}", ["10:00:00 5", "10:00:01 6", "10:00:02 7"]);
    check("{time:clock} {word}: {number} {rest}", ["10:00:00 a: 5", "10:00:01 b: 6", "10:00:02 c: 7"]);
}

@("guessTemplate: bytes that are no UTF-8, a letter whose code ends as a space's")
unittest
{
    check("{time:clock} [{word}] {rest}", ["10:00:00 [caf\xE9] x", "10:00:01 [caf\xE9] y", "10:00:02 [th\xE9] z"]);
    check("{time:clock} [{word}] {rest}", ["10:00:00 [\u0420\u0420] x", "10:00:01 [\u0420] y", "10:00:02 [\u0420a] z"]);
}

@("guessTemplate: records of long stack traces, their time at the start of a line")
unittest
{
    string[] lines;
    foreach (i; 0 .. 5)
    {
        lines ~= "2026-10-24 07:56:46 INFO started";
        foreach (_; 0 .. 40)
            lines ~= "    at frame of a stack";
    }
    check("{time:ymd} {level} {rest}", lines);
    // the same few times inside the lines are of a text
    string[] text;
    foreach (i; 0 .. 5)
    {
        text ~= "it was seen at 2026-10-24 07:56:46 again";
        foreach (_; 0 .. 40)
            text ~= "a line of a text";
    }
    check("", text);
}

@("guessTemplate: a comma and a space before the level")
unittest
{
    check("{time:ymd}, {level} {rest}", ["2026-10-24 07:56:46, Info                  ABC    TI: started",
        "2026-10-24 07:56:46, Error                 ABD    0001 x", "2026-10-24 07:56:47, Info                  ABC    go"]);
}

@("guessTemplate: tables parted by commas and by tabs, their empty cells")
unittest
{
    check("{time:ymd},{level},{text},{rest}", ["time,level,app,text", "2026-10-24 07:56:46,INFO,net,up",
        "2026-10-24 07:56:47,WARN,disk,slow", "2026-10-24 07:56:48,INFO,,none"]);
    check(`{time:ymd}\t{level}\t{text}\t{rest}`, ["2026-10-24 07:56:46\tINFO\tnet\tup", "2026-10-24 07:56:47\tWARN\tdisk\tslow",
        "2026-10-24 07:56:48\tINFO\t\tnone"]);
    check("{time:clock} {level} {rest}", ["07:56:46\t\tINFO\t\tnet up", "07:56:47\t\tWARN\t\tdisk slow", "07:56:48\t\tINFO\t\tnone"]);
}

@("guessTemplate: a message that nine lines of ten have, the others of any words")
unittest
{
    static immutable odd = ["2026-12-18 19:00:00.001 [warning] An odd one came here (1), too",
        "2026-12-18 19:00:00.001 [warning] Nothing was done at all (none), so"];
    string[] lines;
    // As few as are still nearly all
    foreach (i; 0 .. nearly(enoughLines))
        lines ~= "2026-12-18 19:00:00.001 [warning] Painter spent TOO MUCH TIME (227ms), starting";
    foreach (i; lines.length .. enoughLines)
        lines ~= odd[i % odd.length];
    check("{time:ymd} [{level}] {rest}", lines);
}

@("guessTemplate: a letter is a level only beside a time")
unittest
{
    check("{text}; {text}; {number} {rest}", ["0041; C; 0061", "0042; C; 0062", "0043; F; 0063", "0044; C; 0064"]);
    check("{word} [{level}] {rest}", ["net [I] on", "disk [E] off", "net [D] on"]);
    check("{time:clock} {level} {rest}", ["10:00:00 I on", "10:00:01 E off", "10:00:02 I on"]);
}

@("guessTemplate: the kind of the time most lines have")
unittest
{
    check("{time:ymd:absolute} {rest}", ["2026-10-24T07:56:46Z a", "2026-10-24T07:56:47+02:00 on", "2026-10-24T07:56:48 (c)"]);
    check("[{time:month:local}] {rest}", ["[Oct 24 07:56:46 2026] a", "[Oct 24 07:56:47 2026] on", "[Oct 24 07:56:48 2026] (c)"]);
}

@("guessTemplate: what follows the time in most lines is of it, in a few of the message")
unittest
{
    check("{time:mdy:12h} {rest}", ["10/24/2026 7:56:46 AM a", "10/24/2026 7:56:47 PM on", "10/24/2026 7:56:48 PM (c)"]);
    check("{time:clock} {rest}", ["07:56:46 PM: suspend", "07:56:47 usb wakes", "07:56:48 done"]);
    check("{time:month} {rest}", ["Oct 24 07:56:46 2048 bytes sent", "Oct 24 07:56:47 it is sent", "Oct 24 07:56:48 done"]);
    check("{time:ymd} {rest}", ["2026-10-24 07:56:46 +10.0 deg", "2026-10-24 07:56:47 -11.5 deg", "2026-10-24 07:56:48 +9.1 deg now"]);
}

@("guessTemplate: a mark of UTF-8, no more columns than a record has fields")
unittest
{
    import std.array : replicate;

    check("{time:clock} [{word}] {rest}", ["\xEF\xBB\xBF10:00:00 [a] x", "10:00:01 [b] y", "10:00:02 [c] z"]);
    const line = "10:00:00 " ~ "a|".replicate(LineFields.maxFields + 4) ~ "b";
    check("{time:clock} " ~ "{text}|".replicate(LineFields.maxFields) ~ "{rest}", [line, line, line]);
}

@("guessTemplate: whatever the bytes are, it answers, and with a template that splits the lines")
unittest
{
    import std.random : Random, uniform;

    enum bytes = " \t-:|;,[](){}<>\\=0129abIE.\"'\n/%\xE9";
    static immutable string[] starts = ["07:56:46", "", "[INFO]"];
    auto random = Random(7);
    foreach (_; 0 .. 5000)
    {
        char[] some(size_t most)
        {
            char[] all;
            foreach (i; 0 .. uniform(0, most, random))
                all ~= bytes[uniform(0, $, random)];
            return all;
        }

        const start = starts[uniform(0, $, random)] ~ some(14);
        char[] head;
        foreach (i; 0 .. uniform(3, 8, random))
            head ~= start ~ some(6) ~ '\n';
        const guess = guessTemplate(head);
        assert(!guess.text.length || guess.matched >= minLines, head);
    }
}
