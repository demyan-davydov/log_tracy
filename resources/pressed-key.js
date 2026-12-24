// Which key a press is, for the handlers of keydown. Free of Sciter: tests/js.

// @param evt - of keydown
// @returns its code (KeyboardEvent.code), "Enter" for the Enter of the numeric keypad: a key of its own to Sciter, one key
//   to the user
export function pressedKey(evt) {
    return evt.code === "NumpadEnter" ? "Enter" : evt.code;
}
