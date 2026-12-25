// The solved cases on the wall of the last act: seven kinds of bugs, each with a body and a habit of its own, told by its shape,
// and one pinned by mistake.
// They are pinned to the log itself. A specimen lies around the origin on the cut, about 1 wide and high: x to the right, y up,
// z towards the viewer. What doesn't move by itself is cast in one piece (join).
import { V, M, surface, ball, tube, box, join, colour as c } from './engine.js';
import { mat, INK, CREAM, GOLD } from './actors.js';

const TAU = Math.PI * 2, sin = Math.sin, cos = Math.cos;
const clamp = x => Math.min(1, Math.max(0, x)), ease = (a, b, x) => { const t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t); };

// ---- what they are made of
export const parts = {}; // the meshes of the cases, for makeMeshes
const BALL = ball(1, 24, 16), BEAD = ball(1, 11, 7);
const at = (x, y, z, sx = 1, sy = sx, sz = sx, turn = 0) => M.mul(M.t(x, y, z), M.rz(turn), M.s(sx, sy, sz));
const paint = (lit, mid, more) => mat(c(lit), c(mid), { grain: 9, ...more });
const black = paint('#4a403b', '#211b19'), ink = mat(INK, INK, { flat: 1, outline: 0 }), white = mat([1, 1, .97], c('#e8dcc0'), { flat: .8, outline: 1.2 }), cream = mat(CREAM, c('#d9bd88'), { grain: 9 });

// A line through the points: a leg, a feeler, a stitch
const line = (r, ...points) => tube(t => { const x = Math.min(points.length - 1.001, Math.max(0, t) * (points.length - 1)), i = Math.floor(x); return V.mix(points[i], points[i + 1], x - i); }, t => r * (1.15 - .45 * t), (points.length - 1) * 3, 5);
// A half circle over a body `rx` wide and `rz` high at the height `y`: a band from `y` to `y + wide`, slanting
const strap = (rx, ry, rz, y, wide, slant = 0) => surface(18, 3, (u, v) => { const a = u * Math.PI, h = y + wide * v + slant * cos(a), k = Math.sqrt(Math.max(0, 1 - (h / ry) ** 2)); return [cos(a) * rx * k, h, sin(a) * rz * k]; }, (u, v) => [v * .1, u]);
const eye = (x, y, z, r, px, py) => [[BEAD, white, at(x, y, z, r, r * 1.12, r * .7)], [BEAD, ink, at(x + px * r * .4, y + py * r * .4, z + r * .5, r * .46, r * .52, r * .4)]];
const both = make => [1, -1].flatMap(make);

// Casts a figure: a mesh for every material. Gives what to draw: [[name of the mesh, material], ...]
function cast(name, pieces) {
  const by = new Map();
  for (const [mesh, material, m = M.id()] of pieces) by.set(material, [...by.get(material) ?? [], [mesh, m]]);
  return [...by].map(([material, list], i) => { parts[name + i] = join(list); return [name + i, material]; });
}

