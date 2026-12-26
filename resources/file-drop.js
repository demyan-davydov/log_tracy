// The files dragged from the system over the window: which of what is dragged can be opened.
// Sciter-free; tests: tests/js/file-drop.test.mjs.

// One drag at a time: asked by accepts() while it goes on, its files are given by take() at the drop
export class FileDrop {
    #isFile;
    #blocked;
    #dragged = null; // the paths of the drag asked about last, as one text; null: no files
    #files = []; // those of them that can be opened

    // isFile(path): whether it is a file, not a folder (asks the disk); blocked(): nothing is taken now (a dialog is open)
    constructor({ isFile, blocked }) {
        this.#isFile = isFile;
        this.#blocked = blocked;
    }

    // Whether the window takes what is dragged: `detail` of the event of Sciter, { dataType, data }, `data` of files being
    // a path or a list of them. Asked many times a drag: the disk is asked once for the same files
    accepts(detail) {
        const paths = detail?.dataType === "file" && detail.data && !this.#blocked() ? [detail.data].flat() : [];
        const dragged = paths.length ? JSON.stringify(paths) : null;
        if (dragged !== this.#dragged) {
            this.#dragged = dragged;
            this.#files = paths.filter(path => this.#isFile(path));
        }
        return this.#files.length > 0;
    }

    // The files to open, in the order given; the drag is over (dropped or gone) and they are forgotten
    take() {
        const files = this.#files;
        this.#dragged = null;
        this.#files = [];
        return files;
    }
}
