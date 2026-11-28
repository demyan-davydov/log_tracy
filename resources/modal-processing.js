//! While a modal dialog is open the loop of the window doesn't go on, and the documents are not
//! processed: a stream would grow with nobody trimming it. A timer does it meanwhile; what is
//! told to the script goes after the dialog, as ever. The file dialogs of the system run no
//! timer (docs/backlog.md).
//! Sciter-free; tests: tests/js/modal-processing.test.mjs.
import { processDocuments } from "./backend.js";

export const processingPeriod = 250;

// Opens a dialog by `open` and returns what it returns
export function processingWhile(open, timers = globalThis) {
    const timer = timers.setInterval(() => processDocuments(), processingPeriod);
    try {
        return open();
    } finally {
        timers.clearInterval(timer);
    }
}
