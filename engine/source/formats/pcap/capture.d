//! The containers of packet captures, pcap and pcapng: what a capture is by its first bytes (its
//! settings, which make the variant of the format), its records (a packet of pcap; an enhanced,
//! simple or old packet block of pcapng; the other blocks are not records) and the frame and time
//! of one, and the numbers of link types (LINKTYPE_*). Allocates nothing. The byte order of a block
//! of pcapng is guessed by its length and trailer, then its type (a section header tells its own), so sections of
//! either order follow one another. The interfaces (readInterfaces: the link, unit of time, offset
//! and snap length of each) are those of the first bytes only, of the first section: a frame of
//! another section is read by them; one of an interface they don't tell, by the settings.
module formats.pcap.capture;

import formats.net.packet : LinkType;
import log_core.log_format : ScanResult;

//! Which container a capture is
enum CaptureKind : ubyte
{
    pcap,
    pcapng,
}

//! What the records of a capture need to be split and read, from its first bytes: all of it is in
//! the variant of the format (`variant`, `settingsOf`), so that a format created before the first
//! bytes came is told apart from one of them. The interfaces of a head (readInterfaces) read a
//! frame better; `sharedInterfaces` still tells heads apart, and reads a frame of an interface
//! they don't tell (a format with no head, an interface past the table)
struct CaptureSettings
{
    CaptureKind kind;
    LinkType link = LinkType.ethernet; // pcap: of the file; pcapng: of interface 0
    bool bigEndian; // pcap: the byte order of the file; pcapng: each block tells its own
    bool binaryResolution; // a time unit of 2^-exponent of a second instead of 10^-exponent
    ubyte exponent = 6; // of the time unit: pcap 6 or 9; pcapng the if_tsresol of interface 0
    bool sharedInterfaces = true; // pcapng: the other interfaces of the first bytes have interface 0's link
                                  // and unit; if not, a frame of any interface but 0 is not read

    //! The variant of the format these settings make
    int variant() const pure nothrow @nogc
    {
        // bit 0 the kind, bits 1..4 the link; pcap: bit 5 big-endian, bit 6 nanoseconds;
        // pcapng: bit 5 a binary unit, bits 6..11 its exponent, bit 12 interfaces unlike interface 0
        int v = kind | link << 1;
        if (kind == CaptureKind.pcap)
            return v | (bigEndian ? 1 << 5 : 0) | (exponent == 9 ? 1 << 6 : 0);
        return v | (binaryResolution ? 1 << 5 : 0) | exponent << 6 | (sharedInterfaces ? 0 : 1 << 12);
    }
}

//! @returns the settings of `variant`, false if no settings make it
bool settingsOf(int variant, out CaptureSettings settings) pure nothrow @nogc
{
    static assert(LinkType.max < 16, "the link has 4 bits of the variant");
    if (variant < 0 || ((variant >> 1) & 15) > LinkType.max)
        return false;
    settings.kind = cast(CaptureKind)(variant & 1);
    settings.link = cast(LinkType)((variant >> 1) & 15);
    if (settings.kind == CaptureKind.pcap)
    {
        if (variant >> 7)
            return false;
        settings.bigEndian = (variant & 1 << 5) != 0;
        settings.exponent = variant & 1 << 6 ? 9 : 6;
        return true;
    }
    if (variant >> 13)
        return false;
    settings.binaryResolution = (variant & 1 << 5) != 0;
    settings.exponent = cast(ubyte)((variant >> 6) & 63);
    settings.sharedInterfaces = (variant & 1 << 12) == 0;
    return settings.binaryResolution || settings.exponent <= maxDecimalExponent;
}

//! The finest decimal time unit of pcapng read: 10^-18 of a second
private enum maxDecimalExponent = 18;

//! Every variant the settings of a capture can make; built anew on each call (PcapDetector keeps
//! them, made at compile time)
const(int)[] allVariants() pure nothrow
{
    int[] variants;
    foreach (link; LinkType.min .. LinkType.max + 1)
    {
        foreach (bigEndian; [false, true])
            foreach (nanoseconds; [false, true])
                variants ~= CaptureSettings(CaptureKind.pcap, cast(LinkType) link, bigEndian, false,
                    nanoseconds ? 9 : 6).variant;
        foreach (binary; [false, true])
            foreach (exponent; 0 .. (binary ? 64 : maxDecimalExponent + 1))
                foreach (shared_; [true, false])
                    variants ~= CaptureSettings(CaptureKind.pcapng, cast(LinkType) link, false, binary,
                        cast(ubyte) exponent, shared_).variant;
    }
    return variants;
}

//! @returns the link layer of a link type number of pcap and pcapng (LINKTYPE_*)
LinkType linkTypeOf(uint number) pure nothrow @nogc
{
    switch (number)
    {
    case 1: return LinkType.ethernet;
    case 113: return LinkType.linuxSll;
    case 276: return LinkType.linuxSll2;
    case 12, 14, 101, 228, 229: return LinkType.rawIp;
    case 0: return LinkType.nullLoopback;
    case 108: return LinkType.loopLoopback;
    default: return LinkType.unknown;
    }
}

//! What the frames of an interface are read by: of an interface description block of pcapng, of
//! the header of pcap
struct InterfaceInfo
{
    LinkType link;
    uint linkNumber; // LINKTYPE_* as written: link is unknown for one not read
    bool timeKnown = true; // false: a unit of time not read (finer than 10^-18 s)
    bool binaryResolution;
    ubyte exponent = 6;
    long offsetSeconds; // if_tsoffset: added to every time
    uint snapLength; // the most bytes of a frame captured; 0: no limit
}

//! The most interfaces a table of readInterfaces holds: the frames of the others are read as a
//! format without a head reads them
enum size_t maxInterfaces = 256;

