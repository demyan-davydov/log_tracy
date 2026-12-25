// The scenes of the project's web page (site/story/follow.js) follow the scroll without jerks, whatever scrolls the page.
import test from "node:test";
import assert from "node:assert/strict";
import { follow } from "../../site/story/follow.js";

// Follows `target(time)` from rest at 0 for `length` ms in frames of `frame` ms; every frame's place and speed
function run(target, length, frame) {
    const steps = [];
    let state = { at: 0, speed: 0 };
    for (let now = frame; now <= length + 1e-6; now += frame) {
        state = follow(state, target(now), frame);
        steps.push({ now, ...state });
    }
    return steps;
}

// A mouse wheel turned evenly, `every` ms a click: the page jumps by 1 at each
const wheel = every => now => Math.floor(now / every);

test("the scene comes to where the page is scrolled and stays there", () => {
    const last = run(() => 1, 2000, 16).at(-1);
    assert.ok(Math.abs(last.at - 1) < 1e-6 && Math.abs(last.speed) < 1e-6, JSON.stringify(last));
});

test("the scene never runs past the scroll nor back", () => {
    const places = run(now => Math.min(5, wheel(120)(now)), 3000, 16).map(step => step.at);
    assert.ok(places.every((at, i) => at <= 5 && (!i || at >= places[i - 1])));
});

test("a click of the wheel sets the scene off gently, not at full speed", () => {
    const [first, ...rest] = run(() => 1, 400, 8);
    assert.ok(first.speed < Math.max(...rest.map(step => step.speed)) / 2);
});

test("between the clicks of a wheel the scene keeps most of its speed", () => {
    const speeds = run(wheel(120), 3000, 8).filter(step => step.now > 1500).map(step => step.speed);
    assert.ok(Math.max(...speeds) / Math.min(...speeds) < 1.5, `${Math.max(...speeds)} / ${Math.min(...speeds)}`);
});

test("the scene moves alike at any rate of frames", () => {
    const places = [4, 8, 20].map(frame => run(() => 1, 200, frame).at(-1).at);
    assert.ok(places.every(at => Math.abs(at - places[0]) < 1e-9), places.join(" "));
});
