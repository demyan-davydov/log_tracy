// Makes the picture of the README, docs/images/screenshot.png: the picture of the scene `main` of film.mjs in a window
// with a title bar and a shadow, on a clear ground, so it stands on a light page and on a dark one. Needs Chrome.
//   node scripts/utils/site-shots/readme.mjs
import { readFileSync, writeFileSync } from "node:fs";
import { root } from "./stage.mjs";
import { runPage } from "./chrome-page.mjs";

async function draw() {
    const inside = await createImageBitmap(await (await fetch("main.png")).blob()), bar = 56, side = 112, above = 76, below = 156;
    const picture = new OffscreenCanvas(inside.width + 2 * side, inside.height + bar + above + below), g = picture.getContext("2d");
    const outline = new Path2D();
    outline.roundRect(side, above, inside.width, inside.height + bar, 20);
    await document.fonts.load("600 26px Manrope");

    g.save(); g.shadowColor = "rgb(0 0 0 / .42)"; g.shadowBlur = 90; g.shadowOffsetY = 36; g.fillStyle = "#fff"; g.fill(outline); g.restore();
    g.save(); g.clip(outline);
    g.fillStyle = "#fff"; g.fillRect(side, above, inside.width, bar);
    for (const [i, colour] of ["#ff5f57", "#febc2e", "#28c840"].entries()) { g.beginPath(); g.arc(side + 34 + i * 40, above + bar / 2, 12, 0, 7); g.fillStyle = colour; g.fill(); }
    g.font = "600 26px Manrope"; g.textBaseline = "middle"; g.fillStyle = "#3c3c3c"; g.fillText("Log Tracy", side + 168, above + bar / 2 + 1);
    g.drawImage(inside, side, above + bar);
    g.restore();
    g.lineWidth = 2; g.strokeStyle = "rgb(0 0 0 / .22)"; g.stroke(outline);
    await fetch("screenshot.png", { method: "POST", body: await picture.convertToBlob({ type: "image/png" }) });
}

const files = { "main.png": ["build/demo/film/main/001.png", "image/png"], "manrope.woff2": ["site/fonts/manrope-600.woff2", "font/woff2"] };
await runPage(draw, [], {
    head: `<style>@font-face { font-family: Manrope; font-weight: 600; src: url(/manrope.woff2) }</style>`,
    file: path => files[path] ? [readFileSync(root + files[path][0]), files[path][1]] : null,
    sent: (name, bytes) => { writeFileSync(root + "docs/images/" + name, bytes); console.log(`docs/images/${name} ${Math.round(bytes.length / 1024)} KB`); },
});
