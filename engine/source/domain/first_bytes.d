//! FirstBytes: the format of a log empty when opened, told by its first bytes as they come
//! (LogDocument.detectAnew): when to tell it, when to try again, when to give up.
module domain.first_bytes;

import core.time : Duration, MonoTime, msecs, seconds;
import formats.registry : choiceFor, createFormat, detectFormat, detectedFormatId, detectionHeadSize, linesToTell;
import log_core.log_format : FormatChoice, LinesToTell;

//! @brief What the first bytes of a log empty when opened tell of its format: the format, when
//! none was chosen (told by its name meanwhile), or the variant of the format chosen for it (by
//! hand, or remembered; a template of lines chosen stays while they are written by it). Told once enough came (detectBytes), or they came slower (detectWait);
//! told again while no format reads them and they come (a first message cut by a slow stream),
//! till the head the formats are told by is full, nothing more came for detectWait, or
//! detectLimit passed since the first ones. A format chosen whose columns the lines tell waits for the lines, however long:
//! the log is shown by it meanwhile.
//! Sciter-free, of one thread
struct FirstBytes
{
    //! The bytes that are enough to tell the format at once
    enum detectBytes = 4096;
    //! ...or the time the first ones are waited with, when they come slower
    enum detectWait = 500.msecs;
    //! The longest the first bytes are tried again from when they came, though they go on coming
    //! (a slow port sending what no format reads would fill the head in about a minute)
    enum detectLimit = 5.seconds;

    //! What a step tells
    enum Step
    {
        wait, // not yet: more may come
        gaveUp, // nothing to tell: the format it was opened with stays (a format chosen the bytes
        // don't show too)
        told, // the choice the bytes tell
        toldByLines, // as told, of a format chosen that waited for its lines: records are shown by now, and may be in use
    }

    private string _path; // the "path" of the log, a hint to the formats; null: nothing to tell
    private FormatChoice _chosen; // the format chosen: only its variant or template is told; unset: the format is told
    private MonoTime _firstAt; // when the first bytes came
    private size_t _tried; // the bytes the last step that told nothing had
    private MonoTime _grewAt; // when they last grew past those
    private bool _byLines; // the format chosen waits for more lines than _tried bytes have
    private bool _again; // the last step told nothing: tried again as more come

    //! @param chosen - the format chosen for the log: its variant or template is told; unset: its format is
    this(string path, FormatChoice chosen)
    {
        _path = path;
        _chosen = chosen;
    }

    //! Whether there is something to tell still
    bool active() const pure nothrow @nogc
    {
        return _path !is null;
    }

    //! Whether the bytes are not to be split till it is told: they would be by a format its name
    //! told, not theirs. A format chosen splits them meanwhile: only its variant is told
    bool holdsSplit() const pure nothrow @nogc
    {
        return active && !_chosen.isSet;
    }

    //! Whether the last step told nothing, and more bytes are waited for
    bool again() const pure nothrow @nogc
    {
        return _again;
    }

    //! @param bytes - the live ones that came: they grow at their end (the head of a stream's ring
    //! may go long after the first ones are told); not empty
    //! @param choice - set to what they tell, when told
    Step step(const(ubyte)[] bytes, MonoTime now, out FormatChoice choice)
    {
        assert(active && bytes.length > 0);
        if (_firstAt == MonoTime.init)
            _firstAt = now;
        if (bytes.length < detectBytes && now - _firstAt < detectWait)
            return Step.wait; // too few to tell yet
        if (_byLines && bytes.length == _tried)
            return Step.wait;
        final switch (toldBy(bytes, choice))
        {
        case Told.choice:
            _path = null;
            _again = false;
            return _byLines ? Step.toldByLines : Step.told;
        case Told.fewLines:
            _byLines = true;
            _tried = bytes.length;
            return Step.wait;
        case Told.another:
            _path = null; // what was chosen stays, its variant too: the bytes tell none of it
            _again = false;
            return Step.gaveUp;
        case Told.nothing:
            break;
        }
        if (bytes.length > _tried)
        {
            _tried = bytes.length;
            _grewAt = now;
        }
        _again = bytes.length < detectionHeadSize && now - _grewAt < detectWait && now - _firstAt < detectLimit;
        if (_again)
            return Step.wait;
        _path = null;
        return Step.gaveUp;
    }

    //! What the bytes tell (toldBy)
    private enum Told
    {
        choice, // the format, or the variant of the one chosen
        another, // the format chosen doesn't read them, another does: what was chosen stays
        nothing, // no format reads them (yet)
        fewLines, // the format chosen finds no columns in them, more lines may have some
    }

