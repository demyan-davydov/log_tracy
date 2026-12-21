//! The tool of the results of the investigations over their store (mcp/investigation_results;
//! docs/stories/investigation-result.md): set_investigation_result, and what the other tools say of a result
//! (resultLine, resultText and, as data, resultLineData, resultData). It checks the form of a result, not its truth, and asks little: an answer,
//! what was checked, findings there are, a finding for what is called proven. A rule more would teach the model to
//! write what passes: were doubts asked of a guess, "proven" would be the easier word. Every fault is told in one
//! refusal, and a list written as a text of JSON, or as its one item, is read as models write it.
module mcp.tools.result_tools;

import mcp.call_journal : InvestigationStep;
import mcp.findings : Findings;
import mcp.investigation_results : Conclusion, Confidence, Hypothesis, HypothesisStatus, InvestigationResult,
    InvestigationResults, Outcome, ResultContent;
import mcp.investigations : Investigations, investigationNameSchema, quoted;
import mcp.session : CallContext, Caller, Tool, ToolError, ToolResult;
import mcp.tool_texts : toolText;
import mcp.tools.script_answer : cutText;
import std.json : JSONValue;

//! The most characters of a result, all its texts together: one refused past them
enum size_t maxResultChars = 16_000;

// The most characters of an answer in the line of a result, of a wrong word in a refusal, and the ids a refusal names
private enum size_t lineAnswerChars = 300, saidChars = 40, missingListed = 10;

//! The schema of a result as list_investigations gives it (resultData), an object of JSON as text
enum string resultSchema = `{"type": "object", "description": "without name: outcome, answer (a long one cut), setAt and wentOn alone", "properties": {"question": {"type": "string"}, "outcome": {"type": "string"},
    "answer": {"type": "string"}, "setAt": {"type": "string"},
    "wentOn": {"type": "boolean", "description": "the investigation went on since (a program started, or it was made again): the result may be of the past"},
    "conclusions": {"type": "array", "items": {"type": "object"}}, "hypotheses": {"type": "array", "items": {"type": "object"}},
    "checked": {"type": "array", "items": {"type": "string"}}, "unchecked": {"type": "array", "items": {"type": "string"}},
    "removedFindings": {"type": "array", "items": {"type": "integer"}, "description": "ids of the findings it names that were removed since"}}}`;

