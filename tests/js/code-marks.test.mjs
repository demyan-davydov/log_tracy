// What a token of JavaScript is marked as, see resources/code-marks.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { tokenMark } from "../../resources/code-marks.js";

test("a name: a keyword, a literal, or nothing (a name of the program or of the API)", () => {
    for (const word of ["const", "let", "return", "if", "else", "for", "of", "function", "new", "typeof", "await"])
        assert.equal(tokenMark("name", word), "keyword", word);
    for (const word of ["true", "false", "null", "undefined", "this", "NaN", "Infinity"])
        assert.equal(tokenMark("name", word), "literal", word);
    for (const word of ["log", "openLog", "records", "where", "task", "Return", "constant"])
        assert.equal(tokenMark("name", word), null, word);
});

test("strings, numbers and comments by their type; operators and brackets unmarked", () => {
    assert.equal(tokenMark("string", `"a.dlt"`), "string");
    assert.equal(tokenMark("number", "42"), "number");
    assert.equal(tokenMark("number-unit", "10ms"), "number");
    assert.equal(tokenMark("comment", "// find"), "comment");
    for (const type of ["operator", "opening-paren", "closing-paren", "opening-bracket", "end", "island-end"])
        assert.equal(tokenMark(type, "("), null, type);
});
