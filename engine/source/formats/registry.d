//! The formats this build reads: detection of the format and the text encoding of some
//! data, creation of a format chosen before, a format decoding by a file of descriptions
//! (takesDescriptions, withDescriptions), their infos and columns.
module formats.registry;

import utils.tr_text : TrText, trText, TrTextException;

import log_core.log_format;
import log_core.text_encoding : guessUtf16, TextEncoding, utf16ByBom, utf8Head;
import log_core.text.text_format : TextFormat;
import formats.dlt.format : DltDetector;
import formats.access_log : AccessLogDetector;
import formats.custom_text.format : CustomTextDetector;
import formats.can.candump : CandumpDetector;
import formats.dmesg : DmesgDetector;
import formats.logcat : LogcatDetector;
import formats.plain_text : PlainTextDetector;
import formats.syslog.syslog : SyslogDetector;
import formats.can.vector_asc : AscDetector;
import formats.pcap.format : PcapDetector;

import std.algorithm : canFind, countUntil, filter, map, min;
import std.array : array;

version (unittest) import log_core.log_message : LogMessage;
version (unittest) import std.exception : collectException;

//! @returns true if the records of `format` can be decoded by a file of descriptions
//! (withDescriptions): a FIBEX of DLT messages and SOME/IP services for DLT, of SOME/IP services
//! for packet captures
bool takesDescriptions(const(LogFormat) format) pure nothrow @nogc
{
    return format !is null && format.info.takesDescriptions;
}

//! @brief `format` decoding by the file of descriptions at `path` (FormatChoice.descriptions),
//! by none for an empty one: the same records, decoded another way, of the same times
//! (TimedFormat) and the same columns of time
//! @param stop - asked while the file is read: true gives the read up
//! @param leftOut - set to what of a folder was left out (readDescriptionFiles), empty for nothing; null: not wanted
//! @returns null if `format` takes no descriptions (takesDescriptions) or `stop` gave the read up
//! @throws TrTextException if the file (every one of a folder) can't be read or isn't one of descriptions, or nothing read
//! describes what `format` decodes by (told with what was left out)
LogFormat withDescriptions(const(LogFormat) format, string path, scope bool delegate() nothrow stop = null,
    scope TrText* leftOut = null)
{
    import formats.descriptions : readDescriptionFiles;
    import formats.dlt.fibex : FibexReader;
    import formats.dlt.format : takesFibex, withFibex;
    import formats.pcap.format : takesServices, withServices;
    import formats.someip.services_fibex : SomeipServicesReader;

    // Each format that takes descriptions asked by name: a new one must be added here too
    const dlt = takesFibex(format);
    const pcap = takesServices(format);
    assert((dlt || pcap) == takesDescriptions(format), "a format that takes descriptions not composed here");
    if (!dlt && !pcap)
        return null;
    if (!path.length)
        return dlt ? withFibex(format, null, null) : withServices(format, null);

    // Each file read once, its text given to the readers of what the format decodes by
    auto fibex = dlt ? new FibexReader : null;
    auto services = new SomeipServicesReader;
    TrText refused;
    if (!readDescriptionFiles(path, (text) => (fibex is null || fibex.read(text, stop)) && services.read(text, stop), stop,
            &refused))
        return null;
    if (leftOut !is null)
        *leftOut = refused;
    TrTextException noneOf(TrText nothing) // a file left out may be why
    {
        return new TrTextException(refused.empty ? nothing
                : trText("{nothing} ({leftOut})", "nothing", nothing, "leftOut", refused));
    }

    const someip = services.finish();
    if (pcap)
    {
        if (!someip.length)
            throw noneOf(trText("no descriptions of SOME/IP services in {path}", "path", path));
        return withServices(format, someip);
    }
    const messages = fibex.finish();
    if (!messages.length && !someip.length)
        throw noneOf(trText("no descriptions of DLT messages or SOME/IP services in {path}",
                "path", path));
    return withFibex(format, messages, someip);
}

//! Bytes from the start of the data the detectors look at
enum size_t detectionHeadSize = 64 * 1024;

//! @brief Picks the format that fits the data best.
//! @param path - name of the source, a hint for the detectors (its extension)
//! @throws Exception if no format fits
LogFormat detectFormat(string path, const(ubyte)[] data)
{
    FormatChoice choice;
    return detectFormat(path, data, choice);
}

//! @brief The format that reads `data` as a log by its structure: as detectFormat, but
//! null when no format fits or only a reading of any text does: the plain text fallback (any
//! bytes without zeros: an archive too), columns guessed (a table of any data has them)
//! @param path - name of the source, a hint for the detectors (its extension)
LogFormat detectStructuredFormat(string path, const(ubyte)[] data)
{
    try
    {
        FormatChoice choice;
        auto format = detectFormat(path, data, choice);
        return format.info.readsAnyText ? null : format;
    }
    catch (Exception)
        return null;
}

//! @brief Picks the format that fits the data best.
//! @param choice - set to the detector, variant, encoding and template of lines picked, to open
//! the data the same way later with createFormat()
//! @throws Exception if no format fits
LogFormat detectFormat(string path, const(ubyte)[] data, out FormatChoice choice)
{
    const head = data[0 .. min(data.length, detectionHeadSize)];
    auto all = detectors();

    auto best = bestDetector(all, path, head);
    const(ubyte)[] text = head;
    const bool bom = utf16ByBom(head) != TextEncoding.utf8;
    auto encoding = encodingOf(head);
    if (encoding != TextEncoding.utf8)
    {
        // With a byte order mark UTF-16 is taken when a format reads it; a guess
        // only over a weaker reading of the data as it is (a mere extension):
        // a binary format may have zero bytes, or bytes like a byte order mark
        const utf8Text = utf8Head(head, encoding);
        const utf16 = bestDetector(all, path, utf8Text);
        if (!utf16.isNone && (bom || utf16.detection.score > best.detection.score))
        {
            best = utf16;
            text = utf8Text;
        }
        else
            encoding = TextEncoding.utf8;
    }

    if (best.isNone)
        throw new FormatException(FormatException.Kind.unrecognized, trText("not a log of a format Log Tracy can read"));
    choice = FormatChoice(all[best.index].info.id, best.detection.variant, encoding, null, best.detection.lineTemplate);
    // A template was just told by these lines: not checked by them again, it can't be refused
    return withEncoding(createdBy(all[best.index], choice, choice.lineTemplate.length ? null : text), encoding,
        FormatException.Kind.unrecognized);
}

//! @returns the format of `detector` as `choice` says, by its template or its variant; the encoding is left to
//!   withEncoding
private LogFormat createdBy(const FormatDetector detector, in FormatChoice choice, const(ubyte)[] head)
{
    if (auto byTemplate = cast(const TemplateDetector) detector)
        return byTemplate.createBy(choice.lineTemplate, head);
    return detector.create(choice.variant, head);
}

//! @brief Creates the format chosen before (by detection or by the user),
//! without detecting it again
//! @throws Exception if no format has the id of `choice`, or the data is
//! not in its encoding or not written by its template: the format is to be detected again
LogFormat createFormat(FormatChoice choice, const(ubyte)[] data)
{
    const raw = data[0 .. min(data.length, detectionHeadSize)];
    // The file may have been written again in another encoding since (a log
    // rotated over the same path): every line would come out broken
    if (encodingOf(raw) != choice.encoding)
        throw new FormatException(FormatException.Kind.unreadable, trText("not a log of a format Log Tracy can read"));
    const head = utf8Head(raw, choice.encoding);
    foreach (detector; detectors())
        if (detector.info.id == choice.id)
            return withEncoding(createdBy(detector, choice, head), choice.encoding);
    throw new FormatException(FormatException.Kind.unreadable, trText("unknown log format \"{format}\"", "format", choice.id));
}

//! @param choice - the format the log is shown in, detected by `data` or by fewer bytes of it, or chosen
//! @param data - the first bytes of the log there are now
//! @returns whether they have the lines to detect it again by: the detectors that look for columns tell (TemplateDetector),
//!   its own of a format of them, any of them of plain text, which one of them may take over
LinesToTell linesToTell(in FormatChoice choice, const(ubyte)[] data)
{
    if (data.length >= detectionHeadSize)
        return LinesToTell.enough;
    const anyMayTake = formatInfo(choice.id).readsAnyText && !choice.lineTemplate.length;
    const(ubyte)[] head;
    auto least = LinesToTell.enough;
    foreach (detector; detectors())
    {
        auto byTemplate = cast(const TemplateDetector) detector;
        if (byTemplate is null || !(anyMayTake || detector.info.id == choice.id))
            continue;
        if (head is null)
            head = utf8Head(data, choice.encoding);
        least = min(least, byTemplate.linesToTell(choice.lineTemplate.length != 0, head));
    }
    return least;
}

//! What the first bytes of a log tell for the choice of its format by hand ("Open as")
struct DetectedFormat
{
    string id; //!< what detection picks: what "Detect automatically" would open it as; "" if no format fits
    //! The formats that can't open it, by their ids: those that need columns told by the lines (TemplateDetector)
    //! and find none. Any other reads what it can; empty while nothing is known (no byte)
    const(string)[] unfit;
}

//! @returns what `data`, the first bytes of the log at `path`, tells of its format
DetectedFormat detectedFormatOf(string path, const(ubyte)[] data)
{
    const id = detectedFormatId(path, data);
    if (data.length == 0)
        return DetectedFormat(id);
    string[] unfit;
    foreach (detector; detectors())
        if (cast(const TemplateDetector) detector && detector.info.id != id
            && choiceFor(detector.info.id, path, data).lineTemplate.length == 0)
            unfit ~= detector.info.id;
    return DetectedFormat(id, unfit);
}

//! @returns the id of the format detection picks for `data` (the first bytes of the file at
//! `path`), "" if no format fits: what "Detect automatically" would open it as
string detectedFormatId(string path, const(ubyte)[] data)
{
    try
    {
        FormatChoice choice;
        detectFormat(path, data, choice);
        return choice.id;
    }
    catch (Exception)
        return "";
}