//! @returns the tool set_investigation_result over `results`, for the investigations of `investigations`, naming the
//!   findings of `findings`
Tool setResultTool(Investigations investigations, Findings findings, InvestigationResults results)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "set_investigation_result", title: "Set the result of an investigation",
        description: toolText!"set_investigation_result",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": ` ~ investigationNameSchema("Name of the investigation") ~ `,
            "question": {"type": "string", "description": "The question it answers, if the user made it clearer since; else its goal"},
            "outcome": {"type": "string", "enum": ` ~ wordsJson!Outcome ~ `,
                "description": "suspected: only guesses; nothing_found: looked for and not there; not_enough_data: the logs can't tell"},
            "answer": {"type": "string", "description": "The answer in a sentence or two, in the language of your conversation with the user, as all the texts"},
            "conclusions": {"type": "array", "description": "None is fine", "items": {"type": "object", "properties": {
                "statement": {"type": "string"},
                "confidence": {"type": "string", "enum": ` ~ wordsJson!Confidence ~ `,
                    "description": "proven: the records show it, name the findings; likely: they fit it, something else could too; guess: little speaks for it"},
                "findings": {"type": "array", "items": {"type": "integer"}, "description": "Ids of the findings it rests on"},
                "against": {"type": "array", "items": {"type": "integer"}, "description": "Ids of the findings that speak against it"},
                "doubts": {"type": "string", "description": "What lets one doubt it, or would change it"}},
                "required": ["statement", "confidence"]}},
            "hypotheses": {"type": "array", "description": "Those you checked and did not take", "items": {"type": "object", "properties": {
                "statement": {"type": "string"},
                "status": {"type": "string", "enum": ` ~ wordsJson!HypothesisStatus ~ `},
                "why": {"type": "string"}}, "required": ["statement", "status", "why"]}},
            "checked": {"type": "array", "items": {"type": "string"},
                "description": "What you asked of the logs and what came out, each: \"errors of audiod, the whole log: background only\", not \"all checked\""},
            "unchecked": {"type": "array", "items": {"type": "string"}, "description": "What you did not check that could change the answer"}},
            "required": ["investigation", "outcome", "answer", "checked"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"investigation": {"type": "string"},
            "outcome": {"type": "string"}, "replaced": {"type": "boolean"},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["investigation", "outcome", "replaced"]}`),
        investigationArgument: "investigation", investigationStep: InvestigationStep.concludes,
        annotations: ToolAnnotations(false, false, true),
        run: (const JSONValue arguments, CallContext context) => setResult(investigations, findings, results,
            arguments, context.caller),
    };
    return tool;
}

// The answer of set_investigation_result
private ToolResult setResult(Investigations investigations, Findings findings, InvestigationResults results,
    const JSONValue arguments, Caller caller)
{
    import mcp.session : notedResult;
    import mcp.time_text : wallTimeText;
    import mcp.tools.arguments : Arguments;
    import std.datetime.systime : Clock;
    import std.format : format;

    // An argument it doesn't take is a fault with the rest of them (readContent), but of a call that names no investigation
    const name = Arguments(arguments, "investigation" in arguments.object ? arguments.object.keys : resultArguments)
        .text("investigation");
    const earlier = results.find(name);
    // Noted as its last call, a refused one too; that there is none and was none is told before the faults of the rest
    const called = investigations.noteResultCall(name, caller, earlier.isNull ? null : earlier.get.goal);
    auto content = readContent(arguments, findings.ids);
    if (content.question.length == 0)
        content.question = called.goal;
    const before = results.set(InvestigationResult(name, called.goal, content, caller.client, Clock.currTime));
    investigations.tellIfMadeSince(name, called.open);
    auto text = format!"Result of investigation %s set: %s"(quoted(name), cast(string) content.outcome);
    if (!before.isNull)
        text ~= format!", in the place of the one of %s"(wallTimeText(before.get.when));
    return notedResult(text, "", "", JSONValue(["investigation": JSONValue(name),
        "outcome": JSONValue(cast(string) content.outcome), "replaced": JSONValue(!before.isNull)]));
}

private immutable resultArguments = ["investigation", "question", "outcome", "answer", "conclusions", "hypotheses",
    "checked", "unchecked"];

// Reads what the model wrote of a result; the faults are gathered (attempt), for the model to mend them in one call.
// What is read with a fault is the .init of its type, good for nothing (of a word its first one: found, proven): the
// caller throws if there are faults
private struct ContentReader
{
    import mcp.tools.arguments : Arguments;

    const(uint)[] findingIds; // of the findings there are
    string[] faults;

    // Does `read`; a refusal of it is a fault, of `where` ("conclusions[0]: "; empty: of the call)
    void attempt(string where, scope void delegate() read)
    {
        try
            read();
        catch (ToolError e)
            faults ~= where ~ e.msg;
    }

    // The arguments `json` ({} if it is no object), those it doesn't take a fault
    Arguments open(string where, const JSONValue json, const(string)[] known)
    {
        import std.array : array;
        import std.json : JSONType;

        if (json.type != JSONType.object)
        {
            faults ~= where ~ "must be an object";
            return Arguments(JSONValue((JSONValue[string]).init), null);
        }
        attempt(where, { cast(void) Arguments(json, known); });
        return Arguments(json, json.object.keys);
    }

    string text(string where, ref const Arguments args, string name)
    {
        import std.string : strip;

        string found;
        attempt(where, {
            found = args.text(name);
            if (found.strip.length == 0)
                throw new ToolError(`argument "` ~ name ~ `" is empty`);
        });
        return found;
    }

    // Empty if it wasn't given or is of spaces
    string optionalText(string where, ref const Arguments args, string name)
    {
        import std.string : strip;

        string found;
        attempt(where, { found = args.text(name, null); });
        return found.strip.length ? found : null;
    }

    Words word(Words)(string where, ref const Arguments args, string name)
    {
        import std.traits : EnumMembers;

        Words found;
        attempt(where, {
            const said = args.text(name);
            foreach (member; EnumMembers!Words)
                if (said == cast(string) member)
                {
                    found = member;
                    return;
                }
            throw new ToolError(`argument "` ~ name ~ `" must be one of ` ~ wordsJson!Words ~ `, not ` ~ quoted(cutText(said, saidChars)));
        });
        return found;
    }

    // The findings the list `name` of `json` names, each once; those there are not are one fault
    uint[] ids(string where, const JSONValue json, string name)
    {
        import std.algorithm.searching : canFind;
        import std.format : format;
        import std.range : take;

        uint[] found, missing;
        attempt(where, {
            foreach (item; listOf(json, name))
            {
                const id = cast(uint) Arguments.integerOf(name, item, 0, uint.max);
                auto into = findingIds.canFind(id) ? &found : &missing;
                if (!(*into).canFind(id))
                    *into ~= id;
            }
            if (missing.length)
                throw new ToolError(format!`argument "%s": no finding %(%s, %)%s (list_findings)`(name,
                    missing.take(missingListed), missing.length > missingListed ? ", …" : ""));
        });
        return found;
    }

    string[] texts(string where, const JSONValue json, string name)
    {
        import std.json : JSONType;
        import std.string : strip;

        string[] found;
        foreach (item; listOf(json, name))
            if (item.type != JSONType.string)
            {
                faults ~= where ~ `argument "` ~ name ~ `" must be an array of strings`;
                break;
            }
            else if (item.str.strip.length)
                found ~= item.str;
        return found;
    }
}

// The items of the list `name` of `json`; none if it isn't there. As models write it: the array as a text of JSON is
// read, one item without its array is the list of it, an empty text is none
private const(JSONValue)[] listOf(const JSONValue json, string name)
{
    import std.json : JSONType;
    import std.string : strip;

    const value = json.type == JSONType.object ? name in json.object : null;
    if (value is null || value.type == JSONType.null_)
        return null;
    if (value.type == JSONType.array)
        return value.array;
    if (value.type == JSONType.string)
    {
        if (value.str.strip.length == 0)
            return null;
        const read = jsonOfText(value.str);
        if (read.type == JSONType.array)
            return read.array;
    }
    return [*value];
}

// The items of the list `name` of `json` (listOf) that are to be objects: one as a text of JSON is read
private const(JSONValue)[] objectsOf(const JSONValue json, string name)
{
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.json : JSONType;

    static const(JSONValue) read(const JSONValue item)
    {
        const found = item.type == JSONType.string ? jsonOfText(item.str) : JSONValue(null);
        return found.type == JSONType.object ? found : item;
    }

    return listOf(json, name).map!read.array;
}

// The array or object of JSON that is the whole of `text`, a comma after it aside; null if it is another text, one that
// only begins with it too: "[1200, 1300): quiet", "[1200, 1300] is quiet"
private JSONValue jsonOfText(string text)
{
    import std.algorithm.searching : startsWith;
    import std.conv : ConvException;
    import std.json : JSONException, parseJSON;
    import std.string : chomp, strip;

    const whole = text.strip.chomp(",");
    if (!whole.startsWith("[") && !whole.startsWith("{"))
        return JSONValue(null);
    try
    {
        // With an item of its own after it: what follows the value then is a fault or in the place of that item,
        // while parseJSON alone drops it
        enum end = "end of the text of set_investigation_result";
        auto parsed = parseJSON("[" ~ whole ~ `,"` ~ end ~ `"]`).array;
        if (parsed.length == 2 && parsed[1] == JSONValue(end))
            return parsed[0];
    }
    catch (JSONException)
    {
    }
    catch (ConvException) // a number no JSON of Phobos takes
    {
    }
    return JSONValue(null);
}

// What the model wrote of a result, `findingIds` the ids of the findings there are; its question empty if none was given
// Throws ToolError of every fault of it
private ResultContent readContent(const JSONValue arguments, const(uint)[] findingIds)
{
    import std.array : join;
    import std.format : format;

    auto reader = ContentReader(findingIds);
    const args = reader.open("", arguments, resultArguments);
    ResultContent content;
    content.question = reader.optionalText("", args, "question");
    content.outcome = reader.word!Outcome("", args, "outcome");
    content.answer = reader.text("", args, "answer");
    foreach (i, item; objectsOf(arguments, "conclusions"))
    {
        const where = format!"conclusions[%s]: "(i);
        const of = reader.open(where, item, ["statement", "confidence", "findings", "against", "doubts"]);
        const faults = reader.faults.length;
        auto c = Conclusion(reader.text(where, of, "statement"), reader.word!Confidence(where, of, "confidence"),
            reader.ids(where, item, "findings"), reader.ids(where, item, "against"),
            reader.optionalText(where, of, "doubts"));
        // Only of one read without faults: a wrong word reads as proven, a missing finding is told already
        if (c.confidence == Confidence.proven && c.findings.length == 0 && reader.faults.length == faults)
            reader.faults ~= where ~ `"proven" needs a finding that shows it in "findings": note its records with add_finding, or say likely`;
        content.conclusions ~= c;
    }
    foreach (i, item; objectsOf(arguments, "hypotheses"))
    {
        const where = format!"hypotheses[%s]: "(i);
        const of = reader.open(where, item, ["statement", "status", "why"]);
        content.hypotheses ~= Hypothesis(reader.text(where, of, "statement"),
            reader.word!HypothesisStatus(where, of, "status"), reader.text(where, of, "why"));
    }
    content.checked = reader.texts("", arguments, "checked");
    if (content.checked.length == 0)
        reader.faults ~= `argument "checked" is empty: say what you asked of the logs and what came out`;
    content.unchecked = reader.texts("", arguments, "unchecked");
    const characters = charactersOf(content);
    if (characters > maxResultChars)
        reader.faults ~= format!"the result has %s characters: at most %s, the details are in the findings"(characters,
            maxResultChars);
    if (reader.faults.length)
        throw new ToolError(reader.faults.join("\n"));
    return content;
}

// The characters of all the texts of `content`
private size_t charactersOf(in ResultContent content)
{
    import std.algorithm.iteration : map, sum;
    import std.range.primitives : walkLength;
    import std.utf : byDchar;

    static size_t of(string text) => text.byDchar.walkLength; // an invalid sequence counts as one, never throws
    return of(content.question) + of(content.answer) + content.checked.map!of.sum + content.unchecked.map!of.sum
        + content.conclusions.map!(c => of(c.statement) + of(c.doubts)).sum
        + content.hypotheses.map!(h => of(h.statement) + of(h.why)).sum;
}

// The words of the enum `Words` as an array of JSON
private enum string wordsJson(Words) = () {
    import std.traits : EnumMembers;

    string all;
    foreach (member; EnumMembers!Words)
        all ~= (all.length ? `, "` : `"`) ~ cast(string) member ~ `"`;
    return "[" ~ all ~ "]";
}();

