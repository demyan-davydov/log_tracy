// The story, seven acts: each is a function of how far it is scrolled (p, 0..1), the time in seconds
// and the shape of the window, and gives a frame for Woodcut.render. Nothing is remembered between
// frames, so scrolling back plays the story backwards.
import { V, M, colour as c } from './engine.js';
import * as A from './actors.js';
import { cases, PINS, parts } from './cases.js';
const { smooth, clamp, TERRA, INK, CREAM, GOLD } = A, TAU = Math.PI * 2, mix = (a, b, t) => a + (b - a) * t;

export const makeMeshes = ink => Object.fromEntries(Object.entries({ ...A.parts, ...parts }).map(([k, m]) => [k, ink.mesh(m)]));

const dusk = { mid: TERRA, lit: c('#f08a4c'), ink: INK, tone: [.04, .55, .28] };
const night = { mid: c('#7c2a1b'), lit: c('#d2603a'), ink: INK, tone: [.30, .55, .30] };
// Enough height, and enough width on a narrow window
const lens = (aspect, high, wide) => Math.min(1.5, Math.max(high, 2 * Math.atan(Math.tan(wide / 2) / aspect)));
const pulse = (p, at, len) => p >= at && p < at + len ? 1 - (p - at) / len : 0;
const hop = (a, b, t, h) => { const q = V.mix(a, b, t); q[1] += h * 4 * t * (1 - t); return q; };
const blinks = t => { const x = (t * .27) % 1; return x > .965 ? 1 - Math.abs((x - .9825) / .0175) : 0; };
const facing = (from, to) => Math.atan2(to[0] - from[0], to[2] - from[2]);

// 1. A man the size of a man, a log the size of a house. Something in it looks back
function log({ g, p, t, aspect, pointer }) {
  const out = [], tall = aspect < .95, C = [tall ? 1.6 : 4.5, 5, -1], R = 5.2, hole = tall ? [.43, .20, .13] : [.30, .42, .13], H = [C[0] + hole[0] * R, C[1] + hole[1] * R, C[2]];
  const near = smooth(.12, .80, p), eye = V.mix(tall ? [-.6, 1.5, 19] : [-1.6, 1.25, 13.6], [H[0] - .2, H[1] - .1, 1.9], near), to = V.mix(tall ? [.4, 5.0, 0] : [.9, 3.75, 0], [H[0], H[1], C[2]], smooth(.05, .62, p));
  // the light goes where the pointer is, or wanders
  const idle = [C[0] + Math.cos(t * .31) * 2.6 - .3, C[1] + Math.sin(t * .43) * 2.1 + .5, C[2]];
  const aimed = pointer ? V.mix(idle, [C[0] + pointer[0] * (tall ? 3 : 7) - (tall ? 0 : 3.2), C[1] + pointer[1] * 4.6, C[2]], pointer[2]) : idle;
  const spot = V.mix(aimed, [H[0] - 1.6, H[1] - 1.3, C[2]], smooth(.25, .6, p));
  const lit = Math.hypot(spot[0] - H[0], spot[1] - H[1]), out1 = p > .5 ? smooth(.52, .66, p) * (1 - smooth(.90, .95, p)) : smooth(1.0, 1.9, lit) * (Math.sin(t * .7) > -.75 ? 1 : 0);
  A.ground(g, out); A.town(g, out, { x0: -34, x1: 26, z: -17, sky: TERRA, seed: 4, n: 10 });
  A.lyingLog(g, out, { at: C, r: R, big: true, seed: .3, holes: [[...hole, .35], [-.52, -.28, .035, .2], [-.18, .66, .028, .4], [.62, -.36, .04, .1]] });
  const x = mix(tall ? -1.7 : -.5, 3.2, smooth(.1, .55, p));
  A.detective(g, out, { at: [x, 0, 2.7], yaw: 1.95, walk: x * 5.2, stride: smooth(.1, .14, p) * (1 - smooth(.5, .56, p)), lean: .07 + .02 * Math.sin(t * 1.3), right: [-.26, 1.36, .50], hold: 'lens', aim: [.15, .9, .35], look: [-.1, -.25], blink: blinks(t) });
  const grin = smooth(.72, .80, p);
  if (out1 > .02) A.bug(g, out, { at: [H[0], H[1] - .62, C[2] - .62 + .30 * out1 + .2 * grin], scale: 1.18, clip: [0, 0, 1, C[2] + .01], look: [p > .5 ? 0 : -.35 + .3 * Math.sin(t * .6), .05], gaze: p > .55 ? [0, 0] : [Math.sin(t * .9) * .8, -.6], mouth: grin * .75, blink: Math.max(blinks(t * 1.6 + 1), pulse(p, .68, .03)), feel: t * 5, glow: 1 });
  return { items: out, sky: dusk, moon: { at: [tall ? -8 : -17, 20, -60], r: .085 }, camera: { eye, to, fov: mix(lens(aspect, .74, .62), .62, near), shift: [tall ? 0 : .10 * (1 - near), tall ? .33 * (1 - near) : 0] },
    key: { at: [x - 2.3, .45, 5.6], to: [x + 3.2, 4.2, -1], fov: 1.9, near: .4, far: 60, cone: 2.5, power: .95 }, torch: { at: [spot[0] - 1.5, 2.4, 6.5], to: spot, cone: .42, soft: .97, power: 1 }, ambient: .13, rim: .3 };
}

