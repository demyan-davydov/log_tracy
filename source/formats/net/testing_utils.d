//! Builders of network frames for the unittests of the packet decoders (formats/net) and of
//! the formats of captures (formats/pcap): Ethernet with VLAN tags, IPv4 and IPv6, UDP and TCP.
//! Not in the program: only in unittests.
module formats.net.testing_utils;

version (unittest):

//! `value` in network order
ubyte[] be16(uint value)
{
    return [cast(ubyte)(value >> 8), cast(ubyte) value];
}

//! `value` in network order
ubyte[] be32(uint value)
{
    return [cast(ubyte)(value >> 24), cast(ubyte)(value >> 16), cast(ubyte)(value >> 8), cast(ubyte) value];
}

//! An Ethernet frame: destination and source MAC, VLAN tags (802.1Q; the type of each tag in
//! `vlanTypes` if given, as 0x88A8 of 802.1ad), the ether type, `payload`
ubyte[] ethernet(ushort etherType, const(ubyte)[] payload, const(ushort)[] vlans = null,
    const(ushort)[] vlanTypes = null, ubyte[6] dst = [0x01, 0x00, 0x5E, 0x7F, 0xFF, 0xFA],
    ubyte[6] src = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01])
{
    ubyte[] frame = dst[] ~ src[];
    foreach (i, vlan; vlans)
        frame ~= be16(i < vlanTypes.length ? vlanTypes[i] : 0x8100) ~ be16(vlan);
    return frame ~ be16(etherType) ~ payload;
}

//! An IPv4 packet of `protocol` from `src` to `dst`: a header of 20 bytes, no options;
//! `flagsAndOffset` the flags (more fragments 0x2000) and the fragment offset in 8 bytes
ubyte[] ipv4(ubyte protocol, ubyte[4] src, ubyte[4] dst, const(ubyte)[] payload, ushort flagsAndOffset = 0)
{
    return [cast(ubyte) 0x45, cast(ubyte) 0] ~ be16(cast(uint)(20 + payload.length)) ~ be16(1) ~ be16(flagsAndOffset)
        ~ [cast(ubyte) 64, protocol] ~ be16(0) ~ src[] ~ dst[] ~ payload;
}

//! An IPv6 packet whose next header is `next`
ubyte[] ipv6(ubyte next, ubyte[16] src, ubyte[16] dst, const(ubyte)[] payload)
{
    return be32(0x6000_0000) ~ be16(cast(uint) payload.length) ~ [next, cast(ubyte) 64] ~ src[] ~ dst[] ~ payload;
}

//! A UDP datagram
ubyte[] udp(ushort srcPort, ushort dstPort, const(ubyte)[] payload)
{
    return be16(srcPort) ~ be16(dstPort) ~ be16(cast(uint)(8 + payload.length)) ~ be16(0) ~ payload;
}

//! A TCP segment with a header of 20 bytes, no options
ubyte[] tcp(ushort srcPort, ushort dstPort, const(ubyte)[] payload)
{
    return be16(srcPort) ~ be16(dstPort) ~ be32(1000) ~ be32(0) ~ [cast(ubyte) 0x50, cast(ubyte) 0x18]
        ~ be16(0xFFFF) ~ be16(0) ~ be16(0) ~ payload;
}

enum ubyte protoTcp = 6;
enum ubyte protoUdp = 17;
enum ushort etherIpv4 = 0x0800;
enum ushort etherIpv6 = 0x86DD;
enum ushort etherArp = 0x0806;