//! @returns the result `result` in a line: its outcome, when it was set, the answer, a long one cut
string resultLine(in InvestigationResult result)
{
    return headText(result, cutText(result.content.answer, lineAnswerChars));
}

private string headText(in InvestigationResult result, string answer)
{
    import mcp.time_text : wallTimeText;
    import std.format : format;

    return format!"%s (set %s%s): %s"(cast(string) result.content.outcome, wallTimeText(result.when),
        result.wentOn ? "; the investigation went on or was made again since, it may be of the past" : "", answer);
}

//! @returns the whole of `result`: its line with the whole answer, then lines each after a "\n"
//! @param findingIds - of the findings there are: another one it names is said removed
string resultText(in InvestigationResult result, in uint[] findingIds)
{
    import std.algorithm.iteration : map;
    import std.algorithm.searching : canFind;
    import std.format : format;

    string idsText(in uint[] ids) => format!"%-(%s, %)"(ids.map!(id => format!"%s%s"(id, findingIds.canFind(id) ? ""
        : " (removed)")));

    const content = &result.content;
    auto text = headText(result, content.answer) ~ "\n    question: " ~ content.question;
    foreach (ref c; content.conclusions)
    {
        text ~= format!"\n    %s: %s"(cast(string) c.confidence, c.statement);
        if (c.findings.length)
            text ~= "; findings " ~ idsText(c.findings);
        if (c.against.length)
            text ~= "; against it " ~ idsText(c.against);
        if (c.doubts.length)
            text ~= "; doubts: " ~ c.doubts;
    }
    foreach (ref h; content.hypotheses)
        text ~= format!"\n    %s: %s; %s"(cast(string) h.status, h.statement, h.why);
    foreach (line; content.checked)
        text ~= "\n    checked: " ~ line;
    foreach (line; content.unchecked)
        text ~= "\n    not checked: " ~ line;
    return text;
}

