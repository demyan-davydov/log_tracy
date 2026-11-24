//! Measures the cost of the key of a record (log_core/column_key: columnsKey of the columns of
//! a sender, messageKey of the template and the sender), what count_by and top_messages of MCP
//! pay on every record: decoding every record of a log alone, then with each key, on one
//! thread, the best of 3 (docs/experiments/2026-11-24-key-bytes.md). Built against the sources
//! of two revisions (`git archive <rev> source resources VERSION` into a folder, -I and -J there)
//! to compare them.
//!
//! ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Isource \
//!     -I ~/.dub/packages/dxml/0.4.5/dxml/source -J. -Jresources \
//!     scripts/utils/bench_key_bytes.d -of=/tmp/bench_key_bytes && /tmp/bench_key_bytes <log> <sender column>...
import core.time : MonoTime;
import std.stdio : writefln;
import domain.index.record_store : RecordStore;
import formats.registry : detectFormat;
import log_core.byte_source : FileSource;
import log_core.column_key : columnsKey, messageKey;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

void main(string[] args)
{
    auto source = new FileSource(args[1]);
    auto store = new RecordStore(source, detectFormat(args[1], source.data));
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    auto records = store.records;
    const(ColumnInfo)[] sender;
    foreach (ref c; records.columns)
        foreach (id; args[2 .. $])
            if (c.id == id)
                sender ~= c;
    LogMessage!wchar msg;
    long best(scope ulong delegate() key)
    {
        long least = long.max;
        foreach (_; 0 .. 3)
        {
            const at = MonoTime.currTime;
            ulong sum;
            foreach (i; 0 .. records.length)
                if (records.decode(i, msg))
                    sum += key();
            const ms = (MonoTime.currTime - at).total!"msecs";
            if (ms < least)
                least = ms;
            if (sum == 42)
                writefln("!");
        }
        return least;
    }

    writefln("%s: %s records, sender %s", args[1], records.length, args[2 .. $]);
    writefln("decode only: %s ms", best(() => 0UL));
    writefln("decode + columnsKey: %s ms", best(() => columnsKey(msg, sender)));
    writefln("decode + messageKey: %s ms", best(() => messageKey(msg, sender)));
}
