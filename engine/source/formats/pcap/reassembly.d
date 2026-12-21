//! What of a frame of a capture is a byte range of a bigger message (a fragment of an IP packet,
//! a segment of SOME/IP-TP), and the message joined of the ranges (PcapFormat is a PartedFormat
//! by it). The ranges of one message share a key of 128 bits; they come in any order.
module formats.pcap.reassembly;

import formats.net.packet;
import formats.pcap.capture : CapturedFrame;
import formats.someip.message : isSomeipSegment, joinedSomeipHeader, SomeipSegment, someipHeaderSize,
    someipSegmentOf, someipTpFlag;
import log_core.log_format : maxJoinedParts, RecordPart;
import log_core.log_message : LogMessage;
import utils.short_line : ShortLine;

//! @returns true if the frame is a fragment of an IP packet or a SOME/IP-TP segment: asked of
//! every frame, a look at its headers only
bool isRange(const(ubyte)[] frame, LinkType link) pure nothrow @nogc
{
    if (plainlyWhole(frame, link))
        return false;
    IpLayer ip;
    if (!readIpLayer(frame, link, ip))
        return false;
    const(ubyte)[] message;
    return ip.fragment || tpSegmentOf(ip, message);
}

//! @returns the range of the frame; only its time if it is none
RecordPart rangeOf(ref const CapturedFrame captured) pure nothrow @nogc
{
    RecordPart part;
    if (captured.hasTime)
        part.time = captured.timeNs;
    IpLayer ip;
    if (!readIpLayer(captured.frame, captured.link, ip))
        return part;
    Key key;
    const(ubyte)[] message;
    if (ip.fragment)
    {
        key.put(1).put32(captured.interfaceId).put32(ip.vlan).put(ip.src).put(ip.dst).put(ip.protocol).put32(ip.id);
        part.rangeAt = ip.offset;
        part.rangeLength = cast(uint) ip.data.length; // as captured: a frame cut is not whole
        part.rangeLast = !ip.moreFragments;
    }
    else if (tpSegmentOf(ip, message))
    {
        const segment = someipSegmentOf(message);
        // The ports, then what the header says
        key.put(2).put32(captured.interfaceId).put32(ip.vlan).put(ip.src).put(ip.dst).put(ip.data[0 .. 4])
            .put(segment.identity[]);
        part.rangeAt = segment.at;
        part.rangeLength = cast(uint) segment.bytes.length;
        part.rangeLast = segment.last;
        part.rangeKeyRepeats = true; // a sender without session handling keeps the Request ID
    }
    else
        return part;
    part.isRange = true;
    part.sender = key.digest;
    return part;
}

//! @brief Joins the ranges of `frames` (in the order they came, the first the head) into `packet`,
//! its payload in `msg.scratch`, `mark` what is missing of it, empty for a whole message
//! @returns false if the head holds no range
bool joinRanges(ref LogMessage!wchar msg, const(CapturedFrame)[] frames, out Packet packet,
    ref ShortLine mark) nothrow @nogc
{
    IpLayer head;
    if (!readIpLayer(frames[0].frame, frames[0].link, head))
        return false;
    const(ubyte)[] message;
    const fragments = head.fragment;
    if (!fragments && !tpSegmentOf(head, message))
        return false;

    Piece[maxJoinedParts] pieces = void;
    size_t count;
    ulong total; // of the message's data, 0 until a last range tells it
    foreach (ref f; frames[0 .. frames.length < maxJoinedParts ? $ : maxJoinedParts])
    {
        IpLayer ip;
        if (!readIpLayer(f.frame, f.link, ip))
            continue;
        Piece p;
        const(ubyte)[] datagram;
        ulong wire;
        bool last;
        if (fragments && ip.fragment)
        {
            p = Piece(ip.offset, ip.data);
            wire = ip.wireLength;
            last = !ip.moreFragments;
        }
        else if (!fragments && tpSegmentOf(ip, datagram))
        {
            const segment = someipSegmentOf(datagram);
            p = Piece(segment.at, segment.bytes);
            wire = segment.wireLength;
            last = segment.last;
        }
        else
            continue;
        if (last)
            total = p.at + wire;
        // Kept in the order of their places
        size_t i = count++;
        for (; i != 0 && pieces[i - 1].at > p.at; --i)
            pieces[i] = pieces[i - 1];
        pieces[i] = p;
    }

    // Laid out from the start while nothing is missing; the bytes that came are counted once
    const prefix = fragments ? 0 : someipHeaderSize;
    ulong inTurn, came, end;
    foreach (ref p; pieces[0 .. count])
    {
        const upTo = p.at + cast(ulong) p.bytes.length;
        if (upTo > end)
        {
            came += upTo - (p.at > end ? p.at : end);
            end = upTo;
        }
        if (p.at <= inTurn && upTo > inTurn)
            inTurn = upTo;
    }
    auto buffer = msg.scratch(prefix + cast(size_t) inTurn);
    if (buffer.length < prefix)
        return false;
    ulong laid;
    foreach (ref p; pieces[0 .. count])
    {
        const upTo = p.at + cast(ulong) p.bytes.length;
        if (p.at > laid || upTo <= laid)
            continue;
        const from = prefix + cast(size_t) laid;
        if (from >= buffer.length)
            break;
        auto bytes = p.bytes[cast(size_t)(laid - p.at) .. $];
        if (bytes.length > buffer.length - from)
            bytes = bytes[0 .. buffer.length - from];
        buffer[from .. from + bytes.length] = bytes[];
        laid = upTo;
    }

    if (total == 0)
        mark.put("[").dec(came).put(" bytes, end missing]");
    else if (came < total)
        mark.put("[").dec(came).put(" of ").dec(total).put(" bytes]");
    else if (prefix + total > buffer.length)
        mark.put("[cut to ").dec(buffer.length).put(" bytes]");

    packet = readPacket(frames[0].frame, frames[0].link);
    if (fragments)
    {
        if (buffer.length != 0)
        {
            packet.fragment = false;
            packet.payload = buffer;
            readTransport(packet, buffer);
        }
    }
    else
    {
        joinedSomeipHeader(message, buffer.length - someipHeaderSize, buffer);
        packet.payload = buffer;
    }
    return true;
}

