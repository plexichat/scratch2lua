// Measure how the C host's software rasteriser differs from real TurboWarp.
//
//   node analyze.js --ref <tw-dir> --got <host-dir> --frames 31 [--json out.json] [--md out.md]
//
// Both directories hold `frame_%04u.png` at the stage size (480x360 at scale 1).
// The tool reports, per frame:
//
//   * global MAE, share of pixels over tolerance, and the difference bbox, plus
//     an alignment verdict so a simulation-phase difference is never reported
//     as a rendering defect;
//   * the stage background colour, sampled where no sprite covers it;
//   * every sprite-sized connected component: sub-pixel bbox, size, centroid,
//     modal fill colour, corner radius fitted to the sub-pixel outline, and the
//     coverage profile across each straight edge;
//   * the glyph inside each tile: bbox, ink area, stroke width and the XOR
//     against the reference glyph.
//
// Everything is measured on the decoded RGBA, never eyeballed.

const fs = require("fs");
const path = require("path");
const { PNG } = require("pngjs");

// ---------------------------------------------------------------------------
// Image helpers
// ---------------------------------------------------------------------------

function loadPng(file) {
  const png = PNG.sync.read(fs.readFileSync(file));
  return { width: png.width, height: png.height, data: png.data };
}

function pixel(im, x, y) {
  const i = (y * im.width + x) * 4;
  return [im.data[i], im.data[i + 1], im.data[i + 2], im.data[i + 3]];
}

function dist(a, b) {
  return Math.abs(a[0] - b[0]) + Math.abs(a[1] - b[1]) + Math.abs(a[2] - b[2]);
}

// Most common exact RGB in a rectangle. First-seen wins ties, so the answer is
// stable across runs.
function modalColour(im, x0, y0, x1, y1) {
  const counts = new Map();
  let best = null;
  let bestCount = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const p = pixel(im, x, y);
      const key = (p[0] << 16) | (p[1] << 8) | p[2];
      const n = (counts.get(key) || 0) + 1;
      counts.set(key, n);
      if (n > bestCount) {
        bestCount = n;
        best = [p[0], p[1], p[2]];
      }
    }
  }
  return { colour: best, count: bestCount, unique: counts.size };
}

// Coverage of `fill` over `bg` for one pixel, by projecting onto the bg->fill
// line. 0 is pure background, 1 is pure fill.
function coverage(p, bg, fill) {
  const dr = fill[0] - bg[0];
  const dg = fill[1] - bg[1];
  const db = fill[2] - bg[2];
  const denom = dr * dr + dg * dg + db * db;
  if (denom === 0) {
    return 0;
  }
  return ((p[0] - bg[0]) * dr + (p[1] - bg[1]) * dg + (p[2] - bg[2]) * db) / denom;
}

// ---------------------------------------------------------------------------
// Segmentation
// ---------------------------------------------------------------------------

function contentMask(im, bg, tol) {
  const mask = new Uint8Array(im.width * im.height);
  for (let y = 0; y < im.height; y++) {
    for (let x = 0; x < im.width; x++) {
      if (dist(pixel(im, x, y), bg) > tol) {
        mask[y * im.width + x] = 1;
      }
    }
  }
  return mask;
}

// 8-connected components, iterative so a large blob cannot blow the stack.
function components(mask, w, h, minArea) {
  const seen = new Uint8Array(w * h);
  const out = [];
  const stack = [];
  for (let start = 0; start < w * h; start++) {
    if (!mask[start] || seen[start]) {
      continue;
    }
    seen[start] = 1;
    stack.length = 0;
    stack.push(start);
    let area = 0;
    let x0 = w;
    let y0 = h;
    let x1 = -1;
    let y1 = -1;
    while (stack.length) {
      const i = stack.pop();
      const x = i % w;
      const y = (i / w) | 0;
      area++;
      if (x < x0) x0 = x;
      if (x > x1) x1 = x;
      if (y < y0) y0 = y;
      if (y > y1) y1 = y;
      for (let dy = -1; dy <= 1; dy++) {
        const ny = y + dy;
        if (ny < 0 || ny >= h) continue;
        for (let dx = -1; dx <= 1; dx++) {
          const nx = x + dx;
          if (nx < 0 || nx >= w) continue;
          const ni = ny * w + nx;
          if (mask[ni] && !seen[ni]) {
            seen[ni] = 1;
            stack.push(ni);
          }
        }
      }
    }
    if (area >= minArea) {
      out.push({ x0, y0, x1, y1, area });
    }
  }
  out.sort((a, b) => a.y0 - b.y0 || a.x0 - b.x0);
  return out;
}

