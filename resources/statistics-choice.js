//! What the user chooses to see by one legend of the statistics on the File Info page (statistics-panel.js), not applied yet too: some
// levels, or some values of a column. Without Sciter: tests/js/statistics-choice.test.mjs.

// The keys of the items of a legend that are no value of their own: a record with no value (as the backend writes it), and all the
// values not told by name (no value has this text)
export const noValue = "";
export const others = "\0";

// The items hidden, or the only ones shown once the others are hidden, as a filter { hidden: [...] }, { only: [...] } or {}: those
// asked last (the view may still be filtering by them) till the user chooses, then those wait to be applied or dropped
export class StatisticsChoice {
    constructor() {
        this.applied = stateOf({});
        this.chosen = null; // not applied yet; null: nothing waits
    }

    // The filter asked last. Another than before, whoever changed it: the choice made over the old one goes
    take(filter) {
        const now = stateOf(filter);
        if (same(now, this.applied)) return;
        this.applied = now;
        this.chosen = null;
    }

    get now() { return this.chosen ?? this.applied; }

    // There is something to apply or to drop
    get changed() { return this.chosen !== null; }

    // The item of the legend is shown by the choice, by its key
    shows(key) {
        const { othersHidden, keys } = this.now;
        return key === others ? !othersHidden : keys.includes(key) === othersHidden;
    }

    // The user shows or hides the item `key`. `legend`: the keys of every item of the legend as it is seen now, needed when the others
    // are shown or hidden: hidden, the values that come later are too, so the filter names those shown from then on
    setShown(key, shown, legend) {
        const { othersHidden, keys } = this.now;
        let next;
        if (key === others) {
            const listed = legend.filter(other => other !== others);
            next = { othersHidden: !shown, keys: listed.filter(other => this.shows(other) !== shown) };
        } else {
            const rest = keys.filter(other => other !== key);
            next = { othersHidden, keys: shown === othersHidden ? [...rest, key] : rest };
        }
        next.keys.sort();
        this.chosen = same(next, this.applied) ? null : next;
    }

    // The user takes the choice back
    drop() {
        this.chosen = null;
    }

    // As the checkboxes stand, {} for nothing hidden
    get filter() {
        const { othersHidden, keys } = this.now;
        return othersHidden ? { only: keys } : keys.length ? { hidden: keys } : {};
    }
}

// `keys` are those shown while the others are hidden, else those hidden
const stateOf = ({ only, hidden }) => ({ othersHidden: Boolean(only), keys: [...(only ?? hidden ?? [])].sort() });
const same = (a, b) => a.othersHidden === b.othersHidden && JSON.stringify(a.keys) === JSON.stringify(b.keys);
