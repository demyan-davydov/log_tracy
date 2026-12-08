//! A captured network frame read layer by layer: the link (Ethernet with VLAN tags, Linux
//! cooked capture v1 and v2, raw IP, loopback), IPv4 or IPv6 (fragments not joined), UDP or TCP;
//! what is above the last layer read is the payload. And the text of its endpoints and of its
//! protocol. Allocates nothing; a frame cut short is read as far as it goes.
module formats.net.packet;

import utils.short_line : ShortLine;

//! The link layer of a frame, as a capture tells it (`formats/pcap/capture.linkTypeOf`); the
//! variant of the pcap format keeps it in 4 bits: at most 16 of them
enum LinkType : ubyte
{
    unknown, // not one of these: the frame is not read
    ethernet,
    linuxSll, // Linux cooked capture
    linuxSll2, // Linux cooked capture v2
    rawIp, // IPv4 or IPv6 by the version of the packet
    nullLoopback, // BSD loopback: the address family in the byte order of the machine that captured it
    loopLoopback, // OpenBSD loopback: the address family in network order
}

//! What the transport of a packet is
enum Transport : ubyte
{
    none, // no IP packet, or a fragment
    udp,
    tcp,
    icmp,
    icmpv6,
    other, // another protocol over IP (Packet.ipProtocol)
}

//! A frame read layer by layer
struct Packet
{
    bool hasMac; // Ethernet: the MAC addresses
    ubyte[6] srcMac;
    ubyte[6] dstMac;
    ushort etherType; // what the link carries; 0 when it doesn't say
    ubyte ipVersion; // 4 or 6; 0: no IP packet read
    ubyte[16] srcIp; // the first 4 bytes for IPv4
    ubyte[16] dstIp;
    ubyte ipProtocol; // the protocol of an IP packet (its last next header for IPv6)
    bool fragment; // a fragment of an IP packet: its transport is not read
    Transport transport;
    ushort srcPort; // UDP and TCP
    ushort dstPort;
    const(ubyte)[] payload; // what is above the last layer read
}

//! Reads `frame` of `link` layer by layer, as far as it goes
Packet readPacket(const(ubyte)[] frame, LinkType link) pure nothrow @nogc
{
    Packet p;
    p.payload = frame;
    const(ubyte)[] rest;
    final switch (link)
    {
    case LinkType.unknown:
        return p;
    case LinkType.ethernet:
        if (frame.length < 14)
            return p;
        p.hasMac = true;
        p.dstMac = frame[0 .. 6];
        p.srcMac = frame[6 .. 12];
        size_t at = 12;
        ushort type = be16At(frame, at);
        // VLAN tags: 802.1Q, 802.1ad and its old number
        while ((type == 0x8100 || type == 0x88A8 || type == 0x9100) && frame.length >= at + 6)
        {
            at += 4;
            type = be16At(frame, at);
        }
        p.etherType = type;
        rest = frame[at + 2 .. $];
        break;
    case LinkType.linuxSll:
        if (frame.length < 16)
            return p;
        p.etherType = be16At(frame, 14);
        rest = frame[16 .. $];
        break;
    case LinkType.linuxSll2:
        if (frame.length < 20)
            return p;
        p.etherType = be16At(frame, 0);
        rest = frame[20 .. $];
        break;
    case LinkType.rawIp:
        if (frame.length == 0)
            return p;
        p.etherType = frame[0] >> 4 == 6 ? etherIpv6 : etherIpv4;
        rest = frame;
        break;
    case LinkType.nullLoopback:
    case LinkType.loopLoopback:
        if (frame.length < 4)
            return p;
        // The address family: in network order, or in the order of the machine that captured it
        const family = link == LinkType.loopLoopback || frame[0] == 0 ? frame[3] : frame[0];
        p.etherType = family == 2 ? etherIpv4 : family == 24 || family == 28 || family == 30 ? etherIpv6 : 0;
        rest = frame[4 .. $];
        break;
    }
    p.payload = rest;
    if (p.etherType == etherIpv4)
        readIpv4(p, rest);
    else if (p.etherType == etherIpv6)
        readIpv6(p, rest);
    return p;
}

private:

enum ushort etherIpv4 = 0x0800;
enum ushort etherIpv6 = 0x86DD;

ushort be16At(const(ubyte)[] data, size_t at) pure nothrow @nogc
{
    return cast(ushort)(data[at] << 8 | data[at + 1]);
}

void readIpv4(ref Packet p, const(ubyte)[] packet) pure nothrow @nogc
{
    if (packet.length < 20 || packet[0] >> 4 != 4)
        return;
    const headerSize = (packet[0] & 0x0F) * 4;
    // 0: the length not told (a segment of offload, captured before the card cut it): to the end
    const told = be16At(packet, 2);
    const total = told == 0 ? packet.length : told;
    if (headerSize < 20 || packet.length < headerSize || total < headerSize)
        return;
    p.ipVersion = 4;
    p.srcIp[0 .. 4] = packet[12 .. 16];
    p.dstIp[0 .. 4] = packet[16 .. 20];
    p.ipProtocol = packet[9];
    const flagsAndOffset = be16At(packet, 6);
    p.fragment = (flagsAndOffset & 0x2000) != 0 || (flagsAndOffset & 0x1FFF) != 0;
    // The bytes after the length of the packet are the padding of its frame
    const data = packet[headerSize .. total < packet.length ? total : $];
    p.payload = data;
    if (!p.fragment)
        readTransport(p, data);
}

void readIpv6(ref Packet p, const(ubyte)[] packet) pure nothrow @nogc
{
    if (packet.length < 40 || packet[0] >> 4 != 6)
        return;
    p.ipVersion = 6;
    p.srcIp = packet[8 .. 24];
    p.dstIp = packet[24 .. 40];
    const length = be16At(packet, 4);
    const(ubyte)[] data = packet[40 .. 40 + length < packet.length ? 40 + length : $];
    ubyte next = packet[6];
    p.payload = data;
    // The extension headers before the transport
    for (;;)
    {
        if (next == 0 || next == 43 || next == 60) // hop-by-hop, routing, destination options
        {
            if (data.length < 8 || data.length < (data[1] + 1) * 8)
                break;
            const size = (data[1] + 1) * 8;
            next = data[0];
            data = data[size .. $];
        }
        else if (next == 44) // fragment
        {
            if (data.length < 8)
                break;
            p.fragment = (be16At(data, 2) & 0xFFF9) != 0;
            next = data[0];
            data = data[8 .. $];
        }
        else
            break;
        p.payload = data;
    }
    p.ipProtocol = next;
    if (!p.fragment)
        readTransport(p, data);
}

void readTransport(ref Packet p, const(ubyte)[] data) pure nothrow @nogc
{
    switch (p.ipProtocol)
    {
    case 17: // UDP
        if (data.length < 8)
            return;
        const length = be16At(data, 4);
        p.transport = Transport.udp;
        p.srcPort = be16At(data, 0);
        p.dstPort = be16At(data, 2);
        p.payload = data[8 .. length >= 8 && length < data.length ? length : $];
        return;
    case 6: // TCP
        if (data.length < 20)
            return;
        const headerSize = (data[12] >> 4) * 4;
        if (headerSize < 20 || data.length < headerSize)
            return;
        p.transport = Transport.tcp;
        p.srcPort = be16At(data, 0);
        p.dstPort = be16At(data, 2);
        p.payload = data[headerSize .. $];
        return;
    case 1:
        p.transport = p.ipVersion == 4 ? Transport.icmp : Transport.other;
        return;
    case 58:
        p.transport = p.ipVersion == 6 ? Transport.icmpv6 : Transport.other;
        return;
    default:
        p.transport = Transport.other;
        return;
    }
}

void putIp(ref ShortLine t, ref const Packet p, const(ubyte)[] address) pure nothrow @nogc
{
    if (p.ipVersion == 4)
    {
        foreach (i, b; address[0 .. 4])
        {
            if (i)
                t.put(".");
            t.dec(b);
        }
        return;
    }
    t.ipv6(address);
}