// ---------------------------------------------------------------------------
// Sub-pixel edge geometry
// ---------------------------------------------------------------------------

// Sub-pixel position of the 50% coverage crossing along one scan line.
// `axis` is "x" (scan along a row) or "y" (scan down a column). `dir` is +1 to
// scan forwards or -1 to scan backwards, so the same routine finds both edges.
function crossing(im, bg, fill, fixed, from, to, axis, dir) {
  let prev = null;
  for (let t = from; dir > 0 ? t < to : t >= to; t += dir) {
    const p = axis === "x" ? pixel(im, t, fixed) : pixel(im, fixed, t);
    const c = coverage(p, bg, fill);
    if (prev !== null && prev < 0.5 && c >= 0.5) {
      const f = (0.5 - prev) / (c - prev);
      // `prev` is the sample one step behind in scan order, so the crossing
      // sits between them at a pixel centre of t-0.5 (forwards) or t+1.5
      // (backwards).
      return dir > 0 ? t - 0.5 + f : t + 1.5 - f;
    }
    prev = c;
  }
  return null;
}

// Coverage of every pixel along a scan line, for the raw edge profile.
function profile(im, bg, fill, fixed, from, to, axis) {
  const out = [];
  for (let t = from; t < to; t++) {
    const p = axis === "x" ? pixel(im, t, fixed) : pixel(im, fixed, t);
    out.push(Number(coverage(p, bg, fill).toFixed(4)));
  }
  return out;
}

// Width of the antialiased band on a straight edge, in pixels: how many pixels
// along the scan line have coverage strictly between 5% and 95%.
function bandWidth(im, bg, fill, fixed, from, to, axis) {
  let n = 0;
  for (let t = from; t < to; t++) {
    const p = axis === "x" ? pixel(im, t, fixed) : pixel(im, fixed, t);
    const c = coverage(p, bg, fill);
    if (c > 0.05 && c < 0.95) {
      n++;
    }
  }
  return n;
}

// Fit the corner radius of a rounded rectangle from its sub-pixel outline.
//
// For a corner at (left, top) with radius r the arc centre is (left + r,
// top + r), so a point on the arc at offset (u, v) from the corner satisfies
//   (u - r)^2 + (v - r)^2 = r^2   =>   r = (u + v) + sqrt(2uv).
// Only points strictly on the arc (u, v > 1.5) are used; the straight edges
// would otherwise pull the estimate down.
function cornerRadius(im, comp, box, bg, fill, corner) {
  const { x0, y0, x1, y1 } = comp;
  const span = Math.min(40, Math.floor(Math.min(x1 - x0, y1 - y0) / 2));
  const rs = [];
  for (let k = 0; k < span; k++) {
    let e;
    let u;
    let v;
    if (corner === "tl") {
      e = crossing(im, bg, fill, y0 + k, x0 - 2, x0 + span, "x", 1);
      if (e === null) continue;
      u = e - box.left;
      v = y0 + k + 0.5 - box.top;
    } else if (corner === "tr") {
      e = crossing(im, bg, fill, y0 + k, x1 + 2, x1 - span, "x", -1);
      if (e === null) continue;
      u = box.right - e;
      v = y0 + k + 0.5 - box.top;
    } else if (corner === "bl") {
      e = crossing(im, bg, fill, y1 - k, x0 - 2, x0 + span, "x", 1);
      if (e === null) continue;
      u = e - box.left;
      v = box.bottom - (y1 - k + 0.5);
    } else {
      e = crossing(im, bg, fill, y1 - k, x1 + 2, x1 - span, "x", -1);
      if (e === null) continue;
      u = box.right - e;
      v = box.bottom - (y1 - k + 0.5);
    }
    if (u > 1.5 && v > 1.5) {
      rs.push(u + v + Math.sqrt(2 * u * v));
    }
  }
  if (!rs.length) {
    return null;
  }
  rs.sort((a, b) => a - b);
  return rs[rs.length >> 1];
}

// ---------------------------------------------------------------------------
// Glyph measurement
// ---------------------------------------------------------------------------

