//! The quick filters of a log, those chosen on the File Info page (`quick` of backend.filters): as the lines of the Filters page
// (filter-panel.js), and with what the legends of File Info choose anew (statistics-panel.js). Without Sciter: tests/js/quick-filters.test.mjs.
import { levelsText } from "./levels.js";
import { valueTitle } from "./log-statistics.js";
import { noValue } from "./legend-choice.js";
import { tr } from "./i18n/i18n.js";

// A line for the levels and for each column with a filter, [{ text, title: what its cross does, without: the quick filters with this
// one taken away, all the others in it, as backend.setQuickFilters takes them }]. `quickColumns` of backend.filters has the titles of the columns
export function quickLines({ quick = {}, quickColumns = {} }) {
    const { hiddenLevels = [], values = {} } = quick;
    const lines = hiddenLevels.length ? [{
        text: tr("Hidden levels: {levels}", { levels: levelsText(hiddenLevels) }), title: tr("Show all levels"),
        without: { ...quick, hiddenLevels: [], values },
    }] : [];
    for (const [id, filter] of Object.entries(values)) {
        const { [id]: gone, ...rest } = values;
        lines.push({ text: valuesText(quickColumns[id], filter), title: tr("Show all values"), without: { ...quick, hiddenLevels, values: rest } });
    }
    return lines;
}

// `quick` with the choices of the legends in place of their own filters, as backend.setQuickFilters takes them: it replaces all of
// them, so one with no legend is sent back as it is.
// @param levels - LegendChoice.filter of the legend of the levels
// @param values - that of each legend of a column, by the id of the column; {} takes its filter away
export function withChosen(quick, levels, values) {
    const all = Object.entries({ ...quick.values, ...values }).filter(([, { hidden, only }]) => hidden || only);
    return { ...quick, hiddenLevels: levels.hidden ?? [], values: Object.fromEntries(all) };
}

// The filter of a column in words: the values hidden, or the only ones shown, no value the last, as in the legend
function valuesText(column, { only, hidden }) {
    if (only && !only.length) return tr("{column}, all hidden", { column });
    const chosen = only ?? hidden;
    const values = [...chosen.filter(value => value !== noValue), ...chosen.filter(value => value === noValue)].map(valueTitle).join(", ");
    return only ? tr("{column}, only: {values}", { column, values }) : tr("{column}, hidden: {values}", { column, values });
}