// ---- 1947: the first one, a moth. It was taped into the log, and so it is here
const fan = (from, to, radius, near, far, z) => surface(8, 26, (u, v) => { const a = from + (to - from) * v, r = radius(v) * (near + (far - near) * u); return [.03 + cos(a) * r, .04 + sin(a) * r, z + .035 * sin(u * 2.2)]; }, (u, v) => [v * 1.5, u * .5]);
const fore = v => (v < .3 ? .47 - 1.3 * (v - .3) ** 2 : .47 - .30 * (v - .3) ** 2) + .008 * sin(v * 42), hind = v => .27 + .07 * sin(v * 2.6) + .009 * sin(v * 34);
const brown = paint('#c08a4e', '#6f4522'), pale = paint('#ecd3a0', '#a98049'), dark = paint('#7d4d2a', '#3c2110', { outline: 0 }), light = paint('#f7e6bf', '#c9a871', { outline: 0 }), fuzz = paint('#d9b683', '#7a5530', { grain: 22 });
const mothWing = [
  [fan(-.05, -1.45, hind, 0, 1, .015), pale], [fan(-.10, -1.40, hind, .70, .80, .022), dark],
  [fan(1.02, -.16, fore, 0, 1, .032), brown], [fan(.98, -.12, fore, .74, .83, .040), dark], [fan(.98, -.12, fore, .88, .93, .042), light],
  [BEAD, light, at(.24, .19, .075, .058, .058, .012)], [BEAD, dark, at(.24, .19, .082, .042, .042, .012)], [BEAD, light, at(.225, .205, .092, .013, .013, .006)],
];
const feather = surface(4, 18, (u, v) => [.02 + .19 * v ** 1.4 + (u - .5) * .058 * sin(Math.min(1, v * 1.15) * Math.PI) ** .7, .17 + .20 * v ** .8, .07 + .02 * v], (u, v) => [v * 1.5, u * .1]);
const mothRight = cast('mothRight', mothWing), mothLeft = cast('mothLeft', mothWing.map(([mesh, material, m = M.id()]) => [mesh, material, M.mul(M.s(-1, 1, 1), m)]));
const moth = cast('moth', [
  ...[0, 1, 2, 3, 4].map(i => [BEAD, i % 2 ? dark : fuzz, at(0, -.05 - i * .052, .06, .056 - i * .007, .038, .05 - i * .006)]),
  [BALL, fuzz, at(0, .04, .075, .066, .088, .062)], [BALL, cream, at(0, .115, .085, .060, .034, .052)], [BALL, fuzz, at(0, .155, .085, .046, .040, .042)],
  ...both(s => [[BEAD, ink, at(s * .034, .165, .108, .020)], [BEAD, white, at(s * .034 + .006, .172, .124, .006)], [feather, pale, M.s(s, 1, 1)]]),
  [surface(26, 3, (u, v) => { const x = (u - .5) * .74, y = (v - .5) * .13; return [x + .012 * sin(v * 19) * (u > .5 ? 1 : -1), y - .135 + x * .16, .066 + .056 * Math.exp(-((x / .075) ** 2))]; }, (u, v) => [u, v]), paint('#fff0b4', '#e0c56e', { flat: .45 })],
]);
function drawMoth(put, t) {
  const beat = .16 * Math.max(0, sin(t * 1.3)) ** 6 * (1 + sin(t * 31)) / 2; // it still tries, now and then
  for (const p of mothRight) put(p, M.ry(-beat)); for (const p of mothLeft) put(p, M.ry(beat)); for (const p of moth) put(p);
}

// ---- Race: two of them at the line, and it depends on the day who is first
function racer(name, shell, shade, side) {
  const body = paint(shell, shade), leg = (x, y, kx, ky, fx, fy) => [line(.011, [x, y, .06], [kx, ky, .10], [fx, fy, .015]), black];
  return cast(name, [
    [BALL, body, at(0, -.05, .075, .092, .185, .070)], [BALL, cream, at(0, -.05, .078, .024, .187, .071)], [BALL, cream, at(0, -.07, .092, .047, .047, .058)],
    [box(.013, .055, .004), ink, at(.002, -.072, .152)], [BALL, black, at(0, .125, .070, .064, .050, .050)], [BALL, body, at(0, .185, .070, .062, .052, .050)],
    ...both(s => [leg(s * .06, .10, s * .125, .17, s * .15, .27), leg(s * .08, 0, s * .155, .02, s * .175, -.09), leg(s * .07, -.12, s * .135, -.18, s * .12, -.31), [line(.006, [s * .025, .22, .08], [s * .06, .28, .10], [s * .09, .24 - .02 * s * side, .10]), black]]),
    ...both(s => eye(s * .036, .205, .112, .034, side, .2)),
  ]);
}
const red = racer('red', '#e2553a', '#7d2010', 1), blue = racer('blue', '#5f8fc6', '#213a5c', -1);
const SQUARE = box(.09, .06, .008);
const track = cast('track', Array.from({ length: 16 }, (_, i) => [SQUARE, (i + (i / 8 | 0)) % 2 ? ink : cream, at((i % 8 - 3.5) * .09, .46 - (i / 8 | 0) * .06, .012)]));
function drawRace(put, t) {
  const lead = .05 * sin(t * .9), run = sin(t * 13) * .03;
  for (const p of track) put(p); for (const p of red) put(p, at(-.225, .03 + lead, 0, 1, 1, 1, run)); for (const p of blue) put(p, at(.225, .03 - lead, 0, 1, 1, 1, -run));
}