//! @brief The interfaces of the capture `head` starts with, by their numbers: of pcapng those of the
//! first section, as far as the head goes (maxInterfaces at most); of pcap the one of its header.
//! @returns null if `head` starts with no capture
immutable(InterfaceInfo)[] readInterfaces(const(ubyte)[] head) pure nothrow
{
    CaptureSettings settings;
    if (!readSettings(head, settings))
        return null;
    if (settings.kind == CaptureKind.pcap)
    {
        const number = u32(head, 20, settings.bigEndian) & 0xFFFF;
        return [InterfaceInfo(linkTypeOf(number), number, true, false, settings.exponent, 0,
            u32(head, 16, settings.bigEndian))];
    }
    InterfaceInfo[] table;
    auto blocks = FirstInterfaces(head);
    InterfaceInfo info;
    while (table.length < maxInterfaces && blocks.next(info))
        table ~= info;
    return cast(immutable) table; // made here, held by no one else
}

//! Reads the settings of the capture `head` starts with.
//! @returns false if it starts with no capture
bool readSettings(const(ubyte)[] head, out CaptureSettings settings) pure nothrow @nogc
{
    if (head.length >= pcapHeaderSize)
    {
        const little = u32(head, 0, false);
        const big = u32(head, 0, true);
        foreach (bigEndian; [false, true])
        {
            const magic = bigEndian ? big : little;
            if (magic != pcapMicroseconds && magic != pcapNanoseconds)
                continue;
            settings.kind = CaptureKind.pcap;
            settings.bigEndian = bigEndian;
            settings.exponent = magic == pcapNanoseconds ? 9 : 6;
            settings.link = linkTypeOf(u32(head, 20, bigEndian) & 0xFFFF); // the upper bits tell the FCS
            return true;
        }
    }

    BlockHead section;
    if (!readBlockHead(head, 0, section) || section.type != sectionHeaderType)
        return false;
    settings.kind = CaptureKind.pcapng;
    auto blocks = FirstInterfaces(head);
    InterfaceInfo info;
    for (bool first = true; blocks.next(info); first = false)
    {
        if (first)
        {
            if (!info.timeKnown)
                return false;
            settings.link = info.link;
            settings.binaryResolution = info.binaryResolution;
            settings.exponent = info.exponent;
        }
        else if (info.link != settings.link || !info.timeKnown || info.binaryResolution != settings.binaryResolution
            || info.exponent != settings.exponent)
            settings.sharedInterfaces = false;
    }
    return true;
}

private:

enum size_t pcapHeaderSize = 24;
enum size_t pcapRecordHeaderSize = 16;
enum uint pcapMicroseconds = 0xA1B2_C3D4;
enum uint pcapNanoseconds = 0xA1B2_3C4D;
enum uint sectionHeaderType = 0x0A0D_0D0A;
enum uint byteOrderMagic = 0x1A2B_3C4D;
enum uint interfaceType = 1;
enum uint oldPacketType = 2;
enum uint simplePacketType = 3;
enum uint enhancedPacketType = 6;

//! The interface description blocks of the first section of a pcapng head, one by one
struct FirstInterfaces
{
    private const(ubyte)[] _head;
    private size_t _at; // the next block

    //! `head` starts with a section header
    this(const(ubyte)[] head) pure nothrow @nogc
    {
        BlockHead section;
        readBlockHead(head, 0, section);
        _head = head;
        _at = section.length;
    }

    //! Reads the next interface into `info`.
    //! @returns false past the last whole one of the first section in the head
    bool next(out InterfaceInfo info) pure nothrow @nogc
    {
        while (_at < _head.length)
        {
            BlockHead b;
            if (!readBlockHead(_head, _at, b) || b.type == sectionHeaderType || _at + b.length > _head.length)
                break;
            const block = _head[_at .. _at + b.length];
            _at += b.length;
            if (b.type == interfaceType && b.length >= 20)
            {
                readInterface(block, b.bigEndian, info);
                return true;
            }
        }
        _at = _head.length;
        return false;
    }
}

//! Reads the interface description block `block` (whole) in its byte order
void readInterface(const(ubyte)[] block, bool big, out InterfaceInfo info) pure nothrow @nogc
{
    info.linkNumber = u16(block, 8, big);
    info.link = linkTypeOf(info.linkNumber);
    info.snapLength = u32(block, 12, big);
    ubyte resolution = 6;
    // The options: a code, a length, the value padded to 4 bytes; if_tsresol is 9, if_tsoffset 14
    for (size_t o = 16; o + 4 <= block.length - 4;)
    {
        const code = u16(block, o, big);
        const length = u16(block, o + 2, big);
        if (code == 0 || o + 4 + length > block.length - 4)
            break;
        if (code == 9 && length >= 1)
            resolution = block[o + 4];
        else if (code == 14 && length == 8)
        {
            const high = u32(block, o + 4, big), low = u32(block, o + 8, big);
            info.offsetSeconds = cast(long)(big ? cast(ulong) high << 32 | low : cast(ulong) low << 32 | high);
        }
        o += 4 + (length + 3) / 4 * 4;
    }
    info.binaryResolution = (resolution & 0x80) != 0;
    info.exponent = cast(ubyte)(resolution & 0x7F);
    info.timeKnown = info.binaryResolution ? info.exponent <= 63 : info.exponent <= maxDecimalExponent;
}

uint u32(const(ubyte)[] data, size_t at, bool bigEndian) pure nothrow @nogc
{
    return bigEndian ? cast(uint) data[at] << 24 | data[at + 1] << 16 | data[at + 2] << 8 | data[at + 3]
        : cast(uint) data[at + 3] << 24 | data[at + 2] << 16 | data[at + 1] << 8 | data[at];
}

ushort u16(const(ubyte)[] data, size_t at, bool bigEndian) pure nothrow @nogc
{
    return cast(ushort)(bigEndian ? data[at] << 8 | data[at + 1] : data[at + 1] << 8 | data[at]);
}

//! The type and total length of a block of pcapng, in its byte order
struct BlockHead
{
    uint type;
    size_t length;
    bool bigEndian;
}

