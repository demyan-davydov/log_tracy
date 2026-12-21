// The Columns section of the Settings dialog, without Sciter (tests/js).
// A format is as getColumnSettings gives it: { layoutKey (what its layout is
// kept by), name, payload (the title of the last column), defaults: [{ id,
// visible }] (without a layout, in the order of the format), columns: [{ id,
// title, visible, sample }] in the order shown }. Index and Payload
// are not in `columns`: they are always shown, first and last. Every
// function returns a new format and leaves the one it got as it is.
import { moveItem } from "./drag-order.js";
import { tr } from "./i18n/i18n.js";

// The format with the column `id` shown if it was hidden and hidden if shown
export function toggleColumn(format, id) {
    const columns = format.columns.map(c => c.id === id ? { ...c, visible: !c.visible } : c);
    return { ...format, columns };
}

// The format with the column at `from` moved to the place `to`
export function moveColumn(format, from, to) {
    return { ...format, columns: moveItem(format.columns, from, to) };
}

// The format with its columns in the order of the format; a hidden column
// stays hidden
export function resetColumns(format) {
    const columns = format.defaults
        .map(d => format.columns.find(c => c.id === d.id))
        .filter(c => c);
    return { ...format, columns };
}

// true if the columns are in the order of the format, shown or hidden: there
// is nothing for resetColumns to change
export function isDefaultLayout(format) {
    return format.columns.length === format.defaults.length
        && format.columns.every((c, i) => c.id === format.defaults[i].id);
}

// The layouts of `formats` for setColumnLayouts: { layoutKey: { columns: [{ id,
// visible }], defaults } }, the defaults to tell a layout that changes nothing
export function layoutsOf(formats) {
    const layouts = {};
    for (const format of formats)
        layouts[format.layoutKey] = {
            columns: format.columns.map(c => ({ id: c.id, visible: c.visible })),
            defaults: format.defaults,
        };
    return layouts;
}

// The index in `formats` of the format to show first: `current` (that of the
// active document) if it has columns to arrange, else the first one
export function initialFormat(formats, current) {
    if (!formats.length) return -1;
    return Math.max(0, formats.findIndex(f => f.layoutKey === current));
}

// The name of a format in the list of formats; that of the active document
// (`current`) is marked
export function formatLabel(format, current) {
    return format.layoutKey === current ? tr("{format} (current file)", { format: format.name }) : format.name;
}
