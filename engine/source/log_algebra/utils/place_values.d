//! The values of the places of a template (utils/text_template), summed up over the texts of a
//! message (topMessages): of each place the first values met, their counts, the least and the most
//! of a place of numbers; and the template of the first text cut at its places, so that the
//! message is written with its values put back (filled) and the places of many values told apart
//! (varying). Blocks of texts sum up apart and merge in order (MessagePlaces.add of another): the
//! answer is the one of the texts added one by one.
module log_algebra.utils.place_values;

//! What a place of a template took: up to `kept` distinct values, the first met, with their
//! counts; past them only that there were more (`more`), counted no more. Two values are the same
//! when a 64-bit hash of each whole is; a value is kept cut at `shownUnits`. The least and the most
//! are of every value, while each is a whole number of digits alone (`numeric`)
struct PlaceSummary
{
    enum kept = 8; //!< distinct values kept
    enum shownUnits = 40; //!< units of a value kept
    enum maxDigits = 18; //!< digits of a value read as a number: more than a long holds are text

    //! A distinct value: cut at shownUnits, how many times met, the hash of it whole, whether it was cut
    struct Value
    {
        wstring text;
        size_t count;
        ulong hash;
        bool cut;
    }

    Value[] values; //!< the first `kept` distinct values, in the order met; their counts exact while `more` is false
    bool more; //!< a value not among `values` met
    size_t met; //!< values met in all
    bool numeric = true; //!< every value met was digits alone (at most maxDigits of them)
    long least, most; //!< of the values met, if `numeric` and `met` > 0

    //! @brief Counts the value `value` met
    void add(scope const(wchar)[] value) pure nothrow @safe
    {
        ++met;
        addNumber(value);
        if (more) // shown as `#` and by the least and the most alone: no need to tell it from the others
            return;
        const hash = hashOf(value);
        foreach (ref known; values)
            if (known.hash == hash)
            {
                ++known.count;
                return;
            }
        if (values.length == kept)
        {
            more = true;
            return;
        }
        roomForAll();
        values ~= Value(value[0 .. keptLength(value)].idup, 1, hash, value.length > shownUnits);
    }

    //! @brief Adds what `later` met, of the texts after those of this one
    void add(ref const PlaceSummary later) pure nothrow @safe
    {
        if (later.met == 0)
            return;
        const hadValues = met > 0;
        numeric = numeric && later.numeric;
        if (numeric)
        {
            least = hadValues && least < later.least ? least : later.least;
            most = hadValues && most > later.most ? most : later.most;
        }
        met += later.met;
        more = more || later.more;
        if (more)
            return;
        foreach (ref value; later.values)
        {
            bool found;
            foreach (ref known; values)
                if (known.hash == value.hash)
                {
                    known.count += value.count;
                    found = true;
                    break;
                }
            if (found)
                continue;
            if (values.length == kept)
            {
                more = true;
                return;
            }
            roomForAll();
            values ~= value;
        }
    }

    //! @returns the bytes it holds
    size_t memoryBytes() const pure nothrow @nogc @safe
    {
        size_t bytes = values.length * Value.sizeof;
        foreach (ref value; values)
            bytes += value.text.length * wchar.sizeof;
        return bytes;
    }

    //! @returns the place as `filled` writes it: its value if one, `{a|b}` if up to `kept`, `#` past them; a value
    //!   kept cut ends with `…`
    wstring shown() const pure nothrow @safe
    {
        if (more || values.length == 0)
            return "#";
        if (values.length == 1)
            return shownOf(values[0]);
        wstring text = "{";
        foreach (i, ref value; values)
            text ~= (i ? "|"w : ""w) ~ shownOf(value);
        return text ~ "}";
    }

    // A value as shown: `…` after one kept cut
    private static wstring shownOf(ref const Value value) pure nothrow @safe
    {
        return value.cut ? value.text ~ "…"w : value.text;
    }

    //! @returns the units of `value` it keeps: those of its start, at most shownUnits
    static size_t keptLength(scope const(wchar)[] value) pure nothrow @nogc @safe
    {
        return value.length < shownUnits ? value.length : shownUnits;
    }

