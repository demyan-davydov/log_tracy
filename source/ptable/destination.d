//! Where the rows of a table are told to come to stand (`Destination`), and what is left of that when the rows change on the way: rows
//! gone from the top, rows replaced. Pure: the place in pixels is found by `RowViewport`, by the heights of the moment.
//! See docs/stories/painted-table.md.
module ptable.destination;

/// Where an item is to come to stand, said by what is to hold and not in pixels: the items on the way and at the place may set other
/// heights than were known when it was asked for, so the place is found again (`RowViewport.topFor`) when the window comes to it
struct Destination
{
    enum Kind : ubyte
    {
        none, /// nowhere: the window stays where it is
        top, /// the top of the item `at` pixels from the top of the window
        fromAbove, /// shown as one that was above the window, `at` pixels left over it (`RowViewport.revealPlan`)
        fromBelow, /// shown as one that was below it, `at` pixels left under it
        end, /// the end of the list in view, whatever item is the last then
    }

    Kind kind;
    size_t row; /// the item; of `end` it says nothing, the item is the last one of the moment (`RowViewport.rowOf`)
    double at = 0;

    /// The end of the list
    static Destination atEnd() pure nothrow @nogc @safe
    {
        return Destination(Kind.end);
    }

    /// Whether it is some place
    bool known() const pure nothrow @nogc @safe
    {
        return kind != Kind.none;
    }

    /// The items before `gone` went from the top of the list: the item is `gone` lower, or the place is gone with it
    void dropHead(size_t gone) pure nothrow @nogc @safe
    {
        if (kind == Kind.end)
            return;
        if (row >= gone)
            row -= gone;
        else
            this = Destination.init;
    }

    /// The items from `first` on are other ones: the place of one of them is no place any more
    void replacedFrom(size_t first) pure nothrow @nogc @safe
    {
        if (kind != Kind.end && row >= first)
            this = Destination.init;
    }
}

@("Destination: rows gone from the top move its row with them, a row gone or replaced leaves nowhere to go, the end stays the end")
unittest
{
    auto to = Destination(Destination.Kind.top, 500, 8);
    to.dropHead(100);
    assert(to == Destination(Destination.Kind.top, 400, 8));
    to.replacedFrom(401);
    assert(to.row == 400, "the rows after it");
    auto gone = to;
    gone.dropHead(401);
    assert(!gone.known);
    to.replacedFrom(400);
    assert(!to.known);
    auto end = Destination.atEnd;
    end.dropHead(7);
    end.replacedFrom(0);
    assert(end == Destination.atEnd && end.known);
}
