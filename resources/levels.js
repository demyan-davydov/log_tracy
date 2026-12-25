//! The levels of a log for the controls that show or choose them (the rule editor, the block of the levels of File Info, the
// Filters page), without Sciter: tests/js/levels.test.mjs. A range of levels is { from, to } by name, `from` the graver end (a filter's
// min: fatal is 1); on a range slider the least severe level is at the left.
import { tr } from "./i18n/i18n.js";

export const levelNames = ["fatal", "error", "warn", "info", "debug", "verbose"];

const levelsLeftToRight = [...levelNames].reverse();

// The knobs of the slider, [left, right], for the levels of a range
export function knobsOfRange(range) {
    return [levelsLeftToRight.indexOf(range.to), levelsLeftToRight.indexOf(range.from)];
}

// The levels, { from, to }, for the knobs of the slider
export function rangeOfKnobs([left, right]) {
    return { from: levelsLeftToRight[right], to: levelsLeftToRight[left] };
}

// A level as the user sees it, for its name, "none" too; the table has the capital too (source/ui/row_cells.d)
export function levelTitle(name) {
    return name === "none" ? tr("No level") : name[0].toUpperCase() + name.slice(1);
}

// The level at a place of the slider, as the user sees it
export function levelAt(place) {
    return levelTitle(levelsLeftToRight[place]);
}

// Some levels in words, `names` in any order: "Fatal – Warn, Verbose, No level"
export function levelsText(names) {
    const parts = [];
    for (let first = 0; first < levelNames.length; first++) {
        let end = first; // past the levels in a row
        while (end < levelNames.length && names.includes(levelNames[end])) end++;
        const row = levelNames.slice(first, end).map(levelTitle);
        parts.push(...(row.length > 2 ? [`${row[0]} – ${row.at(-1)}`] : row));
        first = end;
    }
    if (names.includes("none")) parts.push(levelTitle("none"));
    return parts.join(", ");
}

// What a RangeSlider (slider.js) of the levels is made with: a place for each of them, all chosen
export const levelSlider = {
    min: 0, max: levelNames.length - 1, step: 1,
    marks: levelNames.map((_, place) => ({ value: place })),
    format: levelAt,
};