    // add of the first value of an empty summary, with no allocation of its own: `keptText` is `value` cut at
    // keptLength, in a buffer of the caller; `slot` the one Value it is kept in, a slice of an array of the caller
    // (any slice: a later value moves them all to an array of their own, roomForAll)
    private void first(scope const(wchar)[] value, wstring keptText, Value[] slot) pure nothrow @safe
    {
        assert(met == 0 && slot.length == 1 && keptText.length == keptLength(value));
        ++met;
        addNumber(value);
        slot[0] = Value(keptText, 1, hashOf(value), value.length > shownUnits);
        values = slot;
    }

    // Before a second value: room for all `kept` at once, one allocation instead of one at each growth
    private void roomForAll() pure nothrow @safe
    {
        if (values.length == 1)
            values.reserve(kept);
    }

    // A value read as a number for the least and the most, while every value is one
    private void addNumber(scope const(wchar)[] value) pure nothrow @safe
    {
        if (!numeric)
            return;
        if (value.length == 0 || value.length > maxDigits)
        {
            numeric = false;
            return;
        }
        long n = 0;
        foreach (unit; value)
        {
            if (unit < '0' || unit > '9')
            {
                numeric = false;
                return;
            }
            n = n * 10 + (unit - '0');
        }
        least = met == 1 || n < least ? n : least;
        most = met == 1 || n > most ? n : most;
    }

    private static ulong hashOf(scope const(wchar)[] value) pure nothrow @trusted
    {
        import utils.hash64 : hashBytes = hashOf;

        return hashBytes(cast(const(ubyte)[]) value);
    }
}

//! The places of the template of the texts of a message, summed up: the template of its first text
//! cut at its places (`pieces`, one more than the places summed up), what each place took. A text
//! with another count of places than the first (another template of the same key: a `#` of its own
//! text) is left out (`otherShape`); places past `maxPlaces` are not summed up, the last piece
//! holds them as `#`. Each count of places is summed up apart, so that blocks merge as the texts one
//! by one: texts of one template have 0 to K places, K the `#` of the template, so at most K + 1
//! shapes, each a template and its first values. A text of the first's count
//! with a `#` of its own at another place still adds its values by their order (`a # b 5`, `a 7 b #`:
//! `a # b {5|7}`)
struct MessagePlaces
{
    enum maxPlaces = 64; //!< places summed up at most

    // The texts of one count of places: the template of the first of them cut, the summaries
    private static struct Shape
    {
        wstring[] pieces;
        PlaceSummary[] places;
        size_t placeCount;
        size_t texts;
    }

    private Shape[] _shapes; // in the order their first texts came: the first is the answer

    //! @returns the template of the first text between its places; none before a text
    const(wstring)[] pieces() const pure nothrow @nogc @safe
    {
        return _shapes.length ? _shapes[0].pieces : null;
    }

    //! @returns of each place summed up, what it took
    const(PlaceSummary)[] places() const pure nothrow @nogc @safe
    {
        return _shapes.length ? _shapes[0].places : null;
    }

    //! @returns the places of the first text, all of them
    size_t placeCount() const pure nothrow @nogc @safe
    {
        return _shapes.length ? _shapes[0].placeCount : 0;
    }

    //! @returns the texts summed up: of the count of places of the first
    size_t records() const pure nothrow @nogc @safe
    {
        return _shapes.length ? _shapes[0].texts : 0;
    }

    //! @returns whether no text was added
    bool empty() const pure nothrow @nogc @safe
    {
        return _shapes.length == 0;
    }

    //! @returns the texts left out: of another count of places
    size_t otherShape() const pure nothrow @nogc @safe
    {
        size_t texts;
        foreach (ref shape; _shapes[_shapes.length ? 1 : 0 .. $])
            texts += shape.texts;
        return texts;
    }

    //! @brief Sums up the places of `text` (its template by utils/text_template). The texts of one MessagePlaces are
    //!   of one template (of one key): each count of places, 0 to the `#` of the template, keeps a shape (its
    //!   template and first values); texts of many templates would keep a shape for each count
    void add(scope const(wchar)[] text) pure nothrow @safe
    {
        import utils.text_template : templateUnits;

        size_t[2][maxPlaces] slices = void;
        size_t count;
        templateUnits!((wchar) {}, (size_t start, size_t end) {
            if (count < maxPlaces)
                slices[count] = [start, end];
            ++count;
        })(text);
        foreach (ref shape; _shapes)
            if (shape.placeCount == count)
            {
                ++shape.texts;
                foreach (k, ref place; shape.places)
                    place.add(text[slices[k][0] .. slices[k][1]]);
                return;
            }
        _shapes ~= shapeOf(text, count, slices);
    }