//! Reads the head of the block at `at`: a section header tells its byte order by its magic,
//! another block by its length and the trailer that repeats it, then by its type (see below).
//! The length is checked only for what any block may be (maxBlockSize): the type, which may
//! limit it more (recordOrBlock), is known only once the byte order is.
//! @returns false if `data` ends before the head does or the length is impossible
bool readBlockHead(const(ubyte)[] data, size_t at, out BlockHead head) pure nothrow @nogc
{
    if (at > data.length || data.length - at < 8)
        return false;
    bool plausible(size_t length)
    {
        return length >= 12 && length % 4 == 0 && length <= maxBlockSize;
    }

    if (u32(data, at, false) == sectionHeaderType)
    {
        if (data.length - at < 12)
            return false;
        if (u32(data, at + 8, false) == byteOrderMagic)
            head.bigEndian = false;
        else if (u32(data, at + 8, true) == byteOrderMagic)
            head.bigEndian = true;
        else
            return false;
        head.type = sectionHeaderType;
        head.length = u32(data, at + 4, head.bigEndian);
        return plausible(head.length);
    }

    const littleType = u32(data, at, false), bigType = u32(data, at, true);
    const littleLength = u32(data, at + 4, false), bigLength = u32(data, at + 4, true);
    const little = plausible(littleLength), big = plausible(bigLength);
    if (!little && !big)
        return false;
    if (little && big)
    {
        // Both may make sense: the one whose trailer repeats its length, if the bytes are there;
        // else the one of the smaller type, the bit of a local type left out (types are small numbers)
        const littleEnds = data.length - at >= littleLength && u32(data, at + littleLength - 4, false) == littleLength;
        const bigEnds = data.length - at >= bigLength && u32(data, at + bigLength - 4, true) == bigLength;
        if (littleEnds != bigEnds)
            head.bigEndian = bigEnds;
        else
            head.bigEndian = (bigType & 0x7FFF_FFFF) < (littleType & 0x7FFF_FFFF);
    }
    else
        head.bigEndian = big;
    head.type = head.bigEndian ? bigType : littleType;
    head.length = head.bigEndian ? bigLength : littleLength;
    return true;
}

bool isPacketBlock(uint type) pure nothrow @nogc
{
    return type == enhancedPacketType || type == simplePacketType || type == oldPacketType;
}

//! What is at a position of a capture
enum Found : ubyte
{
    record, // a record whole, `length` long
    skipped, // a block that is no record (of pcap: zeros), `length` long
    cut, // the data ends before it does
    broken, // its length is impossible
}

bool isZero(const(ubyte)[] bytes) pure nothrow @nogc
{
    foreach (b; bytes)
        if (b)
            return false;
    return true;
}

Found recordOrBlock(ref const CaptureSettings settings, const(ubyte)[] data, size_t at, out size_t length) pure nothrow @nogc
{
    if (settings.kind == CaptureKind.pcap)
    {
        if (data.length - at < pcapRecordHeaderSize)
            return Found.cut;
        const captured = u32(data, at + 8, settings.bigEndian);
        if (captured > maxRecordSize)
            return Found.broken;
        length = pcapRecordHeaderSize + captured;
        // Zeros where the file was not written: no packet is empty on the wire too
        if (captured == 0 && isZero(data[at .. at + pcapRecordHeaderSize]))
            return Found.skipped;
        return data.length - at < length ? Found.cut : Found.record;
    }
    BlockHead b;
    if (!readBlockHead(data, at, b))
        return data.length - at < 12 ? Found.cut : Found.broken;
    if (isPacketBlock(b.type) && b.length > maxRecordSize)
        return Found.broken;
    length = b.length;
    if (data.length - at < length)
        return Found.cut;
    if (u32(data, at + length - 4, b.bigEndian) != length)
        return Found.broken;
    return isPacketBlock(b.type) ? Found.record : Found.skipped;
}

//! The time of `ticks` of 10^-exponent (2^-exponent) of a second in nanoseconds
//! @param overflow - set if they don't fit
long ticksToNs(ulong ticks, bool binary, uint exponent, ref bool overflow) pure nothrow @nogc
{
    import core.checkedint : mulu;

    long checked(ulong ns)
    {
        overflow |= ns > long.max;
        return cast(long) ns;
    }

    if (!binary)
    {
        ulong scale = 1;
        foreach (_; 0 .. exponent <= 9 ? 9 - exponent : exponent - 9)
            scale *= 10;
        return checked(exponent <= 9 ? mulu(ticks, scale, overflow) : ticks / scale);
    }
    if (exponent == 0)
        return checked(mulu(ticks, 1_000_000_000UL, overflow));
    const seconds = ticks >> exponent;
    ulong fraction = ticks & ((1UL << exponent) - 1);
    uint shift = exponent;
    if (shift > 34) // keep fraction * 10^9 inside 64 bits
    {
        fraction >>= shift - 34;
        shift = 34;
    }
    return checked(mulu(seconds, 1_000_000_000UL, overflow) + ((fraction * 1_000_000_000) >> shift));
}

public:

//! The most bytes of a record a capture is trusted to have: a longer one is broken
enum size_t maxRecordSize = 16 * 1024 * 1024;

//! The most bytes of a block of pcapng that is no record (statistics, names, blocks of a
//! local type): a longer one is broken. Large, as such a block is only skipped; not more, as
//! the byte order of a block is guessed by which way its length is plausible
enum size_t maxBlockSize = 1024 * 1024 * 1024;

//! The bytes of blocks that are no records scanCapture passes in one call, at most (and the
//! block it is in): then it gives control back, as LogFormat.scanRecords asks
private enum size_t maxSkipped = 1024 * 1024;

//! Finds the records of `data` from `from`, as LogFormat.scanRecords. A record whose length is
//! impossible ends the capture: nothing tells where the next one starts. With `final_` the
//! rest is let go (`next` is the end), else scanning waits at it
ScanResult scanCapture(ref const CaptureSettings settings, const(ubyte)[] data, size_t from,
    size_t[] offsets, bool final_) pure nothrow @nogc
{
    size_t pos = from;
    if (settings.kind == CaptureKind.pcap && pos < pcapHeaderSize)
    {
        if (data.length < pcapHeaderSize)
            return ScanResult(0, final_ ? data.length : pos);
        pos = pcapHeaderSize;
    }
    size_t count, skipped;
    while (count < offsets.length && pos < data.length)
    {
        size_t length;
        final switch (recordOrBlock(settings, data, pos, length))
        {
        case Found.record:
            offsets[count++] = pos;
            pos += length;
            break;
        case Found.skipped:
            pos += length;
            skipped += length;
            if (skipped >= maxSkipped)
                return ScanResult(count, pos);
            break;
        case Found.cut:
        case Found.broken:
            return ScanResult(count, final_ ? data.length : pos);
        }
    }
    return ScanResult(count, pos);
}

