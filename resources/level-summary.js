//! What the block of the levels of the File Info page (level-panel.js) shows: the records counted by level and the
// levels the user hides, not applied yet too. Without Sciter: tests/js/level-summary.test.mjs.
import { groupDigits } from "./file-info.js";
import { levelNames, levelTitle } from "./levels.js";
import { tr } from "./i18n/i18n.js";

const inOrder = names => [...levelNames, "none"].filter(name => names.includes(name)); // of the legend
const same = (a, b) => a.join() === b.join(); // both in order
const sumOf = counts => Object.values(counts).reduce((all, count) => all + count, 0);

// The share of `part` in `whole`, whole percent, the fraction dropped (as in the headers of the tables, view-counts.js); "" of none
function shareText(part, whole) {
    if (!part) return "";
    const percent = Math.floor(part * 100 / whole);
    return percent ? tr("{percent}%", { percent }) : tr("< 1%");
}

// What the block shows for backend.levels: "none" for a log with no level, "loading" (a wait, no numbers and nothing to
// choose) while the log is loaded for the first time, "levels" after
export function blockView(levels) {
    if (!levels) return "none";
    return levels.loadProgress === null ? "levels" : "loading";
}

// The items of the legend for backend.levels, [{ level, name, count, amount }]: the levels from the gravest,
// then the records with no level ("none"), if there are any or they are
// hidden: to be shown again. `name` is as the user sees it, `amount` is the count and its share of the records counted
export function legendItems({ counts, hidden }) {
    const whole = sumOf(counts);
    const item = level => {
        const count = counts[level], share = shareText(count, whole);
        return { level, name: levelTitle(level), count, amount: groupDigits(count) + (share && `, ${share}`) };
    };
    return (counts.none || hidden.includes("none") ? [...levelNames, "none"] : levelNames).map(item);
}

// How much of the log the counts are of (backend.levels), "" for all of it, and while they catch up with a log that grew since
// it was counted whole: soon done, a line that comes and goes would only blink
export function stateText({ state, counts }) {
    if (state === "stopped") return tr("Not all records are counted");
    if (state !== "counting") return "";
    const counted = sumOf(counts);
    return counted ? tr("Counting... {count}", { count: groupDigits(counted) }) : tr("Counting...");
}

// The levels hidden, by name: those asked to be last (the view may still be filtering by them) till the user chooses others,
// which wait to be applied or dropped
export class LevelChoice {
    constructor() {
        this.applied = [];
        this.chosen = null; // not applied yet; null: none
    }

    // The levels asked to be hidden last are `hidden` (backend.levels). Others than before: whoever changed them, the choice not
    // applied was made over the old ones and goes
    take(hidden) {
        const now = inOrder(hidden);
        if (same(now, this.applied)) return;
        this.applied = now;
        this.chosen = null;
    }

    // The user shows or hides a level
    setShown(level, shown) {
        const others = this.hidden.filter(name => name !== level);
        const hidden = inOrder(shown ? others : [...others, level]);
        this.chosen = same(hidden, this.applied) ? null : hidden;
    }

    // The user takes the choice back
    drop() {
        this.chosen = null;
    }

    // There is something to apply or to drop
    get changed() { return this.chosen !== null; }

    // As the checkboxes stand, in the order of the legend
    get hidden() { return this.chosen ?? this.applied; }
}