void putMac(ref ShortLine t, const(ubyte)[] mac) pure nothrow @nogc
{
    static immutable digits = "0123456789abcdef";
    foreach (i, b; mac)
    {
        if (i)
            t.put(":");
        t.put(digits[b >> 4 .. (b >> 4) + 1]).put(digits[b & 0xF .. (b & 0xF) + 1]);
    }
}

public:

//! Puts the source (`source`) or the destination of `p`: `10.0.0.1:30501/udp`,
//! `[fd00::1]:30501/tcp` (IPv6 as RFC 5952 writes it), `10.0.0.1` without ports, a MAC address without IP,
//! nothing without either
void putEndpoint(ref ShortLine t, ref const Packet p, bool source) pure nothrow @nogc
{
    if (p.ipVersion != 0)
    {
        const hasPorts = p.transport == Transport.udp || p.transport == Transport.tcp;
        if (hasPorts && p.ipVersion == 6)
            t.put("[");
        putIp(t, p, source ? p.srcIp[] : p.dstIp[]);
        if (hasPorts)
        {
            if (p.ipVersion == 6)
                t.put("]");
            t.put(":").dec(source ? p.srcPort : p.dstPort).put(p.transport == Transport.udp ? "/udp" : "/tcp");
        }
    }
    else if (p.hasMac)
        putMac(t, source ? p.srcMac[] : p.dstMac[]);
}

//! Puts the protocol of `p` by its last layer read: `UDP`, `TCP`, `ICMP`, `ICMPv6`, `IPv4 fragment`,
//! `IPv6 proto 0x59`, `ARP`, `IPv4` (cut before its header ends), the ether type `0x88CC`, nothing
void putProtocol(ref ShortLine t, ref const Packet p) pure nothrow @nogc
{
    const ip = p.ipVersion == 4 ? "IPv4" : "IPv6";
    if (p.ipVersion == 0)
    {
        switch (p.etherType)
        {
        case 0: return;
        case etherIpv4: t.put("IPv4"); return;
        case etherIpv6: t.put("IPv6"); return;
        case 0x0806: t.put("ARP"); return;
        default: t.hex(p.etherType, 4); return;
        }
    }
    if (p.fragment)
    {
        t.put(ip).put(" fragment");
        return;
    }
    final switch (p.transport)
    {
    case Transport.udp: t.put("UDP"); return;
    case Transport.tcp: t.put("TCP"); return;
    case Transport.icmp: t.put("ICMP"); return;
    case Transport.icmpv6: t.put("ICMPv6"); return;
    case Transport.none:
    case Transport.other:
        t.put(ip).put(" proto ").hex(p.ipProtocol, 2);
        return;
    }
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.net.testing_utils;

private:
    immutable ubyte[4] hostA = [10, 0, 0, 1];
    immutable ubyte[4] hostB = [239, 255, 255, 250];
    immutable ubyte[16] host6A = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
    immutable ubyte[16] host6B = [0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 0x34];

    string endpoint(ref const Packet p, bool source)
    {
        ShortLine t;
        putEndpoint(t, p, source);
        return t.text.idup;
    }

    string protocol(ref const Packet p)
    {
        ShortLine t;
        putProtocol(t, p);
        return t.text.idup;
    }
}

@("readPacket: Ethernet, IPv4, UDP: the addresses, ports, protocol, payload")
unittest
{
    const ubyte[] data = [1, 2, 3];
    const p = readPacket(ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, udp(30_501, 30_490, data))), LinkType.ethernet);
    assert(p.hasMac && p.srcMac == [0x02, 0, 0, 0, 0, 1] && p.etherType == etherIpv4);
    assert(p.ipVersion == 4 && p.srcIp[0 .. 4] == hostA && p.dstIp[0 .. 4] == hostB && !p.fragment);
    assert(p.transport == Transport.udp && p.srcPort == 30_501 && p.dstPort == 30_490);
    assert(p.payload == data);
    assert(endpoint(p, true) == "10.0.0.1:30501/udp", endpoint(p, true));
    assert(endpoint(p, false) == "239.255.255.250:30490/udp");
    assert(protocol(p) == "UDP");
}

