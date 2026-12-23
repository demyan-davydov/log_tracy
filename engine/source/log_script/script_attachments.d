//! The files sent in a log in a program: log.attachments() lists them, an array of plain objects of JS, one a file
//! in the order of the catalog of the log, each with the fields known of it only (AttachedFile); a log whose format
//! carries no files gives an empty one. log.openAttachment(id), log.openAttachment(id, format) opens a file that is a
//! log as a log of the investigation, its format detected or the one given, as openLog(path) does. The host reads and
//! opens them (AttachmentHost): log_script knows no MCP and no catalog of a document.
module log_script.script_attachments;

import domain.document_id : DocumentId;
import log_script.script_api : guarded, ScriptRun;
import log_script.script_logs : JsLog;
import quickjs_ng;

//! A file sent in a log, as a program gets it: what is not known of it is left out of its object
struct AttachedFile
{
    size_t id; //!< in the catalog of its log
    string name; //!< as the writer gave it: empty if its start is not in the log
    string date; //!< as the writer wrote it, trimmed: empty if none came
    bool sizeKnown; //!< size and packets are known
    ulong size; //!< bytes
    uint packets;
    size_t received; //!< packets come, in turn or not; one that came again isn't counted
    size_t inTurn; //!< packets come from the first one
    string state; //!< sending, complete, incomplete, failed
    size_t firstRecordNumber; //!< the record that opened it
    size_t lastRecordNumber; //!< the last record it took
    bool hasSerial;
    uint serial;
    long error, osError; //!< of the writer: given when state is failed
    string kind; //!< "LZ4 archive": null if unknown
    string logFormat; //!< the id of the format that reads it as a log, a hint: null if none
}

//! The files sent in the logs of a run, as the host reads and opens them. Called on the thread of the script; each
//! may throw a CoreException: badArgument for a log the run has not, or a file it can't open
interface AttachmentHost
{
    //! @returns the files sent in the log `log` found so far, none for a format that carries none; their kinds read
    //!   from their first bytes one after another, given up once `stopped` (the run stops then)
    AttachedFile[] attachments(DocumentId log, scope bool delegate() stopped);

    //! @returns the log the file `file` of the log `log` is, opened for the investigation of the run: its format
    //!   detected (`format` null) or the format of that id. Its bytes are written while `stopped` is false
    DocumentId openAttachment(DocumentId log, size_t file, string format, scope bool delegate() stopped);
}

package Value attachmentsMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_algebra.core_error : badArgument;

    return guarded(context, "attachments", (ref ScriptRun run) {
        enum usage = "log.attachments(): the files sent in the log, an object each";
        if (args.length)
            throw badArgument("attachments", "it takes no arguments", usage);
        if (run.host.attachments is null)
            throw badArgument("attachments", "this run reads no attachments", usage);
        run.host.logs.outline(self.id, "attachments"); // a log the run has not stops the program here
        const files = run.host.attachments.attachments(self.id, () => run.host.stop.requested);
        auto all = context.newArray();
        foreach (i, ref file; files)
            all[i] = fileValue(context, file);
        return all;
    });
}

package Value openAttachmentMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_algebra.core_error : badArgument;
    import log_script.script_api : position, stringOf;

    return guarded(context, "openAttachment", (ref ScriptRun run) {
        enum usage = `log.openAttachment(0): the file 0 of log.attachments() as a log, its format detected; `
            ~ `log.openAttachment(0, "dlt"): in the format of that id`;
        if (run.host.attachments is null)
            throw badArgument("openAttachment", "this run opens no attachments", usage);
        if (args.length < 1 || args.length > 2)
            throw badArgument("openAttachment", "it takes the id of a file and the id of a format", usage);
        const file = position(args[0], "openAttachment", "the id of a file", usage);
        const format = args.length == 2 ? stringOf(run, args, 1, 2, "openAttachment", usage) : null;
        if (args.length == 2 && format.length == 0)
            throw badArgument("openAttachment", "the format is named by its id", usage);
        run.host.logs.outline(self.id, "openAttachment");
        const id = run.host.attachments.openAttachment(self.id, file, format, () => run.host.stop.requested);
        run.host.logs.outline(id, "openAttachment");
        return run.classes.log.wrap(context, JsLog(id));
    });
}

// A file as an object of JS: the fields known of it only
private Value fileValue(ref Context context, in AttachedFile file)
{
    auto item = context.newObject();
    item["id"] = context.make(cast(double) file.id);
    if (file.name.length)
        item["name"] = context.make(file.name);
    if (file.date.length)
        item["date"] = context.make(file.date);
    if (file.sizeKnown)
    {
        item["size"] = context.make(cast(double) file.size);
        item["packets"] = context.make(cast(double) file.packets);
    }
    item["received"] = context.make(cast(double) file.received);
    item["inTurn"] = context.make(cast(double) file.inTurn);
    item["state"] = context.make(file.state);
    item["firstRecordNumber"] = context.make(cast(double) file.firstRecordNumber);
    item["lastRecordNumber"] = context.make(cast(double) file.lastRecordNumber);
    if (file.hasSerial)
        item["serial"] = context.make(cast(double) file.serial);
    if (file.state == "failed")
    {
        item["error"] = context.make(cast(double) file.error);
        item["osError"] = context.make(cast(double) file.osError);
    }
    if (file.kind.length)
        item["kind"] = context.make(file.kind);
    if (file.logFormat.length)
        item["logFormat"] = context.make(file.logFormat);
    return item;
}

