//! What a click on an anchor cell of the log table makes of the backend's answer, as plain data (the script does the calls):
//! tests/js/anchor-click.test.mjs. The click says which message and whether it is anchored now; the answer of `setAnchor` is
//! { refused, pending }.

// Whether a table's pointer event (`LogTableView.onPointer`) is a click on an anchor cell: a click on a cell of the anchor column with
// its message (D tells no click on a row that is gone since the press; an event without one is not taken)
export function isAnchorClick(event) {
    return event.type === "click" && event.kind === "cell" && event.column === anchorColumnId && event.id !== undefined;
}

// The id of the anchor column, as D names it (ui/log_table/log_columns.d anchorColumnId)
export const anchorColumnId = "anchor";

// The notice to show by the cell after `setAnchor` answered `answer` to a click `click` ({ id, anchored, rect }): why it was refused
// (`click.rect`, [x, y, w, h] in the table; `text` of the refusal, made by `textOf(answer)`); null if it was not, or if the cell is not
// known. What an anchor changed is told by the backend: to the tables, and to the script by `onAnchorApplied`
export function anchorNotice(click, answer, textOf = () => "") {
    if (!answer.refused) return null;
    const text = textOf(answer);
    return click.rect && text ? { rect: click.rect, text } : null;
}