// 2. Along the top of a fallen trunk, after the gallery it gnawed
function trail({ g, p, t, aspect }) {
  const out = [], grown = -9 + 15.5 * p, x = grown - 2.0, cam = grown - (aspect < 1 ? 1.3 : .1);
  A.trailTrunk(g, out, { at: [0, 0, 0], grown, from: -13 }); out.at(-1)[1].q[0] = 16.35;
  A.ground(g, out); out.at(-1)[2] = M.t(0, -3, 0); A.town(g, out, { x0: -34, x1: 34, z: -20, sky: night.mid, seed: 9, n: 13, lit: .2, h: .42, fade: .5 });
  A.detective(g, out, { at: [x, 2.99, .35], yaw: Math.PI / 2 - .62, walk: x * 5.6, stride: 1 - smooth(.95, 1, p), lean: .24, crouch: .05, twist: .1, look: [.1, .16], gaze: [.5, -.7], left: [.36, 1.02, -.30], poleL: [.6, .2, -1], right: [-.20, .98, .56], hold: 'lens', aim: [.1, -.15, 1], lensTurn: 1.2, blink: blinks(t), hatTurn: 0 });
  const push = smooth(.80, 1, p);
  return { items: out, sky: night, moon: { at: [cam - 11, 8.5, -60], r: aspect < 1 ? .13 : .21 }, camera: { eye: [cam, mix(4.4, 4.4, push), mix(8.6, 7.2, push)], to: [cam + push * .5, mix(3.35, 3.0, push), .6], fov: lens(aspect, .62, .56), shift: [0, aspect < 1 ? -.3 : -.16] },
    key: { at: [x - 7, 11, 11], to: [cam, 1.6, 0], fov: .75, near: 4, far: 40, cone: 2, power: .95 }, torch: { at: [x + .2, 5.0, 2.6], to: [x + 1.7, 1.4, 2.6], cone: .8, soft: .9, power: .55 }, ambient: .09, rim: .45 };
}

