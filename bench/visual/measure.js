"use strict";

// Visual parity measurements between the C host and a real TurboWarp capture.
//
//   node measure.js align --tw DIR --host DIR [--tol 32]
//   node measure.js bg    --tw DIR --host DIR --frame N
//   node measure.js tiles --tw DIR --host DIR --project P.sb3 --trace T.jsonl --frame N
//   node measure.js pen   --tw DIR --host DIR --project P.sb3 --trace T.jsonl --frame N
//
// Every number is derived from the pixels; nothing is assumed about what the
// renderer "should" do except where a source asset provides the ground truth.

const fs = require("fs");
const path = require("path");

const { readPng, writePng } = require("./lib/png");
const img = require("./lib/img");
const sb3 = require("./lib/sb3");
const trace = require("./lib/trace");

function parseArgs(argv) {
  const args = { tol: 32, frame: 0, scale: 1, out: null };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--tw") args.tw = argv[++i];
    else if (a === "--host") args.host = argv[++i];
    else if (a === "--project") args.project = argv[++i];
    else if (a === "--trace") args.trace = argv[++i];
    else if (a === "--frame") args.frame = Number(argv[++i]);
    else if (a === "--frames") args.frames = argv[++i].split(",").map(Number);
    else if (a === "--tol") args.tol = Number(argv[++i]);
    else if (a === "--scale") args.scale = Number(argv[++i]);
    else if (a === "--out") args.out = argv[++i];
    else if (a === "--box") args.box = argv[++i];
    else if (a === "--zoom") args.zoom = Number(argv[++i]);
    else if (a === "--out-dir") args.outDir = argv[++i];
    else positional.push(a);
  }
  args.command = positional[0];
  return args;
}

function framePath(dir, n) {
  return path.join(dir, `frame_${String(n).padStart(4, "0")}.png`);
}

function listFrames(dir) {
  return fs
    .readdirSync(dir)
    .filter((f) => /^frame_\d+\.png$/.test(f))
    .map((f) => Number(f.slice(6, 10)))
    .sort((a, b) => a - b);
}

function round(v, digits = 3) {
  if (v === null || v === undefined || Number.isNaN(v)) return null;
  const f = 10 ** digits;
  return Math.round(v * f) / f;
}

// ---------------------------------------------------------------------------
// align: is frame N on each side the same simulation state?
// ---------------------------------------------------------------------------

function commandAlign(args) {
  const frames = listFrames(args.tw).filter((n) => fs.existsSync(framePath(args.host, n)));
  const rows = [];
  for (const n of frames) {
    const a = readPng(framePath(args.tw, n));
    const b = readPng(framePath(args.host, n));
    const d = img.diffStats(a, b, args.tol);
    const box = d.overBox;
    const boxShare = box
      ? ((box.right - box.left + 1) * (box.bottom - box.top + 1)) / (a.width * a.height)
      : 0;
    rows.push({
      frame: n,
      mae: round(d.mae, 4),
      max: round(d.max, 2),
      overShare: round(d.overShare, 5),
      overBox: box,
      overBoxShare: round(boxShare, 4),
      aligned: d.overShare < 0.25 && boxShare < 0.9,
    });
  }
  return { frames: rows };
}

// ---------------------------------------------------------------------------
// bg: stage background colour
// ---------------------------------------------------------------------------