//! @returns the line of `result` as data (resultSchema): what resultLine says, a long answer cut
JSONValue resultLineData(in InvestigationResult result)
{
    return headData(result, cutText(result.content.answer, lineAnswerChars));
}

private JSONValue headData(in InvestigationResult result, string answer)
{
    import mcp.time_text : wallTimeText;

    return JSONValue(["outcome": JSONValue(cast(string) result.content.outcome), "answer": JSONValue(answer),
        "setAt": JSONValue(wallTimeText(result.when)), "wentOn": JSONValue(result.wentOn)]);
}

//! @returns the whole of `result` as data (resultSchema)
//! @param findingIds - of the findings there are: the others it names are its removedFindings
JSONValue resultData(in InvestigationResult result, in uint[] findingIds)
{
    import std.algorithm.iteration : filter, map, uniq;
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;
    import std.array : array;

    static JSONValue texts(in string[] items) => JSONValue(items.map!(i => JSONValue(i)).array);
    static JSONValue ids(in uint[] items) => JSONValue(items.map!(i => JSONValue(cast(long) i)).array);

    const content = &result.content;
    auto data = headData(result, content.answer);
    JSONValue[] conclusions, hypotheses;
    uint[] named;
    foreach (ref c; content.conclusions)
    {
        JSONValue one = ["statement": JSONValue(c.statement), "confidence": JSONValue(cast(string) c.confidence),
            "findings": ids(c.findings), "against": ids(c.against)];
        if (c.doubts.length)
            one["doubts"] = c.doubts;
        conclusions ~= one;
        named ~= c.findings ~ c.against;
    }
    foreach (ref h; content.hypotheses)
        hypotheses ~= JSONValue(["statement": JSONValue(h.statement), "status": JSONValue(cast(string) h.status),
            "why": JSONValue(h.why)]);
    data["question"] = content.question;
    data["conclusions"] = JSONValue(conclusions);
    data["hypotheses"] = JSONValue(hypotheses);
    data["checked"] = texts(content.checked);
    data["unchecked"] = texts(content.unchecked);
    data["removedFindings"] = ids(named.sort.uniq.filter!(id => !findingIds.canFind(id)).array);
    return data;
}

