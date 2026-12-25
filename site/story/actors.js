// The cast and the sets: the detective, the bug, logs, the town of trunks. Each function draws a
// figure in a pose into a frame (out: [[mesh, material, matrix]]); poses and cameras are in acts.js.
import { V, M, surface, lathe, ball, limb, tube, box, colour as c } from './engine.js';

export const INK = c('#15110f'), CREAM = c('#fdf1d8'), SAND = c('#e2c793'), TERRA = c('#c9482c'), TERRA_D = c('#8d2c19'), GOLD = c('#ffc000'), GREEN = c('#22b07d'), GREEN_D = c('#0b5b45');
const TAU = Math.PI * 2, clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x)), smooth = (a, b, x) => { const t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t); };
export { clamp, smooth };
const mat = (lit, mid, more = {}) => ({ lit, mid, ink: INK, outline: 1.6, ...more });

// ---- the hat of the icon: a crown dented along its top and pinched in front (+z), a brim down in front
const crown = surface(48, 26, (u, v) => {
  const a = u * TAU, side = clamp(v / .68), top = clamp((v - .68) / .32), H = .36;
  let k = (1 - .15 * side * side) * Math.sqrt(1 - .999 * top * top), y = H * side + .05 * Math.sin(top * Math.PI / 2);
  let x = Math.cos(a) * .285 * k, z = Math.sin(a) * .34 * k;
  const up = smooth(.45, .95, v);
  y -= up * .17 * Math.exp(-((x / .085) ** 2)) * smooth(-.34, .05, z + .12) + up * .05 * smooth(-.1, -.3, z);
  x *= 1 - .42 * up * smooth(.04, .3, z);
  return [x, y, z];
}, (u, v, p) => [v * .8, u * 1.9]);
const brim = surface(56, 8, (u, v) => {
  const a = u * TAU, x = Math.cos(a), z = Math.sin(a), w = clamp(v, 0, 1);
  return [x * (.28 + (.56 - .28) * w), .15 * w * w * x * x - .13 * w * w * smooth(-.1, 1, z) + .10 * w * w * smooth(.1, 1, -z) + .02 * (1 - w), z * (.335 + (.63 - .335) * w)];
}, (u, v) => [v * .4, u * 3], false);
const band = lathe([[.292, 0], [.289, .05], [.283, .105]], 48, { steps: 2 });
const BAND = M.s(1, 1, 1.19);