function commandBg(args) {
  const a = readPng(framePath(args.tw, args.frame));
  const b = readPng(framePath(args.host, args.frame));
  const patches = {
    "top-left": [2, 2, 22, 22],
    "top-right": [a.width - 22, 2, a.width - 2, 22],
    "bottom-left": [2, a.height - 22, 22, a.height - 2],
    "bottom-right": [a.width - 22, a.height - 22, a.width - 2, a.height - 2],
  };
  const out = {};
  for (const [name, [x0, y0, x1, y1]] of Object.entries(patches)) {
    const tw = img.modalColour(a, x0, y0, x1, y1);
    const host = img.modalColour(b, x0, y0, x1, y1);
    out[name] = {
      tw: tw.rgb,
      host: host.rgb,
      delta: [host.rgb[0] - tw.rgb[0], host.rgb[1] - tw.rgb[1], host.rgb[2] - tw.rgb[2]],
      twShare: round(tw.count / ((x1 - x0) * (y1 - y0)), 3),
      hostShare: round(host.count / ((x1 - x0) * (y1 - y0)), 3),
    };
  }
  const whole = { tw: img.modalColour(a, 0, 0, a.width, a.height), host: img.modalColour(b, 0, 0, b.width, b.height) };
  return {
    frame: args.frame,
    patches: out,
    modalWholeFrame: {
      tw: whole.tw.rgb,
      host: whole.host.rgb,
      twShare: round(whole.tw.count / (a.width * a.height), 4),
      hostShare: round(whole.host.count / (b.width * b.height), 4),
    },
  };
}

// ---------------------------------------------------------------------------
// tiles: fill colour, corner radius, edge antialiasing, scale
// ---------------------------------------------------------------------------

const costumeCache = new Map();

function costumeImage(costume) {
  if (costumeCache.has(costume.md5ext)) {
    return costumeCache.get(costume.md5ext);
  }
  const decoded = readPngBuffer(costume.asset);
  costumeCache.set(costume.md5ext, decoded);
  return decoded;
}

function readPngBuffer(buf) {
  const { PNG } = require(path.join(__dirname, "..", "turbowarp", "node_modules", "pngjs"));
  const png = PNG.sync.read(buf);
  return { width: png.width, height: png.height, data: png.data };
}

// Alpha bounding box of a source costume, in source pixels.
function alphaBox(src, thr = 0.5) {
  let left = src.width;
  let top = src.height;
  let right = -1;
  let bottom = -1;
  for (let y = 0; y < src.height; y++) {
    for (let x = 0; x < src.width; x++) {
      if (src.data[(y * src.width + x) * 4 + 3] / 255 >= thr) {
        if (x < left) left = x;
        if (x > right) right = x;
        if (y < top) top = y;
        if (y > bottom) bottom = y;
      }
    }
  }
  return right < 0 ? null : { left, top, right, bottom };
}

function sourceCoverage(src) {
  const out = new Float32Array(src.width * src.height);
  for (let i = 0; i < out.length; i++) {
    out[i] = src.data[i * 4 + 3] / 255;
  }
  return out;
}