//! @returns the record at `offset`, as scanCapture found it; empty if there is none
const(ubyte)[] captureRecordAt(ref const CaptureSettings settings, const(ubyte)[] data, size_t offset) pure nothrow @nogc
{
    if (offset >= data.length)
        return null;
    size_t length;
    if (recordOrBlock(settings, data, offset, length) != Found.record)
        return null;
    return data[offset .. offset + length];
}

//! A packet of a record: its time, its frame as captured
struct CapturedFrame
{
    bool hasTime; // a simple packet block has none
    long timeNs; // since the epoch
    LinkType link; // unknown for an interface the first bytes don't tell
    uint interfaceId; // pcapng: the interface it was captured on
    uint wireLength; // the length of the frame on the wire; the frame may be shorter
    int linkNumber = -1; // LINKTYPE_* as written; -1 if not known (no head, an interface past it)
    const(ubyte)[] frame;
}

//! The frame of a record and where its time is, without reading the time: what a capture of
//! every frame asks (readFrame reads the whole)
struct RawFrame
{
    const(ubyte)[] frame;
    LinkType link; // unknown for an interface the first bytes don't tell
    uint interfaceId; // pcapng: the interface it was captured on
    uint wireLength;
    int linkNumber = -1;
    bool hasTicks; // a simple packet block has none
    ulong ticks; // pcapng: in the unit of its interface
    uint seconds; // pcap
    uint fraction; // pcap
    bool binaryResolution;
    ubyte exponent;
    long offsetSeconds;
    bool timeKnown = true;
}

//! @brief The frame and link alone of a record scanCapture found at `at` of `data`: asked of
//! every frame as the index is built, so the block of the usual case (pcap, an enhanced packet
//! block) is read without checking it again
//! @returns false if the record holds no frame
bool frameAt(ref const CaptureSettings settings, const(ubyte)[] data, size_t at, const(InterfaceInfo)[] interfaces,
    out const(ubyte)[] frame, out LinkType link) pure nothrow @nogc
{
    if (settings.kind == CaptureKind.pcap && at + pcapRecordHeaderSize <= data.length)
    {
        const length = u32(data, at + 8, settings.bigEndian);
        if (length <= data.length - at - pcapRecordHeaderSize)
        {
            frame = data[at + pcapRecordHeaderSize .. at + pcapRecordHeaderSize + length];
            link = settings.link;
            return true;
        }
    }
    else if (settings.kind == CaptureKind.pcapng && at + 28 <= data.length)
    {
        // An enhanced packet block in either order: its type is 6, the others are read in full
        const big = data[at] == 0;
        if (u32(data, at, big) == enhancedPacketType)
        {
            const id = u32(data, at + 8, big);
            const length = u32(data, at + 20, big);
            if (length <= data.length - at - 28 && (id < interfaces.length || id == 0 || settings.sharedInterfaces))
            {
                frame = data[at + 28 .. at + 28 + length];
                link = id < interfaces.length ? interfaces[id].link : settings.link;
                return true;
            }
        }
    }
    RawFrame raw;
    if (!rawFrameAt(settings, data, at, raw, interfaces))
        return false;
    frame = raw.frame;
    link = raw.link;
    return true;
}

//! @returns false if the record at `at` of `data` is no packet
bool rawFrameAt(ref const CaptureSettings settings, const(ubyte)[] data, size_t at, out RawFrame frame,
    const(InterfaceInfo)[] interfaces = null) pure nothrow @nogc
{
    size_t length;
    if (at > data.length || recordOrBlock(settings, data, at, length) != Found.record)
        return false;
    const record = data[at .. at + length];

    if (settings.kind == CaptureKind.pcap)
    {
        const big = settings.bigEndian;
        frame.hasTicks = true;
        frame.seconds = u32(record, 0, big);
        frame.fraction = u32(record, 4, big);
        frame.exponent = settings.exponent;
        frame.wireLength = u32(record, 12, big);
        frame.frame = record[pcapRecordHeaderSize .. $];
        frame.link = settings.link;
        if (interfaces.length)
            frame.linkNumber = interfaces[0].linkNumber;
        return true;
    }

    BlockHead b;
    readBlockHead(record, 0, b);
    const big = b.bigEndian;
    const body = record[8 .. $ - 4];
    uint interfaceId;
    size_t captured, dataAt;
    switch (b.type)
    {
    case enhancedPacketType:
    case oldPacketType:
        if (body.length < 20)
            return false;
        const old = b.type == oldPacketType;
        interfaceId = old ? u16(body, 0, big) : u32(body, 0, big);
        frame.ticks = cast(ulong) u32(body, 4, big) << 32 | u32(body, 8, big);
        frame.hasTicks = true;
        captured = u32(body, 12, big);
        frame.wireLength = u32(body, 16, big);
        dataAt = 20;
        break;
    case simplePacketType:
        if (body.length < 4)
            return false;
        frame.wireLength = u32(body, 0, big);
        // Of interface 0: the block holds no more than its snap length, then the padding
        const snap = interfaces.length ? interfaces[0].snapLength : 0;
        captured = snap != 0 && snap < frame.wireLength ? snap : frame.wireLength;
        dataAt = 4;
        break;
    default:
        return false;
    }
    const bytes = body[dataAt .. $];
    frame.frame = bytes[0 .. captured < bytes.length ? captured : $];
    frame.interfaceId = interfaceId;

    // The unit of time and the link: of the interface in the table, else as the settings tell
    frame.binaryResolution = settings.binaryResolution;
    frame.exponent = settings.exponent;
    if (interfaceId < interfaces.length)
    {
        const i = interfaces[interfaceId];
        frame.link = i.link;
        frame.linkNumber = i.linkNumber;
        frame.timeKnown = i.timeKnown;
        frame.binaryResolution = i.binaryResolution;
        frame.exponent = i.exponent;
        frame.offsetSeconds = i.offsetSeconds;
    }
    else if (interfaceId != 0 && !settings.sharedInterfaces)
    {
        // An interface the settings don't tell: its link and its unit of time are not known
        frame.link = LinkType.unknown;
        frame.timeKnown = false;
    }
    else
        frame.link = settings.link;
    return true;
}

