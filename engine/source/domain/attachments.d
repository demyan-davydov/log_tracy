//! The files sent in a log as the UI sees them: Attachment, what a transfer of the
//! catalog (domain/index/transfers) is to the user (what was read of it kept once the log is lost: keepWhatWasRead), RecordTransfer, what a record of a row is to
//! its transfer, and the writing of its bytes from the
//! packets that came in turn; and a file opened to be read on any thread (AttachmentBytes,
//! HeldAttachment): its packets, its format and a hold of the log from its start (RecordHold),
//! let go by close(). Free of LogIndex, of its lock and of files: LogIndex gives the transfer,
//! the message that opened it, the one of its first packet and the packets, and opens a file under its lock.
module domain.attachments;

import domain.index.record_store : RecordHold;
import domain.index.transfers : Transfer;
import utils.file_type : FileType, fileTypeOf;
import utils.utf : repairedUtf8;
import std.string : strip;
import log_core.log_format : TransferKind, TransferMessage;

//! Where a file sent in the log stands
enum AttachmentState : ubyte
{
    sending, // its end has not come, but the log is still loading
    complete, // every packet came in turn, its end or not (Transfer.complete); its bytes may be fewer than its size
    incomplete, // packets are missing (its end came, the log ended, a packet was lost): its start can be saved
    failed, // the writer said it can't send it
}

//! A file sent in the log
struct Attachment
{
    size_t id; // in the catalog of its document
    string name; // as the writer gave it (a path, maybe), in UTF-8 (repaired: utils/utf): empty if its start is not in the log
    string date; // as the writer wrote it, in UTF-8 too, without the spaces and line feeds around it
    ulong size; // bytes, 0 if unknown
    uint packets; // 0 if unknown
    bool started; // its start is in the log: size and packets are known, 0 too
    size_t received; // packets, in turn or not; one that came again isn't counted (Transfer.received)
    size_t inTurn; // packets from the first one: what can be saved
    AttachmentState state;
    size_t record; // the record that opened it: its start, else its first packet or its error
    size_t lastRecord; // the last message it took: its start, a packet, its end or its error
    bool hasSerial;
    uint serial;
    long error, osError; // failed: what the writer told (of its error, after its start or not)
    FileType type; // by its first packet, else by its name
}

//! What a record read for a row is to the file it sends (LogIndex reads it with the row: DocumentItem.transfer), in numbers;
//! the name is the item's (DocumentItem.transferName)
struct RecordTransfer
{
    TransferKind kind; // none: not a message of a transfer
    bool hasSerial;
    uint serial;
    ulong fileSize; // of a start: the size it told
    uint packets; // of a start: the count it told; of a packet: the count the start of its transfer told; 0: not known
    uint packet; // of a packet: its number, from 1
    size_t packetSize; // of a packet: its bytes
    long error; // of an error: the code of the writer
}

//! @brief The numbers of the message `m` of a record for its row
//! @param packetsOfTransfer - of a packet: the count the start of its transfer told (Transfers.packetsOfTransferAt), 0: not known
RecordTransfer recordTransferOf(in TransferMessage m, uint packetsOfTransfer) pure nothrow @nogc @safe
{
    RecordTransfer t;
    t.kind = m.kind;
    t.hasSerial = m.hasSerial;
    t.serial = m.serial;
    final switch (m.kind)
    {
    case TransferKind.none:
        return RecordTransfer.init;
    case TransferKind.start:
        t.fileSize = m.size;
        t.packets = m.packets;
        break;
    case TransferKind.data:
        t.packet = m.packet;
        t.packetSize = m.bytes.length;
        t.packets = packetsOfTransfer;
        break;
    case TransferKind.end:
        break;
    case TransferKind.error:
        t.error = m.error;
        break;
    }
    return t;
}