// Measure one drawn costume in one frame, inside a window that holds only that
// costume so neighbouring sprites cannot leak into the coverage map.
function measureTile(frameImg, win, fill, bg) {
  const w = win.x1 - win.x0;
  const h = win.y1 - win.y0;
  const cov = new Float32Array(w * h);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const o = ((y + win.y0) * frameImg.width + (x + win.x0)) * 4;
      cov[y * w + x] = img.coverage([frameImg.data[o], frameImg.data[o + 1], frameImg.data[o + 2]], fill, bg);
    }
  }
  const local = img.bbox(cov, w, h, 0.5);
  if (!local) {
    return null;
  }
  const box = { left: local.left + win.x0, top: local.top + win.y0, right: local.right + win.x0, bottom: local.bottom + win.y0 };
  // Straight edges, measured away from the corners.
  const insetY = Math.max(4, Math.round((box.bottom - box.top) * 0.25));
  const insetX = Math.max(4, Math.round((box.right - box.left) * 0.25));
  const edges = {
    left: img.edgeX(cov, w, h, Math.max(0, local.left - 3), local.left + 4, local.top + insetY, local.bottom - insetY),
    right: img.edgeX(cov, w, h, Math.min(w - 1, local.right + 3), local.right - 3, local.top + insetY, local.bottom - insetY),
    top: img.edgeY(cov, w, h, Math.max(0, local.top - 3), local.top + 4, local.left + insetX, local.right - insetX),
    bottom: img.edgeY(cov, w, h, Math.min(h - 1, local.bottom + 3), local.bottom - 3, local.left + insetX, local.right - insetX),
  };
  const maxR = Math.min(0.45 * Math.min(box.right - box.left, box.bottom - box.top), 60);
  const corners = {};
  for (const corner of ["tl", "tr", "bl", "br"]) {
    const samples = img.cornerSamples(cov, w, h, corner, local, edges, maxR);
    const fit = samples.length >= 3 ? img.fitCornerRadius(samples, maxR) : null;
    corners[corner] = fit ? { r: round(fit.r, 2), err: round(fit.err, 3), samples: samples.length } : null;
  }
  // Antialiasing profile across the left edge, averaged over the straight part.
  const profile = [];
  const xStart = Math.floor(edges.left) - 2;
  for (let k = 0; k < 5; k++) {
    const x = xStart + k;
    let sum = 0;
    let n = 0;
    for (let y = local.top + insetY; y < local.bottom - insetY; y++) {
      sum += img.covAt(cov, w, x, y);
      n++;
    }
    profile.push(n ? round(sum / n, 3) : null);
  }
  const transition = profile.filter((v) => v !== null && v > 0.02 && v < 0.98).length;
  // Edge sharpness: the largest coverage step between adjacent pixels, averaged
  // over the rows of the straight edge. A hard (nearest-neighbour) edge steps
  // by ~1.0 in one pixel; a filtered edge spreads the same step over two.
  const steps = [];
  for (let y = local.top + insetY; y < local.bottom - insetY; y++) {
    let best = 0;
    for (let k = 1; k < 5; k++) {
      const d = Math.abs(img.covAt(cov, w, xStart + k, y) - img.covAt(cov, w, xStart + k - 1, y));
      if (d > best) best = d;
    }
    steps.push(best);
  }
  return {
    box,
    edges: {
      left: round(edges.left + win.x0, 3),
      right: round(edges.right + win.x0, 3),
      top: round(edges.top + win.y0, 3),
      bottom: round(edges.bottom + win.y0, 3),
      width: round(edges.right - edges.left, 3),
      height: round(edges.bottom - edges.top, 3),
    },
    corners,
    leftEdgeProfile: profile,
    leftEdgeTransitionPx: transition,
    leftEdgeStep: round(img.mean(steps), 3),
  };
}

