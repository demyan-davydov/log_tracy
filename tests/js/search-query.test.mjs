// The search query of chips and its text form, see resources/search-query.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { queryPrefix, makeChip, formatQuery, parseQuery, pastedText, pasteLimit } from "../../resources/search-query.js";

const text = (t, matchCase = true) => makeChip(t, { matchCase });
const regex = (t, matchCase = true) => makeChip(t, { kind: "regex", matchCase });

test("a new chip is text and ignores case", () => {
    assert.deepEqual(makeChip("error"), { text: "error", kind: "text", matchCase: false });
});

test("formatQuery: chips after the prefix, joined by ' | '", () => {
    assert.equal(formatQuery([text("connection lost"), regex("time(out|d)", false), text("Ok", false)]),
        `${queryPrefix} "connection lost" | /time(out|d)/i | "Ok"i`);
    assert.equal(formatQuery([]), queryPrefix);
});

test("formatQuery: quotes and backslashes of a text, slashes of a regex are escaped", () => {
    assert.equal(formatQuery([text(`a"b\\c`)]), `${queryPrefix} "a\\"b\\\\c"`);
    assert.equal(formatQuery([regex("a/b")]), `${queryPrefix} /a\\/b/`);
    assert.equal(formatQuery([regex("a\\/b")]), `${queryPrefix} /a\\/b/`, "an escaped slash stays as it is");
    assert.equal(formatQuery([regex("\\d+\\.")]), `${queryPrefix} /\\d+\\./`, "other escapes stay as they are");
});

test("parseQuery reverses formatQuery", () => {
    const queries = [
        [],
        [text("error")],
        [text(" spaced "), text("", false)],
        [text(`a"b\\c|d`), regex("x|y/z", false), regex("\\d+\\.\\s")],
        [regex("[/\\\\]"), text("/not a regex/")],
    ];
    for (const chips of queries)
        assert.deepEqual(parseQuery(formatQuery(chips)), chips, formatQuery(chips));
});

test("parseQuery: an escaped slash of a regex is read as a slash", () => {
    assert.deepEqual(parseQuery(`${queryPrefix} /a\\/b/`), [regex("a/b")]);
});

test("parseQuery: spaces around the chips and the separators are optional", () => {
    assert.deepEqual(parseQuery(`${queryPrefix}"a"|/b/i   |  "c"  `), [text("a"), regex("b", false), text("c")]);
    assert.deepEqual(parseQuery(`  ${queryPrefix}  `), []);
});

test("parseQuery: a text without the prefix is not a query", () => {
    assert.equal(parseQuery(`"a" | "b"`), null);
    assert.equal(parseQuery(`see ${queryPrefix} "a"`), null);
    assert.equal(parseQuery(""), null);
});

test("parseQuery: a malformed query is not a query", () => {
    const bad = [
        `"a`,             // unclosed text
        `/a`,             // unclosed regex
        `"a" "b"`,        // no separator
        `"a" |`,          // nothing after a separator
        `| "a"`,          // nothing before a separator
        `a`,              // a chip without quotes
        `"a"ii`,          // a flag twice
        `"a"x`,           // an unknown flag
        `"a\\q"`,         // an unknown escape in a text
    ];
    for (const rest of bad)
        assert.equal(parseQuery(`${queryPrefix} ${rest}`), null, rest);
});

test("pastedText: a short line is pasted as it is", () => {
    assert.deepEqual(pastedText("timeout after 30s"), { text: "timeout after 30s", truncated: false });
    assert.deepEqual(pastedText(""), { text: "", truncated: false });
});

test("pastedText: line breaks become spaces", () => {
    assert.deepEqual(pastedText("a\nb\r\nc\rd"), { text: "a b c d", truncated: false });
});

test("pastedText: a long text is truncated, nothing is added to it", () => {
    const whole = "x".repeat(pasteLimit);
    assert.deepEqual(pastedText(whole + "y"), { text: whole, truncated: true });
    assert.deepEqual(pastedText(whole), { text: whole, truncated: false }, "exactly the limit is kept whole");
    assert.deepEqual(pastedText("😀".repeat(pasteLimit + 1)), { text: "😀".repeat(pasteLimit), truncated: true },
        "by characters, not halves of them");
    assert.deepEqual(pastedText("a\n".repeat(pasteLimit)), { text: "a ".repeat(pasteLimit / 2), truncated: true },
        "the breaks first, then the limit");
});

test("pastedText: a regex is not truncated, its line breaks become spaces", () => {
    const pattern = "(" + "alpha|".repeat(pasteLimit) + "omega)";
    assert.deepEqual(pastedText(pattern, { kind: "regex" }), { text: pattern, truncated: false });
    assert.deepEqual(pastedText("a\nb", { kind: "regex" }), { text: "a b", truncated: false });
});

test("formatQuery, parseQuery: chips joined with the previous one by '&'", () => {
    const chips = [text("a"), makeChip("b", { matchCase: true, withPrevious: true }), regex("c|d", false)];
    assert.equal(formatQuery(chips), `${queryPrefix} "a" & "b" | /c|d/i`);
    assert.deepEqual(parseQuery(formatQuery(chips)), chips);
    assert.deepEqual(parseQuery(`${queryPrefix}"a"&"b"`), [text("a"), makeChip("b", { matchCase: true, withPrevious: true })]);
    assert.equal(parseQuery(`${queryPrefix} "a" &`), null, "nothing after '&'");
    assert.equal(parseQuery(`${queryPrefix} & "a"`), null, "nothing before '&'");
});

test("a regex that ends in a lone backslash is read back as it was", () => {
    for (const text of ["\\", "a\\", "a\\\\\\", "a/\\", "a\\\\"])
        for (const matchCase of [false, true]) {
            const chips = [makeChip(text, { kind: "regex", matchCase }), makeChip("b", { withPrevious: true }),
                makeChip("/", { kind: "regex" })];
            assert.deepEqual(parseQuery(formatQuery(chips)), chips, formatQuery(chips));
        }
    assert.equal(formatQuery([makeChip("a\\", { kind: "regex" })]), `${queryPrefix} /a/\\i`);
    assert.equal(parseQuery(`${queryPrefix} "a"\\i`), null, "of a regex only");
});

test("formatQuery, parseQuery: a like chip is the word and its text in quotes, with no flag of case", () => {
    const like = (t, more = {}) => makeChip(t, { kind: "like", ...more });
    const chips = [like(`Retry "3" of 5\\`), like("b 1", { withPrevious: true }), text("like"), regex("like \\d")];
    assert.equal(formatQuery(chips), `${queryPrefix} like "Retry \\"3\\" of 5\\\\" & like "b 1" | "like" | /like \\d/`);
    assert.deepEqual(parseQuery(formatQuery(chips)), chips);
    assert.deepEqual(parseQuery(`${queryPrefix}like"a"`), [like("a")], "the space is optional");
    for (const bad of [`like`, `like "a`, `like "a"i`, `like /a/`, `likely "a"`, `like like "a"`])
        assert.equal(parseQuery(`${queryPrefix} ${bad}`), null, bad);
});

test("pastedText: the text of a like chip is not truncated: the whole message counts", () => {
    const long = "x".repeat(pasteLimit + 10);
    assert.deepEqual(pastedText(long, { kind: "like" }), { text: long, truncated: false });
    assert.deepEqual(pastedText("a\nb", { kind: "like" }), { text: "a b", truncated: false });
});
