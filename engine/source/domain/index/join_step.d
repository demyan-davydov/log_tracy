//! Where a record goes among the messages cut into parts: what PartJoiner and RangeJoiner say.
module domain.index.join_step;

//! No such index
enum size_t noIndex = size_t.max;

//! Where a record goes
enum StepKind : ubyte
{
    record, // to the offset index, a record of its own
    head, // to the offset index, the first part of a message: it gets the join given
    fragment, // to the fragments of the message `join`, after the fragment `previous`
}

//! What PartJoiner.add says of a record
struct Step
{
    StepKind kind;
    size_t join; // fragment: the join of its message (PartJoiner.add's `join` of its head)
    size_t previous; // fragment: the one before it in its message, noIndex: none
}
