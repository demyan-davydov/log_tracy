//! DocumentItem: a row of a view of a document, its decoded record and what the
//! document knows of it (its index in the log, its anchor, whether the search found it, what it is
//! to a file sent in the log).
module domain.document_item;

import domain.attachments : RecordTransfer, recordTransferOf;
import log_core.log_format : TransferKind, TransferMessage;
import log_core.log_message : LogMessage;

//! @brief represents a single item in the document
//! contains decoded message and metadata
struct DocumentItem
{
    alias Char = wchar;

    @disable this(this); // disable copy constructor

    // index in the original log file, can differ from the index in the document if filters are applied
    size_t realIndex;
    bool anchored;
    //! The current search found it: it matches the search, not only listed by
    //! its anchor (an anchored message is always in the search view)
    bool found;

    package LogMessage!Char _message;
    private RecordTransfer _transfer;
    private char[] _transferName; // reused: its texts are slices of the data, which a stream's ring may let go
    private char[] _transferDate; // the same

    //! The decoded record; valid until the item is fetched again
    ref const(LogMessage!Char) message() const pure nothrow @nogc return
    {
        return _message;
    }

    //! What the record is to a file sent in the log: kind none if it is no message of a transfer
    ref const(RecordTransfer) transfer() const pure nothrow @nogc return
    {
        return _transfer;
    }

    //! The name of the file a start or an error of a transfer tells, as the writer gave it; empty for the others. Valid until the
    //! item is fetched again
    const(char)[] transferName() const pure nothrow @nogc return
    {
        return _transferName;
    }

    //! The date a start of a transfer tells, as the writer wrote it; empty for the others. Valid until the item is fetched again
    const(char)[] transferDate() const pure nothrow @nogc return
    {
        return _transferDate;
    }

    //! What the record is to a file sent in the log, of its message `m`, the name and the date copied (LogIndex, as it fetches
    //! the item; a test of what reads it)
    void takeTransfer(in TransferMessage m, uint packetsOfTransfer) nothrow
    {
        _transfer = recordTransferOf(m, packetsOfTransfer);
        keep(_transferName, m.kind == TransferKind.start || m.kind == TransferKind.error ? m.name : null);
        keep(_transferDate, m.kind == TransferKind.start ? m.date : null);
    }

    // `text` copied into the reused `into`; a usual record, empty before and after, asks nothing of the runtime: most rows are such
    private static void keep(ref char[] into, const(char)[] text) nothrow
    {
        if (into.length)
        {
            into.length = 0;
            assumeSafeAppend(into);
        }
        if (text.length)
            into ~= text;
    }
}
