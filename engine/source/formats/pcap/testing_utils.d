//! Builders of captures for the unittests of formats/pcap and for the log generator
//! (formats/generator): a pcap file (its header and records) and the blocks of a pcapng file, in
//! either byte order. Not in the program: only in unittests and with -d-version=LogGenerator.
module formats.pcap.testing_utils;

version (unittest)
    version = PcapBuilders;
else version (LogGenerator)
    version = PcapBuilders;

version (PcapBuilders):

//! `value` in the byte order of a capture
ubyte[] bytes32(uint value, bool bigEndian)
{
    return bigEndian ? [cast(ubyte)(value >> 24), cast(ubyte)(value >> 16), cast(ubyte)(value >> 8), cast(ubyte) value]
        : [cast(ubyte) value, cast(ubyte)(value >> 8), cast(ubyte)(value >> 16), cast(ubyte)(value >> 24)];
}

//! `value` in the byte order of a capture
ubyte[] bytes16(uint value, bool bigEndian)
{
    return bigEndian ? [cast(ubyte)(value >> 8), cast(ubyte) value] : [cast(ubyte) value, cast(ubyte)(value >> 8)];
}

//! The header of a pcap file
ubyte[] pcapHeader(uint linkType = 1, bool bigEndian = false, bool nanoseconds = false)
{
    return bytes32(nanoseconds ? 0xA1B2_3C4D : 0xA1B2_C3D4, bigEndian) ~ bytes16(2, bigEndian) ~ bytes16(4, bigEndian)
        ~ bytes32(0, bigEndian) ~ bytes32(0, bigEndian) ~ bytes32(262_144, bigEndian) ~ bytes32(linkType, bigEndian);
}

//! A record of a pcap file: its time, the length captured and the length on the wire
ubyte[] pcapRecord(const(ubyte)[] frame, uint seconds, uint fraction, bool bigEndian = false, int original = -1)
{
    return bytes32(seconds, bigEndian) ~ bytes32(fraction, bigEndian) ~ bytes32(cast(uint) frame.length, bigEndian)
        ~ bytes32(original >= 0 ? original : cast(uint) frame.length, bigEndian) ~ frame;
}

//! A block of pcapng: its type, total length, body padded to 4 bytes, total length again
ubyte[] block(uint type, const(ubyte)[] body, bool bigEndian = false)
{
    const padded = body ~ new ubyte[(4 - body.length % 4) % 4];
    const total = cast(uint)(12 + padded.length);
    return bytes32(type, bigEndian) ~ bytes32(total, bigEndian) ~ padded ~ bytes32(total, bigEndian);
}

//! A section header block
ubyte[] sectionHeader(bool bigEndian = false)
{
    return block(0x0A0D_0D0A, bytes32(0x1A2B_3C4D, bigEndian) ~ bytes16(1, bigEndian) ~ bytes16(0, bigEndian)
        ~ bytes32(0xFFFF_FFFF, bigEndian) ~ bytes32(0xFFFF_FFFF, bigEndian), bigEndian);
}

//! An interface description block; `tsresol` the option if_tsresol, -1 for none (microseconds);
//! `snapLength` 0 for none; `tsoffset` the option if_tsoffset in seconds, 0 for none
ubyte[] interfaceDescription(ushort linkType = 1, int tsresol = -1, bool bigEndian = false, uint snapLength = 0,
    long tsoffset = 0)
{
    ubyte[] body = bytes16(linkType, bigEndian) ~ bytes16(0, bigEndian) ~ bytes32(snapLength, bigEndian);
    if (tsresol >= 0)
        body ~= bytes16(9, bigEndian) ~ bytes16(1, bigEndian) ~ cast(ubyte) tsresol ~ cast(const(ubyte)[]) [0, 0, 0];
    if (tsoffset != 0)
    {
        const offset = cast(ulong) tsoffset;
        body ~= bytes16(14, bigEndian) ~ bytes16(8, bigEndian);
        body ~= bigEndian ? bytes32(cast(uint)(offset >> 32), true) ~ bytes32(cast(uint) offset, true)
            : bytes32(cast(uint) offset, false) ~ bytes32(cast(uint)(offset >> 32), false);
    }
    if (tsresol >= 0 || tsoffset != 0)
        body ~= bytes16(0, bigEndian) ~ bytes16(0, bigEndian); // opt_endofopt
    return block(1, body, bigEndian);
}

//! An enhanced packet block: the interface, the time in units of the interface, the frame
ubyte[] enhancedPacket(const(ubyte)[] frame, ulong ticks, uint interfaceId = 0, bool bigEndian = false)
{
    return block(6, bytes32(interfaceId, bigEndian) ~ bytes32(cast(uint)(ticks >> 32), bigEndian)
        ~ bytes32(cast(uint) ticks, bigEndian) ~ bytes32(cast(uint) frame.length, bigEndian)
        ~ bytes32(cast(uint) frame.length, bigEndian) ~ frame, bigEndian);
}

//! A simple packet block: no interface, no time
ubyte[] simplePacket(const(ubyte)[] frame, bool bigEndian = false)
{
    return block(3, bytes32(cast(uint) frame.length, bigEndian) ~ frame, bigEndian);
}

//! An old packet block (obsolete, still written by old tools): an interface of 16 bits, drops
ubyte[] oldPacket(const(ubyte)[] frame, ulong ticks, ushort interfaceId = 0, bool bigEndian = false)
{
    return block(2, bytes16(interfaceId, bigEndian) ~ bytes16(0, bigEndian) ~ bytes32(cast(uint)(ticks >> 32), bigEndian)
        ~ bytes32(cast(uint) ticks, bigEndian) ~ bytes32(cast(uint) frame.length, bigEndian)
        ~ bytes32(cast(uint) frame.length, bigEndian) ~ frame, bigEndian);
}
