// The notices in the middle of what they are about, with no element to stand by: the zoom of the tables while it changes,
// in the middle of the window, a message in the middle of a table or of the window. Each holds for a while and fades; one
// notice is shown at a time, those by an element (notice.js) too (notice-turn.js). Elements over the application, not popups:
// an open popup of Sciter takes the mouse. The mouse goes through them to the page (.notice-plate in style.css).
import { FadingNotice } from "notice-turn.js";
import { dialogOpen } from "open-dialogs.js";

const zoomMs = 900;
const messageMs = 2000;
const windowMessageMs = 5000; // of one line
const windowLineMs = 1500; // for each line more
const fadeMs = 300; // the transition of .notice-plate in style.css

// The element of a plate as FadingNotice asks for it; `look` is its class. The content: { area, text }, `area` the element
// the plate is centred in: a layer over the whole of it holds the plate
function plateView(look) {
    let layer = null; // while the plate is on the screen
    let plate = null;
    return {
        render({ area, text }) {
            if (!layer) {
                layer = Element.create(<div class="notice-layer"><div class={"notice-plate " + look}><div class="notice-plate-text" /></div></div>);
                plate = layer.firstElementChild;
            }
            plate.classList.remove("fading");
            plate.$(".notice-plate-text").textContent = text;
            if (layer.parentElement !== area) area.append(layer);
        },
        fade() {
            plate.classList.add("fading");
        },
        remove() {
            layer.remove();
            layer = plate = null;
        },
    };
}

const zoomPlate = new FadingNotice(plateView("zoom"), fadeMs);
const messagePlate = new FadingNotice(plateView("message"), fadeMs);
const windowPlate = new FadingNotice(plateView("message"), fadeMs, dialogOpen); // a dialog stands in the middle too

// Shows the zoom `percent`, in place of the one shown while it changes; `onGone` is called once the plate is off the
// screen, however it goes: the zoom is over then
export function showZoomPlate(percent, onGone) {
    zoomPlate.show({ area: document.body, text: `${percent}%` }, zoomMs, onGone);
}

// Shows `text` in the middle of `area`, a positioned element (`position` in CSS). A text shown
// already is replaced, in another area too
export function showMessagePlate(area, text) {
    messagePlate.show({ area, text }, messageMs);
}

// Shows `text` (a line each) in the middle of the window, said of no page: it stays when another page is shown, and
// till a dialog over it is closed
export function showWindowPlate(text) {
    windowPlate.show({ area: document.body, text }, windowMessageMs + windowLineMs * (text.split("\n").length - 1));
}

// Takes the plate said of the page shown away at once, if any
export function hidePagePlates() {
    zoomPlate.hide();
    messagePlate.hide();
}
