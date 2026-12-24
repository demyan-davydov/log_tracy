// How wide a like chip may be, in the search field and in the list of its history: its text may be a whole message.
// The styles do the rest (.like-chip of search-editor.css): the chip narrows with the room there is.

const cap = "45em"; // as the max-width of .like-chip.long

// Tells the styles whether the text of the chip is longer than the cap. By the text only, never by the room: it is
// called when the text is drawn or changed, not as the window is resized
export function markLongText(chip) {
    chip.classList.toggle("long", chip.state.contentWidths()[1] > chip.state.pixelsIn(cap));
}
