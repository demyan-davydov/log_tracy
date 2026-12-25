// Cuts the display typeface of the site, "Tracy Cut": capitals carved with straight strokes of a
// knife, as on a woodblock. The small letters are the same capitals cut a second time, so a line in
// sentence case never repeats a letter exactly. Also packs the text faces of the app as WOFF2.
//   node scripts/utils/site-font/make.mjs      writes site/fonts/*.woff2
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { brotliCompressSync, constants } from "node:zlib";

const root = new URL("../../../", import.meta.url), out = new URL("site/fonts/", root);
mkdirSync(out, { recursive: true });

// Glyphs on a grid: 700 high, stems 128 wide. Contours of [x, y]; a second one that lies in the
// first is a hole ("-" before it). Widths include no side bearings.
// A new glyph goes last: the slips of the knife are drawn from one row of random numbers, one glyph after another, and a glyph
// put between others would change the shapes of all after it.
const G = {
  A: [330, [[0, 0], [100, 700], [230, 700], [330, 0], [205, 0], [194, 120], [136, 120], [125, 0]], [[148, 228], [182, 228], [166, 470]]],
  B: [310, [[0, 0], [0, 700], [215, 700], [292, 640], [292, 425], [236, 366], [310, 300], [310, 66], [226, 0]], [[128, 112], [172, 112], [182, 130], [182, 290], [170, 306], [128, 306]], [[128, 414], [160, 414], [168, 430], [168, 572], [158, 590], [128, 590]]],
  C: [300, [[70, 0], [0, 76], [0, 628], [70, 700], [232, 700], [300, 630], [300, 440], [172, 440], [172, 572], [128, 590], [128, 112], [172, 128], [172, 268], [300, 268], [300, 70], [230, 0]]],
  D: [310, [[0, 0], [0, 700], [226, 700], [310, 612], [310, 90], [224, 0]], [[128, 116], [168, 116], [182, 136], [182, 566], [168, 584], [128, 584]]],
  E: [258, [[0, 0], [0, 700], [252, 700], [252, 582], [128, 582], [128, 412], [226, 412], [226, 298], [128, 298], [128, 118], [258, 118], [258, 0]]],
  F: [250, [[0, 0], [0, 700], [250, 700], [250, 582], [128, 582], [128, 400], [224, 400], [224, 286], [128, 286], [128, 0]]],
  G: [306, [[70, 0], [0, 76], [0, 628], [70, 700], [236, 700], [304, 630], [304, 460], [176, 460], [176, 576], [128, 590], [128, 112], [178, 124], [178, 262], [150, 262], [150, 366], [306, 366], [306, 0], [226, 0], [212, 40], [180, 0]]],
  H: [316, [[0, 0], [0, 700], [128, 700], [128, 416], [188, 416], [188, 700], [316, 700], [316, 0], [188, 0], [188, 300], [128, 300], [128, 0]]],
  I: [130, [[0, 0], [0, 700], [130, 700], [130, 0]]],
  J: [236, [[40, 0], [0, 44], [0, 200], [118, 200], [118, 116], [108, 700], [236, 700], [236, 72], [168, 0]]],
  K: [326, [[0, 0], [0, 700], [128, 700], [128, 430], [186, 700], [318, 700], [232, 376], [326, 0], [190, 0], [128, 280], [128, 0]]],
  L: [244, [[0, 0], [0, 700], [128, 700], [128, 120], [244, 120], [244, 0]]],
  M: [420, [[0, 0], [0, 700], [168, 700], [212, 380], [254, 700], [420, 700], [420, 0], [300, 0], [300, 430], [250, 100], [172, 100], [120, 430], [120, 0]]],
  N: [322, [[0, 0], [0, 700], [122, 700], [204, 350], [204, 700], [322, 700], [322, 0], [212, 0], [118, 390], [118, 0]]],
  O: [310, [[72, 0], [0, 78], [0, 624], [72, 700], [238, 700], [310, 624], [310, 78], [238, 0]], [[128, 116], [182, 116], [182, 584], [128, 584]]],
  P: [302, [[0, 0], [0, 700], [226, 700], [302, 624], [302, 330], [226, 256], [128, 256], [128, 0]], [[128, 366], [164, 366], [176, 384], [176, 574], [164, 590], [128, 590]]],
  Q: [322, [[72, 0], [0, 78], [0, 624], [72, 700], [238, 700], [310, 624], [310, 96], [322, 20], [296, -76], [226, -30], [200, 0]], [[128, 116], [182, 116], [182, 584], [128, 584]]],
  R: [316, [[0, 0], [0, 700], [226, 700], [302, 624], [302, 392], [250, 328], [292, 270], [316, 0], [184, 0], [172, 254], [128, 270], [128, 0]], [[128, 376], [164, 376], [176, 392], [176, 574], [164, 590], [128, 590]]],
  S: [290, [[64, 0], [0, 64], [0, 226], [124, 226], [124, 118], [168, 116], [168, 224], [6, 420], [6, 632], [72, 700], [224, 700], [286, 636], [286, 486], [164, 486], [164, 586], [124, 586], [124, 468], [290, 272], [290, 68], [222, 0]]],
  T: [282, [[78, 0], [78, 580], [0, 580], [0, 700], [282, 700], [282, 580], [206, 580], [206, 0]]],
  U: [308, [[70, 0], [0, 76], [0, 700], [128, 700], [128, 116], [180, 116], [180, 700], [308, 700], [308, 76], [236, 0]]],
  V: [326, [[106, 0], [0, 700], [130, 700], [166, 250], [200, 700], [326, 700], [222, 0]]],
  W: [452, [[62, 0], [0, 700], [122, 700], [142, 290], [182, 640], [274, 640], [312, 290], [334, 700], [452, 700], [392, 0], [266, 0], [228, 330], [188, 0]]],
  X: [326, [[0, 0], [98, 356], [8, 700], [142, 700], [168, 530], [194, 700], [322, 700], [230, 356], [326, 0], [192, 0], [164, 190], [134, 0]]],
  Y: [320, [[96, 0], [96, 276], [0, 700], [132, 700], [162, 450], [192, 700], [320, 700], [224, 276], [224, 0]]],
  Z: [272, [[0, 0], [0, 112], [132, 582], [10, 582], [10, 700], [272, 700], [272, 592], [142, 120], [272, 120], [272, 0]]],
  0: [306, [[72, 0], [0, 78], [0, 624], [72, 700], [234, 700], [306, 624], [306, 78], [234, 0]], [[126, 116], [180, 116], [180, 584], [126, 584]]],
  1: [196, [[68, 0], [68, 520], [0, 520], [0, 600], [90, 700], [196, 700], [196, 0]]],
  2: [288, [[0, 0], [0, 116], [160, 410], [162, 584], [122, 584], [122, 456], [0, 456], [0, 632], [66, 700], [222, 700], [288, 632], [288, 420], [150, 120], [288, 120], [288, 0]]],
  3: [290, [[62, 0], [0, 64], [0, 232], [122, 232], [122, 116], [164, 116], [164, 298], [92, 312], [92, 410], [162, 418], [162, 586], [122, 586], [122, 480], [2, 480], [2, 634], [66, 700], [222, 700], [286, 636], [286, 416], [232, 362], [290, 304], [290, 66], [224, 0]]],
  4: [312, [[156, 0], [156, 140], [0, 140], [0, 250], [130, 700], [276, 700], [276, 250], [312, 250], [312, 140], [276, 140], [276, 0]], [[104, 250], [156, 250], [156, 474]]],
  5: [288, [[62, 0], [0, 62], [0, 214], [122, 214], [122, 114], [164, 114], [164, 340], [120, 340], [8, 320], [20, 700], [274, 700], [274, 584], [126, 584], [122, 440], [222, 446], [288, 384], [288, 66], [224, 0]]],
  6: [296, [[70, 0], [0, 72], [0, 630], [70, 700], [226, 700], [290, 634], [290, 490], [168, 490], [168, 588], [126, 588], [126, 420], [226, 426], [296, 356], [296, 70], [226, 0]], [[126, 112], [172, 112], [172, 316], [126, 316]]],
  7: [268, [[44, 0], [140, 580], [0, 580], [0, 700], [268, 700], [268, 588], [170, 0]]],
  8: [300, [[66, 0], [0, 66], [0, 300], [56, 358], [8, 412], [8, 636], [72, 700], [228, 700], [292, 636], [292, 412], [244, 358], [300, 300], [300, 66], [234, 0]], [[122, 108], [178, 108], [178, 300], [122, 300]], [[126, 414], [174, 414], [174, 592], [126, 592]]],
  9: [296, [[70, 0], [6, 66], [6, 210], [128, 210], [128, 112], [170, 112], [170, 280], [70, 274], [0, 344], [0, 630], [70, 700], [226, 700], [296, 628], [296, 70], [226, 0]], [[124, 384], [170, 384], [170, 588], [124, 588]]],
  ".": [128, [[0, 0], [0, 128], [128, 128], [128, 0]]],
  ",": [128, [[0, 0], [0, 128], [128, 128], [128, -6], [62, -120], [6, -120], [40, 0]]],
  "!": [132, [[0, 0], [0, 126], [130, 126], [130, 0]], [[18, 196], [0, 700], [132, 700], [112, 196]]],
  "?": [280, [[82, 0], [82, 126], [208, 126], [208, 0]], [[82, 196], [82, 330], [158, 430], [158, 586], [120, 586], [120, 470], [0, 470], [0, 634], [66, 700], [216, 700], [280, 636], [280, 410], [206, 306], [206, 196]]],
  "'": [114, [[24, 440], [0, 700], [114, 700], [86, 440]]],
  "\u2019": [120, [[8, 430], [36, 560], [0, 560], [0, 700], [120, 700], [120, 556], [62, 430]]],
  "-": [190, [[0, 270], [0, 392], [190, 392], [190, 270]]],
  "/": [250, [[0, -40], [138, 740], [250, 740], [112, -40]]],
  ":": [128, [[0, 60], [0, 186], [128, 186], [128, 60]], [[0, 390], [0, 516], [128, 516], [128, 390]]],
  "&": [350, [[70, 0], [0, 72], [0, 270], [64, 372], [30, 470], [30, 636], [92, 700], [220, 700], [280, 640], [280, 470], [196, 368], [232, 290], [240, 380], [350, 380], [300, 170], [350, 0], [222, 0], [212, 34], [174, 0]], [[122, 112], [168, 116], [184, 150], [130, 276], [118, 250]], [[142, 440], [176, 492], [176, 594], [138, 594], [136, 470]]],
  "%": [420, [[96, 0], [240, 700], [324, 700], [180, 0]], [[40, 360], [0, 400], [0, 660], [40, 700], [130, 700], [168, 660], [168, 400], [130, 360]], [[70, 440], [98, 440], [98, 620], [70, 620]], [[290, 0], [252, 40], [252, 300], [290, 340], [380, 340], [420, 300], [420, 40], [380, 0]], [[322, 80], [350, 80], [350, 260], [322, 260]]],
  "+": [260, [[74, 150], [74, 278], [0, 278], [0, 396], [74, 396], [74, 520], [190, 520], [190, 396], [260, 396], [260, 278], [190, 278], [190, 150]]],
  "ẞ": [330, [[0, 0], [0, 628], [70, 700], [300, 700], [300, 590], [236, 446], [330, 372], [330, 72], [258, 0], [168, 0], [168, 116], [202, 116], [202, 316], [160, 350], [160, 430], [190, 586], [128, 586], [128, 0]]],
};