    //! @brief What `bytes` tell: by detection, or the variant of the format chosen, in `choice`
    //! when it is Told.choice. A format chosen that doesn't read them stays as it was chosen, its
    //! variant too, unless no format reads them at all
    private Told toldBy(const(ubyte)[] bytes, out FormatChoice choice)
    {
        if (!_chosen.isSet)
        {
            try
                detectFormat(_path, bytes, choice);
            catch (Exception)
                return Told.nothing;
            return Told.choice;
        }
        // The template remembered goes before one guessed by a few lines
        if (_chosen.lineTemplate.length && isReadBy(_chosen, bytes))
        {
            choice = _chosen;
            return Told.choice;
        }
        bool reads;
        choice = choiceFor(_chosen.id, _path, bytes, reads);
        if (reads)
            return Told.choice;
        if (linesToTell(choice, bytes) != LinesToTell.enough)
            return Told.fewLines;
        return detectedFormatId(_path, bytes).length != 0 ? Told.another : Told.nothing;
    }
}

private bool isReadBy(FormatChoice choice, const(ubyte)[] bytes)
{
    try
        return createFormat(choice, bytes) !is null;
    catch (Exception)
        return false;
}

version (unittest)
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;

    /// A message of DLT without storage header
    private ubyte[] headerless()
    {
        BuildV1 b;
        b.storage = false;
        return b.bytes();
    }

    private MonoTime at(long msecsFromStart)
    {
        return MonoTime.zero + msecsFromStart.msecs;
    }

    private enum told = FormatChoice("dlt", DltDetector.Variant.noStorageHeader);
}

@("FirstBytes: told once enough bytes came, or once the first ones waited detectWait")
unittest
{
    auto slow = FirstBytes("tcp://h:1", FormatChoice.init);
    FormatChoice choice;
    const one = headerless();
    assert(slow.step(one, at(1), choice) == FirstBytes.Step.wait, "few, and just come");
    assert(slow.step(one, at(1 + FirstBytes.detectWait.total!"msecs"), choice) == FirstBytes.Step.told);
    assert(choice == told && !slow.active);

    auto fast = FirstBytes("tcp://h:1", FormatChoice.init);
    ubyte[] many;
    while (many.length < FirstBytes.detectBytes)
        many ~= headerless();
    assert(fast.step(many, at(1), choice) == FirstBytes.Step.told && choice == told);
}

@("FirstBytes: bytes no format reads are tried again while they come, given up once they stop")
unittest
{
    const one = headerless();
    const wait = FirstBytes.detectWait.total!"msecs";
    FormatChoice choice;

    auto cut = FirstBytes("udp://:1", FormatChoice.init);
    assert(cut.step(one[0 .. $ - 1], at(1), choice) == FirstBytes.Step.wait);
    assert(cut.step(one[0 .. $ - 1], at(1 + wait), choice) == FirstBytes.Step.wait && cut.again);
    assert(cut.step(one, at(2 + wait), choice) == FirstBytes.Step.told && choice == told, "the rest came");

    auto stalled = FirstBytes("udp://:1", FormatChoice.init);
    assert(stalled.step(one[0 .. $ - 1], at(1), choice) == FirstBytes.Step.wait);
    assert(stalled.step(one[0 .. $ - 1], at(1 + wait), choice) == FirstBytes.Step.wait);
    assert(stalled.step(one[0 .. $ - 1], at(1 + 2 * wait), choice) == FirstBytes.Step.gaveUp);
    assert(!stalled.active && !stalled.again);

    auto full = FirstBytes("udp://:1", FormatChoice.init);
    auto noise = new ubyte[detectionHeadSize]; // zeros: no format reads them
    noise[] = 0;
    noise[0] = 1;
    assert(full.step(noise, at(1), choice) == FirstBytes.Step.gaveUp, "the head is full: no more can tell");
}