const coat = lathe([[.02, .40], [.45, .41], [.455, .47], [.40, .66], [.345, .86], [.355, 1.02], [.345, 1.16], [.24, 1.29], [.12, 1.35]], 60, { rings: false, fold: (a, y) => 1 + .055 * Math.sin(a * 7 + 1) * smooth(.95, .45, y) });
const collar = surface(30, 6, (u, v) => { const a = -Math.PI / 2 + (u - .5) * TAU * .86, r = .17 + .17 * v; return [Math.cos(a) * r * 1.05, 1.25 + .17 * v - .06 * v * Math.cos((u - .5) * TAU), Math.sin(a) * r]; }, (u, v) => [u * 1.5, v]);
const belt = lathe([[.33, -.04], [.375, -.035], [.375, .035], [.33, .04]], 40, { steps: 2 });
const parts = {
  crown, brim, band, coat, collar, belt,
  head: lathe([[0, -.27], [.13, -.25], [.225, -.14], [.255, 0], [.24, .13], [.16, .23], [0, .27]], 32, { steps: 4 }),
  nose: ball(.09), ear: ball(.07, 14, 10), eye: ball(.066, 18, 12), pupil: ball(.034, 12, 8), hand: ball(.085, 18, 12), knuckle: ball(.045, 10, 8),
  whisker: tube(t => [.01 + .235 * t, .045 * Math.sin(t * Math.PI) - .065 * t + .07 * t ** 4, -.10 * t * t], t => .012 + .062 * Math.sin(Math.min(1, t * 1.12 + .12) * Math.PI) ** .8, 16, 10),
  brow: tube(t => [(t - .5) * .13, .018 * Math.sin(t * Math.PI), 0], t => .008 + .017 * Math.sin(t * Math.PI), 8, 8),
  squint: tube(t => [(t - .5) * .22, .085 * Math.sin(t * Math.PI), 0], t => .012 + .016 * Math.sin(t * Math.PI), 12, 8),
  smile: tube(t => [(t - .5) * .20, -.05 * Math.sin(t * Math.PI), -.07 * Math.abs(t - .5) ** 2 * 4], .011, 12, 6),
  sleeve: limb(.30, .115, .095), cuff: limb(.24, .095, .108), trouser: limb(.26, .105, .095), shin: limb(.24, .09, .098),
  shoe: surface(24, 14, (u, v) => { const a = u * TAU, b = (v - .5) * Math.PI, z = Math.sin(a) * Math.cos(b), w = .098 - .016 * Math.max(0, -z); return [Math.cos(a) * Math.cos(b) * w, Math.max(-.05, Math.sin(b) * (z > 0 ? .085 - .02 * z : .10)), z * .19 + .06]; }, (u, v) => [v * .4, u]),
  ring: tube(t => [Math.cos(t * TAU) * .20, Math.sin(t * TAU) * .20, 0], .026, 40, 8), glass: surface(28, 4, (u, v) => [Math.cos(u * TAU) * .195 * v, Math.sin(u * TAU) * .195 * v, .02 * (1 - v * v)], (u, v, p) => [p[0] + p[1], p[0]]),
  stick: limb(.26, .026, .034), bigEye: ball(.135, 24, 16), bigPupil: ball(.07, 18, 12),
  barrel: limb(.34, .032, .030, 12), drum: lathe([[0, -.06], [.062, -.055], [.062, .055], [0, .06]], 12, { steps: 2 }), grip: box(.05, .17, .075), frame: box(.045, .08, .2),
  torch: lathe([[0, 0], [.035, .005], [.035, .2], [.07, .27], [.07, .31], [0, .31]], 16, { steps: 3 }), star: null,
  pin: lathe([[0, 0], [.006, .01], [.006, .14], [.03, .15], [.034, .2], [0, .23]], 12, { steps: 2 }), card: box(.42, .30, .012), tag: box(.34, .26, .02), peg: limb(.42, .012, .012, 8),
};

// ---- the bug
const wing = surface(18, 20, (u, v) => { // a half of the shell, its hinge at the front (+z)
  const a = u * Math.PI / 2 * 1.12, b = (v - .5) * Math.PI, w = Math.cos(b); return [Math.sin(a) * w * .43, Math.cos(a) * w * .43, Math.sin(b) * .56];
}, (u, v) => [u * .9, v * 1.6], true);
Object.assign(parts, {
  wing, wingL: { data: wing.data.map((x, i) => i % 8 === 0 || i % 8 === 3 ? -x : x), index: wing.index.map((_, i, a) => a[i - i % 3 + [0, 2, 1][i % 3]]) },
  belly: ball(.40, 26, 16), bugHead: ball(.30, 34, 24), bugEye: ball(.125, 20, 14), bugPupil: ball(.06, 14, 10), bugLeg: limb(.20, .034, .028, 8), bugShin: limb(.22, .028, .02, 8),
  feeler: tube(t => [.16 * t * t + .03 * t, .40 * Math.sin(t * 1.75), .16 * t], t => .017 + (t > .86 ? .032 * Math.sin((t - .86) / .14 * Math.PI) : 0), 30, 8),
  lid: surface(18, 8, (u, v) => { const a = u * TAU, b = Math.PI / 2 * (1 - v * .98); return [Math.cos(a) * Math.cos(b) * .13, Math.sin(b) * .13, Math.sin(a) * Math.cos(b) * .13]; }, (u, v) => [v, u]),
  tear: ball(.05, 10, 8),
});

