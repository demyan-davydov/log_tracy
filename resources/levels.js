//! The levels of a log for the controls that show or choose them (the rule editor, the block of the levels of File Info),
// without Sciter: tests/js/levels.test.mjs. A range of levels is { from, to } by name, `from` the graver end (a filter's
// min: fatal is 1); on a range slider the least severe level is at the left.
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

// A level as the user sees it, for its name; the table has the capital too (source/ui/row_cells.d)
export function levelTitle(name) {
    return name[0].toUpperCase() + name.slice(1);
}

// The level at a place of the slider, as the user sees it
export function levelAt(place) {
    return levelTitle(levelsLeftToRight[place]);
}

// What a RangeSlider (slider.js) of the levels is made with: a place for each of them, all chosen
export const levelSlider = {
    min: 0, max: levelNames.length - 1, step: 1,
    marks: levelNames.map((_, place) => ({ value: place })),
    format: levelAt,
};