//! @brief The choice that opens `data` as the format with `id`, picked by hand: the variant that
//! format reads in the data (the best of its own reading, its first variant when it finds none), the
//! template it finds in the lines (none: createFormat throws)
//! and the encoding the data is in, if the format reads it
//! @throws FormatException (unreadable) if no format has the id
FormatChoice choiceFor(string id, string path, const(ubyte)[] data)
{
    bool reads;
    return choiceFor(id, path, data, reads);
}

//! As above. @param reads - set to whether the format finds its own in the data: when it
//! doesn't, its variant is its first one, not one the data told
FormatChoice choiceFor(string id, string path, const(ubyte)[] data, out bool reads)
{
    const head = data[0 .. min(data.length, detectionHeadSize)];
    foreach (detector; detectors())
    {
        if (detector.info.id != id)
            continue;
        const encoding = encodingOf(head);
        if (encoding != TextEncoding.utf8)
        {
            // Only a text format reads UTF-16 (withEncoding): another reads the bytes
            const text = utf8Head(head, encoding);
            bool readsText;
            const found = detectionIn(detector, path, text, readsText);
            if (cast(TextFormat) detector.create(found.variant, text) !is null)
            {
                reads = readsText;
                return FormatChoice(id, found.variant, encoding, null, found.lineTemplate);
            }
        }
        const found = detectionIn(detector, path, head, reads);
        return FormatChoice(id, found.variant, TextEncoding.utf8, null, found.lineTemplate);
    }
    throw new FormatException(FormatException.Kind.unreadable, trText("unknown log format \"{format}\"", "format", id));
}

//! @brief The choice remembered for a file, its variant told again by the lines the file has now: it may have been
//! written anew over the same path, or the variants of this build are not those of the one that remembered it.
//! Of a format of variantByLines only
//! @returns `choice` as it is when its format finds nothing of its own in `data`, or reads it in another encoding
FormatChoice withVariantOf(FormatChoice choice, string path, const(ubyte)[] data)
{
    if (!variantByLines(choice.id))
        return choice;
    bool reads;
    const told = choiceFor(choice.id, path, data, reads);
    if (!reads || told.encoding != choice.encoding)
        return choice;
    choice.variant = told.variant;
    return choice;
}

//! @returns whether the variant of the format `id` is what its lines tell, so that one remembered means no more than the
//! format: of a text format. The bytes tell a variant of a binary one less surely (the storage header of DLT), and it
//! splits the data into other records. False too of a format whose columns the log tells (columnsByLog), not a variant,
//! and of an id no format has
bool variantByLines(string id)
{
    foreach (detector; detectors())
        if (detector.info.id == id)
            return !detector.info.columnsByLog && cast(TextFormat) detector.create(detector.variants[0], null) !is null;
    return false;
}

//! @returns `choice` with the variant of `read`, what a document reads the same log in, if both are of one format of
//! variantByLines: its variants number the records alike, so `choice` is told from `read` by the rest alone
FormatChoice inVariantOf(FormatChoice choice, const FormatChoice read)
{
    if (choice.id == read.id && variantByLines(choice.id))
        choice.variant = read.variant;
    return choice;
}

//! @returns the encoding the text in `head` looks to be in: by its byte order mark, else guessed
private TextEncoding encodingOf(const(ubyte)[] head)
{
    const marked = utf16ByBom(head);
    return marked != TextEncoding.utf8 ? marked : guessUtf16(head);
}

private Detection detectionIn(const(FormatDetector) detector, string path, const(ubyte)[] head, out bool reads)
{
    const detection = detector.detect(path, head);
    reads = detection.score > 0;
    if (reads)
        return detection;
    const all = detector.variants();
    return Detection(0, all.length ? all[0] : 0);
}

private struct Best
{
    size_t index = size_t.max; // in the detectors
    Detection detection;

    bool isNone() const pure nothrow @nogc @safe
    {
        return index == size_t.max;
    }
}

private Best bestDetector(const(FormatDetector)[] all, string path, const(ubyte)[] head)
{
    Best best;
    foreach (i, detector; all)
    {
        // Not guessed for lines a format knows: the guess is most of the time of a detection
        if (best.detection.score >= CustomTextDetector.guessedScore && cast(const CustomTextDetector) detector)
            continue;
        const detection = detector.detect(path, head);
        if (detection.score > best.detection.score)
            best = Best(i, detection);
    }
    return best;
}

//! @returns `format` reading text in `encoding`
//! @throws FormatException (`kind`) if the format is not a text one but the encoding is UTF-16: what
//! it is depends on who asked, detection (no format fits the data) or a choice made before (the
//! format asked for can't read it)
private LogFormat withEncoding(LogFormat format, TextEncoding encoding, FormatException.Kind kind = FormatException.Kind.unreadable)
{
    static import log_core.text.text_format;

    if (encoding == TextEncoding.utf8)
        return format;
    auto text = cast(TextFormat) format;
    if (text is null)
        throw new FormatException(kind, trText("not a log of a format Log Tracy can read"));
    return log_core.text.text_format.inEncoding(text, encoding);
}

//! @returns the format with the id, or FormatInfo.init if there is none
FormatInfo formatInfo(string id)
{
    foreach (detector; detectors())
        if (detector.info.id == id)
            return detector.info;
    return FormatInfo.init;
}

//! @returns every format this build has, in the order of detection
FormatInfo[] formatInfos()
{
    FormatInfo[] all;
    foreach (detector; detectors())
        all ~= detector.info;
    return all;
}

//! @brief The columns of the format with the id: those of all its variants,
//! each once, in the order of the format, Payload last; of a format whose columns each log
//! tells (TemplateDetector) Payload only.
//! @returns null if no format has the id
const(ColumnInfo)[] formatColumns(string id)
{
    import log_core.column_layout : mergeOrder, movableIds;

    foreach (detector; detectors())
    {
        if (detector.info.id != id)
            continue;
        const(ColumnInfo)[] all; // the first one of each id
        string[] order; // of the movable ones
        const(ColumnInfo)[] payload;
        foreach (variant; detector.variants())
        {
            const columns = detector.create(variant, null).columns;
            foreach (ref column; columns)
                if (!all.canFind!(c => c.id == column.id))
                    all ~= column;
            if (payload is null)
                payload = columns.filter!(c => c.kind == ColumnKind.Payload).array;
            order = mergeOrder(order, movableIds(columns));
        }
        return order.map!(o => all[all.countUntil!(c => c.id == o)]).array ~ payload;
    }
    return null;
}

private const(FormatDetector)[] detectors()
{
    // Built on each detection: a file is opened rarely
    const(FormatDetector)[] all;
    all ~= new DltDetector();
    all ~= new LogcatDetector();
    all ~= new DmesgDetector();
    all ~= new SyslogDetector();
    all ~= new AccessLogDetector();
    all ~= new CandumpDetector();
    all ~= new AscDetector();
    all ~= new PcapDetector();
    all ~= new CustomTextDetector();
    all ~= new PlainTextDetector();
    return all;
}

@("every format tells the info of its detector, in UTF-16 too")
unittest
{
    foreach (detector; detectors())
    {
        auto format = detector.create(0, null);
        assert(format.info == detector.info, detector.info.id);
        if (cast(TextFormat) format)
            assert(withEncoding(format, TextEncoding.utf16le).info == detector.info, detector.info.id);
    }
}

@("withEncoding: UTF-16 for a format that is not a text one is an error of the kind of who asked")
unittest
{
    import formats.dlt.format : dltFormatInfo;

    auto dlt = detectorOf(dltFormatInfo.id).create(0, null);
    foreach (kind; [FormatException.Kind.unrecognized, FormatException.Kind.unreadable])
    {
        auto e = collectException!FormatException(withEncoding(dlt, TextEncoding.utf16le, kind));
        assert(e !is null && e.kind == kind);
    }
}

@("detectStructuredFormat: a format that reads the data by its structure, not the plain text fallback")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : buildDltMessage;
    import formats.logcat : LogcatFormat;

    assert(cast(DltFormat) detectStructuredFormat("x.bin", buildDltMessage()) !is null);
    auto logcat = cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    assert(cast(LogcatFormat) detectStructuredFormat("x", logcat) !is null);
    assert(detectStructuredFormat("notes.txt", cast(const(ubyte)[]) "notes\n") is null, "any text is plain text");
    assert(detectStructuredFormat("a.bin", [1, 2, 3, 4, 5, 6]) is null, "bytes without zeros are plain text too");
    assert(detectStructuredFormat("a.bin", [0, 0, 1]) is null, "no format at all");
    assert(detectStructuredFormat("a.bin", null) is null);
}

@("detectFormat: a DLT file is detected as DLT")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : buildDltMessage;

    auto format = detectFormat("x.dlt", buildDltMessage());
    assert(cast(DltFormat) format !is null);
}

@("detectFormat, choiceFor: DLT messages without storage header are DLT without it")
unittest
{
    import formats.dlt.format : DltDetector, DltFormat, dltFormatInfo;
    import formats.dlt.testing_utils : BuildV1;

    BuildV1 b;
    b.storage = false;
    const one = b.bytes();
    FormatChoice choice;
    auto format = cast(DltFormat) detectFormat("udp://:3490", one, choice);
    assert(format !is null && !format.hasStorageHeader);
    assert(choice == FormatChoice(dltFormatInfo.id, DltDetector.Variant.noStorageHeader));
    assert(choiceFor(dltFormatInfo.id, "tcp://h:3490", one) == choice, "picked by hand");
    assert(createFormat(choice, one ~ one) !is null);
}

@("detectFormat: logcat, plain text, and an error for binary data")
unittest
{
    import formats.logcat : LogcatFormat;
    import formats.plain_text : PlainTextFormat;
    import std.exception : assertThrown;

    auto logcat = cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    assert(cast(LogcatFormat) detectFormat("x.txt", logcat) !is null);
    assert(cast(PlainTextFormat) detectFormat("x.dlt", cast(const(ubyte)[]) "notes\n") !is null,
        "the content wins over the extension");
    assertThrown(detectFormat("x.bin", cast(const(ubyte)[])[0x01, 0x00, 0x02]));
}

@("detectFormat: an empty .dlt file is DLT, an empty file of another name is text")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.plain_text : PlainTextFormat;

    assert(cast(DltFormat) detectFormat("capture.dlt", null) !is null);
    assert(cast(PlainTextFormat) detectFormat("notes.log", null) !is null);
}