// Is (x, y) inside the rounded rectangle `box` shrunk by `inset`?
function insideRoundedRect(x, y, box, radius, inset) {
  const l = box.left + inset;
  const t = box.top + inset;
  const r = box.right - inset;
  const b = box.bottom - inset;
  if (x < l || x > r || y < t || y > b) {
    return false;
  }
  const rad = Math.max(0, radius - inset);
  if (rad <= 0) {
    return true;
  }
  const cx = x < l + rad ? l + rad : x > r - rad ? r - rad : x;
  const cy = y < t + rad ? t + rad : y > b - rad ? b - rad : y;
  return (x - cx) * (x - cx) + (y - cy) * (y - cy) <= rad * rad;
}

// The glyph is everything inside the tile, away from its own antialiased
// outline, that is neither the tile fill nor the stage background.
//
// It is measured as a coverage field rather than a binary mask: `ink` is the
// sub-pixel area, `xor` the L1 difference in coverage against the reference,
// which is the honest way to compare two antialiased renderings of the same
// shape.
function glyphField(im, comp, box, radius, fill, bg, tol) {
  const w = comp.x1 - comp.x0 + 1;
  const h = comp.y1 - comp.y0 + 1;
  const interior = new Uint8Array(w * h);
  const counts = new Map();
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const px = comp.x0 + x + 0.5;
      const py = comp.y0 + y + 0.5;
      if (!insideRoundedRect(px, py, box, radius, 2.5)) {
        continue;
      }
      interior[y * w + x] = 1;
      const p = pixel(im, comp.x0 + x, comp.y0 + y);
      if (dist(p, fill) > tol && dist(p, bg) > tol) {
        const key = (p[0] << 16) | (p[1] << 8) | p[2];
        counts.set(key, (counts.get(key) || 0) + 1);
      }
    }
  }
  let ink = null;
  let best = 0;
  for (const [key, n] of counts) {
    if (n > best) {
      best = n;
      ink = [(key >> 16) & 255, (key >> 8) & 255, key & 255];
    }
  }
  if (ink === null) {
    return { ink: null, area: 0, bbox: null, centroid: null, cov: null, w, h };
  }

  // Coverage of the ink over the tile fill, for every interior pixel.
  const cov = new Float32Array(w * h);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      if (!interior[y * w + x]) {
        continue;
      }
      const p = pixel(im, comp.x0 + x, comp.y0 + y);
      let c = coverage(p, fill, ink);
      cov[y * w + x] = c < 0 ? 0 : c > 1 ? 1 : c;
    }
  }

  // Anchor on the solid core of the glyph so the tile's own fill noise (a few
  // units of gradient in the source PNG) cannot inflate the measured area.
  let x0 = w;
  let y0 = h;
  let x1 = -1;
  let y1 = -1;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      if (cov[y * w + x] > 0.5) {
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
    }
  }
  if (x1 < 0) {
    return { ink, area: 0, bbox: null, centroid: null, cov, w, h };
  }
  x0 = Math.max(0, x0 - 2);
  y0 = Math.max(0, y0 - 2);
  x1 = Math.min(w - 1, x1 + 2);
  y1 = Math.min(h - 1, y1 + 2);

  let area = 0;
  let sx = 0;
  let sy = 0;
  for (let y = y0; y <= y1; y++) {
    for (let x = x0; x <= x1; x++) {
      const c = cov[y * w + x];
      if (c > 0.02) {
        area += c;
        sx += c * (comp.x0 + x + 0.5);
        sy += c * (comp.y0 + y + 0.5);
      }
    }
  }
  return {
    ink,
    area: Number(area.toFixed(2)),
    bbox: [comp.x0 + x0, comp.y0 + y0, comp.x0 + x1, comp.y0 + y1],
    centroid: area > 0 ? [Number((sx / area).toFixed(3)), Number((sy / area).toFixed(3))] : null,
    cov,
    w,
    h,
  };
}

// L1 difference between two glyph coverage fields, aligned on their bboxes.
function glyphXor(a, b) {
  if (!a.cov || !b.cov || !a.bbox || !b.bbox) {
    return { diff: null, union: null, iou: null, l1: null };
  }
  const ox = b.bbox[0] - a.bbox[0];
  const oy = b.bbox[1] - a.bbox[1];
  let l1 = 0;
  let union = 0;
  let inter = 0;
  for (let y = 0; y < a.h; y++) {
    for (let x = 0; x < a.w; x++) {
      const av = a.cov[y * a.w + x];
      const bx = x + ox;
      const by = y + oy;
      const bv = bx >= 0 && bx < b.w && by >= 0 && by < b.h ? b.cov[by * b.w + bx] : 0;
      l1 += Math.abs(av - bv);
      union += Math.max(av, bv);
      inter += Math.min(av, bv);
    }
  }
  return {
    l1: Number(l1.toFixed(2)),
    union: Number(union.toFixed(2)),
    iou: union > 0 ? Number((inter / union).toFixed(4)) : 1,
  };
}

