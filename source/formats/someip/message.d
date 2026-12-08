//! A SOME/IP message as a line of text: the header of a call, a response or an event (service,
//! method, client, session, interface version, type, return code) and its payload in hex; a
//! message of Service Discovery as its entries with their endpoints; the magic cookies of TCP. And
//! the header alone (`readSomeipHeader`: its level, type, return code) for a format that shows it
//! in columns, with the text of the rest (`SomeipText.body`). Allocates nothing: the text goes
//! into the payload builder of a record. With the descriptions of the services (FIBEX), a
//! method is named and its payload decoded (formats/someip/payload); network order, as SOME/IP
//! sends it. And the segments of SOME/IP-TP: one told, its place in its message, the header of
//! the message joined of them.
module formats.someip.message;

import log_core.log_level : LogLevel;
import formats.someip.payload : appendSomeipValues, describedValues;
import formats.someip.services : SomeipMethod, SomeipServices, SomeipValue;
import utils.short_line : ShortLine;

//! The size of the header of every SOME/IP message
enum someipHeaderSize = 16;

//! The bit of the message type of a segment of SOME/IP-TP
enum ubyte someipTpFlag = 0x20;

//! The header of a segment: that of its message, then 4 bytes of TP (the offset, more to come)
enum someipSegmentHeaderSize = someipHeaderSize + 4;

//! @returns whether `message`, the payload of a datagram of `told` bytes as far as it was
//! captured, is exactly one segment of SOME/IP-TP, as strictly as its header tells: any other
//! payload whose type byte has the TP bit must not be taken for one
bool isSomeipSegment(const(ubyte)[] message, size_t told) pure nothrow @nogc
{
    if (message.length < someipSegmentHeaderSize || message[12] != 1)
        return false;
    switch (message[14])
    {
    case 0x20, 0x21, 0x22, 0xA0, 0xA1:
        return be32At(message, 4) == told - 8;
    default:
        return false;
    }
}

//! A segment of SOME/IP-TP: a piece of the payload of a message too long for a datagram
struct SomeipSegment
{
    uint at; // where its bytes are in the payload of the message
    bool last; // nothing follows it
    size_t wireLength; // of its bytes as sent
    const(ubyte)[] bytes; // as far as captured
    // What the segments of one message share: the Message ID, the Request ID, the interface
    // version and the type
    ubyte[10] identity;
}

//! @returns the segment `message` is (isSomeipSegment)
SomeipSegment someipSegmentOf(const(ubyte)[] message) pure nothrow @nogc
{
    const tp = be32At(message, someipHeaderSize);
    SomeipSegment s;
    s.at = tp & ~0xFu;
    s.last = (tp & 1) == 0;
    s.wireLength = be32At(message, 4) - (someipSegmentHeaderSize - 8);
    s.bytes = message[someipSegmentHeaderSize .. $];
    s.identity[0 .. 4] = message[0 .. 4];
    s.identity[4 .. 8] = message[8 .. 12];
    s.identity[8 .. 10] = message[13 .. 15];
    return s;
}

//! Writes into `header` (someipHeaderSize bytes) that of the message joined of segments, the
//! one of `segment` among them: without the TP flag, with `payload` bytes of payload
void joinedSomeipHeader(const(ubyte)[] segment, size_t payload, ubyte[] header) pure nothrow @nogc
{
    header[0 .. someipHeaderSize] = segment[0 .. someipHeaderSize];
    const length = cast(uint)(payload + 8);
    header[4] = cast(ubyte)(length >> 24);
    header[5] = cast(ubyte)(length >> 16);
    header[6] = cast(ubyte)(length >> 8);
    header[7] = cast(ubyte) length;
    header[14] &= ~someipTpFlag;
}

//! @returns whether `data` starts with a whole SOME/IP message: a header of protocol
//! version 1 whose length fits in `data`
bool isSomeip(const(ubyte)[] data) pure nothrow @nogc
{
    return someipSize(data) != 0;
}

//! @returns the size of the SOME/IP message at the start of `data` (its header and the
//! length it tells), 0 if there is none (`isSomeip`)
size_t someipSize(const(ubyte)[] data) pure nothrow @nogc
{
    if (data.length < someipHeaderSize || data[12] != 1)
        return 0;
    const length = be32At(data, 4);
    if (length < 8 || length > data.length - 8)
        return 0;
    return 8 + length;
}

//! What a SOME/IP message is, by its message ID
enum SomeipKind : ubyte
{
    rpc, // a call, a response, an event
    serviceDiscovery, // 0xFFFF.0x8100
    magicCookie, // 0xFFFF.0x0000 (client) or 0xFFFF.0x8000 (server), a header only
}

