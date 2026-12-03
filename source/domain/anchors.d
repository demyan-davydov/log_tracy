//! The anchors of a document: the messages the user pinned, listed in both views
//! whatever the filters and the search, at most MaxAnchors.
module domain.anchors;

import std.conv : to;

// Store DLT document anchors in a hash set
// Anchors are used to mark messages that should be displayed in the main/search view
// Anchors are stored as a hash set of message indexes
struct Anchors
{
    enum MaxAnchors = 16;
    private void[0][size_t] _anchors; // hash set

    this(const(Anchors) other)
    {
        _anchors = cast(typeof(_anchors)) other._anchors.dup;
    }

    void opAssign(const(Anchors) other)
    {
        _anchors = cast(typeof(_anchors)) other._anchors.dup;
    }

    size_t[] exportAnchors() const pure nothrow @property
    {
        return _anchors.keys;
    }

    void importAnchors(const(size_t[]) anchors)
    {
        if (anchors.length > MaxAnchors)
            throw new Exception(
                "Invalid anchors length: " ~ anchors.length.to!string ~ ", max: " ~ MaxAnchors
                    .to!string);
        // Added to those it has (a tab joining a document that has some): no more than fit
        foreach (offset; anchors)
            if (_anchors.length < MaxAnchors || has(offset))
                _anchors[offset] = void[0].init;

        _anchors.rehash();
    }

    size_t length() const pure @nogc nothrow @property
    {
        return _anchors.length;
    }

    bool has(size_t msgIndex) const pure @nogc nothrow
    {
        return (msgIndex in _anchors) !is null;
    }

    bool set(size_t msgIndex, bool value)
    {
        if (!value)
        {
            _anchors.remove(msgIndex);
        }
        else
        {
            auto valueRef = (msgIndex in _anchors);
            if (valueRef is null)
            {
                if (_anchors.length == MaxAnchors)
                    return false;

                _anchors[msgIndex] = void[0].init;
            }
        }

        return true;
    }

    //! The messages before `first` went with the head of the log (the ring of a stream): their
    //! anchors go, the room for others with them
    //! @return whether any went
    bool dropBefore(size_t first)
    {
        bool any;
        foreach (message; _anchors.keys)
            if (message < first)
            {
                _anchors.remove(message);
                any = true;
            }
        return any;
    }
}

@("Anchors.dropBefore: the anchors of the messages gone go, the room for others with them")
unittest
{
    Anchors anchors;
    foreach (i; 0 .. Anchors.MaxAnchors)
        assert(anchors.set(i * 10, true));
    assert(!anchors.set(1000, true), "full");
    assert(anchors.dropBefore(25));
    assert(!anchors.has(0) && !anchors.has(20) && anchors.has(30) && anchors.length == Anchors.MaxAnchors - 3);
    assert(anchors.set(1000, true), "room again");
    assert(!anchors.dropBefore(25), "none left before it");
}

@("Anchors.importAnchors: added to those it has until it is full, no more")
unittest
{
    Anchors anchors;
    foreach (i; 0 .. 10)
        anchors.set(i, true);
    size_t[] more;
    foreach (i; 0 .. 10)
        more ~= 100 + i;
    anchors.importAnchors(more);
    assert(anchors.length == Anchors.MaxAnchors);
    foreach (i; 0 .. 10)
        assert(anchors.has(i), "the ones it had stay");
    assert(!anchors.set(1000, true), "full");
    anchors.importAnchors([3, 5]);
    assert(anchors.length == Anchors.MaxAnchors, "those it has take no room");
}