// ---- Leak: takes a little every time, gives nothing back, and still grows
const amber = paint('#f3ab2c', '#a35a12'), honey = paint('#d98614', '#7c410c', { outline: 0 }), snout = paint('#8a5426', '#3f2210');
const belly = cast('belly', [
  [BALL, amber, at(0, 0, .11, .315, .305, .185)], [BEAD, light, at(-.135, .125, .245, .055, .034, .012, .7)], [BEAD, light, at(-.195, .045, .235, .017, .017, .010)],
  ...[-.17, -.05, .08].map(y => [strap(.319, .309, .188, y, .020), honey, M.t(0, 0, .11)]),
]);
const eater = cast('eater', [
  [BALL, snout, at(0, .33, .12, .092, .075, .065)], ...both(s => eye(s * .044, .352, .172, .034, -s * .5, -1)), [line(.007, [-.035, .30, .180], [0, .287, .188], [.035, .30, .180]), ink],
  ...both(s => [[line(.008, [s * .04, .385, .13], [s * .07, .45, .14], [s * .12, .465, .13]), black], ...[.19, .02, -.15].map(y => [line(.013, [s * .255, y, .08], [s * .375, y + .035, .08], [s * .405, y - .05, .03]), black])]),
]);
const drop = cast('drop', [[BEAD, amber, at(0, 0, 0, .036, .046, .032)], [BEAD, amber, at(0, .035, 0, .018, .042, .018)]]);
function drawLeak(put, t) {
  const swell = 1 + .035 * sin(t * 1.1), x = (t * .31) % 1, fall = Math.max(0, x - .45) / .55;
  for (const p of eater) put(p, M.t(0, .02, 0)); for (const p of belly) put(p, at(0, -.02, 0, swell * 1.02, swell, swell));
  for (const p of drop) put(p, at(.235, -.27 - 1.2 * fall * fall, .10, .35 + .65 * ease(0, .4, x)));
}

// ---- Loop: a centipede that has nearly caught somebody
const LINKS = 25, rust = paint('#e07a3a', '#7f3012'), sandy = paint('#f3cf86', '#a8763a');
const around = (i, r = .275) => { const a = .32 + i * (TAU - .52) / LINKS; return [cos(-a) * r, sin(-a) * r, a]; };
const loop = cast('loop', [
  ...Array.from({ length: LINKS }, (_, i) => i).flatMap(i => {
    const [x, y, a] = around(i), k = 1 - .5 * (i / LINKS) ** 2, w = .046 * k, foot = (r, back) => { const b = -a + back; return [cos(b) * r, sin(b) * r, .012]; };
    return [[BEAD, i % 2 ? rust : sandy, at(x, y, .055, w * 1.25, w, w * 1.05, -a)], [line(.0075, [x, y, .05], [cos(-a) * (.275 + .075 * k), sin(-a) * (.275 + .075 * k), .06], foot(.275 + .115 * k, .10)), black], [line(.0075, [x, y, .05], [cos(-a) * (.275 - .065 * k), sin(-a) * (.275 - .065 * k), .06], foot(.275 - .10 * k, .13)), black]];
  }),
  [BALL, rust, at(cos(-.12) * .275, sin(-.12) * .275, .075, .075, .072, .062)], [BEAD, ink, at(.276, .040, .085, .036, .022, .030)],
  ...both(s => [...eye(.275 + s * .042, .018, .128, .036, 0, 1), [line(.009, [.275 + s * .045, .03, .07], [.275 + s * .062, .085, .07], [.275 + s * .018, .115, .06]), black], [line(.006, [.275 + s * .035, -.01, .12], [.275 + s * .12, .05, .13], [.275 + s * .15, .13, .11]), black]]),
]);
const drawLoop = (put, t) => { for (const p of loop) put(p, M.rz(1.9 + t * .55)); };