// Geometry of the visible shape inside a source costume: the 0.5-coverage
// bounding box and straight edges, in source pixels. Bitmap costumes in this
// project are opaque with the stage colour baked into the padding, so the shape
// is recovered by projecting onto the fill colour rather than by alpha.
function sourceGeometry(src, fill) {
  // A costume with transparency carries its shape in the alpha channel. An
  // opaque costume (a screenshot with the stage colour baked into the padding)
  // has to be recovered by projecting onto the fill colour instead.
  let hasAlpha = false;
  for (let i = 3; i < src.data.length; i += 4) {
    if (src.data[i] < 250) {
      hasAlpha = true;
      break;
    }
  }
  const padding = [src.data[0], src.data[1], src.data[2]];
  const degenerate =
    Math.abs(padding[0] - fill[0]) + Math.abs(padding[1] - fill[1]) + Math.abs(padding[2] - fill[2]) < 8;
  const cov = new Float32Array(src.width * src.height);
  for (let y = 0; y < src.height; y++) {
    for (let x = 0; x < src.width; x++) {
      const i = y * src.width + x;
      const o = i * 4;
      if (hasAlpha) {
        cov[i] = src.data[o + 3] / 255;
      } else if (degenerate) {
        cov[i] = 1;
      } else {
        cov[i] = img.coverage([src.data[o], src.data[o + 1], src.data[o + 2]], fill, padding);
      }
    }
  }
  const box = img.bbox(cov, src.width, src.height, 0.5);
  if (!box) return null;
  // A solid costume has no edge to find inside the image: its shape is the
  // whole bitmap.
  if (!hasAlpha && degenerate) {
    return {
      box,
      edges: { left: 0, top: 0, right: src.width, bottom: src.height },
      width: src.width,
      height: src.height,
      cornerR: null,
    };
  }
  const insetY = Math.max(4, Math.round((box.bottom - box.top) * 0.25));
  const insetX = Math.max(4, Math.round((box.right - box.left) * 0.25));
  const edges = {
    left: img.edgeX(cov, src.width, src.height, Math.max(0, box.left - 3), box.left + 4, box.top + insetY, box.bottom - insetY),
    right: img.edgeX(cov, src.width, src.height, Math.min(src.width - 1, box.right + 3), box.right - 3, box.top + insetY, box.bottom - insetY),
    top: img.edgeY(cov, src.width, src.height, Math.max(0, box.top - 3), box.top + 4, box.left + insetX, box.right - insetX),
    bottom: img.edgeY(cov, src.width, src.height, Math.min(src.height - 1, box.bottom + 3), box.bottom - 3, box.left + insetX, box.right - insetX),
  };
  const maxR = Math.min(0.45 * Math.min(box.right - box.left, box.bottom - box.top), 120);
  const cornerFits = [];
  for (const corner of ["tl", "tr", "bl", "br"]) {
    const samples = img.cornerSamples(cov, src.width, src.height, corner, box, edges, maxR);
    if (samples.length >= 3) cornerFits.push(img.fitCornerRadius(samples, maxR).r);
  }
  return {
    box,
    edges,
    width: edges.right - edges.left,
    height: edges.bottom - edges.top,
    cornerR: cornerFits.length ? img.mean(cornerFits) : null,
  };
}

function commandTiles(args) {
  const project = sb3.loadProject(args.project);
  const frames = readFramesSync(args.trace, args.frame);
  const frame = frames[args.frame];
  if (!frame) {
    throw new Error(`trace has no frame ${args.frame}`);
  }
  const a = readPng(framePath(args.tw, args.frame));
  const b = readPng(framePath(args.host, args.frame));
  const bg = img.modalColour(a, 0, 0, a.width, a.height).rgb;
  const matched = trace.matchTargets(frame, project);
  const out = [];
  for (const { state, def } of matched) {
    if (!state.visible) continue;
    const costume = def.costumes[state.costume - 1];
    if (!costume || !costume.asset || costume.dataFormat !== "png") continue;
    const rect = trace.targetRect({ ...state, rotationStyle: def.rotationStyle }, costume, args.scale);
    if (rect.left < -rect.width || rect.top < -rect.height) continue;
    if (rect.left > a.width || rect.top > a.height) continue;
    const src = costumeImage(costume);
    const sf = (state.size / 100) * args.scale;
    // Interior patch: left band of the visible box, clear of the number.
    const px0 = Math.round(rect.left + rect.width * 0.12);
    const px1 = Math.round(rect.left + rect.width * 0.28);
    const py0 = Math.round(rect.top + rect.height * 0.35);
    const py1 = Math.round(rect.top + rect.height * 0.65);
    const fillTw = img.modalColour(a, px0, py0, px1, py1);
    const fillHost = img.modalColour(b, px0, py0, px1, py1);
    const geo = sourceGeometry(src, fillTw.rgb);
    if (!geo) continue;
    const expected = {
      left: rect.left + (geo.edges.left / costume.resolution) * sf,
      top: rect.top + (geo.edges.top / costume.resolution) * sf,
      width: (geo.width / costume.resolution) * sf,
      height: (geo.height / costume.resolution) * sf,
      cornerR: geo.cornerR === null ? null : (geo.cornerR / costume.resolution) * sf,
    };
    const win = {
      x0: Math.max(0, Math.floor(expected.left) - 4),
      y0: Math.max(0, Math.floor(expected.top) - 4),
      x1: Math.min(a.width, Math.ceil(expected.left + expected.width) + 4),
      y1: Math.min(a.height, Math.ceil(expected.top + expected.height) + 4),
    };
    if (win.x1 - win.x0 < 8 || win.y1 - win.y0 < 8) continue;
    const tw = measureTile(a, win, fillTw.rgb, bg);
    const host = measureTile(b, win, fillHost.rgb, bg);
    out.push({
      target: state.name,
      costume: costume.name,
      size: state.size,
      expected: {
        left: round(expected.left, 2),
        top: round(expected.top, 2),
        width: round(expected.width, 2),
        height: round(expected.height, 2),
        cornerR: round(expected.cornerR, 2),
      },
      fill: {
        tw: fillTw.rgb,
        host: fillHost.rgb,
        delta: [fillHost.rgb[0] - fillTw.rgb[0], fillHost.rgb[1] - fillTw.rgb[1], fillHost.rgb[2] - fillTw.rgb[2]],
      },
      tw,
      host,
    });
  }
  return { frame: args.frame, background: bg, tiles: out };
}