@("detectFormat: a kernel log is dmesg, not logcat or text")
unittest
{
    import formats.dmesg : DmesgFormat;

    auto dmesg = cast(const(ubyte)[]) "[    0.000000] Linux version 6.1\n[    0.000002] BIOS-provided map\n";
    assert(cast(DmesgFormat) detectFormat("dmesg.txt", dmesg) !is null);
}

@("detectFormat: a syslog file is syslog, not text")
unittest
{
    import formats.syslog.syslog : SyslogFormat;

    auto syslog = cast(const(ubyte)[]) "Nov  3 14:22:01 host sshd[812]: a\nNov  3 14:22:02 host cron[9]: b\n";
    assert(cast(SyslogFormat) detectFormat("syslog", syslog) !is null);
}

@("detectFormat: a logcat -v year file stays logcat when some lines don't parse")
unittest
{
    import formats.logcat : LogcatFormat;

    // The second line has an unknown level letter
    auto logcat = cast(const(ubyte)[]) ("2026-11-03 14:22:01.123  1  2 I T: a\n"
            ~ "2026-11-03 14:22:01.124  1  2 X T: b\n2026-11-03 14:22:01.125  1  2 D T: c\n");
    assert(cast(LogcatFormat) detectFormat("x.log", logcat) !is null);
}

@("detectFormat, createFormat, choiceFor: a log whose columns its lines tell, by the same template again")
unittest
{
    import formats.custom_text.format : CustomTextFormat, customTextFormatInfo;
    import log_core.text_encoding : utf16Bytes;
    import std.exception : assertThrown;

    const text = "2026-10-24 07:56:46 [main] INFO up\n2026-10-24 07:56:47 [io] WARN slow\n2026-10-24 07:56:48 [io] INFO on\n";
    foreach (data; [cast(const(ubyte)[]) text, utf16Bytes(text, TextEncoding.utf16le)])
    {
        FormatChoice choice;
        auto format = detectFormat("a.log", data, choice);
        assert(choice.id == customTextFormatInfo.id && choice.lineTemplate == "{time:ymd} [{word}] {level} {rest}");
        assert(choiceFor(customTextFormatInfo.id, "a.log", data) == choice, "picked by hand");
        assert(createFormat(choice, data).columns == format.columns);
        assert(detectStructuredFormat("a.log", data) is null, "any table of a text has columns");
    }
    // Few lines tell nothing yet; an empty one is told by its name
    FormatChoice few;
    detectFormat("a.log", cast(const(ubyte)[]) "2026-10-24 07:56:46 [main] INFO up\n", few);
    assert(few.id == "text");
    detectFormat("a.log", null, few);
    assert(few.id == "text");
    // Lines of spaces between the others
    FormatChoice table;
    detectFormat("a.log", cast(const(ubyte)[]) "a; b; c\n \n \n \nd; e; f\n \n \n \ng; h; i\n \n", table);
    assert(table.id == customTextFormatInfo.id);

    // Picked by hand for lines that have none, or kept for a file that is another log since
    const notes = cast(const(ubyte)[]) "a note\nof a few\nlines\n";
    assertThrown!FormatException(createFormat(choiceFor(customTextFormatInfo.id, "a.txt", notes), notes));
    assertThrown!FormatException(createFormat(FormatChoice(customTextFormatInfo.id, 0, TextEncoding.utf8, null,
            "{time:ymd} {rest}"), notes));
}

@("linesToTell: by the whole lines that hold anything, of a text without signs of a format only")
unittest
{
    import formats.custom_text.template_guess : enoughLines, minLines;
    import log_core.text_encoding : utf16Bytes;
    import std.array : join, replicate;
    import std.range : cycle, take;

    enum line = "2026-10-24 07:56:46 [main] INFO up\n";
    // `n` lines of no columns
    static string notes(size_t n) => ["a note\n", "of a few\n", "lines\n"].cycle.take(n).join;
    static LinesToTell of(const(ubyte)[] data)
    {
        FormatChoice choice;
        detectFormat("a.log", data, choice);
        return linesToTell(choice, data);
    }

    foreach (encoded; [(string s) => cast(const(ubyte)[]) s, (string s) => utf16Bytes(s, TextEncoding.utf16le)])
    {
        assert(of(encoded(line.replicate(minLines - 1))) == LinesToTell.tooFew);
        assert(of(encoded(line.replicate(minLines - 1) ~ "\n \n" ~ line[0 .. 9])) == LinesToTell.tooFew,
            "blank lines, a cut one");
        assert(of(encoded(notes(minLines - 1) ~ "\n \nlines")) == LinesToTell.tooFew, "blank lines, a cut one");
        assert(of(encoded(notes(minLines))) == LinesToTell.early);
        assert(of(encoded(notes(enoughLines - 1))) == LinesToTell.early);
        assert(of(encoded(line.replicate(minLines))) == LinesToTell.tooFew,
            "columns already: only enough lines tell better");
        assert(of(encoded(line.replicate(enoughLines - 1))) == LinesToTell.tooFew);
        assert(of(encoded(line.replicate(enoughLines))) == LinesToTell.enough
            && of(encoded(notes(enoughLines))) == LinesToTell.enough);
    }
    assert(of(cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n") == LinesToTell.enough, "a format of its own");
    assert(of(cast(const(ubyte)[]) "a".replicate(detectionHeadSize)) == LinesToTell.enough, "one long line: no more is looked at");
}

@("detectFormat: a web server access log")
unittest
{
    import formats.access_log : AccessLogFormat;

    auto log = cast(const(ubyte)[]) (`127.0.0.1 - - [10/Oct/2026:13:55:36 -0700] "GET / HTTP/1.0" 200 2326` ~ "\n");
    assert(cast(AccessLogFormat) detectFormat("access.log", log) !is null);
}

@("detectFormat: CAN traces of candump and Vector ASC")
unittest
{
    import formats.can.candump : CandumpFormat;
    import formats.can.vector_asc : AscFormat;

    auto candump = cast(const(ubyte)[]) "(1762179721.123456) can0 123#DEADBEEF\n(1762179721.2) can0 7FF#\n";
    assert(cast(CandumpFormat) detectFormat("trace.log", candump) !is null);

    auto asc = cast(const(ubyte)[]) ("date Tue Nov 3 02:22:01.123 pm 2026\nbase hex  timestamps absolute\n"
            ~ "   0.000000 Start of measurement\n   0.001234 1  123  Rx   d 1 00\n");
    assert(cast(AscFormat) detectFormat("trace.asc", asc) !is null);
}

@("detectFormat: reports the detector and variant it picked")
unittest
{
    import formats.syslog.syslog : syslogFormatInfo;

    FormatChoice choice;
    auto syslog = cast(const(ubyte)[]) "Nov  3 14:22:01 host sshd[812]: a\nNov  3 14:22:02 host cron[9]: b\n";
    detectFormat("syslog", syslog, choice);
    assert(choice.id == syslogFormatInfo.id);
    assert(choice == FormatChoice(syslogFormatInfo.id, syslogDetection(syslog).variant));
}

version (unittest) private Detection syslogDetection(const(ubyte)[] head)
{
    import formats.syslog.syslog : SyslogDetector;

    return new SyslogDetector().detect("syslog", head);
}

@("createFormat: creates the chosen format even when another one fits better")
unittest
{
    import formats.logcat : LogcatFormat, logcatFormatInfo;
    import formats.plain_text : PlainTextFormat, plainTextFormatInfo;

    auto logcat = cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    assert(cast(PlainTextFormat) createFormat(FormatChoice(plainTextFormatInfo.id), logcat) !is null);

    FormatChoice choice;
    detectFormat("x.txt", logcat, choice);
    assert(cast(LogcatFormat) createFormat(choice, logcat) !is null);
    assert(createFormat(choice, logcat).columns == detectFormat("x.txt", logcat).columns,
        "the same variant");
}

@("detectFormat: a log in UTF-16 with or without a byte order mark")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.plain_text : plainTextFormatInfo;

    const text = "notes: Привет \u0A0A\r\nmore, 世界\r\n";
    foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
        foreach (bom; [true, false])
        {
            const data = utf16Bytes(text, encoding, bom);
            FormatChoice choice;
            auto format = detectFormat("x.txt", data, choice);
            assert(choice == FormatChoice(plainTextFormatInfo.id, 0, encoding));

            size_t[4] offsets;
            const r = format.scanRecords(data, 0, offsets[], true);
            assert(r.count == 2, "a record per line");
            LogMessage!wchar msg;
            assert(format.decode(msg, format.recordAt(data, offsets[0])));
            assert(msg.payloadText == "notes: Привет \u0A0A"w);
        }
}

@("detectFormat: a syslog in UTF-16 is syslog, read from UTF-16")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.syslog.syslog : syslogFormatInfo;

    const text = "Nov  3 14:22:01 host sshd[812]: a\nNov  3 14:22:02 host cron[9]: b\n";
    const data = utf16Bytes(text, TextEncoding.utf16le, true);
    FormatChoice choice;
    auto format = detectFormat("syslog", data, choice);
    assert(choice.id == syslogFormatInfo.id && choice.encoding == TextEncoding.utf16le);

    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 2)) && msg.payloadText == "a"w);
}

@("createFormat: the saved encoding is read again")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.plain_text : plainTextFormatInfo;

    const data = utf16Bytes("one\ntwo\n", TextEncoding.utf16be);
    auto format = createFormat(FormatChoice(plainTextFormatInfo.id, 0, TextEncoding.utf16be), data);
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, 8)) && msg.payloadText == "two"w);
}

@("detectFormat: text and binary data without a UTF-16 look stay as they are (a guard, not of the order of the passes)")
unittest
{
    import log_core.text_encoding : TextEncoding;
    import std.exception : assertThrown;

    FormatChoice choice;
    detectFormat("x.txt", cast(const(ubyte)[]) "plain\n", choice);
    assert(choice.encoding == TextEncoding.utf8);
    assertThrown(detectFormat("x.bin", cast(const(ubyte)[])[0x01, 0x00, 0x00, 0x00, 0x02, 0x00]),
        "binary data is no UTF-16");
}

