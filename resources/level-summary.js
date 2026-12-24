//! What the block of the levels of the File Info page (level-panel.js) shows: the records counted by level and the range of
// levels chosen but not applied yet. Without Sciter: tests/js/level-summary.test.mjs.
import { groupDigits } from "./file-info.js";
import { levelNames, levelTitle } from "./levels.js";
import { tr } from "./i18n/i18n.js";

const everyLevel = { from: levelNames[0], to: levelNames.at(-1) };
const same = (a, b) => a.from === b.from && a.to === b.to;
const sumOf = counts => Object.values(counts).reduce((all, count) => all + count, 0);

// The share of `part` in `whole`, whole percent, the fraction dropped (as in the headers of the tables, view-counts.js); "" of none
function shareText(part, whole) {
    if (!part) return "";
    const percent = Math.floor(part * 100 / whole);
    return percent ? tr("{percent}%", { percent }) : tr("< 1%");
}

// The items of the legend for the counts of backend.levels, [{ level, name, count, amount }]: the levels from the gravest,
// then the records with no level ("none"), if there are any. `name` is as the user sees it, `amount` is the count and its share of the records counted
export function legendItems(counts) {
    const whole = sumOf(counts);
    const item = (level, name) => {
        const count = counts[level], share = shareText(count, whole);
        return { level, name, count, amount: groupDigits(count) + (share && `, ${share}`) };
    };
    const items = levelNames.map(level => item(level, levelTitle(level)));
    return counts.none ? [...items, item("none", tr("No level"))] : items;
}

// How much of the log the counts are of (backend.levels), "" for all of it, and while they catch up with a log that grew since
// it was counted whole: soon done, a line that comes and goes would only blink
export function stateText({ state, counts }) {
    if (state === "stopped") return tr("Not all records are counted");
    if (state !== "counting") return "";
    const counted = sumOf(counts);
    return counted ? tr("Counting... {count}", { count: groupDigits(counted) }) : tr("Counting...");
}

// The range of levels of the slider: the one asked for (the view may still be filtering by it) till the user chooses another, which waits to be applied or
// dropped. A range is { from, to } by name (levels.js)
export class LevelChoice {
    constructor() {
        this.shown = everyLevel; // applied last
        this.chosen = null; // not applied yet; null: none
    }

    // The levels applied are `shown`, null for all of them (backend.levels). Others than before: whoever changed
    // them, the range not applied was chosen over the old ones and goes
    take(shown) {
        const now = shown ?? everyLevel;
        if (same(now, this.shown)) return;
        this.shown = now;
        this.chosen = null;
    }

    // The user moved the slider to `range`
    choose(range) {
        this.chosen = same(range, this.shown) ? null : range;
    }

    // The user takes the choice back
    drop() {
        this.chosen = null;
    }

    // There is something to apply or to drop
    get changed() { return this.chosen !== null; }

    // Where the slider stands
    get range() { return this.chosen ?? this.shown; }

    // The range as backend.showLevels takes it: null for every level
    get filter() { return same(this.range, everyLevel) ? null : this.range; }
}
