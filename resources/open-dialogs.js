// Whether a dialog of the window is open: a modal one or that of the system for a file. Told by platform.js, which opens
// them all. Sciter-free; tests: tests/js/open-dialogs.test.mjs.

let dialogs = 0; // open now, one over another

// Opens a dialog by `open` and returns what it returns; dialogOpen() is true meanwhile
export function whileDialog(open) {
    dialogs++;
    try {
        return open();
    } finally {
        dialogs--;
    }
}

export const dialogOpen = () => dialogs > 0;