// ---- logs; the axis is +y of the mesh, turned by the sets
const bump = (a, y, k) => 1 + k * (.5 * Math.sin(a * 23 + Math.sin(y * 1.7) * 1.2) + .35 * Math.sin(a * 37 + y * .9) + .6 * Math.sin(a * 5 + y * .35));
Object.assign(parts, {
  trunk: surface(150, 40, (u, v) => { const a = u * TAU, y = (v - .5) * 30, r = 3 * bump(a, y, .010); return [Math.cos(a) * r, y, Math.sin(a) * r]; }, (u, v) => [u * TAU * 3, (v - .5) * 30]),
  bigTrunk: surface(130, 10, (u, v) => { const a = u * TAU, y = -v * 26, r = 5.2 * bump(a, y, .009); return [Math.cos(a) * r, y, Math.sin(a) * r]; }, (u, v) => [u * TAU * 5.2, v * 26], true),
  slab: surface(110, 14, (u, v) => { const a = u * TAU, r = v * bump(a, 0, .009); return [Math.cos(a) * r, Math.sin(a) * r, 0]; }, (u, v) => [v, u]),
  short: surface(48, 6, (u, v) => { const a = u * TAU, y = -v * 5, r = bump(a, y, .008); return [Math.cos(a) * r, y, Math.sin(a) * r]; }, (u, v) => [u * TAU, v * 5], true),
  tower: surface(40, 12, (u, v) => { const a = u * TAU, r = (1 + .22 * (1 - v) ** 6) * bump(a, v * 9, .02); return [Math.cos(a) * r, v * 10, Math.sin(a) * r]; }, (u, v) => [u * TAU, v * 10]),
  roof: surface(40, 4, (u, v) => { const a = u * TAU, r = v * bump(a, 9, .02); return [Math.cos(a) * r, 0, Math.sin(a) * r]; }, (u, v) => [v, u], true),
  ground: surface(4, 4, (u, v) => [(u - .5) * 160, 0, (v - .5) * 160], (u, v) => [(v - .5) * 160, (u - .5) * 160], true),
  wall: surface(4, 4, (u, v) => [(u - .5) * 24, v * 12, 0], (u, v) => [(u - .5) * 24, v * 12]),
  post: tube(t => t < .8 ? [0, t / .8 * 4.4, 0] : [(1 - Math.cos((t - .8) / .2 * 1.6)) * .55, 4.4 + Math.sin((t - .8) / .2 * 1.6) * .5, 0], .055, 40, 10), shade: lathe([[.42, 0], [.36, .10], [.12, .24], [.05, .34]], 26, { steps: 3 }), bulb: ball(.13, 14, 10),
});
parts.star = (() => { // the flash of a shot: spikes around +z
  const data = [], index = []; for (let i = 0; i < 9; i++) { const a = i / 9 * TAU, l = i % 2 ? .28 : .52, b = data.length / 8; const e = [Math.cos(a) * l, Math.sin(a) * l, .1], s = [Math.cos(a + .35) * .12, Math.sin(a + .35) * .12, 0], r = [Math.cos(a - .35) * .12, Math.sin(a - .35) * .12, 0]; for (const p of [[0, 0, .12], s, e, r]) data.push(...p, 0, 0, 1, p[0], p[1]); index.push(b, b + 1, b + 2, b, b + 2, b + 3); } return { data, index };
})();

export const makeMeshes = ink => Object.fromEntries(Object.entries(parts).map(([k, m]) => [k, ink.mesh(m)]));

const skin = mat(c('#f7cda0'), c('#d2925f'), { flat: .55, shade: .15 }), felt = mat(CREAM, c('#d9bd88'), { grain: 5 }), cloth = mat(c('#dcc79c'), c('#6f5a41'), { grain: 5 }), black = mat(c('#5a4f49'), c('#2a2320')), solid = mat(INK, INK, { flat: 1, outline: 0 }), white = mat([1, 1, 1], [1, 1, 1], { flat: .8, shade: .3 }), gold = mat(GOLD, c('#a86f00')), steel = mat(c('#e9e4da'), c('#7f7a78')), fur = mat(c('#3a302b'), INK, { outline: 0 });
const noOut = m => ({ ...m, outline: 0 });

// the joint of two bones from a to b, bent towards pole
function joint(a, b, l1, l2, pole) {
  let d = V.sub(b, a), l = V.len(d); const max = (l1 + l2) * .999; if (l > max) { d = V.mul(d, max / l); l = max; }
  const x = (l1 * l1 - l2 * l2 + l * l) / (2 * l), h = Math.sqrt(Math.max(0, l1 * l1 - x * x)), n = V.norm(d);
  const side = V.norm(V.sub(pole, V.mul(n, V.dot(pole, n))));
  return [V.add(V.add(a, V.mul(n, x)), V.mul(side, h)), V.add(a, d)];
}