@("detectFormat: binary data after a UTF-16 byte order mark is still read as it is")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : buildDltMessage;
    import log_core.text_encoding : TextEncoding;

    FormatChoice choice;
    auto format = detectFormat("x.log", cast(const(ubyte)[])[0xFF, 0xFE] ~ buildDltMessage(), choice);
    assert(cast(DltFormat) format !is null);
    assert(choice.encoding == TextEncoding.utf8);
}

@("detectFormat: UTF-16 text without a byte order mark wins over a mere .dlt extension")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.plain_text : plainTextFormatInfo;

    FormatChoice choice;
    detectFormat("trace.dlt", utf16Bytes("notes\nmore notes\n", TextEncoding.utf16le), choice);
    assert(choice == FormatChoice(plainTextFormatInfo.id, 0, TextEncoding.utf16le));
}

@("createFormat: data in another encoding than the saved one is an error, to detect it again")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.plain_text : plainTextFormatInfo;
    import std.exception : assertNotThrown, assertThrown;

    const id = plainTextFormatInfo.id;
    assertThrown(createFormat(FormatChoice(id, 0, TextEncoding.utf16le), cast(const(ubyte)[]) "one\n"));
    assertThrown(createFormat(FormatChoice(id), utf16Bytes("one\n", TextEncoding.utf16le, true)));
    assertThrown(createFormat(FormatChoice(id, 0, TextEncoding.utf16le), utf16Bytes("one\n", TextEncoding.utf16be)));
    assertNotThrown(createFormat(FormatChoice(id, 0, TextEncoding.utf16le), utf16Bytes("one\n", TextEncoding.utf16le)));
    assertNotThrown(createFormat(FormatChoice(id), null), "nothing to contradict the choice");
}

@("createFormat: UTF-16 for a format that is not a text one is an error")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.dlt.format : dltFormatInfo;
    import std.exception : assertThrown;

    assertThrown(createFormat(FormatChoice(dltFormatInfo.id, 0, TextEncoding.utf16le),
        utf16Bytes("text\n", TextEncoding.utf16le, true)));
}

@("createFormat: an unknown format id is an error")
unittest
{
    import std.exception : assertThrown;

    assertThrown(createFormat(FormatChoice("no-such-format"), null));
}

@("createFormat: a variant the format doesn't have is an error, not a broken format")
unittest
{
    import formats.access_log : accessLogFormatInfo;
    import formats.dmesg : dmesgFormatInfo;
    import formats.logcat : logcatFormatInfo;
    import formats.syslog.syslog : syslogFormatInfo;
    import std.exception : assertThrown;

    import formats.dlt.format : dltFormatInfo;

    foreach (id; [accessLogFormatInfo.id, dmesgFormatInfo.id, logcatFormatInfo.id, syslogFormatInfo.id, dltFormatInfo.id])
    {
        assertThrown(createFormat(FormatChoice(id, 99), null), id);
        assertThrown(createFormat(FormatChoice(id, -1), null), id);
    }
}

@("detectedFormatId: the format detection picks for some data, none for what no format reads")
unittest
{
    assert(detectedFormatId("x.log", cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n") == "logcat");
    assert(detectedFormatId("x.bin", cast(const(ubyte)[]) [0x01, 0x00, 0x02]) == "", "no format reads it");
}

@("detectedFormatOf: custom text is unfit for a log with no columns in its lines, only for it")
unittest
{
    import formats.custom_text.format : customTextFormatInfo;

    static const(string)[] unfitOf(string text)
    {
        const told = detectedFormatOf("x.log", cast(const(ubyte)[]) text);
        // What it tells is what a pick does
        foreach (info; formatInfos())
        {
            bool opens = true;
            const data = cast(const(ubyte)[]) text;
            try
                createFormat(choiceFor(info.id, "x.log", data), data);
            catch (FormatException)
                opens = false;
            if (info.id == customTextFormatInfo.id)
                assert(opens == (told.unfit.length == 0), text);
        }
        return told.unfit;
    }

    enum logcat = "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    assert(unfitOf("just notes\nnothing else here\nto see\n") == [customTextFormatInfo.id]);
    assert(unfitOf("\x01\x00\x02") == [customTextFormatInfo.id], "no text");
    assert(unfitOf("") == [], "a log with no byte yet: told by those to come");
    assert(unfitOf("2026-10-24 07:56:46 INFO a\n2026-10-24 07:56:47 WARN is\n2026-10-24 07:56:48 INFO b c\n") == []);
    assert(unfitOf(logcat ~ "11-03 14:22:01.124  1234  1251 W Net: is down\n" ~ logcat) == [], "of another format, with columns");
}

@("choiceFor: a format picked by hand gets the variant it reads in the data")
unittest
{
    import formats.logcat : LogcatFormat, logcatFormatInfo;
    import formats.plain_text : plainTextFormatInfo;

    auto threadtime = cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    auto brief = cast(const(ubyte)[]) "I/Tag( 1234): text\nI/Tag( 1234): more\n";
    assert(choiceFor(logcatFormatInfo.id, "x.log", threadtime) == FormatChoice(logcatFormatInfo.id, LogcatFormat.Variant.Threadtime));
    assert(choiceFor(logcatFormatInfo.id, "x.log", brief) == FormatChoice(logcatFormatInfo.id, LogcatFormat.Variant.Brief));
    assert(choiceFor(plainTextFormatInfo.id, "x.log", threadtime) == FormatChoice(plainTextFormatInfo.id),
        "a format that fits less than another is made of the data all the same");
}

version (unittest) private const(FormatDetector) detectorOf(string id)
{
    foreach (detector; detectors())
        if (detector.info.id == id)
            return detector;
    assert(false, id);
}

@("choiceFor: a format that finds nothing of its own in the data gets its first variant, and can be made")
unittest
{
    import formats.logcat : logcatFormatInfo;

    auto notes = cast(const(ubyte)[]) "just notes\nnothing else\n";
    bool reads = true;
    const choice = choiceFor(logcatFormatInfo.id, "x.log", notes, reads);
    assert(!reads, "not told by the data");
    assert(choice.id == logcatFormatInfo.id && choice.variant == detectorOf(logcatFormatInfo.id).variants()[0]);
    choiceFor(logcatFormatInfo.id, "x.log", cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n", reads);
    assert(reads);
    assert(createFormat(choice, notes) !is null);
}

@("choiceFor: the encoding of text data is kept for a text format, a binary format reads bytes")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import formats.dlt.format : dltFormatInfo;
    import formats.plain_text : plainTextFormatInfo;

    const data = utf16Bytes("notes: Привет\r\nmore\r\n", TextEncoding.utf16le, true);
    assert(choiceFor(plainTextFormatInfo.id, "x.txt", data).encoding == TextEncoding.utf16le);
    assert(choiceFor(dltFormatInfo.id, "x.txt", data).encoding == TextEncoding.utf8, "DLT is not text");
}

@("withVariantOf: the variant is told again by the lines, never of DLT, nor by data the format doesn't read")
unittest
{
    import formats.dlt.format : DltDetector, dltFormatInfo;
    import formats.dlt.testing_utils : buildDltMessage;
    import formats.syslog.syslog : SyslogFormat, syslogFormatInfo;
    import log_core.text_encoding : utf16Bytes;

    alias Kind = SyslogFormat.Kind;
    enum local = "2026-11-03T14:22:01 host app[1]: a\n";
    auto remembered = FormatChoice(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.Iso, false));
    auto told = FormatChoice(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.IsoLocal, false));
    assert(withVariantOf(remembered, "x.log", cast(const(ubyte)[]) local) == told);
    assert(withVariantOf(remembered, "x.log", cast(const(ubyte)[]) "just notes\n") == remembered);

    const wide = utf16Bytes(local, TextEncoding.utf16le, true);
    assert(withVariantOf(remembered, "x.log", wide) == remembered, "another encoding: createFormat refuses it");
    remembered.encoding = told.encoding = TextEncoding.utf16le;
    assert(withVariantOf(remembered, "x.log", wide) == told);

    const dlt = FormatChoice(dltFormatInfo.id, DltDetector.Variant.noStorageHeader);
    assert(withVariantOf(dlt, "x.dlt", buildDltMessage()) == dlt, "its variant splits the records");
}

@("variantByLines: of the text formats, but the one whose columns the log tells; not of DLT nor of an unknown id")
unittest
{
    foreach (id; ["logcat", "syslog", "dmesg", "access-log"])
        assert(variantByLines(id), id);
    foreach (id; ["dlt", "pcap", "custom-text", "nope", ""])
        assert(!variantByLines(id), id);
}

@("choiceFor: an unknown format id is an unreadable-format error")
unittest
{
    auto e = collectException!FormatException(choiceFor("nope", "x.log", cast(const(ubyte)[]) "a\n"));
    assert(e !is null && e.kind == FormatException.Kind.unreadable);
}

@("formatInfo: every format has a unique id and a three-letter badge")
unittest
{
    import std.ascii : isUpper, isDigit;
    import std.algorithm.searching : all;

    string[] ids;
    foreach (detector; detectors())
    {
        const info = detector.info;
        assert(info.id.length && info.name.length, info.id);
        assert(info.shortName.length == 3 && info.shortName.all!(c => isUpper(c) || isDigit(c)), info.shortName);
        foreach (id; ids)
            assert(id != info.id, "duplicate id " ~ id);
        ids ~= info.id;
        assert(formatInfo(info.id) == info);
    }
    assert(formatInfo("no-such-format") == FormatInfo.init);
}

@("formatInfos: every format, each once")
unittest
{
    import std.algorithm : canFind, count, map;
    import std.array : array;
    import formats.dlt.format : dltFormatInfo;
    import formats.plain_text : plainTextFormatInfo;

    const ids = formatInfos().map!(f => f.id).array;
    assert(ids.canFind(dltFormatInfo.id));
    assert(ids.canFind(plainTextFormatInfo.id));
    assert(ids.length == detectors().length);
    foreach (detector; detectors())
        assert(ids.count(detector.info.id) == 1, detector.info.id);
}