@("isRange: fragments and TP segments are ranges, other frames are not, with VLAN tags or without")
unittest
{
    import formats.net.testing_utils : ethernet, etherIpv4, ipv4, protoTcp, protoUdp, tcp, udp;
    import formats.someip.testing_utils : someipMessage;

    const message = someipMessage(0x1234, 0x0001, 0x0010, 0x0001, 0x02, 0, new ubyte[16]);
    auto segment = someipMessage(0x1234, 0x0001, 0x0010, 0x0001, 0x22, 0, new ubyte[4 + 16]);
    const ubyte[4] a = [10, 0, 0, 1], b = [10, 0, 0, 2];
    const packets = [
        ipv4(protoUdp, a, b, udp(1, 2, message)),
        ipv4(protoUdp, a, b, udp(1, 2, segment)),
        ipv4(protoUdp, a, b, udp(1, 2, message)[0 .. 16], 0x2000),
        ipv4(protoUdp, a, b, message, 2), // the middle of a datagram
        ipv4(protoTcp, a, b, tcp(1, 2, message)),
        ipv4(protoUdp, a, b, udp(1, 2, null)),
    ];
    const bool[] expected = [false, true, true, true, false, false];
    ushort[][] tags = [null, [cast(ushort) 5], [cast(ushort) 6, cast(ushort) 5]];
    foreach (vlans; tags)
        foreach (i, packet; packets)
            assert(isRange(ethernet(etherIpv4, packet, vlans), LinkType.ethernet) == expected[i]);
}

private:

// The usual frame, an IPv4 packet over Ethernet, with 802.1Q tags or without, told to be no range by a few
// bytes: not a fragment, and not UDP, or the TP bit of the type byte of a message in it unset.
// false when not sure: the headers are read then (isRange)
bool plainlyWhole(const(ubyte)[] f, LinkType link) pure nothrow @nogc
{
    if (link != LinkType.ethernet || f.length < 34)
        return false;
    size_t ip = 14; // its start: the EtherType is the two bytes before
    while (ip + 4 <= f.length && f[ip - 2] == 0x81 && f[ip - 1] == 0x00)
        ip += 4;
    if (ip + 20 > f.length || f[ip - 2] != 0x08 || f[ip - 1] != 0x00 || f[ip] >> 4 != 4)
        return false;
    if ((f[ip + 6] & 0x3F) != 0 || f[ip + 7] != 0) // more fragments, or a fragment offset
        return false;
    if (f[ip + 9] != 17)
        return true;
    const type = ip + (f[ip] & 0x0F) * 4 + 8 + 14;
    return type < f.length && (f[type] & someipTpFlag) == 0;
}

// A range of a message
struct Piece
{
    uint at;
    const(ubyte)[] bytes;
}

// A datagram of UDP that holds exactly one SOME/IP-TP segment, `message` its payload as far as
// captured
bool tpSegmentOf(ref const IpLayer ip, out const(ubyte)[] message) pure nothrow @nogc
{
    if (ip.fragment || ip.protocol != 17 || ip.data.length < 8)
        return false;
    const length = ip.data[4] << 8 | ip.data[5];
    if (length < 8)
        return false;
    const m = ip.data[8 .. length < ip.data.length ? length : $];
    if (!isSomeipSegment(m, length - 8))
        return false;
    message = m;
    return true;
}

// The key of a message's ranges: two 64-bit FNV-1a hashes of what the ranges share
struct Key
{
    private ulong _a = 0xCBF29CE484222325;
    private ulong _b = 0x84222325CBF29CE4;

    ref Key put(uint b) return pure nothrow @nogc
    {
        _a = (_a ^ (b & 0xFF)) * 0x100000001B3;
        _b = (_b ^ (b & 0xFF)) * 0x100000001B3 + 1;
        return this;
    }

    ref Key put(const(ubyte)[] bytes) return pure nothrow @nogc
    {
        foreach (b; bytes)
            put(cast(uint) b);
        return this;
    }

    ref Key put32(uint v) return pure nothrow @nogc
    {
        return put(v >> 24).put(v >> 16).put(v >> 8).put(v);
    }

    ubyte[16] digest() const pure nothrow @nogc
    {
        ubyte[16] d;
        foreach (i; 0 .. 8)
        {
            d[i] = cast(ubyte)(_a >> (8 * i));
            d[8 + i] = cast(ubyte)(_b >> (8 * i));
        }
        return d;
    }
}
