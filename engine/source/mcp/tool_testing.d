//! What the tests of the tools over logs share (unittest builds only): a session's logs over
//! a store, the agent scans, its own folder of logs written by the test
//! (ToolFixture); the turn of the agent scans held by a test (TurnHeld); the message of a
//! ToolError (errorOf); how the data of an answer differ from the output schema of a tool (schemaProblems); a string of a program written in a request of JSON by hand (scriptStringInJson).
module mcp.tool_testing;

version (unittest)
{
    import core.time : Duration, msecs, seconds;
    import domain.document_store : DocumentStore;
    import mcp.agent_scans : AgentScans;
    import mcp.findings : Findings;
    import mcp.logs : InvestigationLogs;
    import mcp.tool : ToolResult;
    import domain.document : DocumentState;
    import domain.index.test_store : RingMemory;
    import domain.log_document : LogDocument;
    import log_core.byte_source : ByteSource;
    import log_core.log_format : FormatChoice, LogFormat;
    import mcp.investigation_id : InvestigationId;
    import std.json : JSONType, JSONValue;
    import std.parallelism : TaskPool;
    import utils.parallel_scan : ScanTurns;

    import mcp.store_thread : StoreThread;

    //! The store's thread of a session as a real one is to a caller cancelled: what it asks then is dropped
    //! (StoreUnavailable) before it runs; else run at once, on the calling thread
    final class RefusingWhenCancelled : StoreThread
    {
        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            import mcp.store_thread : StoreUnavailable;

            if (refused !is null && refused())
                throw new StoreUnavailable;
            work();
        }

        void later(void delegate() nothrow work) nothrow
        {
            work();
        }
    }

    //! @returns a DLT log that sends 4 files: an LZ4 file of 7 bytes in 3 packets (record 1); a file whose start is
    //!   not in the log (serial 9, record 7); a whole file of no bytes (record 8); a file of 3 packets of which 2
    //!   came (record 10)
    ubyte[] attachmentsLog(string firstName = "logs/a.tar.lz4")
    {
        import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;

        ubyte[] data = buildDltMessage();
        data ~= VerboseArgs().str("FLST").u32(7).str(firstName).u32(7).str("Mon Nov  3 10:19:51 2025\n").u32(3)
            .u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([0x04, 0x22, 0x4D]).str("FLDA").record();
        data ~= buildDltMessage();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(2).raw([0x18, 5, 6]).str("FLDA").record();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(3).raw([7, 0, 0]).str("FLDA").record();
        data ~= VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
        data ~= VerboseArgs(false).str("FLDA").u32(9).u32(5).raw([1]).str("FLDA").record();
        data ~= VerboseArgs().str("FLST").u32(8).str("empty").u32(0).str("today").u32(0).u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLFI").u32(8).str("FLFI").record();
        data ~= VerboseArgs().str("FLST").u32(6).str("part.bin").u32(9).str("today").u32(3).u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLDA").u32(6).u32(1).raw([1, 2, 3]).str("FLDA").record();
        data ~= VerboseArgs().str("FLDA").u32(6).u32(2).raw([4, 5, 6]).str("FLDA").record();
        return data;
    }

    //! @returns a DLT log that sends, in one packet, the file `name`: `inner`, a log of its own
    ubyte[] nestedLog(const(ubyte)[] inner, string name = "inner.dlt")
    {
        import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;

        ubyte[] data = buildDltMessage();
        data ~= VerboseArgs().str("FLST").u32(1).str(name).u32(cast(uint) inner.length).str("today").u32(1)
            .u32(4096).str("FLST").record();
        data ~= VerboseArgs().str("FLDA").u32(1).u32(1).raw(inner).str("FLDA").record();
        data ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
        return data;
    }

    //! The parts of a session the tools run over, and a folder for its logs
    struct ToolFixture
    {
        DocumentStore store;
        InvestigationLogs logs;
        AgentScans scans;
        Findings findings; // of the logs: those whose copies stay (InvestigationLogs)
        string folder;
        string attachments; // where the files sent in logs opened as logs are written: in `folder`
        GrowingSources growing; // the logs over a source in memory: opened over these, not the file

        //! The investigation the logs of the fixture are opened for: an investigation of no session's investigations,
        //! so a program takes them by id as it takes a log of another investigation (openLogById)
        enum InvestigationId owner = InvestigationId(1_000_000);

        //! @param name - names the folder of the logs, apart from other tests
        //! @param thread - the store's thread of its session; null: one that runs every work at once
        static ToolFixture make(string name, StoreThread thread = null)
        {
            import domain.document : Document;
            import domain.log_document : LogDocument;
            import log_core.log_format : ChoiceOrigin;
            import mcp.store_thread : DirectStoreThread;
            import std.conv : to;
            import std.file : mkdirRecurse, tempDir;
            import std.path : buildPath;
            import std.process : thisProcessID;

            import mcp.attachment_files : AttachmentFiles;

            ToolFixture f;
            f.folder = buildPath(tempDir, "mcp_" ~ name ~ "_test_" ~ thisProcessID.to!string);
            mkdirRecurse(f.folder);
            auto files = new AttachmentFiles(buildPath(f.folder, "attachments"), thisProcessID, 0);
            f.attachments = files.folder;
            f.store = new DocumentStore;
            f.findings = new Findings;
            auto growing = new GrowingSources;
            f.growing = growing;
            f.logs = new InvestigationLogs(f.store, thread !is null ? thread : new DirectStoreThread, (string path, FormatChoice choice, ChoiceOrigin origin) {
                import formats.plain_text : PlainTextFormat;

                if (auto source = path in growing.byPath)
                    return cast(Document) new GrowingDocument(*source, growing.formats.get(path, null));
                if (auto ring = path in growing.rings)
                    return cast(Document) new LogDocument(*ring, growing.streamFormat !is null
                        ? growing.streamFormat : new PlainTextFormat(), 1); // a trim cuts by a byte
                return cast(Document) new LogDocument(path, choice, origin);
            }, null, null, files, &f.findings.namesFile);
            f.scans = new AgentScans(2);
            return f;
        }

        void close()
        {
            import std.file : rmdirRecurse;

            scans.finish();
            store.closeAll();
            rmdirRecurse(folder);
        }

        //! @returns the id of the log `name` of `bytes`, opened and loaded
        uint open(string name, const(ubyte)[] bytes)
        {
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, name);
            write(path, bytes);
            const id = logs.open(path, null, owner).id.toInt;
            waitLoaded(id);
            return id;
        }

        //! Waits, 3 s at most, until the log `id` is loaded: its load is followed by the events of the store, which
        //!   nothing dispatches in a test but this (a program's log.waitLoaded() would wait in vain)
        void waitLoaded(uint id)
        {
            import core.thread : Thread;
            import core.time : MonoTime;

            const deadline = MonoTime.currTime + 3000.msecs;
            while (!logs.info(id).state.loaded && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
        }

        //! @returns the id of the log `name` of `bytes`, opened, loaded and complete: every
        //!   record of its bytes is found (DocumentState.complete), so the files sent in it
        //!   without their end are incomplete, not still sending
        uint openComplete(string name, const(ubyte)[] bytes)
        {
            import core.thread : Thread;
            import core.time : MonoTime;

            const id = open(name, bytes);
            const deadline = MonoTime.currTime + 3000.msecs;
            while (!logs.info(id).state.complete && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            assert(logs.info(id).state.complete);
            return id;
        }

        //! Appends `bytes` to the file of the log `id` and waits, 5 s at most, until its `records` records are there. The
        //!   log holds the file open: Windows writes to it only by File
        void grow(uint id, const(ubyte)[] bytes, size_t records)
        {
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.stdio : File;

            const before = logs.info(id);
            File(before.path, "ab").rawWrite(bytes);
            const deadline = MonoTime.currTime + 5.seconds;
            while (logs.info(id).state.records < before.state.records + records && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            assert(logs.info(id).state.records == before.state.records + records);
        }

        //! @returns the id, as text, of a text log of `lines` lines: "line <i> of the test log"
        string openText(size_t lines)
        {
            import std.conv : to;

            return open("text.log", cast(const(ubyte)[]) testLines(lines)).to!string;
        }

        //! @returns the id, as text, of a text log of `lines` lines indexed, its load not ended
        //!   yet (the store isn't pumped for the event that ends it)
        string openLoading(size_t lines)
        {
            return openLoading("loading.log", cast(const(ubyte)[]) testLines(lines), lines);
        }

        //! @returns the id, as text, of the log `name` of `bytes`, its `records` indexed, its
        //!   load not ended yet
        string openLoading(string name, const(ubyte)[] bytes, size_t records)
        {
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.conv : to;
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, name);
            write(path, bytes);
            const id = logs.open(path, null, owner).id.toInt;
            const deadline = MonoTime.currTime + 3000.msecs;
            while (logs.info(id).state.records < records && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(!logs.info(id).state.loaded);
            return id.to!string;
        }

        //! @returns the id, as text, of a text log of `lines` lines (testLines) whose load is
        //!   not over: grow() writes more of it, endLoad() ends its load
        string openGrowing(size_t lines)
        {
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.conv : to;
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, "growing.log");
            write(path, ""); // there for open(): the document reads the source
            auto source = new GrowingSource(1 << 20);
            source.write(testLines(lines));
            growing.byPath[path] = source;
            const id = logs.open(path, null, owner).id.toInt;
            waitRecords(id, lines);
            return id.to!string;
        }

        //! @returns the id of a log of `bytes`, `records` records of `format`, whose load is not over (as openGrowing)
        uint openGrowing(const(ubyte)[] bytes, size_t records, LogFormat format)
        {
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, "growing.dlt");
            write(path, "");
            auto source = new GrowingSource(1 << 20);
            source.write(cast(string) bytes.idup);
            growing.byPath[path] = source;
            growing.formats[path] = format;
            const id = logs.open(path, null, owner).id.toInt;
            waitRecords(id, records);
            return id;
        }

        //! @returns the id, as text, of a stream of `lines` lines (testLines), loaded: it keeps
        //!   every record until trimStream(); as any stream, it has no time summary
        string openStream(size_t lines)
        {
            return openStream(cast(const(ubyte)[]) testLines(lines), lines);
        }

        //! ditto, of `bytes` that are `records` records of `format` (plain text if null)
        string openStream(const(ubyte)[] bytes, size_t records, LogFormat format = null)
        {
            import std.conv : to;
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, "stream.log");
            write(path, ""); // there for open(): the document reads the ring
            auto ring = new RingMemory(1 << 20);
            ring.write(bytes);
            growing.rings[path] = ring;
            growing.streamFormat = format;
            const id = logs.open(path, null, owner).id.toInt;
            waitStream(id, records);
            return id.to!string;
        }

        //! @returns the id, as text, of a stream of `lines` lines (testLines) in its first pass: its records indexed,
        //!   what it had at first not yet loaded (the store isn't pumped for the event that ends it)
        string openStreamLoading(size_t lines)
        {
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.conv : to;
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, "stream.log");
            write(path, "");
            auto ring = new RingMemory(1 << 20);
            ring.write(cast(const(ubyte)[]) testLines(lines));
            growing.rings[path] = ring;
            growing.streamFormat = null;
            const id = logs.open(path, null, owner).id.toInt;
            const deadline = MonoTime.currTime + 3000.msecs;
            while (logs.info(id).state.records < lines && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(!logs.info(id).state.loaded && logs.info(id).state.records == lines);
            return id.to!string;
        }

        //! @brief Writes the lines [first, end) of testLines to the stream `id` and waits for them
        //! to be records
        void growStream(string id, size_t first, size_t end)
        {
            growStream(id, cast(const(ubyte)[]) testLines(first, end), end);
        }

        //! ditto, `bytes`: the stream has `records` records then
        void growStream(string id, const(ubyte)[] bytes, size_t records)
        {
            import std.conv : to;

            growing.rings[logs.info(id.to!uint).path].write(bytes);
            waitStream(id.to!uint, records);
        }

        private void waitStream(uint id, size_t records)
        {
            import core.thread : Thread;
            import core.time : MonoTime;

            const deadline = MonoTime.currTime + 3000.msecs;
            while (!(logs.info(id).state.loaded && logs.info(id).state.records == records)
                && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            assert(logs.info(id).state.loaded && logs.info(id).state.records == records);
        }

        //! @brief Has the ring of the stream `id` (openStream) let the records before `first` go
        //! (every one for their number, if enough bytes of no record follow them): its document
        //! trims the head itself. No lease may hold them (askStreamRoom). It trims no more after
        //! @returns the first record left
        size_t trimStream(string id, size_t first)
        {
            import std.conv : to;

            const log = id.to!uint;
            limitStream(id, first, () => logs.info(log).state.firstRecord >= first);
            return logs.info(log).state.firstRecord;
        }

        //! @brief Has the ring of the stream `id` need the room of the records before `first`
        //! while a lease holds some: the leases are asked for it, and what they hold stays
        //! @param held - checked after: a lease still holds them. False when another thread lets its
        //!   leases go as soon as they are asked: the ring may have cut them by then. Either way
        //!   the leases were asked
        void askStreamRoom(string id, size_t first, bool held = true)
        {
            import std.conv : to;

            const info = logs.info(id.to!uint);
            // A lease taken once it is asked begins past it, or at the last record, asked too
            bool asked()
            {
                auto lease = store.doc(info.id).leaseRecords();
                return lease.records.first >= first || lease.records.yields;
            }

            assert(limitStream(id, first, &asked), "not asked: no lease held the records");
            if (held)
                assert(asked() && logs.info(id.to!uint).state.firstRecord < first, "asked, held by a lease");
        }

        // The stream `id` keeps the bytes from its record `first` on (its number of records: a byte)
        // until `done()`, then every byte again. Returns whether `done()` came before its time
        private bool limitStream(string id, size_t first, scope bool delegate() done)
        {
            import core.atomic : atomicStore;
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.conv : to;

            const info = logs.info(id.to!uint);
            auto ring = growing.rings[info.path];
            size_t limit = 1;
            if (first < info.state.records)
            {
                auto lease = store.doc(info.id).leaseRecords();
                limit = ring.data.length - lease.records.offsetOf(first);
            }
            atomicStore(ring.ringLimit, limit);
            scope (exit)
                atomicStore(ring.ringLimit, 0);
            // Between passes: a pass that runs ends first
            const deadline = MonoTime.currTime + 3000.msecs;
            while (MonoTime.currTime < deadline)
            {
                if (done())
                    return true;
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            return done();
        }

        //! @returns the id, as text, of a stream of one record, gone: none is left
        string openStreamOfNone()
        {
            import formats.dlt.format : DltFormat;
            import formats.dlt.testing_utils : buildDltMessage;
            import log_core.log_message : maxRecordLength;

            auto bytes = buildDltMessage().dup;
            bytes.length += 2 * maxRecordLength + 100; // zeros, no record: the last record goes too
            const id = openStream(bytes, 1, new DltFormat());
            assert(trimStream(id, 1) == 1);
            return id;
        }

        //! @brief Writes the lines [first, end) of testLines to the growing log `id` and waits
        //! for them to be records, its load still not over
        void grow(string id, size_t first, size_t end)
        {
            import std.conv : to;

            foreach (source; growing.byPath)
                source.write(testLines(first, end));
            waitRecords(id.to!uint, end);
        }

        //! @brief Ends the load of the growing log `id`: no more of it comes
        void endLoad(string id)
        {
            import core.thread : Thread;
            import core.time : MonoTime;
            import std.conv : to;

            foreach (source; growing.byPath)
                source.end();
            const deadline = MonoTime.currTime + 3000.msecs;
            while (!logs.info(id.to!uint).state.loaded && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            assert(logs.info(id.to!uint).state.loaded);
        }

        //! @brief The source of the log `id` is lost from now on, as a file whose disk is gone: nothing more of it loads
        void loseSource(uint id)
        {
            import domain.document_id : DocumentId;

            store.doc(DocumentId(id)).giveUp();
            store.dispatchEvents();
            assert(logs.info(id).state.sourceLost);
        }

        //! @brief Waits for the log `id` to have `records` records, its load not over
        void waitRecords(uint id, size_t records)
        {
            import core.thread : Thread;
            import core.time : MonoTime;

            const deadline = MonoTime.currTime + 3000.msecs;
            while (logs.info(id).state.records < records && MonoTime.currTime < deadline)
            {
                store.dispatchEvents(); // a growth is followed from there
                Thread.sleep(1.msecs);
            }
            import std.conv : text;

            assert(logs.info(id).state.records == records && !logs.info(id).state.loaded, text(logs.info(id).state));
        }

        private static string testLines(size_t lines)
        {
            return testLines(0, lines);
        }

        //! @returns the lines [from, to) of the test logs: "line <i> of the test log"
        static string testLines(size_t from, size_t to)
        {
            import std.conv : text;

            string all;
            foreach (i; from .. to)
                all ~= text("line ", i, " of the test log\n");
            return all;
        }
    }

    //! The sources in memory of the logs of a fixture, by their path: of the growing ones and of
    //! the streams
    final class GrowingSources
    {
        GrowingSource[string] byPath;
        LogFormat[string] formats; // of a log of byPath not of plain text
        RingMemory[string] rings;
        LogFormat streamFormat; // of the next stream opened; null: plain text
    }

    //! A log of a GrowingSource: its load is over once its source has ended, not once the
    //! bytes written so far are read (as a growing file's)
    final class GrowingDocument : LogDocument
    {
        private GrowingSource _source;

        //! @param format - of its records; null: plain text
        this(GrowingSource source, LogFormat format = null)
        {
            import formats.plain_text : PlainTextFormat;

            super(source, format !is null ? format : new PlainTextFormat());
            _source = source;
        }

        override DocumentState state()
        {
            auto state = super.state;
            state.loaded = state.loaded && _source.state.ended;
            return state;
        }
    }

    //! The bytes of a log a test writes as it goes: complete once end() is called
    final class GrowingSource : ByteSource
    {
        import core.atomic : atomicLoad, atomicStore;

        private ubyte[] _room;
        private shared size_t _length;
        private shared bool _complete;

        this(size_t room)
        {
            _room = new ubyte[room];
        }

        void write(string text)
        {
            const length = atomicLoad(_length);
            _room[length .. length + text.length] = cast(const(ubyte)[]) text;
            atomicStore(_length, length + text.length);
        }

        void end()
        {
            atomicStore(_complete, true);
        }

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            return _room[0 .. atomicLoad(_length)];
        }

        override bool isStream() const pure nothrow @nogc => false;

        override State state() const nothrow @nogc
        {
            // The flow before the tail (ByteSource.state)
            const flow = atomicLoad(_complete) ? Flow.ended : Flow.expectsMore;
            return State(data.length, flow, Link.online);
        }

        override void close() nothrow @nogc {}
    }

    //! Keeps every place among the runs of the agent scans taken (AgentScans.maxRuns): a program waits to
    //! be admitted, unscanned
    final class TurnHeld
    {
        import core.thread : Thread;

        private shared bool _released;
        private shared size_t _holding;
        private Thread[] _threads;

        this(AgentScans scans)
        {
            import core.atomic : atomicLoad, atomicOp;

            const places = scans.maxRuns;
            foreach (_; 0 .. places)
            {
                _threads ~= new Thread({
                    scans.run((ScanTurns turns) {
                        atomicOp!"+="(_holding, 1);
                        while (!atomicLoad(_released))
                            Thread.sleep(1.msecs);
                    });
                });
                _threads[$ - 1].start();
            }
            while (atomicLoad(_holding) < places)
                Thread.sleep(1.msecs);
        }

        void release()
        {
            import core.atomic : atomicStore;

            atomicStore(_released, true);
            foreach (thread; _threads)
                thread.join();
        }
    }

    //! @returns the notes of the data of an answer (mcp.tool.notedResult); none if it has none
    string[] notesOf(in ToolResult result)
    {
        import std.algorithm.iteration : map;
        import std.array : array;
        import std.json : JSONType;

        if (result.structured.type != JSONType.object || "notes" !in result.structured.object)
            return null;
        return result.structured["notes"].array.map!(n => n.str).array;
    }

    //! @returns how `data` differ from `schema`, a line each: a value of another type, not of its enum, a key the
    //!   schema doesn't name (an object whose schema names none is free). Only what the output schemas of the tools
    //!   use of JSON Schema: type (one or a list), enum, const, properties, required, items
    string[] schemaProblems(const JSONValue schema, const JSONValue data, string where = "data")
    {
        import std.algorithm.searching : canFind;
        import std.conv : to;

        static bool isOf(const JSONValue data, string type)
        {
            switch (type)
            {
            case "object":
                return data.type == JSONType.object;
            case "array":
                return data.type == JSONType.array;
            case "string":
                return data.type == JSONType.string;
            case "boolean":
                return data.type == JSONType.true_ || data.type == JSONType.false_;
            case "integer":
                return data.type == JSONType.integer;
            case "number":
                return data.type == JSONType.integer || data.type == JSONType.float_;
            default:
                assert(false, "a type schemaProblems doesn't know: " ~ type);
            }
        }

        if (auto type = "type" in schema)
        {
            const types = type.type == JSONType.array ? type.array : [*type];
            if (!types.canFind!(one => isOf(data, one.str)))
                return [where ~ ": " ~ data.toString ~ " is not of type " ~ type.toString];
        }
        if (auto allowed = "enum" in schema)
            if (!allowed.array.canFind(data))
                return [where ~ ": " ~ data.toString ~ " is not of " ~ allowed.toString];
        if (auto only = "const" in schema)
            if (*only != data)
                return [where ~ ": " ~ data.toString ~ " is not " ~ only.toString];
        string[] problems;
        if (data.type == JSONType.object)
        {
            if (auto required = "required" in schema)
                foreach (key; required.array)
                    if (key.str !in data)
                        problems ~= where ~ ": no " ~ key.str;
            if (auto properties = "properties" in schema)
                foreach (key, value; data.object)
                {
                    if (auto one = key in *properties)
                        problems ~= schemaProblems(*one, value, where ~ "." ~ key);
                    else
                        problems ~= where ~ ": the schema has no " ~ key;
                }
        }
        if (data.type == JSONType.array)
            if (auto items = "items" in schema)
                foreach (i, value; data.array)
                    problems ~= schemaProblems(*items, value, where ~ "[" ~ i.to!string ~ "]");
        return problems;
    }


    //! @returns the message of the ToolError `call` throws; null if none
    string errorOf(scope void delegate() call)
    {
        import mcp.tool_error : ToolError;
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }

    //! @returns `text` as a string of JavaScript, written inside a string of JSON: what goes between the quotes of
    //!   `"script": "..."` in a request put together by hand. A path of Windows has \ to escape twice
    string scriptStringInJson(string text)
    {
        import std.json : JSONValue;

        const json = JSONValue(JSONValue(text).toString).toString;
        return json[1 .. $ - 1];
    }
}