// ---------------------------------------------------------------------------
// Frame comparison
// ---------------------------------------------------------------------------

function compareFrames(ref, got, tol) {
  const w = ref.width;
  const h = ref.height;
  let sum = 0;
  let over = 0;
  let max = 0;
  let x0 = w;
  let y0 = h;
  let x1 = -1;
  let y1 = -1;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4;
      const d =
        (Math.abs(ref.data[i] - got.data[i]) +
          Math.abs(ref.data[i + 1] - got.data[i + 1]) +
          Math.abs(ref.data[i + 2] - got.data[i + 2])) /
        3;
      sum += d;
      if (d > tol) over++;
      if (d > max) max = d;
      if (d > 8) {
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
    }
  }
  const n = w * h;
  return {
    mae: sum / n,
    pct_over_tol: over / n,
    max_diff: max,
    diff_bbox: x1 < 0 ? null : [x0, y0, x1, y1],
  };
}

// A frame is only evidence about rendering when both sides show the same
// scene. A whole-stage difference bbox with a large over-tolerance share means
// the simulation is at a different phase, not that the rasteriser is wrong.
function alignment(metrics, stageArea) {
  const bbox = metrics.diff_bbox;
  if (bbox === null) {
    return "identical";
  }
  const bw = bbox[2] - bbox[0] + 1;
  const bh = bbox[3] - bbox[1] + 1;
  const covers = (bw * bh) / stageArea;
  if (metrics.pct_over_tol > 0.02 && covers > 0.5) {
    return "phase-differs";
  }
  if (metrics.pct_over_tol > 0.02) {
    return "content-differs";
  }
  return "aligned";
}

// ---------------------------------------------------------------------------
// Per-frame scene description
// ---------------------------------------------------------------------------

function describeScene(im, opts) {
  const bg = modalColour(im, 0, 0, im.width, im.height).colour;
  const corner = pixel(im, 1, 1);
  const mask = contentMask(im, bg, opts.contentTol);
  const comps = components(mask, im.width, im.height, opts.minArea);
  const tiles = [];
  for (const comp of comps) {
    const w = comp.x1 - comp.x0 + 1;
    const h = comp.y1 - comp.y0 + 1;
    if (w < 40 || h < 40) {
      continue;
    }
    const fill = modalColour(im, comp.x0, comp.y0, comp.x1 + 1, comp.y1 + 1).colour;
    const midY = Math.round((comp.y0 + comp.y1) / 2);
    const midX = Math.round((comp.x0 + comp.x1) / 2);
    // Sub-pixel edges at the mid-lines, which is where the outline is straight.
    const left = crossing(im, bg, fill, midY, comp.x0 - 3, comp.x0 + 8, "x", 1);
    const right = crossing(im, bg, fill, midY, comp.x1 + 3, comp.x1 - 8, "x", -1);
    const top = crossing(im, bg, fill, midX, comp.y0 - 3, comp.y0 + 8, "y", 1);
    const bottom = crossing(im, bg, fill, midX, comp.y1 + 3, comp.y1 - 8, "y", -1);
    const box = { left, top, right, bottom };
    const radius = {
      tl: round2(cornerRadius(im, comp, box, bg, fill, "tl")),
      tr: round2(cornerRadius(im, comp, box, bg, fill, "tr")),
      bl: round2(cornerRadius(im, comp, box, bg, fill, "bl")),
      br: round2(cornerRadius(im, comp, box, bg, fill, "br")),
    };
    const radii = ["tl", "tr", "bl", "br"].map((c) => radius[c]).filter((v) => v !== null);
    const radiusMean = radii.length ? radii.reduce((a, b) => a + b, 0) / radii.length : 0;
    const glyph = glyphField(im, comp, box, radiusMean, fill, bg, opts.glyphTol);
    tiles.push({
      bbox: [comp.x0, comp.y0, comp.x1, comp.y1],
      w,
      h,
      area: comp.area,
      fill,
      edges: {
        left: round3(left),
        right: round3(right),
        top: round3(top),
        bottom: round3(bottom),
        width: left !== null && right !== null ? round3(right - left) : null,
        height: top !== null && bottom !== null ? round3(bottom - top) : null,
        cx: left !== null && right !== null ? round3((left + right) / 2) : null,
        cy: top !== null && bottom !== null ? round3((top + bottom) / 2) : null,
      },
      radius,
      band: {
        left: bandWidth(im, bg, fill, midY, comp.x0 - 2, comp.x0 + 4, "x"),
        right: bandWidth(im, bg, fill, midY, comp.x1 - 3, comp.x1 + 3, "x"),
        top: bandWidth(im, bg, fill, midX, comp.y0 - 2, comp.y0 + 4, "y"),
        bottom: bandWidth(im, bg, fill, midX, comp.y1 - 3, comp.y1 + 3, "y"),
      },
      profile: {
        left: profile(im, bg, fill, midY, comp.x0 - 2, comp.x0 + 3, "x"),
        top: profile(im, bg, fill, midX, comp.y0 - 2, comp.y0 + 3, "y"),
      },
      glyph: {
        ink: glyph.ink,
        bbox: glyph.bbox,
        area: glyph.area,
        centroid: glyph.centroid,
      },
      _glyph: glyph,
    });
  }
  return { bg, corner, tiles, components: comps.length };
}

