import test from "node:test";
import assert from "node:assert/strict";
import { dateOrderChoices, dateOrderSetting } from "../../resources/date-order.js";

test("the setting of the date order is one of its names, else the system's", () => {
    for (const name of ["system", "ymd", "dmy", "mdy"])
        assert.equal(dateOrderSetting(name), name);
    for (const other of [undefined, null, "", "ydm", 1])
        assert.equal(dateOrderSetting(other), "system");
});

test("the choices: the system's with the order it is, then each order by its pattern", () => {
    assert.deepEqual(dateOrderChoices("dmy"), [
        { value: "system", pattern: "DD/MM/YYYY" },
        { value: "ymd", pattern: "YYYY/MM/DD" },
        { value: "dmy", pattern: "DD/MM/YYYY" },
        { value: "mdy", pattern: "MM/DD/YYYY" },
    ]);
    assert.equal(dateOrderChoices("mdy")[0].pattern, "MM/DD/YYYY");
    assert.equal(dateOrderChoices(undefined)[0].pattern, "YYYY/MM/DD", "not told: as D takes it");
});