//! @brief What the transfer `t` is to the user
//! @param opening - the message of its record (t.offset): its start, a packet or an error
//! @param firstPacket - the message of its first packet: its type by its bytes, else by its name
//!     (no packet, not in the log: TransferMessage.init)
//! @param loading - the log is still loading: more of its packets may come
Attachment attachmentOf(size_t id, in Transfer t, in TransferMessage opening, in TransferMessage firstPacket,
    bool loading)
{
    Attachment a;
    a.id = id;
    a.record = t.record;
    a.lastRecord = t.lastRecord;
    a.hasSerial = t.hasSerial;
    a.serial = t.serial;
    a.received = t.received;
    a.inTurn = t.inTurn;
    if (opening.kind == TransferKind.start || opening.kind == TransferKind.error)
    {
        // Bytes of the log: repaired before anything reads characters of them (std.uni and strip may throw)
        a.name = repairedUtf8(opening.name.idup);
        a.date = repairedUtf8(opening.date.idup).strip;
    }
    if (t.started)
    {
        a.started = true;
        a.size = t.size;
        a.packets = t.packets;
    }
    if (opening.kind == TransferKind.error)
    {
        a.error = opening.error;
        a.osError = opening.osError;
    }
    else if (t.failed)
    {
        // An error after its start: the catalog kept its codes
        a.error = t.error;
        a.osError = t.osError;
    }

    if (t.failed)
        a.state = AttachmentState.failed;
    else if (t.complete)
        a.state = AttachmentState.complete;
    else
        a.state = loading && !t.ended ? AttachmentState.sending : AttachmentState.incomplete;
    a.type = fileTypeOf(firstPacket.kind == TransferKind.data ? firstPacket.bytes : null, a.name);
    return a;
}

//! @brief Puts back in `list`, read once the source of the log is lost, what the records of each file told while they
//!   could be read (`known`, the list read last before that): its name, date and type and the codes of its error. The rest
//!   is of the catalog, which stays: how much came, its state. A file `known` doesn't have stays as it is
//! @param list, known - each in the order of the ids, none skipped
void keepWhatWasRead(Attachment[] list, const(Attachment)[] known) pure nothrow @nogc @safe
{
    foreach (ref a; list)
    {
        if (known.length == 0 || a.id < known[0].id || a.id - known[0].id >= known.length)
            continue;
        const was = &known[a.id - known[0].id];
        a.name = was.name;
        a.date = was.date;
        a.type = was.type;
        if (a.error == 0 && a.osError == 0) // else told by the catalog
        {
            a.error = was.error;
            a.osError = was.osError;
        }
    }
}

//! @brief A file sent in the log opened to be read (Document.openAttachment): its packets in turn
//! as they were when it was opened. Read on any thread, also once its document is closed or
//! replaced: the log is held from the start of the file meanwhile, the ring of a stream cuts no
//! further. close() once done (on any thread): the hold goes then, never by the GC
interface AttachmentBytes
{
    //! The packets write() writes
    size_t packets() const;

    //! Its size as its start told, 0 if unknown
    ulong size() const;

    //! Every packet of the file is among them (Transfer.complete): else it is its start, cut at a packet missing or not
    //! come yet
    bool complete() const;

    //! @brief Writes its bytes: those of its packets, cut at its size when it is known. Throws
    //! TrTextException: the log was lost, a packet can't be read
    //! @param write - takes the bytes of each packet, in order
    //! @param cancelled - asked before each packet: true stops it there (null: never)
    //! @returns the bytes written
    ulong write(scope void delegate(const(ubyte)[] bytes) write, scope bool delegate() cancelled = null);

    //! Lets the log go: no more write() then; closing it again does nothing
    void close();
}

//! A file of a log of a TransferringFormat held from the record that opened it (LogIndex)
final class HeldAttachment : AttachmentBytes
{
    import log_core.log_format : TransferringFormat;
    import std.typecons : Rebindable;

    private RecordHold _hold;
    private const(size_t)[] _offsets; // of its packets in turn
    private ulong _size; // 0 if unknown
    private bool _complete;
    private Rebindable!(const TransferringFormat) _format;

    //! @param hold - of the log from the record that opened it: owned from now on
    this(RecordHold hold, const(size_t)[] offsets, ulong size, bool complete, const TransferringFormat format)
    {
        _hold = hold;
        _offsets = offsets;
        _size = size;
        _complete = complete;
        _format = format;
    }

    size_t packets() const
    {
        return _offsets.length;
    }

    ulong size() const
    {
        return _size;
    }

    bool complete() const
    {
        return _complete;
    }