version (unittest)
{
    import mcp.findings : FindingLog;
    import mcp.session : ClientInfo;
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    private struct Fixture
    {
        Findings findings;
        Investigations investigations;
        InvestigationResults results;
        Tool tool;

        // An investigation "boot" and the findings 1 and 2
        static Fixture make()
        {
            import mcp.investigation_fields : InvestigationFields;
            import std.datetime.systime : SysTime;
            import utils.interval_set : Interval;

            Fixture x;
            x.findings = new Findings;
            x.investigations = new Investigations(new InvestigationFields, null);
            x.results = new InvestigationResults;
            x.tool = setResultTool(x.investigations, x.findings, x.results);
            x.investigations.create("boot", "why the ECU restarts", Caller.init);
            immutable(Interval)[] one = [Interval(5, 5)];
            foreach (comment; ["the crash", "the watchdog"])
                x.findings.add(FindingLog(3, 1), one, comment, "boot", ClientInfo.init, SysTime.init);
            return x;
        }

        ToolResult set(string arguments, Caller caller = Caller.init)
        {
            return tool.run(parseJSON(arguments), CallContext.from(caller));
        }
    }

    private enum least = `{"investigation": "boot", "outcome": "nothing_found", "answer": "No restart in the log",
        "checked": ["the errors of the ECU: background only"]}`;
}

@("set_investigation_result: the whole of it kept, the goal its question unless one is given")
unittest
{
    auto x = Fixture.make();
    const made = x.set(`{"investigation": "boot", "outcome": "found", "answer": "The watchdog restarts it",
        "conclusions": [{"statement": "audiod hangs, the watchdog fires", "confidence": "likely", "findings": [1],
            "against": [2], "doubts": "one restart has no hang before it"}],
        "hypotheses": [{"statement": "the power drops", "status": "rejected", "why": "the voltage is steady"}],
        "checked": ["the restarts: 3"], "unchecked": ["the log of the day before"]}`, Caller(ClientInfo("codex", "1")));
    assert(!made.isError && made.structured["outcome"].str == "found" && !made.structured["replaced"].boolean
        && made.text.canFind(`"boot"`), made.text);
    const kept = x.results.find("boot").get;
    assert(kept.content.question == "why the ECU restarts" && kept.client.name == "codex" && !kept.wentOn);
    const c = kept.content.conclusions[0];
    assert(c.confidence == Confidence.likely && c.findings == [1] && c.against == [2] && c.doubts.length);
    assert(kept.content.hypotheses[0].status == HypothesisStatus.rejected && kept.content.checked.length == 1
        && kept.content.unchecked.length == 1);

    const again = x.set(`{"investigation": "boot", "question": "why it restarts after the update", "outcome": "nothing_found",
        "answer": "No", "checked": ["all"]}`);
    assert(again.structured["replaced"].boolean && again.text.canFind("in the place of"), again.text);
    assert(x.results.find("boot").get.content.question == "why it restarts after the update"
        && x.results.find("boot").get.content.conclusions.length == 0, "the whole of the earlier one replaced");
}

