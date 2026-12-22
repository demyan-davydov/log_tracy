// resources/debug-eval.js: what the code of a request {"eval": code} of the debug channel gave,
// {value} made plain JSON (elements as summaries, cycles and depth cut) or {thrown}; the response
// line is made of it by ui/debug_protocol.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(new URL("../../resources/debug-eval.js", import.meta.url), "utf8");
const debugEval = (0, eval)(source);
const answer = code => JSON.parse(debugEval(code));

// An element of Sciter as the summary reads it
class Element {
    constructor(tagName, { id = "", className = "", innerText = "", box = [1, 2, 3, 4] } = {}) {
        Object.assign(this, { tagName, id, className, innerText });
        this.state = { box: (...args) => (args.join() === "xywh,border,window" ? box : null) };
    }
}

test("the value of the last expression, as JSON", () => {
    assert.deepEqual(answer("1 + 2"), { value: 3 });
    assert.deepEqual(answer("const a = [1, 'x', true, null]; a"), { value: [1, "x", true, null] });
    assert.deepEqual(answer("({ a: { b: 2 } })"), { value: { a: { b: 2 } } });
});

test("undefined, a function, a non-finite number, a promise are answered too", () => {
    assert.deepEqual(answer("undefined"), { value: null });
    assert.deepEqual(answer("(function foo() {})"), { value: "function foo" });
    assert.deepEqual(answer("1 / 0"), { value: "Infinity" });
    assert.deepEqual(answer("Promise.resolve(1)"), { value: "[promise]" });
});

test("the code runs in the global scope", () => {
    globalThis.debugEvalProbe = 41;
    try {
        assert.deepEqual(answer("debugEvalProbe + 1"), { value: 42 });
    } finally {
        delete globalThis.debugEvalProbe;
    }
});

test("an exception or a syntax error is what was thrown", () => {
    assert.match(answer("throw new Error('boom')").thrown, /boom/);
    assert.match(answer("1 +").thrown, /SyntaxError/);
    assert.equal(answer("throw new Error('boom')").value, undefined);
});

test("the stack of what was thrown has no frames of the wrapper", () => {
    // as Sciter (QuickJS) gives it: the frames of the code, then eval, debugEval, the script
    globalThis.sciterError = {
        toString: () => "TypeError: cannot read property 'x' of null",
        stack: "    at f (<input>)\n    at <eval> (<input>:1)\n    at eval (native)\n"
            + "    at debugEval (<eval>:61)\n    at <script> (<eval>:68)\n",
    };
    try {
        assert.equal(answer("throw sciterError").thrown,
            "TypeError: cannot read property 'x' of null\n    at f (<input>)\n    at <eval> (<input>:1)");
    } finally {
        delete globalThis.sciterError;
    }
    // as Node (V8) gives it: the message is not repeated, the frame of the code stays
    const lines = answer("throw new Error('boom')").thrown.split("\n");
    assert.equal(lines[0], "Error: boom");
    assert.match(lines[1], /^ {4}at eval \(eval at debugEval/);
    assert.ok(!lines.some(line => /^\s*at debugEval /.test(line)), lines.join("\n"));
});

test("an element is a summary: tag, id, class, box in the window, a long text cut with an ellipsis", () => {
    globalThis.Element = Element;
    try {
        const text = "t".repeat(10_000);
        globalThis.probe = new Element("DIV", { id: "x", className: "a b", innerText: `  ${text} ` });
        const { value: result } = answer("probe");
        assert.equal(result.tag, "div");
        assert.equal(result.id, "x");
        assert.equal(result.class, "a b");
        assert.deepEqual(result.box, [1, 2, 3, 4]);
        assert.ok(result.text.length > 1 && result.text.length < text.length, `${result.text.length} characters`);
        assert.ok(result.text.endsWith("…"));
        assert.ok(text.startsWith(result.text.slice(0, -1)), "the start of the text, without the spaces around");
        assert.deepEqual(answer("[new Element('SPAN')]"), { value: [{ tag: "span", box: [1, 2, 3, 4] }] });
    } finally {
        delete globalThis.Element;
        delete globalThis.probe;
    }
});

test("a cycle and a deep value are cut, a long list is cut and tells how many are left out", () => {
    assert.deepEqual(answer("const o = { n: 1 }; o.self = o; o"), { value: { n: 1, self: "[circular]" } });
    const deep = JSON.stringify(answer("let v = 'bottom'; for (let i = 0; i < 100; i++) v = { v }; v").value);
    assert.ok(deep.includes("[object]") && !deep.includes("bottom"), deep);
    const length = 10_000;
    const { value: list } = answer(`Array.from({ length: ${length} }, (_, i) => i)`);
    const shown = list.length - 1;
    assert.ok(shown > 0 && shown < length, `${shown} shown`);
    assert.deepEqual(list.slice(0, shown), Array.from({ length: shown }, (_, i) => i));
    assert.ok(list[shown].includes(String(length - shown)), list[shown]);
});

test("the same object twice is not a cycle", () => {
    assert.deepEqual(answer("const x = { v: 1 }; [x, x]"), { value: [{ v: 1 }, { v: 1 }] });
});