@("FirstBytes: bytes no format reads that go on coming are given up once detectLimit passed")
unittest
{
    FormatChoice choice;
    auto noise = FirstBytes("serial:///dev/ttyUSB0", FormatChoice.init);
    // Not DLT (version 7), not text, not UTF-16 either (a unit of two zero bytes)
    const ubyte[] piece = [0xFF, 0x13, 0x00, 0x00];
    ubyte[] bytes = piece.dup;
    const wait = FirstBytes.detectWait.total!"msecs";
    assert(noise.step(bytes, at(1), choice) == FirstBytes.Step.wait);
    long now = 1 + wait;
    for (; now < 1 + FirstBytes.detectLimit.total!"msecs"; now += 250)
    {
        bytes ~= piece; // a slow port: they grow, but never fill the head
        assert(noise.step(bytes, at(now), choice) == FirstBytes.Step.wait, "tried again while they come");
    }
    bytes ~= piece;
    assert(noise.step(bytes, at(now), choice) == FirstBytes.Step.gaveUp, "split by the format it has, at last");
}

@("FirstBytes: a format chosen splits meanwhile, its variant told by the bytes, another format never")
unittest
{
    FormatChoice choice;
    auto dlt = FirstBytes("tcp://h:1", FormatChoice("dlt"));
    assert(dlt.active && !dlt.holdsSplit, "split by the format chosen meanwhile");
    assert(FirstBytes("x", FormatChoice.init).holdsSplit);
    const later = at(1 + FirstBytes.detectWait.total!"msecs");
    assert(dlt.step(headerless(), at(1), choice) == FirstBytes.Step.wait);
    assert(dlt.step(headerless(), later, choice) == FirstBytes.Step.told);
    assert(choice == told);

    // Text the chosen format doesn't read, another one does: what was chosen stays, its variant
    // too (DLT remembered without storage header, a device printing a banner first)
    auto banner = FirstBytes("udp://:1", FormatChoice("dlt"));
    const notes = cast(const(ubyte)[]) "just notes\nnothing else\n";
    assert(banner.step(notes, at(1), choice) == FirstBytes.Step.wait);
    assert(banner.step(notes, later, choice) == FirstBytes.Step.gaveUp, "no variant told: none to change to");
    assert(!banner.active);
}

@("FirstBytes: a template remembered stays for the lines written by it, others tell another")
unittest
{
    const later = at(1 + FirstBytes.detectWait.total!"msecs");
    FormatChoice custom = FormatChoice("custom-text"), choice;
    custom.lineTemplate = "{time:ymd} {level} {word:Module}: {rest}";
    // Alike in all the lines, the message would be told as columns too
    auto same = FirstBytes("a.log", custom);
    const lines = cast(const(ubyte)[]) ("2026-10-24 07:56:46 INFO net: up\n2026-10-24 07:56:47 WARN net: down\n"
            ~ "2026-10-24 07:56:48 INFO net: up\n");
    assert(same.step(lines, at(1), choice) == FirstBytes.Step.wait);
    assert(same.step(lines, later, choice) == FirstBytes.Step.told && choice == custom);

    auto other = FirstBytes("a.log", custom);
    const others = cast(const(ubyte)[]) "[INFO] a on\n[WARN] is off\n[INFO] c\n";
    assert(other.step(others, at(1), choice) == FirstBytes.Step.wait);
    assert(other.step(others, later, choice) == FirstBytes.Step.told && choice.lineTemplate == "[{level}] {rest}");
}

@("FirstBytes: custom text chosen waits for the lines that tell its columns, however slowly they come")
unittest
{
    import formats.custom_text.template_guess : enoughLines, minLines;
    import std.array : replicate;

    enum line = "2026-10-24 07:56:46 [main] INFO it is up\n";
    static const(ubyte)[] lines(size_t count, string of) => cast(const(ubyte)[]) of.replicate(count);

    FormatChoice choice;
    auto slow = FirstBytes("tcp://h:1", FormatChoice("custom-text"));
    foreach (i; 0 .. minLines - 1)
        foreach (wait; [0, 900])
            assert(slow.step(lines(i + 1, line), at(1 + i * 60_000 + wait), choice) == FirstBytes.Step.wait && slow.active);
    assert(slow.step(lines(minLines, line), at(120_000), choice) == FirstBytes.Step.toldByLines && !slow.active);
    assert(choice.id == "custom-text" && choice.lineTemplate == "{time:ymd} [{word}] {level} {rest}");

    auto notes = FirstBytes("tcp://h:1", FormatChoice("custom-text"));
    assert(notes.step(lines(5, "a note\n"), at(1), choice) == FirstBytes.Step.wait);
    assert(notes.step(lines(5, "a note\n"), at(9_000), choice) == FirstBytes.Step.wait && notes.active);
    assert(notes.step(lines(2 * enoughLines, "a note\n"), at(90_000), choice) == FirstBytes.Step.gaveUp, "lines enough, and no columns");
}
