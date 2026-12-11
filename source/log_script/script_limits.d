//! The limits a run of a script is under, its time apart (log_script/script_stop). The numbers
//! are first guesses; the memory of the passes was measured on a log of 1 GB
//! (docs/experiments/2026-12-04-script-passes-memory.md). Every limit is the caller's: the engine
//! keeps none, and a limit of size_t.max is none.
module log_script.script_limits;

//! The limits of a run
struct ScriptLimits
{
    size_t jsMemory = 64 << 20; //!< bytes of the heap of JS
    size_t jsStack = 1 << 20; //!< bytes of the stack JS may take
    size_t threadStack = 8 << 20; //!< of the thread of the script: well above jsStack, D goes on top of it
    size_t valueBytes = 256 << 20; //!< bytes of the sets, predicates and strings made for a program, in all (a rough bound)
    size_t stringBytes = 4096; //!< of a string it gives: a pattern, its flags, a column, a value
    size_t predicateNodes = 1000; //!< nodes of one predicate
    size_t predicateDepth = 64; //!< its depth
    size_t setDepth = 256; //!< steps a set is built of before it is fixed (snapshot): its tree is run by recursion
    size_t tableRows = 1000; //!< of a table a program makes of a set (materialize)
    //! groups (keys, steps of time) one pass of the engine may find: those of count_by (mcp/counts, maxGroupsDefault)
    size_t passGroups = 1_000_000;
    //! bytes one pass of the engine may build (PassGrowth), apart from valueBytes: a peak of a run is
    //! its values, one pass and what is made of the pass after it. A pass may weigh what it is about to
    //! build too: the group of each record of a set before it reads one (LeasedLog.group)
    size_t passBytes = 256 << 20;
}