version (unittest)
{
    import log_script.script_run : errorOf, numberOf, runScript, ScriptErrorKind, ScriptOutcome, testHost, testStores;
    import std.algorithm.searching : canFind;

    // The files of a test: two in log 1, none in the others; file 0 opens as log 3
    private final class TestAttachments : AttachmentHost
    {
        size_t listed; // the calls of attachments()
        string formatAsked;
        bool stopSeen; // stopped() was asked and was true
        bool stopping; // the run is cancelled while attachments() reads
        bool cancelled; // what the stop of the run reads

        AttachedFile[] attachments(DocumentId log, scope bool delegate() stopped)
        {
            ++listed;
            cancelled = cancelled || stopping;
            stopSeen = stopped();
            if (log != DocumentId(1))
                return null;
            AttachedFile whole = {id: 0, name: "logs/a.tar.lz4", date: "today", sizeKnown: true, size: 7, packets: 3,
                received: 3, inTurn: 3, state: "complete", firstRecordNumber: 1, lastRecordNumber: 6, hasSerial: true, serial: 7,
                kind: "LZ4 archive"};
            AttachedFile headless = {id: 1, received: 1, state: "failed", firstRecordNumber: 7, lastRecordNumber: 7, error: -400,
                osError: 5, logFormat: "dlt"};
            return [whole, headless];
        }

        DocumentId openAttachment(DocumentId log, size_t file, string format, scope bool delegate() stopped)
        {
            import log_algebra.core_error : badArgument;

            formatAsked = format;
            if (log != DocumentId(1) || file != 0)
                throw badArgument("openAttachment", "no such file");
            return DocumentId(3);
        }
    }

    // `code` run over the test logs with the files `files` (null: a host that reads none)
    private ScriptOutcome runFiles(string code, TestAttachments files)
    {
        import core.time : seconds;
        import log_algebra.evaluation : TestEvaluation;
        import log_script.script_stop : ScriptStop;

        auto t = TestEvaluation(testStores());
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds, () => files !is null && files.cancelled));
        host.attachments = files;
        return runScript(code, host);
    }
}

@("attachments: an object a file in order, with the fields known of it only; none of a log without files")
unittest
{
    import std.json : parseJSON;

    auto files = new TestAttachments;
    const listed = runFiles(`return JSON.stringify(openLogById(1).attachments());`, files);
    assert(listed.ok, listed.error.message);
    // the names and values of the fields, in whatever order
    assert(parseJSON(listed.result.text) == parseJSON(`[{"id":0,"name":"logs/a.tar.lz4","date":"today","size":7,`
        ~ `"packets":3,"received":3,"inTurn":3,"state":"complete","firstRecordNumber":1,"lastRecordNumber":6,"serial":7,`
        ~ `"kind":"LZ4 archive"},{"id":1,"received":1,"inTurn":0,"state":"failed","firstRecordNumber":7,`
        ~ `"lastRecordNumber":7,"error":-400,"osError":5,"logFormat":"dlt"}]`), listed.result.text);
    assert(!files.stopSeen, "the run goes on");
    auto stopping = new TestAttachments;
    stopping.stopping = true;
    runFiles(`return openLogById(1).attachments().length;`, stopping);
    assert(stopping.listed == 1 && stopping.stopSeen, "the host is told that the run stops");

    const plain = runFiles(`return openLogById(1).attachments().filter(a => a.state === "complete").length;`, files);
    assert(plain.ok && numberOf(plain) == 1, "an array of JS");
    const none = runFiles(`return openLogById(3).attachments().length;`, files);
    assert(none.ok && numberOf(none) == 0);
}

@("attachments: no arguments; a run whose host reads or opens none refuses")
unittest
{
    auto files = new TestAttachments;
    assert(errorOf(runFiles(`return openLogById(1).attachments(0);`, files)).kind == ScriptErrorKind.badArgument);
    foreach (op, code; ["attachments": `return openLogById(1).attachments();`,
            "openAttachment": `return openLogById(1).openAttachment(0);`])
    {
        const refused = errorOf(runFiles(code, null));
        assert(refused.kind == ScriptErrorKind.badArgument && refused.where == op
            && refused.message.canFind("attachments"), op ~ ": " ~ refused.message);
    }
}

@("openAttachment: the log of a file, its format detected or given; a wrong id or format refused")
unittest
{
    auto files = new TestAttachments;
    const opened = runFiles(`return openLogById(1).openAttachment(0).id();`, files);
    assert(opened.ok && numberOf(opened) == 3 && files.formatAsked is null, opened.error.message);
    const given = runFiles(`return openLogById(1).openAttachment(0, "dmesg").id();`, files);
    assert(given.ok && files.formatAsked == "dmesg");
    const records = runFiles(`return openLogById(1).openAttachment(0).records().count();`, files);
    assert(records.ok && numberOf(records) == 2, "a log with its methods");

    foreach (code; [`openLogById(1).openAttachment();`, `openLogById(1).openAttachment(-1);`,
            `openLogById(1).openAttachment(1.5);`, `openLogById(1).openAttachment("0");`,
            `openLogById(1).openAttachment(0, "");`, `openLogById(1).openAttachment(0, 1);`,
            `openLogById(1).openAttachment(0, "dlt", 2);`])
        assert(errorOf(runFiles(code, files)).kind == ScriptErrorKind.badArgument, code);
    assert(errorOf(runFiles(`openLogById(1).openAttachment(1);`, files)).message == "no such file", "the host's refusal");
}