//! Reads the packet of `record` (captureRecordAt): of an interface of `interfaces` (readInterfaces)
//! by it, of another as `settings` tell (interface 0's link and unit, if the others share them)
//! @returns false if the record is no packet
bool readFrame(ref const CaptureSettings settings, const(ubyte)[] record, out CapturedFrame frame,
    const(InterfaceInfo)[] interfaces = null) pure nothrow @nogc
{
    RawFrame raw;
    if (!rawFrameAt(settings, record, 0, raw, interfaces))
        return false;
    frame.frame = raw.frame;
    frame.link = raw.link;
    frame.interfaceId = raw.interfaceId;
    frame.wireLength = raw.wireLength;
    frame.linkNumber = raw.linkNumber;
    frame.hasTime = raw.hasTicks && raw.timeKnown;
    if (!frame.hasTime)
        return true;
    if (settings.kind == CaptureKind.pcap)
    {
        frame.timeNs = cast(long) raw.seconds * 1_000_000_000
            + cast(long) raw.fraction * (raw.exponent == 9 ? 1 : 1000);
        return true;
    }
    import core.checkedint : adds, muls;

    // Ticks or an offset too large for nanoseconds (a broken block or option) give no time rather than a wrong one
    bool overflow;
    frame.timeNs = adds(ticksToNs(raw.ticks, raw.binaryResolution, raw.exponent, overflow),
        muls(raw.offsetSeconds, 1_000_000_000L, overflow), overflow);
    frame.hasTime = !overflow;
    return true;
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.pcap.testing_utils;

private:
    CaptureSettings settingsOfHead(const(ubyte)[] head)
    {
        CaptureSettings s;
        assert(readSettings(head, s), "not read as a capture");
        return s;
    }

    size_t[] scanAll(ref const CaptureSettings s, const(ubyte)[] data, bool final_, out size_t next)
    {
        size_t[] all;
        size_t[3] offsets; // a few at a time: the scan is resumed
        size_t from = 0;
        for (;;)
        {
            const r = scanCapture(s, data, from, offsets[], final_);
            all ~= offsets[0 .. r.count];
            if (r.count == 0 && r.next == from)
                break;
            from = r.next;
        }
        next = from;
        return all;
    }

    immutable ubyte[] frameA = [1, 2, 3, 4, 5];
    immutable ubyte[] frameB = [6, 7];
}

@("readSettings: pcap in either byte order, in microseconds or nanoseconds, its link type")
unittest
{
    auto s = settingsOfHead(pcapHeader(1));
    assert(s.kind == CaptureKind.pcap && !s.bigEndian && s.exponent == 6 && s.link == LinkType.ethernet);
    s = settingsOfHead(pcapHeader(113, true, true));
    assert(s.bigEndian && s.exponent == 9 && s.link == LinkType.linuxSll);
    s = settingsOfHead(pcapHeader(147));
    assert(s.link == LinkType.unknown);

    CaptureSettings none;
    assert(!readSettings(pcapHeader()[0 .. 23], none), "a header cut short");
    assert(!readSettings(cast(const(ubyte)[]) "DLT\x01 and so on, a text", none));
    assert(!readSettings(null, none));
}

@("readSettings: pcapng, the link and time unit of interface 0, whether the other interfaces are like it")
unittest
{
    auto s = settingsOfHead(sectionHeader() ~ interfaceDescription(113, 9) ~ interfaceDescription(113, 9));
    assert(s.kind == CaptureKind.pcapng && s.link == LinkType.linuxSll && s.exponent == 9 && !s.binaryResolution);
    assert(s.sharedInterfaces);
    s = settingsOfHead(sectionHeader(true) ~ interfaceDescription(1, 0x80 | 10, true));
    assert(s.link == LinkType.ethernet && s.binaryResolution && s.exponent == 10, "big-endian, 2^-10 s");
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1) ~ interfaceDescription(113));
    assert(s.exponent == 6 && !s.sharedInterfaces, "another link on interface 1");
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1) ~ interfaceDescription(1, 9));
    assert(!s.sharedInterfaces, "another time unit on interface 1");
    s = settingsOfHead(sectionHeader());
    assert(s.link == LinkType.ethernet && s.exponent == 6, "no interface yet: the defaults");

    CaptureSettings none;
    auto badOrder = sectionHeader();
    badOrder[8 .. 12] = [1, 2, 3, 4];
    assert(!readSettings(badOrder, none), "no byte-order magic");
}

@("CaptureSettings.variant: every variant made of the settings it came from, the variants all different")
unittest
{
    const variants = allVariants();
    assert(variants.length > 0);
    bool[int] seen;
    foreach (variant; variants)
    {
        CaptureSettings s;
        assert(settingsOf(variant, s), "a variant of the list");
        assert(s.variant == variant);
        assert(variant !in seen);
        seen[variant] = true;
    }
    foreach (head; [pcapHeader(1), pcapHeader(276, true, true), sectionHeader() ~ interfaceDescription(0, 0x80 | 20),
            sectionHeader() ~ interfaceDescription(101, 9) ~ interfaceDescription(1)])
    {
        const variant = settingsOfHead(head).variant;
        assert(variant in seen, "the settings of a head are among the variants");
    }
    CaptureSettings s;
    assert(!settingsOf(-1, s) && !settingsOf(int.max, s));
}

@("scanCapture: the records of pcap after its header, resumed; one cut short waits, or is let go at the end")
unittest
{
    const header = pcapHeader();
    const data = header ~ pcapRecord(frameA, 1, 0) ~ pcapRecord(frameB, 2, 0) ~ pcapRecord(frameA, 3, 0)
        ~ pcapRecord(frameB, 4, 0);
    const s = settingsOfHead(data);
    size_t next;
    assert(scanAll(s, data, false, next) == [24, 24 + 21, 24 + 21 + 18, 24 + 21 + 18 + 21]);
    assert(next == data.length);

    const cut = data[0 .. $ - 1];
    assert(scanAll(s, cut, false, next) == [24, 45, 63] && next == 84, "the last waits for its rest");
    assert(scanAll(s, cut, true, next) == [24, 45, 63] && next == cut.length, "the last let go at the end");
    assert(scanAll(s, data[0 .. 10], false, next) == [] && next == 0, "the header still coming");
    assert(scanAll(s, data[0 .. 10], true, next) == [] && next == 10);

    assert(captureRecordAt(s, data, 45) == data[45 .. 63]);
    assert(captureRecordAt(s, data, data.length - 1).length == 0, "less than a record header left");
    assert(captureRecordAt(s, data, data.length).length == 0);
}