// A letter with two dots is cut lower, so that the dots don't run into the line above
const dotted = ([width, ...contours]) => [width, ...contours.map(c => c.map(([x, y]) => [x, y * .9])),
  ...[-1, 1].map(side => { const x = width / 2 + side * 78; return [[x - 52, 672], [x - 52, 776], [x + 52, 776], [x + 52, 672]]; })];
Object.assign(G, { "Ä": dotted(G.A), "Ö": dotted(G.O), "Ü": dotted(G.U) });

let seed = 7;
const rand = () => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 0x100000000;
const area = c => c.reduce((s, [x, y], i) => { const [u, v] = c[(i + 1) % c.length]; return s + x * v - u * y; }, 0) / 2;
const inside = ([x, y], c) => c.reduce((r, [x1, y1], i) => { const [x2, y2] = c[(i + 1) % c.length]; return (y1 > y) !== (y2 > y) && x < (x2 - x1) * (y - y1) / (y2 - y1) + x1 ? !r : r; }, false);
// Every corner slips a little, and a long edge gets a nick where the knife was lifted
function carve([width, ...contours], wild) {
  const lean = (rand() - .5) * 10 * wild;
  return { width, contours: contours.map((c, k) => {
    const hole = contours.some((o, j) => j !== k && inside([c.reduce((s, q) => s + q[0], 0) / c.length, c.reduce((s, q) => s + q[1], 0) / c.length], o) && Math.abs(area(o)) > Math.abs(area(c)));
    let pts = c.map(([x, y]) => [x + (rand() - .5) * (hole ? 9 : 17) * wild + lean * (y / 700 - .5), y + (rand() - .5) * (hole ? 9 : 15) * wild]);
    pts = pts.flatMap((q, i) => { const r = pts[(i + 1) % pts.length], l = Math.hypot(r[0] - q[0], r[1] - q[1]); if (l < 260 || hole) return [q]; const t = .3 + rand() * .4, d = (rand() - .35) * 9 * wild; return [q, [q[0] + (r[0] - q[0]) * t - (r[1] - q[1]) / l * d, q[1] + (r[1] - q[1]) * t + (r[0] - q[0]) / l * d]]; });
    pts = pts.map(q => q.map(Math.round));
    return (area(pts) < 0) === hole ? pts.reverse() : pts; // outer contours clockwise, holes counter
  }) };
}
const SIDE = 20;
const glyphs = [{ width: 300, contours: [[[0, 0], [0, 700], [300, 700], [300, 0]]], codes: [] }, { width: 150, contours: [], codes: [0x20, 0xa0] }];
for (const [ch, g] of Object.entries(G)) {
  glyphs.push({ ...carve(g, 1), codes: [ch.codePointAt(0)] });
  if (ch.toLowerCase() !== ch) glyphs.push({ ...carve(g, 1.25), codes: [ch.toLowerCase().codePointAt(0)] });
}

