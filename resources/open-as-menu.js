// The items of the "Open as" list as markup, for the three menus that have it: the Format row
// of File Info (document-pane.js), the menu of a tab and the menu of a recent file (script.js).
// What the list holds is open-as.js.
import { tr } from "i18n/i18n.js";
import { openAsItems } from "open-as.js";

// The <li> of every item for `formats` (backend.formats()), the one the log is open in current,
// the one detection picks marked at the right ("auto-detected", in the grey of a shortcut);
// one that can't open the log disabled, with why in its tooltip;
// `docId`: the tab's, for the menu of a tab (its click reads it)
export function openAsListItems(formats, currentId, detectedId, unfit, docId = "") {
    return openAsItems(formats, currentId, detectedId, unfit).map(({ format, label, current, detected, disabled }) => {
        if (disabled)
            return <li command="open-as-format" title={tr("No columns are found in the lines of the log")} disabled>{label}</li>;
        return <li command="open-as-format" class={current ? "format-current" : ""} format={format} docid={docId}>
            {label}{detected ? <span class="format-note">{tr("auto-detected")}</span> : []}
        </li>;
    });
}

// The text of a button of the head of File Info that opens a list (the format, the FIBEX): a small
// triangle after the label, as text
export const menuButtonText = label => `${label} \u25BE`;
