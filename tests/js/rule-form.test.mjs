// The conditions of a rule as the rows of the rule editor, see resources/rule-form.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { editableColumns, rowsFromRule, conditionsFromRows, describeCondition, errorsOfRows, levelRange, levelsOfRange, levelAt, colorFields, colorControls } from "../../resources/rule-form.js";

const columns = [
    { id: "time", title: "Time", kind: "Time" },
    { id: "timestamp", title: "Timestamp", kind: "Duration" },
    { id: "tag", title: "Tag", kind: "Text" },
    { id: "pid", title: "PID", kind: "Integer" },
    { id: "id", title: "ID", kind: "Hex" },
    { id: "type", title: "Type", kind: "Enum", labels: ["LOG", "CTRL"] },
    { id: "level", title: "Level", kind: "Level" },
    { id: "payload", title: "Message", kind: "Payload" },
];

test("a label of an enum in another case or by its other name presses its button; one unknown stays a kept condition", () => {
    const type = { id: "type", title: "Type", kind: "Enum", labels: ["LOG", "APP", "CTRL"], aliases: [["CONTROL", "CTRL"]] };
    const read = value => rowsFromRule({ conditions: [{ column: "type", check: "equals", value }] }, [type]);
    for (const [told, label] of [["CTRL", "CTRL"], ["ctrl", "CTRL"], ["CONTROL", "CTRL"], ["Control", "CTRL"], ["app", "APP"]]) {
        const { rows, kept } = read(told);
        assert.deepEqual(rows.type, { on: true, value: label }, told);
        assert.deepEqual(kept, []);
        assert.deepEqual(conditionsFromRows(rows, [type], kept), [{ column: "type", check: "equals", value: label }]);
    }
    const unknown = read("OTHER");
    assert.equal(unknown.rows.type.on, false);
    assert.deepEqual(unknown.kept, [{ column: "type", check: "equals", value: "OTHER" }]);
});

test("a row for every column a condition can be put on: not times, not durations", () => {
    assert.deepEqual(editableColumns(columns).map(c => c.id), ["tag", "pid", "id", "type", "level", "payload"]);
});

test("a rule without conditions: every row off, with its defaults", () => {
    const { rows, kept } = rowsFromRule({ conditions: [] }, columns);
    assert.deepEqual(kept, []);
    assert.deepEqual(rows.tag, { on: false, check: "equals", value: "", ignoreCase: false });
    assert.deepEqual(rows.pid, { on: false, from: "", to: "" });
    assert.deepEqual(rows.type, { on: false, value: "LOG" });
    assert.deepEqual(rows.level, { on: false, from: "fatal", to: "verbose" });
});

test("conditions fill their rows: text checks, numbers (hex in hex), ranges, levels, labels", () => {
    const { rows } = rowsFromRule({
        conditions: [
            { column: "tag", check: "contains", value: "Act", ignoreCase: true },
            { column: "pid", check: "range", min: 100, max: 200 },
            { column: "id", check: "equals", value: "0x1F" },
            { column: "type", check: "equals", value: "CTRL" },
            { column: "level", check: "equals", value: "warn" },
            { column: "payload", check: "regex", value: "^err" },
        ]
    }, columns);
    assert.deepEqual(rows.tag, { on: true, check: "contains", value: "Act", ignoreCase: true });
    assert.deepEqual(rows.pid, { on: true, from: "100", to: "200" });
    assert.deepEqual(rows.id, { on: true, from: "0x1F", to: "" });
    assert.deepEqual(rows.type, { on: true, value: "CTRL" });
    assert.deepEqual(rows.level, { on: true, from: "warn", to: "warn" });
    assert.deepEqual(rows.payload, { on: true, check: "regex", value: "^err", ignoreCase: false });
});

test("the rows give the conditions back as a filter file has them", () => {
    const rule = {
        conditions: [
            { column: "tag", check: "contains", value: "Act", ignoreCase: true },
            { column: "pid", check: "range", min: "100", max: "200" },
            { column: "id", check: "equals", value: "0x1F" },
            { column: "type", check: "equals", value: "CTRL" },
            { column: "level", check: "range", min: "fatal", max: "error" },
        ]
    };
    const { rows, kept } = rowsFromRule(rule, columns);
    assert.deepEqual(conditionsFromRows(rows, columns, kept), rule.conditions);
});

