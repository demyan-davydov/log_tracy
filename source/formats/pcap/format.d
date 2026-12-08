//! Captures of network traffic, pcap and pcapng: a frame per record, its time, endpoints and
//! protocol in columns; SOME/IP over UDP or TCP read message by message (service, method, type,
//! return code in columns, the rest in the payload), any other payload in hex. The settings the
//! head of a file tells (CaptureSettings: byte order, unit of time, link type) are the variant;
//! its interfaces (InterfaceInfo: the link and unit of each) the format holds, if it had the head.
//! The payloads of SOME/IP are decoded by the services of a FIBEX, if the format has them
//! (withServices, formats/someip/payload).
module formats.pcap.format;

import formats.net.packet;
import formats.pcap.capture;
import formats.someip.message;
import formats.someip.services : SomeipServices;
import log_core.log_format;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import utils.short_line : ShortLine;
import utils.ui_text : uiText;

//! How the user and the settings know PcapFormat
enum FormatInfo pcapFormatInfo = FormatInfo("pcap", "Packet capture (pcap, pcapng)", "PCP", readsHead: true);

//! The fields of a record of PcapFormat
enum PcapField
{
    Source,
    Destination,
    Protocol,
    Service,
    Method,
    Type,
    ReturnCode,
}

//! @returns true if the records of `format` can be decoded by SOME/IP services (withServices)
bool takesServices(const(LogFormat) format) pure nothrow @nogc
{
    return cast(const(PcapFormat)) format !is null;
}

//! @brief `format` decoding the payloads of SOME/IP by `services` (none for null): the same
//! records, the bytes split the same way
//! @returns null if `format` takes no services (takesServices)
LogFormat withServices(const(LogFormat) format, immutable SomeipServices services) pure nothrow
{
    const pcap = cast(const(PcapFormat)) format;
    return pcap is null ? null : new PcapFormat(pcap._settings, services, pcap._interfaces);
}

final class PcapFormat : LogFormat
{
    private immutable CaptureSettings _settings; // read concurrently: never changed
    private immutable SomeipServices _services; // read concurrently: never changed
    // Of the head it was created with (readInterfaces): a frame of one is read by it; empty with no head
    private immutable InterfaceInfo[] _interfaces; // likewise

    this(CaptureSettings settings, immutable SomeipServices services = null,
        immutable(InterfaceInfo)[] interfaces = null) pure nothrow @nogc @safe
    {
        _settings = settings;
        _services = services;
        _interfaces = interfaces;
    }

    //! The SOME/IP services payloads are decoded by, null if none
    immutable(SomeipServices) services() const pure nothrow @nogc
    {
        return _services;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return pcapFormatInfo;
    }

    // Type and RC are colored by the level: an error is seen with Level hidden
    private static immutable ColumnInfo[] _columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("src", "Source", ColumnKind.Text, PcapField.Source),
        ColumnInfo("dst", "Destination", ColumnKind.Text, PcapField.Destination),
        ColumnInfo("proto", "Proto", ColumnKind.Text, PcapField.Protocol, hint: "Protocol"),
        ColumnInfo("service", "Service", ColumnKind.Hex, PcapField.Service, hint: "SOME/IP service ID"),
        ColumnInfo("method", "Method", ColumnKind.Hex, PcapField.Method, hint: "SOME/IP method or event ID"),
        ColumnInfo("type", "Type", ColumnKind.Text, PcapField.Type, byLevel: true, hint: "SOME/IP message type"),
        ColumnInfo("rc", "RC", ColumnKind.Text, PcapField.ReturnCode, byLevel: true, hint: "SOME/IP return code"),
        ColumnInfo("level", "Level", ColumnKind.Level, -1, shownByDefault: false),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
    {
        return scanCapture(_settings, data, from, offsets, final_);
    }