function round2(v) {
  return v === null ? null : Number(v.toFixed(2));
}

function round3(v) {
  return v === null ? null : Number(v.toFixed(3));
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

function parseArgs(argv) {
  const args = {
    frames: 31,
    tol: 32,
    contentTol: 12,
    glyphTol: 24,
    minArea: 2000,
    json: null,
    md: null,
    verbose: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--ref") args.ref = argv[++i];
    else if (a === "--got") args.got = argv[++i];
    else if (a === "--frames") args.frames = Number(argv[++i]);
    else if (a === "--tol") args.tol = Number(argv[++i]);
    else if (a === "--json") args.json = argv[++i];
    else if (a === "--md") args.md = argv[++i];
    else if (a === "--verbose") args.verbose = true;
    else if (a === "--min-area") args.minArea = Number(argv[++i]);
  }
  return args;
}

function framePath(dir, i) {
  return path.join(dir, `frame_${String(i).padStart(4, "0")}.png`);
}

function fmt(v, digits = 3) {
  return v === null || v === undefined ? "—" : Number(v).toFixed(digits);
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.ref || !args.got) {
    console.error("usage: node analyze.js --ref <tw-dir> --got <host-dir> [--frames N] [--json out] [--md out]");
    process.exit(2);
  }

  const report = { frames: [], tiles: [], summary: {} };
  let prevRefTiles = null;

  for (let f = 0; f < args.frames; f++) {
    const refFile = framePath(args.ref, f);
    const gotFile = framePath(args.got, f);
    if (!fs.existsSync(refFile) || !fs.existsSync(gotFile)) {
      break;
    }
    const ref = loadPng(refFile);
    const got = loadPng(gotFile);
    if (ref.width !== got.width || ref.height !== got.height) {
      console.error(`frame ${f}: size mismatch ${ref.width}x${ref.height} vs ${got.width}x${got.height}`);
      process.exit(2);
    }
    const metrics = compareFrames(ref, got, args.tol);
    const verdict = alignment(metrics, ref.width * ref.height);
    const refScene = describeScene(ref, args);
    const gotScene = describeScene(got, args);

    // A frame is "settled" when the reference scene has stopped moving: every
    // tile has the same sub-pixel outline as it did on the previous frame.
    // Only settled frames can be compared geometrically, because a scale
    // animation that is one frame out of phase changes the tile size itself.
    const settled =
      prevRefTiles !== null &&
      prevRefTiles.length === refScene.tiles.length &&
      refScene.tiles.every((t, i) => {
        const p = prevRefTiles[i];
        return (
          Math.abs(t.edges.left - p.edges.left) < 0.05 &&
          Math.abs(t.edges.top - p.edges.top) < 0.05 &&
          Math.abs(t.edges.width - p.edges.width) < 0.05 &&
          Math.abs(t.edges.height - p.edges.height) < 0.05
        );
      });
    prevRefTiles = refScene.tiles;

    report.frames.push({
      frame: f,
      ...metrics,
      pct_over_tol: Number((metrics.pct_over_tol * 100).toFixed(4)),
      alignment: verdict,
      settled,
      bg_ref: refScene.bg,
      bg_got: gotScene.bg,
      corner_ref: refScene.corner.slice(0, 3),
      corner_got: gotScene.corner.slice(0, 3),
      tiles_ref: refScene.tiles.length,
      tiles_got: gotScene.tiles.length,
    });

    // Pair tiles by fill colour: each of the four tiles has a distinct fill, so
    // this survives a tile that only one side shows and never pairs two
    // different tiles during a scale animation.
    const used = new Set();
    for (const rt of refScene.tiles) {
      let best = null;
      let bestD = 1e9;
      for (let i = 0; i < gotScene.tiles.length; i++) {
        if (used.has(i)) continue;
        const d = dist(gotScene.tiles[i].fill, rt.fill);
        if (d < bestD) {
          bestD = d;
          best = i;
        }
      }
      if (best === null || bestD > 40) {
        report.tiles.push({ frame: f, ref_bbox: rt.bbox, got_bbox: null, note: "missing on host" });
        continue;
      }
      used.add(best);
      const gt = gotScene.tiles[best];
      report.tiles.push({
        frame: f,
        ref_bbox: rt.bbox,
        got_bbox: gt.bbox,
        fill_ref: rt.fill,
        fill_got: gt.fill,
        fill_delta: dist(rt.fill, gt.fill),
        edges_ref: rt.edges,
        edges_got: gt.edges,
        radius_ref: rt.radius,
        radius_got: gt.radius,
        band_ref: rt.band,
        band_got: gt.band,
        profile_ref: rt.profile,
        profile_got: gt.profile,
        glyph_ref: rt.glyph,
        glyph_got: gt.glyph,
        glyph_xor: glyphXor(rt._glyph, gt._glyph),
      });
    }
    for (let i = 0; i < gotScene.tiles.length; i++) {
      if (!used.has(i)) {
        report.tiles.push({ frame: f, ref_bbox: null, got_bbox: gotScene.tiles[i].bbox, note: "extra on host" });
      }
    }
  }

  summarise(report, args);
  printReport(report, args);
  if (args.json) {
    fs.writeFileSync(args.json, JSON.stringify(report, null, 1));
  }
  if (args.md) {
    fs.writeFileSync(args.md, renderMarkdown(report));
  }
}