test("a number typed in a hex row is hex, with or without 0x; an empty 'to' is a single value", () => {
    const rows = rowsFromRule({ conditions: [] }, columns).rows;
    rows.id = { on: true, from: "1f", to: "" };
    rows.pid = { on: true, from: "12", to: "" };
    assert.deepEqual(conditionsFromRows(rows, columns, []), [
        { column: "pid", check: "equals", value: "12" },
        { column: "id", check: "equals", value: "0x1f" },
    ]);
    rows.id = { on: true, from: "0x10", to: "20" };
    assert.deepEqual(conditionsFromRows(rows, columns, [])[1], { column: "id", check: "range", min: "0x10", max: "0x20" });
});

test("a number row switched on without a value gives an empty value, for the backend to refuse", () => {
    const rows = rowsFromRule({ conditions: [] }, columns).rows;
    rows.pid = { on: true, from: "", to: "" };
    rows.id = { on: true, from: " ", to: "" };
    assert.deepEqual(conditionsFromRows(rows, columns, []), [
        { column: "pid", check: "equals", value: "" },
        { column: "id", check: "equals", value: "" },
    ]);
});

test("a level the row can't show (none, a number) is kept as it is", () => {
    const none = { column: "level", check: "range", min: "none", max: "warn" };
    const { rows, kept } = rowsFromRule({ conditions: [none] }, columns);
    assert.deepEqual(kept, [none]);
    assert.equal(rows.level.on, false);
    const byName = rowsFromRule({ conditions: [{ column: "level", check: "equals", value: "Error" }] }, columns);
    assert.deepEqual(byName.rows.level, { on: true, from: "error", to: "error" });
});

test("rows switched off give no condition, ignore case only where it is set", () => {
    const { rows } = rowsFromRule({ conditions: [] }, columns);
    rows.tag = { on: true, check: "equals", value: "A", ignoreCase: false };
    assert.deepEqual(conditionsFromRows(rows, columns, []), [{ column: "tag", check: "equals", value: "A" }]);
});

test("conditions the rows can't show are kept as they are: other columns, a second one on a column", () => {
    const header = { column: "header", check: "contains", value: "X" };
    const second = { column: "tag", check: "regex", value: "^B" };
    const { rows, kept } = rowsFromRule({ conditions: [{ column: "tag", check: "equals", value: "A" }, header, second] }, columns);
    assert.deepEqual(kept, [header, second]);
    assert.equal(rows.tag.value, "A");
    assert.deepEqual(conditionsFromRows(rows, columns, kept),
        [{ column: "tag", check: "equals", value: "A" }, header, second]);
});

test("a kept condition is described for the editor", () => {
    assert.equal(describeCondition({ column: "header", check: "contains", value: "X", ignoreCase: true }),
        'header contains "X" (any case)');
    assert.equal(describeCondition({ column: "msgid", check: "range", min: 1, max: 5 }), "msgid from 1 to 5");
    assert.equal(describeCondition({ column: "msgid", check: "equals", value: 3 }), "msgid equals 3");
});

test("the errors of the conditions go to their rows and kept conditions", () => {
    const { rows } = rowsFromRule({ conditions: [] }, columns);
    rows.pid = { on: true, from: "x", to: "" };
    rows.id = { on: true, from: "10", to: "1" };
    const kept = [{ column: "header", check: "contains", value: "X" }];
    // The conditions are those of conditionsFromRows: pid, id, then the kept one
    const errors = errorsOfRows(rows, columns, kept, ["not a number", "empty range", "no column"], [false, false, true]);
    assert.deepEqual(errors.rows, { pid: "not a number", id: "empty range" });
    assert.deepEqual(errors.kept, ["no column"]);
    assert.equal(errors.blocking, true);
    assert.deepEqual(errorsOfRows(rows, columns, kept, ["", "", ""], [false, false, true]),
        { rows: {}, kept: [""], blocking: false });
});