function readFramesSync(file, maxFrame) {
  const lines = fs.readFileSync(file, "utf8").split("\n");
  const frames = [];
  for (const line of lines) {
    if (!line) continue;
    const f = JSON.parse(line);
    frames.push(f);
    if (f.frame >= maxFrame) break;
  }
  return frames;
}

// ---------------------------------------------------------------------------
// pen: stroke width and centring
// ---------------------------------------------------------------------------

function commandPen(args) {
  const project = sb3.loadProject(args.project);
  const frames = readFramesSync(args.trace, args.frame);
  const frame = frames[args.frame];
  const a = readPng(framePath(args.tw, args.frame));
  const b = readPng(framePath(args.host, args.frame));
  const lines = (frame.pen || []).filter((op) => op.op === "line");
  const out = [];
  for (const op of lines) {
    const p1 = trace.stageToCanvas(op.x1, op.y1, args.scale);
    const p2 = trace.stageToCanvas(op.x2, op.y2, args.scale);
    const dx = p2.x - p1.x;
    const dy = p2.y - p1.y;
    const len = Math.hypot(dx, dy);
    if (len < 12) continue;
    const vertical = Math.abs(dx) < 0.01;
    const horizontal = Math.abs(dy) < 0.01;
    if (!vertical && !horizontal) continue;
    const colour = [(op.color >> 16) & 0xff, (op.color >> 8) & 0xff, op.color & 0xff];
    const centre = vertical ? p1.x : p1.y;
    if (centre < 6 || centre > (vertical ? a.width : a.height) - 6) continue;
    // Sample at several points along the stroke and take the median, so a
    // sprite sitting on top of part of the line cannot skew the result.
    const positions = [0.2, 0.35, 0.5, 0.65, 0.8].map((t) =>
      vertical ? p1.y + dy * t : p1.x + dx * t
    );
    const sample = (image) => {
      const results = [];
      for (const along of positions) {
        const at = Math.round(along);
        const bgPix = vertical
          ? [imgPixel(image, Math.round(centre) - 6, at), imgPixel(image, Math.round(centre) + 6, at)]
          : [imgPixel(image, at, Math.round(centre) - 6), imgPixel(image, at, Math.round(centre) + 6)];
        const bg = [0, 1, 2].map((c) => (bgPix[0][c] + bgPix[1][c]) / 2);
        const vals = [];
        const from = Math.floor(centre) - 4;
        for (let k = 0; k < 9; k++) {
          const p = from + k;
          const pix = vertical ? imgPixel(image, p, at) : imgPixel(image, at, p);
          vals.push(img.clamp(img.coverage(pix, colour, bg), 0, 1));
        }
        let sum = 0;
        let weighted = 0;
        for (let k = 0; k < vals.length; k++) {
          sum += vals[k];
          weighted += vals[k] * (from + k + 0.5);
        }
        results.push({ profile: vals, width: sum, centroid: sum > 0 ? weighted / sum : null });
      }
      const widths = results.map((r) => r.width).filter((w) => w > 0.05);
      const centroids = results.map((r) => r.centroid).filter((c) => c !== null);
      const best = results.reduce((x, y) => (y.width > x.width ? y : x));
      return {
        profile: best.profile.map((v) => round(v, 3)),
        width: round(img.median(widths), 3),
        centroid: round(img.median(centroids), 3),
        samples: widths.length,
      };
    };
    out.push({
      op: { x1: op.x1, y1: op.y1, x2: op.x2, y2: op.y2, size: op.size, colour },
      expected: { centre: round(centre, 3), width: round(op.size * args.scale, 3), vertical },
      tw: sample(a),
      host: sample(b),
    });
  }
  // Pen dots: a zero-length stroke, so measure the blob's area and centroid.
  const dots = [];
  for (const op of (frame.pen || []).filter((o) => o.op === "dot")) {
    const p = trace.stageToCanvas(op.x, op.y, args.scale);
    if (p.x < 8 || p.y < 8 || p.x > a.width - 8 || p.y > a.height - 8) continue;
    const colour = [(op.color >> 16) & 0xff, (op.color >> 8) & 0xff, op.color & 0xff];
    const blob = (image) => {
      const bgPix = [imgPixel(image, Math.round(p.x) - 7, Math.round(p.y)), imgPixel(image, Math.round(p.x) + 7, Math.round(p.y))];
      const bg = [0, 1, 2].map((c) => (bgPix[0][c] + bgPix[1][c]) / 2);
      let area = 0;
      let sx = 0;
      let sy = 0;
      for (let y = Math.round(p.y) - 5; y <= Math.round(p.y) + 5; y++) {
        for (let x = Math.round(p.x) - 5; x <= Math.round(p.x) + 5; x++) {
          const c = img.clamp(img.coverage(imgPixel(image, x, y), colour, bg), 0, 1);
          area += c;
          sx += c * (x + 0.5);
          sy += c * (y + 0.5);
        }
      }
      return { area: round(area, 3), cx: area > 0 ? round(sx / area, 3) : null, cy: area > 0 ? round(sy / area, 3) : null };
    };
    dots.push({
      op: { x: op.x, y: op.y, size: op.size, colour },
      expected: { cx: round(p.x, 3), cy: round(p.y, 3), area: round(Math.PI * (op.size * 0.5) ** 2, 3) },
      tw: blob(a),
      host: blob(b),
    });
  }
  return { frame: args.frame, lines: out, dots };
}