function summarise(report) {
  const aligned = report.frames.filter((f) => f.alignment === "aligned");
  const other = report.frames.filter((f) => f.alignment !== "aligned");
  const s = {
    frames: report.frames.length,
    aligned_frames: aligned.map((f) => f.frame),
    non_aligned_frames: other.map((f) => ({ frame: f.frame, verdict: f.alignment })),
  };
  if (aligned.length) {
    const maes = aligned.map((f) => f.mae);
    s.aligned_mae_mean = Number((maes.reduce((a, b) => a + b, 0) / maes.length).toFixed(4));
    s.aligned_mae_max = Number(Math.max(...maes).toFixed(4));
    s.aligned_over_tol_mean = Number(
      (aligned.reduce((a, f) => a + f.pct_over_tol, 0) / aligned.length).toFixed(4)
    );
    s.aligned_over_tol_max = Number(Math.max(...aligned.map((f) => f.pct_over_tol)).toFixed(4));
  }
  s.background_identical_frames = report.frames.filter((f) => dist(f.bg_ref, f.bg_got) === 0).length;
  s.background_max_delta = Math.max(...report.frames.map((f) => dist(f.bg_ref, f.bg_got)));

  // Geometry is only meaningful where both sides show the same set of tiles.
  const stable = report.frames.filter(
    (f) =>
      (f.alignment === "aligned" || f.alignment === "identical") &&
      f.settled &&
      f.tiles_ref === f.tiles_got &&
      f.tiles_ref > 0
  );
  s.stable_frames = stable.map((f) => f.frame);
  if (stable.length) {
    s.settled_mae_mean = Number((stable.reduce((a, f) => a + f.mae, 0) / stable.length).toFixed(4));
    s.settled_mae_max = Number(Math.max(...stable.map((f) => f.mae)).toFixed(4));
    s.settled_over_tol_mean = Number(
      (stable.reduce((a, f) => a + f.pct_over_tol, 0) / stable.length).toFixed(4)
    );
  }
  const rows = report.tiles.filter((t) => t.got_bbox && t.ref_bbox && s.stable_frames.includes(t.frame));
  s.stable_tile_rows = rows.length;
  if (rows.length) {
    s.tile_fill_identical = `${rows.filter((t) => t.fill_delta === 0).length}/${rows.length}`;
    const dx = rows.map((t) => t.edges_got.cx - t.edges_ref.cx);
    const dy = rows.map((t) => t.edges_got.cy - t.edges_ref.cy);
    const dw = rows.map((t) => t.edges_got.width - t.edges_ref.width);
    const dh = rows.map((t) => t.edges_got.height - t.edges_ref.height);
    s.centre_delta_max = Number(Math.max(...[...dx, ...dy].map(Math.abs)).toFixed(3));
    s.centre_delta_mean = Number(
      ([...dx, ...dy].reduce((a, b) => a + Math.abs(b), 0) / (dx.length + dy.length)).toFixed(3)
    );
    s.size_delta_max = Number(Math.max(...[...dw, ...dh].map(Math.abs)).toFixed(3));
    s.size_delta_mean = Number(
      ([...dw, ...dh].reduce((a, b) => a + Math.abs(b), 0) / (dw.length + dh.length)).toFixed(3)
    );
    const radii = rows
      .flatMap((t) => ["tl", "tr", "bl", "br"].map((c) => (t.radius_ref[c] === null || t.radius_got[c] === null ? null : t.radius_got[c] - t.radius_ref[c])))
      .filter((v) => v !== null);
    if (radii.length) {
      s.radius_delta_max = Number(Math.max(...radii.map(Math.abs)).toFixed(2));
      s.radius_delta_mean = Number((radii.reduce((a, b) => a + b, 0) / radii.length).toFixed(2));
      s.radius_ref_mean = Number(
        (rows.flatMap((t) => ["tl", "tr", "bl", "br"].map((c) => t.radius_ref[c])).filter((v) => v !== null).reduce((a, b) => a + b, 0) /
          radii.length).toFixed(2)
      );
    }
    const bands = rows.flatMap((t) => ["left", "right", "top", "bottom"].map((e) => t.band_got[e] - t.band_ref[e]));
    s.band_delta_max = Math.max(...bands.map(Math.abs));
    s.band_ref_mean = Number(
      (rows.reduce((a, t) => a + t.band_ref.left + t.band_ref.right + t.band_ref.top + t.band_ref.bottom, 0) /
        (rows.length * 4)).toFixed(2)
    );
    s.band_got_mean = Number(
      (rows.reduce((a, t) => a + t.band_got.left + t.band_got.right + t.band_got.top + t.band_got.bottom, 0) /
        (rows.length * 4)).toFixed(2)
    );
    const glyphRows = rows.filter((t) => t.glyph_ref.bbox && t.glyph_got.bbox && t.glyph_xor.iou !== null);
    s.glyph_rows = glyphRows.length;
    if (glyphRows.length) {
      s.glyph_iou_min = Math.min(...glyphRows.map((t) => t.glyph_xor.iou));
      s.glyph_iou_mean = Number((glyphRows.reduce((a, t) => a + t.glyph_xor.iou, 0) / glyphRows.length).toFixed(4));
      s.glyph_l1_max = Math.max(...glyphRows.map((t) => t.glyph_xor.l1));
      s.glyph_l1_mean = Number((glyphRows.reduce((a, t) => a + t.glyph_xor.l1, 0) / glyphRows.length).toFixed(2));
      s.glyph_area_delta_max = Math.max(...glyphRows.map((t) => Math.abs(t.glyph_got.area - t.glyph_ref.area)));
      s.glyph_area_delta_mean = Number(
        (glyphRows.reduce((a, t) => a + Math.abs(t.glyph_got.area - t.glyph_ref.area), 0) / glyphRows.length).toFixed(2)
      );
      s.glyph_bbox_delta_max = Math.max(
        ...glyphRows.map((t) => Math.max(...[0, 1, 2, 3].map((i) => Math.abs(t.glyph_got.bbox[i] - t.glyph_ref.bbox[i]))))
      );
      s.glyph_centroid_delta_max = Number(
        Math.max(
          ...glyphRows.map((t) =>
            Math.max(
              Math.abs(t.glyph_got.centroid[0] - t.glyph_ref.centroid[0]),
              Math.abs(t.glyph_got.centroid[1] - t.glyph_ref.centroid[1])
            )
          )
        ).toFixed(3)
      );
    }
  }
  report.summary = s;
}