//! The header of a SOME/IP message, as `readSomeipHeader` reads it
struct SomeipHeader
{
    ushort service;
    ushort method;
    ushort client;
    ushort session;
    ubyte interfaceVersion;
    ubyte type; // of the message: Request, Notification, Response...
    ubyte returnCode;
    size_t size; // of the whole message, header and payload
    SomeipKind kind;

    //! Error for an error message or a return code other than E_OK, else none
    LogLevel level() const pure nothrow @nogc
    {
        if (kind != SomeipKind.rpc)
            return LogLevel.None;
        return (type & ~someipTpFlag) == 0x81 || returnCode != 0 ? LogLevel.Error : LogLevel.None;
    }

    //! Whether the return code is to be shown: always for a response or an error, for another
    //! message when it is not E_OK
    bool showsReturnCode() const pure nothrow @nogc
    {
        const response = (type & ~someipTpFlag) == 0x80 || (type & ~someipTpFlag) == 0x81;
        return kind == SomeipKind.rpc && (response || returnCode != 0);
    }

    //! Puts the type of the message: its name (`Notification`), `type 0x55` for one of no name,
    //! `Magic cookie client` or `server` for a cookie
    void putType(ref ShortLine t) const pure nothrow @nogc
    {
        if (kind == SomeipKind.magicCookie)
        {
            t.put(method == 0 ? "Magic cookie client" : "Magic cookie server");
            return;
        }
        const name = typeName(type);
        if (name.length)
            t.put(name);
        else
            t.put("type ").hex(type, 2);
    }

    //! Puts the return code: its name (`E_OK`), else in hex
    void putReturnCode(ref ShortLine t) const pure nothrow @nogc
    {
        const code = returnCodeName(returnCode);
        if (code.length)
            t.put(code);
        else
            t.hex(returnCode, 2);
    }
}

//! Reads the header of the SOME/IP message at the start of `data`.
//! @returns false if there is none (`isSomeip`)
bool readSomeipHeader(const(ubyte)[] data, out SomeipHeader header) pure nothrow @nogc
{
    const size = someipSize(data);
    if (size == 0)
        return false;
    header.service = be16At(data, 0);
    header.method = be16At(data, 2);
    header.client = be16At(data, 8);
    header.session = be16At(data, 10);
    header.interfaceVersion = data[13];
    header.type = data[14];
    header.returnCode = data[15];
    header.size = size;
    // A magic cookie is only its header: an ID of a cookie with a payload is shown as a message
    if (header.service == 0xFFFF && (header.method == 0x0000 || header.method == 0x8000)
        && size == someipHeaderSize)
        header.kind = SomeipKind.magicCookie;
    else if (header.service == 0xFFFF && header.method == 0x8100)
        header.kind = SomeipKind.serviceDiscovery;
    return true;
}

//! How much of a message `appendSomeip` writes
enum SomeipText : ubyte
{
    full, // the whole message
    body, // without what columns of its own show: the type, the service and method, the return code
}

//! Appends the SOME/IP message at the start of `data` as text, and the bytes after it in hex.
//! A method `services` describe is named (`Service.method`), its payload decoded if its type
//! carries parameters (`describedValues`).
//! @returns false, appending nothing, if `data` is not a SOME/IP message (`isSomeip`)
bool appendSomeip(Builder)(ref Builder builder, const(ubyte)[] data, SomeipText text = SomeipText.full,
    const SomeipServices services = null) nothrow @nogc
{
    SomeipHeader h;
    if (!readSomeipHeader(data, h))
        return false;
    const payload = data[someipHeaderSize .. h.size];
    const full = text == SomeipText.full;

    final switch (h.kind)
    {
    case SomeipKind.magicCookie:
        if (full)
        {
            ShortLine t;
            h.putType(t);
            builder.appendAscii(t.text);
        }
        break;
    case SomeipKind.serviceDiscovery:
        appendServiceDiscovery(builder, h.session, payload, full);
        break;
    case SomeipKind.rpc:
        const described = services is null ? null : services.find(h.service, h.interfaceVersion, h.method);
        ShortLine t;
        if (full)
        {
            h.putType(t);
            t.put(" ").hex(h.service, 4).put(".").hex(h.method, 4);
            builder.appendAscii(t.text);
            t = ShortLine.init;
        }
        // Named in a body too: the column of the service has only its number
        if (described !is null)
        {
            // A name the file doesn't give is left out, with its dot
            const service = described.serviceName, method = described.name;
            if (service.length)
                builder.appendUtf8(service);
            if (service.length && method.length)
                builder.appendAscii(".", false);
            if (method.length)
                builder.appendUtf8(method, !service.length);
        }
        t.put("v").dec(h.interfaceVersion);
        t.put(" client ").hex(h.client, 4).put(" session ").hex(h.session, 4);
        if (full && h.showsReturnCode)
        {
            t.put(" ");
            h.putReturnCode(t);
        }
        builder.appendAscii(t.text);
        const(SomeipValue)[] values;
        if (described !is null && describedValues(h.type, h.returnCode, *described, values))
            appendSomeipValues(builder, services, values, payload);
        else if (payload.length)
        {
            ShortLine count;
            count.put("[").dec(payload.length).put("]");
            builder.appendAscii(count.text);
            builder.appendHex(cast(const(char)[]) payload);
        }
        break;
    }

    if (h.size < data.length)
    {
        builder.appendAscii("+");
        builder.appendHex(cast(const(char)[]) data[h.size .. $]);
    }
    return true;
}