// ---- a TrueType file, by the specification
const u8 = (...v) => Buffer.from(v.map(x => x & 255)), u16 = (...v) => { const b = Buffer.alloc(v.length * 2); v.forEach((x, i) => b.writeUInt16BE(x & 0xffff, i * 2)); return b; }, u32 = (...v) => { const b = Buffer.alloc(v.length * 4); v.forEach((x, i) => b.writeUInt32BE(x >>> 0, i * 4)); return b; };
const pad = b => Buffer.concat([b, Buffer.alloc((4 - b.length % 4) % 4)]);
const boxes = glyphs.map(({ contours }) => { const p = contours.flat(); return p.length ? [Math.min(...p.map(q => q[0])) + SIDE, Math.min(...p.map(q => q[1])), Math.max(...p.map(q => q[0])) + SIDE, Math.max(...p.map(q => q[1]))] : [0, 0, 0, 0]; });
const glyf = glyphs.map(({ contours }, i) => {
  if (!contours.length) return Buffer.alloc(0);
  const pts = contours.flat().map(([x, y]) => [x + SIDE, y]); let n = -1;
  const d = k => u16(...pts.map((q, j) => q[k] - (j ? pts[j - 1][k] : 0)));
  return pad(Buffer.concat([u16(contours.length, ...boxes[i]), u16(...contours.map(c => n += c.length)), u16(0), u8(...pts.map(() => 1)), d(0), d(1)]));
});
const loca = [0]; glyf.forEach(b => loca.push(loca.at(-1) + b.length));
const map = glyphs.flatMap((g, i) => g.codes.map(c => [c, i])).sort((a, b) => a[0] - b[0]);
const seg = [...map.map(([c, i]) => [c, i]), [0xffff, 0]], sc = seg.length, pow = 2 ** Math.floor(Math.log2(sc));
const cmap4 = Buffer.concat([u16(4, 16 + sc * 8, 0, sc * 2, pow * 2, Math.log2(pow), sc * 2 - pow * 2), u16(...seg.map(s => s[0])), u16(0), u16(...seg.map(s => s[0])), u16(...seg.map(([c, i]) => c === 0xffff ? 1 : i - c)), u16(...seg.map(() => 0))]);
const FAMILY = "Tracy Cut", names = [[1, FAMILY], [2, "Regular"], [3, `${FAMILY} 1.0`], [4, FAMILY], [5, "Version 1.0"], [6, "TracyCut-Regular"], [13, "MIT License, Log Tracy"]];
const strings = names.map(([, s]) => Buffer.from(s, "utf16le").swap16()); let at = 0;
const name = Buffer.concat([u16(0, names.length, 6 + names.length * 12), ...names.map(([id], i) => { const r = u16(3, 1, 0x409, id, strings[i].length, at); at += strings[i].length; return r; }), ...strings]);
const adv = glyphs.map(g => g.width + (g.contours.length ? SIDE * 2 : 0)), all = k => boxes.map(b => b[k]);
const [x0, y0, x1, y1] = [Math.min(...all(0)), Math.min(...all(1)), Math.max(...all(2)), Math.max(...all(3))];
const asc = 780, desc = -140;
const tables = {
  "OS/2": Buffer.concat([u16(4, Math.round(adv.reduce((a, b) => a + b) / adv.length), 900, 5, 0, 300, 300, 0, 100, 300, 300, 0, 400, 50, 300, 0), u8(...Array(10).fill(0)), u32(1, 0, 0, 0), Buffer.from("LTRC"), u16(0x40, 0x20, 0x2019, asc, desc, 0, asc, -desc), u32(1, 0), u16(700, 700, 0, 0x20, 1)]),
  cmap: Buffer.concat([u16(0, 1, 3, 1), u32(12), cmap4]), glyf: Buffer.concat(glyf),
  head: Buffer.concat([u32(0x10000, 0x10000, 0, 0x5f0f3cf5), u16(3, 1000), Buffer.alloc(16), u16(x0, y0, x1, y1, 0, 8, 2, 1, 0)]),
  hhea: Buffer.concat([u32(0x10000), u16(asc, desc, 0, Math.max(...adv), x0, 0, x1, 1, 0, 0, 0, 0, 0, 0, 0, adv.length)]),
  hmtx: u16(...adv.flatMap((w, i) => [w, boxes[i][0]])), loca: u32(...loca),
  maxp: Buffer.concat([u32(0x10000), u16(glyphs.length, Math.max(...glyphs.map(g => g.contours.flat().length)), Math.max(...glyphs.map(g => g.contours.length)), 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0)]),
  name, post: Buffer.concat([u32(0x30000, 0), u16(-75, 50), u32(0, 0, 0, 0, 0)]),
};
const sum = b => { const p = pad(b); let s = 0; for (let i = 0; i < p.length; i += 4) s = (s + p.readUInt32BE(i)) >>> 0; return s; };