@("scanCapture: a record of pcap with an impossible length ends the capture")
unittest
{
    auto data = pcapHeader() ~ pcapRecord(frameA, 1, 0) ~ pcapRecord(frameB, 2, 0) ~ new ubyte[100];
    data[45 + 8 .. 45 + 12] = bytes32(0x7FFF_FFFF, false);
    const s = settingsOfHead(data);
    size_t next;
    assert(scanAll(s, data, false, next) == [24] && next == 45, "waits at it");
    assert(scanAll(s, data, true, next) == [24] && next == data.length, "the rest let go at the end");
}

@("scanCapture: the packet blocks of pcapng, the other blocks skipped, sections of either byte order")
unittest
{
    const data = sectionHeader() ~ interfaceDescription() ~ enhancedPacket(frameA, 1) ~ block(5, [0, 0, 0, 0])
        ~ simplePacket(frameB) ~ sectionHeader(true) ~ interfaceDescription(1, -1, true)
        ~ enhancedPacket(frameB, 2, 0, true);
    const s = settingsOfHead(data);
    size_t next;
    const offsets = scanAll(s, data, false, next);
    assert(offsets.length == 3 && next == data.length);
    CapturedFrame f;
    assert(readFrame(s, captureRecordAt(s, data, offsets[0]), f) && f.frame == frameA);
    assert(readFrame(s, captureRecordAt(s, data, offsets[1]), f) && f.frame == frameB && !f.hasTime);
    assert(readFrame(s, captureRecordAt(s, data, offsets[2]), f) && f.frame == frameB, "a big-endian section");

    const cut = data[0 .. $ - 3];
    assert(scanAll(s, cut, false, next).length == 2 && next == offsets[2], "a block cut short waits");
    assert(scanAll(s, cut, true, next).length == 2 && next == cut.length);

    auto broken = data.dup;
    broken[offsets[1] + 4 .. offsets[1] + 8] = bytes32(13, false); // not a multiple of 4
    assert(scanAll(s, broken, true, next).length == 1 && next == broken.length, "an impossible length");
}

@("readFrame: the time of pcap in micro- or nanoseconds, the lengths captured and on the wire")
unittest
{
    auto s = settingsOfHead(pcapHeader());
    CapturedFrame f;
    assert(readFrame(s, pcapRecord(frameA, 1_700_000_000, 123_456, false, 60), f));
    assert(f.hasTime && f.timeNs == 1_700_000_000_123_456_000 && f.frame == frameA && f.wireLength == 60);
    assert(f.link == LinkType.ethernet);
    s = settingsOfHead(pcapHeader(1, true, true));
    assert(readFrame(s, pcapRecord(frameB, 1_700_000_000, 123_456_789, true), f));
    assert(f.timeNs == 1_700_000_000_123_456_789 && f.frame == frameB);
    assert(!readFrame(s, pcapRecord(frameB, 1, 0, true)[0 .. $ - 1], f), "cut short");
}

@("readFrame: the time of pcapng in the unit of interface 0, the link of the other interfaces")
unittest
{
    CapturedFrame f;
    auto s = settingsOfHead(sectionHeader() ~ interfaceDescription());
    assert(readFrame(s, enhancedPacket(frameA, 1_700_000_000_123_456), f) && f.timeNs == 1_700_000_000_123_456_000);
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, 9));
    assert(readFrame(s, enhancedPacket(frameA, 1_700_000_000_123_456_789), f) && f.timeNs == 1_700_000_000_123_456_789);
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, 0x80 | 10));
    assert(readFrame(s, enhancedPacket(frameA, 1024 * 5 + 512), f) && f.timeNs == 5_500_000_000, "2^-10 s");
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, 0));
    assert(readFrame(s, enhancedPacket(frameA, 7), f) && f.timeNs == 7_000_000_000, "seconds");

    s = settingsOfHead(sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(113));
    assert(readFrame(s, enhancedPacket(frameA, 1, 1), f) && f.link == LinkType.linuxSll, "interface 1 like 0");
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(1));
    assert(readFrame(s, enhancedPacket(frameA, 1, 1), f) && f.link == LinkType.unknown, "interface 1 unlike 0");
    assert(f.interfaceId == 1 && !f.hasTime, "its time is in a unit not known");
    assert(readFrame(s, enhancedPacket(frameA, 1, 0), f) && f.link == LinkType.linuxSll && f.hasTime);
    assert(!readFrame(s, interfaceDescription(), f), "no packet");
}

@("scanCapture: a long run of blocks that are no records gives control back, the scan goes on past it")
unittest
{
    auto data = sectionHeader() ~ interfaceDescription();
    const s = settingsOfHead(data);
    const filler = block(5, null);
    foreach (_; 0 .. maxSkipped / filler.length + 2)
        data ~= filler;
    data ~= enhancedPacket(frameA, 1);
    size_t[4] offsets;
    const r = scanCapture(s, data, 0, offsets[], true);
    assert(r.count == 0 && r.next > 0 && r.next < data.length, "control back before the end");
    size_t next;
    assert(scanAll(s, data, true, next).length == 1 && next == data.length);
}

@("linkTypeOf: the link type numbers of pcap and pcapng")
unittest
{
    assert(linkTypeOf(1) == LinkType.ethernet);
    assert(linkTypeOf(113) == LinkType.linuxSll);
    assert(linkTypeOf(276) == LinkType.linuxSll2);
    foreach (raw; [12, 14, 101, 228, 229])
        assert(linkTypeOf(raw) == LinkType.rawIp);
    assert(linkTypeOf(0) == LinkType.nullLoopback);
    assert(linkTypeOf(108) == LinkType.loopLoopback);
    assert(linkTypeOf(147) == LinkType.unknown, "a type of the user's own");
}