@("readPacket: the tags of 802.1ad and its old number, over one of 802.1Q")
unittest
{
    foreach (outer; [0x88A8, 0x9100])
    {
        const ushort[] types = [cast(ushort) outer, 0x8100];
        const frame = ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, udp(1, 2, [7])), [100, 10], types);
        const p = readPacket(frame, LinkType.ethernet);
        assert(p.transport == Transport.udp && p.payload == [7]);
    }
}

@("readPacket: VLAN tags, TCP with options, the padding of a short Ethernet frame")
unittest
{
    auto segment = tcp(40_000, 30_000, [0xAA, 0xBB]);
    segment[12] = 0x60; // a data offset of 24 bytes: 4 bytes of options
    segment = segment[0 .. 20] ~ cast(const(ubyte)[]) [1, 1, 1, 1] ~ segment[20 .. $];
    const frame = ethernet(etherIpv4, ipv4(protoTcp, hostA, hostA, segment), [10, 20]) ~ new ubyte[6];
    const p = readPacket(frame, LinkType.ethernet);
    assert(p.transport == Transport.tcp && p.srcPort == 40_000 && p.dstPort == 30_000);
    assert(p.payload == [0xAA, 0xBB], "the options skipped, the padding after the IP packet not taken");
    assert(endpoint(p, true) == "10.0.0.1:40000/tcp" && protocol(p) == "TCP");

    const datagram = ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, udp(1, 2, [7]))) ~ new ubyte[10];
    assert(readPacket(datagram, LinkType.ethernet).payload == [7]);
}

@("readPacket: IPv6 with an extension header, UDP; the address in brackets")
unittest
{
    const ubyte[] hopByHop = [protoUdp, 0, 0, 0, 0, 0, 0, 0];
    const p = readPacket(ethernet(etherIpv6, ipv6(0, host6A, host6B, hopByHop ~ udp(30_501, 30_490, [5]))),
        LinkType.ethernet);
    assert(p.ipVersion == 6 && p.srcIp == host6A && p.ipProtocol == protoUdp);
    assert(p.transport == Transport.udp && p.payload == [5]);
    assert(endpoint(p, true) == "[fd00::1]:30501/udp", endpoint(p, true));
    assert(endpoint(p, false) == "[ff02::1234]:30490/udp");
}

@("readPacket: a fragment of IPv4 or IPv6 is not read past IP")
unittest
{
    const datagram = udp(1, 2, [1, 2, 3, 4]);
    auto first = readPacket(ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, datagram, 0x2000)), LinkType.ethernet);
    assert(first.fragment && first.transport == Transport.none && first.payload == datagram, "more fragments");
    assert(protocol(first) == "IPv4 fragment" && endpoint(first, true) == "10.0.0.1");
    auto later = readPacket(ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, [9, 9], 0x0003)), LinkType.ethernet);
    assert(later.fragment && later.payload == [9, 9], "an offset");

    const ubyte[] fragmentHeader = [protoUdp, 0, 0x00, 0x01, 0, 0, 0, 1]; // offset 0, more fragments
    const six = readPacket(ethernet(etherIpv6, ipv6(44, host6A, host6B, fragmentHeader ~ datagram)), LinkType.ethernet);
    assert(six.fragment && six.payload == datagram && protocol(six) == "IPv6 fragment");
}

@("readPacket: ICMP, another protocol over IP, ARP, another ether type")
unittest
{
    const icmp = readPacket(ethernet(etherIpv4, ipv4(1, hostA, hostB, [8, 0, 0, 0])), LinkType.ethernet);
    assert(icmp.transport == Transport.icmp && protocol(icmp) == "ICMP" && endpoint(icmp, false) == "239.255.255.250");
    assert(icmp.payload == [8, 0, 0, 0]);
    const icmp6 = readPacket(ethernet(etherIpv6, ipv6(58, host6A, host6B, [128, 0])), LinkType.ethernet);
    assert(protocol(icmp6) == "ICMPv6" && endpoint(icmp6, true) == "fd00::1");
    const ospf = readPacket(ethernet(etherIpv4, ipv4(89, hostA, hostB, [1])), LinkType.ethernet);
    assert(ospf.transport == Transport.other && protocol(ospf) == "IPv4 proto 0x59");

    const arp = readPacket(ethernet(etherArp, [0, 1, 8, 0]), LinkType.ethernet);
    assert(arp.ipVersion == 0 && protocol(arp) == "ARP" && arp.payload == [0, 1, 8, 0]);
    assert(endpoint(arp, true) == "02:00:00:00:00:01" && endpoint(arp, false) == "01:00:5e:7f:ff:fa");
    const lldp = readPacket(ethernet(0x88CC, [2]), LinkType.ethernet);
    assert(protocol(lldp) == "0x88CC" && lldp.payload == [2]);
}