    override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        return captureRecordAt(_settings, data, offset);
    }

    override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
    {
        msg.beginRecord();
        CapturedFrame captured;
        if (!readFrame(_settings, record, captured, _interfaces))
            return false;
        if (captured.hasTime)
        {
            msg.timeNs = captured.timeNs;
            msg.timeKind = TimeKind.Absolute;
        }

        // A link not read, named by its number; an interface the head didn't tell (pcapng): the frame as it is
        if (captured.link == LinkType.unknown)
        {
            if (captured.linkNumber >= 0)
            {
                ShortLine t;
                t.put("link ").dec(captured.linkNumber);
                setText(msg, PcapField.Protocol, t);
            }
            auto builder = msg.payloadBuilder();
            if (_settings.kind == CaptureKind.pcapng && captured.linkNumber < 0)
            {
                ShortLine t;
                t.put("interface ").dec(captured.interfaceId).put(":");
                builder.appendAscii(t.text);
            }
            appendCut(builder, captured);
            appendBytes(builder, captured.frame);
            return true;
        }

        const packet = readPacket(captured.frame, captured.link);
        ShortLine t;
        putEndpoint(t, packet, true);
        setText(msg, PcapField.Source, t);
        putEndpoint(t, packet, false);
        setText(msg, PcapField.Destination, t);

        SomeipHeader shown;
        size_t shownAt;
        const transport = packet.transport == Transport.udp || packet.transport == Transport.tcp;
        const someip = transport && readMessages(packet.payload, shown, shownAt, msg.level);
        if (someip)
        {
            t.put(shown.kind == SomeipKind.serviceDiscovery ? "SOME/IP-SD" : "SOME/IP");
            setText(msg, PcapField.Protocol, t);
            msg.setNumber(PcapField.Service, shown.service);
            msg.setNumber(PcapField.Method, shown.method);
            shown.putType(t);
            setText(msg, PcapField.Type, t);
            if (shown.showsReturnCode)
            {
                shown.putReturnCode(t);
                setText(msg, PcapField.ReturnCode, t);
            }
        }
        else
        {
            putProtocol(t, packet);
            setText(msg, PcapField.Protocol, t);
        }

        auto builder = msg.payloadBuilder();
        appendCut(builder, captured); // first: the hex of a long frame may fill the line
        if (!someip)
        {
            appendBytes(builder, packet.payload);
            return true;
        }
        // The messages in their order: the one of the columns without what they show, the others whole;
        // a full line shows no more: the messages of a long segment are not walked for nothing
        bool written;
        for (size_t at; at < packet.payload.length;)
        {
            if (builder.full)
            {
                builder.appendAscii("|"); // doesn't fit: the line is marked cut
                break;
            }
            const message = packet.payload[at .. $];
            const size = someipSize(message);
            const inColumns = at == shownAt;
            // A cookie shown in the columns writes nothing: no separator for it
            if (!(inColumns && shown.kind == SomeipKind.magicCookie))
            {
                if (written)
                    builder.appendAscii("|");
                appendSomeip(builder, message[0 .. size], inColumns ? SomeipText.body : SomeipText.full,
                    _services);
                written = true;
            }
            at += size;
        }
        return true;
    }

    //! Sets a text field to `t`, if not empty, and empties `t`
    private static void setText(ref LogMessage!wchar msg, PcapField field, ref ShortLine t) nothrow @nogc
    {
        if (t.text.length)
            msg.setText(field, t.text);
        t = ShortLine.init;
    }
}

//! Reads `payload` as SOME/IP messages one after another that fill it exactly, and picks the one
//! the columns show (`shown`, at `shownAt`): the first error, else the first that is not a magic
//! cookie, else the first; `level` Error if there is an error.
//! @returns false if `payload` is not such messages
private bool readMessages(const(ubyte)[] payload, out SomeipHeader shown, out size_t shownAt, ref LogLevel level) pure nothrow @nogc
{
    enum Rank { none, cookie, message, error }
    Rank best;
    for (size_t at; at < payload.length;)
    {
        SomeipHeader h;
        if (!readSomeipHeader(payload[at .. $], h))
            return false;
        const rank = h.level == LogLevel.Error ? Rank.error : h.kind == SomeipKind.magicCookie ? Rank.cookie : Rank.message;
        if (rank > best)
        {
            best = rank;
            shown = h;
            shownAt = at;
        }
        at += h.size;
    }
    if (best == Rank.none)
        return false;
    if (best == Rank.error)
        level = LogLevel.Error;
    return true;
}

//! Appends `bytes` as "[count] hex"
private void appendBytes(Builder)(ref Builder builder, const(ubyte)[] bytes) nothrow @nogc
{
    if (!bytes.length)
        return;
    ShortLine count;
    count.put("[").dec(bytes.length).put("]");
    builder.appendAscii(count.text);
    builder.appendHex(cast(const(char)[]) bytes);
}

