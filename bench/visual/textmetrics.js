// Per-region typography metrics for comparing two renders of the same text.
//
// The unit of measurement is coverage: for every pixel, how much of the text
// colour is present, in [0, 1]. That makes the numbers independent of the
// background (TurboWarp draws Mast 3D's text on black, the host on a grey
// gradient) and of the text colour, so a stroke-weight or hinting difference
// shows up as a difference in coverage mass rather than in raw RGB.
//
//   const tm = require("./textmetrics");
//   const img = tm.readPng("frame.png");
//   const cov = tm.coverage(img, {x, y, w, h}, {fg: [0, 255, 118]});
//   const stats = tm.inkStats(cov);
//
// Everything here is pure measurement: no renderer code is touched.
const fs = require("fs");
const { PNG } = require("pngjs");

function readPng(file) {
  const png = PNG.sync.read(fs.readFileSync(file));
  return { width: png.width, height: png.height, data: png.data };
}

function writePng(file, img) {
  const png = new PNG({ width: img.width, height: img.height });
  png.data = Buffer.from(img.data);
  fs.writeFileSync(file, PNG.sync.write(png));
}

function pixel(img, x, y) {
  const i = (y * img.width + x) * 4;
  return [img.data[i], img.data[i + 1], img.data[i + 2], img.data[i + 3]];
}

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

function median(values) {
  if (values.length === 0) return 0;
  const sorted = values.slice().sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

// Median colour of a region's border, one row at a time so a vertical gradient
// does not bias the background estimate. Returns a function (y) -> [r,g,b].
function rowBackground(img, region, border = 3) {
  const rows = [];
  for (let y = region.y; y < region.y + region.h; y++) {
    const samples = [[], [], []];
    for (let k = 0; k < border; k++) {
      for (const x of [region.x + k, region.x + region.w - 1 - k]) {
        if (x < 0 || x >= img.width || y < 0 || y >= img.height) continue;
        const p = pixel(img, x, y);
        for (let c = 0; c < 3; c++) samples[c].push(p[c]);
      }
    }
    rows.push([median(samples[0]), median(samples[1]), median(samples[2])]);
  }
  return (y) => rows[clamp(y - region.y, 0, rows.length - 1)];
}

// Coverage of `fg` over the local background, by projecting each pixel onto the
// background -> foreground line. A pixel exactly at the background is 0, a
// pixel at the text colour is 1, and an antialiased blend lands in between.
function coverage(img, region, options = {}) {
  const bgAt = options.bg ? () => options.bg : rowBackground(img, region, options.border || 3);
  const fg = options.fg;
  if (!fg) throw new Error("coverage needs the text colour (options.fg)");
  const out = new Float32Array(region.w * region.h);
  const dir = [fg[0], fg[1], fg[2]];
  for (let y = 0; y < region.h; y++) {
    const bg = bgAt(region.y + y);
    const v = [dir[0] - bg[0], dir[1] - bg[1], dir[2] - bg[2]];
    const vv = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    for (let x = 0; x < region.w; x++) {
      const p = pixel(img, region.x + x, region.y + y);
      let c = 0;
      if (vv > 1e-6) {
        c = ((p[0] - bg[0]) * v[0] + (p[1] - bg[1]) * v[1] + (p[2] - bg[2]) * v[2]) / vv;
      }
      out[y * region.w + x] = clamp(c, 0, 1);
    }
  }
  return { w: region.w, h: region.h, cov: out };
}

// Ink statistics at a coverage threshold. `mass` is the sum of coverage (the
// antialiasing-aware ink quantity); `area` counts pixels at or above the
// threshold; `partial` is the share of mass that sits in partially covered
// pixels, which is the fingerprint of antialiasing and hinting.
function inkStats(map, threshold = 0.5) {
  const { w, h, cov } = map;
  let mass = 0;
  let partialMass = 0;
  let area = 0;
  let minX = w;
  let minY = h;
  let maxX = -1;
  let maxY = -1;
  let sx = 0;
  let sy = 0;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const c = cov[y * w + x];
      mass += c;
      if (c > 0.02 && c < 0.98) partialMass += c;
      if (c >= threshold) {
        area++;
        sx += x;
        sy += y;
        if (x < minX) minX = x;
        if (y < minY) minY = y;
        if (x > maxX) maxX = x;
        if (y > maxY) maxY = y;
      }
    }
  }
  const bbox = maxX < 0 ? null : { x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1 };
  return {
    mass,
    area,
    partialMass,
    partialShare: mass > 0 ? partialMass / mass : 0,
    bbox,
    centroid: area > 0 ? { x: sx / area, y: sy / area } : null,
    density: bbox ? mass / (bbox.w * bbox.h) : 0,
  };
}

// Mean run length of ink along rows and columns. Horizontal runs measure the
// thickness of vertical stems; vertical runs measure horizontal bars. The mean
// is weighted by run length so a long bar does not count as many thin runs.
function runLengths(map, threshold = 0.5) {
  const { w, h, cov } = map;
  const runs = { horizontal: [], vertical: [] };
  for (let y = 0; y < h; y++) {
    let run = 0;
    for (let x = 0; x < w; x++) {
      if (cov[y * w + x] >= threshold) run++;
      else if (run > 0) {
        runs.horizontal.push(run);
        run = 0;
      }
    }
    if (run > 0) runs.horizontal.push(run);
  }
  for (let x = 0; x < w; x++) {
    let run = 0;
    for (let y = 0; y < h; y++) {
      if (cov[y * w + x] >= threshold) run++;
      else if (run > 0) {
        runs.vertical.push(run);
        run = 0;
      }
    }
    if (run > 0) runs.vertical.push(run);
  }
  const mean = (list) => {
    if (list.length === 0) return 0;
    let total = 0;
    for (const v of list) total += v;
    return total / list.length;
  };
  return {
    horizontalMean: mean(runs.horizontal),
    verticalMean: mean(runs.vertical),
    horizontalRuns: runs.horizontal.length,
    verticalRuns: runs.vertical.length,
  };
}

