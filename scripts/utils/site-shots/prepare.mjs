// Makes what the screenshots of the site are taken with, all in build/demo/: the made-up DLT log
// of the MCP shot, a text log for a third tab, and the settings.json of each shot.
// The steps: .ai/workflows/site-screenshots.md.
//   node scripts/utils/site-shots/prepare.mjs <big.dlt>
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../..", import.meta.url));
const big = process.argv[2] && resolve(process.argv[2]);
if (!big || !existsSync(big)) {
    console.error("usage: node scripts/utils/site-shots/prepare.mjs <big.dlt>: the log of the main shot");
    process.exit(1);
}
const out = resolve(root, "build/demo/shot");
mkdirSync(out, { recursive: true });

function run(args) {
    const result = spawnSync(process.execPath, args, { cwd: root, stdio: "inherit" });
    if (result.status !== 0) process.exit(result.status ?? 1);
}
run(["scripts/utils/site-shots/make-demo-log.mjs", resolve(root, "build/demo/headunit-media.dlt")]);
run(["scripts/build.mjs", "gen-log", resolve(out, "cluster-kernel.log"), "--format", "text", "--size", "2M"]);

const chip = (text, more = {}) => ({ text, isRegex: false, matchCase: false, ...more });
const main = {
    bottomPanelCollapsed: false, dateOrder: "system", language: "en", theme: "light",
    monospacePayload: true, singleLineRows: false, tableFontSize: 105, searchPanelHeight: "343dip",
    // With the title bar; the capture with its shadow is 2592x1972 on a 2x display
    windowRect: { left: 80, top: 60, width: 1184, height: 874 },
    // A port of its own: the developer's running app has the default one
    mcp: { enabled: true, port: 47299, token: "screenshot-demo" },
    // The anchors and the query (usage & vCPU) of the main shot, by records of the log it was made with
    recentFiles: [{
        path: big, format: "dlt", variant: 0, lastUsed: Date.now(),
        anchors: [70304265, 70304267, 70304268],
        searches: [[chip("CPU total"), chip("usage"), chip("vCPU", { withPrevious: true }), chip("state")]],
    }],
};
const mcp = { ...main, searchPanelHeight: "582dip", recentFiles: [] };
writeFileSync(resolve(out, "settings.json"), JSON.stringify(main, null, 2));
writeFileSync(resolve(out, "settings-mcp.json"), JSON.stringify(mcp, null, 2));
console.log(`Ready in ${out}`);
