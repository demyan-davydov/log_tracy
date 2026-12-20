// The pure part of scripts/utils/review-lenses.mjs: which lenses of the review a change needs.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { lensesFor, lenses } from "../../scripts/utils/review-lenses.mjs";

test("no change, no review", () => {
    assert.deepEqual(lensesFor([]), []);
});

test("the rules are checked for every change, docs only too", () => {
    assert.deepEqual(lensesFor(["docs/backlog.md"]), ["rules"]);
    assert.deepEqual(lensesFor([".ai/rules/ux.md"]), ["rules"]);
});

test("clarity: every change of the code of source/ or of the script", () => {
    for (const path of ["source/log_algebra/evaluation.d", "source/mcp/tools/run_script.d",
        "source/ptable/table.d", "resources/new-tab.js"])
        assert.ok(lensesFor([path]).includes("clarity"), path);
});

test("no clarity for styles, pages, texts, tests, scripts and docs", () => {
    for (const path of ["resources/style.css", "resources/settings.htm",
        "resources/i18n/translations/ru.json", "tests/js/new-tab.test.mjs", "scripts/build.mjs",
        "scripts/utils/bench_rows.d", "docs/backlog.md"])
        assert.ok(!lensesFor([path]).includes("clarity"), path);
});

test("performance and threads: the indexing, the formats, the filters, the hot rows", () => {
    for (const path of ["source/domain/log_index.d", "source/formats/dlt/parser.d",
        "source/log_core/rule_filter.d", "source/utils/parallel_scan.d", "source/ui/main_window.d",
        "source/ui/app_session.d"])
        assert.deepEqual(lensesFor([path]), ["rules", "clarity", "performance"], path);
    assert.deepEqual(lensesFor(["scripts/utils/bench_rows.d"]), ["rules", "performance"]);
});

test("UX: what the user sees and does", () => {
    for (const path of ["resources/settings.htm", "resources/style.css",
        "resources/i18n/translations/ru.json"])
        assert.deepEqual(lensesFor([path]), ["rules", "ux"], path);
    for (const path of ["resources/tabs.js", "source/ui/app_menu.d"])
        assert.deepEqual(lensesFor([path]), ["rules", "clarity", "ux"], path);
});

test("the log table in the script is both hot and seen", () => {
    assert.deepEqual(lensesFor(["resources/table.css"]), ["rules", "performance", "ux"]);
    for (const path of ["resources/log-table-view.js", "resources/log-table-look.js",
        "resources/log-table-gesture.js", "resources/row-selection.js", "resources/rule-colors.js"])
        assert.deepEqual(lensesFor([path]), ["rules", "clarity", "performance", "ux"], path);
});

test("architecture: a change across packages, or of the composition root", () => {
    assert.deepEqual(lensesFor(["source/log_core/log_format.d", "source/formats/logcat.d"]),
        ["rules", "architecture", "clarity", "performance"]);
    assert.deepEqual(lensesFor(["source/ui/app_session.d", "resources/backend.js"]),
        ["rules", "architecture", "clarity", "performance"]);
    assert.deepEqual(lensesFor(["source/app.d"]), ["rules", "architecture", "clarity"]);
    assert.deepEqual(lensesFor(["dub.sdl"]), ["rules", "architecture"]);
});

test("no architecture for a change inside one package, its tests or the docs", () => {
    assert.deepEqual(lensesFor(["source/formats/logcat.d", "source/formats/registry.d"]),
        ["rules", "clarity", "performance"]);
    assert.deepEqual(lensesFor(["resources/tabs.js", "resources/style.css", "tests/js/new-tab.test.mjs"]),
        ["rules", "clarity", "ux"]);
    assert.deepEqual(lensesFor(["source/ui/app_menu.d", "docs/backlog.md", ".ai/knowledge/ui.md"]),
        ["rules", "clarity", "ux"]);
});

test("lenses come in a fixed order, each once", () => {
    assert.deepEqual(lensesFor(["resources/tabs.js", "source/domain/workspace.d", "resources/main-menu.js"]),
        ["rules", "architecture", "clarity", "performance", "ux"]);
    assert.deepEqual(lenses, ["rules", "architecture", "clarity", "performance", "ux"]);
});

test("the backend bridge is code; the build scripts need the rules only", () => {
    assert.deepEqual(lensesFor(["resources/backend.js"]), ["rules", "clarity"]);
    assert.deepEqual(lensesFor(["scripts/build.mjs", "tests/js/backend.test.mjs"]), ["rules"]);
});