// 3. The places are marked; the culprit comes to look at them, laughs and hops away
function evidence({ g, p, t, aspect }) {
  const out = [], top = 2.98, marks = [[-1.1, 0], [.35, .13], [1.8, .26]];
  A.trailTrunk(g, out, { at: [0, 0, 0], grown: 5.2, from: -13 }); out.at(-1)[1].q[0] = 16.35;
  A.ground(g, out); out.at(-1)[2] = M.t(0, -3, 0); A.town(g, out, { x0: -34, x1: 34, z: -20, sky: night.mid, seed: 2, n: 13, lit: .2, h: .52, fade: .5 });
  marks.forEach(([x, at], i) => A.marker(g, out, [x, top - .02, 1.0], i, .1 - .1 * i, smooth(at + .02, at + .07, p) * (1 + .18 * Math.sin(smooth(at + .05, at + .12, p) * Math.PI))));
  const seen = smooth(.665, .69, p), x = p < .32 ? mix(-2.2, .6, smooth(0, .30, p)) : mix(.6, -1.9, smooth(.32, .46, p)), walking = (p > .0 && p < .30) || (p > .32 && p < .46), back = smooth(.31, .35, p), turn = smooth(.66, .69, p);
  const placing = p < .31 ? 1 : 0, away = smooth(.80, 1, p), jump = pulse(p, .67, .07);
  A.detective(g, out, { at: [x, top + .16 * Math.sin(jump * Math.PI), .1], yaw: mix(mix(Math.PI / 2 - .5, -Math.PI / 2 + .35, back), Math.PI / 2 - .45, turn), walk: x * 5.6, stride: walking ? 1 : 0, lean: placing * .22 - .12 * jump, look: [seen ? .1 : back * .4 * Math.sin(p * 40), .1 * placing],
    right: seen ? [-.52, 1.20 + .25 * jump, .40] : placing ? [-.12, .84, .56] : [-.40, .80, .12], left: seen ? [.52, 1.15 + .25 * jump, .40] : [.42, .78, .1], hold: placing && p < .28 ? 'tag' : 'none', aim: [0, .5, 1], hat: seen ? .30 * Math.sin(clamp(jump) * Math.PI) : 0, brow: seen ? (p < .74 ? -.8 : .9) : 0, blink: seen ? 0 : blinks(t), gaze: [0, 0] });
  // up from behind the trunk, a look at the card, a laugh, gone
  const rise = smooth(.40, .50, p), laugh = smooth(.54, .59, p) * (1 - smooth(.79, .82, p)), ha = laugh * Math.abs(Math.sin(t * 9)), a = [2.9, mix(top - 1.4, top, rise), mix(-1.2, .55, rise)], b = [9.5, top - .4, -1.5];
  if (rise > 0) A.bug(g, out, { at: V.add(away > 0 ? hop(a, b, away, 3.2) : a, [0, .10 * ha, 0]), yaw: mix(mix(-.9, -.35, laugh), 1.4, smooth(.78, .81, p)), pitch: -.25 * laugh - .5 * Math.sin(away * Math.PI), squash: .16 * ha + .3 * pulse(p, .78, .03), scale: 1.15, mouth: laugh * (.55 + .45 * Math.abs(Math.sin(t * 9))), blink: laugh > .5 ? 1 : blinks(t), look: [mix(0, .35, smooth(.5, .53, p)) * (1 - laugh), .15 * (1 - laugh)], gaze: [-.6, -.4], open: smooth(.78, .84, p) * (.8 + .2 * Math.sin(t * 60)), tuck: Math.sin(away * Math.PI), feel: t * 7, tear: laugh > .6 });
  return { items: out, sky: night, moon: { at: [17, 13, -60], r: .13 }, camera: { eye: [.7 + .5 * p, 4.6, aspect < 1 ? 9.5 : 7.8], to: [.7 + .5 * p, 3.35, 0], fov: lens(aspect, .60, .70), shift: [aspect < 1 ? 0 : .12, aspect < 1 ? -.3 : -.22] },
    key: { at: [-6, 11, 10], to: [.8, 2.6, 0], fov: .7, near: 4, far: 40, cone: 2, power: 1 }, torch: { at: [1.2, 8, 3.5], to: [1.2, 2.6, .6], cone: .85, soft: .85, power: .28 }, ambient: .10, rim: .45 };
}

// the pile: rows of logs, their cuts at z = 0
const pile = []; for (let row = 0; row < 5; row++) for (let i = 0; i < 5 - row; i++) pile.push([(i - (4 - row) / 2) * 2.02 + 2.2, .98 + row * 1.74]);
const dens = [6, 2, 12, 4, 10];
function stack(g, out, more = {}) {
  pile.forEach((at, i) => { const own = dens.includes(i) ? [[0, 0, .44, .3]] : i % 3 === 0 ? [[.3, -.2, .07, .2]] : []; A.lyingLog(g, out, { at: [at[0], at[1], 0], r: 1, seed: i * 1.37 + .2, turn: i * 1.1, holes: [...own, ...(more[i] ?? [])], seen: .0 }); });
}

