//! The captures of the log generator (pcap, pcapng): SOME/IP messages a host sends to another over
//! UDP or TCP, written as the frames of Ethernet and IPv4 a capture on their link holds. A long
//! datagram is cut into IP fragments or its long messages into SOME/IP-TP segments, a stream into
//! segments at the MSS; segments are sent again, frames overtaken by later ones, as the options ask
//! (GenOptions, formats/generator/content). Not in the program: only in unittests and with
//! -d-version=LogGenerator.
module formats.generator.pcap;

version (unittest)
    version = LogGeneratorCode;
else version (LogGenerator)
    version = LogGeneratorCode;

version (LogGeneratorCode):

import formats.generator.content : GenFormat, GenOptions, RecordContent, Rng;
import formats.net.testing_utils : be16, be32, ethernet, etherIpv4, ipv4, protoTcp, protoUdp, tcp, udp;
import formats.pcap.testing_utils : enhancedPacket, interfaceDescription, pcapHeader, pcapRecord, sectionHeader;
import formats.someip.testing_utils : someipMessage, tpSegment;
import log_core.log_level : LogLevel;

//! What a capture writer sent, besides its messages
struct CaptureCounts
{
    ulong frames;
    ulong split; // messages over more than one TCP segment
    ulong fragments; // frames of a fragment of an IP packet
    ulong tpSegments; // frames of a SOME/IP-TP segment
    ulong retransmitted; // TCP segments sent again
    ulong reordered; // frames overtaken by later ones
    ulong acks; // TCP segments without payload
    ulong dropped; // fragments and TP segments lost
    ulong other; // datagrams that are not SOME/IP
}

//! @returns the bytes a capture of `format` begins with: the header of pcap, or the section of
//! pcapng and its one interface (Ethernet, microseconds)
ubyte[] captureHead(GenFormat format)
{
    return format == GenFormat.pcapng ? sectionHeader() ~ interfaceDescription() : pcapHeader();
}

//! The ports: SOME/IP of a server, and the client's of a host for its stream
enum ushort someipPort = 30_501, clientPortBase = 49_152;

//! The longest UDP payload an IPv4 packet holds
private enum uint maxUdpPayload = 65_535 - 20 - 8;

//! Sends the messages of hosts as the frames of a capture, each frame as a record of the capture
//! to a sink. A host sends to the next one (the last to the first), over UDP or over its one TCP
//! stream; a message's client is its host, its session counts the host's messages from 1.
struct CaptureWriter
{
    alias Sink = void delegate(const(ubyte)[] record);

    private const GenOptions _options;
    private Host[] _hosts;
    private Overtaken _overtaken;
    private long _lastUs; // the time of the last frame written: a capture's times never go back
    CaptureCounts counts;

    this(in GenOptions options)
    {
        _options = options;
        _hosts = new Host[options.ecus];
    }

    //! Sends `batch`, messages of the host of its first one, at once: in one datagram (some as TP
    //! segments) or in one write to the host's stream
    void send(ref Rng rng, const(RecordContent)[] batch, scope Sink sink)
    {
        const host = batch[0].ecu;
        const timeUs = batch[$ - 1].timeUs;
        const(ubyte)[][] messages;
        foreach (ref r; batch)
            messages ~= messageOf(r, host);
        if (rng.chance(_options.tcp))
            sendStream(rng, host, messages, timeUs, sink);
        else
            sendDatagrams(rng, host, messages, timeUs, sink);
        if (rng.chance(_options.otherUdp))
            sendOther(rng, host, timeUs, sink);
    }

    // A datagram of random bytes between two ports that are not SOME/IP's
    private void sendOther(ref Rng rng, uint host, long timeUs, scope Sink sink)
    {
        auto bytes = new ubyte[rng.between(8, 200)];
        foreach (ref b; bytes)
            b = cast(ubyte) rng.below(256);
        counts.other++;
        frameOut(rng, ethernet(etherIpv4, ipv4(protoUdp, ipOf(host), ipOf(peerOf(host)),
            udp(5000, 5001, bytes), 0, _hosts[host].nextIpId())), timeUs, false, sink);
    }