//! Appends "(45 of 1514 bytes captured)" for a frame captured shorter than it was on the wire:
//! before the bytes, whose hex may fill the line
private void appendCut(Builder)(ref Builder builder, ref const CapturedFrame captured) nothrow @nogc
{
    if (captured.frame.length >= captured.wireLength)
        return;
    ShortLine t;
    t.put("(").dec(captured.frame.length).put(" of ").dec(captured.wireLength).put(" bytes captured)");
    builder.appendAscii(t.text);
}

final class PcapDetector : FormatDetector
{
    private static immutable int[] _variants = allVariants();

    override const(int)[] variants() const pure nothrow
    {
        return _variants;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return pcapFormatInfo;
    }

    override Detection detect(string path, const(ubyte)[] head) const
    {
        CaptureSettings settings;
        return readSettings(head, settings) ? Detection(1, settings.variant) : Detection.init;
    }

    //! @throws FormatException (unreadable) if `variant` is none of the format, or `head` is
    //! not of a capture of that variant: the file was written anew since it was detected
    override LogFormat create(int variant, const(ubyte)[] head) const
    {
        CaptureSettings settings, ofHead;
        if (!settingsOf(variant, settings) || head.length && (!readSettings(head, ofHead) || ofHead.variant != variant))
            throw new FormatException(FormatException.Kind.unreadable, uiText("not a log of a format Log Tracy can read"));
        return new PcapFormat(settings, null, readInterfaces(head));
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.net.testing_utils;
    import formats.pcap.testing_utils;
    import std.algorithm : canFind;
    import std.exception : assertThrown;

private:
    // A SOME/IP message: its header, then `payload`
    ubyte[] someip(ushort service, ushort method, ushort client, ushort session, ubyte type,
        ubyte returnCode, const(ubyte)[] payload)
    {
        return be16(service) ~ be16(method) ~ be32(cast(uint)(8 + payload.length)) ~ be16(client) ~ be16(session)
            ~ [cast(ubyte) 1, cast(ubyte) 1, type, returnCode] ~ payload;
    }

    enum ubyte[4] hostA = [10, 0, 0, 1];
    enum ubyte[4] hostB = [10, 0, 0, 2];

    // A UDP datagram from hostA:30501 to hostB:30502 over Ethernet
    ubyte[] udpFrame(const(ubyte)[] payload)
    {
        return ethernet(etherIpv4, ipv4(protoUdp, hostA, hostB, udp(30_501, 30_502, payload)));
    }

    // `frames` as a pcap file, a second apart from 1_700_000_000
    ubyte[] pcapOf(const(ubyte)[][] frames...)
    {
        auto data = pcapHeader();
        foreach (i, frame; frames)
            data ~= pcapRecord(frame, cast(uint)(1_700_000_000 + i), 250_000);
        return data;
    }

    PcapFormat formatOf(const(ubyte)[] head)
    {
        return cast(PcapFormat) new PcapDetector().create(new PcapDetector().detect("x.pcap", head).variant, head);
    }

    // Decodes the first record of `data`
    void decodeFirst(const(ubyte)[] data, ref LogMessage!wchar msg)
    {
        auto format = formatOf(data);
        size_t[4] offsets;
        const scanned = format.scanRecords(data, 0, offsets[], true);
        assert(scanned.count >= 1, "no record");
        assert(format.decode(msg, format.recordAt(data, offsets[0])), "not decoded");
    }
}

@("PcapDetector: pcap and pcapng by their magic, the variant from the head")
unittest
{
    auto detector = new PcapDetector();
    foreach (head; [pcapHeader(), pcapHeader(1, true, true), sectionHeader() ~ interfaceDescription(113, 9)])
    {
        const detection = detector.detect("x", head);
        CaptureSettings settings;
        assert(readSettings(head, settings) && detection.score == 1 && detection.variant == settings.variant);
        assert(detector.variants.canFind(detection.variant));
    }
    assert(detector.detect("x.pcap", cast(const(ubyte)[]) "a line of text\n").score == 0);
    assert(detector.detect("x.pcap", null).score == 0);
}

@("PcapDetector.create: the variant of the head, any variant with no head, an error for another head")
unittest
{
    auto detector = new PcapDetector();
    const head = pcapHeader(1, false, true);
    const variant = detector.detect("x", head).variant;
    assert(detector.create(variant, head) !is null);
    assert(detector.create(variant, null) !is null, "no head yet: a stream, a file being written");
    assertThrown!FormatException(detector.create(variant, pcapHeader()), "written anew in microseconds");
    assertThrown!FormatException(detector.create(variant, cast(const(ubyte)[]) "text\n"));
    assertThrown!FormatException(detector.create(-1, null));
}

@("PcapFormat: every variant has the same columns, Payload last")
unittest
{
    auto detector = new PcapDetector();
    foreach (variant; detector.variants)
        assert(detector.create(variant, null).columns == PcapFormat._columns);
    assert(PcapFormat._columns[$ - 1].kind == ColumnKind.Payload);
    foreach (ref column; PcapFormat._columns)
        assert(column.byLevel == (column.id == "type" || column.id == "rc"), "an error is seen with Level hidden");
}

@("PcapFormat: scanRecords and recordAt find the frames of a capture")
unittest
{
    const data = pcapOf(udpFrame([1]), udpFrame([2, 3]));
    auto format = formatOf(data);
    size_t[4] offsets;
    const scanned = format.scanRecords(data, 0, offsets[], true);
    assert(scanned.count == 2 && scanned.next == data.length && offsets[0] == 24);
    assert(format.recordAt(data, offsets[1]) == data[offsets[1] .. $]);
    assert(format.recordAt(data, data.length).length == 0);
}

@("PcapFormat: a SOME/IP request over UDP, its header in columns")
unittest
{
    LogMessage!wchar msg;
    decodeFirst(pcapOf(udpFrame(someip(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0, [0xAA, 0xBB]))), msg);
    assert(msg.timeKind == TimeKind.Absolute && msg.timeNs == 1_700_000_000_250_000_000);
    assert(msg.text(PcapField.Source) == "10.0.0.1:30501/udp"w);
    assert(msg.text(PcapField.Destination) == "10.0.0.2:30502/udp"w);
    assert(msg.text(PcapField.Protocol) == "SOME/IP"w);
    assert(msg.number(PcapField.Service) == 0x1234 && msg.number(PcapField.Method) == 0x0001);
    assert(msg.text(PcapField.Type) == "Request"w);
    assert(!msg.hasField(PcapField.ReturnCode), "a request tells no return code");
    assert(msg.level == LogLevel.None);
    assert(msg.payloadText == "v1 client 0x0010 session 0x0001 [2] AABB"w);
}

@("PcapFormat: several SOME/IP messages of a datagram, an error among them")
unittest
{
    LogMessage!wchar msg;
    const first = someip(0x1234, 0x0001, 0x0010, 0x0002, 0x80, 0, [0x01]);
    const second = someip(0x1234, 0x0002, 0x0010, 0x0003, 0x81, 0x02, null);
    decodeFirst(pcapOf(udpFrame(first ~ second)), msg);
    assert(msg.text(PcapField.Type) == "Error"w && msg.text(PcapField.ReturnCode) == "E_UNKNOWN_SERVICE"w,
        "the columns of the error: they are colored by it");
    assert(msg.number(PcapField.Method) == 0x0002 && msg.level == LogLevel.Error);
    assert(msg.payloadText == "Response 0x1234.0x0001 v1 client 0x0010 session 0x0002 E_OK [1] 01 | "w
            ~ "v1 client 0x0010 session 0x0003"w, "in their order, the one of the columns without them");

    decodeFirst(pcapOf(udpFrame(second ~ first)), msg);
    assert(msg.text(PcapField.Type) == "Error"w && msg.number(PcapField.Method) == 0x0002, "the first error");
}

@("PcapFormat: SOME/IP messages of a TCP segment")
unittest
{
    LogMessage!wchar msg;
    const first = someip(0x1234, 0x0001, 0x0010, 0x0001, 0x02, 0, [0xAA]);
    const second = someip(0x1234, 0x0002, 0x0010, 0x0002, 0x02, 0, null);
    decodeFirst(pcapOf(ethernet(etherIpv4, ipv4(protoTcp, hostA, hostB, tcp(30_501, 30_502, first ~ second)))), msg);
    assert(msg.text(PcapField.Source) == "10.0.0.1:30501/tcp"w && msg.text(PcapField.Protocol) == "SOME/IP"w);
    assert(msg.number(PcapField.Method) == 0x0001 && msg.text(PcapField.Type) == "Notification"w);
    assert(msg.payloadText == "v1 client 0x0010 session 0x0001 [1] AA | Notification 0x1234.0x0002 v1 client 0x0010 session 0x0002"w);
}

@("PcapFormat: a magic cookie leaves the columns to the message after it")
unittest
{
    LogMessage!wchar msg;
    const cookie = someip(0xFFFF, 0x0000, 0xDEAD, 0xBEEF, 0x01, 0, null);
    const request = someip(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0, [0xAA]);
    const frame = ethernet(etherIpv4, ipv4(protoTcp, hostA, hostB, tcp(30_501, 30_502, cookie ~ request)));
    decodeFirst(pcapOf(frame), msg);
    assert(msg.number(PcapField.Service) == 0x1234 && msg.text(PcapField.Type) == "Request"w);
    assert(msg.payloadText == "Magic cookie client | v1 client 0x0010 session 0x0001 [1] AA"w);

    const cookies = ethernet(etherIpv4, ipv4(protoTcp, hostA, hostB, tcp(30_501, 30_502, cookie ~ cookie)));
    decodeFirst(pcapOf(cookies), msg);
    assert(msg.text(PcapField.Type) == "Magic cookie client"w, "cookies only: the first");
    assert(msg.payloadText == "Magic cookie client"w, "no separator before the first part written");
}

@("PcapFormat: a message of SOME/IP Service Discovery")
unittest
{
    LogMessage!wchar msg;
    const payload = cast(const(ubyte)[]) [0xC0, 0, 0, 0] ~ be32(0) ~ be32(0);
    decodeFirst(pcapOf(udpFrame(someip(0xFFFF, 0x8100, 0, 0x0005, 0x02, 0, payload))), msg);
    assert(msg.text(PcapField.Protocol) == "SOME/IP-SD"w);
    assert(msg.number(PcapField.Service) == 0xFFFF && msg.number(PcapField.Method) == 0x8100);
    assert(msg.payloadText.length > 0 && msg.payloadText[0 .. 14] == "session 0x0005"w);
}

@("PcapFormat: a payload that is not whole SOME/IP messages is shown in hex, its protocol by its layer")
unittest
{
    LogMessage!wchar msg;
    decodeFirst(pcapOf(udpFrame([1, 2, 3])), msg);
    assert(msg.text(PcapField.Protocol) == "UDP"w && !msg.hasField(PcapField.Service));
    assert(msg.payloadText == "[3] 010203"w);

    const cut = someip(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0, [0xAA, 0xBB])[0 .. $ - 1];
    decodeFirst(pcapOf(udpFrame(cut)), msg);
    assert(msg.text(PcapField.Protocol) == "UDP"w, "a message longer than the datagram");

    const tcpFrame = ethernet(etherIpv4, ipv4(protoTcp, hostA, hostB, tcp(30_501, 30_502, null)));
    decodeFirst(pcapOf(tcpFrame), msg);
    assert(msg.text(PcapField.Protocol) == "TCP"w && msg.text(PcapField.Source) == "10.0.0.1:30501/tcp"w);
    assert(msg.payloadText.length == 0, "a segment with no data");
}

@("PcapFormat: the hex of a frame too long for a row ends with a mark")
unittest
{
    import std.algorithm : endsWith, startsWith;

    LogMessage!wchar msg;
    decodeFirst(pcapOf(udpFrame(new ubyte[40_000])), msg);
    assert(msg.payloadText.startsWith("[40000] 00000000"w) && msg.payloadText.endsWith("…"w));
}

@("PcapFormat: a frame of no IP, its MAC addresses")
unittest
{
    LogMessage!wchar msg;
    decodeFirst(pcapOf(ethernet(etherArp, [0, 1, 8, 0])), msg);
    assert(msg.text(PcapField.Protocol) == "ARP"w);
    assert(msg.text(PcapField.Source) == "02:00:00:00:00:01"w);
    assert(msg.payloadText == "[4] 00010800"w);
}

@("PcapFormat: a frame captured shorter than it was on the wire says so")
unittest
{
    LogMessage!wchar msg;
    const frame = udpFrame([1, 2, 3]);
    decodeFirst(pcapHeader() ~ pcapRecord(frame[0 .. $ - 1], 1, 0, false, cast(int) frame.length), msg);
    assert(msg.payloadText == "(44 of 45 bytes captured) [2] 0102"w);
    // A frame whose hex fills the line still tells it was captured short
    const big = udpFrame(new ubyte[40_000]);
    decodeFirst(pcapHeader() ~ pcapRecord(big[0 .. $ - 1], 1, 0, false, cast(int) big.length), msg);
    assert(msg.payloadText[0 .. 30] == "(40041 of 40042 bytes captured"w, "before the hex the line can't hold");
}

@("PcapFormat: each interface of pcapng read by its own link and unit of time")
unittest
{
    LogMessage!wchar msg;
    const frame = udpFrame([1]);
    const data = sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(1, 9) ~ enhancedPacket(frame, 5, 1);
    decodeFirst(data, msg);
    assert(msg.text(PcapField.Protocol) == "UDP"w && msg.payloadText == "[1] 01"w);
    assert(msg.timeKind == TimeKind.Absolute && msg.timeNs == 5);
}

@("PcapFormat: with no head, a frame of an interface unlike interface 0 is shown whole in hex")
unittest
{
    LogMessage!wchar msg;
    const frame = udpFrame([1]);
    const head = sectionHeader() ~ interfaceDescription(1) ~ interfaceDescription(113);
    auto format = new PcapDetector().create(new PcapDetector().detect("x.pcap", head).variant, null);
    assert(format.decode(msg, enhancedPacket(frame, 0, 1)));
    assert(!msg.hasField(PcapField.Protocol) && !msg.hasField(PcapField.Source));
    import std.conv : to;

    assert(msg.payloadText[0 .. 17] == "interface 1: [43]"w, msg.payloadText.to!string);
    assert(msg.timeKind == TimeKind.None, "its unit of time is not known");
}

@("PcapFormat: a link not read is named by its number in Proto, its frame in hex")
unittest
{
    LogMessage!wchar msg;
    decodeFirst(pcapHeader(147) ~ pcapRecord([1, 2], 1, 0), msg);
    assert(msg.text(PcapField.Protocol) == "link 147"w && msg.payloadText == "[2] 0102"w);
    decodeFirst(sectionHeader() ~ interfaceDescription(147) ~ enhancedPacket([1, 2], 1), msg);
    assert(msg.text(PcapField.Protocol) == "link 147"w && msg.payloadText == "[2] 0102"w);
}

@("PcapFormat: a record that is not a frame is not decoded")
unittest
{
    LogMessage!wchar msg;
    auto format = formatOf(pcapHeader());
    assert(!format.decode(msg, [1, 2, 3]));
}

@("withServices: the same capture, SOME/IP payloads decoded by the services; none for null")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;