private:

ushort be16At(const(ubyte)[] data, size_t at) pure nothrow @nogc
{
    return cast(ushort)(data[at] << 8 | data[at + 1]);
}

uint be32At(const(ubyte)[] data, size_t at) pure nothrow @nogc
{
    return cast(uint) data[at] << 24 | data[at + 1] << 16 | data[at + 2] << 8 | data[at + 3];
}

string typeName(ubyte type) pure nothrow @nogc
{
    switch (type)
    {
    case 0x00: return "Request";
    case 0x01: return "RequestNoReturn";
    case 0x02: return "Notification";
    case 0x80: return "Response";
    case 0x81: return "Error";
    case 0x20: return "TP-Request";
    case 0x21: return "TP-RequestNoReturn";
    case 0x22: return "TP-Notification";
    case 0xA0: return "TP-Response";
    case 0xA1: return "TP-Error";
    default: return null;
    }
}

string returnCodeName(ubyte code) pure nothrow @nogc
{
    static immutable string[] names = ["E_OK", "E_NOT_OK", "E_UNKNOWN_SERVICE", "E_UNKNOWN_METHOD",
        "E_NOT_READY", "E_NOT_REACHABLE", "E_TIMEOUT", "E_WRONG_PROTOCOL_VERSION",
        "E_WRONG_INTERFACE_VERSION", "E_MALFORMED_MESSAGE", "E_WRONG_MESSAGE_TYPE", "E_E2E_REPEATED",
        "E_E2E_WRONG_SEQUENCE", "E_E2E", "E_E2E_NOT_AVAILABLE", "E_E2E_NO_NEW_DATA"];
    return code < names.length ? names[code] : null;
}

// ─── Service Discovery ────────────────────────────────────────────────────────

enum sdEntrySize = 16;

//! The highest number of an option an entry can name: a run of 15 from option 255
enum maxSdOptionIndex = 255 + 14;

//! The entries and the options of a message of Service Discovery, with where each option that
//! an entry can name starts: an option is then found at once, not by a walk from the first one
//! for every entry (thousands of entries in a record broken on purpose)
struct SdParts
{
    const(ubyte)[] entries;
    const(ubyte)[] options;
    const(ubyte)[] rest; // the bytes after the options
    private uint[maxSdOptionIndex + 1] _starts;
    private size_t _count; // of the options whose start is known

    //! @returns the option of number `index` (its length, type and body), null if there is none
    const(ubyte)[] option(size_t index) const pure nothrow @nogc return
    {
        if (index >= _count)
            return null;
        const start = _starts[index];
        return options[start .. start + 3 + be16At(options, start)];
    }
}

//! Reads the entries and the options of `payload`, checking that every option fits in it.
//! @returns false if its lengths don't fit
bool readSdParts(const(ubyte)[] payload, out SdParts parts) pure nothrow @nogc
{
    if (payload.length < 12)
        return false;
    const entriesLength = be32At(payload, 4);
    if (entriesLength % sdEntrySize != 0 || entriesLength > payload.length - 12)
        return false;
    const afterEntries = 8 + entriesLength;
    const optionsLength = be32At(payload, afterEntries);
    if (optionsLength > payload.length - afterEntries - 4)
        return false;
    parts.entries = payload[8 .. afterEntries];
    parts.options = payload[afterEntries + 4 .. afterEntries + 4 + optionsLength];
    parts.rest = payload[afterEntries + 4 + optionsLength .. $];

    // Every option must fit: a length, a type, then as many bytes as the length says
    size_t at = 0;
    while (at < parts.options.length)
    {
        const rest = parts.options.length - at;
        if (rest < 3 || be16At(parts.options, at) > rest - 3)
            return false;
        if (parts._count < parts._starts.length)
            parts._starts[parts._count++] = cast(uint) at;
        at += 3 + be16At(parts.options, at);
    }
    return true;
}