    //! @brief Adds what `later` summed up, of the texts after those of this one
    void add(ref const MessagePlaces later) pure nothrow @safe
    {
        foreach (ref shape; later._shapes)
        {
            bool found;
            foreach (ref mine; _shapes)
                if (mine.placeCount == shape.placeCount)
                {
                    foreach (k, ref place; mine.places)
                        place.add(shape.places[k]);
                    mine.texts += shape.texts;
                    found = true;
                    break;
                }
            if (found)
                continue;
            auto copy = Shape(shape.pieces.dup, new PlaceSummary[shape.places.length], shape.placeCount, shape.texts);
            foreach (k, ref place; copy.places)
                place.add(shape.places[k]);
            _shapes ~= copy;
        }
    }

    //! @returns the template with the values put back: a place of one value its value, of up to
    //!   PlaceSummary.kept `{a|b}`, of more `#`; "" before a text
    string filled() const pure nothrow @safe
    {
        import utils.utf : utf8Of;

        if (_shapes.length == 0)
            return "";
        wstring text = pieces[0];
        foreach (k, ref place; places)
            text ~= place.shown ~ pieces[k + 1];
        return utf8Of(text); // a lone surrogate U+FFFD, as in the cell of the template (log_algebra/cells)
    }

    //! @returns the places of more than PlaceSummary.kept values, by their number from 1 among all
    //!   the places, with the least and the most of a place of numbers (`#2: >8 values, 3..42000`), and
    //!   the places not summed up and the texts left out, joined by "; "; "" if none
    string varying() const pure @safe
    {
        import std.format : format;

        string[] parts;
        foreach (k, ref place; places)
            if (place.more)
                parts ~= place.numeric ? format!"#%s: >%s values, %s..%s"(k + 1, PlaceSummary.kept, place.least,
                    place.most) : format!"#%s: >%s values"(k + 1, PlaceSummary.kept);
        if (placeCount > maxPlaces)
            parts ~= format!"places past #%s not summed up"(maxPlaces);
        if (const left = otherShape)
            parts ~= format!"%s records of another count of places left out"(left);
        string text;
        foreach (i, part; parts)
            text ~= (i ? "; " : "") ~ part;
        return text;
    }

    //! @returns the bytes it holds
    size_t memoryBytes() const pure nothrow @nogc @safe
    {
        size_t bytes = _shapes.length * Shape.sizeof;
        foreach (ref shape; _shapes)
        {
            bytes += shape.pieces.length * wstring.sizeof + shape.places.length * PlaceSummary.sizeof;
            foreach (piece; shape.pieces)
                bytes += piece.length * wchar.sizeof;
            foreach (ref place; shape.places)
                bytes += place.memoryBytes;
        }
        return bytes;
    }

    // The shape of a text met first, of `count` places (its values the first `slices`): its template cut at its
    // places, and its values
    private static Shape shapeOf(scope const(wchar)[] text, size_t count, ref const size_t[2][maxPlaces] slices)
        pure nothrow @safe
    {
        import utils.text_template : templateUnits;

        // A few allocations a shape, not a few a place (blocks make many shapes, from every thread): one buffer for
        // the template (never longer than the text) and the first value of each place kept, pieces and values its
        // slices; a piece held holds the values too
        const summed = count < maxPlaces ? count : maxPlaces;
        size_t valueUnits;
        foreach (k; 0 .. summed)
            valueUnits += PlaceSummary.keptLength(text[slices[k][0] .. slices[k][1]]);
        auto units = new wchar[text.length + valueUnits];
        size_t length, cut;
        size_t[maxPlaces] cuts = void; // where the `#` of each place summed up is in the template
        templateUnits!((wchar unit) { units[length++] = unit; }, (size_t start, size_t end) {
            if (cut < maxPlaces)
                cuts[cut] = length;
            ++cut; // past maxPlaces, its `#` stays in the last piece
        })(text);
        size_t at = text.length;
        foreach (k; 0 .. summed)
        {
            const value = text[slices[k][0] .. slices[k][1]];
            const kept = PlaceSummary.keptLength(value);
            units[at .. at + kept] = value[0 .. kept];
            at += kept;
        }
        const all = frozen(units);
        Shape shape;
        shape.pieces = new wstring[summed + 1];
        shape.places = new PlaceSummary[summed];
        auto firsts = new PlaceSummary.Value[summed];
        size_t from = 0;
        at = text.length;
        foreach (k; 0 .. summed)
        {
            shape.pieces[k] = all[from .. cuts[k]];
            from = cuts[k] + 1; // past its `#`
            const value = text[slices[k][0] .. slices[k][1]];
            const kept = PlaceSummary.keptLength(value);
            shape.places[k].first(value, all[at .. at + kept], firsts[k .. k + 1]);
            at += kept;
        }
        shape.pieces[summed] = all[from .. length];
        shape.placeCount = count;
        shape.texts = 1;
        return shape;
    }