function printReport(report, args) {
  const s = report.summary;
  console.log(`frames ${s.frames}; aligned ${s.aligned_frames.length}, non-aligned ${s.non_aligned_frames.length}`);
  if (s.non_aligned_frames.length) {
    console.log("  non-aligned: " + s.non_aligned_frames.map((f) => `${f.frame}(${f.verdict})`).join(" "));
  }
  console.log(
    `aligned MAE mean ${fmt(s.aligned_mae_mean, 4)} max ${fmt(s.aligned_mae_max, 4)}; ` +
      `over-tol mean ${fmt(s.aligned_over_tol_mean, 4)}% max ${fmt(s.aligned_over_tol_max, 4)}%`
  );
  console.log(
    `background identical on ${s.background_identical_frames}/${s.frames} frames (max delta ${s.background_max_delta})`
  );
  console.log(`stable frames for geometry: ${s.stable_frames.join(",")} (${s.stable_tile_rows} tile rows)`);
  console.log(
    `settled frames MAE mean ${fmt(s.settled_mae_mean, 4)} max ${fmt(s.settled_mae_max, 4)}; ` +
      `over-tol mean ${fmt(s.settled_over_tol_mean, 4)}%`
  );
  console.log(
    `tile fill identical ${s.tile_fill_identical}; centre delta mean ${fmt(s.centre_delta_mean, 3)}px max ${fmt(s.centre_delta_max, 3)}px; ` +
      `size delta mean ${fmt(s.size_delta_mean, 3)}px max ${fmt(s.size_delta_max, 3)}px`
  );
  console.log(
    `corner radius ref mean ${fmt(s.radius_ref_mean, 2)}px, delta mean ${fmt(s.radius_delta_mean, 2)}px max ${fmt(s.radius_delta_max, 2)}px; ` +
      `AA band ref ${fmt(s.band_ref_mean, 2)}px got ${fmt(s.band_got_mean, 2)}px (delta max ${s.band_delta_max})`
  );
  console.log(
    `glyph coverage IoU mean ${fmt(s.glyph_iou_mean, 4)} min ${fmt(s.glyph_iou_min, 4)}; ` +
      `L1 mean ${fmt(s.glyph_l1_mean, 2)} max ${fmt(s.glyph_l1_max, 2)} coverage-units; ` +
      `ink delta mean ${fmt(s.glyph_area_delta_mean, 2)}px max ${s.glyph_area_delta_max}px; ` +
      `bbox delta max ${s.glyph_bbox_delta_max}px; centroid delta max ${s.glyph_centroid_delta_max}px`
  );
  if (args.verbose) {
    for (const f of report.frames) {
      console.log(
        `  f${String(f.frame).padStart(2)} ${f.alignment.padEnd(14)} mae ${fmt(f.mae, 4)} over ${fmt(f.pct_over_tol, 3)}% ` +
          `bbox ${f.diff_bbox ? f.diff_bbox.join(",") : "-"} bg ${f.bg_ref.join(",")}/${f.bg_got.join(",")}`
      );
    }
  }
}

