// The project's web page is written once for each language (site/index.html, site/de.html). The pages say the same in words
// of their own; the rest is the same in both, and that is checked here: the elements, the links, the code and commands quoted,
// the scripts of the head, the facts told to search engines. Then of each page: it names its own address and every language,
// the files it shows are there, the button of a film has its texts, and the display face has every letter set in it.
// A sentence reworded in one page only is not seen.
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { test } from "node:test";
import { brotliDecompressSync } from "node:zlib";

const site = new URL("../../site/", import.meta.url), address = "https://demyan-davydov.github.io/log_tracy/";
const read = (name) => existsSync(new URL(name, site)) ? readFileSync(new URL(name, site), "utf8") : "";
const english = read("index.html");
const translations = { "de.html": read("de.html") };

const bodyOf = (page) => page.slice(page.indexOf("<body>"));
const attributesOf = (tag) => Object.fromEntries([...tag.matchAll(/([\w-]+)="([^"]*)"/g)].map(([, name, value]) => [name, value]));

// The elements of a page in their order with what the styles and scripts go by. Left out: what a sentence may place as its
// language wants (b, code, br, a link: compared by linksOf) and where a caption stands in its picture
function skeletonOf(page) {
    const out = [];
    for (const [tag, name] of bodyOf(page).matchAll(/<(\/?[a-z][a-z0-9]*)\b[^>]*>/g)) {
        if (/^\/?(b|code|br|a)$/.test(name))
            continue;
        const { id, class: classes, src, srcset, media, width, height, style, ...rest } = attributesOf(tag);
        const data = Object.entries(rest).filter(([key]) => /^data-(act|from|to)$/.test(key));
        const kept = { id, classes, src, srcset, media, width, height, style: classes?.startsWith("caption") ? undefined : style, ...Object.fromEntries(data) };
        out.push(name + JSON.stringify(kept));
    }
    return out;
}
// The code and commands a page quotes; an example of a message in a chip is no code
const codeOf = (page) => [...bodyOf(page).matchAll(/<code>([\s\S]*?)<\/code>/g)].map((m) => m[1].replace(/\s+/g, " ")).sort();
// What the head loads and runs, but for the data of search engines
const headScriptsOf = (page) => [...page.slice(0, page.indexOf("<body>")).matchAll(/<script(?! type="application)[^>]*>[\s\S]*?<\/script>|<link rel="(?:stylesheet|preload|icon)"[^>]*>/g)].map((m) => m[0]);
// What a page tells search engines of the program; null: nothing
const programOf = (page) => JSON.parse(page.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)?.[1] ?? "null");
const linksOf = (page) => [...bodyOf(page).matchAll(/<a\b[^>]*href="([^"]*)"/g)].map((m) => m[1]).sort();
const metaOf = (page, name) => page.match(new RegExp(`<meta (?:name|property)="${name}" content="([^"]*)"`))?.[1];

for (const [name, page] of Object.entries(translations)) {
    test(`${name}: built as the English page`, () => {
        assert.deepEqual(skeletonOf(page), skeletonOf(english));
    });
    test(`${name}: links to where the English page does`, () => {
        assert.deepEqual(linksOf(page), linksOf(english));
    });
    test(`${name}: quotes the same code and commands`, () => {
        assert.deepEqual(codeOf(page), codeOf(english));
    });
    test(`${name}: loads and runs the same in its head`, () => {
        assert.deepEqual(headScriptsOf(page), headScriptsOf(english));
    });
    test(`${name}: tells search engines the same facts, in its own words`, () => {
        const { description, keywords, featureList, url, image, ...facts } = programOf(page);
        const { description: d, keywords: k, featureList: features, url: u, image: i, ...expected } = programOf(english);
        assert.deepEqual(facts, expected);
        assert.equal(featureList.length, features.length);
        assert.ok(description && keywords && description !== d && keywords !== k);
        assert.equal(url, metaOf(page, "og:url"));
        assert.equal(image, metaOf(page, "og:image"));
    });
    test(`${name}: has a title and a description of its own for search engines`, () => {
        const titleOf = (text) => text.match(/<title>([^<]+)<\/title>/)?.[1];
        assert.ok(titleOf(page) && metaOf(page, "description"));
        assert.notEqual(titleOf(page), titleOf(english));
        assert.notEqual(metaOf(page, "description"), metaOf(english, "description"));
    });
}

// Search engines take the pages for one in different languages only if each names all of them, itself too
const addressOf = (name) => address + (name === "index.html" ? "" : name);
const languageOf = (name) => name === "index.html" ? "en" : name.split(".")[0];
const pages = { "index.html": english, ...translations };
const alternates = Object.fromEntries([...Object.keys(pages).map((name) => [languageOf(name), addressOf(name)]), ["x-default", address]]);

for (const [name, page] of Object.entries(pages)) {
    test(`${name}: names its language, itself as its address and the page in every language`, () => {
        assert.equal(page.match(/<html lang="([^"]*)"/)?.[1], languageOf(name));
        assert.equal(page.match(/<link rel="canonical" href="([^"]*)"/)?.[1], addressOf(name));
        assert.equal(metaOf(page, "og:url"), addressOf(name));
        const named = [...page.matchAll(/<link rel="alternate" hreflang="([^"]*)" href="([^"]*)"/g)].map((m) => [m[1], m[2]]);
        assert.deepEqual(Object.fromEntries(named), alternates);
        assert.equal(metaOf(page, "og:locale")?.split("_")[0], languageOf(name));
        const others = [...page.matchAll(/<meta property="og:locale:alternate" content="([^"_]*)/g)].map((m) => m[1]);
        assert.deepEqual(others.sort(), Object.keys(pages).map(languageOf).filter((language) => language !== languageOf(name)).sort());
    });
    test(`${name}: every file it shows is in site/`, () => {
        const files = [...page.matchAll(/(?:src|srcset|href)="([^"#:]+)"/g)].map((m) => m[1]);
        const pictures = [...page.matchAll(new RegExp(`${address}(media/[^"]+)`, "g"))].map((m) => m[1]);
        assert.ok(files.length && pictures.length);
        assert.deepEqual([...files, ...pictures].filter((file) => !existsSync(new URL(file, site))), []);
    });
    test(`${name}: every picture says what it shows, or that it is there for looks`, () => {
        const pictures = [...bodyOf(page).matchAll(/<img\b[^>]*>/g)].map((m) => attributesOf(m[0]));
        assert.ok(pictures.length);
        assert.deepEqual(pictures.filter(({ alt, src }) => !alt && src !== "hat.svg").map(({ src }) => src), []);
    });
    test(`${name}: the texts of the film's button are in the page`, () => {
        const { "data-play": play, "data-pause": pause } = attributesOf(page.match(/<main\b[^>]*>/)?.[0] ?? "");
        assert.ok(play && pause);
    });
    test(`${name}: the display face has every letter set in it`, () => {
        const has = charactersOf(readFileSync(new URL("fonts/tracy-cut.woff2", site)));
        const texts = textsInDisplayFace(page);
        assert.ok(texts.length);
        assert.deepEqual([...new Set(texts.join(""))].filter((c) => !has.has(c.codePointAt(0))), []);
    });
}

// What is set in the display face, by the elements style.css gives `var(--cut)` (the name of the program aside)
function textsInDisplayFace(page) {
    const elements = page.matchAll(/<(h[123])\b[^>]*>([\s\S]*?)<\/\1>|<(p|a) class="(?:caption|button)[ "][^>]*>([\s\S]*?)<\/\3>/g);
    return [...elements].map((m) => (m[2] ?? m[4]).replace(/<small>[\s\S]*?<\/small>|<[^>]+>/g, "").replace(/\s+/g, " "));
}

// The characters a WOFF2 of scripts/utils/site-font/make.mjs has: a known tag for each table, a cmap of format 4
function charactersOf(file) {
    let at = 48, start = 0, cmap = null;
    for (let i = 0; i < file.readUInt16BE(12); ++i) {
        const tag = file[at++] & 63;
        let length = 0, byte;
        do { byte = file[at++]; length = length * 128 + (byte & 127); } while (byte & 128);
        if (tag === 0)
            cmap = [start, length];
        start += length;
    }
    const table = brotliDecompressSync(file.subarray(at, at + file.readUInt32BE(20))).subarray(cmap[0], cmap[0] + cmap[1]);
    const map = table.subarray(table.readUInt32BE(8)), count = map.readUInt16BE(6) / 2, characters = new Set();
    for (let i = 0; i < count - 1; ++i) // the last one closes the table
        for (let c = map.readUInt16BE(16 + count * 2 + i * 2); c <= map.readUInt16BE(14 + i * 2); ++c)
            characters.add(c);
    return characters;
}