    // A fragment or a TP segment, the `index`th of its message: lost, or `spread` frames after
    // the one before it, or written as any frame that may be overtaken
    private void partOut(ref Rng rng, const(ubyte)[] frame, size_t index, long timeUs, scope Sink sink)
    {
        if (rng.chance(_options.drop))
        {
            counts.dropped++;
            return;
        }
        if (_options.spread && index != 0)
        {
            _overtaken.add(frame, timeUs, cast(uint)(index * _options.spread));
            return;
        }
        frameOut(rng, frame, timeUs, true, sink);
    }

    //! Writes the frames still overtaken: the capture ends
    void flush(scope Sink sink)
    {
        foreach (frame; _overtaken.takeAll())
            write(frame.bytes, frame.timeUs, sink);
    }

    private const(ubyte)[] messageOf(ref const RecordContent r, uint host)
    {
        ubyte type, returnCode;
        if (r.level == LogLevel.Fatal || r.level == LogLevel.Error)
        {
            type = 0x81; // Error
            returnCode = 0x01; // E_NOT_OK
        }
        else
            type = r.counter % 3 == 0 ? 0x00 : r.counter % 3 == 1 ? 0x80 : 0x02; // Request, Response, Notification
        const method = cast(ushort)((type == 0x02 ? 0x8001 : 0x0001) + r.context);
        auto h = &_hosts[host];
        h.session = cast(ushort)(h.session == ushort.max ? 1 : h.session + 1);
        return someipMessage(cast(ushort)(0x1000 + r.app), method, cast(ushort)(0x0100 + host), h.session, type,
            returnCode, cast(const(ubyte)[]) r.text);
    }

    private void sendDatagrams(ref Rng rng, uint host, const(ubyte)[][] messages, long timeUs, scope Sink sink)
    {
        const(ubyte)[] datagram;
        foreach (m; messages)
        {
            if (20 + 8 + m.length > _options.mtu && rng.chance(_options.someipTp))
            {
                sendTp(rng, host, m, timeUs, sink);
                continue;
            }
            if (datagram.length + m.length > maxUdpPayload)
            {
                sendUdp(rng, host, datagram, timeUs, false, sink);
                datagram = null;
            }
            datagram ~= m;
        }
        if (datagram.length)
            sendUdp(rng, host, datagram, timeUs, false, sink);
    }

    // A long message as SOME/IP-TP segments, each in a datagram of its own that fits a packet: the
    // header of the message with the TP flag, the offset of the segment and whether more follow
    private void sendTp(ref Rng rng, uint host, const(ubyte)[] message, long timeUs, scope Sink sink)
    {
        const payload = message[16 .. $];
        const most = (_options.mtu - 20 - 8 - 16 - 4) / 16 * 16; // all but the last are of 16 bytes
        size_t index = 0;
        for (size_t at = 0; at < payload.length; at += most, ++index)
        {
            const segment = tpSegment(message, at, most);
            counts.tpSegments++;
            sendUdp(rng, host, segment, timeUs, true, sink, index);
        }
    }

    // A datagram in a packet, or in fragments of the MTU if it is longer
    // `segment`: the index of a TP segment in its message
    private void sendUdp(ref Rng rng, uint host, const(ubyte)[] payload, long timeUs, bool mayOvertake,
        scope Sink sink, size_t segment = size_t.max)
    {
        const datagram = udp(someipPort, someipPort, payload);
        const id = _hosts[host].nextIpId();
        if (20 + datagram.length <= _options.mtu)
        {
            const frame = ethernet(etherIpv4, ipv4(protoUdp, ipOf(host), ipOf(peerOf(host)), datagram, 0, id));
            if (segment != size_t.max)
                partOut(rng, frame, segment, timeUs, sink);
            else
                frameOut(rng, frame, timeUs, mayOvertake, sink);
            return;
        }
        const most = (_options.mtu - 20) / 8 * 8;
        size_t index = 0;
        for (size_t at = 0; at < datagram.length; at += most, ++index)
        {
            const more = at + most < datagram.length;
            const flags = cast(ushort)(at / 8 | (more ? 0x2000 : 0));
            const piece = datagram[at .. more ? at + most : $];
            counts.fragments++;
            partOut(rng, ethernet(etherIpv4, ipv4(protoUdp, ipOf(host), ipOf(peerOf(host)), piece, flags, id)),
                index, timeUs, sink);
        }
    }

