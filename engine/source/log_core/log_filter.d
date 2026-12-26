//! LogFilter: the base of a condition on a record, for the filters and the search.
module log_core.log_filter;

import log_core.log_message;

import std.traits : isSomeChar;
import std.typecons : Nullable;

//! A condition on a record. `matches` and `matchIndex` are called from many
//! threads at once (the blocks of a filter or a search, utils/parallel_scan,
//! and the UI thread): they must not change the filter, and what they keep per
//! thread stays per thread.
abstract class LogFilter(T) if (isSomeChar!(T))
{
    alias CharType = T;

    //! `matches` and `matchIndex` read the payload of a record. False: they may be given a record without it
    //! (LogMessage.needsPayload), which is cheaper to decode
    bool needsPayload = true;

    abstract bool matches(scope ref const(LogMessage!CharType) item) const;

    //! Scan all of rules and return index of first matched record or Nullable.init if no match
    abstract Nullable!uint matchIndex(scope ref const(LogMessage!CharType) item) const;

    abstract immutable(LogFilter!CharType) idup() const pure;

    abstract LogFilter!CharType dup() const pure;
}