// WOFF2 with untransformed tables: glyf and loca take version 3, "as they are"
const KNOWN = ["cmap", "head", "hhea", "hmtx", "maxp", "name", "OS/2", "post", "cvt ", "fpgm", "glyf", "loca", "prep", "CFF ", "VORG", "EBDT", "EBLC", "gasp", "hdmx", "kern", "LTSH", "PCLT", "VDMX", "vhea", "vmtx", "BASE", "GDEF", "GPOS", "GSUB"];
function base128(n) { const o = [n & 127]; while ((n = Math.floor(n / 128))) o.unshift((n & 127) | 128); return u8(...o); }
function woff2(list) {
  const dir = Buffer.concat(list.map(([tag, b]) => { const k = KNOWN.indexOf(tag), v = tag === "glyf" || tag === "loca" ? 0xc0 : 0; return Buffer.concat([k < 0 ? Buffer.concat([u8(63 | v), Buffer.from(tag)]) : u8(k | v), base128(b.length)]); }));
  const body = Buffer.concat(list.map(([, b]) => b)), data = brotliCompressSync(body, { params: { [constants.BROTLI_PARAM_QUALITY]: 11, [constants.BROTLI_PARAM_MODE]: constants.BROTLI_MODE_FONT, [constants.BROTLI_PARAM_SIZE_HINT]: body.length } });
  const size = 48 + dir.length + data.length, sfnt = 12 + list.length * 16 + list.reduce((s, [, b]) => s + pad(b).length, 0);
  return pad(Buffer.concat([Buffer.from("wOF2"), u32(0x10000, size + (4 - size % 4) % 4), u16(list.length, 0), u32(sfnt, data.length), u16(1, 0), u32(0, 0, 0, 0, 0), dir, data]));
}
// the checksum of the whole file, which head keeps
const list = Object.entries(tables).sort(([a], [b]) => (a < b ? -1 : 1));
{ let o = 12 + list.length * 16; const n = list.length, p = 2 ** Math.floor(Math.log2(n));
  const dir = Buffer.concat(list.map(([t, b]) => { const r = Buffer.concat([Buffer.from(t), u32(sum(b), o, b.length)]); o += pad(b).length; return r; }));
  const file = Buffer.concat([u32(0x10000), u16(n, p * 16, Math.log2(p), n * 16 - p * 16), dir, ...list.map(([, b]) => pad(b))]); tables.head.writeUInt32BE((0xb1b0afba - sum(file)) >>> 0, 8); }
const write = (file, l) => { const b = woff2(l); writeFileSync(new URL(file, out), b); console.log(`site/fonts/${file}: ${(b.length / 1024).toFixed(1)} KB`); };
write("tracy-cut.woff2", list);

// The faces of the app, their tables as they are, without the signature and hinting of the desktop
for (const [from, to] of [["Manrope-Regular", "manrope-400"], ["Manrope-SemiBold", "manrope-600"], ["JetBrainsMonoNL-Medium", "mono-500"]]) {
  const f = readFileSync(new URL(`resources/fonts/${from}.ttf`, root)), l = [];
  for (let i = 0; i < f.readUInt16BE(4); i++) { const e = 12 + i * 16, tag = f.toString("latin1", e, e + 4); if (!["DSIG", "fpgm", "prep", "cvt ", "gasp", "meta"].includes(tag)) l.push([tag, f.subarray(f.readUInt32BE(e + 8), f.readUInt32BE(e + 8) + f.readUInt32BE(e + 12))]); }
  write(`${to}.woff2`, l);
}