@("set_investigation_result: nothing found with a conclusion, and a guess without doubts, are taken")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "nothing_found", "answer": "The error is gone", "checked": ["the errors"],
        "conclusions": [{"statement": "the fix works", "confidence": "guess"}]}`);
    assert(x.results.find("boot").get.content.outcome == Outcome.nothingFound);
}

@("set_investigation_result: every fault in one refusal, nothing kept")
unittest
{
    auto x = Fixture.make();
    const why = errorOf({ x.set(`{"investigation": "boot", "outcome": "fixed", "answer": " ", "checked": [],
        "conclusions": [{"statement": "s", "confidence": "proven"},
            {"statement": "s", "confidence": "sure", "findings": [2, 7], "sure": 1}],
        "hypotheses": [{"statement": "h", "status": "undecided"}]}`); });
    foreach (part; [`"outcome"`, "nothing_found", `"answer"`, `"checked"`, "conclusions[0]", "proven", "conclusions[1]",
            `"confidence"`, "no finding 7", `"sure"`, "hypotheses[0]", `"why"`])
        assert(why.canFind(part), part ~ " in: " ~ why);
    assert(!why.canFind("no finding 2") && x.results.list.length == 0, why);
}

@("set_investigation_result: a list as a text of JSON, or its one item alone, is read")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": "the errors: none",
        "conclusions": "[{\"statement\": \"s\", \"confidence\": \"proven\", \"findings\": 1}]"}`);
    const content = x.results.find("boot").get.content;
    assert(content.checked == ["the errors: none"] && content.conclusions[0].findings == [1]);
}

@("set_investigation_result: too long is refused, the most said")
unittest
{
    import std.array : replicate;

    auto x = Fixture.make();
    const why = errorOf({ x.set(`{"investigation": "boot", "outcome": "found", "checked": ["c"], "answer": "`
        ~ "ä".replicate(maxResultChars + 1) ~ `"}`); });
    assert(why.canFind("characters"), why);
}

@("set_investigation_result: of an investigation closed too, its goal the question; of none there never was is an error")
unittest
{
    import mcp.investigations : ClosedBy;

    foreach (by; [ClosedBy.model, ClosedBy.user])
    {
        auto x = Fixture.make();
        x.investigations.close("boot", by);
        x.set(least);
        assert(x.results.find("boot").get.content.question == "why the ECU restarts");
    }
    auto x = Fixture.make();
    assert(errorOf({ x.set(`{"investigation": "net", "outcome": "found", "answer": "a", "checked": ["c"]}`); })
        .canFind(`no investigation "net"`));
}

@("set_investigation_result: a result left by an investigation no longer remembered can be replaced, its goal kept")
unittest
{
    import mcp.investigation_fields : InvestigationFields;

    auto x = Fixture.make();
    x.set(least);
    // The server restarted: other investigations, the results of the owner
    x.investigations = new Investigations(new InvestigationFields, null);
    x.tool = setResultTool(x.investigations, x.findings, x.results);
    const again = x.set(least);
    assert(again.structured["replaced"].boolean && x.results.find("boot").get.content.question == "why the ECU restarts");
}

@("set_investigation_result: the goal kept is of the investigation made last under the name, not of the one the result was of")
unittest
{
    import mcp.investigation_fields : InvestigationFields;

    auto x = Fixture.make();
    x.investigations.onWork = &x.results.markWentOn;
    x.set(least);
    x.investigations.close("boot");
    x.investigations.create("boot", "why audiod is late", Caller.init);
    const old = x.results.find("boot").get;
    assert(old.wentOn && old.goal == "why audiod is late" && old.content.question == "why the ECU restarts", "it answers the old one");
    x.investigations = new Investigations(new InvestigationFields, null); // the server restarted
    x.tool = setResultTool(x.investigations, x.findings, x.results);
    x.set(least);
    assert(x.results.find("boot").get.content.question == "why audiod is late");
}

