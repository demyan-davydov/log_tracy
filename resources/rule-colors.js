// The color of a text or a mark on a color (contrastText): on a rule's color (its circle in the Filters page), on a checkbox of
// a color of its own. The rows of the log table take the colors of the rules from the backend. Pure,
// so it can be tested with node.
// Tests: tests/js/rule-colors.test.mjs.

// The color of a text or a mark that reads best on `color` (#rrggbb or rgb(), its opacity left out): black or white, the one
// of the higher perceived contrast by APCA 0.1.9, the draft of WCAG 3 (Sciter has no
// contrast-color()). Not the ratio of WCAG 2: it gives black on a red, a green or a blue of
// middle lightness, where white reads better
export function contrastText(color) {
    const channels = color.startsWith("#") ? [1, 3, 5].map(at => parseInt(color.substr(at, 2), 16))
        : color.match(/[\d.]+/g).map(Number);
    const channel = i => (channels[i] / 255) ** 2.4;
    // APCA lifts the luminance of near-black colors
    const lifted = y => y < 0.022 ? y + (0.022 - y) ** 1.414 : y;
    const background = lifted(0.2126729 * channel(0) + 0.7151522 * channel(1) + 0.072175 * channel(2));
    // APCA's contrast of black and of white text, without the scale and offset both have
    const black = background ** 0.56 - lifted(0) ** 0.57;
    const white = 1 - background ** 0.65;
    return black > white ? "#000000" : "#ffffff";
}