@("formatColumns: the columns of all the variants of a format, Payload last")
unittest
{
    import std.algorithm : count, map;
    import std.array : array;
    import formats.logcat : logcatFormatInfo;
    import formats.syslog.syslog : syslogFormatInfo;

    // Brief has no time and no thread: the columns of Threadtime are kept in their place
    assert(formatColumns(logcatFormatInfo.id).map!(c => c.id).array
            == ["time", "pid", "tid", "level", "tag", "payload"]);

    const syslog = formatColumns(syslogFormatInfo.id).map!(c => c.id).array;
    assert(syslog[$ - 1] == "payload");
    foreach (id; ["time", "host", "app", "pid", "msgid", "level", "data"])
        assert(syslog.count(id) == 1, id);

    assert(formatColumns("no-such-format") is null);
}

@("formatColumns: every format has Payload last, and its ids are unique")
unittest
{
    import std.algorithm : count, map;
    import log_core.log_format : ColumnKind;

    foreach (info; formatInfos())
    {
        const columns = formatColumns(info.id);
        assert(columns.length && columns[$ - 1].kind == ColumnKind.Payload, info.id);
        foreach (column; columns)
            assert(columns.map!(c => c.id).count(column.id) == 1, info.id ~ ": " ~ column.id);
    }
}

@("formatColumns: a duration is a length of time or a time since boot, never a date")
unittest
{
    import log_core.log_format : ColumnKind;
    import log_core.log_message : TimeKind;

    foreach (info; formatInfos())
        foreach (column; formatColumns(info.id))
            if (column.kind == ColumnKind.Duration)
                assert(column.timeKind == TimeKind.None || column.timeKind == TimeKind.SinceBoot,
                    info.id ~ ": " ~ column.id);
    import std.algorithm.searching : find;

    assert(formatColumns("dlt").find!(c => c.id == "timestamp")[0].timeKind == TimeKind.SinceBoot,
        "the timestamp of DLT: since its ECU started");
}

@("formatColumns: the columns summed up are of a kind that can be, no more than are counted, and of a log with levels")
unittest
{
    import std.algorithm : count;
    import domain.index.statistics_counts : maxStatisticsColumns;
    import log_core.column_lookup : firstLevelColumn;
    import log_core.log_format : ColumnInfo, ColumnKind;

    void check(const(ColumnInfo)[] columns, string which)
    {
        const summed = columns.count!(c => c.inStatistics);
        assert(summed <= maxStatisticsColumns, which);
        assert(summed == 0 || firstLevelColumn(columns) >= 0, which ~ ": nothing is counted without a level");
        foreach (ref column; columns)
            assert(!column.inStatistics || column.kind == ColumnKind.Text || column.kind == ColumnKind.Enum, which ~ ": " ~ column.id);
    }

    foreach (detector; detectors())
    {
        check(formatColumns(detector.info.id), detector.info.id);
        foreach (variant; detector.variants())
            check(detector.create(variant, null).columns, detector.info.id);
    }
}

@("formatColumns: the variants of a format agree on the order of their common columns")
unittest
{
    import std.algorithm : countUntil;
    import std.conv : to;
    import log_core.column_layout : movableIds;

    // One layout serves all the variants: a variant that ordered two columns
    // the other way would get them reordered by the default layout
    foreach (detector; detectors())
    {
        const order = movableIds(formatColumns(detector.info.id));
        foreach (variant; detector.variants())
        {
            const ids = movableIds(detector.create(variant, null).columns);
            foreach (i; 1 .. ids.length)
                assert(order.countUntil(ids[i - 1]) < order.countUntil(ids[i]),
                    detector.info.id ~ " variant " ~ variant.to!string ~ ": " ~ ids[i - 1] ~ ", " ~ ids[i]);
        }
    }
}

@("withDescriptions: a FIBEX for a DLT log, none for an empty path, null for a format that takes none")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, textPdu;
    import formats.dlt.format : DltFormat;
    import formats.plain_text : PlainTextFormat;
    import std.exception : assertThrown;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_tracy_registry_fibex_test.xml");
    write(path, fibexOf(textPdu("P_T", "x"), logFrame("ID_1", "APP1", "CON1", "P_T")));
    scope (exit)
        remove(path);

    assert(takesDescriptions(new DltFormat()) && !takesDescriptions(new PlainTextFormat()));
    auto described = cast(DltFormat) withDescriptions(new DltFormat(), path);
    assert(described !is null && described.fibex !is null && described.fibex.length == 1);
    assert((cast(DltFormat) withDescriptions(described, "")).fibex is null);
    assert(withDescriptions(new PlainTextFormat(), path) is null);
    assertThrown!TrTextException(withDescriptions(new DltFormat(), path ~ ".missing"));
}

@("withDescriptions: SOME/IP services for a packet capture and a DLT log; a file of nothing the format decodes by is refused")
unittest
{
    import std.algorithm : canFind;
    import formats.dlt.fibex : fibexOf, logFrame, textPdu;
    import formats.dlt.format : DltFormat;
    import formats.pcap.capture : CaptureKind, CaptureSettings;
    import formats.pcap.format : PcapFormat;
    import formats.someip.testing_utils;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const services = buildPath(tempDir(), "log_tracy_registry_services_test.xml");
    write(services, someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1, ""))), ""));
    const messages = buildPath(tempDir(), "log_tracy_registry_messages_test.xml");
    write(messages, fibexOf(textPdu("P_T", "x"), logFrame("ID_1", "APP1", "CON1", "P_T")));
    const empty = buildPath(tempDir(), "log_tracy_registry_empty_test.xml");
    write(empty, fibexOf("", ""));
    scope (exit)
    {
        remove(services);
        remove(messages);
        remove(empty);
    }

    auto capture = new PcapFormat(CaptureSettings(CaptureKind.pcap));
    assert(takesDescriptions(capture));
    auto described = cast(PcapFormat) withDescriptions(capture, services);
    assert(described !is null && described.services.length == 1);
    assert((cast(PcapFormat) withDescriptions(described, "")).services is null);
    auto none = cast(TrTextException) collectException(withDescriptions(capture, messages));
    assert(none !is null && none.msg.canFind(messages) && none.msg.canFind("SOME/IP") && !none.msg.canFind("DLT"),
        "a capture is decoded by SOME/IP services only: " ~ (none is null ? "" : none.msg));

    auto dlt = cast(DltFormat) withDescriptions(new DltFormat(), services);
    assert(dlt !is null && dlt.fibex.length == 0 && dlt.services.length == 1, "SOME/IP of network traces only");
    auto dropped = cast(DltFormat) withDescriptions(dlt, "");
    assert(dropped.fibex is null && dropped.services is null, "dropped: both parts");
    auto both = cast(DltFormat) withDescriptions(new DltFormat(), messages);
    assert(both.fibex.length == 1 && both.services.length == 0);
    auto nothing = cast(TrTextException) collectException(withDescriptions(new DltFormat(), empty));
    assert(nothing !is null && nothing.msg.canFind(empty) && nothing.msg.canFind("SOME/IP")
        && nothing.msg.canFind("DLT"), "both kinds named: " ~ (nothing is null ? "" : nothing.msg));
}

@("withDescriptions: a folder with a file cut short: the others are taken, nothing of that one")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.pcap.capture : CaptureKind, CaptureSettings;
    import formats.pcap.format : PcapFormat;
    import formats.someip.testing_utils;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    const folder = buildPath(tempDir(), "log_tracy_registry_folder_test");
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "b.xml"), someipFibex(serviceInterface("Good", 1, 1, methods(method("m", 1, "")))));
    const cut = someipFibex(serviceInterface("Cut", 2, 1, methods(method("m", 1, ""))));
    write(buildPath(folder, "a.xml"), cut[0 .. $ - 20]);

    TrText leftOut;
    auto capture = cast(PcapFormat) withDescriptions(new PcapFormat(CaptureSettings(CaptureKind.pcap)), folder, null, &leftOut);
    assert(capture !is null && capture.services.length == 1 && !leftOut.empty);
    auto dlt = cast(DltFormat) withDescriptions(new DltFormat(), folder, null, &leftOut);
    assert(dlt !is null && dlt.services.length == 1 && !leftOut.empty);
}

@("withDescriptions: a folder of nothing the format decodes by is told so, the file left out beside as what may be why")
unittest
{
    import formats.pcap.capture : CaptureKind, CaptureSettings;
    import formats.pcap.format : PcapFormat;
    import formats.someip.testing_utils : someipFibex;
    import std.algorithm : canFind;
    import std.exception : collectException;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    const folder = buildPath(tempDir(), "log_tracy_registry_nothing_test");
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.xml"), "<dltfilter/>");
    write(buildPath(folder, "b.xml"), someipFibex(""));
    auto e = cast(TrTextException) collectException(withDescriptions(new PcapFormat(CaptureSettings(CaptureKind.pcap)), folder));
    assert(e !is null && e.msg.canFind("no descriptions of SOME/IP services") && e.msg.canFind("a.xml"), e is null ? "" : e.msg);
}

@("withDescriptions: stopped, null without an error")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, textPdu;
    import formats.dlt.format : DltFormat;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_tracy_registry_fibex_stop_test.xml");
    write(path, fibexOf(textPdu("P_T", "x"), logFrame("ID_1", "APP1", "CON1", "P_T")));
    scope (exit)
        remove(path);
    assert(withDescriptions(new DltFormat(), path, () => true) is null);
    assert(withDescriptions(new DltFormat(), path, () => false) !is null);
}

@("detectFormat, createFormat: pcap and pcapng are packet captures, other logs are not")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import formats.pcap.format : PcapFormat, pcapFormatInfo;
    import formats.pcap.testing_utils : interfaceDescription, pcapHeader, sectionHeader;

    foreach (data; [pcapHeader(), pcapHeader(113, true, true), sectionHeader() ~ interfaceDescription()])
    {
        FormatChoice choice;
        assert(cast(PcapFormat) detectFormat("capture", data, choice) !is null);
        assert(choice.id == pcapFormatInfo.id && cast(PcapFormat) createFormat(choice, data) !is null);
    }
    assert(detectedFormatId("x.pcap", buildDltMessage()) != pcapFormatInfo.id);
    assert(detectedFormatId("x.pcap", cast(const(ubyte)[]) "notes\n") != pcapFormatInfo.id);
}

