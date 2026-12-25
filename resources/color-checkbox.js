//! <color-checkbox>: a checkbox of a color of its own, a small square filled whichever way it stands, with a check mark on it while
// it is checked. So it is a swatch of a legend too. A page imports this module and puts the element into its markup; the color is
// its `background-color` in the CSS, a color, no picture or gradient: the mark is black or white, the one seen better on it.
//
// The element is made in style.css: `behavior: check` of Sciter gives the press, Space, `:checked`, the `value` (true or false) and
// the event "change"; the class here, by `prototype`, draws the mark. The color is read when it is painted, so a change of
// the theme needs no call. A script that sets the `value` asks for requestPaint().
import { contrastText } from "rule-colors.js";

// Around the check mark, in parts of the box (icons/check.svg)
const checkMark = [[1.5, 6.2], [2.8, 4.9], [4.7, 6.8], [9.3, 2.2], [10.6, 3.5], [4.7, 9.4]].map(at => at.map(x => x / 12));

// A global: the CSS names it. No constructor and no fields: Sciter runs neither for a `prototype`
globalThis.ColorCheckbox = class extends Element {
    componentDidMount() {
        this.setAttribute("tabindex", "0"); // takes the keys, as any checkbox
        this.paintForeground = gfx => { if (this.value) paintCheck(gfx, this); };
        this.on("change", () => { this.requestPaint(); });
    }
};

function paintCheck(gfx, box) {
    const [width, height] = box.state.box("dimension");
    const path = new Graphics.Path();
    checkMark.forEach(([x, y], i) => i ? path.lineTo(x * width, y * height) : path.moveTo(x * width, y * height));
    path.close();
    gfx.fillStyle = contrastText(String(box.style.backgroundColor));
    gfx.draw(path, { x: 0, y: 0, fill: "nonzero" });
}