    auto reader = new SomeipServicesReader;
    reader.read(someipFibex(serviceInterface("Climate", 0x1234, 1, methods(method("setTemperature", 1,
            input("zone", "/CommonDatatype_UINT8", 0) ~ input("degrees", "/CommonDatatype_INT8", 1)))),
            commonTypes("UINT8", "INT8")));
    const services = reader.finish();
    const data = pcapOf(udpFrame(someip(0x1234, 0x0001, 0x0010, 0x0001, 0x00, 0, [0x02, 0xFB])));
    assert(takesServices(formatOf(data)) && !takesServices(new PlainTextFormat()));
    assert(withServices(new PlainTextFormat(), services) is null);

    auto described = cast(PcapFormat) withServices(formatOf(data), services);
    assert(described !is null && described.services is services);
    size_t[1] offsets;
    described.scanRecords(data, 0, offsets[], true);
    LogMessage!wchar msg;
    assert(described.decode(msg, described.recordAt(data, offsets[0])));
    assert(msg.number(PcapField.Service) == 0x1234, "the columns as they were");
    assert(msg.payloadText == "Climate.setTemperature v1 client 0x0010 session 0x0001 {zone: 2, degrees: -5}"w);

    auto plain = cast(PcapFormat) withServices(described, null);
    assert(plain.services is null && plain.decode(msg, plain.recordAt(data, offsets[0])));
    assert(msg.payloadText == "v1 client 0x0010 session 0x0001 [2] 02FB"w);
}

@("withServices: the interfaces of the head kept")
unittest
{
    const data = sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(1) ~ enhancedPacket(udpFrame([1]), 5, 1);
    auto described = withServices(formatOf(data), null);
    size_t[1] offsets;
    described.scanRecords(data, 0, offsets[], true);
    LogMessage!wchar msg;
    assert(described.decode(msg, described.recordAt(data, offsets[0])));
    assert(msg.text(PcapField.Protocol) == "UDP"w, "interface 1 by its own link");
}