function renderMarkdown(report) {
  const s = report.summary;
  const lines = [];
  lines.push("# 2048 visual diff: C host vs real TurboWarp");
  lines.push("");
  lines.push(`Frames measured: ${s.frames}. Aligned: ${s.aligned_frames.length}.`);
  lines.push("");
  lines.push("| frame | verdict | MAE | over-tol % | diff bbox | bg ref | bg host |");
  lines.push("|---|---|---|---|---|---|---|");
  for (const f of report.frames) {
    lines.push(
      `| ${f.frame} | ${f.alignment} | ${fmt(f.mae, 4)} | ${fmt(f.pct_over_tol, 3)} | ` +
        `${f.diff_bbox ? f.diff_bbox.join(",") : "—"} | ${f.bg_ref.join(",")} | ${f.bg_got.join(",")} |`
    );
  }
  lines.push("");
  lines.push("| frame | fill | centre d | size d | radius ref | radius host | band ref/host | glyph IoU |");
  lines.push("|---|---|---|---|---|---|---|---|");
  for (const t of report.tiles) {
    if (!t.got_bbox || !t.ref_bbox) {
      lines.push(`| ${t.frame} | ${t.note} | | | | | | |`);
      continue;
    }
    const rref = ["tl", "tr", "bl", "br"].map((c) => fmt(t.radius_ref[c], 1)).join("/");
    const rgot = ["tl", "tr", "bl", "br"].map((c) => fmt(t.radius_got[c], 1)).join("/");
    lines.push(
      `| ${t.frame} | ${t.fill_ref.join(",")} | ` +
        `${fmt(t.edges_got.cx - t.edges_ref.cx, 2)},${fmt(t.edges_got.cy - t.edges_ref.cy, 2)} | ` +
        `${fmt(t.edges_got.width - t.edges_ref.width, 2)},${fmt(t.edges_got.height - t.edges_ref.height, 2)} | ` +
        `${rref} | ${rgot} | ${t.band_ref.left}/${t.band_got.left} | ${fmt(t.glyph_xor.iou, 4)} |`
    );
  }
  return lines.join("\n") + "\n";
}

main();
