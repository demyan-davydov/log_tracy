// One notice at a time, whatever shows it: a popup by an element (notice.js) or a plate in the middle of the window or of
// a table (notice-plate.js). A new one removes the one shown. Sciter-free; tests: tests/js/notice-turn.test.mjs.

let shown = null; // { remove } of the notice shown, null if none

// Removes the notice shown at once and takes its place for a new one, which the caller puts on the screen. `remove` takes
// the new one off the screen: it is called once, by the next notice or by the function returned, which hides the notice
// and does nothing once it is gone
export function takeTurn(remove) {
    const previous = shown;
    const mine = { remove };
    shown = mine; // first: what `previous` does when it goes finds the turn taken
    previous?.remove();
    return () => {
        if (shown !== mine) return;
        shown = null;
        remove();
    };
}

const heldStep = 250; // how often a notice that can be held looks whether it is (ms)

// A notice that holds for a while, fades and goes; shown again while it is seen, it is updated in place
export class FadingNotice {
    // @param view - its look: render(content) makes it or updates it, in full view; fade() begins the fading; remove()
    //   takes it off the screen
    // @param fadeMs - how long the fading of the view lasts
    // @param held - held(): whether something is over the notice now (a dialog): it doesn't go meanwhile, and then holds its
    //   whole time anew. null: never
    constructor(view, fadeMs, held = null) {
        this.view = view;
        this.fadeMs = fadeMs;
        this.held = held;
        this.timer = 0;
        this.end = null; // hides it (takeTurn) while it is shown
        this.gone = null; // onGone of the last show
    }

    // Shows `content` (what the view's render takes) for `ms`, then fades. `onGone` is called once the notice is off the
    // screen, however it goes; of the calls that updated one notice, only the last one's
    show(content, ms, onGone = null) {
        clearTimeout(this.timer);
        this.end ??= takeTurn(() => this.removed());
        this.gone = onGone;
        this.view.render(content);
        this.wait(ms, ms);
    }

    // Fades after `left` ms; held meanwhile, it waits the whole time `ms` anew. Called by show() alone
    wait(ms, left) {
        const step = this.held ? Math.min(left, heldStep) : left;
        this.timer = setTimeout(() => {
            if (this.held?.()) return this.wait(ms, ms);
            if (left > step) return this.wait(ms, left - step);
            this.view.fade();
            this.timer = setTimeout(() => this.hide(), this.fadeMs);
        }, step);
    }

    // Takes it away at once, if it is shown
    hide() {
        this.end?.();
    }

    // Its turn is over: called by takeTurn alone. To take the notice away, hide()
    removed() {
        clearTimeout(this.timer);
        this.end = null;
        this.view.remove();
        this.gone?.();
    }
}