    // `units` as immutable: written all, never again, no other reference to them
    private static wstring frozen(wchar[] units) pure nothrow @nogc @trusted
    {
        return cast(wstring) units;
    }
}

@("PlaceSummary: the first values with their counts, more past kept, the least and the most of numbers")
unittest
{
    PlaceSummary place;
    foreach (value; ["7"w, "3", "7", "12"])
        place.add(value);
    assert(textsOf(place) == ["7"w, "3", "12"] && countsOf(place) == [2, 1, 1] && !place.more && place.met == 4);
    assert(place.numeric && place.least == 3 && place.most == 12);
    assert(place.shown == "{7|3|12}");

    PlaceSummary many;
    foreach (n; 0 .. 20)
        many.add([cast(wchar)('a' + n)]);
    assert(many.more && many.values.length == PlaceSummary.kept && !many.numeric && many.shown == "#");
    assert(many.met == 20, "every value met counted, past kept too");

    PlaceSummary one;
    one.add("if1"w);
    one.add("if1"w);
    assert(one.shown == "if1" && countsOf(one) == [2]);
}

@("PlaceSummary: a value cut when kept, told apart whole; a number too long is text")
unittest
{
    PlaceSummary place;
    const long1 = "x"w ~ "a"w.replicateOf(50);
    const long2 = "x"w ~ "a"w.replicateOf(49) ~ "b";
    place.add(long1);
    place.add(long2);
    assert(place.values.length == 2 && place.values[0].text.length == PlaceSummary.shownUnits);
    PlaceSummary digits;
    digits.add("1"w.replicateOf(PlaceSummary.maxDigits));
    assert(digits.numeric);
    digits.add("1"w.replicateOf(PlaceSummary.maxDigits + 1));
    assert(!digits.numeric, "a digit past maxDigits: not read as a number");
}

@("PlaceSummary: blocks merged in order as one")
unittest
{
    PlaceSummary a, b, whole;
    foreach (value; ["5"w, "9"])
    {
        a.add(value);
        whole.add(value);
    }
    foreach (value; ["9"w, "2", "5"])
    {
        b.add(value);
        whole.add(value);
    }
    a.add(b);
    assert(a.values == whole.values && a.met == whole.met);
    assert(a.least == 2 && a.most == 9);
    PlaceSummary empty;
    empty.add(a);
    assert(empty.values == a.values && empty.least == 2 && empty.most == 9, "merged into an empty one");
}

@("MessagePlaces: the template filled with the values of its places, those of many values varying")
unittest
{
    import std.conv : to;
    import std.format : format;

    MessagePlaces m;
    static assert(PlaceSummary.kept < 12);
    foreach (n; 0 .. 12)
    {
        m.add(("Trylock:264 retry " ~ (n % 2 ? "5" : "0") ~ " id=" ~ (100 + n).to!string ~ " ok").to!wstring);
    }
    assert(m.records == 12 && m.placeCount == 3);
    assert(m.filled == "Trylock:264 retry {0|5} id=# ok", m.filled);
    assert(m.varying == format!"#3: >%s values, 100..111"(PlaceSummary.kept), m.varying);
}

@("MessagePlaces: a literal # kept, a text of another count of places left out")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    MessagePlaces m;
    m.add("color #ABCDEF on #1"w);
    m.add("color #ABCDEF on #2"w);
    assert(m.filled == "color #ABCDEF on #{1|2}", m.filled);
    m.add("color # on #3"w);
    m.add("color # on #4"w);
    m.add("color # on #5"w);
    assert(m.otherShape == 3 && m.records == 2);
    assert(m.varying.canFind("3") && m.varying.canFind("left out"), "how many records are left out: " ~ m.varying);
}