function imgPixel(image, x, y) {
  if (x < 0 || y < 0 || x >= image.width || y >= image.height) return [0, 0, 0, 255];
  const o = (y * image.width + x) * 4;
  return [image.data[o], image.data[o + 1], image.data[o + 2], image.data[o + 3]];
}

// ---------------------------------------------------------------------------
// crop: write an enlarged region of one or both captures, for eyeballing
// ---------------------------------------------------------------------------

function commandCrop(args) {
  const box = args.box.split(",").map(Number);
  const [x0, y0, x1, y1] = box;
  const zoom = args.zoom || 1;
  const out = {};
  for (const side of ["tw", "host"]) {
    const dir = args[side];
    if (!dir) continue;
    const src = readPng(framePath(dir, args.frame));
    const region = img.crop(src, x0, y0, x1, y1);
    const big = { width: region.width * zoom, height: region.height * zoom, data: Buffer.alloc(region.width * zoom * region.height * zoom * 4) };
    for (let y = 0; y < big.height; y++) {
      for (let x = 0; x < big.width; x++) {
        const s = ((y / zoom | 0) * region.width + (x / zoom | 0)) * 4;
        const d = (y * big.width + x) * 4;
        big.data[d] = region.data[s];
        big.data[d + 1] = region.data[s + 1];
        big.data[d + 2] = region.data[s + 2];
        big.data[d + 3] = region.data[s + 3];
      }
    }
    const file = path.join(args.outDir || ".", `${side}_f${args.frame}_${x0}_${y0}_${x1}_${y1}_x${zoom}.png`);
    writePng(file, big);
    out[side] = file;
  }
  return out;
}

