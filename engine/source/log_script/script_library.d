//! The forms of JS every program has, written in JS over the calls of the engine: run before the program, in its
//! context (changes() was here too until it moved into the engine: log_algebra/changes)
module log_script.script_library;

//! The forms of JS a model knows, given to the values of the engine (their prototypes the arguments), as a model
//! writes them: programs a model wrote with them failed and took it more turns (docs/experiments/
//! 2026-12-18-mcp-assist.md, runs 5 to 7; once only tables, tableAsArray). A table and a record set as arrays, over the rows of topMessages or groupBy, or the records of a
//! small set: for...of, [...t], map, filter, find, some, every, reduce, forEach, length, toArray() (a new array each
//! time). A table reads every row (at), its fields as at() gives them; its rows (t.rows) are built once and kept on
//! it, so a loop over t.rows[i] reads the table once: a change of that array (sort, reverse) stays in it, as of a
//! field, while the table, its for...of, its methods of an array and an answer of it keep the order of the engine
//! (t.rows = x changes nothing, a TypeError of a program in strict mode; of a frozen table built each time); a set its records (toArray of the engine, a
//! small set only: no more than a table has rows, their values read at once and kept by each record), its length is
//! its count. A record keeps its values once read (r.values of the engine) and gives its row as an answer writes it
//! (r.row: number, values). A row of one record (of select, extract; r.row) asked for its `record`, the name of its
//! number until 2026-12-22, is a TypeError naming `number`; a copy of it ({...row}, one kept in a field) has no such
//! guard. A time has the methods of a string over its text (ISO, as an answer writes it:
//! t.slice(11, 19), t.includes("T")) and its length; its arithmetic stays (valueOf). A set, a record and a table are
//! strict too: a property they lack is a TypeError saying what they have (a Proxy under their prototypes; then left
//! undefined for await), not an undefined that fails lines later; it names the nearest names the value has
//! (intersect: intersection), the value that has the name (recordsAt: of a log), the column of a record of that id
//! (record.tag: record.values.tag): of 45 errors of a series 9 were a name of another value or none
//! (docs/stories/top-messages-pages.md).
enum string familiarForms = familiarFormsCode.replace("__RECORD_NUMBER__", recordNumberField).replace(`"__ARRAY_METHODS__"`, `"` ~ arrayMethods.join(`", "`) ~ `"`);

//! The methods of an array a table and a record set have, over their rows or records (familiarForms): of a set,
//! methods a log refuses as of its records (script_logs.setOnlyMethods)
package immutable string[] arrayMethods = ["map", "filter", "find", "findIndex", "some", "every", "reduce", "forEach",
    "flatMap"];

private:

import log_algebra.cells : recordNumberField;
import std.array : join, replace;