void appendServiceDiscovery(Builder)(ref Builder builder, ushort session, const(ubyte)[] payload, bool full) nothrow @nogc
{
    ShortLine head;
    if (full)
        head.put("SD ");
    head.put("session ").hex(session, 4);
    if (payload.length)
        head.put(" flags ").hex(payload[0], 2);
    head.put(":");
    builder.appendAscii(head.text);

    SdParts parts;
    if (!readSdParts(payload, parts))
    {
        builder.appendAscii("[malformed]");
        if (payload.length)
            builder.appendHex(cast(const(char)[]) payload);
        return;
    }

    // A full line shows no more: the entries of a long record are not walked for nothing (the
    // separator of the next one doesn't fit: the line is marked cut)
    for (size_t at = 0; at < parts.entries.length; at += sdEntrySize)
    {
        if (builder.full)
        {
            builder.appendAscii(",", false);
            return;
        }
        if (at)
            builder.appendAscii(",", false);
        const entry = parts.entries[at .. at + sdEntrySize];
        appendSdEntry(builder, entry);

        const runs = entry[3];
        foreach (i; 0 .. runs >> 4)
            appendSdOption(builder, parts, entry[1] + i);
        foreach (i; 0 .. runs & 0x0F)
            appendSdOption(builder, parts, entry[2] + i);
    }

    if (parts.rest.length)
    {
        builder.appendAscii("+");
        builder.appendHex(cast(const(char)[]) parts.rest);
    }
}

void appendSdEntry(Builder)(ref Builder builder, const(ubyte)[] entry) nothrow @nogc
{
    const type = entry[0];
    const service = be16At(entry, 4);
    const instance = be16At(entry, 6);
    const major = entry[8];
    const ttl = be32At(entry, 8) & 0xFF_FFFF;

    ShortLine t;
    switch (type)
    {
    case 0x00:
    case 0x01:
        t.put(type == 0x00 ? "Find" : ttl ? "Offer" : "StopOffer");
        t.put(" ").hex(service, 4).put(" v").dec(major).put(".").dec(be32At(entry, 12));
        break;
    case 0x06:
    case 0x07:
        t.put(type == 0x06 ? (ttl ? "Subscribe" : "StopSubscribe") : (ttl ? "SubscribeAck" : "SubscribeNack"));
        t.put(" ").hex(service, 4).put(" eg ").hex(be16At(entry, 14), 4).put(" v").dec(major);
        break;
    default:
        t.put("entry ").hex(type, 2).put(" ").hex(service, 4);
        break;
    }
    t.put(" inst ").hex(instance, 4);
    if (ttl && (type <= 0x01 || type == 0x06 || type == 0x07))
        t.put(" ttl ").dec(ttl);
    builder.appendAscii(t.text);
}

void appendSdOption(Builder)(ref Builder builder, ref const SdParts parts, size_t index) nothrow @nogc
{
    const option = parts.option(index);
    ShortLine t;
    if (option is null)
    {
        t.put("no option ").dec(index);
        builder.appendAscii(t.text);
        return;
    }

    const type = option[2];
    const kind = type & 0x0F; // 4: IPv4, 6: IPv6
    const length = be16At(option, 0);
    const bool endpoint = (type == 0x04 || type == 0x14 || type == 0x24) && length == 9
        || (type == 0x06 || type == 0x16 || type == 0x26) && length == 21;
    if (!endpoint)
    {
        t.put("option ").hex(type, 2);
        builder.appendAscii(t.text);
        return;
    }

    if (type >> 4 == 1)
        t.put("multicast ");
    else if (type >> 4 == 2)
        t.put("SD ");
    const addressSize = kind == 4 ? 4 : 16;
    const address = option[4 .. 4 + addressSize];
    const protocol = option[4 + addressSize + 1];
    const port = be16At(option, 4 + addressSize + 2);
    if (protocol == 0x06)
        t.put("TCP ");
    else if (protocol == 0x11)
        t.put("UDP ");
    else
        t.put("proto ").hex(protocol, 2).put(" ");
    if (kind == 4)
        t.ipv4(address);
    else
    {
        t.put("[");
        t.ipv6(address);
        t.put("]");
    }
    t.put(":").dec(port);
    builder.appendAscii(t.text);
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import log_core.log_message : LogMessage;

private:
    ubyte[] be16(uint v)
    {
        return [cast(ubyte)(v >> 8), cast(ubyte) v];
    }

    ubyte[] be32(uint v)
    {
        return [cast(ubyte)(v >> 24), cast(ubyte)(v >> 16), cast(ubyte)(v >> 8), cast(ubyte) v];
    }

    import formats.someip.testing_utils : someipMessage;

    alias message = someipMessage;

    // An entry of Service Discovery for a service (Find, Offer)
    ubyte[] serviceEntry(ubyte type, ushort service, ushort instance, ubyte major, uint ttl, uint minor,
        ubyte firstOption = 0, ubyte firstCount = 0, ubyte secondOption = 0, ubyte secondCount = 0)
    {
        return [type, firstOption, secondOption, cast(ubyte)(firstCount << 4 | secondCount)]
            ~ be16(service) ~ be16(instance) ~ major ~ be32(ttl)[1 .. 4] ~ be32(minor);
    }

    // An entry of Service Discovery for an eventgroup (Subscribe, its Ack)
    ubyte[] eventgroupEntry(ubyte type, ushort service, ushort instance, ubyte major, uint ttl,
        ushort eventgroup, ubyte firstOption = 0, ubyte firstCount = 0)
    {
        const ubyte[] head = [type, firstOption, 0, cast(ubyte)(firstCount << 4)];
        return head ~ be16(service) ~ be16(instance) ~ major ~ be32(ttl)[1 .. 4] ~ be16(0) ~ be16(eventgroup);
    }

    // An IPv4 option: an endpoint (0x04), a multicast (0x14) or an SD endpoint (0x24)
    ubyte[] ipv4Option(ubyte type, ubyte[4] address, ubyte protocol, ushort port)
    {
        return be16(9) ~ type ~ cast(ubyte) 0 ~ address[] ~ cast(ubyte) 0 ~ protocol ~ be16(port);
    }

    // A message of Service Discovery: flags, entries, options
    ubyte[] sdMessage(ushort session, ubyte flags, const(ubyte)[] entries, const(ubyte)[] options)
    {
        const payload = [flags, cast(ubyte) 0, cast(ubyte) 0, cast(ubyte) 0] ~ be32(cast(uint) entries.length)
            ~ entries ~ be32(cast(uint) options.length) ~ options;
        return message(0xFFFF, 0x8100, 0, session, 0x02, 0, payload);
    }

    // The text `appendSomeip` makes of `data`, null if it refuses it (and appends nothing)
    string textOf(const(ubyte)[] data, SomeipText text = SomeipText.full, const SomeipServices services = null)
    {
        LogMessage!char msg;
        msg.beginRecord();
        auto builder = msg.payloadBuilder();
        const taken = appendSomeip(builder, data, text, services);
        builder.storePayload();
        assert(taken || msg.payloadText.length == 0, "refused, yet appended: " ~ msg.payloadText);
        return taken ? msg.payloadText.idup : null;
    }
}

