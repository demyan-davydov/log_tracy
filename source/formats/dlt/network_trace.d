//! A verbose network trace of DLT that carries a SOME/IP message (of kind SOME/IP or IPC): two
//! raw arguments, a prefix of where it went (address, port, TCP or UDP, direction, instance)
//! and the message itself, shown as one line `SOME/IP >> 10.0.0.1:30501 UDP inst 0x0001 ...`
//! (formats/someip/message). Any other network trace is left to the arguments of a verbose
//! message, in hex, and so is a trace whose prefix or message doesn't fit. The payload of a
//! message is decoded by the services of the format's FIBEX, if it has them
//! (formats/someip/payload).
module formats.dlt.network_trace;

import formats.dlt.parser : ArgumentKind, VerboseArgument, readArgument;
import formats.dlt.protocol : NwTraceType;
import formats.someip.message : appendSomeip, someipSize, SomeipText;
import formats.someip.services : SomeipServices;
import utils.short_line : ShortLine;

//! Appends a network trace of kind `traceType` whose verbose arguments are `payload`.
//! @returns false, appending nothing, if it is not a SOME/IP message in a trace: a prefix of
//! a size it knows and a message that fills its argument, no byte past them, so no byte of the
//! record is hidden
bool decodeNetworkTrace(Builder)(ref Builder builder, ubyte traceType, const(ubyte)[] payload,
    uint count, bool msbf, const SomeipServices services = null) nothrow @nogc
{
    if (count != 2 || (traceType != NwTraceType.Someip && traceType != NwTraceType.Ipc))
        return false;
    VerboseArgument prefix, message;
    if (!readArgument(payload, msbf, prefix) || prefix.kind != ArgumentKind.Raw
        || !readArgument(payload, msbf, message) || message.kind != ArgumentKind.Raw
        || payload.length || !knownPrefixSize(prefix.value.length)
        || someipSize(message.value) != message.value.length)
        return false;

    builder.appendAscii("SOME/IP");
    appendPrefix(builder, prefix.value);
    appendSomeip(builder, message.value, SomeipText.full, services);
    return true;
}

//! Appends the prefix of a SOME/IP message in a network trace: an IPv4 address (4 bytes), a
//! port (2), the protocol (0 local, 1 TCP, 2 UDP), the direction (0 in, 1 out), the instance
//! (1, 2 or 4 bytes), all big-endian (`knownPrefixSize`)
private void appendPrefix(Builder)(ref Builder builder, const(ubyte)[] prefix) nothrow @nogc
{

    const direction = prefix[7];
    if (direction <= 1)
        builder.appendAscii(direction == 0 ? "<<" : ">>");

    ShortLine endpoint;
    endpoint.ipv4(prefix[0 .. 4]).put(":").dec(prefix[4] << 8 | prefix[5]);
    builder.appendAscii(endpoint.text);

    static immutable string[] protocols = ["local", "TCP", "UDP"];
    if (prefix[6] < protocols.length)
        builder.appendAscii(protocols[prefix[6]]);

    const instance = prefix[8 .. $];
    ulong value;
    foreach (b; instance)
        value = value << 8 | b;
    ShortLine text;
    text.put("inst ").hex(value, cast(uint) instance.length * 2);
    builder.appendAscii(text.text);
}

//! Whether a prefix of `size` bytes is one `appendPrefix` reads: an instance of 1, 2 or 4 bytes
private bool knownPrefixSize(size_t size) pure nothrow @nogc
{
    return size == 9 || size == 10 || size == 12;
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.dlt.parser : parseDltItem;
    import formats.dlt.protocol : MessageType;
    import formats.dlt.testing_utils : BuildV1, BuildV2, VerboseArgs, storageV2;
    import log_core.log_message : LogMessage;

private:
    // A notification of service 0x007B, method 0x8005, as a sample log has it
    immutable ubyte[] notification = [0x00, 0x7b, 0x80, 0x05, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00,
        0xe3, 0x8c, 0x01, 0x01, 0x02, 0x00, 0x00, 0x00, 0x01, 0x88, 0x01, 0xc3, 0xc4, 0x1d];
    enum notificationText = "Notification 0x007B.0x8005 v1 client 0x0000 session 0xE38C [8] 00000188 01C3C41D";

    // A verbose network trace of version 1 of kind `kind` with these arguments
    ubyte[] trace(ubyte kind, VerboseArgs args)
    {
        BuildV1 r;
        r.msbf = args.msbf;
        r.type = MessageType.NwTrace;
        r.typeInfo = kind;
        r.numberOfArguments = args.count;
        r.payload = args.bytes;
        return r.bytes();
    }

    string payloadOf(const(ubyte)[] record, const SomeipServices services = null)
    {
        LogMessage!char msg;
        assert(parseDltItem(msg, record, true, null, services));
        return msg.payloadText.idup;
    }

    ubyte[] hexBytes(string hex)
    {
        import std.conv : to;

        ubyte[] result;
        for (size_t i = 0; i + 1 < hex.length; i += 2)
            result ~= hex[i .. i + 2].to!ubyte(16);
        return result;
    }
}

@("decodeNetworkTrace: a record of a sample log (little-endian, kind IPC) as one SOME/IP line")
unittest
{
    const record = hexBytes("444c540166a6d46541e30a00454355313dcc0048454355310000023b01ad5c0a1502415050314331"
        ~ "0000000400000a00000000000000ff010001000400001800007b8005000000100000e38c010102000000018801c3c41d");
    assert(payloadOf(record) == "SOME/IP >> 0.0.0.0:0 inst 0x0001 " ~ notificationText, payloadOf(record));
}