    // The messages written at once to the host's stream, in segments of the MSS; a segment may be
    // sent again, or answered by an ACK of the peer
    private void sendStream(ref Rng rng, uint host, const(ubyte)[][] messages, long timeUs, scope Sink sink)
    {
        const(ubyte)[] bytes;
        foreach (m; messages)
        {
            // a write starts a segment: a message is split if its first and last bytes are in two
            if (bytes.length / _options.mss != (bytes.length + m.length - 1) / _options.mss)
                counts.split++;
            bytes ~= m;
        }
        auto h = &_hosts[host];
        if (!h.streamOpen)
        {
            // half the streams start near the end of the numbers: they go past 2^32 soon
            h.seq = rng.chance(0.5) ? cast(uint)(uint.max - rng.below(65_536)) : cast(uint) rng.next();
            h.streamOpen = true;
        }
        const clientPort = cast(ushort)(clientPortBase + host);
        for (size_t at = 0; at < bytes.length; at += _options.mss)
        {
            const piece = bytes[at .. at + _options.mss < bytes.length ? at + _options.mss : $];
            const frame = ethernet(etherIpv4, ipv4(protoTcp, ipOf(host), ipOf(peerOf(host)),
                tcp(clientPort, someipPort, piece, h.seq), 0, h.nextIpId()));
            const start = h.seq;
            h.seq += cast(uint) piece.length;
            frameOut(rng, frame, timeUs, true, sink, Gap(true, host, start));
            if (rng.chance(_options.retransmit))
            {
                counts.retransmitted++;
                _overtaken.add(frame, timeUs, cast(uint) rng.between(1, maxOvertaking));
            }
            if (rng.chance(_options.acks))
            {
                counts.acks++;
                const peer = peerOf(host);
                // the peer has the bytes up to the first segment still held back
                const acked = _overtaken.firstGap(host, h.seq);
                frameOut(rng, ethernet(etherIpv4, ipv4(protoTcp, ipOf(peer), ipOf(host), tcp(someipPort, clientPort,
                    null, 1, acked, 0x10), 0, _hosts[peer].nextIpId())), timeUs, false, sink);
            }
        }
    }

    // A frame written now, or held back to go out after a few more if it may be overtaken; `gap`
    // the bytes of a stream that are missing while it is held
    private void frameOut(ref Rng rng, const(ubyte)[] frame, long timeUs, bool mayOvertake, scope Sink sink,
        Gap gap = Gap.init)
    {
        if (mayOvertake && rng.chance(_options.reorder))
        {
            counts.reordered++;
            _overtaken.add(frame, timeUs, cast(uint) rng.between(1, maxOvertaking), gap);
            return;
        }
        write(frame, timeUs, sink);
        foreach (due; _overtaken.afterFrame())
            write(due.bytes, due.timeUs, sink);
    }

    private void write(const(ubyte)[] frame, long timeUs, scope Sink sink)
    {
        if (timeUs < _lastUs)
            timeUs = _lastUs; // a frame held back is captured when it comes
        _lastUs = timeUs;
        counts.frames++;
        if (_options.format == GenFormat.pcapng)
            sink(enhancedPacket(frame, timeUs));
        else
            sink(pcapRecord(frame, cast(uint)(timeUs / 1_000_000), cast(uint)(timeUs % 1_000_000)));
    }

    private uint peerOf(uint host) const
    {
        return (host + 1) % cast(uint) _hosts.length;
    }
}

//! The most frames a frame held back is overtaken by
enum uint maxOvertaking = 8;

//! @returns the IPv4 address of a host: 10.0.x.y from 10.0.0.1
ubyte[4] ipOf(uint host) pure nothrow @nogc @safe
{
    return [10, 0, cast(ubyte)((host + 1) >> 8), cast(ubyte)(host + 1)];
}

// What a host has sent so far
private struct Host
{
    ushort session; // of its last message
    ushort ipId; // of its last packet
    bool streamOpen;
    uint seq; // the next of its stream

    ushort nextIpId()
    {
        return ++ipId;
    }
}

// The bytes of a host's stream a held segment leaves missing until it comes: from `seq` on
private struct Gap
{
    bool any; // a segment of a stream; a copy sent again leaves no gap: the bytes came before
    uint host;
    uint seq;
}

