//! The limits a run of a script is under, its time apart (log_script/script_stop). The numbers
//! are first guesses: no measurement behind them yet.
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
    size_t tableRows = 1000; //!< of a table a program makes of a set (materialize)
}