@("readSettings: a decimal time unit finer than 10^-18 s is no capture read")
unittest
{
    CaptureSettings none;
    assert(!readSettings(sectionHeader() ~ interfaceDescription(1, 19), none));
    assert(readSettings(sectionHeader() ~ interfaceDescription(1, 18), none));
}

@("readFrame: pcapng in units finer than a nanosecond, decimal and binary")
unittest
{
    CapturedFrame f;
    auto s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, 12));
    assert(readFrame(s, enhancedPacket(frameA, 5_123_456_789_000), f) && f.timeNs == 5_123_456_789, "picoseconds");
    s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, 0x80 | 40));
    assert(readFrame(s, enhancedPacket(frameA, 3UL << 40 | 1UL << 39), f) && f.timeNs == 3_500_000_000, "2^-40 s");
}

@("scanCapture, readFrame: the old packet block of pcapng, its interface in 16 bits")
unittest
{
    const data = sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(113)
        ~ oldPacket(frameA, 1_700_000_000_123_456, 1);
    const s = settingsOfHead(data);
    size_t next;
    const offsets = scanAll(s, data, true, next);
    assert(offsets.length == 1);
    CapturedFrame f;
    assert(readFrame(s, captureRecordAt(s, data, offsets[0]), f));
    assert(f.frame == frameA && f.interfaceId == 1 && f.link == LinkType.linuxSll);
    assert(f.hasTime && f.timeNs == 1_700_000_000_123_456_000);
}

@("scanCapture: a block of a local type whose length reads well both ways is read in its section's order")
unittest
{
    foreach (bigEndian; [false, true])
    {
        const local = block(0x8000_0001, new ubyte[244], bigEndian); // 256 bytes: 65536 the other way
        assert(local.length == 256);
        const data = sectionHeader(bigEndian) ~ interfaceDescription(1, -1, bigEndian) ~ local
            ~ enhancedPacket(frameA, 1, 0, bigEndian) ~ new ubyte[70_000];
        const s = settingsOfHead(data);
        size_t[4] offsets;
        const r = scanCapture(s, data[0 .. $ - 70_000], 0, offsets[], true);
        assert(r.count == 1, bigEndian ? "big-endian" : "little-endian");
        assert(scanCapture(s, data, 0, offsets[], false).count == 1, "the bytes after it don't change it");
    }
}

@("scanCapture: a block that is no record, longer than a record may be, is skipped")
unittest
{
    const data = sectionHeader() ~ interfaceDescription() ~ block(5, new ubyte[maxRecordSize + 4])
        ~ enhancedPacket(frameA, 1);
    const s = settingsOfHead(data);
    size_t next;
    const offsets = scanAll(s, data, true, next);
    assert(offsets.length == 1 && next == data.length, "the packet after it is found");
    CapturedFrame f;
    assert(readFrame(s, captureRecordAt(s, data, offsets[0]), f) && f.frame == frameA);
}

@("scanCapture: a packet block longer than a record may be ends the capture, whole or cut short")
unittest
{
    const head = sectionHeader() ~ interfaceDescription() ~ enhancedPacket(frameA, 1);
    const data = head ~ enhancedPacket(new ubyte[maxRecordSize], 2) ~ enhancedPacket(frameB, 3);
    const s = settingsOfHead(data);
    size_t next;
    assert(scanAll(s, data, false, next).length == 1 && next == head.length, "waits at it");
    assert(scanAll(s, data, true, next).length == 1 && next == data.length, "the rest let go at the end");
    const cut = data[0 .. head.length + 64];
    assert(scanAll(s, cut, true, next).length == 1 && next == cut.length, "broken before its end comes");
}

@("scanCapture: a packet block cut short, whose length is long the other way round, waits in its order")
unittest
{
    foreach (bigEndian; [false, true])
    {
        const head = sectionHeader(bigEndian) ~ interfaceDescription(1, -1, bigEndian);
        const packet = enhancedPacket([1, 2, 3, 4], 1, 0, bigEndian);
        assert(packet.length == 36); // 0x2400_0000, about 600 MB, the other way
        const data = head ~ packet;
        const s = settingsOfHead(data);
        size_t next;
        const order = bigEndian ? "big-endian" : "little-endian";
        assert(scanAll(s, data[0 .. $ - 8], false, next).length == 0 && next == head.length, order);
        assert(scanAll(s, data, false, next).length == 1 && next == data.length, order);
    }
}

@("readInterfaces: of pcapng those of the first section, their link, unit, offset and snap length; of pcap its header's")
unittest
{
    const head = sectionHeader() ~ interfaceDescription(1, 9) ~ block(5, [0, 0, 0, 0])
        ~ interfaceDescription(147, 0x80 | 20, false, 128, -3600) ~ sectionHeader() ~ interfaceDescription(113);
    const table = readInterfaces(head);
    assert(table.length == 2, "the first section only");
    assert(table[0].link == LinkType.ethernet && table[0].linkNumber == 1 && table[0].exponent == 9
        && !table[0].binaryResolution && table[0].offsetSeconds == 0 && table[0].snapLength == 0 && table[0].timeKnown);
    assert(table[1].link == LinkType.unknown && table[1].linkNumber == 147 && table[1].binaryResolution
        && table[1].exponent == 20 && table[1].offsetSeconds == -3600 && table[1].snapLength == 128);
    assert(readInterfaces(sectionHeader(true) ~ interfaceDescription(276, 6, true, 64, 5)) == [
        InterfaceInfo(LinkType.linuxSll2, 276, true, false, 6, 5, 64)], "big-endian");
    assert(!readInterfaces(sectionHeader() ~ interfaceDescription(1) ~ interfaceDescription(1, 30))[1].timeKnown,
        "a unit finer than 10^-18 s");

    const pcap = readInterfaces(pcapHeader(147, true, true));
    assert(pcap.length == 1 && pcap[0].linkNumber == 147 && pcap[0].link == LinkType.unknown && pcap[0].exponent == 9);
    assert(readInterfaces(null) is null && readInterfaces(cast(const(ubyte)[]) "text\n") is null);
    assert(readInterfaces(sectionHeader()).length == 0, "no interface yet");
}