@("appendSomeip: a notification with its payload in hex")
unittest
{
    const ubyte[] data = [0x00, 0x7b, 0x80, 0x05, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0xe3, 0x8c,
        0x01, 0x01, 0x02, 0x00, 0x00, 0x00, 0x01, 0x88, 0x01, 0xc3, 0xc4, 0x1d];
    assert(isSomeip(data));
    assert(textOf(data) == "Notification 0x007B.0x8005 v1 client 0x0000 session 0xE38C [8] 00000188 01C3C41D",
        textOf(data));
}

@("appendSomeip: the types of RPC messages, the return code of a response or an error and of another when not E_OK")
unittest
{
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0x00, [0xAA]))
        == "Request 0x1234.0x0001 v1 client 0x0010 session 0x0001 [1] AA");
    assert(textOf(message(0x1234, 0x0002, 0x0010, 0x0002, 0x01, 0x00, []))
        == "RequestNoReturn 0x1234.0x0002 v1 client 0x0010 session 0x0002", "no payload, no [0]");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x80, 0x00, []))
        == "Response 0x1234.0x0001 v1 client 0x0010 session 0x0001 E_OK");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x81, 0x04, []))
        == "Error 0x1234.0x0001 v1 client 0x0010 session 0x0001 E_NOT_READY");
    assert(textOf(message(0x1234, 0x8001, 0x0000, 0x0003, 0x02, 0x0F, [], 3))
        == "Notification 0x1234.0x8001 v3 client 0x0000 session 0x0003 E_E2E_NO_NEW_DATA");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x80, 0x40, []))
        == "Response 0x1234.0x0001 v1 client 0x0010 session 0x0001 0x40", "a code of the user's own");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x20, 0x00, []))
        == "TP-Request 0x1234.0x0001 v1 client 0x0010 session 0x0001", "a segment of SOME/IP-TP");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0xA0, 0x00, []))
        == "TP-Response 0x1234.0x0001 v1 client 0x0010 session 0x0001 E_OK");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x55, 0x00, []))
        == "type 0x55 0x1234.0x0001 v1 client 0x0010 session 0x0001");
}

@("appendSomeip: what is not a SOME/IP message is refused, nothing appended")
unittest
{
    const valid = message(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0x00, [1, 2, 3, 4]);
    assert(isSomeip(valid));
    assert(textOf(valid[0 .. 15]) is null, "shorter than a header");
    assert(textOf(valid[0 .. $ - 1]) is null, "its length beyond the data");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0x00, [], 1, 2)) is null, "protocol version 2");
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0x00, [], 1, 1, 7)) is null,
        "a length shorter than the rest of the header");
    assert(textOf([]) is null);
    assert(!isSomeip(valid[0 .. 15]));
}

