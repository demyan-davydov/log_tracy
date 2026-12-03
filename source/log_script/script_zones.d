//! The zone of the clock of a log in a program: set.setTimeZone(minutes) gives the log of a set
//! the zone its times are written in (minutes east of UTC; null: as the log says), and
//! set.timeZone() reads it. The zone is of the log, not of the set: the host keeps it for the
//! next programs (ScriptHost.zoneGiven), and the log reads its times by it from then on
//! (LogSource.reclock); what was read before stays as it was (docs/stories/scripts.md, the
//! clocks of logs).
module log_script.script_zones;

import log_algebra.clock : LogClock;
import log_algebra.core_error : badArgument;
import log_script.script_api : guarded, JsRecords, plain, plainNull, ScriptRun;
import quickjs_ng;
import std.typecons : Nullable;

//! The zones a log may be given, minutes east of UTC: from UTC-12:00 to UTC+14:00
enum int westmostZone = -12 * 60, eastmostZone = 14 * 60;

package Value setTimeZoneMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import std.format : format;

    return guarded(context, "setTimeZone", (ref ScriptRun run) {
        enum op = "setTimeZone", usage = "logs(1).setTimeZone(120): its times are written at UTC+2;"
            ~ " setTimeZone(null): as the log says";
        if (args.length != 1)
            throw badArgument(op, "it takes the zone: minutes east of UTC, or null", usage);
        const minutes = zoneOf(args[0], op, usage);
        const id = self.set.value.reading.log.log;
        auto log = run.logs.of(id, op);
        if (!log.reading.clock.takesZone)
            throw badArgument(op, format!"log %s takes no zone: its time %s"(id.toInt, whyNoZone(log.reading.clock)),
                "a zone is given to a log of a date and a time with a year, of UTC or local");
        if (run.zoneGiven !is null)
            run.zoneGiven(id, minutes);
        log.reclock(minutes.isNull ? LogClock.init : LogClock.zoned(minutes.get));
        return plainNull(context, run, self.set.caveats);
    });
}

package Value timeZoneMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "timeZone", (ref ScriptRun run) {
        if (args.length)
            throw badArgument("timeZone", "it takes no arguments", "set.timeZone()");
        const zone = run.logs.of(self.set.value.reading.log.log, "timeZone").reading.clock.zoneMinutes;
        return zone.isNull ? plainNull(context, run, self.set.caveats) : plain(context, run, zone.get, self.set.caveats);
    });
}

// The zone a program gives: whole minutes east of UTC within the zones there are, or null
private Nullable!int zoneOf(ref Value v, string op, string usage)
{
    if (v.isNull)
        return Nullable!int.init;
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= westmostZone && number <= eastmostZone && number == cast(int) number)
            return Nullable!int(cast(int) number);
    }
    throw badArgument(op, "a zone is whole minutes east of UTC, from -720 to 840, or null", usage);
}

// Why a log of the clock `clock` takes no zone
private string whyNoZone(in LogClock clock)
{
    import log_core.log_message : TimeKind;

    final switch (clock.reading)
    {
    case TimeKind.LocalNoYear:
        return "has no year: whatever the zone, it is not on the time of other logs";
    case TimeKind.SinceBoot:
        return "is since boot: another axis, not a zone";
    case TimeKind.None:
    case TimeKind.Absolute:
    case TimeKind.Local:
        return "is none";
    }
}

version (unittest)
{
    import core.time : seconds;
    import domain.document_id : DocumentId;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.value : Moment;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import std.typecons : Nullable;

    // A zone the host was told of
    struct Given
    {
        DocumentId log;
        Nullable!int minutes;
    }

    // A run over the test logs whose host keeps the zones given in `given`
    ScriptOutcome runZoned(string code, ref Given[] given)
    {
        auto t = TestEvaluation(testStores());
        auto host = ScriptHost(t.evaluation, new ScriptStop(10.seconds));
        Given[]* kept = &given;
        host.zoneGiven = (DocumentId log, Nullable!int minutes) { *kept ~= Given(log, minutes); };
        return runScript(code, host);
    }
}

@("timeZone: 0 for a log of UTC; null for a local time no zone was given, one without a year, since boot")
unittest
{
    assert(numberOf(run(`return logs(2).timeZone();`)) == 0);
    assert(isNone(run(`return logs(4).timeZone();`)) && isNone(run(`return logs(1).timeZone();`)));
    assert(isNone(run(`return logs(3).timeZone();`)));
    assert(errorOf(run(`return logs(4).timeZone(1);`)).where == "timeZone");
}

