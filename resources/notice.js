//! Notices: short non-modal popups next to the element they are about that
//! hide themselves after a few seconds (how they look and appear: popup.notice
//! in table.css). One notice is shown at a time, a plate (notice-plate.js) too:
//! notice-turn.js.
import { pointInRect } from "geometry.js";
import { popupAtRect } from "rect-popup.js";
import { takeTurn } from "notice-turn.js";

// Shows `text` by `owner` for `ms`. `at` places it: "below" (over the bottom
// of the owner, centred: a large one, a table), "under" (under the owner, out of it,
// centred: a small one, a tab) or "right" (right of the owner, sliding out of it).
// `untilLeave`: hidden as soon as the mouse leaves the owner, too.
export function showNotice(owner, text, { at = "below", ms = 4000, untilLeave = false } = {}) {
    const popup = Element.create(<popup class={"notice " + at}>{text}</popup>);
    const hide = takeTurn(() => {
        if (untilLeave) owner.removeEventListener("mouseleave", hide);
        removePopup(popup);
    });
    document.body.append(popup);
    if (at === "right") owner.popup(popup, { anchorAt: 6, popupAt: 4 }); // its middle-left on the owner's middle-right
    else if (at === "under") owner.popup(popup, { anchorAt: 2, popupAt: 8 }); // top-center on the owner's bottom-center
    else owner.popup(popup, { anchorAt: 2, popupAt: 2 }); // bottom-center on bottom-center
    if (untilLeave) owner.addEventListener("mouseleave", hide);
    setTimeout(hide, ms);
}

// Shows `text` right of a place that has no element of its own (a cell of the table drawn by D): `parent` is the element of the table,
// `rect` is [x, y, w, h] of the place in the parent's own coordinates, in dips (`popupAtRect`). Sciter closes it by a press outside it;
// it is hidden too when the mouse leaves the place (a move of the mouse over the parent is checked, there is no element to leave) and
// after `ms`.
export function showNoticeAt(parent, rect, text, { ms = 2500 } = {}) {
    const popup = Element.create(<popup class="notice right">{text}</popup>);
    const hide = takeTurn(() => {
        parent.removeEventListener("mousemove", moved);
        close();
        removePopup(popup);
    });
    const close = popupAtRect(parent, rect, popup, { anchorAt: 6, popupAt: 4, onDismissed: hide }); // middle-left on middle-right
    const moved = evt => { if (!pointInRect(evt.x, evt.y, rect)) hide(); };
    parent.addEventListener("mousemove", moved);
    setTimeout(hide, ms);
}

function removePopup(popup) {
    if (!popup.parentElement) return;
    popup.state.popup = false;
    popup.remove();
}
