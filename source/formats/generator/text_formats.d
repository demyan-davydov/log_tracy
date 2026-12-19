//! The lines of text formats with fields, as their programs write them: syslog of rsyslog (ISO time with a zone)
//! and Android logcat (threadtime with a year). A line each, ended by "\n", from what a record holds; for makers of
//! test logs that simulate a system (the content is theirs). Not in the program: only in unittests and with
//! -d-version=LogGenerator.
module formats.generator.text_formats;

version (unittest)
    version = LogGeneratorCode;
else version (LogGenerator)
    version = LogGeneratorCode;

version (LogGeneratorCode):

import log_core.log_level : LogLevel;

//! @returns a line of syslog as rsyslog writes it: "2026-11-20T09:00:01.245123+01:00 host app[712]: text"
//! @param timeUs - microseconds since the epoch, UTC
//! @param zoneMinutes - the zone the time is written in, minutes east of UTC
//! @param pid - 0: none, "app: text"
string syslogLine(long timeUs, int zoneMinutes, string host, string app, uint pid, const(char)[] text)
{
    import std.format : format;

    const t = Civil(timeUs + zoneMinutes * 60_000_000L);
    const zone = zoneMinutes < 0 ? -zoneMinutes : zoneMinutes;
    const process = pid == 0 ? app : format!"%s[%s]"(app, pid);
    return format!"%04d-%02d-%02dT%02d:%02d:%02d.%06d%s%02d:%02d %s %s: %s\n"(t.year, t.month, t.day, t.hour, t.minute,
        t.second, t.micros, zoneMinutes < 0 ? "-" : "+", zone / 60, zone % 60, host, process, text);
}

//! @returns a line of logcat threadtime with a year (`adb logcat -v year`):
//! "2026-11-20 08:00:01.253  1234  1250 I NetworkMgr: text", the local time of `zoneMinutes`
string logcatLine(long timeUs, int zoneMinutes, uint pid, uint tid, LogLevel level, string tag, const(char)[] text)
{
    import std.format : format;

    const t = Civil(timeUs + zoneMinutes * 60_000_000L);
    return format!"%04d-%02d-%02d %02d:%02d:%02d.%03d %5d %5d %s %s: %s\n"(t.year, t.month, t.day, t.hour, t.minute,
        t.second, t.micros / 1000, pid, tid, letterOf(level), tag, text);
}

//! The letter of a level in logcat; None is written as Info
private char letterOf(LogLevel level) pure nothrow @nogc @safe
{
    final switch (level)
    {
    case LogLevel.Fatal:
        return 'F';
    case LogLevel.Error:
        return 'E';
    case LogLevel.Warn:
        return 'W';
    case LogLevel.None:
    case LogLevel.Info:
        return 'I';
    case LogLevel.Debug:
        return 'D';
    case LogLevel.Verbose:
        return 'V';
    }
}

//! A time of microseconds since the epoch as the date and the time of the day (the proleptic Gregorian calendar)
private struct Civil
{
    int year;
    uint month, day, hour, minute, second, micros;

    this(long us) pure nothrow @nogc @safe
    {
        enum long dayUs = 86_400_000_000L;
        long days = us / dayUs;
        long rest = us % dayUs;
        if (rest < 0)
        {
            rest += dayUs;
            --days;
        }
        // Days from 1970-01-01 to a date (Howard Hinnant's civil_from_days)
        const z = days + 719_468;
        const era = (z >= 0 ? z : z - 146_096) / 146_097;
        const doe = z - era * 146_097;
        const yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        const mp = (5 * doy + 2) / 153;
        day = cast(uint)(doy - (153 * mp + 2) / 5 + 1);
        month = cast(uint)(mp < 10 ? mp + 3 : mp - 9);
        year = cast(int)(yoe + era * 400 + (month <= 2 ? 1 : 0));
        micros = cast(uint)(rest % 1_000_000);
        const seconds = rest / 1_000_000;
        second = cast(uint)(seconds % 60);
        minute = cast(uint)(seconds / 60 % 60);
        hour = cast(uint)(seconds / 3600);
    }
}

version (unittest)
{
    import formats.registry : detectFormat;
    import log_core.log_format : FormatChoice;
    import log_core.log_message : LogMessage, TimeKind;

    // 2026-11-20T08:00:01.245123Z
    private enum long sampleUs = 1_795_161_601_245_123;

    private LogMessage!wchar decoded(string log, out string formatId)
    {
        FormatChoice choice;
        auto data = cast(const(ubyte)[]) log;
        auto format = detectFormat("a.log", data, choice);
        formatId = choice.id;
        size_t[4] offsets;
        const r = format.scanRecords(data, 0, offsets[], true);
        assert(r.count >= 1, log);
        LogMessage!wchar msg;
        assert(format.decode(msg, format.recordAt(data, offsets[0])), log);
        return msg;
    }
}

@("syslogLine: rsyslog's ISO line, read back by the syslog format with its time, host, app and pid")
unittest
{
    import formats.syslog.syslog : SyslogField;

    const line = syslogLine(sampleUs, 60, "gateway", "NetworkManager", 712, "connected to 10.0.0.12");
    assert(line == "2026-11-20T09:00:01.245123+01:00 gateway NetworkManager[712]: connected to 10.0.0.12\n", line);
    assert(syslogLine(sampleUs, -300, "h", "cron", 0, "x") == "2026-11-20T03:00:01.245123-05:00 h cron: x\n");
    string id;
    auto msg = decoded(line ~ line ~ line, id);
    assert(id == "syslog", id);
    assert(msg.timeKind == TimeKind.Absolute && msg.timeNs == sampleUs * 1000);
    assert(msg.text(SyslogField.Host) == "gateway"w && msg.text(SyslogField.App) == "NetworkManager"w);
    assert(msg.number(SyslogField.Pid) == 712);
    assert(msg.payloadText == "connected to 10.0.0.12"w);
}

@("logcatLine: threadtime with a year, read back by the logcat format with its local time, ids, level and tag")
unittest
{
    import formats.logcat : LogcatField;
    import log_core.text.text_parsing : toEpochNs;

    const line = logcatLine(sampleUs, 120, 1234, 1250, LogLevel.Warn, "AudioFlinger", "underrun on track 3");
    assert(line == "2026-11-20 10:00:01.245  1234  1250 W AudioFlinger: underrun on track 3\n", line);
    assert(logcatLine(sampleUs, 0, 7, 70123, LogLevel.Verbose, "T", "")[24 .. $] == "    7 70123 V T: \n");
    string id;
    auto msg = decoded(line ~ line ~ line, id);
    assert(id == "logcat", id);
    assert(msg.timeKind == TimeKind.Local);
    assert(msg.timeNs == toEpochNs(2026, 11, 20, ((10 * 60 + 0) * 60 + 1) * 1_000_000_000L + 245_000_000));
    assert(msg.number(LogcatField.Pid) == 1234 && msg.number(LogcatField.Tid) == 1250);
    assert(msg.level == LogLevel.Warn && msg.text(LogcatField.Tag) == "AudioFlinger"w);
    assert(msg.payloadText == "underrun on track 3"w);
}

@("logcatLine: every level its letter")
unittest
{
    static immutable LogLevel[] levels = [LogLevel.Fatal, LogLevel.Error, LogLevel.Warn, LogLevel.Info,
        LogLevel.Debug, LogLevel.Verbose];
    foreach (i, level; levels)
        assert(logcatLine(sampleUs, 0, 1, 1, level, "T", "x")[36] == "FEWIDV"[i], "FEWIDV"[i .. i + 1]);
}