// 4. An archive: many logs in one pile, and it is in one of them, or in another
function archive({ g, p, t, aspect }) {
  const out = []; A.ground(g, out, c('#96402a'), c('#43180f')); A.town(g, out, { x0: -36, x1: 36, z: -20, sky: TERRA, seed: 14, n: 12, h: .9 }); stack(g, out);
  const n = dens.length, q = clamp((p - .10) / .80, 0, .9999) * n, k = Math.floor(q), f = q - k, up = p > .1 && p < .9 ? smooth(0, .22, f) * (1 - smooth(.74, .92, f)) : 0, at = pile[dens[k]];
  // he looks where it was a moment ago
  const late = pile[dens[f > .62 ? k : Math.max(0, k - 1)]], here = [aspect < 1 ? -2.3 : -4.1, 0, 5.0], aim = facing(here, [late[0], 0, 0]) , lift = -Math.atan2(late[1] - 1.6, 7);
  A.detective(g, out, { at: here, yaw: aim - .35, look: [.25, lift * .8], twist: .1, lean: .05, right: [-.30, 1.30 - lift * .3, .46], hold: 'torch', aim: [.15, -lift * .9, 1], left: [.36, .92, .28], brow: f > .62 ? .6 : 0, hat: .1 * pulse(f, .62, .12), blink: blinks(t) });
  if (up > .02) A.bug(g, out, { at: [at[0], at[1] - .56, -.92 + .72 * up], scale: 1.15, clip: [0, 0, 1, .012], look: [-.45, .1], mouth: smooth(.25, .4, f) * .7, blink: f > .3 && f < .5 ? 1 : 0, gaze: [-.9, .1], feel: t * 8, tuck: 1 });
  const spot = [late[0], late[1], 0];
  return { items: out, sky: dusk, moon: { at: [-24, 23, -60], r: .09 }, camera: { eye: [-1.0 + p * 1.2, 2.2, aspect < 1 ? 16.5 : 14.6], to: [-.1, 4.0, 0], fov: lens(aspect, .66, .74), shift: aspect < 1 ? [0, -.3] : [.1, 0] },
    key: { at: [-9, 9, 15], to: [1, 3, 0], fov: .95, near: 4, far: 50, cone: 2.2, power: .62 }, torch: { at: [here[0] + .6, 1.7, 5.6], to: spot, cone: .34, soft: .96, power: 1 }, ambient: .10, rim: .4 };
}