    ulong write(scope void delegate(const(ubyte)[] bytes) write, scope bool delegate() cancelled = null)
    {
        import utils.tr_text : trText, TrTextException;

        assert(_hold.held, "closed");
        const data = _hold.data;
        const format = _format.get;
        bool unreadable;
        const written = writeAttachment((size_t offset) => format.transferOf(data, offset), _offsets, _size, write,
            unreadable, cancelled);
        if (_hold.lost)
            throw new TrTextException(trText("the log is no longer available"));
        if (unreadable)
            throw new TrTextException(trText("a packet of the file can't be read from the log"));
        return written;
    }

    void close()
    {
        destroy(_hold);
    }
}

//! @brief The bytes of `file`, at most `max` of them (no packet is read past them); the file is
//! closed. Throws TrTextException: the log was lost, a packet can't be read
//! @param cancelled - asked before each packet: true stops it there, with the bytes read so far (null: never)
ubyte[] readAttachment(AttachmentBytes file, size_t max, scope bool delegate() cancelled = null)
{
    import std.algorithm : min;

    scope (exit)
        file.close();
    ubyte[] bytes;
    // One block: a picture is read whole. Not the size told alone: a damaged one is more than there is memory
    enum ulong mostReserved = 16 << 20;
    bytes.reserve(cast(size_t) min(max, file.size, mostReserved));
    file.write((const(ubyte)[] packet) {
        const room = max - bytes.length;
        bytes ~= packet.length > room ? packet[0 .. room] : packet;
    }, () => bytes.length >= max || (cancelled !is null && cancelled()));
    return bytes;
}

//! @brief Writes the bytes of a file: those of its packets in turn, cut at its size when
//! it is known (the last packet may be padded)
//! @param packetAt - the message of the packet at an offset of the data
//! @param offsets - of the packets in turn
//! @param size - of the file, 0 if unknown
//! @param write - takes the bytes, in order
//! @param unreadable - set if a packet can't be read (a lost file): the bytes stop before it
//! @param cancelled - asked before each packet: true stops it there (null: never)
//! @returns the bytes written
ulong writeAttachment(scope TransferMessage delegate(size_t offset) packetAt, const(size_t)[] offsets, ulong size,
    scope void delegate(const(ubyte)[] bytes) write, out bool unreadable, scope bool delegate() cancelled = null)
{
    ulong written = 0;
    foreach (offset; offsets)
    {
        if (cancelled !is null && cancelled())
            break;
        const packet = packetAt(offset);
        if (packet.kind != TransferKind.data)
        {
            unreadable = true;
            break;
        }
        const(ubyte)[] bytes = packet.bytes;
        if (size != 0 && written + bytes.length > size)
            bytes = bytes[0 .. cast(size_t)(size - written)];
        write(bytes);
        written += bytes.length;
        if (size != 0 && written == size)
            break;
    }
    return written;
}

//! @returns the bytes a file of `written` bytes is shorter than its size in the log, `size`: 0 if none, or no size is
//!   known (0). Its writer may tell more than its packets bring, though all of them came
ulong missingBytesOf(ulong size, ulong written) pure nothrow @nogc @safe
{
    return size > written ? size - written : 0;
}

version (unittest)
{
    private Transfer transfer(bool started, bool ended, bool failed, size_t inTurn, size_t received, uint packets = 3)
    {
        Transfer t;
        t.record = 5;
        t.offset = 500;
        t.hasSerial = true;
        t.serial = 7;
        t.started = started;
        t.size = started ? 25 : 0;
        t.packets = started ? packets : 0;
        t.ended = ended;
        t.failed = failed;
        t.inTurn = inTurn;
        t.received = received;
        return t;
    }

    private TransferMessage startMessage(char[] name = "a.bin".dup)
    {
        TransferMessage m;
        m.kind = TransferKind.start;
        m.hasSerial = true;
        m.serial = 7;
        m.name = name;
        m.date = "today";
        return m;
    }
}