// ---------------------------------------------------------------------------
// filter: which resampling filter does each side use for a bitmap costume?
// ---------------------------------------------------------------------------

// Resample a source costume into the rect it occupies on the canvas, using
// either nearest-neighbour or bilinear sampling, and score both against what
// each renderer actually produced. The winner names the filter.
function commandFilter(args) {
  const project = sb3.loadProject(args.project);
  const frames = readFramesSync(args.trace, args.frame);
  const frame = frames[args.frame];
  const a = readPng(framePath(args.tw, args.frame));
  const b = readPng(framePath(args.host, args.frame));
  const matched = trace.matchTargets(frame, project);
  const out = [];
  for (const { state, def } of matched) {
    if (!state.visible) continue;
    const costume = def.costumes[state.costume - 1];
    if (!costume || !costume.asset || costume.dataFormat !== "png") continue;
    const rect = trace.targetRect({ ...state, rotationStyle: def.rotationStyle }, costume, args.scale);
    if (rect.angle !== 0) continue;
    const src = costumeImage(costume);
    const sb = alphaBox(src);
    if (!sb) continue;
    const x0 = Math.max(0, Math.floor(rect.left + (sb.left / costume.resolution) * (state.size / 100)));
    const y0 = Math.max(0, Math.floor(rect.top + (sb.top / costume.resolution) * (state.size / 100)));
    const x1 = Math.min(a.width, Math.ceil(rect.left + (sb.right / costume.resolution) * (state.size / 100)));
    const y1 = Math.min(a.height, Math.ceil(rect.top + (sb.bottom / costume.resolution) * (state.size / 100)));
    if (x1 - x0 < 8 || y1 - y0 < 8) continue;
    const scores = { tw: { nearest: 0, bilinear: 0 }, host: { nearest: 0, bilinear: 0 } };
    let n = 0;
    for (let y = y0; y < y1; y++) {
      const sy = (y + 0.5 - rect.top) * src.height / rect.height - 0.5;
      for (let x = x0; x < x1; x++) {
        const sx = (x + 0.5 - rect.left) * src.width / rect.width - 0.5;
        const near = sampleNearest(src, sx, sy);
        const bil = sampleBilinear(src, sx, sy);
        const tw = imgPixel(a, x, y);
        const host = imgPixel(b, x, y);
        scores.tw.nearest += colourDistance(tw, near);
        scores.tw.bilinear += colourDistance(tw, bil);
        scores.host.nearest += colourDistance(host, near);
        scores.host.bilinear += colourDistance(host, bil);
        n++;
      }
    }
    out.push({
      costume: costume.name,
      size: state.size,
      pixels: n,
      tw: { nearest: round(scores.tw.nearest / n, 3), bilinear: round(scores.tw.bilinear / n, 3) },
      host: { nearest: round(scores.host.nearest / n, 3), bilinear: round(scores.host.bilinear / n, 3) },
    });
  }
  return { frame: args.frame, costumes: out };
}

function sampleNearest(src, sx, sy) {
  const ix = img.clamp(Math.round(sx), 0, src.width - 1);
  const iy = img.clamp(Math.round(sy), 0, src.height - 1);
  const o = (iy * src.width + ix) * 4;
  return [src.data[o], src.data[o + 1], src.data[o + 2]];
}