// 5. Six shots in the rain
const shots = [.13, .24, .34, .43, .51, .58], perches = [[2.2, 9.0], [3.22, 7.22], [4.24, 5.48], [2.2, 9.0], [1.18, 7.22], [.16, 5.48], [2.2, 9.0]];
const hits = [[14, [-.45, .35]], [12, [.5, .1]], [8, [-.3, .5]], [13, [.2, .55]], [9, [.1, -.45]], [5, [-.35, .2]]];
function shootout({ g, p, t, aspect }) {
  const out = [], fired = shots.filter(s => p >= s).length, last = fired ? shots[fired - 1] : -1, hot = pulse(p, last, .022), air = fired ? smooth(0, .055, p - last) : 1;
  const more = {}; hits.slice(0, fired).forEach(([i, h]) => (more[i] ??= []).push([...h, .085, 1])); 
  A.ground(g, out, c('#5b2a20'), c('#20100c')); A.town(g, out, { x0: -36, x1: 36, z: -20, sky: c('#3a1c18'), seed: 14, n: 12, lit: .12, h: .9 }); stack(g, out, more);
  const P = i => [perches[i][0], perches[i][1] + .02, -.45], from = P(Math.max(0, fired - 1)), at = fired ? hop(from, P(fired), air, 1.5) : P(0), flying = fired && air < 1;
  const here = [aspect < 1 ? -2.3 : -4.1, 0, 5.0], target = p > .62 ? P(6) : fired < 6 ? P(fired) : from, sx = target[0] - here[0], sz = target[2] - here[2], rise = Math.atan2(target[1] - 1.1, Math.hypot(sx, sz)), done = smooth(.64, .70, p);
  const pose = A.detective(g, out, { at: V.add(here, [0, 0, 0]), yaw: Math.atan2(sx, sz) + .12, look: [-.1, -rise * .7 * (1 - done * .4)], lean: -.10 - .13 * hot, right: V.mix([-.12, 1.17 + Math.sin(rise) * .5 + hot * .12, Math.cos(rise) * .56 - .1 * hot], [-.44, .80, .22], done), hold: 'gun', aim: V.mix([0, Math.sin(rise) + .5 * hot, Math.cos(rise)], [0, -.9, .45], done), left: V.mix([.50, .92, -.12], [.42, .78, .1], done), brow: mix(1, -.7, done), hat: .13 * hot, blink: hot > .4 ? .6 : blinks(t), stride: .5, walk: .3 });
  let light = [0, 0, 0, 0];
  if (hot > 0) {
    const [i, h] = hits[fired - 1], turn = i * 1.1, hx = h[0] * Math.cos(turn) - h[1] * Math.sin(turn), hy = h[0] * Math.sin(turn) + h[1] * Math.cos(turn), hit = [pile[i][0] + hx, pile[i][1] + hy, .02], dir = V.norm(V.sub(hit, pose.tool)), l = V.len(V.sub(hit, pose.tool));
    A.flash(g, out, V.add(pose.tool, V.mul(dir, .12)), dir, 1.3 * Math.sqrt(hot), fired); light = [...V.add(pose.tool, [0, .1, .5]), 2.4 * hot];
    out.push([g.peg, { ...A.mat(CREAM, CREAM), flat: 1, outline: 0, noShadow: true }, M.mul(M.along(pose.tool, hit), M.s(2.2, l / .42 * .96, 2.2))]);
  }
  const laugh = (fired ? air : 0) * (1 - pulse(p, .60, .02)), ha = Math.abs(Math.sin(t * 9)), bow = smooth(.76, .82, p) * (1 - smooth(.90, .95, p));
  A.bug(g, out, { at: V.add(at, [0, .1 * ha * laugh, 0]), yaw: -.55, scale: 1.4, pitch: flying ? -.5 * Math.sin(air * Math.PI) : .55 * bow, roll: flying ? Math.sin(air * TAU) * .5 : 0, open: flying ? .9 : 0, tuck: flying ? 1 : 0, mouth: laugh * (.5 + .4 * ha), blink: laugh > .7 && !bow ? 1 : 0, look: [0, .2], gaze: [-.6, -.7], feel: t * 9, tear: laugh > .8, squash: .12 * ha * laugh });
  const shake = hot * .10;
  return { items: out, sky: { mid: c('#3a1c18'), lit: c('#8a3a26'), ink: INK, tone: [.45, .4, .3] }, camera: { eye: [-1.4 + Math.sin(t * 90) * shake, 1.5 + Math.cos(t * 77) * shake, aspect < 1 ? 17 : 15.4], to: [-.1, 4.85, 0], fov: lens(aspect, .70, .74), roll: .03, shift: aspect < 1 ? [0, -.3] : [.08, 0] },
    key: { at: [-9, 9, 17], to: [1, 3.6, 0], fov: .95, near: 4, far: 50, cone: 2.2, power: .74 }, flash: light, ambient: .08, rim: .75, rain: .5, time: t };
}

