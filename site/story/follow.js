// How the scenes follow the scroll. The wheel of a mouse moves the page in jumps, one a click, and Safari shows each of
// them; the scenes run from one to the next as something with weight would, picking up speed and slowing down.

const weight = 80; // ms; the scene comes about two of these after the page

// The place and the speed (per ms) of what follows `target`, `passed` ms after `state`. A spring that never swings past
// its target, solved exactly, so the motion is the same at any rate of frames.
export function follow({ at, speed }, target, passed) {
  const off = at - target, pull = speed + off / weight, left = Math.exp(-passed / weight);
  return { at: target + (off + pull * passed) * left, speed: (speed - pull * passed / weight) * left };
}