// ---- Deadlock: after you. No, after you
function stag(name, shell, shade) { // faces +x, its horns over the origin
  const body = paint(shell, shade), horn = s => [line(.020, [-.09, s * .035, .075], [-.02, s * .105, .085], [.075, s * .105, .085], [.125, s * .035, .08]), black];
  return cast(name, [
    [BALL, body, at(-.345, 0, .085, .165, .130, .085)], [BALL, ink, at(-.345, 0, .0875, .166, .006, .085)], [BALL, black, at(-.185, 0, .080, .055, .108, .068)], [BALL, body, at(-.115, 0, .080, .052, .078, .058)],
    ...both(s => [horn(s), [line(.014, [.028, s * .108, .085], [.045, s * .060, .085]), black], ...eye(-.100, s * .046, .128, .030, 1, 0), [line(.010, [-.125, s * .085, .150], [-.070, s * .030, .158]), ink],
      ...[[-.20, .10, -.10, .21, -.19, .27], [-.33, .12, -.33, .23, -.42, .27], [-.44, .09, -.50, .19, -.58, .20]].map(([x, y, kx, ky, fx, fy]) => [line(.012, [x, s * y, .06], [kx, s * ky, .10], [fx, s * fy, .015]), black])]),
  ]);
}
const navy = stag('navy', '#5b78a8', '#1d2c47'), wine = stag('wine', '#a8443a', '#46120f');
function drawDeadlock(put, t) {
  const push = .012 * sin(t * 1.7), shake = .012 * sin(t * 27) * Math.max(0, sin(t * 1.7));
  const lean = M.mul(M.t(0, .055, 0), M.rz(.30 + shake), M.s(.92)); // the horns of one go through the horns of the other
  for (const p of navy) put(p, M.mul(lean, M.t(push - .035, .028, 0))); for (const p of wine) put(p, M.mul(lean, M.rz(Math.PI), M.t(-push - .035, .028, .012)));
}

// ---- Reopened: buried twice, sewn up, pinned with three pins, and still twitching
const dead = paint('#a9bd84', '#4f6038'), gauze = paint('#fff6e2', '#cdbb95', { outline: 1.1 }), patch = paint('#e08a4a', '#8a4318');
const zombie = cast('zombie', [
  [BALL, dead, at(0, -.07, .085, .195, .235, .110)], [BALL, ink, at(0, -.07, .088, .006, .236, .1105)], [BALL, dead, at(0, .20, .085, .120, .095, .075)],
  [strap(.200, .240, .116, -.02, .055, .035), gauze, M.t(0, -.07, .085)], [strap(.200, .240, .116, -.06, .050, -.045), gauze, M.t(0, -.07, .085)], [strap(.124, .099, .080, .030, .032, .012), gauze, M.t(0, .20, .085)],
  [line(.010, [.19, -.075, .10], [.25, -.10, .06], [.27, -.17, .03]), gauze],
  [BEAD, patch, at(-.085, -.205, .150, .050, .044, .026)], ...[0, 1, 2, 3, 4, 5].map(i => { const a = i * TAU / 6; return [line(.0055, [-.085 + cos(a) * .034, -.205 + sin(a) * .030, .178], [-.085 + cos(a) * .064, -.205 + sin(a) * .056, .160]), ink]; }),
  [line(.006, [.06, -.17, .185], [.115, -.255, .150]), ink], ...[0, 1, 2, 3].map(i => [line(.005, [.050 + i * .017, -.200 - i * .017, .186 - i * .006], [.088 + i * .017, -.178 - i * .017, .180 - i * .008]), ink]),
  ...eye(-.050, .200, .148, .044, .1, .1), [BEAD, white, at(.054, .195, .148, .036, .038, .024)], [line(.0075, [.034, .217, .176], [.074, .173, .176]), ink], [line(.0075, [.074, .217, .176], [.034, .173, .176]), ink],
  [line(.0065, [-.045, .143, .150], [-.015, .131, .158], [.015, .143, .158], [.045, .130, .150]), ink],
  [line(.008, [-.05, .285, .09], [-.10, .37, .10], [-.17, .40, .09]), black], [line(.008, [.05, .285, .09], [.075, .345, .10], [.14, .315, .08], [.15, .27, .07]), black],
  ...both(s => [[.06, .10], [-.10, .02], [-.21, -.10]].slice(s > 0 ? 1 : 0).map(([y, lift]) => [line(.013, [s * .15, y, .07], [s * .285, y + lift * .6 + .02, .10], [s * .345, y + lift - .09, .015]), black])),
]);
const twitching = cast('twitching', [[line(.013, [0, 0, 0], [.13, .08, .04], [.20, .20, .01]), black]]);
function drawReopened(put, t) {
  const jerk = Math.max(0, sin(t * 2.1)) ** 12 * sin(t * 40) * .35;
  for (const p of zombie) put(p); for (const p of twitching) put(p, M.mul(M.t(.15, .06, .07), M.rz(jerk)));
}