// ─── The contract of TimedFormat ────────────────────────────────────────────

version (unittest)
{
    import log_core.log_message : TimeKind;

    //! Records of a format and variant: lines with a time, lines with none or of another
    //! kind, continuation lines; a text one is read in UTF-16 too
    private struct TimedSample
    {
        string id; // of the detector
        int variant;
        const(ubyte)[] data;
        string lineTemplate; // of a TemplateDetector
    }

    private TimedSample[] timedSamples()
    {
        import formats.access_log : AccessLogFormat, accessLogFormatInfo;
        import formats.can.candump : candumpFormatInfo;
        import formats.can.vector_asc : ascFormatInfo;
        import formats.custom_text.format : customTextFormatInfo;
        import formats.dlt.format : DltDetector, dltFormatInfo;
        import formats.dlt.testing_utils : buildDltMessage, BuildV2, sampleV2Message, storageV2;
        import formats.dmesg : DmesgFormat, dmesgFormatInfo;
        import formats.logcat : LogcatFormat, logcatFormatInfo;
        import formats.pcap.format : PcapDetector, pcapFormatInfo;
        import formats.pcap.testing_utils : enhancedPacket, interfaceDescription, pcapHeader, pcapRecord,
            sectionHeader, simplePacket;
        import formats.syslog.syslog : SyslogFormat, syslogFormatInfo;

        alias Kind = SyslogFormat.Kind;
        const(ubyte)[] text(string s) => cast(const(ubyte)[]) s;

        TimedSample[] all;
        all ~= TimedSample(logcatFormatInfo.id, LogcatFormat.Variant.Threadtime,
            text("11-03 14:22:01.123  1234  1250 I Tag: no year\n--------- beginning of main\n12-03 14:22:01.123  1234  1250 I Tag: a month\n"
                ~ "12-04 14:22:01.123  1234  1250 I Tag: a day\n"
                ~ "2026-11-03 14:22:01.123  1234  1250 W Tag: a year\n"
                // Lines of a time whose rest decode doesn't take: plain text, of no time
                ~ "11-03 14:22:01.123  12a4  1250 I Tag: a pid not a number\n"
                ~ "11-03 14:22:01.123  1234  1250 X Tag: no level\n"
                ~ "11-03 14:22:01.123  1234  1250 I no tag ends\n"
                ~ "11-03 14:22:01.123\n13-03 14:22:01.123  1234  1250 I Tag: no month\n"
                ~ "02-30 14:22:01.123  1234  1250 I Tag: no day\n11-03 24:22:01.123  1234  1250 I Tag: no hour\n"
                // Times of other widths than the usual one
                ~ "11-03 14:22:01.1234567  1234  1250 I Tag: a long fraction\n"
                ~ "11-03 14:22:01  1234  1250 I Tag: no fraction\n11-03  14:22:01.5 1 2 D T:x\n"
                ~ "11-03 14:22:01.123 1234 1250 I Tag:\n"));
        all ~= TimedSample(logcatFormatInfo.id, LogcatFormat.Variant.ThreadtimeYear,
            text("2026-11-03 14:22:01.123  1234  1250 I Tag: a year\n--------- beginning of main\n"
                ~ "11-03 14:22:01.123  1234  1250 W Tag: no year\n"));
        all ~= TimedSample(dmesgFormatInfo.id, DmesgFormat.Variant.Monotonic,
            text("[    3.141592] usb 1-1: new\n<6>[    4.5] x\nno time\n"));
        all ~= TimedSample(dmesgFormatInfo.id, DmesgFormat.Variant.Decoded,
            text("kern  :info  : [    0.000001] Linux version 6.1\nno time\n"));
        all ~= TimedSample(dmesgFormatInfo.id, DmesgFormat.Variant.WallClock,
            text("[Tue Nov  3 14:22:01 2026] eth0: link up\nno time\n"));
        all ~= TimedSample(dmesgFormatInfo.id, DmesgFormat.Variant.Raw,
            text("<6>[    0.000001] Linux version\n<30>[    4.5] systemd[1]: x\n[    5.0] no prefix\n"));
        all ~= TimedSample(dmesgFormatInfo.id, DmesgFormat.Variant.Kmsg,
            text("6,1,100,-;first\n SUBSYSTEM=usb\n DEVICE=c189:1\n6,2,200,-;second\nno time\n"
                ~ "6,3,300,-\n SUBSYSTEM=a;b\n")); // a header without its ';': none in a continuation line counts
        foreach (priority; [false, true])
        {
            const pri = priority ? "<34>" : "";
            all ~= TimedSample(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.Bsd, priority),
                text(pri ~ "Nov  3 14:22:01 host sshd[812]: a\n" ~ pri ~ "Nov 03 14:22:01.123456 host systemd[1]: b\n"
                    ~ pri ~ "Dec  3 14:22:01 host a: x\n" ~ pri ~ "Dec 4 14:22:01 host a: x\n" ~ pri ~ "Dec 13 14:22:01 host a: x\n"
                    ~ pri ~ "Dec   1 14:22:01 host a: x\n" ~ pri ~ "Dec   2 14:22:01 host a: x\n"
                    ~ pri ~ "Dec    1 14:22:01 host a: x\n" ~ pri ~ "Dec    2 14:22:01 host a: x\n"
                    ~ "no time\n"));
            all ~= TimedSample(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.Iso, priority),
                text(pri ~ "2026-11-03T14:22:01.123456+01:00 host app[1]: a zone\n" ~ pri
                    ~ "2026-11-03T14:22:01 host app: no zone\nno time\n"));
            all ~= TimedSample(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.IsoLocal, priority),
                text(pri ~ "2026-11-03T14:22:01.123456 host app[1]: no zone\n" ~ pri
                    ~ "2026-11-03T14:22:01+01:00 host app: a zone\nno time\n"));
            all ~= TimedSample(syslogFormatInfo.id, SyslogFormat.variantOf(Kind.Rfc5424, priority),
                text("<34>1 2026-11-03T22:14:15Z host su 77 - - failed\n<14>1 2026-11-03T22:14:15.5+02:00 host app - - -\n"
                    ~ "no time\n"));
        }
        const request = `127.0.0.1 - frank [10/Oct/2026:13:55:36 -0700] "GET / HTTP/1.0" `;
        all ~= TimedSample(accessLogFormatInfo.id, AccessLogFormat.Variant.Common,
            text(request ~ "200 2326\n" ~ request ~ "abc 2326\nno time\n"));
        all ~= TimedSample(accessLogFormatInfo.id, AccessLogFormat.Variant.Combined,
            text(request ~ `200 2326 "http://a/" "agent"` ~ "\n" ~ request ~ "200 2326\nno time\n"));
        all ~= TimedSample(candumpFormatInfo.id, 0,
            text("(1762179721.123456) can0 123#DEADBEEF\n(1762179721.2) can0 7FF#\nno time\n"));
        all ~= TimedSample(ascFormatInfo.id, 0, text("date Tue Nov 3 02:22:01.123 pm 2026\nbase hex  timestamps absolute\n"
                ~ "   0.000000 Start of measurement\n   0.001234 1  123  Rx   d 1 00\n"));
        all ~= TimedSample(ascFormatInfo.id, 0, text("base hex  timestamps absolute\n   0.001234 1  123  Rx   d 1 00\n"));

        all ~= TimedSample(customTextFormatInfo.id, 0, text("no record yet\n2026-11-03 14:22:01.5 INFO net: a\n"
                ~ "goes on\n2026-11-03 14:22:02 it breaks the template\n2026-11-03 14:22:03Z WARN net: a zone\n"),
            "{time:ymd} {level} {word}: {rest}");
        all ~= TimedSample(customTextFormatInfo.id, 0, text("no record yet\n23:59:59.5 a\ngoes on\n00:00:02 b\n"),
            "{time:clock} {rest}");
        const storage = storageV2("STOR", 1_700_000_000, 5_000);
        BuildV2 utc, zero;
        utc.seconds = 1_800_000_000;
        utc.nanoseconds = 250_000_000;
        // A record whose length doesn't cover the headers it announces (an ECU ID it hasn't):
        // the scan skips it, the times of the records around it stay theirs
        const broken = buildDltMessage("ECU1", 2000, 0, 1 << 2);
        all ~= TimedSample(dltFormatInfo.id, 0, buildDltMessage() ~ storage ~ utc.bytes() ~ broken ~ storage
                ~ sampleV2Message ~ storage ~ zero.bytes());
        all ~= TimedSample(dltFormatInfo.id, DltDetector.Variant.noStorageHeader,
            utc.bytes() ~ sampleV2Message ~ buildDltMessage()[16 .. $]);
        // The units of time of the captures, and a packet of no time (a simple packet block)
        const frame = cast(const(ubyte)[]) "a frame";
        foreach (data; [
                pcapHeader() ~ pcapRecord(frame, 1_700_000_000, 123_456),
                pcapHeader(1, true, true) ~ pcapRecord(frame, 1_700_000_000, 123_456_789, true),
                sectionHeader() ~ interfaceDescription(1, 9) ~ enhancedPacket(frame, 1_700_000_000_123_456_789)
                    ~ simplePacket(frame),
                sectionHeader() ~ interfaceDescription(1, 0x80 | 10) ~ enhancedPacket(frame, 1024 * 5 + 512),
            ])
            all ~= TimedSample(pcapFormatInfo.id, new PcapDetector().detect("x.pcap", data).variant, data);
        return all;
    }

    //! Asserts that `format` tells the time of every record of `data` as decode gives it
    private void assertTimesAsDecoded(const LogFormat format, const(ubyte)[] data, string what)
    {
        import log_core.column_lookup : firstTimeColumn;

        auto timed = cast(const TimedFormat) format;
        assert(timed !is null, what ~ ": a format with a Time column is a TimedFormat");
        size_t[64] offsets;
        const r = format.scanRecords(data, 0, offsets[], true);
        assert(r.next == data.length, what ~ ": the sample is scanned at once");
        const column = format.columns[firstTimeColumn(format.columns)].timeKind;
        size_t ofColumn; // the records whose time is of the kind of the column
        LogMessage!wchar msg;
        foreach (i, offset; offsets[0 .. r.count])
        {
            import std.conv : text;

            format.decode(msg, format.recordAt(data, offset));
            long ns;
            TimeKind kind;
            const has = timed.timeOf(data, offset, ns, kind);
            const at = text(what, ", record ", i);
            assert(has == (msg.timeKind != TimeKind.None), at ~ ": a time as decode tells it");
            assert(!has || (ns == msg.timeNs && kind == msg.timeKind), at ~ ": the time of decode");
            ofColumn += has && kind == column;
        }
        assert(ofColumn > 0, what ~ ": a time of the kind of the column (another is none to what reads the log by time)");

        const scanTimed = cast(const ScanTimedFormat) format;
        const dated = cast(const DatedFormat) format;
        assert(column != TimeKind.LocalNoDate || scanTimed !is null, what ~ ": the days of its times are counted");
        assert(column != TimeKind.LocalNoYear || scanTimed !is null || dated !is null && dated.givesDateKeys,
            what ~ ": the years of its times are counted");
        size_t[64] again;
        long[64] times;
        if (scanTimed !is null)
            assert(scanTimed.scanTimes(data, 0, again[], times[], true) == r && again[0 .. r.count] == offsets[0 .. r.count]);
        long[ulong] dates; // the day of each key
        ulong[64] keys;
        if (dated !is null)
            dated.dateKeysOf(data, offsets[0 .. r.count], keys[0 .. r.count]);
        foreach (i, offset; offsets[0 .. r.count])
        {
            import utils.time_steps : floorDiv;

            long ns;
            TimeKind kind;
            const has = timed.timeOf(data, offset, ns, kind);
            if (scanTimed !is null)
                assert(times[i] == (has && kind == column ? ns : ScanTimedFormat.noTime),
                    what ~ ": the times found with the records are those of timeOf");
            const key = keys[i];
            assert(dated is null || dated.givesDateKeys || key == 0, what);
            if (key == DatedFormat.noDate)
                assert(!has || kind != column, what ~ ": a time of the column is told to be none");
            else if (key != 0 && has)
                assert(kind == column && dates.require(key, floorDiv(ns, 86_400_000_000_000)) == floorDiv(ns, 86_400_000_000_000),
                    what ~ ": a key of one date and one kind");
        }
        assert(dated is null || !dated.givesDateKeys || dates.length > 2, what ~ ": dates of other days and months with their keys");
    }

    //! Asserts, of `data` cut anywhere, that what `format` gives to read of its last record is that record: found as one
    //! record by the scan, of the time, the level and the fields of the whole one, whose payload goes on from it
    //! @returns whether a line was given to read before its line break
    private bool assertShownAsWhole(const LogFormat format, const(ubyte)[] data, string what)
    {
        import std.algorithm.searching : startsWith;
        import std.conv : text;

        const unfinished = cast(const UnfinishedRecordFormat) format;
        if (unfinished is null || cast(const MarkedFormat) format !is null)
            return false; // of a marked one the store shows whole records only
        bool shown;
        LogMessage!wchar part, whole;
        size_t[64] starts;
        const records = format.scanRecords(data, 0, starts[], true);
        assert(records.next == data.length, what ~ ": more records than the test takes");
        foreach (length; 0 .. data.length + 1)
        {
            const cut = data[0 .. length], at = text(what, ", cut at ", length);
            size_t[64] offsets;
            size_t from;
            for (;;) // to where the scan stops, passing nothing over
            {
                const r = format.scanRecords(cut, from, offsets[], false);
                if (r.count == 0 && r.next == from)
                    break;
                from = r.next;
            }
            const end = from < length ? unfinished.shownEnd(cut, from) : 0;
            if (end == 0)
                continue;
            shown |= cut[end - 1] != '\n' && cut[end > 2 ? end - 2 : 0 .. end] != [ubyte('\n'), ubyte(0)]; // UTF-16 too
            assert(end > from && end <= length, at);
            assert(starts[0 .. records.count].canFind(from), at ~ ": a record starts there");
            const r = format.scanRecords(cut[0 .. end], from, offsets[], true);
            assert(r.count == 1 && offsets[0] == from && r.next == end, at ~ ": one record");
            assert(format.decode(part, format.recordAt(cut[0 .. end], from)), at);
            assert(format.decode(whole, format.recordAt(data, from)), at);
            assert(part.timeKind == whole.timeKind && (part.timeKind == TimeKind.None || part.timeNs == whole.timeNs), at ~ ": its time");
            assert(part.level == whole.level, at ~ ": its level");
            foreach (ref column; format.columns)
            {
                if (column.field < 0)
                    continue;
                assert(part.hasField(column.field) == whole.hasField(column.field), at ~ ": " ~ column.id);
                if (!part.hasField(column.field))
                    continue;
                if (column.kind == ColumnKind.Text)
                    assert(part.text(column.field) == whole.text(column.field), at ~ ": " ~ column.id);
                else
                    assert(part.number(column.field) == whole.number(column.field), at ~ ": " ~ column.id);
            }
            assert(whole.payloadText.startsWith(part.payloadText), at ~ ": its payload");
        }
        return shown;
    }
}