@("decodeNetworkTrace: the prefix: direction, address and port, TCP, UDP or local, an instance of 1, 2 or 4 bytes")
unittest
{
    const ubyte[] tcpIn = [127, 0, 0, 1, 0x30, 0x39, 1, 0, 0x01];
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(tcpIn).raw(notification)))
        == "SOME/IP << 127.0.0.1:12345 TCP inst 0x01 " ~ notificationText);
    const ubyte[] udpOut = [10, 0, 0, 1, 0x77, 0x25, 2, 1, 0x00, 0x02];
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(false).raw(udpOut).raw(notification)))
        == "SOME/IP >> 10.0.0.1:30501 UDP inst 0x0002 " ~ notificationText, "little-endian arguments");
    const ubyte[] local = [0, 0, 0, 0, 0, 0, 0, 7, 0x00, 0x00, 0x01, 0x00];
    assert(payloadOf(trace(NwTraceType.Ipc, VerboseArgs(true).raw(local).raw(notification)))
        == "SOME/IP 0.0.0.0:0 local inst 0x00000100 " ~ notificationText, "no direction of 7");
    const ubyte[] odd = [1, 2, 3];
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(odd).raw(notification)))
        == "010203 " ~ notificationHex, "a prefix of another size: the arguments as they are, none of them hidden");
}

@("decodeNetworkTrace: other traces stay arguments in hex")
unittest
{
    const ubyte[] prefix = [10, 0, 0, 1, 0x77, 0x25, 2, 1, 0x00, 0x02];
    assert(payloadOf(trace(NwTraceType.Can, VerboseArgs(true).raw(prefix).raw(notification)))
        == "0A000001 77250201 0002 007B8005 00000010 0000E38C 01010200 00000188 01C3C41D", "a trace of CAN");
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(notification))) == notificationHex,
        "one argument");
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(prefix).str("text")))
        == "0A000001 77250201 0002 text", "not raw");
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(prefix).raw(notification[0 .. 20])))
        == "0A000001 77250201 0002 007B8005 00000010 0000E38C 01010200 00000188", "a message cut short");
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(prefix).raw(notification).u32(1)))
        == "0A000001 77250201 0002 " ~ notificationHex ~ " 1", "three arguments");
    assert(payloadOf(trace(NwTraceType.Ipc, VerboseArgs(true).raw(prefix).raw(notification ~ cast(ubyte) 0xAA)))
        == "0A000001 77250201 0002 " ~ notificationHex ~ " AA", "a message that doesn't fill its argument");
    auto trailing = VerboseArgs(true).raw(prefix).raw(notification);
    trailing.bytes ~= cast(ubyte) 0xAA; // past the two arguments it tells
    assert(payloadOf(trace(NwTraceType.Someip, trailing)) != "SOME/IP >> 10.0.0.1:30501 UDP inst 0x0002 " ~ notificationText,
        "bytes past the arguments: not one SOME/IP line, which would hide them");
}

@("decodeNetworkTrace: a network trace of DLT version 2")
unittest
{
    BuildV2 h;
    h.messageInfo = 0x01 | MessageType.NwTrace << 1 | NwTraceType.Someip << 4;
    h.numberOfArguments = 2;
    const ubyte[] prefix = [10, 0, 0, 1, 0x77, 0x25, 2, 1, 0x00, 0x02];
    h.payload = VerboseArgs(false).raw(prefix).raw(notification).bytes;
    LogMessage!char msg;
    assert(parseDltItem(msg, storageV2("STOR", 1, 0) ~ h.bytes()));
    assert(msg.payloadText == "SOME/IP >> 10.0.0.1:30501 UDP inst 0x0002 " ~ notificationText, msg.payloadText);
}

version (unittest) private enum notificationHex = "007B8005 00000010 0000E38C 01010200 00000188 01C3C41D";

@("decodeNetworkTrace: the payload decoded by the services of the format's FIBEX")
unittest
{
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;

    auto reader = new SomeipServicesReader;
    reader.read(someipFibex(serviceInterface("TestService", 123, 1, events(event("TimeEvent", 32_773,
            input("Timestamp", "/CommonDatatype_INT64", 0)))), commonTypes("INT64")));
    const ubyte[] udpOut = [10, 0, 0, 1, 0x77, 0x25, 2, 1, 0x00, 0x02];
    assert(payloadOf(trace(NwTraceType.Someip, VerboseArgs(true).raw(udpOut).raw(notification)), reader.finish())
        == "SOME/IP >> 10.0.0.1:30501 UDP inst 0x0002 Notification 0x007B.0x8005 TestService.TimeEvent v1"
        ~ " client 0x0000 session 0xE38C {Timestamp: 1683656786973}");
}

@("decodeNetworkTrace: a trace of version 2 decoded by the services too")
unittest
{
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;

    auto reader = new SomeipServicesReader;
    reader.read(someipFibex(serviceInterface("TestService", 123, 1, events(event("TimeEvent", 32_773,
            input("Timestamp", "/CommonDatatype_INT64", 0)))), commonTypes("INT64")));
    BuildV2 h;
    h.messageInfo = 0x01 | MessageType.NwTrace << 1 | NwTraceType.Someip << 4;
    h.numberOfArguments = 2;
    const ubyte[] prefix = [10, 0, 0, 1, 0x77, 0x25, 2, 1, 0x00, 0x02];
    h.payload = VerboseArgs(false).raw(prefix).raw(notification).bytes;
    LogMessage!char msg;
    assert(parseDltItem(msg, storageV2("STOR", 1, 0) ~ h.bytes(), true, null, reader.finish()));
    assert(msg.payloadText == "SOME/IP >> 10.0.0.1:30501 UDP inst 0x0002 Notification 0x007B.0x8005"
        ~ " TestService.TimeEvent v1 client 0x0000 session 0xE38C {Timestamp: 1683656786973}", msg.payloadText);
}
