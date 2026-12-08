// The theme of the settings and the theme the windows get (resources/theme-choice.js).
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { effectiveTheme, themeSetting } from "../../resources/theme-choice.js";

test("the setting of the theme is one of its names, else the system's", () => {
    for (const name of ["system", "light", "dark"])
        assert.equal(themeSetting(name), name);
    for (const other of [undefined, null, "", "blue", 1])
        assert.equal(themeSetting(other), "system");
});

test("a light or a dark setting is shown as it says, whatever the system has", () => {
    for (const system of ["light", "dark", undefined]) {
        assert.equal(effectiveTheme("light", system), "light");
        assert.equal(effectiveTheme("dark", system), "dark");
    }
});

test("the system's setting is shown as the system is, light if the engine does not tell", () => {
    assert.equal(effectiveTheme("system", "dark"), "dark");
    assert.equal(effectiveTheme("system", "light"), "light");
    assert.equal(effectiveTheme("system", undefined), "light");
    assert.equal(effectiveTheme(undefined, "dark"), "dark", "no setting yet: the system's");
});
