//! Writes the payload texts of the records of a log, one line each (UTF-8, a line break of a
//! text becomes a space), so that `bench_regex` can measure an engine on real texts without
//! reading a log in its own measure.
//!
//! ldc2 -O2 -i -preview=in -preview=dip1000 -preview=dtorfields -Isource -Iengine/source -Iutils/source scripts/utils/dump_texts.d \
//!     -of=/tmp/dump_texts   (+ the pcre2 package: its source folder and library)
//! /tmp/dump_texts <log> <out.txt> [records (all)]
module dump_texts;

import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.conv : to;
import std.stdio : File, writefln;
import std.utf : toUTF8;

import domain.document : OperationFinished;
import domain.document_item : DocumentItem;
import domain.log_document : LogDocument;

void main(string[] args)
{
    int finished;
    auto doc = new LogDocument(args[1]);
    doc.events.subscribe((const OperationFinished e) { ++finished; });
    const deadline = MonoTime.currTime + 600_000.msecs;
    while (finished < 1 && MonoTime.currTime < deadline)
    {
        doc.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    assert(finished >= 1, "timeout");

    const all = doc.mainView.itemsCount;
    const count = args.length > 3 ? args[3].to!size_t : all;
    auto out_ = File(args[2], "w");
    DocumentItem item;
    size_t written;
    foreach (i; 0 .. count < all ? count : all)
    {
        if (!doc.mainView.fetchItem(i, item))
            break;
        auto text = item.message().payloadText.dup;
        foreach (ref unit; text)
            if (unit == '\n' || unit == '\r')
                unit = ' ';
        out_.writeln(text.toUTF8);
        ++written;
    }
    writefln("%s of %s records written", written, all);
}