@("UnfinishedRecordFormat: what a format gives to read of a record cut anywhere is that record, but for the rest of its payload")
unittest
{
    import formats.access_log : accessLogFormatInfo;
    import formats.can.candump : candumpFormatInfo;
    import formats.can.vector_asc : ascFormatInfo;
    import formats.custom_text.format : customTextFormatInfo;
    import log_core.text_encoding : utf16Bytes;
    import std.conv : text;

    foreach (sample; timedSamples())
    {
        const what = text(sample.id, " ", sample.variant);
        auto detector = detectors().filter!(d => d.info.id == sample.id).front;
        auto format = createdBy(detector, FormatChoice(sample.id, sample.variant, TextEncoding.utf8, null, sample.lineTemplate),
            sample.data);
        // The binary ones, and those whose columns the end of a line tells: a payload after them is no end of it
        const waits = cast(TextFormat) format is null
            || [accessLogFormatInfo.id, candumpFormatInfo.id, ascFormatInfo.id].canFind(sample.id);
        assert(assertShownAsWhole(format, sample.data, what) != waits, what ~ (waits
            ? ": shows a record before its end: a format that does is not to be named in `waits`"
            : ": shows nothing of a line before its end: TextFormat.columnsAreFinal, or name it in `waits` with the reason"));
        if (cast(TextFormat) format !is null)
            foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
                assert(assertShownAsWhole(withEncoding(format, encoding), utf16Bytes(cast(string) sample.data, encoding),
                    text(what, " in ", encoding)) != waits, what);
    }
    // Multiline with no time, so in no sample of them
    auto byLevel = FormatChoice(customTextFormatInfo.id);
    byLevel.lineTemplate = "{level} {word}: {rest}";
    assert(assertShownAsWhole(createFormat(byLevel, null), cast(const(ubyte)[]) "INFO net: up\nERROR disk: failed\n at read\n at main\nINFO net: down\n",
        "custom text by its level"));
}

version (unittest)
{
    // A text format, how its lines begin, and what they may go on with
    private struct LinePieces
    {
        FormatChoice choice;
        string[] heads;
        string[] pieces;
        bool waits; // its lines are not shown before their end
    }

    private LinePieces[] linePieces()
    {
        import formats.custom_text.format : customTextFormatInfo;
        import formats.dmesg : DmesgFormat, dmesgFormatInfo;
        import formats.logcat : LogcatFormat, logcatFormatInfo;
        import formats.plain_text : plainTextFormatInfo;
        import formats.syslog.syslog : SyslogFormat, syslogFormatInfo;
        import std.traits : EnumMembers;

        LinePieces[] all;
        all ~= LinePieces(FormatChoice(plainTextFormatInfo.id), [""], ["a", " ", "\r", "\u00E9", "\xE9", "\U0001F600", "]"]);
        string[] tags = ["sshd", "[", "812", "]", ":", " ", "error", "a", "1", "\xEF\xBB\xBF", "\\", `"`, "=", "-", "info"];
        foreach (kind; EnumMembers!(SyslogFormat.Kind))
            all ~= LinePieces(FormatChoice(syslogFormatInfo.id, SyslogFormat.variantOf(kind, true)),
                kind == SyslogFormat.Kind.Rfc5424 ? ["<34>1 2026-11-03T22:14:15Z host su 77 - ", "<34>1 - host su 77 id "]
                    : ["<34>Nov  3 14:22:01 ", "Nov  3 14:22:01 host ", "2026-11-03T14:22:01 ", "2026-11-03T14:22:01Z host "], tags);
        string[] logcat = ["I", "/", "Tag", "(", ")", ":", " ", "12", "x"];
        foreach (variant; EnumMembers!(LogcatFormat.Variant))
            all ~= LinePieces(FormatChoice(logcatFormatInfo.id, variant),
                ["", "I/Tag( 12", "11-03 14:22:01.123  1234  1250 I ", "2026-11-03 14:22:01 1 "], logcat);
        foreach (variant; EnumMembers!(DmesgFormat.Variant))
            all ~= LinePieces(FormatChoice(dmesgFormatInfo.id, variant),
                ["", "<30>", "kern  :err   : [1.5", "<30>[1.5", "6,1,100,", "[Tue Nov  3 14:22:01 2026"],
                ["[", "]", " ", "1", ".5", ";", ",", "-", ":", "a", "<6>"]);
        // Columns that end by what is after them: a sign in a word, a separator that begins a value, a number that goes on
        // `head`: how a line of the template may begin; the random pieces go after it, after it but its last word, or at once
        void byTemplate(string head, string columns, bool waits = false)
        {
            import std.string : lastIndexOf;

            auto choice = FormatChoice(customTextFormatInfo.id);
            choice.lineTemplate = columns ~ "{rest}";
            const space = head.lastIndexOf(' ');
            all ~= LinePieces(choice, ["", head, head, space < 0 ? head : head[0 .. space]],
                ["a", "b", " ", " ", ":", "-", ">", "->", " - ", "|", "[", "]", "\t", ",", "5", "+01", "00", ".5", "E", "INFO", "EEST",
                    "2026", "PM", "UTC", "10:00:01 "], waits);
        }

        byTemplate("a", "{word}: ");
        byTemplate("a:b", "{word} : ");
        byTemplate("a", "{text}{sep:-:}");
        byTemplate("[a] b", "[{word}] {text}{sep:-:}");
        byTemplate("a-", "{word}{sep:-:|}");
        byTemplate("a|b", "{text}|{text}| ");
        byTemplate("a b", "{text} - ");
        byTemplate("1", "{number} ");
        byTemplate("1 -a", "{number}{sep:-:}{word} ");
        byTemplate("a\tb", `{word}\t{text}\t`);
        byTemplate("E", "{level} ");
        byTemplate("E", "{level}: ");
        byTemplate("[E", "[{level}] ");
        byTemplate("a [E] b", "{word} [{level}] {word}: ");
        byTemplate("10:00:00", "{time:clock} ");
        byTemplate("10:00:00", "{time:clock}{sep:-:}");
        byTemplate("10:00:00 a", "{time:clock:12h} {word} ");
        foreach (column; ["{word} ", "{number} ", "{level} "])
            byTemplate("2026-10-24T07:56:46 " ~ (column == "{number} " ? "5" : "E"), "{time:ymd:absolute} " ~ column);
        byTemplate("2026-10-24T07:56:46,a", "{time:ymd:comma},{text}, ");
        byTemplate("[2026-10-24T07:56:46] a", "[{time:ymd}] {word}: ");
        byTemplate("Oct 24 07:56:46 2026 [E", "{time:month:local} [{level}] ");
        byTemplate("Oct 24 07:56:46 a", "{time:month} {word} ");
        byTemplate("Oct 24 07:56:46] a", "{time:month:local}] {word} ");
        // No space before the rest, or more than one sign to look at past a space
        byTemplate("a", "{word}:", true);
        byTemplate("Oct 24 07:56:46 PST 2", "{time:month:local}{sep:-:}PST ", true);
        byTemplate("a ->", "{word} -> ", true);
        byTemplate("a -> b", "{word} -> {word} ", true);
        byTemplate("10:00:00", "{time:clock:12h} ", true);
        byTemplate("2026-10-24T07:56:46", "{time:ymd:absolute} ", true);
        byTemplate("2026-10-24T07:56:46", "{time:ymd:absolute}{sep:-:}", true);
        foreach (column; ["", "{word} ", "{level} "])
            byTemplate("Oct 24 07:56:46 INFO", "{time:month:local} " ~ column, true);
        return all;
    }
}