@("readInterfaces: no more than maxInterfaces")
unittest
{
    auto head = sectionHeader();
    foreach (_; 0 .. maxInterfaces + 1)
        head ~= interfaceDescription();
    assert(readInterfaces(head).length == maxInterfaces);
}

@("readFrame: each interface of the table by its link, unit and offset; one past it as the variant tells")
unittest
{
    const head = sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(1, 9, false, 0, 100);
    const s = settingsOfHead(head);
    const table = readInterfaces(head);
    CapturedFrame f;
    assert(readFrame(s, enhancedPacket(frameA, 1_700_000_000_123_456_789, 1), f, table));
    assert(f.link == LinkType.ethernet && f.linkNumber == 1 && f.hasTime);
    assert(f.timeNs == 1_700_000_100_123_456_789, "in nanoseconds, 100 s later");
    assert(readFrame(s, enhancedPacket(frameA, 1_700_000_000_123_456, 0), f, table));
    assert(f.link == LinkType.linuxSll && f.linkNumber == 113 && f.timeNs == 1_700_000_000_123_456_000);

    assert(readFrame(s, enhancedPacket(frameA, 1, 2), f, table), "past the table");
    assert(f.link == LinkType.unknown && !f.hasTime && f.linkNumber == -1, "interfaces unlike 0: not known");
    const shared_ = sectionHeader() ~ interfaceDescription(113);
    const sharedSettings = settingsOfHead(shared_);
    assert(readFrame(sharedSettings, enhancedPacket(frameA, 1, 2), f, readInterfaces(shared_)));
    assert(f.link == LinkType.linuxSll && f.hasTime, "past the table, all alike: as interface 0");
    assert(readFrame(s, enhancedPacket(frameA, 1, 1), f), "no table: by the variant");
    assert(f.link == LinkType.unknown && !f.hasTime && f.linkNumber == -1);

    const odd = sectionHeader() ~ interfaceDescription(1) ~ interfaceDescription(1, 30);
    const oddSettings = settingsOfHead(odd);
    assert(readFrame(oddSettings, enhancedPacket(frameA, 5, 1), f, readInterfaces(odd)));
    assert(f.link == LinkType.ethernet && !f.hasTime, "its unit not read: no time");
}

@("readFrame: the link number of pcap from its header")
unittest
{
    const head = pcapHeader(147);
    const s = settingsOfHead(head);
    CapturedFrame f;
    assert(readFrame(s, pcapRecord(frameA, 1, 0), f, readInterfaces(head)));
    assert(f.link == LinkType.unknown && f.linkNumber == 147 && f.hasTime);
    assert(readFrame(s, pcapRecord(frameA, 1, 0), f) && f.linkNumber == -1, "no head");
}

@("readFrame: a simple packet block cut by the snap length of interface 0, without its padding")
unittest
{
    const head = sectionHeader() ~ interfaceDescription(1, -1, false, 5);
    const spb = block(3, bytes32(7, false) ~ frameA); // 7 on the wire, 5 captured, 3 bytes of padding
    const s = settingsOfHead(head);
    CapturedFrame f;
    assert(readFrame(s, spb, f, readInterfaces(head)));
    assert(f.frame == frameA && f.wireLength == 7 && f.linkNumber == 1);
    assert(readFrame(s, spb, f) && f.frame.length == 7, "no table: the padding too");
}

@("readFrame: an offset whose time does not fit in nanoseconds gives no time")
unittest
{
    foreach (offset; [long.max, long.min, 9_300_000_000L])
    {
        const head = sectionHeader() ~ interfaceDescription(1, -1, false, 0, offset);
        const s = settingsOfHead(head);
        CapturedFrame f;
        assert(readFrame(s, enhancedPacket(frameA, 1_700_000_000_000_000), f, readInterfaces(head)));
        assert(!f.hasTime && f.frame == frameA);
    }
}

@("frameAt: the frame and link the full read gives: pcap and every packet block, either byte order, any interface")
unittest
{
    foreach (big; [false, true])
    {
        const pcap = pcapHeader(113, big) ~ pcapRecord(frameA, 1, 2, big);
        const interfaces = sectionHeader(big) ~ interfaceDescription(113, -1, big) ~ interfaceDescription(1, -1, big);
        const(ubyte)[][] captures = [
            pcap,
            interfaces ~ enhancedPacket(frameA, 5, 0, big),
            interfaces ~ enhancedPacket(frameA, 5, 1, big),
            interfaces ~ enhancedPacket(frameA, 5, 7, big), // not told: its link unknown
            interfaces ~ simplePacket(frameA, big),
            interfaces ~ oldPacket(frameA, 5, 1, big),
        ];
        foreach (data; captures)
        {
            const s = settingsOfHead(data);
            const table = readInterfaces(data);
            size_t next;
            const offsets = scanAll(s, data, true, next);
            assert(offsets.length == 1);
            const(ubyte)[] frame;
            LinkType link;
            RawFrame whole;
            assert(frameAt(s, data, offsets[0], table, frame, link));
            assert(rawFrameAt(s, data, offsets[0], whole, table));
            assert(frame == whole.frame && link == whole.link && frame == frameA);
        }
    }
}

@("scanCapture: zeros in a pcap (a file not written to its end) are no records")
unittest
{
    const data = pcapHeader() ~ pcapRecord(frameA, 1, 0) ~ new ubyte[160] ~ pcapRecord(frameB, 2, 0) ~ new ubyte[40];
    const s = settingsOfHead(data);
    size_t next;
    assert(scanAll(s, data, true, next) == [24, 45 + 160] && next == data.length);
    assert(captureRecordAt(s, data, 45).length == 0);
}

@("readFrame: a time of pcapng that does not fit in nanoseconds is none")
unittest
{
    foreach (resolution; [0, 3, 0x80, 0x81]) // seconds, milliseconds, 2^0, 2^-1
    {
        const s = settingsOfHead(sectionHeader() ~ interfaceDescription(1, resolution));
        CapturedFrame f;
        assert(readFrame(s, enhancedPacket(frameA, ulong.max / 2), f));
        assert(!f.hasTime && f.frame == frameA);
    }
}