// The detective, facing +z, 2.1 high. pose: at, yaw, walk (phase), stride, lean, crouch, twist (yaw of the
// chest), look [yaw, pitch], left/right (hands, in the space of the chest), hold (lens|gun|torch|none in the
// right hand), aim (direction of what is held), eye (lens at the eye), blink, brow, smile, hat (lift), tip
export function detective(g, out, pose) {
  const p = { yaw: 0, walk: 0, stride: 0, lean: 0, crouch: 0, twist: 0, look: [0, 0], left: [.42, .78, .10], right: [-.42, .78, .10], hold: 'none', aim: [0, 0, 1], blink: 0, brow: 0, smile: 0, hat: 0, hatTurn: 0, scale: 1, ...pose };
  const cl = p.clip ? m => ({ ...m, clip: p.clip }) : m => m, put = (k, m, x) => out.push([g[k], cl(m), x]);
  const root = M.mul(M.t(...p.at), M.ry(p.yaw), M.s(p.scale)), bob = Math.abs(Math.sin(p.walk)) * .045 * p.stride - p.crouch;
  // legs
  for (const s of [1, -1]) {
    const f = p.walk + (s > 0 ? 0 : Math.PI), fz = Math.cos(f) * .26 * p.stride, fy = Math.max(0, -Math.sin(f)) * .13 * p.stride;
    const hip = [s * .13, .52 + bob, 0], foot = [s * (.15 + .05 * p.crouch), .10 + fy, fz];
    const [knee, end] = joint(hip, foot, .26, .24, [0, 0, 1]);
    put('trouser', black, M.mul(root, M.along(hip, knee))); put('shin', black, M.mul(root, M.along(knee, end)));
    put('shoe', black, M.mul(root, M.t(end[0], end[1] - .055, end[2]), M.rx(Math.max(0, -Math.sin(f)) * .5 * p.stride)));
  }
  const body = M.mul(root, M.t(0, bob + .5, 0), M.rx(p.lean), M.t(0, -.5, 0)), chest = M.mul(body, M.ry(p.twist));
  put('coat', { ...cloth, pat: 5 }, M.mul(chest, M.s(1, 1, .86))); put('collar', cloth, M.mul(chest, M.rx(.05)));
  put('belt', black, M.mul(chest, M.t(0, .84, 0), M.s(1, 1, .88))); put('frame', gold, M.mul(chest, M.t(.02, .84, .33), M.s(2.1, 1.1, .12)));
  // the head and what it wears
  const head = M.mul(chest, M.t(0, 1.555, .03), M.ry(p.look[0]), M.rx(p.look[1])), on = (x, y, z) => M.mul(head, M.t(x, y, z));
  put('head', skin, M.mul(head, M.s(1, .98, .98))); put('nose', { ...skin, lit: c('#f3a072'), mid: c('#c96a42') }, M.mul(on(0, -.03, .275), M.s(1.05, .92, 1.1)));
  for (const s of [1, -1]) {
    put('ear', skin, M.mul(on(s * .25, -.02, 0), M.s(.5, 1, .8)));
    const shut = clamp(p.blink);
    if (shut < .8) { put('eye', white, M.mul(on(s * .098, .075, .20), M.s(1, 1.15 * (1 - shut), 1))); put('pupil', solid, M.mul(on(s * .098 + (p.gaze?.[0] ?? 0) * .03, .072 + (p.gaze?.[1] ?? 0) * .03, .245), M.s(1, 1.2 * (1 - shut), .8))); }
    else put('smile', { ...solid }, M.mul(on(s * .098, .07, .262), M.s(.6, -.9, 1)));
    put('brow', fur, M.mul(on(s * .10, .155 + .02 * Math.max(0, -p.brow), .245), M.rz(s * .5 * p.brow), M.s(1.15)));
    put('whisker', fur, M.mul(on(0, -.105 + .015 * p.smile, .275), M.s(s, 1 + .1 * p.smile, 1), M.rz(.32 * p.smile)));
  }
  if (p.smile > .2) put('smile', solid, M.mul(on(0, -.150, .245), M.s(1.1 + .4 * p.smile, .8 + 1.2 * p.smile, 1.2)));
  const hat = M.mul(on(0, .155 + p.hat, -.01), M.rx(-.10 + p.hat * .8 + (p.hatPitch ?? 0)), M.rz(-.07), M.ry(p.hatTurn));
  if (!p.bare) { put('brim', felt, hat); put('crown', felt, hat); put('band', { ...mat(INK, INK), pat: 7, p: [0, .105, 0, 0], outline: 0 }, M.mul(hat, BAND)); }
  // arms; what is held
  for (const s of [1, -1]) {
    const to = s > 0 ? p.left : p.right, shoulder = [s * .30, 1.17, 0], [elbow, wrist] = joint(shoulder, to, .30, .24, s > 0 ? p.poleL ?? [.8, -.7, -.5] : p.poleR ?? [-.8, -.7, -.5]);
    put('sleeve', cloth, M.mul(chest, M.along(shoulder, elbow))); put('cuff', cloth, M.mul(chest, M.along(elbow, wrist)));
    const past = V.add(wrist, V.mul(V.norm(V.sub(wrist, elbow)), .10)); put('hand', skin, M.mul(chest, M.t(...past)));
    if (s < 0) p.tool = M.at(chest, V.add(past, V.mul(V.norm(p.aim), .44)));
    if (s < 0 && p.hold !== 'none') held(put, chest, past, p);
    if (s > 0 && p.holdL) held(put, chest, past, { ...p, hold: p.holdL, aim: p.aimL ?? p.aim });
  }
  return { head: M.at(head, [0, .05, .2]), root, tool: p.tool };
}
function held(put, chest, at, p) {
  const aim = V.norm(p.aim), base = M.mul(chest, M.along(at, V.add(at, aim), [0, 1, 0]));
  if (p.hold === 'lens') {
    put('stick', black, base); const ring = M.mul(base, M.t(0, .46, 0), M.ry(p.lensTurn ?? 0));
    put('ring', gold, ring); if (p.eye) { put('bigEye', white, M.mul(ring, M.t(0, 0, -.07), M.s(1.1, 1.1, .5))); put('bigPupil', solid, M.mul(ring, M.t((p.gaze?.[0] ?? 0) * .04, (p.gaze?.[1] ?? 0) * .04, .0), M.s(1, 1, .4))); }
    else put('glass', { ...mat(c('#f4fbf3'), c('#bcd9d2')), outline: 0, flat: .55, noShadow: true }, ring);
  } else if (p.hold === 'gun') {
    put('barrel', steel, M.mul(base, M.t(0, .06, .055))); put('drum', steel, M.mul(base, M.t(0, .07, .03))); put('grip', black, M.mul(base, M.t(0, 0, -.03), M.rx(-Math.PI / 2 + .25)));
  } else if (p.hold === 'torch') put('torch', steel, M.mul(base, M.t(0, -.08, 0)));
  else if (p.hold === 'tag') { put('peg', steel, base); put('tag', { ...mat(GOLD, c('#c98f00')), flat: .4 }, M.mul(base, M.t(0, .52, 0))); }
}