@("appendSomeip: bytes after the message follow it in hex")
unittest
{
    const data = message(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0x00, [0xAA]) ~ cast(const(ubyte)[]) [0xBB, 0xCC];
    assert(textOf(data) == "Request 0x1234.0x0001 v1 client 0x0010 session 0x0001 [1] AA + BBCC", textOf(data));
}

@("appendSomeip: the magic cookies of a TCP stream")
unittest
{
    assert(textOf(message(0xFFFF, 0x0000, 0xDEAD, 0xBEEF, 0x01, 0x00, [], 1, 1, 8)) == "Magic cookie client");
    assert(textOf(message(0xFFFF, 0x8000, 0xDEAD, 0xBEEF, 0x02, 0x00, [], 1, 1, 8)) == "Magic cookie server");
    assert(textOf(message(0xFFFF, 0x0000, 0xDEAD, 0xBEEF, 0x01, 0x00, [1, 2, 3, 4]))
        == "RequestNoReturn 0xFFFF.0x0000 v1 client 0xDEAD session 0xBEEF [4] 01020304",
        "the ID of a cookie with a payload: a message like any other, nothing hidden");
}

@("appendSomeip: Service Discovery, its entries with their endpoints, a stop as a TTL of zero")
unittest
{
    const options = ipv4Option(0x04, [10, 0, 0, 1], 0x11, 30_501) ~ ipv4Option(0x04, [10, 0, 0, 1], 0x06, 30_502)
        ~ ipv4Option(0x14, [239, 1, 1, 1], 0x11, 30_490);
    const entries = serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0, 0, 2)
        ~ serviceEntry(0x00, 0x0456, 0xFFFF, 0xFF, 3, 0xFFFF_FFFF)
        ~ serviceEntry(0x01, 0x007B, 0x0001, 1, 0, 2)
        ~ eventgroupEntry(0x06, 0x007B, 0x0001, 1, 3, 0x0010, 0, 1)
        ~ eventgroupEntry(0x07, 0x007B, 0x0001, 1, 3, 0x0010, 2, 1)
        ~ eventgroupEntry(0x07, 0x007B, 0x0001, 1, 0, 0x0010)
        ~ eventgroupEntry(0x06, 0x007B, 0x0001, 1, 0, 0x0010);
    const text = textOf(sdMessage(0x0005, 0xC0, entries, options));
    assert(text == "SD session 0x0005 flags 0xC0:"
        ~ " Offer 0x007B v1.0 inst 0x0001 ttl 3 UDP 10.0.0.1:30501 TCP 10.0.0.1:30502,"
        ~ " Find 0x0456 v255.4294967295 inst 0xFFFF ttl 3,"
        ~ " StopOffer 0x007B v1.2 inst 0x0001,"
        ~ " Subscribe 0x007B eg 0x0010 v1 inst 0x0001 ttl 3 UDP 10.0.0.1:30501,"
        ~ " SubscribeAck 0x007B eg 0x0010 v1 inst 0x0001 ttl 3 multicast UDP 239.1.1.1:30490,"
        ~ " SubscribeNack 0x007B eg 0x0010 v1 inst 0x0001,"
        ~ " StopSubscribe 0x007B eg 0x0010 v1 inst 0x0001", text);
}

@("appendSomeip: Service Discovery with an IPv6 endpoint, an option of another kind, an option it hasn't, an entry of another type")
unittest
{
    const ubyte[16] address = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 0x34];
    const options = be16(21) ~ cast(ubyte) 0x06 ~ cast(ubyte) 0 ~ address[] ~ cast(ubyte) 0 ~ cast(ubyte) 0x11
        ~ be16(30_501) ~ be16(5) ~ cast(ubyte) 0x02 ~ cast(ubyte) 0 ~ be16(1) ~ be16(2);
    const entries = serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0, 0, 2, 5, 1)
        ~ serviceEntry(0x05, 0x007B, 0x0001, 1, 3, 0);
    const text = textOf(sdMessage(0x0001, 0x80, entries, options));
    assert(text == "SD session 0x0001 flags 0x80:"
        ~ " Offer 0x007B v1.0 inst 0x0001 ttl 3 UDP [fd00::1234]:30501 option 0x02 no option 5,"
        ~ " entry 0x05 0x007B inst 0x0001", text);
}