@("setTimeZone: the log reads its times by the zone from then on, and the host keeps it")
unittest
{
    Given[] given;
    enum hour = 3600 * 1_000_000_000L;
    const local = scalarOf!Moment(run(`return logs(4).firstTimeUtc();`)).ns;
    const zoned = runZoned(`const r = logs(4).setTimeZone(120); if (r !== null) throw 1;`
        ~ ` return logs(4).firstTimeUtc();`, given);
    assert(scalarOf!Moment(zoned).ns == local - 2 * hour, "14:22 at UTC+2 is 12:22 UTC");
    assert(given == [Given(DocumentId(4), Nullable!int(120))]);
    given = null;
    assert(numberOf(runZoned(`logs(4).setTimeZone(120); return logs(4).timeZone();`, given)) == 120);
    assert(numberOf(runZoned(`logs(4).setTimeZone(-90); return isTimeComparable(4, 2) ? 1 : 0;`, given)) == 1,
        "a local time given a zone and UTC");
}

@("setTimeZone: null gives the log back the time it says: UTC, or a local time of no zone")
unittest
{
    Given[] given;
    assert(isNone(runZoned(`logs(4).setTimeZone(60); logs(4).setTimeZone(null); return logs(4).timeZone();`, given)));
    assert(given[$ - 1] == Given(DocumentId(4), Nullable!int.init));
    assert(numberOf(runZoned(`logs(2).setTimeZone(180); logs(2).setTimeZone(null); return logs(2).timeZone();`,
        given)) == 0);
}

@("setTimeZone: a log of UTC takes a zone too: its device wrote a local time")
unittest
{
    Given[] given;
    assert(numberOf(runZoned(`logs(2).setTimeZone(-60); return logs(2).timeZone();`, given)) == -60);
}

@("setTimeZone: of a log of the set, whatever its records; a set found before goes on by the clock of now")
unittest
{
    Given[] given;
    const code = `const a = logs(4).slice(0, 1); a.setTimeZone(60);`
        ~ ` return a.where(text(re("usb"))).count() + logs(4).timeZone();`;
    assert(numberOf(runZoned(code, given)) == 61);
    assert(given == [Given(DocumentId(4), Nullable!int(60))]);
}

@("isTimeComparable: of a set found before its log was given a zone, by the zone now")
unittest
{
    Given[] given;
    assert(numberOf(runZoned(`const a = logs(4); a.setTimeZone(120); return isTimeComparable(a, 2) ? 1 : 0;`,
        given)) == 1);
    assert(numberOf(runZoned(`logs(4).setTimeZone(120); const a = logs(4); a.setTimeZone(null);`
        ~ ` return isTimeComparable(a, 2) ? 1 : 0;`, given)) == 0, "a zone let go: not comparable any more");
}

@("setTimeZone: refused, the zone kept as it was, for a log without a year, since boot, and for a wrong zone")
unittest
{
    Given[] given;
    foreach (code; [`logs(1).setTimeZone(60);`, `logs(3).setTimeZone(60);`, `logs(4).setTimeZone(1.5);`,
            `logs(4).setTimeZone("+02:00");`, `logs(4).setTimeZone(841);`, `logs(4).setTimeZone(-721);`,
            `logs(4).setTimeZone();`, `logs(4).setTimeZone(60, 1);`])
    {
        const error = errorOf(runZoned(code ~ " return 1;", given));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "setTimeZone", code);
        assert(error.hint.length, code);
    }
    assert(given.length == 0, "the host told nothing");
    assert(numberOf(runZoned(`try { logs(4).setTimeZone(900); } catch (e) {} return logs(4).timeZone() === null ? 1 : 0;`,
        given)) == 1, "a wrong zone may be caught");
}

@("setTimeZone: a fault of the host keeping it ends the program past every catch")
unittest
{
    import log_algebra.core_error : logClosed;

    auto t = TestEvaluation(testStores());
    auto host = ScriptHost(t.evaluation, new ScriptStop(10.seconds));
    host.zoneGiven = (DocumentId log, Nullable!int minutes) { throw logClosed("setTimeZone", "gone", "open it"); };
    const error = errorOf(runScript(`try { logs(4).setTimeZone(60); } catch (e) {} return 1;`, host));
    assert(error.kind == ScriptErrorKind.logClosed && error.where == "setTimeZone");
}
