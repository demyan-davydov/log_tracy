// One notice at a time, whatever shows it, and the life of one that fades (resources/notice-turn.js).
import { mock, test } from "node:test";
import assert from "node:assert/strict";
import { takeTurn, FadingNotice } from "../../resources/notice-turn.js";

const fadeMs = 300;

// Runs `body` with the timers in its hands: tick(ms)
function withTimers(body) {
    mock.timers.enable({ apis: ["setTimeout"] });
    try {
        body(ms => mock.timers.tick(ms));
    } finally {
        mock.timers.reset();
    }
}

// A fading notice whose view writes down what is asked of it
function recorded(name, log) {
    return new FadingNotice({
        render: content => log.push(`${name} ${content}`),
        fade: () => log.push(`${name} fades`),
        remove: () => log.push(`${name} removed`),
    }, fadeMs);
}

test("takeTurn: a new notice removes the one shown", () => {
    const log = [];
    const hideFirst = takeTurn(() => log.push("first removed"));
    const hideSecond = takeTurn(() => log.push("second removed"));
    assert.deepEqual(log, ["first removed"]);
    hideFirst(); // its timer came late
    assert.deepEqual(log, ["first removed"], "neither removed twice nor the other one touched");
    hideSecond();
    hideSecond();
    assert.deepEqual(log, ["first removed", "second removed"]);
});

test("takeTurn: a notice hidden by itself is not removed again by the next one", () => {
    const log = [];
    takeTurn(() => log.push("first removed"))();
    takeTurn(() => log.push("second removed"))();
    assert.deepEqual(log, ["first removed", "second removed"]);
});

test("takeTurn: a removal may hide its own notice", () => {
    let removed = 0;
    const hide = takeTurn(() => { removed++; hide(); });
    takeTurn(() => {})();
    assert.equal(removed, 1);
});

test("FadingNotice: holds, fades, then goes and tells so once", () => withTimers(tick => {
    const log = [];
    recorded("plate", log).show("a", 1000, () => log.push("gone"));
    tick(999);
    assert.deepEqual(log, ["plate a"]);
    tick(1);
    assert.deepEqual(log, ["plate a", "plate fades"]);
    tick(fadeMs);
    assert.deepEqual(log, ["plate a", "plate fades", "plate removed", "gone"]);
    tick(10000);
    assert.equal(log.length, 4);
}));

test("FadingNotice: shown again while it is seen, it is updated in place and holds anew", () => withTimers(tick => {
    const log = [];
    const plate = recorded("plate", log);
    for (const step of ["110", "120", "130"]) {
        plate.show(step, 1000, () => log.push(`gone after ${step}`));
        tick(900);
    }
    assert.deepEqual(log, ["plate 110", "plate 120", "plate 130"], "not gone between the steps");
    tick(100);
    tick(fadeMs);
    assert.deepEqual(log.slice(3), ["plate fades", "plate removed", "gone after 130"]);
}));

test("FadingNotice: another notice removes it at once, and it tells so once", () => withTimers(tick => {
    const log = [];
    recorded("zoom", log).show("110", 1000, () => log.push("zoom gone"));
    recorded("message", log).show("cut", 2000);
    assert.deepEqual(log, ["zoom 110", "zoom removed", "zoom gone", "message cut"]);
    tick(1000 + fadeMs);
    assert.equal(log.length, 4, "the timer of the one replaced does nothing");
    takeTurn(() => {})(); // a popup by an element, as another plate
    assert.equal(log.at(-1), "message removed");
}));

test("FadingNotice: hide takes it away at once, and does nothing when it isn't shown", () => withTimers(tick => {
    const log = [];
    const plate = recorded("plate", log);
    plate.hide();
    assert.deepEqual(log, []);
    plate.show("a", 1000);
    plate.hide();
    plate.hide();
    tick(5000);
    assert.deepEqual(log, ["plate a", "plate removed"]);
    plate.show("b", 1000);
    assert.equal(log.at(-1), "plate b", "it can be shown again");
    plate.hide();
}));