@("attachmentOf: a transfer that ended with every packet in turn is complete, named by its start")
unittest
{
    char[] name = "a.bin".dup;
    const opening = startMessage(name);
    const a = attachmentOf(2, transfer(true, true, false, 3, 3), opening, TransferMessage.init, false);
    assert(a.id == 2 && a.name == "a.bin" && a.date == "today" && a.size == 25 && a.packets == 3);
    assert(a.received == 3 && a.inTurn == 3 && a.state == AttachmentState.complete);
    assert(a.record == 5 && a.hasSerial && a.serial == 7);
    name[0] = 'X';
    assert(a.name == "a.bin", "a copy: the message is a slice of the log");
}

@("attachmentOf: without its end, it is sending while the log loads and incomplete after")
unittest
{
    const opening = startMessage();
    assert(attachmentOf(0, transfer(true, false, false, 2, 2), opening, TransferMessage.init, true).state == AttachmentState.sending);
    assert(attachmentOf(0, transfer(true, false, false, 2, 2), opening, TransferMessage.init, false).state == AttachmentState.incomplete);
}

@("attachmentOf: every packet in turn is a whole file, without its end and while the log loads")
unittest
{
    const opening = startMessage();
    assert(attachmentOf(0, transfer(true, false, false, 3, 3), opening, TransferMessage.init, false).state == AttachmentState.complete);
    assert(attachmentOf(0, transfer(true, false, false, 3, 3), opening, TransferMessage.init, true).state == AttachmentState.complete);
    assert(attachmentOf(0, transfer(true, false, true, 3, 3), opening, TransferMessage.init, false).state == AttachmentState.failed,
        "unless the writer said it failed");
}

@("attachmentOf: the date without the spaces and the line feed its writer put around it")
unittest
{
    TransferMessage opening = startMessage();
    opening.date = " Mon Nov  3 10:19:51 2025\n";
    assert(attachmentOf(0, transfer(true, false, false, 1, 1), opening, TransferMessage.init, true).date == "Mon Nov  3 10:19:51 2025");
}

@("attachmentOf: a name and a date not in UTF-8 are repaired, before the type is told by the name")
unittest
{
    import utils.utf : isUtf8;

    // "протокол.TXT" in Windows-1251: std.uni.toLower throws at a capital after such bytes
    TransferMessage opening = startMessage("\xEF\xF0\xEE\xF2\xEE\xEA\xEE\xEB.TXT".dup);
    opening.date = " \xCF\xED 3\n";
    const a = attachmentOf(0, transfer(true, false, false, 1, 1), opening, TransferMessage.init, true);
    assert(isUtf8(a.name) && a.name.length > ".TXT".length && a.name[$ - 4 .. $] == ".TXT", a.name);
    assert(a.type.extension == "txt", a.type.extension);
    assert(isUtf8(a.date) && a.date[$ - 2 .. $] == " 3", a.date);
}

@("missingBytesOf: what a file is shorter than told; nothing of a size not known, or of one not shorter")
unittest
{
    assert(missingBytesOf(12, 5) == 7 && missingBytesOf(5, 5) == 0);
    assert(missingBytesOf(0, 5) == 0, "no size told");
    assert(missingBytesOf(5, 6) == 0);
}

@("attachmentOf: a transfer failed by an error after its start has the codes of the error")
unittest
{
    Transfer t = transfer(true, false, true, 1, 1);
    t.error = -400;
    t.osError = 5;
    const a = attachmentOf(0, t, startMessage(), TransferMessage.init, false);
    assert(a.state == AttachmentState.failed && a.error == -400 && a.osError == 5);
}

@("attachmentOf: the last message the transfer took")
unittest
{
    Transfer t = transfer(true, false, false, 1, 1);
    t.lastRecord = 9;
    assert(attachmentOf(0, t, startMessage(), TransferMessage.init, true).lastRecord == 9);
}

@("attachmentOf: an end with packets missing is incomplete, an error failed")
unittest
{
    const opening = startMessage();
    assert(attachmentOf(0, transfer(true, true, false, 1, 3), opening, TransferMessage.init, false).state == AttachmentState.incomplete);
    assert(attachmentOf(0, transfer(true, false, true, 1, 1), opening, TransferMessage.init, true).state == AttachmentState.failed);
}

