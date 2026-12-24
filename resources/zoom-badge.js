//! The plate that says the zoom of the tables, in the middle of the window, while it changes; gone a while after the last
//! change. An element over the whole application, not a popup: an open popup of Sciter takes the mouse. The mouse goes
//! through it to the page (style.css).

// How long it stays after the last change, and how long it fades (the transition of .zoom-badge in style.css), ms
const holdMs = 900;
const fadeMs = 300;

let badge = null; // the element while it is on the screen
let timer = 0;
let gone = null; // told once the plate goes

// Shows `percent`; `onGone` is called once the plate is off the screen, however it goes: the zoom is over then
export function showZoomBadge(percent, onGone) {
    gone = onGone;
    if (!badge) {
        document.body.append(<div class="zoom-badge"><div class="zoom-badge-text" /></div>);
        badge = document.body.lastElementChild;
    }
    clearTimeout(timer);
    badge.classList.remove("fading");
    badge.$(".zoom-badge-text").textContent = `${percent}%`;
    timer = setTimeout(() => {
        badge.classList.add("fading");
        timer = setTimeout(hideZoomBadge, fadeMs);
    }, holdMs);
}

// Takes the plate away at once, if it is shown, and tells its `onGone`
export function hideZoomBadge() {
    clearTimeout(timer);
    if (!badge) return;
    badge.remove();
    badge = null;
    gone?.();
}