@("MessagePlaces: no place, places past maxPlaces left in the last piece")
unittest
{
    MessagePlaces none;
    none.add("plain text"w);
    assert(none.filled == "plain text" && none.varying == "");
    assert(none.placeCount == 0 && none.records == 1 && none.places.length == 0);

    import std.array : join, replicate;
    import std.conv : to;
    import std.range : iota;
    import std.algorithm : map;
    import std.algorithm.searching : canFind;

    enum past = 6, count = MessagePlaces.maxPlaces + past;
    const text = iota(count).map!(n => n.to!string).join(" ");
    MessagePlaces wide;
    wide.add(text.to!wstring);
    assert(wide.places.length == MessagePlaces.maxPlaces && wide.placeCount == count);
    const summed = iota(MessagePlaces.maxPlaces).map!(n => n.to!string).join(" ");
    assert(wide.filled == summed ~ " #".replicate(past), wide.filled);
    assert(wide.varying.canFind("#" ~ MessagePlaces.maxPlaces.to!string), "the last place summed up: " ~ wide.varying);
}

@("MessagePlaces: blocks merged in order as one, a text of another shape left out alone, whatever its block")
unittest
{
    MessagePlaces first, odd;
    first.add("n 3"w);
    foreach (text; ["n 1 2"w, "n 1", "n 2"]) // the block starts with a text of another shape
        odd.add(text);
    first.add(odd);
    assert(first.filled == "n {3|1|2}" && first.records == 3 && first.otherShape == 1, first.varying);
}

@("MessagePlaces.filled: a lone surrogate of a text is U+FFFD, the text never refused")
unittest
{
    auto text = "x? 7"w.dup;
    text[1] = 0xD800; // a high surrogate alone: a text cut
    MessagePlaces m;
    m.add(text);
    assert(m.filled == "x\uFFFD 7", m.filled);
}

@("MessagePlaces.filled: a value kept cut ends with …, so it is not read for the whole")
unittest
{
    import std.array : replicate;
    import std.conv : to;

    const long_ = "0x" ~ "f".replicate(50);
    MessagePlaces m;
    m.add(("v " ~ long_).to!wstring);
    assert(m.filled == "v " ~ long_[0 .. PlaceSummary.shownUnits] ~ "…", m.filled);
    MessagePlaces two;
    two.add(("v " ~ long_ ~ "1 a").to!wstring);
    two.add(("v " ~ long_ ~ "2 a").to!wstring);
    const cut = long_[0 .. PlaceSummary.shownUnits] ~ "…";
    assert(two.filled == "v {" ~ cut ~ "|" ~ cut ~ "} a", two.filled);
    MessagePlaces whole;
    whole.add(("v " ~ long_[0 .. PlaceSummary.shownUnits]).to!wstring);
    assert(whole.filled == "v " ~ long_[0 .. PlaceSummary.shownUnits], "a value as long as kept is whole");
}

@("MessagePlaces: a block of many shapes before the first text's counts that text all the same")
unittest
{
    MessagePlaces first, block, whole;
    first.add("n 3"w);
    whole.add("n 3"w);
    foreach (text; ["n 1 2"w, "n 1 2 3", "n 1 2 3 4", "n 1 2 3 4 5", "n 1 2 3 4 5 6", "n 7"])
    {
        block.add(text);
        whole.add(text);
    }
    first.add(block);
    assert(first.filled == "n {3|7}" && first.records == 2 && first.otherShape == 5, first.varying);
    assert(whole.filled == first.filled && whole.records == first.records && whole.otherShape == first.otherShape);
}

@("MessagePlaces: blocks merged in order as one; a block of texts of another shape left out")
unittest
{
    MessagePlaces a, b, c;
    a.add("n 1"w);
    b.add("n 2"w);
    b.add("n 1"w);
    c.add("n 1 2"w);
    MessagePlaces all;
    all.add(a);
    all.add(b);
    all.add(c);
    assert(all.filled == "n {1|2}" && all.records == 3 && all.otherShape == 1);
}

version (unittest)
{
    private wstring[] textsOf(ref const PlaceSummary place)
    {
        wstring[] texts;
        foreach (ref value; place.values)
            texts ~= value.text;
        return texts;
    }

    private size_t[] countsOf(ref const PlaceSummary place)
    {
        size_t[] counts;
        foreach (ref value; place.values)
            counts ~= value.count;
        return counts;
    }

    private wstring replicateOf(wstring unit, size_t n)
    {
        wstring text;
        foreach (_; 0 .. n)
            text ~= unit;
        return text;
    }
}