// ---- Heisenbug: pinned, and nobody there. It is somewhere, as long as nobody looks
const faded = mat(c('#fff3d6'), c('#ecd9ae'), { flat: .8, outline: 0, noShadow: true });
const chalk = { ...ink, noShadow: true };
const dash = (cx, cy, rx, ry, n) => Array.from({ length: n }, (_, i) => { const a = i / n * TAU, w = .58 * TAU / n; return [tube(t => [cx + cos(a + w * t) * rx, cy + sin(a + w * t) * ry, .016], .012, 3, 5), chalk]; });
const outline = cast('outline', [
  [BALL, faded, at(0, -.06, 0, .205, .265, .010)], [BALL, faded, at(0, .235, 0, .125, .105, .010)], ...dash(0, -.06, .185, .245, 14), ...dash(0, .235, .105, .085, 7),
  ...both(s => [[.06, .10], [-.07, .01], [-.19, -.09]].flatMap(([y, d]) => [[line(.012, [s * .21, y, .016], [s * .27, y + d * .5 + .01, .016]), chalk], [line(.012, [s * .31, y + d * .8, .016], [s * .36, y + d - .03, .016]), chalk]])),
]);
const ghost = paint('#c7d3f3', '#7486bd');
const hiding = cast('hiding', [[BALL, ghost, at(0, 0, 0, .215, .190, .050)], ...both(s => [[BEAD, white, at(s * .078, .045, .040, .062, .074, .016)], [line(.011, [s * .06, .16, .01], [s * .11, .26, .015], [s * .19, .29, .015]), black]])]);
const glance = cast('glance', both(s => [[BEAD, ink, at(s * .078, .040, .055, .028, .035, .010)]])), finger = cast('finger', [[BEAD, ghost, at(0, 0, 0, .027, .050, .026)]]);
// x, y: the edge of the log. It ducks behind it but doesn't let go of it. There is little room between the log and the wall,
// so it is flattened there: what sticks out to the front shows through the cut
function drawHeisenbug(put, t, [x, y]) {
  for (const p of outline) put(p);
  const k = (t * .13 + .12) % 1, up = ease(.10, .17, k) * (1 - ease(.70, .73, k)), edge = M.mul(M.t(x, y, 0), M.rz(Math.atan2(y, x) - Math.PI / 2)), m = M.mul(edge, M.t(0, -.24 + .285 * up, -.110), M.rz(-.42), M.s(1, 1, .8));
  for (const p of hiding) put(p, m); for (const p of glance) put(p, M.mul(m, M.t(.018 * sin(t * 1.9), 0, 0)));
  for (const s of [-.285, -.225, .225, .285]) for (const p of finger) put(p, M.mul(edge, at(s, -.040, .020)));
}