@("appendSomeip: Service Discovery, the options an entry can name among more than that: a run of 15 from 255")
unittest
{
    ubyte[] options;
    foreach (i; 0 .. 300)
        options ~= i == 269 ? ipv4Option(0x04, [10, 0, 0, 2], 0x11, 269) : be16(1) ~ cast(ubyte) 0x02 ~ cast(ubyte) 0;
    const entries = serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0, 255, 1, 255, 15);
    const text = textOf(sdMessage(0x0001, 0x80, entries, options));
    assert(text == "SD session 0x0001 flags 0x80: Offer 0x007B v1.0 inst 0x0001 ttl 3 option 0x02"
        ~ " option 0x02 option 0x02 option 0x02 option 0x02 option 0x02 option 0x02 option 0x02"
        ~ " option 0x02 option 0x02 option 0x02 option 0x02 option 0x02 option 0x02 option 0x02"
        ~ " UDP 10.0.0.2:269", text);
}

@("appendSomeip: bytes of Service Discovery after its options follow it in hex")
unittest
{
    auto data = sdMessage(0x0001, 0x80, serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0), []);
    data ~= cast(const(ubyte)[]) [0xAA, 0xBB];
    data[4 .. 8] = be32(cast(uint) data.length - 8);
    assert(textOf(data) == "SD session 0x0001 flags 0x80: Offer 0x007B v1.0 inst 0x0001 ttl 3 + AABB", textOf(data));
}

@("appendSomeip: Service Discovery whose lengths don't fit is shown in hex after its header")
unittest
{
    auto data = sdMessage(0x0001, 0x80, serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0), []);
    data[16 + 4 .. 16 + 8] = be32(32); // entries beyond the message
    assert(textOf(data) == "SD session 0x0001 flags 0x80: [malformed] 80000000 00000020 01000000 007B0001"
        ~ " 01000003 00000000 00000000", textOf(data));
    assert(textOf(message(0xFFFF, 0x8100, 0, 1, 0x02, 0, [0x80])) == "SD session 0x0001 flags 0x80: [malformed] 80");
}

@("readSomeipHeader: the fields, the kind by the message ID, the level, the type and return code as text")
unittest
{
    SomeipHeader h;
    assert(readSomeipHeader(message(0x1234, 0x8001, 0x0010, 0x0002, 0x81, 0x04, [1, 2], 3), h));
    assert(h.service == 0x1234 && h.method == 0x8001 && h.client == 0x0010 && h.session == 0x0002);
    assert(h.interfaceVersion == 3 && h.type == 0x81 && h.returnCode == 0x04 && h.size == 18);
    assert(h.kind == SomeipKind.rpc && h.level == LogLevel.Error && h.showsReturnCode);
    ShortLine t;
    h.putType(t);
    t.put(" ");
    h.putReturnCode(t);
    assert(t.text == "Error E_NOT_READY", t.text);

    assert(readSomeipHeader(message(0x1234, 0x0001, 0x0010, 0x0002, 0x00, 0x00, []), h));
    assert(h.level == LogLevel.None && !h.showsReturnCode, "a request with E_OK");
    assert(readSomeipHeader(message(0x1234, 0x0001, 0x0010, 0x0002, 0x80, 0x01, []), h));
    assert(h.level == LogLevel.Error && h.showsReturnCode, "a response with E_NOT_OK");
    assert(readSomeipHeader(message(0x1234, 0x0001, 0x0010, 0x0002, 0xA1, 0x00, []), h));
    assert(h.level == LogLevel.Error, "a segment of an error");
    assert(readSomeipHeader(message(0x1234, 0x0001, 0x0010, 0x0002, 0x80, 0x40, []), h));
    ShortLine code;
    h.putReturnCode(code);
    assert(code.text == "0x40");

    assert(readSomeipHeader(sdMessage(1, 0x80, [], []), h) && h.kind == SomeipKind.serviceDiscovery);
    assert(h.level == LogLevel.None);
    assert(readSomeipHeader(message(0xFFFF, 0x8000, 0xDEAD, 0xBEEF, 0x02, 0x00, [], 1, 1, 8), h));
    assert(h.kind == SomeipKind.magicCookie && h.level == LogLevel.None);
    ShortLine cookie;
    h.putType(cookie);
    assert(cookie.text == "Magic cookie server");

    assert(!readSomeipHeader(message(0x1234, 0x0001, 0x0010, 0x0002, 0x00, 0x00, [], 1, 2), h), "protocol 2");
}

@("appendSomeip: the body, without the type, service, method and return code that columns show")
unittest
{
    assert(textOf(message(0x1234, 0x0001, 0x0010, 0x0001, 0x80, 0x04, [0xAA]), SomeipText.body)
        == "v1 client 0x0010 session 0x0001 [1] AA");
    const sd = sdMessage(0x0005, 0xC0, serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0), []);
    assert(textOf(sd, SomeipText.body) == "session 0x0005 flags 0xC0: Offer 0x007B v1.0 inst 0x0001 ttl 3",
        textOf(sd, SomeipText.body));
    assert(textOf(message(0xFFFF, 0x0000, 0xDEAD, 0xBEEF, 0x01, 0x00, [], 1, 1, 8), SomeipText.body) == "");
}