// The bug, facing +z, a shell 1.1 long on the ground. pose: at, yaw, pitch, scale, walk, stride, open (the
// shell), look, mouth, smile, blink, gaze, laugh, clip
export function bug(g, out, pose) {
  const p = { yaw: 0, pitch: 0, roll: 0, scale: 1, walk: 0, stride: 0, open: 0, look: [0, 0], mouth: 0, smile: 1, blink: 0, gaze: [0, 0], squash: 0, tuck: 0, feel: 0, ...pose };
  const cl = p.clip ? m => ({ ...m, clip: p.clip }) : m => m, put = (k, m, x) => out.push([g[k], cl(m), x]);
  const root = M.mul(M.t(...p.at), M.ry(p.yaw), M.s(p.scale)), body = M.mul(root, M.t(0, .36, 0), M.rx(p.pitch), M.rz(p.roll), M.s(1 + p.squash * .5, 1 - p.squash, 1 + p.squash * .5));
  const shell = mat(p.colour?.[0] ?? GREEN, p.colour?.[1] ?? GREEN_D, { pat: 6, grain: 4 });
  put('belly', mat(c('#4b3a30'), INK), M.mul(body, M.t(0, .02, 0), M.s(.98, .62, 1.28)));
  for (const s of [1, -1]) put(s > 0 ? 'wing' : 'wingL', shell, M.mul(body, M.t(0, .02, .50), M.rx(p.open * .75), M.ry(s * -p.open * .85), M.rz(-s * p.open * .5), M.t(0, 0, -.50)));
  for (const s of [1, -1]) for (let i = 0; i < 3; i++) {
    const z = .30 - i * .30, f = p.walk + i * 2.1 + (s > 0 ? 0 : Math.PI), hip = [s * .30, -.04, z];
    const foot = V.mix([s * (.56 + .04 * i), -.36 + Math.max(0, Math.sin(f)) * .12 * p.stride, z + (1 - i) * .16 + Math.cos(f) * .13 * p.stride], [s * .5, -.20, z - .25], p.tuck);
    const [knee, end] = joint(hip, foot, .20, .22, [s * .4, 1, 0]);
    put('bugLeg', black, M.mul(body, M.along(hip, knee))); put('bugShin', black, M.mul(body, M.along(knee, end)));
  }
  const head = M.mul(body, M.t(0, .14, .60), M.ry(p.look[0]), M.rx(p.look[1] - p.pitch * .6));
  put('bugHead', { ...mat(c('#fbe6b4'), c('#cda35f')), pat: 4, p: [p.mouth, p.smile, 0, 0] }, head);
  for (const s of [1, -1]) {
    const eye = M.mul(head, M.t(s * .125, .10, .235)), b = clamp(p.blink);
    if (b < .85) { put('bugEye', { ...white, outline: 1.2, flat: p.glow ? 1 : .85 }, M.mul(eye, M.s(1, 1.2 * (1 - b), .8))); put('bugPupil', solid, M.mul(eye, M.t(p.gaze[0] * .05, p.gaze[1] * .05, .075), M.s(1, 1.25 * (1 - b), .7))); }
    else if (!p.gone) put('squint', { ...solid, lit: CREAM, mid: CREAM }, M.mul(eye, M.t(0, -.03, .09)));
    put('feeler', black, M.mul(head, M.t(s * .10, .25, .04), M.s(s, 1, 1), M.rx(.2 * Math.sin(p.feel + s)), M.rz(.12 * Math.sin(p.feel * 1.3 + s * 2))));
  }
  if (p.tear) put('tear', { ...mat(c('#bfeaf2'), c('#6fb8c6')), flat: .6 }, M.mul(head, M.t(.31, .02, .16 + .02), M.s(1, 1.5, 1)));
  return { head: M.at(head, [0, 0, 0]) };
}