@("TextFormat.columnsAreFinal: lines of any pieces, cut anywhere, are shown as they are read whole")
unittest
{
    import std.conv : text;
    import std.random : Mt19937, uniform;

    Mt19937 random;
    random.seed(1);
    foreach (of; linePieces())
    {
        auto format = createFormat(of.choice, null);
        size_t shown;
        foreach (_; 0 .. 400)
        {
            string data;
            foreach (line; 0 .. uniform(1, 3, random))
            {
                data ~= of.heads[uniform(0, $, random)];
                foreach (piece; 0 .. uniform(0, 12, random))
                    data ~= of.pieces[uniform(0, $, random)];
                data ~= "\n";
            }
            shown += assertShownAsWhole(format, cast(const(ubyte)[]) data, text(of.choice.id, " ", of.choice.variant, " ",
                of.choice.lineTemplate, " of ", [data]));
        }
        assert((shown == 0) == of.waits, text(of.choice, of.waits ? ": shows a line before its end" : ": no line shown before its end"));
    }
}

@("TextFormat.columnsAreFinal: a line is shown as soon as its columns are told")
unittest
{
    import formats.custom_text.format : customTextFormatInfo;
    import formats.dmesg : DmesgFormat, dmesgFormatInfo;
    import formats.logcat : LogcatFormat, logcatFormatInfo;
    import formats.plain_text : plainTextFormatInfo;
    import formats.syslog.syslog : SyslogFormat, syslogFormatInfo;

    // `waits` is not shown, `shown` is
    static void check(FormatChoice choice, string waits, string shown)
    {
        const format = cast(const UnfinishedRecordFormat) createFormat(choice, null);
        assert(format.shownEnd(cast(const(ubyte)[]) waits, 0) == 0, waits);
        assert(format.shownEnd(cast(const(ubyte)[]) shown, 0) == shown.length, shown);
    }

    FormatChoice custom(string lineTemplate)
    {
        auto choice = FormatChoice(customTextFormatInfo.id);
        choice.lineTemplate = lineTemplate;
        return choice;
    }

    const bsd = FormatChoice(syslogFormatInfo.id, SyslogFormat.variantOf(SyslogFormat.Kind.Bsd, false));
    check(FormatChoice(plainTextFormatInfo.id), "", "l");
    check(bsd, "Nov  3 14:22:01 host sshd[812]: ", "Nov  3 14:22:01 host sshd[812]: d");
    check(bsd, "Nov  3 14:22:01 host message", "Nov  3 14:22:01 host message ");
    check(bsd, "Nov  3 14:22:01 sshd[812]:error:", "Nov  3 14:22:01 sshd[812]: error:");
    check(FormatChoice(syslogFormatInfo.id, SyslogFormat.variantOf(SyslogFormat.Kind.Rfc5424, true)),
        "<34>1 2026-11-03T22:14:15Z host su 77 - - ", "<34>1 2026-11-03T22:14:15Z host su 77 - - f");
    check(FormatChoice(logcatFormatInfo.id, LogcatFormat.Variant.Threadtime), "11-03 14:22:01.123  1  2 I Tag:",
        "11-03 14:22:01.123  1  2 I Tag: ");
    check(FormatChoice(logcatFormatInfo.id, LogcatFormat.Variant.Brief), "I/Tag( 1)", "I/Tag( 1):");
    check(FormatChoice(dmesgFormatInfo.id, DmesgFormat.Variant.Monotonic), "[    3.14", "[    3.14]");
    check(FormatChoice(dmesgFormatInfo.id, DmesgFormat.Variant.Kmsg), "6,1,100,-", "6,1,100,-;");
    check(custom("{time:ymd} {level} {word}: {rest}"), "2026-11-03 14:22:01 INFO net: ", "2026-11-03 14:22:01 INFO net: u");
    check(custom("{time:ymd:absolute} [{level}] {rest}"), "2026-11-03 14:22:01Z [INFO]", "2026-11-03 14:22:01Z [INFO] u");
    check(custom(null), "", "t");
}

@("TimedFormat: a joined message of DLT has the time of its first part, as decodeParts gives it")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : argument, BuildV1, bytesOf;

    ubyte[] part(string text, ubyte counter, uint seconds)
    {
        BuildV1 r;
        r.counter = counter;
        r.storageSeconds = seconds;
        r.numberOfArguments = 1;
        r.payload = argument(0x200, bytesOf(cast(ushort)(text.length + 1)) ~ cast(const(ubyte)[]) text ~ cast(ubyte) 0);
        return r.bytes();
    }

    auto format = new DltFormat();
    const first = part("1/2: he", 1, 1000), second = part("2/2: llo", 2, 2000);
    const data = first ~ second;
    LogMessage!wchar msg;
    assert(format.decodeParts(msg, [format.recordAt(data, 0), format.recordAt(data, first.length)]));
    long ns;
    TimeKind kind;
    assert(format.timeOf(data, 0, ns, kind) && ns == msg.timeNs && kind == msg.timeKind);
    assert(ns == 1000 * 1_000_000_000L, "the first part's");
}

@("TimedFormat: a log whose times are all of one kind is detected with a Time column of that kind")
unittest
{
    import log_core.column_lookup : firstTimeColumn;
    import std.conv : text;

    foreach (sample; timedSamples())
    {
        auto detector = detectors().filter!(d => d.info.id == sample.id).front;
        auto format = createdBy(detector, FormatChoice(sample.id, sample.variant, TextEncoding.utf8, null, sample.lineTemplate),
            sample.data);
        if (cast(TextFormat) format is null || sample.lineTemplate.length)
            continue; // a record of a binary format is no log by itself; a template tells its own column
        size_t[64] offsets;
        const r = format.scanRecords(sample.data, 0, offsets[], true);
        LogMessage!wchar msg;
        foreach (offset; offsets[0 .. r.count])
        {
            const record = format.recordAt(sample.data, offset);
            format.decode(msg, record);
            const found = detector.detect("x.log", record);
            if (msg.timeKind == TimeKind.None || found.score == 0)
                continue;
            const columns = detector.create(found.variant, record).columns;
            const at = firstTimeColumn(columns);
            assert(at < columns.length && columns[at].timeKind == msg.timeKind,
                text(sample.id, " ", sample.variant, ": lines as \"", cast(const(char)[]) record, "\" need a variant of their own"));
        }
    }
}

@("TimedFormat: every format with a Time column tells the time of a record as decode gives it")
unittest
{
    import formats.pcap.format : pcapFormatInfo;
    import log_core.text_encoding : utf16Bytes;
    import std.conv : text;

    const samples = timedSamples();
    foreach (detector; detectors())
        foreach (variant; detector.variants())
        {
            const what = text(detector.info.id, " ", variant);
            // The variants of a capture are the settings of its head, over a thousand, read by
            // one class: samples of its units of time stand for them all
            const anyVariant = detector.info.id == pcapFormatInfo.id;
            if (detector.create(variant, null).columns.canFind!(c => c.kind == ColumnKind.Time))
                assert(samples.canFind!(s => s.id == detector.info.id && (anyVariant || s.variant == variant)),
                    what ~ ": no sample");
        }

    foreach (sample; samples)
    {
        const what = text(sample.id, " ", sample.variant);
        auto detector = detectors().filter!(d => d.info.id == sample.id).front;
        auto format = createdBy(detector, FormatChoice(sample.id, sample.variant, TextEncoding.utf8, null, sample.lineTemplate),
            sample.data);
        assertTimesAsDecoded(format, sample.data, what);
        if (cast(TextFormat) format is null)
            continue;
        foreach (encoding; [TextEncoding.utf16le, TextEncoding.utf16be])
            assertTimesAsDecoded(withEncoding(format, encoding), utf16Bytes(cast(string) sample.data, encoding),
                text(what, " in ", encoding));
    }
}
