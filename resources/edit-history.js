// Undo and redo for an editor of immutable states (the chip search editor):
// the editor records the state before each change; changes of the same kind in
// a row (typing in one chip, deleting in it) are one step. Pure, so it can be tested with node.
// Tests: tests/js/edit-history.test.mjs. Story: docs/stories/advanced-search.md.

// The kind of the steps of typing in the field (chip) `field`. For `record` of a change that is no edit of its
// text, but the typing goes on from it: a letter typed between chips makes a chip
export const typingIn = field => `type ${field}`;

export class EditHistory {
    // @param limit - the most steps kept for undo
    constructor(limit = 100) {
        this.limit = limit;
        this.past = [];
        this.future = [];
        this.lastKind = null; // the kind of the step recorded last, null after a break
    }

    // Records the state before a change.
    // @param kind - changes of the same kind in a row are merged into one step
    record(before, kind = null) {
        this.future = [];
        if (kind !== null && kind === this.lastKind) return; // the step already has its start
        this.lastKind = kind;
        this.past.push(before);
        if (this.past.length > this.limit) this.past.shift();
    }

    // Records the state before a change the user made to the text of `field`, from `was` to `now`. The step is
    // told by the texts alone, a selection isn't known here:
    // - only added: typing, one step in a row;
    // - one character (UTF-16 unit) removed, none added: a letter deleted, one step in a row;
    // - more removed at once (a selection, a word), or some replaced: a new step, which the typing after it goes
    //   on. Merged with the typing before it, what it removed could never be brought back; and typing over a
    //   selection comes from Sciter as two changes, the selection deleted and the letter
    recordText(before, field, was, now) {
        const shorter = Math.min(was.length, now.length);
        let head = 0, tail = 0; // what both have at their start and at their end
        while (head < shorter && was[head] === now[head]) head++;
        while (tail < shorter - head && was[was.length - 1 - tail] === now[now.length - 1 - tail]) tail++;
        const removed = was.length - head - tail, added = now.length - head - tail;
        const letterDeleted = removed === 1 && added === 0;
        if (removed > 0 && !letterDeleted) this.breakMerge();
        this.record(before, letterDeleted ? `delete ${field}` : typingIn(field));
    }

    // The next change starts a new step, whatever its kind
    breakMerge() {
        this.lastKind = null;
    }

    // @param current - the state now, to be redone
    // @returns the state to go back to, or null if there is nothing to undo
    undo(current) {
        this.lastKind = null;
        if (this.past.length === 0) return null;
        this.future.push(current);
        return this.past.pop();
    }

    // @param current - the state now, to be undone again
    // @returns the state to go forth to, or null if there is nothing to redo
    redo(current) {
        this.lastKind = null;
        if (this.future.length === 0) return null;
        this.past.push(current);
        return this.future.pop();
    }
}
