// Draws the still pictures of the story of the site: an act each, for a page that doesn't play it (site/media/act-*.webp, with
// -tall for an upright screen), and the cards a link to the site is shown with, one for each language of the page. Run it after
// a change of site/story/. Needs Chrome.
//   node scripts/utils/site-shots/stills.mjs                  all pictures
//   node scripts/utils/site-shots/stills.mjs card-de.jpg      only those named
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { root } from "./stage.mjs";
import { runPage } from "./chrome-page.mjs";

// The moment of each act (how far it is played, the time in seconds) that tells it best
const moments = { log: [0, 2.2], trail: [.55, 1], evidence: [.64, 2.2], archive: [.5, 1], shootout: [.343, 1], alley: [.42, 1], wall: [.72, 1] };

// The words of the cards: the title of the page and what the program is
const cards = {
    "card.jpg": { title: ["There's a bug", "in the log."], about: ["Log Tracy, a viewer for DLT, SOME/IP, logcat", "and other logs of many gigabytes"] },
    "card-de.jpg": { title: ["Im Log ist", "der Wurm drin."], about: ["Log Tracy, ein Viewer für DLT, SOME/IP, logcat", "und andere gigabytegroße Logs"] },
};

// Every picture there is, and those to draw: the ones named by the command line, by the names of their files, or all
const names = [...["", "-tall"].flatMap(shape => Object.keys(moments).map(act => `act-${act}${shape}.webp`)), ...Object.keys(cards)];
const asked = process.argv.slice(2), unknown = asked.filter(name => !names.includes(name));
if (unknown.length) {
    console.error(`No such picture: ${unknown.join(", ")}. There are: ${names.join(", ")}`);
    process.exit(1);
}

// Runs in the page: draws the pictures of the files `wanted` and sends each back by its name
async function draw(moments, cards, wanted) {
    const { Woodcut } = await import("/story/engine.js"), { acts, makeMeshes } = await import("/story/acts.js"), { writing } = await import("/story/rings.js");
    const canvas = new OffscreenCanvas(1600, 1000), woodcut = new Woodcut(canvas), meshes = makeMeshes(woodcut);
    woodcut.setText(await writing());
    const frame = (name, [p, t]) => woodcut.render({ ...acts[name]({ g: meshes, p, t, aspect: canvas.width / canvas.height }), dpr: 1.4 });
    // Drawn and copied in one go: a canvas of WebGL keeps its picture until the next turn only
    const copy = (name, moment) => {
        frame(name, moment);
        const picture = new OffscreenCanvas(canvas.width, canvas.height), g = picture.getContext("2d", { alpha: false });
        g.drawImage(canvas, 0, 0);
        return [picture, g];
    };
    const send = async (name, picture, type, quality) => fetch(name, { method: "POST", body: await picture.convertToBlob({ type, quality }) });
    for (const [width, height, shape] of [[1600, 1000, ""], [780, 1490, "-tall"]]) {
        [canvas.width, canvas.height] = [width, height];
        for (const [name, moment] of Object.entries(moments)) if (wanted.includes(`act-${name}${shape}.webp`)) await send(`act-${name}${shape}.webp`, copy(name, moment)[0], "image/webp", .74);
    }

    [canvas.width, canvas.height] = [1200, 630];
    await Promise.all([document.fonts.load("100px Tracy Cut"), document.fonts.load("600 24px Manrope")]);
    for (const [name, { title, about }] of Object.entries(cards)) {
        if (!wanted.includes(name)) continue;
        const [card, g] = copy("log", moments.log);
        g.font = "138px Tracy Cut";
        const size = Math.min(138, 138 * 535 / Math.max(...title.map(line => g.measureText(line).width))); // left of the log
        g.font = `${size}px Tracy Cut`;
        for (const [i, line] of title.entries())
            for (const by of [5, 3, 0]) { g.fillStyle = by ? "#15110f" : "#fdf1d8"; g.fillText(line, 56 + by, 312 - (title.length - 1 - i) * size * .884 + by); }
        g.font = "600 25px Manrope";
        for (const [i, line] of about.entries()) {
            g.fillStyle = "#15110f"; g.fillRect(56, 352 + i * 40, g.measureText(line).width + 24, 41);
            g.fillStyle = "#fdf1d8"; g.fillText(line, 68, 381 + i * 40);
        }
        await send(name, card, "image/jpeg", .88);
    }
}

const types = { js: "text/javascript", woff2: "font/woff2" };
mkdirSync(root + "site/media", { recursive: true });
await runPage(draw, [moments, cards, asked.length ? asked : names], {
    head: `<style>@font-face { font-family: "Tracy Cut"; src: url(/fonts/tracy-cut.woff2) } @font-face { font-family: Manrope; font-weight: 600; src: url(/fonts/manrope-600.woff2) }
        @font-face { font-family: Mono; src: url(/fonts/mono-500.woff2) }</style>`,
    file: path => /^(story|fonts)\/[\w-]+\.\w+$/.test(path) && existsSync(root + "site/" + path) ? [readFileSync(root + "site/" + path), types[path.split(".").at(-1)]] : null,
    sent: (name, bytes) => { writeFileSync(root + "site/media/" + name, bytes); console.log(`site/media/${name} ${Math.round(bytes.length / 1024)} KB`); },
});