// 6. A blind alley between two trunks. The light goes out
function alley({ g, p, t, aspect }) {
  const out = [], off = smooth(.52, .58, p), on = 1 - off, sky = c('#2a1512'), flick = p > .44 && p < .52 ? (Math.sin(p * 900) > -.2 ? 1 : .15) : 1, power = on * flick;
  const wallMat = { lit: c('#9c5a36'), mid: c('#4c2616'), ink: INK, grain: 1.4, outline: 1.6 };
  for (const s of [-1, 1]) for (let i = 0; i < 3; i++) out.push([g.tower, { ...wallMat, pat: 3, p: [s * 3 + i * 5, .10 * power, .17, 0] }, M.mul(M.t(s * (4.0 - i * .30), -.2, 2 - i * 4.2), M.ry(s + i), M.s(2.35, 1.6, 2.35))]);
  out.push([g.wall, { ...A.wood, lit: c('#b5703f'), mid: c('#5b321c'), pat: 8, p: [.62, 1, 0, 0], outline: 0 }, M.t(0, 0, -8.4)]); A.ground(g, out, c('#6b3223'), c('#26110c'));
  const step = smooth(.05, .5, p), him = [mix(-1.5, -.9, step) * (aspect < 1 ? .55 : 1), 0, mix(3.4, .4, step)], bugAt = [.10, 0, mix(-6.0, -7.1, step)], shake = .012 * Math.sin(t * 40) * step;
  if (on > .01) A.detective(g, out, { at: him, yaw: Math.PI - .22, walk: him[2] * 5.4, stride: p > .05 && p < .5 ? .8 : 0, lean: .06, hold: 'torch', right: [-.34, 1.12, .50], aim: [0, -.12, 1], left: [.40, .82, .16] });
  const blink = p < .6 ? 0 : Math.max(pulse(p, .66, .02) > 0 ? 1 : 0, pulse(p, .71, .015) > 0 ? 1 : 0, p > .80 ? 1 : 0);
  if (p < .815) A.bug(g, out, { at: [bugAt[0] + shake, 0, bugAt[2]], yaw: -.12, scale: 1.05, pitch: -.18 * step, mouth: 0, smile: -1.1 * step + .6 * (1 - step), look: [0, -.08], gaze: p > .6 ? [clamp((p - .66) * 30, -.9, .9) * (p < .74 ? 1 : 0), 0] : [-.3, .5], blink, gone: blink > .9 && p > .6, feel: t * 11 * step, glow: 1, squash: .10 * step });
  return { items: out, sky: { mid: sky, lit: sky, ink: INK, tone: [mix(.75, 1.2, off), .3, 0] }, camera: { eye: [mix(.8, .3, step), mix(1.9, 1.2, smooth(.1, .62, p)), mix(8.2, -2.6, smooth(.1, .62, p))], to: [.10, mix(1.2, .72, step), -7], fov: lens(aspect, .74, .44) },
    key: { at: [him[0] + .3, mix(2.4, .9, step), him[2] + 3.4], to: [.2, .9, -8], fov: 1.0, near: 1, far: 40, cone: mix(.52, .40, step), soft: .95, power: .95 * power }, torch: { at: [him[0], 1.2, him[2] - .6], to: [bugAt[0], .5, bugAt[2]], cone: .26, soft: .9, power: .5 * power }, ambient: .05 * on, rim: .42 * on, edge: INK, dark: smooth(.93, 1, p) };
}