function sampleBilinear(src, sx, sy) {
  const ix = Math.floor(sx);
  const iy = Math.floor(sy);
  const fx = sx - ix;
  const fy = sy - iy;
  const x0 = img.clamp(ix, 0, src.width - 1);
  const x1 = img.clamp(ix + 1, 0, src.width - 1);
  const y0 = img.clamp(iy, 0, src.height - 1);
  const y1 = img.clamp(iy + 1, 0, src.height - 1);
  const out = [0, 0, 0];
  for (let c = 0; c < 3; c++) {
    const p00 = src.data[(y0 * src.width + x0) * 4 + c];
    const p10 = src.data[(y0 * src.width + x1) * 4 + c];
    const p01 = src.data[(y1 * src.width + x0) * 4 + c];
    const p11 = src.data[(y1 * src.width + x1) * 4 + c];
    out[c] = (1 - fx) * (1 - fy) * p00 + fx * (1 - fy) * p10 + (1 - fx) * fy * p01 + fx * fy * p11;
  }
  return out;
}

function colourDistance(p, q) {
  return (Math.abs(p[0] - q[0]) + Math.abs(p[1] - q[1]) + Math.abs(p[2] - q[2])) / 3;
}

// ---------------------------------------------------------------------------
// offset: is one side simply N frames behind the other?
// ---------------------------------------------------------------------------

// Compare every TurboWarp frame against every host frame on a 4x downsampled
// grid and report the pairs with the lowest difference. A constant offset with
// a low MAE means the two runs are the same simulation, just phase-shifted; a
// high MAE everywhere means they are in different states entirely.
function commandOffset(args) {
  const frames = listFrames(args.tw).filter((n) => fs.existsSync(framePath(args.host, n)));
  const twFrames = frames.map((n) => readPng(framePath(args.tw, n)));
  const hostFrames = frames.map((n) => readPng(framePath(args.host, n)));
  const step = 4;
  const pairs = [];
  for (let i = 0; i < frames.length; i++) {
    for (let j = 0; j < frames.length; j++) {
      const a = twFrames[i];
      const b = hostFrames[j];
      let sum = 0;
      let n = 0;
      for (let y = 0; y < a.height; y += step) {
        for (let x = 0; x < a.width; x += step) {
          const o = (y * a.width + x) * 4;
          sum += (Math.abs(a.data[o] - b.data[o]) + Math.abs(a.data[o + 1] - b.data[o + 1]) + Math.abs(a.data[o + 2] - b.data[o + 2])) / 3;
          n++;
        }
      }
      pairs.push({ tw: frames[i], host: frames[j], offset: frames[j] - frames[i], mae: sum / n });
    }
  }
  pairs.sort((p, q) => p.mae - q.mae);
  const byOffset = new Map();
  for (const p of pairs) {
    if (!byOffset.has(p.offset)) byOffset.set(p.offset, []);
    byOffset.get(p.offset).push(p.mae);
  }
  const offsets = [...byOffset.entries()]
    .map(([offset, list]) => ({ offset, best: Math.min(...list), median: img.median(list) }))
    .sort((a, b) => a.median - b.median);
  return {
    best: pairs.slice(0, 5).map((p) => ({ tw: p.tw, host: p.host, offset: p.offset, mae: round(p.mae, 3) })),
    offsets: offsets.slice(0, 8).map((o) => ({ offset: o.offset, best: round(o.best, 3), median: round(o.median, 3) })),
  };
}

// ---------------------------------------------------------------------------

function main() {
  const args = parseArgs(process.argv.slice(2));
  const commands = { align: commandAlign, bg: commandBg, tiles: commandTiles, pen: commandPen, crop: commandCrop, filter: commandFilter, offset: commandOffset };
  const fn = commands[args.command];
  if (!fn) {
    console.error("usage: measure.js <align|bg|tiles|pen> --tw DIR --host DIR [...]");
    process.exit(2);
  }
  const result = fn(args);
  const text = JSON.stringify(result, null, 2);
  if (args.out) {
    fs.writeFileSync(args.out, text);
    console.log(`wrote ${args.out}`);
  } else {
    console.log(text);
  }
}

main();