// ---- the sets
const wood = mat(c('#f3cf93'), c('#bd8248')), bark = mat(c('#a8683c'), c('#5b321c'), { grain: 2.2 });
export const holes = list => { const a = new Float32Array(32); list.slice(0, 8).forEach((h, i) => a.set([h[0], h[1], h[2], h[3] ?? .3], i * 4)); return a; };
// a log lying along z, its cut at z facing +z
export function lyingLog(g, out, { at, r, seed = 0, holes: list = [], seen = 0, big = false, turn = 0, colours = 1, wear = {} }) {
  const m = M.mul(M.t(...at), M.rz(turn));
  out.push([g.slab, { ...wood, pat: 1, outline: 0, grain: 2 / Math.sqrt(r), p: [1, seed, seen, colours], holes: holes(list), ...wear }, M.mul(m, M.s(r))]);
  out.push([big ? g.bigTrunk : g.short, { ...bark, pat: 2, p: [0, 1, 0, 0], outline: 2.2, ...wear }, M.mul(m, M.rx(Math.PI / 2), big ? M.s(r / 5.2) : M.s(r))]);
}
// the trunk lying along x that the trail runs on, r 3; its mesh axis y → world x
export function trailTrunk(g, out, { at, grown, from }) {
  out.push([g.trunk, { ...bark, pat: 2, p: [grown, 3, 1, 0], q: [TAU * 3 * .115, from, 0, 0], outline: 2.2, grain: 1.6 }, M.mul(M.t(...at), M.rz(-Math.PI / 2), M.ry(Math.PI))]);
}
const hash = n => { const x = Math.sin(n * 127.1) * 43758.5453; return x - Math.floor(x); };
// a town of standing trunks between x0 and x1, in layers going pale
export function town(g, out, { x0, x1, z, layers = 3, n = 9, sky, seed = 1, lit = .22, h = 1, fade = 0 }) {
  for (let l = 0; l < layers; l++) for (let i = 0; i < n; i++) {
    const k = hash(seed + l * 31 + i), q = hash(seed + l * 17 + i * 3 + .5), r = 1.1 + q * 1.5, y = (5 + k * 9 + l * 3.5) * h, x = x0 + (i + .15 + .7 * k) / n * (x1 - x0), far = (l + .6) / layers;
    const tone = m => V.mix(m, sky, fade + far * (.86 - fade)), m = { lit: tone(c('#b5663c')), mid: tone(c('#5e2f1c')), ink: tone(INK), outline: l ? 0 : 1.4, noShadow: true, grain: 1.2 };
    out.push([g.tower, { ...m, pat: 3, p: [i * 7 + l * 3 + seed, lit, .52 / r, 0] }, M.mul(M.t(x, -.1, z - l * 9 - q * 3), M.ry(k * 6), M.s(r, y / 10, r))]);
    out.push([g.roof, { ...m, lit: tone(c('#f0cf98')), mid: tone(c('#bd8248')), flat: .3 }, M.mul(M.t(x, y - .1, z - l * 9 - q * 3), M.s(r))]);
  }
}
export function ground(g, out, lit = c('#a8482c'), mid = c('#4a1d12')) { out.push([g.ground, { ...mat(lit, mid), pat: 9, outline: 0, grain: 1.1, noShadow: true }, M.id()]); }
export function lamp(g, out, at, yaw = 0, on = 1) {
  const m = M.mul(M.t(...at), M.ry(yaw)); out.push([g.post, black, m]); out.push([g.shade, black, M.mul(m, M.t(.58, 4.62, 0))]); out.push([g.bulb, { ...mat(CREAM, GOLD), flat: on, noShadow: true }, M.mul(m, M.t(.58, 4.6, 0))]);
}
export function marker(g, out, at, n, yaw = 0, rise = 1) {
  if (rise <= 0) return; const m = M.mul(M.t(at[0], at[1] - .5 * (1 - rise), at[2]), M.ry(yaw), M.s(1.15));
  out.push([g.peg, steel, m]); out.push([g.tag, { ...mat(GOLD, c('#c98f00')), flat: .35 }, M.mul(m, M.t(0, .52, 0))]);
  // an anchor cut on the card
  const k = (mesh, x) => out.push([mesh, solid, M.mul(m, M.t(0, .52, .014), x)]);
  k(g.peg, M.mul(M.t(0, -.07, 0), M.s(1, .36, 1))); k(g.peg, M.mul(M.t(-.05, .045, 0), M.rz(-Math.PI / 2), M.s(1, .24, 1))); k(g.smile, M.mul(M.t(0, -.045, 0), M.s(.95, .9, .1))); k(g.ring, M.mul(M.t(0, .09, 0), M.s(.14, .14, .3)));
}
export function flash(g, out, at, dir, size, turn = 0) { if (size > 0) { const m = M.mul(M.t(...at), M.rz(turn + Math.atan2(dir[1], dir[0])), M.s(size * 1.5)); out.push([g.star, { ...mat(GOLD, GOLD), flat: 1, outline: 0, noShadow: true }, m]); out.push([g.star, { ...mat([1, 1, .95], [1, 1, .95]), flat: 1, outline: 0, noShadow: true }, M.mul(m, M.t(0, 0, .03), M.rz(.4), M.s(.55))]); } }
export { mat, solid, steel, gold, wood, bark, white, noOut };