@("scriptStringInJson: a string of a program inside a request, a path of Windows read back as it was")
unittest
{
    import std.json : parseJSON;

    const path = `C:\Users\u\a "b".log`;
    const request = parseJSON(`{"script": "return openLog(` ~ scriptStringInJson(path) ~ `);"}`);
    assert(request["script"].str == `return openLog("C:\\Users\\u\\a \"b\".log");`, request["script"].str);
    assert(parseJSON(request["script"].str[15 .. $ - 2]).str == path, "the program reads the path as it was");
}

@("schemaProblems: nothing of data that match; a key unknown, a type, a value of no enum, a key missing are told by their place")
unittest
{
    import std.json : parseJSON;

    const schema = parseJSON(`{"type": "object", "properties": {"kind": {"type": "string", "enum": ["a", "b"]},
        "rows": {"type": ["array", "integer"], "items": {"type": "object", "properties": {"n": {"type": "number"}}}},
        "free": {"type": "object"}}, "required": ["kind"]}`);
    assert(!schemaProblems(schema, parseJSON(`{"kind": "a", "rows": [{"n": 1}, {"n": 1.5}], "free": {"x": 1}}`)).length);
    assert(!schemaProblems(schema, parseJSON(`{"kind": "b", "rows": 7}`)).length, "either type of two");
    foreach (wrong; [`{"kind": "a", "more": 1}`, `{"kind": "c"}`, `{"rows": 7}`, `{"kind": "a", "rows": "x"}`,
            `{"kind": "a", "rows": [{"n": "1"}]}`, `{"kind": "a", "rows": [{"m": 1}]}`, `[]`])
        assert(schemaProblems(schema, parseJSON(wrong)).length == 1, wrong);
}
