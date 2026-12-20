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
//! (r.row: record, values). A time has the methods of a string over its text (ISO, as an answer writes it:
//! t.slice(11, 19), t.includes("T")) and its length; its arithmetic stays (valueOf). A set, a record and a table are
//! strict too: a property they lack is a TypeError saying what they have (a Proxy under their prototypes; then left
//! undefined for await), not an undefined that fails lines later.
enum string familiarForms = familiarFormsCode.replace(`"__ARRAY_METHODS__"`, `"` ~ arrayMethods.join(`", "`) ~ `"`);

//! The methods of an array a table and a record set have, over their rows or records (familiarForms): of a set,
//! methods a log refuses as of its records (script_logs.setOnlyMethods)
package immutable string[] arrayMethods = ["map", "filter", "find", "findIndex", "some", "every", "reduce", "forEach",
    "flatMap"];

private:

import std.array : join, replace;

enum string familiarFormsCode = q{
(function (table, set, record, time) {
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
    Object.defineProperty(record, "row", {get() { return {record: this.record, values: this.values}; }});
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
    // a property it does not have an error at once, saying what it has, not an undefined that fails lines later
    const strict = (proto, what, has) => Object.setPrototypeOf(proto, new Proxy(Object.getPrototypeOf(proto), {
        get(base, name, receiver) {
            if (typeof name !== "string" || name in base || name === "then")
                return Reflect.get(base, name, receiver);
            throw new TypeError(`${what}.${name}: no such property or method; ${has}`);
        }
    }));
    strict(set, "set", "a set is an array of records itself: for...of, set.at(0), set.slice(0, 10), set.length");
    strict(record, "record", "the value of a column is record.values.<id> (record.values.payload), its number "
        + "record.record");
    strict(table, "table", "a table is an array of rows itself: for...of, table.at(0), table.rows; the fields of a "
        + "row: row.count, row.first, row[\"col.app\"]");
})
};
