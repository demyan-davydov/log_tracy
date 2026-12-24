// How wide a chip of a query is, in the search field and in the list of its history: a text may be a whole message.
// The styles do it (.wide and .long of search-editor.css): such a chip narrows with the room there is. They can't
// compare a text with a length, so the script does.

// Tells the styles whether the chip, by its text, is wider than the least a chip narrows to (.wide), and than the most
// one takes (.long). The two lengths are theirs. By the text only, never by the room: it is called when the text is
// drawn or changed, not as the window is resized
// @param chipElement - in the document: one out of it has no size to measure
export function markChipWidth(chipElement) {
    const { state, style, classList } = chipElement;
    const width = state.contentWidths()[1];
    const isOver = name => width > state.pixelsIn(String(style.variable(name)));
    classList.toggle("wide", isOver("chip-width-least"));
    classList.toggle("long", isOver("chip-width-most"));
}
