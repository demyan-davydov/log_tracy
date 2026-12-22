//! FormatRecheck: when the format of a log detected by too few lines is detected again, its records shown already
//! (LogDocument). FirstBytes tells the first format, before the bytes are split, and waits by time; this one waits for lines.
module domain.format_recheck;

import core.time : MonoTime, seconds;
import formats.registry : choiceFor, detectFormat, linesToTell;
import log_core.log_format : FormatChoice, LinesToTell;

//! @brief Detects the format again once the log has the lines to tell it by, for good; before that once the log went quiet,
//! if it shows no columns and has the lines to try (registry.linesToTell). Sciter-free, of one thread
struct FormatRecheck
{
    //! How long no byte comes for a log to be quiet
    enum quiet = 2.seconds;

    //! What a step tells
    enum Step
    {
        wait, // nothing yet: more lines may tell, or there is no byte
        settled, // the format it has is the one, for good
        better, // another one reads the log, `choice`. The recheck is over, whether the holder takes it or not
        gaveUp, // no format reads the bytes and no more will tell: the one it has stays, not for good
    }

    private bool _chosen; // the format is: only its template is told
    private string _path; // the "path" of the log, a hint to the formats; null: nothing to tell
    private size_t _length = size_t.max; // of the bytes at the last step
    private MonoTime _grewAt; // when they became so many
    private LinesToTell _lines; // ...and what linesToTell says of them
    private bool _tried; // detected by them already

    //! @param chosen - the format was chosen, not detected: it stays, its template of lines is told anew
    this(string path, bool chosen = false)
    {
        _chosen = chosen;
        _path = path;
    }

    //! Whether there is something to tell still
    bool active() const pure nothrow @nogc
    {
        return _path !is null;
    }

    //! @param bytes - the live ones: they grow at their end
    //! @param has - the format the log is shown in
    //! @param ended - no more bytes will come
    //! @param choice - the better one, when told; the descriptions of `has` are in it
    Step step(const(ubyte)[] bytes, in FormatChoice has, MonoTime now, bool ended, out FormatChoice choice)
    in (active)
    {
        if (bytes.length != _length)
        {
            _length = bytes.length;
            _grewAt = now;
            _lines = linesToTell(has, bytes);
            _tried = false;
        }
        const last = _lines == LinesToTell.enough || (ended && bytes.length != 0);
        if (!last && (_lines != LinesToTell.early || _tried || now - _grewAt < quiet))
            return Step.wait;
        _tried = true;
        const path = _path;
        if (last)
            _path = null;
        bool told = true;
        if (_chosen)
            choice = choiceFor(has.id, path, bytes, told);
        else
            try
                detectFormat(path, bytes, choice);
            catch (Exception)
                told = false;
        if (!told)
            return last ? Step.gaveUp : Step.wait;
        choice.descriptions = has.descriptions;
        if (choice == has)
            return last ? Step.settled : Step.wait;
        _path = null;
        return Step.better;
    }
}

version (unittest)
{
    import core.time : Duration, msecs;

    private enum text = FormatChoice("text");
    private enum string line = "2026-10-24 07:56:46 [main] INFO it is up\n";

    private const(ubyte)[] lines(size_t count, string of = line)
    {
        import std.array : replicate;

        return cast(const(ubyte)[]) of.replicate(count);
    }

    private MonoTime at(Duration fromStart)
    {
        return MonoTime.zero + 1.seconds + fromStart;
    }
}

@("FormatRecheck: a log with lines enough is told at once, for good")
unittest
{
    FormatChoice choice;
    auto better = FormatRecheck("a.log");
    assert(better.step(lines(40), text, at(0.seconds), false, choice) == FormatRecheck.Step.better);
    assert(choice.id == "custom-text" && choice.lineTemplate.length && !better.active);

    auto same = FormatRecheck("a.log");
    const had = choice;
    assert(same.step(lines(40), had, at(0.seconds), false, choice) == FormatRecheck.Step.settled && !same.active);

    auto notes = FormatRecheck("a.log");
    assert(notes.step(lines(40, "a note\n"), text, at(0.seconds), false, choice) == FormatRecheck.Step.settled);
}

