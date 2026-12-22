//! The records of an app beside a change (changes): the last ones it wrote up to the change and the first ones after
//! it, gathered in one walk over the records of the set. What a row of changes counts, these show: a model given the
//! count alone took a real change for chance and read no record of it (docs/experiments/2026-12-22-no-log-tracy.md).
module log_algebra.changes_beside;

//! The numbers of the records of an app beside a change, in their order
struct Beside
{
    uint[] before; //!< up to the change: a message stopped ends them, one started is not among them
    uint[] after; //!< from it on
}

package:

//! How many records are shown before a change and after it: enough to see a request answered, then one that isn't
enum size_t recordsBefore = 3, recordsAfter = 4;

//! Gathers the records beside the changes watched: watch each, then seen of every record of the set in its order
struct BesideWalk
{
    //! @brief Watches a change of the app `program`: its records below `end` are before it, the others after; what is
    //! gathered is written to `into`
    void watch(size_t program, uint end, Beside* into) pure nothrow
    {
        _watched[program] ~= Watched(end, into);
    }

    //! @brief The next record of the set, of the app `program`
    void seen(size_t program, uint number) pure nothrow
    {
        auto of = program in _watched;
        if (of is null)
            return;
        foreach (ref w; *of)
        {
            if (number >= w.end)
            {
                if (w.into.after.length < recordsAfter)
                    w.into.after ~= number;
                continue;
            }
            if (w.into.before.length == recordsBefore)
            {
                foreach (i; 1 .. recordsBefore)
                    w.into.before[i - 1] = w.into.before[i];
                w.into.before[$ - 1] = number;
            }
            else
                w.into.before ~= number;
        }
    }

private:
    static struct Watched
    {
        uint end;
        Beside* into;
    }

    Watched[][size_t] _watched; // by the program
}

@("changes, beside: the last records of the app before a change and the first after it, of no other app")
unittest
{
    BesideWalk walk;
    Beside stop, early, late;
    walk.watch(1, 21, &stop);
    walk.watch(1, 0, &early);
    walk.watch(1, 100, &late);
    foreach (uint number; 0 .. 40)
        walk.seen(number % 2 ? 0 : 1, number);
    assert(stop == Beside([16, 18, 20], [22, 24, 26, 28]));
    assert(early == Beside(null, [0, 2, 4, 6]), "nothing before the first record");
    assert(late == Beside([34, 36, 38], null), "nothing after the last");
}
