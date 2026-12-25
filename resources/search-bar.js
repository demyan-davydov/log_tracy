// The search bar of a document panel (the toolbar of its search page): the
// chips of the query being edited, the search the results were found by, the
// mark of a query not searched yet, the message of the last run and the notice
// of a text truncated by a paste.

import { SearchEditor } from "search-editor.js";
import { makeChip, pasteLimit } from "search-query.js";
import { showMessagePlate } from "notice-plate.js";
import * as backend from "backend.js";
import { keptSearch, noSearch, rerunSearch, runSearch, searchActive, searchPending } from "pane-commands.js";
import { trn } from "i18n/i18n.js";

export class SearchBar {
    // @param root - the element of the bar (.search-bar of the search page), its events bound here
    // @param docId - the id of the document in the backend
    // @param setActive - setActive(active): whether a query is run (searchActive)
    // @param noticeArea - the element its notices are shown in the middle of (showMessagePlate)
    constructor(root, docId, setActive, noticeArea) {
        this.root = root;
        this.docId = docId;
        this.setActive = setActive;
        // The search committed last (pane-commands.js): the results were found by it, or will be once it runs (one that
        // waits for the sort; a Cancel of it puts back the one kept, restoreKept)
        this.search = noSearch;
        this.editor = new SearchEditor(root.$(".chip-search"), {
            checkRegex: (pattern, matchCase) => backend.checkRegex(pattern, matchCase),
            likeValues: text => backend.likeValues(text),
            onEdited: () => this.updatePending(),
            onCommit: () => this.run(),
            onPasteTruncated: () => showMessagePlate(noticeArea,
                trn("The text was cut to {n} character", "The text was cut to {n} characters", pasteLimit)),
            pastQueries: {
                button: root.$(".btn-chip-history"),
                queries: () => backend.searchHistory(this.docId),
                setPinned: (query, pinned) => backend.setSearchPinned(this.docId, query, pinned),
                remove: query => backend.removeSearch(this.docId, query),
            },
            frame: root.$(".search-field"),
        });
        this.updatePending();
        root.on("click", ".btn-chip-search", () => {
            this.editor.closeChip();
            this.run();
        });
    }

    // Runs the search for the chips of the editor (Enter, the Search button),
    // see runSearch
    run() {
        const editor = this.editor;
        this.show(runSearch(this.search, editor.searchChips(), () => editor.searchChipColors(),
            () => editor.firstError(), chips => backend.startChipSearch(this.docId, chips)));
    }

    // Searches the messages like one, of the text `text` (backend.likeText): the query is replaced, an undo step brings
    // it back
    findLike(text) {
        this.editor.replaceQuery([makeChip(text, { kind: "like" })]);
        this.run();
    }

    // The document was opened anew over the same log (its first bytes told another format):
    // the query it was searched by runs again, what is typed meanwhile stays typed
    rerun() {
        this.show(rerunSearch(this.search, chips => backend.startChipSearch(this.docId, chips)));
    }

    // Takes up the outcome of a run ({ search, message })
    show(run) {
        this.search = run.search;
        const message = this.root.$(".chip-search-message");
        message.innerText = run.message;
        // Not by :empty, which Sciter doesn't re-evaluate when the text changes
        message.style.display = run.message ? "" : "none";
        this.updatePending();
        this.setActive(searchActive(this.search));
    }

    // The search committed last was dropped while it waited for the sort (Cancel): the results are those of the search
    // the document kept, whose chips (`kept`, as backend.cancelSearchView gives them) the editor shows again in their
    // colors (the view as the bar says, the user's rule)
    restoreKept(kept) {
        const { search, chips } = keptSearch(kept);
        this.editor.setChips(chips);
        this.show({ search, message: "" });
    }

    // The document was reopened (Retry): it has no search yet
    reset() {
        this.search = noSearch;
        this.updatePending();
        this.setActive(false);
    }

    // Marks the query as not searched yet when it differs from the search shown
    updatePending() {
        const pending = searchPending(this.search, this.editor.searchChips());
        this.root.$(".chip-search-toolbar").classList.toggle("pending", pending);
        this.root.$(".btn-chip-search").classList.toggle("primary", pending);
    }

    destroy() {
        this.editor.destroy();
    }
}