@("FormatRecheck: a quiet log of a few lines is tried once for them, then waits for more")
unittest
{
    import formats.custom_text.template_guess : minLines;

    FormatChoice choice;
    auto r = FormatRecheck("tcp://h:1");
    assert(r.step(lines(minLines - 1), text, at(0.seconds), false, choice) == FormatRecheck.Step.wait);
    assert(r.step(lines(minLines - 1), text, at(1.seconds + r.quiet), false, choice) == FormatRecheck.Step.wait, "too few to try");
    // A line now and then
    assert(r.step(lines(minLines), text, at(60.seconds), false, choice) == FormatRecheck.Step.wait, "just come");
    assert(r.step(lines(minLines), text, at(60.seconds + r.quiet - 1.msecs), false, choice) == FormatRecheck.Step.wait);
    assert(r.step(lines(minLines), text, at(60.seconds + r.quiet), false, choice) == FormatRecheck.Step.better);
    assert(choice.id == "custom-text" && !r.active, "told once");

    auto notes = FormatRecheck("a.log");
    assert(notes.step(lines(4, "a note\n"), text, at(0.seconds), false, choice) == FormatRecheck.Step.wait);
    assert(notes.step(lines(4, "a note\n"), text, at(r.quiet), false, choice) == FormatRecheck.Step.wait && notes.active,
        "nothing better yet: a header may be all there is");
    assert(notes.step(lines(4, "a note\n") ~ lines(60), text, at(5.seconds), false, choice) == FormatRecheck.Step.better);
}

@("FormatRecheck: columns told by a few lines wait for enough of them, not for a quiet log")
unittest
{
    FormatChoice few, choice;
    enum string header = "[INFO] version 1\n";
    detectFormat("a.log", lines(3, header), few);
    assert(few.id == "custom-text");
    auto r = FormatRecheck("a.log");
    assert(r.step(lines(3, header), few, at(0.seconds), false, choice) == FormatRecheck.Step.wait);
    assert(r.step(lines(3, header), few, at(60.seconds), false, choice) == FormatRecheck.Step.wait);
    const others = lines(3, header) ~ lines(60);
    assert(r.step(others, few, at(61.seconds), false, choice) == FormatRecheck.Step.better && choice != few);
}

@("FormatRecheck: of a format chosen the template is told anew, the format stays")
unittest
{
    import formats.registry : choiceFor;

    enum string header = "2026-10-24 07:56:46 [main] INFO net: up\n";
    const few = choiceFor("custom-text", "a.log", lines(3, header));
    FormatChoice choice;
    auto better = FormatRecheck("a.log", true);
    assert(better.step(lines(3, header), few, at(60.seconds), false, choice) == FormatRecheck.Step.wait);
    assert(better.step(lines(3, header) ~ lines(60), few, at(61.seconds), false, choice) == FormatRecheck.Step.better);
    assert(choice.id == "custom-text" && choice.lineTemplate != few.lineTemplate);

    auto none = FormatRecheck("a.log", true);
    assert(none.step(lines(60, "a note\n"), few, at(0.seconds), false, choice) == FormatRecheck.Step.gaveUp && !none.active,
        "no columns by more lines: not plain text for it");
}

@("FormatRecheck: a source that ended has no more lines to wait for; bytes no format reads give up")
unittest
{
    FormatChoice choice;
    auto ended = FormatRecheck("a.zip/a.log");
    assert(ended.step(null, text, at(0.seconds), true, choice) == FormatRecheck.Step.wait, "no byte");
    assert(ended.step(lines(1), text, at(0.seconds), true, choice) == FormatRecheck.Step.settled && !ended.active);

    ubyte[] noise = [1, 0, 0, 0, 2, 0];
    auto none = FormatRecheck("a.bin");
    assert(none.step(noise, text, at(0.seconds), true, choice) == FormatRecheck.Step.gaveUp && !none.active);
}
