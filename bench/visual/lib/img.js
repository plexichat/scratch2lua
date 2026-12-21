"use strict";

// Pixel-level primitives shared by the visual parity measurements.
//
// The central idea is *coverage*: when a shape of known colour `fg` is drawn
// over a known background `bg`, the rendered pixel is fg*a + bg*(1-a). Solving
// that for `a` recovers how much of the pixel the shape covered, which is what
// antialiasing, corner radii and stroke widths are actually made of. It works
// for both a GPU (which computes the same blend in the shader) and a software
// rasteriser, so the two can be compared on equal terms.

function clamp(v, lo, hi) {
  return v < lo ? lo : v > hi ? hi : v;
}

// Fraction of `fg` in `pixel`, given the background it was drawn over.
function coverage(pixel, fg, bg) {
  const dr = fg[0] - bg[0];
  const dg = fg[1] - bg[1];
  const db = fg[2] - bg[2];
  const dd = dr * dr + dg * dg + db * db;
  if (dd < 1) {
    return 0;
  }
  return ((pixel[0] - bg[0]) * dr + (pixel[1] - bg[1]) * dg + (pixel[2] - bg[2]) * db) / dd;
}

function coverageMap(img, fg, bg) {
  const out = new Float32Array(img.width * img.height);
  for (let y = 0; y < img.height; y++) {
    for (let x = 0; x < img.width; x++) {
      const o = (y * img.width + x) * 4;
      out[y * img.width + x] = coverage([img.data[o], img.data[o + 1], img.data[o + 2]], fg, bg);
    }
  }
  return out;
}

function covAt(cov, w, x, y) {
  if (x < 0 || y < 0 || x >= w) {
    return 0;
  }
  return cov[y * w + x];
}

// Bounding box of the pixels whose coverage is at least `thr`, in pixel
// indices. Returns null when nothing is covered.
function bbox(cov, w, h, thr) {
  let left = w;
  let top = h;
  let right = -1;
  let bottom = -1;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      if (cov[y * w + x] >= thr) {
        if (x < left) left = x;
        if (x > right) right = x;
        if (y < top) top = y;
        if (y > bottom) bottom = y;
      }
    }
  }
  return right < 0 ? null : { left, top, right, bottom };
}

// Subpixel position where coverage crosses 0.5, scanning from `from` towards
// `to` (exclusive). Pixel i covers [i, i+1) and is sampled at its centre
// i+0.5, so the result is in continuous pixel coordinates.
function crossing(cov, w, from, to, y) {
  const step = to > from ? 1 : -1;
  let prev = covAt(cov, w, from, y);
  for (let x = from + step; x !== to; x += step) {
    const cur = covAt(cov, w, x, y);
    if ((prev < 0.5 && cur >= 0.5) || (prev >= 0.5 && cur < 0.5)) {
      const t = (0.5 - prev) / (cur - prev);
      return x - step + 0.5 + t * step;
    }
    prev = cur;
  }
  return null;
}

// Subpixel position where coverage crosses 0.5 along a column.
function crossingY(cov, w, h, x, from, to) {
  const step = to > from ? 1 : -1;
  let prev = covAt(cov, w, x, from);
  for (let y = from + step; y !== to; y += step) {
    const cur = covAt(cov, w, x, y);
    if ((prev < 0.5 && cur >= 0.5) || (prev >= 0.5 && cur < 0.5)) {
      const t = (0.5 - prev) / (cur - prev);
      return y - step + 0.5 + t * step;
    }
    prev = cur;
  }
  return null;
}

// Straight-edge position: the median 0.5-crossing over a band of rows (or
// columns), which is robust against a stray antialiased pixel.
function edgeX(cov, w, h, x0, x1, y0, y1) {
  const xs = [];
  for (let y = y0; y < y1; y++) {
    const c = crossing(cov, w, x0, x1, y);
    if (c !== null) xs.push(c);
  }
  return median(xs);
}

function edgeY(cov, w, h, y0, y1, x0, x1) {
  const ys = [];
  for (let x = x0; x < x1; x++) {
    const c = crossingY(cov, w, h, x, y0, y1);
    if (c !== null) ys.push(c);
  }
  return median(ys);
}

function median(values) {
  if (values.length === 0) {
    return null;
  }
  const s = values.slice().sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
}

function mean(values) {
  if (values.length === 0) {
    return null;
  }
  let sum = 0;
  for (const v of values) sum += v;
  return sum / values.length;
}

function rms(values) {
  if (values.length === 0) {
    return null;
  }
  let sum = 0;
  for (const v of values) sum += v * v;
  return Math.sqrt(sum / values.length);
}

// Inset of a rounded corner from the straight edge, as a function of the
// distance `d` from that edge. A quarter circle of radius r leaves the edge at
// d = 0 with inset r and reaches the straight edge at d = r.
function cornerInset(r, d) {
  if (d >= r) {
    return 0;
  }
  const t = r - d;
  return r - Math.sqrt(Math.max(0, r * r - t * t));
}

