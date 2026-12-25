// The search query: a list of chips, each a text or a regex over the payload with
// its own case flag, and its text form for the clipboard. A chip joined with the
// one before it (`withPrevious`) must be found together with it (AND); the groups
// so joined are alternatives (OR).
// Pure, so it can be tested with node. Tests: tests/js/search-query.test.mjs.
// Story: docs/stories/advanced-search.md.

// The start of a query in the clipboard: a text without it is pasted as text
export const queryPrefix = "log-tracy-search:";

// The kinds of a chip, how its text is looked for: "text" as it is, "regex" a regular expression, "like" the
// messages like it but for their numbers (ChipKind of log_core/search_filter); the case of a like chip always counts,
// it has no flag
// @returns a chip; a new one is text and ignores case. `withPrevious` (joined with
// the chip before it: AND) is there only when true.
export function makeChip(text, { kind = "text", matchCase = false, withPrevious = false } = {}) {
    return withPrevious ? { text, kind, matchCase, withPrevious } : { text, kind, matchCase };
}

// The word before the text of a like chip in the text form: like "Retry 3 of 5"
const likeWord = "like";

const quoted = text => `"${text.replace(/[\\"]/g, c => "\\" + c)}"`;

// A text in quotes escapes '"' and '\'; a regex between slashes escapes a bare '/'
// and keeps its own escapes as they are. A lone '\' at the end of a regex (it is being typed: no
// regex yet) goes after the closing slash, which it would escape: `/a/\`.
function formatChip(chip) {
    if (chip.kind === "like") return `${likeWord} ${quoted(chip.text)}`;
    let body;
    let end = "";
    if (chip.kind === "regex") {
        body = "";
        for (let i = 0; i < chip.text.length; i++) {
            const c = chip.text[i];
            if (c === "\\" && i + 1 < chip.text.length)
                body += c + chip.text[++i];
            else if (c === "\\")
                end = c;
            else
                body += c === "/" ? "\\/" : c;
        }
        body = `/${body}/${end}`;
    } else {
        body = quoted(chip.text);
    }
    return chip.matchCase ? body : body + "i";
}

// @returns the text form of the chips, starting with queryPrefix: "&" before a
// chip joined with the previous one, "|" before any other
export function formatQuery(chips) {
    const join = (chip, i) => i === 0 ? "" : chip.withPrevious ? " & " : " | ";
    return chips.length ? `${queryPrefix} ${chips.map((chip, i) => join(chip, i) + formatChip(chip)).join("")}`
        : queryPrefix;
}

// Reads the chip at `pos`. @returns {chip, end} or null
function parseChip(text, pos) {
    const isLike = text.startsWith(likeWord, pos);
    if (isLike) {
        pos += likeWord.length;
        while (text[pos] === " ") pos++;
        if (text[pos] !== '"') return null;
    }
    const open = text[pos];
    if (open !== '"' && open !== "/") return null;
    const isRegex = open === "/";
    let body = "";
    let i = pos + 1;
    for (; ; i++) {
        if (i >= text.length) return null; // not closed
        const c = text[i];
        if (c === open) break;
        if (c !== "\\") { body += c; continue; }
        const next = text[++i];
        if (next === undefined) return null;
        if (isRegex)
            body += next === "/" ? "/" : "\\" + next; // \/ is the same as / for a regex
        else if (next === '"' || next === "\\")
            body += next;
        else
            return null;
    }
    i++;
    if (isRegex && text[i] === "\\") {
        body += "\\";
        i++;
    }
    if (isLike) return { chip: makeChip(body, { kind: "like" }), end: i };
    const matchCase = text[i] !== "i";
    if (!matchCase) i++;
    return { chip: makeChip(body, { kind: isRegex ? "regex" : "text", matchCase }), end: i };
}

// @returns the chips of a text form, or null if `text` is not a query
export function parseQuery(text) {
    const isSpace = c => c === " " || c === "\t" || c === "\r" || c === "\n";
    const skipSpaces = i => { while (i < text.length && isSpace(text[i])) i++; return i; };

    let pos = skipSpaces(0);
    if (!text.startsWith(queryPrefix, pos)) return null;
    pos = skipSpaces(pos + queryPrefix.length);

    const chips = [];
    while (pos < text.length) {
        let withPrevious = false;
        if (chips.length) {
            if (text[pos] !== "|" && text[pos] !== "&") return null;
            withPrevious = text[pos] === "&";
            pos = skipSpaces(pos + 1);
        }
        const read = parseChip(text, pos);
        if (!read) return null;
        chips.push(withPrevious ? { ...read.chip, withPrevious } : read.chip);
        pos = skipSpaces(read.end);
    }
    return chips;
}

// The most characters of plain text a paste puts into a chip: pasting a whole
// log is a mistake, a notice tells the text was truncated (search-bar.js)
export const pasteLimit = 200;

// Plain text pasted into the search editor (not a query), as {text, truncated}:
// one line, at most pasteLimit characters; `truncated` if it was longer. Into a
// regex chip it isn't truncated: long patterns are real, and a piece of a log pasted
// into a regex shows itself anyway, as an invalid one mostly. Nor into a like
// chip: it is a whole message, a part of it would find none.
export function pastedText(text, { kind = "text" } = {}) {
    const line = text.replace(/\r\n|\r|\n/g, " ");
    if (kind !== "text") return { text: line, truncated: false };
    const chars = [...line]; // by characters: a surrogate pair is never cut in two
    const truncated = chars.length > pasteLimit;
    return { text: truncated ? chars.slice(0, pasteLimit).join("") : line, truncated };
}