test("only a mistake on a column of the log blocks the rule, not a column it doesn't have", () => {
    const { rows } = rowsFromRule({ conditions: [] }, columns);
    const kept = [{ column: "header", check: "contains", value: "X" }];
    assert.equal(errorsOfRows(rows, columns, kept, ["no column"], [true]).blocking, false);
    assert.equal(errorsOfRows(rows, columns, kept, ["bad regex"], [false]).blocking, true,
        "a second condition on a column of the log");
});

test("a kept condition in words of the language of the interface", async () => {
    const { setCatalog } = await import("../../resources/i18n/i18n.js");
    setCatalog({ locale: "ru", messages: {
        "{column} from {min} to {max}": "{column} от {min} до {max}",
        "{column} contains \"{value}\"": "{column} содержит «{value}»",
        "{condition} (any case)": "{condition} (без учета регистра)",
    } });
    try {
        assert.equal(describeCondition({ column: "msgid", check: "range", min: 1, max: 5 }), "msgid от 1 до 5");
        assert.equal(describeCondition({ column: "header", check: "contains", value: "X", ignoreCase: true }),
            "header содержит «X» (без учета регистра)", "the quotes are those of the translation");
        assert.equal(describeCondition({ column: "msgid", check: "equals", value: 3 }), "msgid equals 3", "not translated: english");
        assert.equal(describeCondition({ column: "a", check: "newcheck", value: 3 }), "a newcheck 3", "a check unknown here: as it is");
    } finally {
        setCatalog(null);
    }
});

test("the levels of a row on the slider: verbose at the left, fatal at the right", () => {
    assert.deepEqual(levelRange({ from: "fatal", to: "verbose" }), [0, 5]);
    assert.deepEqual(levelRange({ from: "error", to: "info" }), [2, 4]);
    assert.deepEqual(levelRange({ from: "warn", to: "warn" }), [3, 3]);
});

test("the levels of the slider for a row: the left knob is the least severe level, its to", () => {
    assert.deepEqual(levelsOfRange([0, 5]), { from: "fatal", to: "verbose" });
    assert.deepEqual(levelsOfRange([2, 4]), { from: "error", to: "info" });
});

test("the names of the places of the slider: verbose at the left, fatal at the right", () => {
    assert.equal(levelAt(0), "verbose");
    assert.equal(levelAt(3), "warn");
    assert.equal(levelAt(5), "fatal");
});

test("the color of a rule: none is no color, nothing kept of one chosen before but a color switched off left as it was", () => {
    assert.deepEqual(colorFields(true, "#000000"), { color: "#000000", colorEnabled: true });
    assert.deepEqual(colorFields(false, "#ff0000"), { color: "", colorEnabled: false });
    assert.deepEqual(colorFields(false, "#ff0000", "#ff0000"), { color: "#ff0000", colorEnabled: false }, "switched off, untouched");
    assert.deepEqual(colorFields(true, "#00ff00", "#ff0000"), { color: "#00ff00", colorEnabled: true });
});

test("the color controls of a rule: a color switched off in an older file is no color, kept till another is chosen", () => {
    assert.deepEqual(colorControls({}), { on: false, picked: "#000000", kept: "" });
    assert.deepEqual(colorControls({ color: "#ff0000" }), { on: true, picked: "#ff0000", kept: "" });
    assert.deepEqual(colorControls({ color: "#ff0000", colorEnabled: false }), { on: false, picked: "#ff0000", kept: "#ff0000" });
});

test("a condition the log says is on another column is kept, not shown on the row of the same id", () => {
    const own = [{ id: "c2", title: "C2", kind: "Text" }];
    const other = { column: "c2", check: "equals", value: "main", lineStart: "{time}{}" };
    const here = { column: "c2", check: "equals", value: "io", lineStart: "{time}[{}" };
    const { rows, kept } = rowsFromRule({ conditions: [other, here] }, own, [true, false]);
    assert.equal(rows.c2.value, "io");
    assert.deepEqual(kept, [other]);
});