// ---- Not a bug: a drake, hung up by mistake among them, feet up
const green = paint('#2f9a63', '#0e3a27'), chestnut = paint('#a8623a', '#47210f'), down = paint('#efe5cf', '#a8977b', { grain: 16 }), plume = paint('#c4b196', '#6b5945'), quill = paint('#75624f', '#2f241b'), azure = paint('#3f74dc', '#16306b'), tip = paint('#fffaf0', '#cdbfa6'), orange = paint('#f58f22', '#9d4707'), bill = paint('#fbc92e', '#b1760a'), tongue = paint('#f08a8a', '#a13b3f', { outline: 1.2 }), collar = paint('#fffdf4', '#d5c8ad');
// a feather from its root down, turned to the right
const quillAt = (x, y, z, turn, wide, long) => M.mul(M.t(x, y, z), M.rz(turn), M.t(0, -long / 2, 0), M.s(wide, long / 2, .016));
const bone = v => [.13 + .37 * v, -.09 + .17 * v - .05 * v * v]; // from the shoulder to the wrist
const wing = [
  ...Array.from({ length: 11 }, (_, i) => i).flatMap(i => { const v = i / 10, [x, y] = bone(v), far = i > 4, turn = .10 + 1.45 * v ** 1.3, long = far ? .25 + .05 * sin((v - .4) * 4) : .22; return [...far ? [] : [[BEAD, tip, quillAt(x, y, .034 + i * .003, turn, .034, long + .022)]], [BEAD, far ? quill : azure, quillAt(x, y, .038 + i * .003, turn, far ? .032 : .033, long)]]; }),
  ...Array.from({ length: 9 }, (_, i) => i).map(i => { const v = i / 8, [x, y] = bone(v); return [BEAD, plume, quillAt(x, y + .01, .072 + i * .002, .05 + 1.35 * v ** 1.3, .036, .135)]; }),
  ...Array.from({ length: 7 }, (_, i) => i).map(i => { const v = i / 6, [x, y] = bone(v); return [BEAD, down, quillAt(x, y + .025, .092 + i * .002, 1.2 * v ** 1.3, .038, .080)]; }),
];
const web = surface(4, 24, (u, v) => { const a = Math.PI / 2 + .62 - 1.24 * v, r = .165 * u * (.84 + .16 * cos(v * 2 * TAU)); return [cos(a) * r, sin(a) * r, .018 * sin(u * 3)]; }, (u, v) => [v * .2, u * .15]);
const foot = s => { const m = M.mul(M.t(s * .150, .375, .12), M.rz(-s * .42)); return [[line(.017, [s * .075, .17, .13], [s * .105, .28, .15], [s * .150, .385, .12]), orange], [web, orange, m], ...[-.56, 0, .56].map(a => [line(.010, [0, 0, .012], [sin(a) * .080, cos(a) * .080, .030], [sin(a) * .160, cos(a) * .160, .012]), orange, m])]; };
const drakeWing = [1, -1].map(s => cast(s > 0 ? 'drakeRight' : 'drakeLeft', wing.map(([mesh, material, m]) => [mesh, material, M.mul(M.s(s, 1, 1), m)])));
const drake = cast('drake', [
  ...[-.5, 0, .5].map(a => [BEAD, tip, M.mul(M.t(0, .17, .05), M.rz(Math.PI + a), M.t(0, -.08, 0), M.s(.036, .10, .018))]), [line(.012, [.02, .20, .10], [.03, .30, .12], [-.03, .33, .13], [-.05, .29, .13]), black],
  [BALL, down, at(0, .040, .115, .165, .205, .120)], [BALL, chestnut, at(0, -.115, .115, .150, .135, .118)], ...both(s => foot(s)),
  ...[-3, -2, -1, 0, 1, 2, 3].map(i => { const a = i * .46, x = sin(a) * .160; return [BEAD, chestnut, M.mul(M.t(x, -.045, .115 + .117 * cos(a)), M.ry(a), M.rz(-i * .05), M.t(0, .025, 0), M.s(.040, .062, .016))]; }),
  [line(.007, [.075, .245, .150], [.120, .268, .168], [.135, .245, .160]), tip], [line(.006, [.120, .262, .165], [.185, .290, .090], [.235, .262, .030]), tip], // the string of its tag
]);
const thread = mat([1, 1, .97], c('#fff3d6'), { flat: 1, outline: 1.2 }), CROSS = .036, cross = (x, y, z) => both(s => [[line(.0135, [x - CROSS, y - s * CROSS, z], [x, y, z + .008], [x + CROSS, y + s * CROSS, z]), thread]]);
const drakeHead = cast('drakeHead', [ // hangs from the neck, at the origin
  [line(.052, [0, .05, .10], [.012, -.06, .11], [-.005, -.15, .115]), green], [BALL, collar, at(.004, -.020, .102, .060, .022, .056)], [BALL, green, at(-.02, -.205, .125, .112, .100, .095)],
  [BALL, bill, M.mul(at(-.140, -.262, .165), M.rz(.62), M.s(.092, .034, .058))], [BALL, bill, M.mul(at(-.108, -.300, .155), M.rz(1.02), M.s(.072, .022, .046))], [line(.017, [-.115, -.275, .185], [-.165, -.325, .200], [-.160, -.385, .195]), tongue],
  [BEAD, ink, at(-.165, -.262, .218, .010, .006, .006, .6)], ...cross(-.062, -.195, .212), ...cross(.040, -.222, .216),
]);
const fallen = cast('fallen', [[BEAD, down, M.s(.030, .085, .010)], [line(.004, [0, -.10, .010], [0, .07, .010]), ink]]);
function drawDuck(put, t) {
  const swing = .10 * sin(t * 1.15), k = (t * .085) % 1 * 2.4, fall = ease(0, .12, k);
  drakeWing.forEach((wing, i) => { for (const p of wing) put(p, M.rz((i ? -1 : 1) * .025 * sin(t * 1.15 + 1))); });
  for (const p of drake) put(p); for (const p of drakeHead) put(p, M.mul(M.t(0, -.215, -.02), M.rz(swing), M.s(1.36, 1.22, 1.3)));
  if (k < 1) for (const p of fallen) put(p, M.mul(M.t(-.42 + .16 * sin(k * 15), -.24 - 1.7 * k, .20), M.rz(1.1 * cos(k * 15)), M.s(fall))); // a feather comes off it now and then
}