enum string familiarFormsCode = q{
(function (table, set, record, time, log) {
    table.toArray = function () {
        const rows = [];
        for (let i = 0, n = this.count(); i < n; ++i) rows.push(this.at(i));
        return rows;
    };
    // a value worked out once, on the object that asked: read-only, not enumerable, as the engine's own fields; of
    // an object frozen or sealed, worked out each time (no field to keep it in)
    const keep = (o, name, value) => (Object.isExtensible(o) && Object.defineProperty(o, name, {value}), value);
    Object.defineProperty(table, "rows", {get() { return keep(this, "rows", this.toArray()); }});
    const readValues = Object.getOwnPropertyDescriptor(record, "values").get;
    Object.defineProperty(record, "values", {get() { return keep(this, "values", readValues.call(this)); }});
    // the getter of the prototype: `record` is no field of the row, nor of its JSON
    const numberField = "__RECORD_NUMBER__";
    const recordRow = Object.create(Object.prototype, {record: {get() {
        throw new TypeError("row.record: a row has no record, its number in the log is row.__RECORD_NUMBER__");
    }}});
    Object.defineProperty(record, "row", {get() {
        return Object.setPrototypeOf({[numberField]: this[numberField], values: this.values}, recordRow);
    }});
    const engineAt = table.at;
    table.at = function (...args) {
        const row = engineAt.apply(this, args);
        return row !== null && Object.hasOwn(row, numberField) ? Object.setPrototypeOf(row, recordRow) : row;
    };
    const engineToArray = set.toArray;
    set.toArray = function () {
        const [records, values] = engineToArray.call(this);
        records.forEach((r, k) => keep(r, "values", values[k]));
        return records;
    };
    for (const proto of [table, set]) {
        proto[Symbol.iterator] = function () { return this.toArray()[Symbol.iterator](); };
        for (const name of ["__ARRAY_METHODS__"])
            proto[name] = function (...args) { return this.toArray()[name](...args); };
        Object.defineProperty(proto, "length", {get() { return this.count(); }});
    }
    for (const name of ["slice", "substring", "substr", "split", "replace", "replaceAll", "includes", "startsWith",
            "endsWith", "indexOf", "match", "padStart", "padEnd", "localeCompare", "charAt", "at", "trim"])
        time[name] = function (...args) { return this.toString()[name](...args); };
    Object.defineProperty(time, "length", {get() { return this.toString().length; }});
    // the names a value of the prototype proto has, of the engine and of this library, not those of every object
    const namesOf = proto => {
        const names = new Set();
        for (let p = proto; p && p !== Object.prototype; p = Object.getPrototypeOf(p))
            for (const name of Object.getOwnPropertyNames(p))
                if (name !== "constructor" && !name.startsWith("__")) names.add(name);
        return [...names];
    };
    const distance = (a, b) => {
        let row = Array.from({length: b.length + 1}, (_, k) => k);
        for (let i = 1; i <= a.length; ++i) {
            const next = [i];
            for (let k = 1; k <= b.length; ++k)
                next[k] = Math.min(row[k] + 1, next[k - 1] + 1, row[k - 1] + (a[i - 1] === b[k - 1] ? 0 : 1));
            row = next;
        }
        return row[b.length];
    };
    // the names of proto near name: one in the other, or a few letters apart (case aside); the nearest three
    const nearest = (proto, name) => {
        const lower = name.toLowerCase(), most = Math.max(1, Math.floor(name.length / 3));
        return namesOf(proto).map(n => [n, n.toLowerCase()])
            .map(([n, l]) => [n, l.includes(lower) || lower.includes(l) && l.length > 2 ? 0 : distance(lower, l)])
            .filter(([, d]) => d <= most).sort((a, b) => a[1] - b[1]).slice(0, 3).map(([n]) => n);
    };
    const kinds = [[set, "set", "a set"], [table, "table", "a table"], [record, "record", "a record"],
        [log, "investigation.log", "a log"]];
    // a property it does not have an error at once, saying what it has, not an undefined that fails lines later;
    // `has` what it has, in words; `hintOf(receiver, name)`, if given, one more hint of the object asked, "" for none
    const strict = (proto, what, has, hintOf) => Object.setPrototypeOf(proto, new Proxy(Object.getPrototypeOf(proto), {
        get(base, name, receiver) {
            if (typeof name !== "string" || name in base || name === "then")
                return Reflect.get(base, name, receiver);
            const hints = [];
            const near = nearest(proto, name);
            if (near.length) hints.push(`${what} has ${near.map(n => `${what}.${n}`).join(", ")}`);
            // the first that has it: a log has the methods of a set too, as refusals naming its records
            const owner = kinds.find(([other]) => other !== proto && name in other);
            if (owner) hints.push(`${name} is of ${owner[2]}: ${owner[1]}.${name}`);
            const extra = hintOf ? hintOf(receiver, name) : "";
            if (extra) hints.push(extra);
            throw new TypeError(`${what}.${name}: no such property or method; ${[...hints, has].join("; ")}`);
        }
    }));
    strict(set, "set", "a set is an array of records itself: for...of, set.at(0), set.slice(0, 10), set.length");
    strict(record, "record", "the value of a column is record.values.<id> (record.values.payload), its number "
        + "record.__RECORD_NUMBER__", (r, name) => name in r.values ? `the column ${name} is record.values.${name}` : "");
    strict(table, "table", "a table is an array of rows itself: for...of, table.at(0), table.rows; the fields of a "
        + "row: row.count, row.first, row.values.app");
})
};