// The frames held back, each until a number of frames has been written after it
private struct Overtaken
{
    static struct Frame
    {
        const(ubyte)[] bytes;
        long timeUs;
        uint left; // frames still to be written before it
        Gap gap;
    }

    private Frame[] _frames;

    void add(const(ubyte)[] bytes, long timeUs, uint after, Gap gap = Gap.init)
    {
        _frames ~= Frame(bytes, timeUs, after, gap);
    }

    // @returns where the bytes of `host`'s stream that came in turn end: at the first segment
    // held back, else at `end`, the end of all written (sequence numbers compared across 2^32)
    uint firstGap(uint host, uint end) const
    {
        foreach (f; _frames)
            if (f.gap.any && f.gap.host == host && cast(int)(f.gap.seq - end) < 0)
                end = f.gap.seq;
        return end;
    }

    // A frame was written: @returns those whose turn came, in the order they were held back
    Frame[] afterFrame()
    {
        Frame[] due, kept;
        foreach (f; _frames)
        {
            if (--f.left == 0)
                due ~= f;
            else
                kept ~= f;
        }
        _frames = kept;
        return due;
    }

    Frame[] takeAll()
    {
        auto all = _frames;
        _frames = null;
        return all;
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.generator.generator : GenStats, generateLog, formatIds, generated, genFormatNames, optionsOf,
        readAll;

    private immutable GenFormat[] captures = [GenFormat.pcap, GenFormat.pcapng];

    // Options of a capture that send messages every way the generator has
    private GenOptions everyWay(GenFormat format, ulong count)
    {
        auto o = optionsOf(format, count);
        o.ecus = 3;
        o.tcp = 0.5;
        o.payloadMin = 10;
        o.payloadMax = 4000;
        o.mss = 536;
        o.batchMin = 1;
        o.batchMax = 4;
        o.someipTp = 0.5;
        o.retransmit = 0.05;
        o.reorder = 0.05;
        o.acks = 0.3;
        return o;
    }

    private ushort be16At(const(ubyte)[] d, size_t at)
    {
        return cast(ushort)(d[at] << 8 | d[at + 1]);
    }

    private uint be32At(const(ubyte)[] d, size_t at)
    {
        return cast(uint) d[at] << 24 | d[at + 1] << 16 | d[at + 2] << 8 | d[at + 3];
    }

    // The frames of a capture of the generator: pcap or pcapng with one interface, little-endian
    private const(ubyte)[][] framesOf(const(ubyte)[] data)
    {
        import std.bitmanip : littleEndianToNative;

        uint le32(size_t at)
        {
            ubyte[4] b = data[at .. at + 4];
            return littleEndianToNative!uint(b);
        }

        const(ubyte)[][] frames;
        const pcapng = le32(0) == 0x0A0D_0D0A;
        size_t at = pcapng ? 0 : 24;
        while (at + 16 <= data.length)
        {
            const total = pcapng ? le32(at + 4) : 16 + le32(at + 8);
            if (at + total > data.length)
                break; // cut
            if (!pcapng)
                frames ~= data[at + 16 .. at + total];
            else if (le32(at) == 6) // an enhanced packet block
                frames ~= data[at + 28 .. at + 28 + le32(at + 20)];
            at += total;
        }
        return frames;
    }

    // A frame of the generator as its tests read it: Ethernet, IPv4, then UDP or TCP
    private struct TestFrame
    {
        ubyte[4] src, dst;
        ushort ipId;
        uint fragmentOffset; // in bytes
        bool moreFragments;
        ubyte protocol;
        const(ubyte)[] ipPayload; // of a whole packet or a fragment
        ushort srcPort, dstPort; // of the first fragment or a whole packet
        uint seq; // TCP
        uint ack;
        const(ubyte)[] payload; // above UDP or TCP

        bool fragment() const
        {
            return moreFragments || fragmentOffset != 0;
        }
    }

    private TestFrame readTestFrame(const(ubyte)[] frame)
    {
        TestFrame f;
        assert(be16At(frame, 12) == 0x0800, "an IPv4 packet over Ethernet");
        const ip = frame[14 .. $];
        assert(be16At(ip, 2) == ip.length, "the length of the packet is that of its frame");
        f.ipId = be16At(ip, 4);
        const flags = be16At(ip, 6);
        f.moreFragments = (flags & 0x2000) != 0;
        f.fragmentOffset = (flags & 0x1FFF) * 8;
        f.protocol = ip[9];
        f.src = ip[12 .. 16];
        f.dst = ip[16 .. 20];
        f.ipPayload = ip[20 .. $];
        if (f.fragment && f.fragmentOffset != 0)
            return f;
        f.srcPort = be16At(f.ipPayload, 0);
        f.dstPort = be16At(f.ipPayload, 2);
        if (f.protocol == 6)
        {
            f.seq = be32At(f.ipPayload, 4);
            f.ack = be32At(f.ipPayload, 8);
            f.payload = f.ipPayload[(f.ipPayload[12] >> 4) * 4 .. $];
        }
        else if (!f.fragment)
            f.payload = f.ipPayload[8 .. $];
        return f;
    }

    // The SOME/IP messages of `bytes`, one after another, as a datagram or a stream holds them;
    // asserts that they end where `bytes` do
    private const(ubyte)[][] splitMessages(const(ubyte)[] bytes)
    {
        const(ubyte)[][] messages;
        while (bytes.length)
        {
            assert(bytes.length >= 16, "a whole SOME/IP header");
            const total = 8 + be32At(bytes, 4);
            assert(total <= bytes.length, "a whole SOME/IP message");
            messages ~= bytes[0 .. total];
            bytes = bytes[total .. $];
        }
        return messages;
    }

    // What a capture of the generator sends, as its tests join it again
    private struct Joined
    {
        const(ubyte)[][] messages; // whole, in no particular order; a TP message as one
        bool seqWrapped; // a stream's sequence numbers went past 2^32
    }

    // Joins the IP fragments, the TCP streams and the SOME/IP-TP segments of a capture of the
    // generator; asserts what joining must not meet (a gap, a message cut)
    private Joined joinCapture(const(ubyte)[] data)
    {
        import std.algorithm : sort;
        import std.format : format;

        static struct Piece
        {
            long at; // of the data joined
            const(ubyte)[] bytes;
            bool last; // nothing follows it (a fragment or a TP segment)
        }

        static const(ubyte)[] joined(Piece[] pieces, bool knownEnd)
        {
            pieces.sort!((a, b) => a.at < b.at);
            const(ubyte)[] all;
            long end = pieces[0].at;
            bool ended = false;
            foreach (p; pieces)
            {
                if (p.at + cast(long) p.bytes.length <= end)
                    continue; // all of it came before: a retransmission
                assert(p.at <= end, format("a gap of %s bytes", p.at - end));
                all ~= p.bytes[cast(size_t)(end - p.at) .. $];
                end = p.at + p.bytes.length;
                ended |= p.last;
            }
            assert(!knownEnd || ended, "the last piece came");
            return all;
        }

        Joined result;
        Piece[][string] packets, streams, tpMessages;
        ubyte[16][string] tpHeads;
        uint[string] firstSeq;
        const(ubyte)[][] datagrams;
        foreach (frame; framesOf(data))
        {
            const f = readTestFrame(frame);
            const key = format("%s>%s", f.src, f.dst);
            if (f.fragment)
                packets[format("%s#%s/%s", key, f.ipId, f.protocol)] ~= Piece(f.fragmentOffset, f.ipPayload,
                    !f.moreFragments);
            else if (f.protocol == 17)
                datagrams ~= f.payload;
            else if (f.payload.length)
            {
                const stream = format("%s:%s>%s", key, f.srcPort, f.dstPort);
                if (stream !in firstSeq)
                    firstSeq[stream] = f.seq;
                // a stream starts at its first segment but for a few overtaking it: signed distances
                const at = cast(int)(f.seq - firstSeq[stream]);
                streams[stream] ~= Piece(at, f.payload);
                result.seqWrapped |= f.seq < firstSeq[stream] && at > 0;
            }
        }
        foreach (pieces; packets)
            datagrams ~= joined(pieces, true)[8 .. $]; // the UDP header
        const(ubyte)[][] messages;
        foreach (datagram; datagrams)
            messages ~= splitMessages(datagram);
        foreach (pieces; streams)
            messages ~= splitMessages(joined(pieces, false));
        foreach (m; messages)
        {
            if ((m[14] & 0x20) == 0)
            {
                result.messages ~= m;
                continue;
            }
            const tp = be32At(m, 16);
            const key = format("%s", m[0 .. 4] ~ m[8 .. 12]);
            tpMessages[key] ~= Piece(tp & ~0xFu, m[20 .. $], (tp & 1) == 0);
            tpHeads[key] = m[0 .. 16];
        }
        foreach (key, pieces; tpMessages)
        {
            const payload = joined(pieces, true);
            ubyte[] m = tpHeads[key][].dup ~ payload;
            const length = cast(uint)(8 + payload.length);
            m[4 .. 8] = [cast(ubyte)(length >> 24), cast(ubyte)(length >> 16), cast(ubyte)(length >> 8),
                cast(ubyte) length];
            m[14] &= ~0x20;
            result.messages ~= m;
        }
        return result;
    }

    // Asserts that `messages` are those of `count` records: each sender's sessions from 1 on, once each
    private void assertAllSent(in const(ubyte)[][] messages, ulong count, string what)
    {
        import std.format : format;

        uint[ushort] sessions; // the highest of each client
        bool[uint] seen;
        foreach (m; messages)
        {
            const client = be16At(m, 8), session = be16At(m, 10);
            const id = cast(uint) client << 16 | session;
            assert(id !in seen, format("%s: a message sent once", what));
            seen[id] = true;
            if (session > sessions.get(client, 0))
                sessions[client] = session;
        }
        ulong total = 0;
        foreach (highest; sessions)
            total += highest;
        assert(messages.length == count && total == count,
            format("%s: %s messages of %s records, sessions without a gap", what, messages.length, count));
    }
}

@("generateLog: a capture of the same seed is the same, of another seed another")
unittest
{
    foreach (format; captures)
    {
        auto o = everyWay(format, 300);
        const first = generated(o);
        assert(first.length > 0 && generated(o) == first, genFormatNames[format]);
        o.seed = 2;
        assert(generated(o) != first, genFormatNames[format]);
    }
}

@("generateLog: a capture is detected as one and every frame of it is read")
unittest
{
    foreach (format; captures)
    {
        GenStats stats;
        const read = readAll(generated(everyWay(format, 500), stats), format);
        assert(stats.records == 500 && stats.frames > 500, genFormatNames[format]);
        assert(read.formatId == formatIds[format], genFormatNames[format]);
        assert(read.records == stats.frames && read.decoded == stats.frames, genFormatNames[format]);
    }
}

@("generateLog: the messages of a capture are whole again once its fragments, streams and TP segments are joined")
unittest
{
    foreach (format; captures)
    {
        GenStats stats;
        const o = everyWay(format, 1000);
        const data = generated(o, stats);
        assertAllSent(joinCapture(data).messages, 1000, genFormatNames[format]);
        assert(stats.split > 0 && stats.fragments > 0 && stats.tpSegments > 0 && stats.retransmitted > 0
            && stats.reordered > 0 && stats.acks > 0, "every way is taken");
        foreach (frame; framesOf(data))
        {
            const f = readTestFrame(frame);
            assert(f.protocol == 6 ? f.payload.length <= o.mss : 14 + 20 + f.ipPayload.length <= 14 + o.mtu,
                "a segment within the MSS, a packet within the MTU");
        }
    }
}

@("generateLog: a capture of UDP alone, one message a datagram, is a frame a message")
unittest
{
    auto o = optionsOf(GenFormat.pcap, 300);
    GenStats stats;
    const data = generated(o, stats);
    assert(stats.frames == 300 && stats.split == 0 && stats.fragments == 0 && stats.acks == 0);
    assertAllSent(joinCapture(data).messages, 300, "UDP");
}

@("generateLog: the sequence numbers of a TCP stream may go past 2^32")
unittest
{
    auto o = optionsOf(GenFormat.pcap, 3000);
    o.tcp = 1;
    o.ecus = 4;
    o.payloadMin = 100;
    o.payloadMax = 400;
    const joined = joinCapture(generated(o));
    assert(joined.seqWrapped);
    assertAllSent(joined.messages, 3000, "wrapped");
}

@("generateLog: a capture reaches a size by whole frames, its last frame may be cut")
unittest
{
    foreach (format; captures)
    {
        auto o = everyWay(format, 0);
        o.count = 0;
        o.size = 200_000;
        GenStats stats;
        auto data = generated(o, stats);
        // the last batch, of long messages, goes past the size
        assert(data.length == stats.bytes && data.length >= 200_000
            && data.length < 200_000 + o.batchMax * (o.payloadMax + 1000), genFormatNames[format]);
        assert(readAll(data, format).records == stats.frames, genFormatNames[format]);

        o.size = 0;
        o.count = 100;
        o.truncate = true;
        data = generated(o, stats);
        assert(stats.truncated && readAll(data, format).records == stats.frames - 1, genFormatNames[format]);
    }
}

@("generateLog: an ACK acknowledges no byte of its stream that has not come, all before it in turn")
unittest
{
    import std.format : format;

    auto o = optionsOf(GenFormat.pcap, 3000);
    o.tcp = 1;
    o.ecus = 2;
    o.mss = 64;
    o.batchMax = 8;
    o.reorder = 0.2;
    o.acks = 1;
    const frames = framesOf(generated(o));

    // A stream by its sender's port; its data from the first byte of the capture (none overtakes that by far)
    static struct Seen
    {
        uint start; // the sequence number of the stream's first byte
        long[long] ends; // of the segments that came, by their starts, from `start`
    }

    Seen[ushort] streams;
    foreach (frame; frames) // the first byte of each stream
    {
        const f = readTestFrame(frame);
        if (f.payload.length == 0)
            continue;
        auto s = f.srcPort in streams;
        if (s is null)
            streams[f.srcPort] = Seen(f.seq);
        else if (cast(int)(f.seq - s.start) < 0)
            s.start = f.seq;
    }
    size_t acks;
    foreach (frame; frames)
    {
        const f = readTestFrame(frame);
        auto s = (f.payload.length ? f.srcPort : f.dstPort) in streams;
        if (f.payload.length)
        {
            const at = cast(int)(f.seq - s.start);
            s.ends[at] = at + f.payload.length;
            continue;
        }
        // the bytes that came in turn from the first one
        long inTurn = 0;
        while (inTurn in s.ends)
            inTurn = s.ends[inTurn];
        const acked = cast(int)(f.ack - s.start);
        assert(acked <= inTurn, format("ACK of %s bytes while %s came in turn", acked, inTurn));
        acks++;
    }
    assert(acks > 1000);
}

@("generateLog: parts spread apart come after other frames, some lost, other datagrams between")
unittest
{
    import std.format : format;

    auto o = optionsOf(GenFormat.pcap, 500);
    o.payloadMin = 2000;
    o.payloadMax = 4000;
    o.spread = 5;
    o.otherUdp = 0.5;
    GenStats stats;
    auto data = generated(o, stats);
    assert(stats.fragments > 0 && stats.other > 0 && stats.dropped == 0);
    // some fragments of one packet have another frame between them
    ushort[] ids;
    foreach (frame; framesOf(data))
    {
        const f = readTestFrame(frame);
        ids ~= f.fragment ? f.ipId : 0;
    }
    bool apart;
    foreach (i; 1 .. ids.length - 1)
        apart |= ids[i] != 0 && ids[i - 1] != ids[i] && ids[i + 1] != ids[i];
    assert(apart);

    o.drop = 0.1;
    o.someipTp = 0.5;
    data = generated(o, stats);
    assert(stats.dropped > 0 && framesOf(data).length == stats.frames);
    // The lost ones are not written
    ulong parts;
    foreach (frame; framesOf(data))
    {
        const f = readTestFrame(frame);
        // a fragment, or a datagram of SOME/IP with the TP flag
        parts += f.fragment || f.protocol == 17 && f.dstPort == someipPort && (f.payload[14] & 0x20) != 0;
    }
    assert(stats.fragments > 0 && stats.tpSegments > 0);
    assert(parts == stats.fragments + stats.tpSegments - stats.dropped,
        format("%s parts written of %s and %s, %s lost", parts, stats.fragments, stats.tpSegments, stats.dropped));
}

@("generateLog: a capture has no corruptions")
unittest
{
    import std.exception : assertThrown;

    auto o = optionsOf(GenFormat.pcap, 10);
    o.corrupt = 0.1;
    assertThrown(generated(o));
}
