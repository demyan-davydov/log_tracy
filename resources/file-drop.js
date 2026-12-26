// The files dragged from the system over the window: which of what is dragged is opened, and what is said of a drop: the
// files left out and those that failed.
// Sciter-free; tests: tests/js/file-drop.test.mjs.
import { cutMiddle } from "./cut-middle.js";
import { trn } from "./i18n/i18n.js";
import { failureNote } from "./new-tab.js";

// The most files one drop opens, the first ones
export const maxDropped = 10;

// How long a refusal holds for the same files, not to ask the disk at each move: this, or so many times what the disk took
// to answer, if longer (many folders of a slow disk)
const refusalMs = 1000;
const refusalTimes = 10;

// The drag that goes on over the window, one at a time: remembered by accepts(), over by dropped() or left()
export class FileDrop {
    #isFile;
    #blocked;
    #now;
    #asked = null; // the paths the disk was asked about last, as one text
    #refusedTill = 0; // the disk is asked again after it
    #paths = []; // of the drag that goes on; none if there is no file among them

    // isFile(path): whether it is a file, not a folder (asks the disk); blocked(): nothing is taken now (a dialog is open);
    // now(): ms
    constructor({ isFile, blocked, now = Date.now }) {
        this.#isFile = isFile;
        this.#blocked = blocked;
        this.#now = now;
    }

    // Whether the window takes what is dragged now: there is a file in it. Remembered for dropped(). `detail` is of the event
    // of Sciter: { dataType, data }, `data` of files being a path or a list of them; one that doesn't say what is dragged is
    // of the drag remembered. Asked at each move: the disk is asked once for the same files, till the first file among them
    accepts(detail) {
        if (this.#blocked()) return false;
        if (detail?.dataType) this.#remember(detail);
        return this.#paths.length > 0;
    }

    // Dropped, `detail` as of accepts(): all the paths, in the order given, folders among them (filesToOpen() chooses: it
    // asks the disk about each, too long for the handler of a drop). None if the window doesn't take them. The drag is over
    dropped(detail) {
        const paths = this.accepts(detail) ? this.#paths : [];
        this.left();
        return paths;
    }

    // The drag left the window or was cancelled
    left() {
        this.#asked = null;
        this.#paths = [];
    }

    #remember({ dataType, data }) {
        const paths = dataType === "file" && data ? [data].flat() : [];
        if (dataType === "file" && !paths.length) return; // files, but not said which: those of the drag that goes on
        const asked = JSON.stringify(paths);
        const start = this.#now();
        if (asked === this.#asked && (this.#paths.length || start < this.#refusedTill)) return;
        this.#asked = asked;
        this.#paths = paths.some(path => this.#isFile(path)) ? paths : [];
        const answered = this.#now();
        this.#refusedTill = answered + Math.max(refusalMs, refusalTimes * (answered - start));
    }
}

// Of the `paths` dropped: { files, total }, the files to open, maxDropped at most, and how many files there are, folders not
// counted. isFile as of FileDrop, asked about each path
export function filesToOpen(paths, isFile) {
    const files = paths.filter(path => isFile(path));
    return { files: files.slice(0, maxDropped), total: files.length };
}

// A plate has no scroll:
const maxNamed = 5; // failures said by name
const longestName = 50; // characters of a name

// What came of a drop: `results` of backend.openFile for each file taken, of the `total` dropped. Returns { text, failure }:
// `text` is a line that some files were left out, then the files that failed, each with its reason ("": nothing to say); an
// archive only begins to be read, a failure of it is told later as ever. `failure`: the last one, for the start screen;
// null if none failed or a tab is shown (an archive has none yet)
export function dropOutcome(results, total) {
    const failures = results.filter(result => result.failure).map(result => result.failure);
    const lines = failures.slice(0, maxNamed).map(failure => `${cutMiddle(failure.name, longestName)}: ${failureNote(failure)}`);
    if (results.length < total)
        lines.unshift(trn("The first {n} file of {total} was taken", "The first {n} files of {total} were taken", results.length, { total }));
    const unnamed = failures.length - maxNamed;
    if (unnamed > 0) lines.push(trn("And {n} more file failed to open", "And {n} more files failed to open", unnamed));
    const tabShown = results.some(result => !result.failure && !result.listing);
    return { text: lines.join("\n"), failure: tabShown ? null : failures.at(-1) ?? null };
}