// Fit the corner radius to the measured boundary of one corner.
//
// `samples` is a list of { d, inset } where d is the distance from the straight
// edge the corner joins and inset is how far the boundary sits inside that
// edge. The fit searches r on a 0.01 px grid and lets a constant offset absorb
// any subpixel bias in the edge position.
function fitCornerRadius(samples, maxR) {
  let best = null;
  for (let r = 0.5; r <= maxR; r += 0.01) {
    const residuals = samples.map((s) => s.inset - cornerInset(r, s.d));
    const offset = median(residuals);
    const err = rms(residuals.map((v) => v - offset));
    if (best === null || err < best.err) {
      best = { r, offset, err };
    }
  }
  return best;
}

// Collect the boundary samples for one corner of a shape.
//
// corner is "tl", "tr", "bl" or "br"; `box` is the shape's pixel bounding box;
// `edges` holds the subpixel straight-edge positions.
function cornerSamples(cov, w, h, corner, box, edges, maxR) {
  const samples = [];
  const leftCorner = corner === "tl" || corner === "bl";
  const topCorner = corner === "tl" || corner === "tr";
  const yStart = topCorner ? box.top : box.bottom;
  const yEnd = topCorner ? Math.min(box.bottom, box.top + Math.ceil(maxR)) : Math.max(box.top, box.bottom - Math.ceil(maxR));
  const step = topCorner ? 1 : -1;
  for (let y = yStart; topCorner ? y <= yEnd : y >= yEnd; y += step) {
    const d = topCorner ? y + 0.5 - edges.top : edges.bottom - (y + 0.5);
    if (d < 0.25) {
      continue;
    }
    const c = leftCorner
      ? crossing(cov, w, Math.max(0, box.left - 2), box.right + 1, y)
      : crossing(cov, w, Math.min(w - 1, box.right + 2), box.left - 1, y);
    if (c === null) {
      continue;
    }
    const inset = leftCorner ? c - edges.left : edges.right - c;
    samples.push({ d, inset });
  }
  return samples;
}

// Most common exact RGB triple in a rectangle.
function modalColour(img, x0, y0, x1, y1) {
  const counts = new Map();
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const o = (y * img.width + x) * 4;
      const key = (img.data[o] << 16) | (img.data[o + 1] << 8) | img.data[o + 2];
      counts.set(key, (counts.get(key) || 0) + 1);
    }
  }
  let bestKey = 0;
  let bestCount = -1;
  for (const [key, count] of counts) {
    if (count > bestCount) {
      bestCount = count;
      bestKey = key;
    }
  }
  return { rgb: [(bestKey >> 16) & 0xff, (bestKey >> 8) & 0xff, bestKey & 0xff], count: bestCount };
}

function meanColour(img, x0, y0, x1, y1) {
  let r = 0;
  let g = 0;
  let b = 0;
  let n = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const o = (y * img.width + x) * 4;
      r += img.data[o];
      g += img.data[o + 1];
      b += img.data[o + 2];
      n++;
    }
  }
  return n === 0 ? null : [r / n, g / n, b / n];
}

function crop(img, x0, y0, x1, y1) {
  const w = x1 - x0;
  const h = y1 - y0;
  const out = { width: w, height: h, data: Buffer.alloc(w * h * 4) };
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const src = ((y + y0) * img.width + (x + x0)) * 4;
      const dst = (y * w + x) * 4;
      out.data[dst] = img.data[src];
      out.data[dst + 1] = img.data[src + 1];
      out.data[dst + 2] = img.data[src + 2];
      out.data[dst + 3] = img.data[src + 3];
    }
  }
  return out;
}

// Per-pixel difference statistics between two same-sized images.
function diffStats(a, b, tol) {
  if (a.width !== b.width || a.height !== b.height) {
    throw new Error(`size mismatch: ${a.width}x${a.height} vs ${b.width}x${b.height}`);
  }
  let sum = 0;
  let over = 0;
  let max = 0;
  let maxAt = null;
  let left = a.width;
  let top = a.height;
  let right = -1;
  let bottom = -1;
  for (let y = 0; y < a.height; y++) {
    for (let x = 0; x < a.width; x++) {
      const o = (y * a.width + x) * 4;
      const dr = Math.abs(a.data[o] - b.data[o]);
      const dg = Math.abs(a.data[o + 1] - b.data[o + 1]);
      const db = Math.abs(a.data[o + 2] - b.data[o + 2]);
      const d = (dr + dg + db) / 3;
      sum += d;
      if (d > max) {
        max = d;
        maxAt = [x, y];
      }
      if (d > tol) {
        over++;
        if (x < left) left = x;
        if (x > right) right = x;
        if (y < top) top = y;
        if (y > bottom) bottom = y;
      }
    }
  }
  const n = a.width * a.height;
  return {
    mae: sum / n,
    max,
    maxAt,
    overShare: over / n,
    overBox: right < 0 ? null : { left, top, right, bottom },
  };
}

module.exports = {
  clamp,
  coverage,
  coverageMap,
  covAt,
  bbox,
  crossing,
  crossingY,
  edgeX,
  edgeY,
  median,
  mean,
  rms,
  cornerInset,
  fitCornerRadius,
  cornerSamples,
  modalColour,
  meanColour,
  crop,
  diffStats,
};