@("readPacket: Linux cooked capture v1 and v2, raw IP, the loopbacks")
unittest
{
    const packet = ipv4(protoUdp, hostA, hostB, udp(1, 2, [3]));
    const ubyte[] sll = [0, 0, 0, 1, 0, 6, 2, 0, 0, 0, 0, 1, 0, 0, 0x08, 0x00];
    assert(readPacket(sll ~ packet, LinkType.linuxSll).payload == [3]);
    const ubyte[] sll2 = [0x08, 0x00, 0, 0, 0, 0, 0, 2, 0, 1, 0, 6, 2, 0, 0, 0, 0, 1, 0, 0];
    const cooked2 = readPacket(sll2 ~ packet, LinkType.linuxSll2);
    assert(cooked2.payload == [3] && !cooked2.hasMac && endpoint(cooked2, true) == "10.0.0.1:1/udp");

    assert(readPacket(packet, LinkType.rawIp).payload == [3]);
    const six = ipv6(protoUdp, host6A, host6B, udp(1, 2, [4]));
    assert(readPacket(six, LinkType.rawIp).payload == [4]);

    const ubyte[] littleV4 = [2, 0, 0, 0], bigV4 = [0, 0, 0, 2], littleV6 = [30, 0, 0, 0];
    assert(readPacket(littleV4 ~ packet, LinkType.nullLoopback).payload == [3]);
    assert(readPacket(bigV4 ~ packet, LinkType.nullLoopback).payload == [3], "captured on a big-endian machine");
    assert(readPacket(littleV6 ~ six, LinkType.nullLoopback).payload == [4]);
    assert(readPacket(bigV4 ~ packet, LinkType.loopLoopback).payload == [3]);

    const unknown = readPacket(packet, LinkType.unknown);
    assert(unknown.ipVersion == 0 && unknown.payload == packet && protocol(unknown) == "");
}

@("readPacket: a frame cut anywhere is read as far as it goes, its payload inside the frame")
unittest
{
    const frame = ethernet(etherIpv6, ipv6(protoUdp, host6A, host6B, udp(1, 2, [1, 2, 3, 4])), [5]);
    foreach (length; 0 .. frame.length + 1)
    {
        const cut = frame[0 .. length];
        const p = readPacket(cut, LinkType.ethernet);
        assert(p.payload.length == 0 || (p.payload.ptr >= cut.ptr && p.payload.ptr + p.payload.length <= cut.ptr + cut.length));
        ShortLine t;
        putEndpoint(t, p, true);
        putProtocol(t, p);
    }
    const cutInIp = readPacket(frame[0 .. 30], LinkType.ethernet);
    assert(cutInIp.ipVersion == 0 && protocol(cutInIp) == "IPv6" && cutInIp.payload == frame[18 .. 30]);
    const cutInUdp = readPacket(frame[0 .. 18 + 40 + 4], LinkType.ethernet);
    assert(cutInUdp.ipVersion == 6 && cutInUdp.transport == Transport.none && protocol(cutInUdp) == "IPv6 proto 0x11");
    const cutInData = readPacket(frame[0 .. $ - 2], LinkType.ethernet);
    assert(cutInData.transport == Transport.udp && cutInData.payload == [1, 2], "the bytes captured");
}

@("readPacket: an IPv4 packet of total length 0 (segmentation offload) goes to the end of its frame")
unittest
{
    auto packet = ipv4(protoTcp, hostA, hostB, tcp(1, 2, [1, 2, 3]));
    packet[2 .. 4] = 0;
    const p = readPacket(ethernet(etherIpv4, packet), LinkType.ethernet);
    assert(p.ipVersion == 4 && p.transport == Transport.tcp && p.payload == [1, 2, 3]);
}
