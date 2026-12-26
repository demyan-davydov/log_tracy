// A long name without its middle, for a place with no room for the whole. Sciter-free; tests: tests/js/log-statistics.test.mjs,
// tests/js/file-drop.test.mjs.

// `name` in `most` characters at most: a longer one keeps its beginning and its end (the extension of a file), "…" between
export function cutMiddle(name, most) {
    const characters = [...name];
    if (characters.length <= most) return name;
    const head = Math.floor((most - 1) / 2);
    return `${characters.slice(0, head).join("")}…${characters.slice(head + 1 - most).join("")}`;
}
