//! Whether a table follows the end of its rows as they grow, as a terminal does: the decision, free of the table. Following is turned on only
//! by a command (the user asked for it: the badge of the scroll bar); while it is on the table puts the end in view again at every pass, and a
//! move up by anything but the table's own following (the wheel, a bar, the keys, a jump) that leaves the end out of view turns it off, as a
//! new list does (`EndFollow`); whether there was one is known from where the table last put its rows (`Whereabouts`). Where the rows stand never turns it on. See docs/stories/painted-table.md and rule 30 of .ai/rules/ux.md.
module ptable.endfollow;

import ptable.rowlayout : ViewState;

/// What the table is to do after a pass of the follow
enum EndStep
{
    none, /// nothing
    stick, /// the end is out of view while following: scroll to it
    changed, /// the mode changed (it is `following` now)
}

struct EndFollow
{
    bool following; /// set by the command, cleared by `step`

    /// One pass. `foreignMove`: somebody moved the rows up since the table last put them (`Whereabouts.movedUp`); `atEnd`: the last row is in
    /// view, whole, at the end; `newList`: the rows are other ones now
    EndStep step(bool foreignMove, bool atEnd, bool newList)
    {
        if (!following)
            return EndStep.none;
        if (newList || (foreignMove && !atEnd))
        {
            following = false;
            return EndStep.changed;
        }
        return atEnd ? EndStep.none : EndStep.stick;
    }
}

/// Where the table last put its rows by itself, and whether somebody (the wheel, a bar, the keys, a jump) moved them up from there since. The
/// moves are told, not guessed from the rows standing elsewhere: a narrower window, or wider columns, move the first row on the screen too, and
/// that is nobody's wish to leave the end; nor is a move down, though the rows grew under it meanwhile
struct Whereabouts
{
    private ViewState _put;
    private bool _moved; // a move was asked for since
    private bool _up; // it was up, by the numbers the rows had before some went from the top

    /// The table put the rows at `state` by itself: what moved them before is over
    void put(ViewState state)
    {
        this = Whereabouts(state);
    }

    /// Notes that somebody else than the table moves the rows: everyone who does calls it, a move not noted leaves following on
    void noteMove()
    {
        _moved = true;
    }

    /// Whether the rows, at `now`, were moved up from where the table put them
    bool movedUp(ViewState now) const
    {
        return _up || _moved && (now.first < _put.first || now.first == _put.first && now.offset < _put.offset);
    }

    /// One row came at `index`, and the table kept the rows it showed: `before` is where they stood by the old numbers, `after` by the new ones
    void rowCame(size_t index, ViewState before, ViewState after)
    {
        const up = movedUp(before);
        if (_put == before)
            _put = after;
        else if (_put.first >= index)
            ++_put.first;
        _up = up;
    }

    /// The row `index` left: as `rowCame`
    void rowLeft(size_t index, ViewState before, ViewState after)
    {
        const up = movedUp(before);
        if (_put == before)
            _put = after;
        else if (_put.first > index)
            --_put.first;
        _up = up;
    }

    /// The rows before `gone` went from the top: `before` is where the rows stood by the old numbers, `after` by the new ones
    void dropHead(size_t gone, ViewState before, ViewState after)
    {
        const up = movedUp(before);
        if (_put == before)
            _put = after;
        else
            _put = _put.first >= gone ? ViewState(_put.first - gone, _put.offset) : ViewState(0, 0);
        _up = up;
    }
}

@("Whereabouts: a move up is one asked for that brought the rows above where the table put them; rows moved by nobody and a move down are not")
unittest
{
    Whereabouts rows;
    rows.put(ViewState(20, 5));
    assert(!rows.movedUp(ViewState(18, 0)), "a wider window: nobody asked");
    rows.noteMove();
    assert(!rows.movedUp(ViewState(20, 5)) && !rows.movedUp(ViewState(22, 0)), "the wheel at the end, or down");
    assert(rows.movedUp(ViewState(20, 4)) && rows.movedUp(ViewState(18, 9)));
    rows.put(ViewState(18, 9));
    assert(!rows.movedUp(ViewState(17, 0)), "put again: what was before is over");
}

@("Whereabouts.dropHead: a move up made before rows went from the top is one after it; with none, the rows that went are no move")
unittest
{
    Whereabouts rows;
    rows.put(ViewState(20, 5));
    rows.dropHead(15, ViewState(20, 5), ViewState(5, 5));
    rows.noteMove();
    assert(!rows.movedUp(ViewState(5, 5)) && rows.movedUp(ViewState(4, 5)), "by the new numbers");
    rows.put(ViewState(20, 5));
    rows.noteMove();
    rows.dropHead(15, ViewState(10, 0), ViewState(0, 0));
    assert(rows.movedUp(ViewState(0, 0)), "up, though the rows it went to are gone");
}

@("Whereabouts.rowCame, rowLeft: a row that came or left above is no move; a move up made before it is one after it")
unittest
{
    Whereabouts rows;
    rows.put(ViewState(20, 5));
    rows.rowLeft(3, ViewState(20, 5), ViewState(19, 5));
    rows.noteMove();
    assert(!rows.movedUp(ViewState(19, 5)) && rows.movedUp(ViewState(18, 5)), "by the new numbers");
    rows.put(ViewState(20, 5));
    rows.noteMove();
    rows.rowCame(3, ViewState(10, 0), ViewState(11, 0));
    assert(rows.movedUp(ViewState(11, 0)));
}

@("EndFollow: following comes only by the command: a move of another's to the end or a short new list does not turn it on")
unittest
{
    EndFollow follow;
    assert(follow.step(true, true, false) == EndStep.none && !follow.following, "the wheel down to the end");
    assert(follow.step(false, true, true) == EndStep.none && !follow.following, "a new list that fits the window (a file being loaded)");
    follow.following = true; // the command
    assert(follow.step(false, true, false) == EndStep.none && follow.following, "at the end: nothing to do");
}

@("EndFollow: while following, a growth sticks to the end, a move of another's at the end keeps it, one away from the end turns it off")
unittest
{
    EndFollow follow;
    follow.following = true;
    assert(follow.step(false, false, false) == EndStep.stick && follow.following, "the list grew: the end is out of view");
    assert(follow.step(true, true, false) == EndStep.none && follow.following, "the wheel down at the end");
    assert(follow.step(true, false, false) == EndStep.changed && !follow.following, "up from the end");
    assert(follow.step(false, false, false) == EndStep.none && !follow.following, "not following: the rows stay");
}

@("EndFollow: a new list turns following off")
unittest
{
    EndFollow follow;
    follow.following = true;
    assert(follow.step(false, true, true) == EndStep.changed && !follow.following);
    assert(follow.step(false, true, true) == EndStep.none, "off already: told of nothing");
}