@("attachmentOf: a transfer opened by a packet has no name; by an error, the name and codes of the error")
unittest
{
    TransferMessage packet;
    packet.kind = TransferKind.data;
    const a = attachmentOf(0, transfer(false, true, false, 0, 4), packet, TransferMessage.init, false);
    assert(a.name.length == 0 && a.size == 0 && a.packets == 0 && a.state == AttachmentState.incomplete);

    TransferMessage error;
    error.kind = TransferKind.error;
    error.name = "/no/such";
    error.error = -400;
    error.osError = -2;
    const e = attachmentOf(0, transfer(false, false, true, 0, 0), error, TransferMessage.init, false);
    assert(e.name == "/no/such" && e.state == AttachmentState.failed && e.error == -400 && e.osError == -2);
}

@("attachmentOf: its type by the bytes of its first packet, else by its name")
unittest
{
    TransferMessage first;
    first.kind = TransferKind.data;
    const(ubyte)[] png = cast(const(ubyte)[]) "\x89PNG\r\n\x1A\n....";
    first.bytes = png;
    char[] name = "shot.txt".dup;
    assert(attachmentOf(0, transfer(true, false, false, 1, 1), startMessage(name), first, true).type.id == "png");

    TransferMessage none; // its first packet is not in the log
    assert(attachmentOf(0, transfer(true, false, false, 0, 0), startMessage(name), none, true).type.id == "text");
}

@("writeAttachment: the bytes of the packets in order, cut at the size")
unittest
{
    TransferMessage packetAt(size_t offset)
    {
        TransferMessage m;
        if (offset == 666)
            return m; // read as zeros: no packet
        m.kind = TransferKind.data;
        m.bytes = offset == 100 ? [1, 2, 3] : offset == 200 ? [4, 5, 6] : [7, 0, 0];
        return m;
    }

    bool unreadable;
    ubyte[] written;
    void write(const(ubyte)[] bytes)
    {
        written ~= bytes;
    }

    assert(writeAttachment(&packetAt, [100, 200, 300], 7, &write, unreadable) == 7);
    assert(written == [1, 2, 3, 4, 5, 6, 7], "the padding of the last packet is cut");

    written = null;
    assert(writeAttachment(&packetAt, [100, 200], 0, &write, unreadable) == 6 && written == [1, 2, 3, 4, 5, 6], "no size known");

    written = null;
    assert(writeAttachment(&packetAt, [100, 200], 100, &write, unreadable) == 6, "an incomplete file: what came");

    written = null;
    assert(!unreadable);
    assert(writeAttachment(&packetAt, [100, 666, 300], 0, &write, unreadable) == 3 && written == [1, 2, 3],
        "a packet that can't be read stops it");
    assert(unreadable, "and is told");
}

@("writeAttachment: a cancel stops it before the next packet")
unittest
{
    TransferMessage packetAt(size_t offset)
    {
        TransferMessage m;
        m.kind = TransferKind.data;
        m.bytes = [1, 2, 3];
        return m;
    }

    bool unreadable;
    size_t packets;
    bool cancelled()
    {
        return packets == 2;
    }

    assert(writeAttachment(&packetAt, [100, 200, 300], 0, (const(ubyte)[] bytes) { ++packets; }, unreadable,
        &cancelled) == 6);
    assert(packets == 2 && !unreadable);
}

version (unittest)
{
    //! A file of three packets (7 bytes) for the tests of readAttachment
    private final class Packets : AttachmentBytes
    {
        bool closed;
        size_t written;
        ulong told = 7; // what its start said of its size

        size_t packets() const
        {
            return 3;
        }

        ulong size() const
        {
            return told;
        }

        bool complete() const
        {
            return true;
        }

        ulong write(scope void delegate(const(ubyte)[] bytes) write, scope bool delegate() cancelled = null)
        {
            static immutable ubyte[][] all = [[1, 2, 3], [4, 5, 6], [7]];
            foreach (packet; all)
            {
                if (cancelled !is null && cancelled())
                    break;
                write(packet);
                ++written;
            }
            return 0;
        }

        void close()
        {
            closed = true;
        }
    }
}

