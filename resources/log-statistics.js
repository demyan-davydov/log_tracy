//! What the statistics of the records on the File Info page (statistics-panel.js) shows for backend.statistics: the items of its legends, by level
// and by the values of each column summed up (the app, the ECU, the type of DLT). Without Sciter: tests/js/log-statistics.test.mjs.
import { groupDigits } from "./file-info.js";
import { levelNames, levelTitle } from "./levels.js";
import { noValue, others } from "./legend-choice.js";
import { tr } from "./i18n/i18n.js";

const sumOf = counts => Object.values(counts).reduce((all, count) => all + count, 0);

// The share of `part` in `whole`, whole percent, the fraction dropped (as in the headers of the tables, view-counts.js); "" of no records
function shareText(part, whole) {
    if (!part) return "";
    const percent = Math.floor(part * 100 / whole);
    return percent ? tr("{percent}%", { percent }) : tr("<1%");
}

// An item of a legend, `color` a variable of the theme, `amount` its records and after a comma their share of all of them, none
// of no records. `count` null: how many there are is not known, `note` tells why
function legendItem(key, name, count, whole, color) {
    if (count === null)
        return { key, name, count, amount: "?", note: tr("Too many different values: the records with this one, if any, are counted in Rest"), color };
    const share = shareText(count, whole);
    return { key, name, count, amount: groupDigits(count) + (share && `, ${share}`), color };
}

const longName = 30; // characters

// The name of an item as the legend has room for it: a long one (of DLT v2, up to 255 characters) without its middle, as the names of the
// apps of one system often begin the same. In the script, as `path-ellipsis` of Sciter cuts the end
export function cutName(name) {
    const characters = [...name];
    return characters.length > longName ? `${characters.slice(0, 14).join("")}…${characters.slice(-15).join("")}` : name;
}

// What is shown for backend.statistics: "nothing" for a log with no level, "loading" (a wait, no numbers and nothing to
// choose) while the log is loaded for the first time, "counts" after
export function statisticsView(statistics) {
    if (!statistics) return "nothing";
    return statistics.loadProgress === null ? "counts" : "loading";
}

// How much of the log the counts are of (backend.statistics), "" for all of it, and while they catch up with a log that grew since
// it was counted whole: soon done, a line that comes and goes would only blink
export function stateText({ state, counts }) {
    if (state === "stopped") return tr("Not all records are counted");
    if (state !== "counting") return "";
    const counted = sumOf(counts);
    return counted ? tr("Counting... {count}", { count: groupDigits(counted) }) : tr("Counting...");
}

// The items of the legend of the levels for backend.statistics, `key` the name of the level: from the gravest, then the records with no
// level (named "none" by the backend), if there are any or they are hidden: to be shown again.
// @param choice - LegendChoice of the levels, which has taken the filter told with the counts (take): what is hidden goes by it
// @param shown - the items of the legend as it is seen now, [] for none yet: while a choice waits to be applied, the item of the
//   records with no level doesn't go
export function levelItems({ counts }, choice, shown) {
    const whole = sumOf(counts);
    const kept = choice.changed && shown.some(({ key }) => key === "none");
    return (counts.none || !choice.shows("none") || kept ? [...levelNames, "none"] : levelNames)
        .map(level => legendItem(level, levelTitle(level), counts[level], whole, `level-share-${level}`));
}

// --value-share-1 and on of the themes: in this order neighbours are told apart. More than the values the backend tells by itself
// (mostNamed of ui/log_statistics_json): room for a few chosen by the filter
const colors = 8;

// A value of a column as the user sees it
export const valueTitle = value => value === noValue ? tr("No value") : value;

// The items of the legend of a column. Once the log was counted whole they stand by their records, and keep their places and colors
// from then on: what changes places in a growing log can't be read nor pressed
export class ValueItems {
    constructor() {
        this.reset();
    }

    // The log was opened anew: the places are given again
    reset() {
        this.shown = []; // the items of values, [{ key, count: null if not known, slot: the color, from 1 }]
        this.othersShown = false; // the others have their item
        this.pinned = false; // the places are given: the log was counted whole once
    }

    // @param column - of `columns` of backend.statistics
    // @param counting - the log was never counted whole: the places are by the counts of now
    // @param choice - LegendChoice of the column, which has taken the filter told with `column` (take): the others hidden by it have
    //   their item. While it waits to be applied no item goes, nor are the places given: what was unchecked is seen
    // @returns the items (legendItem): the values, then no value, always, then the others, while there are some or they are hidden
    update(column, counting, choice) {
        const waits = choice.changed;
        this.shown = this.pinned && !counting || waits ? this.placed(column.values, waits)
            : column.values.map(({ value, count }, i) => ({ key: value, count, slot: i + 1 }));
        this.pinned = !counting && (this.pinned || !waits);

        // A value pushed out that keeps its item is told by the backend among the others: what the item shows is taken from them, so no
        // record is counted twice
        const told = new Set(column.values.map(({ value }) => value));
        let othersCount = column.others;
        for (const item of this.shown) {
            if (told.has(item.key) || item.count === null) continue; // one not known is among the others already
            item.count = Math.min(item.count, othersCount);
            othersCount -= item.count;
        }
        this.othersShown = othersCount > 0 || !choice.shows(others) || waits && this.othersShown;

        const whole = column.noValue + column.others + column.values.reduce((all, { count }) => all + (count ?? 0), 0);
        // More values than colors: the last ones look as the others, not as one of the first
        const items = this.shown.map(({ key, count, slot }) =>
            legendItem(key, valueTitle(key), count, whole, slot <= colors ? `value-share-${slot}` : "value-share-others"));
        items.push(legendItem(noValue, valueTitle(noValue), column.noValue, whole, "value-share-none"));
        if (this.othersShown)
            items.push(legendItem(others, tr("Rest"), othersCount, whole, "value-share-others"));
        return items;
    }

    // The items for `values` over those shown: one that stays keeps its place and color, a new one takes those of one that went, or
    // stands at the end. `keeps`: no item goes
    placed(values, keeps) {
        const now = new Map(values.map(({ value, count }) => [value, count]));
        const known = new Set(this.shown.map(({ key }) => key));
        const fresh = values.filter(({ value }) => !known.has(value));
        const items = [];
        for (const item of this.shown) {
            if (now.has(item.key)) items.push({ ...item, count: now.get(item.key) });
            else if (keeps) items.push(item);
            else if (fresh.length) {
                const { value, count } = fresh.shift();
                items.push({ key: value, count, slot: item.slot });
            }
        }
        for (const { value, count } of fresh) {
            let slot = 1;
            while (items.some(item => item.slot === slot)) slot++;
            items.push({ key: value, count, slot });
        }
        return items;
    }
}