// Column projection: the ink mass per column. Glyph boundaries are the runs of
// near-empty columns between runs of ink. Returns one entry per glyph with its
// bbox and mass centroid, which is how advance widths are measured.
function glyphs(map, threshold = 0.15, minGap = 1) {
  const { w, h, cov } = map;
  const columns = new Float32Array(w);
  for (let x = 0; x < w; x++) {
    let sum = 0;
    for (let y = 0; y < h; y++) sum += cov[y * w + x];
    columns[x] = sum;
  }
  const active = [];
  for (let x = 0; x < w; x++) active.push(columns[x] > threshold);
  const spans = [];
  let start = -1;
  let gap = 0;
  for (let x = 0; x < w; x++) {
    if (active[x]) {
      if (start < 0) start = x;
      gap = 0;
    } else if (start >= 0) {
      gap++;
      if (gap > minGap) {
        spans.push([start, x - gap]);
        start = -1;
        gap = 0;
      }
    }
  }
  if (start >= 0) spans.push([start, w - 1]);
  return spans.map(([x0, x1]) => {
    let mass = 0;
    let sx = 0;
    let minY = h;
    let maxY = -1;
    for (let x = x0; x <= x1; x++) {
      for (let y = 0; y < h; y++) {
        const c = cov[y * w + x];
        mass += c;
        sx += c * x;
        if (c >= threshold) {
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
    }
    return {
      x0,
      x1,
      width: x1 - x0 + 1,
      mass,
      centroidX: mass > 0 ? sx / mass : (x0 + x1) / 2,
      top: minY,
      bottom: maxY,
      height: maxY >= minY ? maxY - minY + 1 : 0,
    };
  });
}

// Integer shift of `b` that best matches `a`, by SSD over coverage. Positive dx
// means b must move right to line up with a.
function bestShift(a, b, maxShift = 8) {
  let best = { dx: 0, dy: 0, ssd: Infinity };
  for (let dy = -maxShift; dy <= maxShift; dy++) {
    for (let dx = -maxShift; dx <= maxShift; dx++) {
      let ssd = 0;
      let count = 0;
      for (let y = 0; y < a.h; y++) {
        const by = y + dy;
        if (by < 0 || by >= b.h) continue;
        for (let x = 0; x < a.w; x++) {
          const bx = x + dx;
          if (bx < 0 || bx >= b.w) continue;
          const d = a.cov[y * a.w + x] - b.cov[by * b.w + bx];
          ssd += d * d;
          count++;
        }
      }
      if (count > 0 && ssd / count < best.ssd) best = { dx, dy, ssd: ssd / count };
    }
  }
  return best;
}

// IoU of the two thresholded masks after shifting b by (dx, dy).
function iou(a, b, dx, dy, threshold = 0.5) {
  let intersection = 0;
  let union = 0;
  for (let y = 0; y < a.h; y++) {
    const by = y + dy;
    if (by < 0 || by >= b.h) continue;
    for (let x = 0; x < a.w; x++) {
      const bx = x + dx;
      if (bx < 0 || bx >= b.w) continue;
      const av = a.cov[y * a.w + x] >= threshold;
      const bv = b.cov[by * b.w + bx] >= threshold;
      if (av && bv) intersection++;
      if (av || bv) union++;
    }
  }
  return union > 0 ? intersection / union : 0;
}

// Full comparison of one region: both coverage maps, their stats, the best
// alignment, and the residual after alignment.
function compareRegion(refImg, gotImg, region, options = {}) {
  const ref = coverage(refImg, region, options);
  const got = coverage(gotImg, region, options);
  const refStats = inkStats(ref, options.threshold || 0.5);
  const gotStats = inkStats(got, options.threshold || 0.5);
  const shift = bestShift(ref, got, options.maxShift || 8);
  const alignedIou = iou(ref, got, shift.dx, shift.dy, options.threshold || 0.5);
  return {
    region,
    ref: { stats: refStats, runs: runLengths(ref, options.threshold || 0.5), glyphs: glyphs(ref) },
    got: { stats: gotStats, runs: runLengths(got, options.threshold || 0.5), glyphs: glyphs(got) },
    shift,
    alignedIou,
  };
}

// Render a coverage map as an 8-bit grey PNG for inspection.
function coveragePng(map) {
  const data = Buffer.alloc(map.w * map.h * 4);
  for (let i = 0; i < map.w * map.h; i++) {
    const v = Math.round(clamp(map.cov[i], 0, 1) * 255);
    data[i * 4] = v;
    data[i * 4 + 1] = v;
    data[i * 4 + 2] = v;
    data[i * 4 + 3] = 255;
  }
  return { width: map.w, height: map.h, data };
}

module.exports = {
  readPng,
  writePng,
  pixel,
  rowBackground,
  coverage,
  inkStats,
  runLengths,
  glyphs,
  bestShift,
  iou,
  compareRegion,
  coveragePng,
};