@("set_investigation_result: conclusions that are no objects, texts and ids of another type are said, a text that begins with [ is read")
unittest
{
    auto x = Fixture.make();
    const why = errorOf({ x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": ["c", 5],
        "conclusions": ["the watchdog", {"statement": "s", "confidence": "likely", "findings": ["first"]}]}`); });
    foreach (part; ["conclusions[0]: must be an object", "conclusions[1]: ", `"findings"`, `"checked" must be an array of strings`])
        assert(why.canFind(part), part ~ " in: " ~ why);
    x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": "[1200, 1300): quiet"}`);
    assert(x.results.find("boot").get.content.checked == ["[1200, 1300): quiet"]);
    // A text whose beginning is an array of JSON whole
    foreach (said; [`[1200, 1300] audiod is quiet`, `[\"errors\"] of audiod: 5`, `[] nothing in the set`, `[99999999999999999999] x`])
    {
        x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": "` ~ said ~ `", "unchecked": "` ~ said ~ `"}`);
        const content = x.results.find("boot").get.content;
        assert(content.checked == [parseJSON(`"` ~ said ~ `"`).str] && content.unchecked == content.checked, said);
    }
}

@("set_investigation_result: a list as a text of JSON with a comma after its last item is read as the list")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": "[\"c\", \"d\",]",
        "conclusions": "[{\"statement\": \"s\", \"confidence\": \"guess\"}, ]", "unchecked": "[\"e\"]] of it"}`);
    const content = x.results.find("boot").get.content;
    assert(content.checked == ["c", "d"] && content.conclusions.length == 1 && content.unchecked == [`["e"]] of it`]);
}

@("set_investigation_result: a text that goes on after an array as a list would is kept whole")
unittest
{
    auto x = Fixture.make();
    foreach (said; [`["c"], 7] tail of it`, `["c"],0] tail`, `[1200, 1300], 1400] quiet`])
    {
        auto arguments = parseJSON(least);
        arguments["checked"] = said;
        x.set(arguments.toString);
        assert(x.results.find("boot").get.content.checked == [said], said);
    }
}

@("set_investigation_result: a conclusion as a text of JSON is read, alone or in the list; a comma after a list is nothing")
unittest
{
    auto x = Fixture.make();
    enum one = `{\"statement\": \"s\", \"confidence\": \"proven\", \"findings\": [1]}`;
    foreach (said; [`"` ~ one ~ `"`, `["` ~ one ~ `"]`, `"` ~ one ~ `,"`])
    {
        x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "conclusions": ` ~ said ~ `,
            "hypotheses": "{\"statement\": \"h\", \"status\": \"rejected\", \"why\": \"w\"}",
            "checked": "[\"c\"], ", "unchecked": "{\"code\": 5} of audiod"}`);
        const content = x.results.find("boot").get.content;
        assert(content.conclusions.length == 1 && content.conclusions[0].findings == [1], said);
        assert(content.hypotheses[0].why == "w" && content.checked == ["c"] && content.unchecked == [`{"code": 5} of audiod`]);
    }
    assert(errorOf({ x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": ["c"],
        "conclusions": "{\"statement\": \"s\"} and more"}`); }).canFind("conclusions[0]: must be an object"));
}

@("set_investigation_result: of an investigation made anew while it was being set, the result is said to be of before")
unittest
{
    auto x = Fixture.make();
    x.investigations.close("boot");
    // Made between the look at the closed one and the end of the call, its creation told before the result was there
    x.results.onChanged = () nothrow {
        x.results.onChanged = null;
        try
            x.investigations.create("boot", "why audiod is late", Caller.init);
        catch (Exception e)
            assert(false, e.msg);
        x.investigations.onWork = &x.results.markWentOn;
    };
    x.set(least);
    const kept = x.results.find("boot").get;
    assert(kept.wentOn && kept.goal == "why audiod is late" && kept.content.question == "why the ECU restarts");
}

@("set_investigation_result: a list given as an empty text is none; of what was checked there must be some")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "nothing_found", "answer": "a", "checked": ["c"], "unchecked": " ",
        "conclusions": "", "hypotheses": ""}`);
    const content = x.results.find("boot").get.content;
    assert(content.conclusions.length == 0 && content.hypotheses.length == 0 && content.unchecked.length == 0);
    assert(errorOf({ x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": ""}`); })
        .canFind(`"checked"`));
}