@("appendSomeip: a method its services describe is named and its payload decoded, in a body too")
unittest
{
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;

    auto reader = new SomeipServicesReader;
    reader.read(someipFibex(serviceInterface("TestService", 123, 1, events(event("TimeEvent", 32_773,
            input("Timestamp", "/CommonDatatype_INT64", 0, utilization())))), commonTypes("INT64")));
    const services = reader.finish();
    const ubyte[] payload = [0x00, 0x00, 0x01, 0x88, 0x01, 0xc3, 0xc4, 0x1d];
    const data = message(0x007B, 0x8005, 0, 0xE38C, 0x02, 0, payload);
    assert(textOf(data, SomeipText.full, services) == "Notification 0x007B.0x8005 TestService.TimeEvent v1"
        ~ " client 0x0000 session 0xE38C {Timestamp: 1683656786973}", textOf(data, SomeipText.full, services));
    assert(textOf(data, SomeipText.body, services)
        == "TestService.TimeEvent v1 client 0x0000 session 0xE38C {Timestamp: 1683656786973}",
        "the service named too: its column has only its number");

    const error = message(0x007B, 0x8005, 0, 1, 0x81, 0x01, payload);
    assert(textOf(error, SomeipText.full, services) == "Error 0x007B.0x8005 TestService.TimeEvent v1"
        ~ " client 0x0000 session 0x0001 E_NOT_OK [8] 00000188 01C3C41D", "an error: named, its payload in hex");
    const other = message(0x007B, 0x8006, 0, 1, 0x02, 0, payload);
    assert(textOf(other, SomeipText.full, services)
        == "Notification 0x007B.0x8006 v1 client 0x0000 session 0x0001 [8] 00000188 01C3C41D", "no description");
}

@("appendSomeip: a service of no name gives the method's alone, no dot")
unittest
{
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;

    auto reader = new SomeipServicesReader;
    reader.read(someipFibex(serviceInterface("", 123, 1, events(event("TimeEvent", 32_773, ""))), ""));
    const services = reader.finish();
    const data = message(0x007B, 0x8005, 0, 1, 0x02, 0, []);
    assert(textOf(data, SomeipText.full, services) == "Notification 0x007B.0x8005 TimeEvent v1"
        ~ " client 0x0000 session 0x0001 {}", textOf(data, SomeipText.full, services));
}

@("appendSomeip: Service Discovery stops at the entries once the line is full")
unittest
{
    // Counts what is appended; full after `room` appends
    static struct Counting
    {
        size_t room;
        size_t appends;

        bool full() const pure nothrow @nogc
        {
            return appends >= room;
        }

        void appendAscii(const(char)[], bool = true) pure nothrow @nogc
        {
            appends++;
        }

        void appendUtf8(const(char)[], bool = true) pure nothrow @nogc
        {
            appends++;
        }

        void appendHex(const(char)[]) pure nothrow @nogc
        {
            appends++;
        }
    }

    ubyte[] entries;
    foreach (_; 0 .. 1000)
        entries ~= serviceEntry(0x01, 0x007B, 0x0001, 1, 3, 0, 0, 1);
    const data = sdMessage(0x0001, 0x80, entries, ipv4Option(0x04, [10, 0, 0, 1], 0x11, 30_501));
    auto builder = Counting(20);
    assert(appendSomeip(builder, data));
    assert(builder.appends < 30, "no entry is written once the line is full");
}

@("isSomeipSegment: one TP segment of its datagram, its place, the header of the joined message")
unittest
{
    import formats.someip.testing_utils : someipMessage, tpSegment;

    const message = someipMessage(0x1234, 0x0001, 0x0010, 0x0002, 0x02, 0, new ubyte[48]);
    const segment = tpSegment(message, 16, 16);
    assert(isSomeipSegment(segment, segment.length));
    assert(!isSomeipSegment(message, message.length), "not a TP type");
    assert(!isSomeipSegment(segment, segment.length + 1), "more in the datagram");
    assert(isSomeipSegment(segment[0 .. 24], segment.length), "cut short by the capture");

    const s = someipSegmentOf(segment);
    assert(s.at == 16 && !s.last && s.wireLength == 16 && s.bytes.length == 16);
    assert(s.identity == someipSegmentOf(tpSegment(message, 32, 16)).identity);
    assert(someipSegmentOf(tpSegment(message, 32, 16)).last);

    ubyte[someipHeaderSize] header;
    joinedSomeipHeader(segment, 48, header[]);
    assert(header[] == message[0 .. someipHeaderSize]);
}