// 7. The wall of solved cases
const PLACE = [2, 1, 0, 4, 7, 5, 3, 6]; // where on the rings each case hangs, eighths of a turn from the right
function wall({ g, p: scrolled, t, aspect }) {
  const p = clamp((scrolled - .2) / .8); // it is all in view first
  const out = [], C = [1.5, 2.95, 0], R = 2.35, tall = aspect < .95;
  out.push([g.wall, { ...A.mat(c('#c4603d'), c('#74301c')), pat: 8, p: [.9, 1, 0, 0], outline: 0, grain: 1.4 }, M.t(0, 0, -.12)]);
  out.push([g.ground, { ...A.mat(c('#8d4a2a'), c('#3d1d10')), pat: 8, p: [.55, 0, 0, 0], outline: 0, noShadow: true }, M.id()]);
  out.push([g.slab, { ...A.wood, pat: 1, p: [1, 2.6, 0, 0], grain: 1.4, outline: 3, holes: A.holes([[-.87, .04, .026, 1], [.44, -.05, .022, 1]]) }, M.mul(M.t(...C), M.s(R))]);
  // a slip of paper with a word: how wide the whole cell of the word would be, and the part of it that is needed
  const slip = (m, word, cell, wide) => out.push([g.card, { ...A.mat(c('#fff6e0'), c('#d9c296')), flat: .25, pat: 10, p: [word, wide, .86, 0] }, M.mul(m, M.s(cell * wide / .42, cell * .25 * .86 / .30, 1))]);
  const pin = (m, colour, size) => out.push([g.pin, A.mat(colour, V.mul(colour, .55)), M.mul(m, M.rx(1.2), M.s(size))]);
  cases.forEach(({ size, up = 0, slip: [sx, sy, tilt], wide, pins, draw }, i) => {
    const turn = (PLACE[i] + .5) / 8 * TAU, x = Math.cos(turn), y = Math.sin(turn), on = M.mul(M.t(C[0] + x * R * .69, C[1] + y * R * .69 + .05 + up, .05), M.s(size)), rim = R * (A.bump(turn, 0, .009) - .69) / size;
    slip(M.mul(on, M.t(sx, sy, .010), M.rz(tilt), M.s(1 / size)), i, .72, wide);
    draw(([mesh, material], place) => out.push([g[mesh], material, place ? M.mul(on, place) : on]), t + i * 1.7, [x * rim, y * rim - (.05 + up) / size]);
    pins.forEach(([x, y, z = 0, colour], k) => pin(M.mul(on, M.t(x, y, z)), PINS[colour ?? (i + k) % 3], 1.1));
  });
  const wink = smooth(.62, .64, p) * (1 - smooth(.72, .74, p)), hatOff = smooth(.44, .52, p) * (1 - smooth(.78, .86, p)), last = smooth(.10, .22, p);
  // the best one, in the middle, not amused
  if (last > 0) {
    const s = .94 + .5 * (1 - last), y = C[1] + .08 + (1 - last) * 1.4, z = .05 + .5 * (1 - last); // it comes over the others
    slip(M.mul(M.t(C[0], y - .74 * s, z), M.rz(-.03)), cases.length, 1.15 * s, .70);
    A.bug(g, out, { at: [C[0], y - .24 * s, z + .20 * s], yaw: Math.PI, pitch: -Math.PI / 2, look: [-.2, -2.05], scale: s, blink: blinks(t * 1.4), smile: -.6, gaze: [-.8, -.1], feel: Math.sin(t * 2) * .6 });
    pin(M.t(C[0], y + .20 * s, z + .62 * s), PINS[0], .8 + .7 * s);
  }
  const x = tall ? -.25 : -1.35, z = tall ? 3.6 : 4.3, near = 1 - smooth(.18, .30, p);
  A.detective(g, out, { at: [x, 0, z], yaw: mix(.25, 1.6, near), look: [.12, -.12 - .25 * near], twist: .05, lean: -.05, smile: smooth(.24, .34, p), blink: Math.max(blinks(t + 1), 0) + wink * 0, left: V.mix([.52, .86, .08], [.30, 1.35, .45], near), poleL: [1, -.2, -.6],
    right: V.mix([-.50, .86, .08], [-.44, 1.60, .24], hatOff), poleR: [-1, -.2, -.5], hat: .05 * hatOff + .012 * Math.sin(t * 2), hatPitch: -.10 * hatOff, gaze: [.2, .1], brow: -.35 });
  return { items: out, sky: dusk, camera: { eye: [mix(.8, .1, p), 2.3, tall ? 12 : mix(9.8, 10.8, p)], to: [tall ? .95 : .3, tall ? 2.3 : 2.2, 0], fov: lens(aspect, .60, tall ? .44 : .5), shift: [0, tall ? 0 : -.05] },
    key: { at: [-3.2, 6.2, 8.5], to: [.5, 2.2, 0], fov: .95, near: 2, far: 30, cone: 1.05, soft: .93, power: 1.05 }, ambient: .13, rim: .25 };
}

export const acts = { log, trail, evidence, archive, shootout, alley, wall };