@("readAttachment: the bytes of a file, at most so many, and the file closed")
unittest
{
    auto whole = new Packets;
    assert(readAttachment(whole, 100) == [1, 2, 3, 4, 5, 6, 7] && whole.closed);
    auto head = new Packets;
    assert(readAttachment(head, 4) == [1, 2, 3, 4], "cut at the most asked for");
    assert(head.written == 2 && head.closed, "no packet read past it");
}

@("readAttachment: a cancel stops it at the next packet, with the bytes read so far; the file closed")
unittest
{
    auto cancelled = new Packets;
    assert(readAttachment(cancelled, size_t.max, () => cancelled.written >= 1) == [1, 2, 3]);
    assert(cancelled.closed);
}

@("attachmentOf: its start in the log tells its size and packets, 0 too; without it they are not known")
unittest
{
    const opening = startMessage();
    auto t = transfer(true, false, false, 0, 0, 0);
    t.size = 0;
    assert(attachmentOf(0, t, opening, TransferMessage.init, true).started, "a start of an empty file: size 0 known");
    assert(!attachmentOf(0, transfer(false, false, false, 1, 1), TransferMessage.init, TransferMessage.init, true)
        .started);
}

@("recordTransferOf: the numbers of each message for its row; a packet takes the count its start told")
unittest
{
    TransferMessage start;
    start.kind = TransferKind.start;
    start.hasSerial = true;
    start.serial = 7;
    start.size = 119_437_516;
    start.packets = 116_681;
    const s = recordTransferOf(start, 0);
    assert(s.kind == TransferKind.start && s.hasSerial && s.serial == 7 && s.fileSize == 119_437_516 && s.packets == 116_681);

    TransferMessage packet;
    packet.kind = TransferKind.data;
    packet.hasSerial = true;
    packet.serial = 7;
    packet.packet = 3;
    packet.bytes = new ubyte[1024];
    const p = recordTransferOf(packet, 116_681);
    assert(p.kind == TransferKind.data && p.packet == 3 && p.packetSize == 1024 && p.packets == 116_681);
    assert(recordTransferOf(packet, 0).packets == 0, "not known");

    TransferMessage error;
    error.kind = TransferKind.error;
    error.error = -400;
    const e = recordTransferOf(error, 9);
    assert(e.kind == TransferKind.error && !e.hasSerial && e.error == -400 && e.packets == 0, "a count is only of a packet");
    assert(recordTransferOf(TransferMessage.init, 5) == RecordTransfer.init, "no message of a transfer");
}

@("readAttachment: a size no memory holds, as a damaged start may tell, takes only what its packets bring")
unittest
{
    auto file = new Packets;
    file.told = 1UL << 62;
    assert(readAttachment(file, size_t.max) == [1, 2, 3, 4, 5, 6, 7]);
}

@("keepWhatWasRead: a file read as zeros keeps its name, date, type and error; how much came is of now; the ids tell which")
unittest
{
    import utils.file_type : FileKind;

    Attachment file(size_t id, string name, size_t inTurn)
    {
        Attachment a;
        a.id = id;
        a.name = name;
        a.inTurn = inTurn;
        return a;
    }

    auto known = [file(3, "gone.png", 1), file(4, "a.png", 2), file(5, "b.txt", 0)];
    known[1].date = "today";
    known[1].type = FileType("png", FileKind.image, "png");
    known[2].error = -400;
    known[2].osError = -2;
    // The head of the log went since (3), and one more file came (6)
    auto list = [file(4, "", 7), file(5, "", 0), file(6, "new.bin", 1)];
    list[0].state = AttachmentState.incomplete;
    list[1].error = -500; // told after its start: of the catalog
    keepWhatWasRead(list, known);
    assert(list[0].name == "a.png" && list[0].date == "today" && list[0].type == known[1].type);
    assert(list[0].inTurn == 7 && list[0].state == AttachmentState.incomplete);
    assert(list[1].name == "b.txt" && list[1].error == -500);
    assert(list[2] == file(6, "new.bin", 1), "not known: as it is");

    list[1].error = 0;
    keepWhatWasRead(list, known);
    assert(list[1].error == -400 && list[1].osError == -2, "an error with no start before it: of its record");
    keepWhatWasRead(list, null);
    assert(list[0].name == "a.png");
    keepWhatWasRead(null, known);
}