@("set_investigation_result: an argument it doesn't take is told with the other faults")
unittest
{
    auto x = Fixture.make();
    const why = errorOf({ x.set(`{"investigation": "boot", "outcome": "bad", "answer": "", "checked": [], "extra": 1}`); });
    foreach (part; [`"extra"`, `"outcome"`, `"answer"`, `"checked"`])
        assert(why.canFind(part), part ~ " in: " ~ why);
    assert(errorOf({ x.set(`{"name": "boot"}`); }).canFind(`unknown argument "name"`), "no investigation: what it takes");
}

@("set_investigation_result: a question or doubts of spaces are none")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "question": "  ", "outcome": "found", "answer": "a", "checked": ["c"],
        "conclusions": [{"statement": "s", "confidence": "guess", "doubts": " "}]}`);
    const content = x.results.find("boot").get.content;
    assert(content.question == "why the ECU restarts" && content.conclusions[0].doubts.length == 0);
}

@("set_investigation_result: an id written 1.0 is read, one given twice kept once; ids missing are one fault, a long word cut")
unittest
{
    import std.algorithm.searching : count;
    import std.array : replicate;

    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "found", "answer": "a", "checked": ["c"],
        "conclusions": [{"statement": "s", "confidence": "proven", "findings": [1.0, 1, 2]}]}`);
    assert(x.results.find("boot").get.content.conclusions[0].findings == [1, 2]);
    const why = errorOf({ x.set(`{"investigation": "boot", "outcome": "` ~ "x".replicate(5000) ~ `", "answer": "a",
        "checked": ["c"], "conclusions": [{"statement": "s", "confidence": "likely", "findings": [7, 8, 9]}]}`); });
    assert(why.canFind("7, 8, 9") && why.count("no finding") == 1 && why.length < 1000, why);
}

@("set_investigation_result: a call of its investigation, by its client")
unittest
{
    auto x = Fixture.make();
    const caller = Caller(ClientInfo("codex", "1"), 7);
    x.set(least, caller);
    assert(x.investigations.list[0].lastCaller == caller && x.tool.investigationArgument == "investigation");
    assert(x.tool.investigationStep == InvestigationStep.concludes, "for the journal: taken after the close too");
}

@("resultLine, resultLineData: a long answer cut; resultText and resultData give it whole")
unittest
{
    import std.array : replicate;

    const long_ = "ä".replicate(5000);
    const result = InvestigationResult("boot", "a goal", ResultContent("q", Outcome.found, long_));
    assert(resultLine(result).length < 2000 && resultLineData(result)["answer"].str.length < 2000);
    assert(resultText(result, null).canFind(long_) && resultData(result, null)["answer"].str == long_);
}

@("resultText: each part a line, the parts not there left out, a finding removed said so; resultLine its outcome and answer")
unittest
{
    auto x = Fixture.make();
    x.set(`{"investigation": "boot", "outcome": "found", "answer": "The watchdog", "checked": ["the restarts: 3"],
        "conclusions": [{"statement": "audiod hangs", "confidence": "likely", "findings": [1, 2], "doubts": "one log"}]}`);
    const kept = x.results.find("boot").get;
    const text = resultText(kept, [1]);
    foreach (part; ["why the ECU restarts", "found", "The watchdog", "likely: audiod hangs", "findings 1, 2 (removed)",
            "doubts: one log", "checked: the restarts: 3"])
        assert(text.canFind(part), part ~ " in: " ~ text);
    assert(!text.canFind("not checked") && !text.canFind("against"), text);
    assert(resultLine(kept).canFind("found") && resultLine(kept).canFind("The watchdog"));
}

@("resultData: the whole of a result, the findings removed named; resultLineData its line alone")
unittest
{
    const kept = InvestigationResult("boot", "a goal", ResultContent("q", Outcome.found, "The watchdog",
        [Conclusion("audiod hangs", Confidence.likely, [1, 2])]));
    const whole = resultData(kept, [1]), brief = resultLineData(kept);
    assert(whole["conclusions"][0]["findings"].array.length == 2 && whole["removedFindings"][0].integer == 2);
    assert("conclusions" !in brief.object && brief["answer"].str == "The watchdog" && !brief["wentOn"].boolean);
}