// The bugs of the wall, in the order of their words (rings.js): the scale, how much above its place, where the slip with the word lies and how it is turned, the
// part of its cell the word needs, the pins (the colour too, where it matters), the drawing
export const cases = [
  { size: 1.02, slip: [0, -.46, .06], wide: .40, pins: [], draw: drawMoth },
  { size: .96, slip: [0, -.40, -.04], wide: .42, pins: [[-.32, .43, .03], [.32, .43, .03]], draw: drawRace },
  { size: 1.00, slip: [-.10, -.46, .05], wide: .41, pins: [[.07, .08, .30]], draw: drawLeak },
  { size: 1.08, slip: [0, -.50, -.05], wide: .42, pins: [[0, 0]], draw: drawLoop },
  { size: 1.00, slip: [.12, -.34, .08], wide: .71, pins: [[-.34, -.02, .17], [.34, .13, .17]], draw: drawDeadlock },
  { size: 1.04, slip: [0, -.46, .05], wide: .70, pins: [[-.12, .02, .17], [.10, -.08, .17], [.02, .26, .16]], draw: drawReopened },
  { size: 1.00, slip: [0, -.46, -.05], wide: .74, pins: [[0, -.02]], draw: drawHeisenbug },
  { size: 1.06, up: .12, slip: [.555, .215, -.12], wide: .97, pins: [[0, .07, .23, 0]], draw: drawDuck },
];
export const PINS = [c('#e2432a'), GOLD, c('#5f8fc6')];
