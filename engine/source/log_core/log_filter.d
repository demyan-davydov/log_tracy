//! LogFilter: the interface of a condition on a record, for the filters and the search.
module log_core.log_filter;

import log_core.log_message;

import std.traits : isSomeChar;
import std.typecons : Nullable;

//! A condition on a record. `matches` and `matchIndex` are called from many
//! threads at once (the blocks of a filter or a search, utils/parallel_scan,
//! and the UI thread): they must not change the filter, and what they keep per
//! thread stays per thread.
interface LogFilter(T) if (isSomeChar!(T))
{
    alias CharType = T;

    bool matches(scope ref const(LogMessage!CharType) item) const;

    //! Scan all of rules and return index of first matched record or Nullable.init if no match
    Nullable!uint matchIndex(scope ref const(LogMessage!CharType) item) const;

    //! Whether `matches` and `matchIndex` may read the payload of a record. False: they are sure not to, and may be given
    //! one without it (LogMessage.needsPayload), which is cheaper to decode. True is always safe: a filter that
    //! can't tell answers so
    bool needsPayload() const pure nothrow @nogc;

    immutable(LogFilter!CharType) idup() const pure;

    LogFilter!CharType dup() const pure;
}
