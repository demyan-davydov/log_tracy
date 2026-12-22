//! DetectedStreamFormat: what is told of the format (registry.DetectedFormat) by the live bytes of a stream, kept while
//! the head it is told by stays the same. A file is detected by its path (ui/detected_formats).
module domain.detected_stream_format;

import formats.registry : DetectedFormat, detectedFormatOf, detectionHeadSize;
import std.algorithm : min;

struct DetectedStreamFormat
{
    private size_t _head; // the bytes _told was detected by
    private size_t _start; // ...from this offset of the log
    private DetectedFormat _told;

    //! @param path - the address of the stream
    //! @param bytes - the live ones taken so far: they grow at their end, their start may go (the
    //! ring of a stream)
    //! @param start - the offset of bytes[0] in the log (ByteSource.State.head)
    //! @param detect - what detects (replaced by a test)
    //! @return what they tell; DetectedFormat.init before the first byte
    DetectedFormat of(string path, const(ubyte)[] bytes, size_t start,
        scope DetectedFormat delegate(string path, const(ubyte)[] bytes) detect = null)
    {
        const head = min(bytes.length, detectionHeadSize);
        if (head != _head || start != _start)
        {
            _head = head;
            _start = start;
            _told = detect is null ? detectedFormatOf(path, bytes) : detect(path, bytes);
        }
        return _told;
    }
}

@("DetectedStreamFormat.of: detected again only while the head grows, nothing with no byte")
unittest
{
    import std.conv : to;

    size_t runs;
    DetectedFormat detect(string path, const(ubyte)[] bytes)
    {
        return DetectedFormat((++runs).to!string);
    }

    DetectedStreamFormat format;
    auto bytes = new ubyte[detectionHeadSize + 10];
    assert(format.of("tcp://h:1", bytes[0 .. 0], 0, &detect).id == "" && runs == 0);
    assert(format.of("tcp://h:1", bytes[0 .. 5], 0, &detect).id == "1");
    assert(format.of("tcp://h:1", bytes[0 .. 5], 0, &detect).id == "1", "the same bytes");
    assert(format.of("tcp://h:1", bytes[0 .. detectionHeadSize], 0, &detect).id == "2", "more of them");
    assert(format.of("tcp://h:1", bytes, 0, &detect).id == "2", "past the head nothing changes");
}

@("DetectedStreamFormat.of: detected again once the start of the live bytes went, the head as long")
unittest
{
    import std.conv : to;

    size_t runs;
    DetectedFormat detect(string path, const(ubyte)[] bytes)
    {
        return DetectedFormat((++runs).to!string);
    }

    DetectedStreamFormat format;
    auto bytes = new ubyte[2 * detectionHeadSize];
    assert(format.of("tcp://h:1", bytes[0 .. $], 0, &detect).id == "1");
    assert(format.of("tcp://h:1", bytes[10 .. $], 10, &detect).id == "2", "other bytes in a head of the same length");
    assert(format.of("tcp://h:1", bytes[10 .. $], 10, &detect).id == "2");
}

@("DetectedStreamFormat.of: by default as detection of the registry")
unittest
{
    DetectedStreamFormat format;
    assert(format.of("tcp://h:1", cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n", 0).id == "logcat");
}
