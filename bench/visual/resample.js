// Reproduce the C host's costume blit exactly, then test whether TurboWarp's
// edges are explained by a different resampling filter or by a sub-pixel shift.
//
//   node resample.js --project <unpacked-sb3-dir> --trace <trace.jsonl> \
//                    --frame 35 --ref <tw/frame_0035.png> --got <host/frame_0035.png> \
//                    --costume 2 [--json out.json]
//
// The host's mapping (src/host/host_render.c, draw_target + draw_bitmap_axis) is:
//
//   origin_x  = stage_w/2 + target.x
//   delta_x   = (rotationCentreX - logical_w/2) * size/100
//   imageCentreX = origin_x - delta_x
//   step_x    = logical_w * size/100 / image_w
//   sx(x)     = (x + 0.5 - imageCentreX) / step_x + image_w/2 - 0.5
//
// and the pixel is a 2x2 bilinear sample of the source at (sx, sy). This tool
// reproduces that, checks it against the host frame, then re-renders the same
// costume with alternative filters and sub-pixel offsets and scores each
// against the TurboWarp frame. Whichever variant scores lowest names the cause.

const fs = require("fs");
const path = require("path");
const { PNG } = require("pngjs");

function loadPng(file) {
  const png = PNG.sync.read(fs.readFileSync(file));
  return { width: png.width, height: png.height, data: png.data };
}

function parseArgs(argv) {
  const args = { frame: 35, costume: 2, json: null };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--project") args.project = argv[++i];
    else if (a === "--trace") args.trace = argv[++i];
    else if (a === "--frame") args.frame = Number(argv[++i]);
    else if (a === "--ref") args.ref = argv[++i];
    else if (a === "--got") args.got = argv[++i];
    else if (a === "--costume") args.costume = Number(argv[++i]);
    else if (a === "--json") args.json = argv[++i];
  }
  return args;
}

// ---------------------------------------------------------------------------
// Project and trace lookup
// ---------------------------------------------------------------------------

function loadProject(dir) {
  const project = JSON.parse(fs.readFileSync(path.join(dir, "project.json"), "utf8"));
  return project;
}

function findCostume(project, spriteName, costumeNumber) {
  const target = project.targets.find((t) => t.name === spriteName);
  if (!target) {
    throw new Error(`no sprite named ${spriteName}`);
  }
  const costume = target.costumes[costumeNumber - 1];
  if (!costume) {
    throw new Error(`sprite ${spriteName} has no costume ${costumeNumber}`);
  }
  return { target, costume };
}

function findTraceTarget(tracePath, frame, spriteName, costumeNumber) {
  const lines = fs.readFileSync(tracePath, "utf8").split("\n").filter(Boolean);
  for (const line of lines) {
    const entry = JSON.parse(line);
    if (entry.frame !== frame) {
      continue;
    }
    const hits = entry.targets.filter((t) => t.name === spriteName && t.costume === costumeNumber && t.visible);
    if (hits.length) {
      return hits[0];
    }
  }
  throw new Error(`no visible ${spriteName} costume ${costumeNumber} on frame ${frame}`);
}

// ---------------------------------------------------------------------------
// The host's blit
// ---------------------------------------------------------------------------

// Nearest-neighbour sample: what gl.NEAREST does.
function sampleNearest(src, sx, sy) {
  const ix = Math.round(sx);
  const iy = Math.round(sy);
  const x = ix < 0 ? 0 : ix >= src.width ? src.width - 1 : ix;
  const y = iy < 0 ? 0 : iy >= src.height ? src.height - 1 : iy;
  const p = (y * src.width + x) * 4;
  return [src.data[p], src.data[p + 1], src.data[p + 2]];
}

// Bilinear 2x2 sample, matching draw_bitmap_axis.
function sampleBilinear(src, sx, sy) {
  const ix = Math.floor(sx);
  const iy = Math.floor(sy);
  const fx = sx - ix;
  const fy = sy - iy;
  const x0 = ix < 0 ? 0 : ix;
  const y0 = iy < 0 ? 0 : iy;
  const x1 = ix + 1 < src.width ? ix + 1 : ix;
  const y1 = iy + 1 < src.height ? iy + 1 : iy;
  const p00 = (y0 * src.width + x0) * 4;
  const p10 = (y0 * src.width + x1) * 4;
  const p01 = (y1 * src.width + x0) * 4;
  const p11 = (y1 * src.width + x1) * 4;
  const w00 = (1 - fx) * (1 - fy);
  const w10 = fx * (1 - fy);
  const w01 = (1 - fx) * fy;
  const w11 = fx * fy;
  return [
    src.data[p00] * w00 + src.data[p10] * w10 + src.data[p01] * w01 + src.data[p11] * w11,
    src.data[p00 + 1] * w00 + src.data[p10 + 1] * w10 + src.data[p01 + 1] * w01 + src.data[p11 + 1] * w11,
    src.data[p00 + 2] * w00 + src.data[p10 + 2] * w10 + src.data[p01 + 2] * w01 + src.data[p11 + 2] * w11,
  ];
}

// Area average over the output pixel's footprint, in source-pixel index space
// where texel i spans [i, i + 1). The footprint is 1/step wide: step is
// destination pixels per source pixel, so one destination pixel covers
// 1/step source pixels. This is what a box filter (or a mipmapped GPU) would
// produce.
function sampleBox(src, sx, sy, stepX, stepY) {
  const x0 = sx - stepX / 2;
  const x1 = sx + stepX / 2;
  const y0 = sy - stepY / 2;
  const y1 = sy + stepY / 2;
  let r = 0;
  let g = 0;
  let b = 0;
  let total = 0;
  for (let ty = Math.floor(y0); ty < Math.ceil(y1); ty++) {
    if (ty < 0 || ty >= src.height) continue;
    const wy = Math.min(y1, ty + 1) - Math.max(y0, ty);
    if (wy <= 0) continue;
    for (let tx = Math.floor(x0); tx < Math.ceil(x1); tx++) {
      if (tx < 0 || tx >= src.width) continue;
      const wx = Math.min(x1, tx + 1) - Math.max(x0, tx);
      if (wx <= 0) continue;
      const w = wx * wy;
      const p = (ty * src.width + tx) * 4;
      r += src.data[p] * w;
      g += src.data[p + 1] * w;
      b += src.data[p + 2] * w;
      total += w;
    }
  }
  if (total === 0) {
    return [0, 0, 0];
  }
  return [r / total, g / total, b / total];
}

// Render one costume into a stage-sized buffer using the host's geometry.
function renderCostume({ src, logicalW, logicalH, rotationCentreX, rotationCentreY, size, x, y, stageW, stageH, filter, shiftX, shiftY }) {
  const out = new Float32Array(stageW * stageH * 3);
  const sizeFactor = size / 100;
  const drawW = logicalW * sizeFactor;
  const drawH = logicalH * sizeFactor;
  const stepX = drawW / src.width;
  const stepY = drawH / src.height;
  const originX = stageW / 2 + x;
  const originY = stageH / 2 - y;
  const deltaX = (rotationCentreX - logicalW / 2) * sizeFactor;
  const deltaY = (rotationCentreY - logicalH / 2) * sizeFactor;
  const centreX = originX - deltaX + (shiftX || 0);
  const centreY = originY - deltaY + (shiftY || 0);
  const invStepX = 1 / stepX;
  const invStepY = 1 / stepY;
  const cx = src.width / 2;
  const cy = src.height / 2;
  // Score only the area the image actually covers, so the comparison never
  // includes pixels the blit deliberately leaves alone.
  const halfW = src.width * stepX * 0.5;
  const halfH = src.height * stepY * 0.5;
  const bx0 = Math.max(0, Math.floor(centreX - halfW));
  const bx1 = Math.min(stageW, Math.ceil(centreX + halfW));
  const by0 = Math.max(0, Math.floor(centreY - halfH));
  const by1 = Math.min(stageH, Math.ceil(centreY + halfH));
  for (let py = by0; py < by1; py++) {
    const sy = (py + 0.5 - centreY) * invStepY + cy - 0.5;
    const iy = Math.floor(sy);
    if (iy < -1 || iy >= src.height) {
      continue;
    }
    for (let px = bx0; px < bx1; px++) {
      const sx = (px + 0.5 - centreX) * invStepX + cx - 0.5;
      const ix = Math.floor(sx);
      if (ix < -1 || ix >= src.width) {
        continue;
      }
      const rgb =
        filter === "box"
          ? sampleBox(src, sx + 0.5, sy + 0.5, invStepX, invStepY)
          : filter === "nearest"
            ? sampleNearest(src, sx, sy)
            : sampleBilinear(src, sx, sy);
      const o = (py * stageW + px) * 3;
      out[o] = rgb[0];
      out[o + 1] = rgb[1];
      out[o + 2] = rgb[2];
    }
  }
  return { out, box: [bx0, by0, bx1, by1], stepX, stepY, centreX, centreY };
}

// Mean absolute difference over the rendered box, against a frame.
function score(rendered, frame) {
  const [x0, y0, x1, y1] = rendered.box;
  let sum = 0;
  let n = 0;
  let max = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const o = (y * frame.width + x) * 3;
      const i = (y * frame.width + x) * 4;
      const d =
        (Math.abs(rendered.out[o] - frame.data[i]) +
          Math.abs(rendered.out[o + 1] - frame.data[i + 1]) +
          Math.abs(rendered.out[o + 2] - frame.data[i + 2])) /
        3;
      sum += d;
      if (d > max) max = d;
      n++;
    }
  }
  return { mae: sum / n, max, pixels: n };
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.project || !args.trace || !args.ref || !args.got) {
    console.error("usage: node resample.js --project DIR --trace FILE --frame N --ref PNG --got PNG --costume N");
    process.exit(2);
  }
  const project = loadProject(args.project);
  const { costume } = findCostume(project, "Thumbn", args.costume);
  const state = findTraceTarget(args.trace, args.frame, "Thumbn", args.costume);
  const src = loadPng(path.join(args.project, costume.md5ext));
  const ref = loadPng(args.ref);
  const got = loadPng(args.got);
  const base = {
    src,
    logicalW: costume.rotationCenterX !== undefined ? src.width / costume.bitmapResolution : src.width,
    logicalH: src.height / costume.bitmapResolution,
    rotationCentreX: costume.rotationCenterX / costume.bitmapResolution,
    rotationCentreY: costume.rotationCenterY / costume.bitmapResolution,
    size: state.size,
    x: state.x,
    y: state.y,
    stageW: ref.width,
    stageH: ref.height,
  };

  const results = { costume: costume.name, frame: args.frame };

  // 1. Does the model reproduce the host's own frame?
  const bilinear = renderCostume({ ...base, filter: "bilinear" });
  results.host_model = score(bilinear, got);
  results.tw_bilinear = score(bilinear, ref);

  // 2. Box filter instead of the 2x2 bilinear.
  const box = renderCostume({ ...base, filter: "box" });
  results.host_box = score(box, got);
  results.tw_box = score(box, ref);

  // 2b. Nearest-neighbour, which is what gl.NEAREST would give.
  const nearest = renderCostume({ ...base, filter: "nearest" });
  results.host_nearest = score(nearest, got);
  results.tw_nearest = score(nearest, ref);

  // 3. Sweep a sub-pixel shift of the bilinear model against TurboWarp.
  let best = { shiftX: 0, shiftY: 0, mae: results.tw_bilinear.mae };
  for (let sx = -0.4; sx <= 0.401; sx += 0.05) {
    for (let sy = -0.4; sy <= 0.401; sy += 0.05) {
      const r = renderCostume({ ...base, filter: "bilinear", shiftX: sx, shiftY: sy });
      const s = score(r, ref);
      if (s.mae < best.mae) {
        best = { shiftX: Number(sx.toFixed(2)), shiftY: Number(sy.toFixed(2)), mae: s.mae };
      }
    }
  }
  results.best_shift = best;

  // 4. Box filter plus the best shift, to see whether the two are independent.
  const boxShift = renderCostume({ ...base, filter: "box", shiftX: best.shiftX, shiftY: best.shiftY });
  results.tw_box_shift = score(boxShift, ref);

  results.geometry = {
    step_x: Number(bilinear.stepX.toFixed(6)),
    step_y: Number(bilinear.stepY.toFixed(6)),
    image_centre: [Number(bilinear.centreX.toFixed(4)), Number(bilinear.centreY.toFixed(4))],
    source_size: [src.width, src.height],
    logical_size: [base.logicalW, base.logicalH],
    rotation_centre: [base.rotationCentreX, base.rotationCentreY],
  };

  // 5. Whole-frame prediction: composite every tile of this sprite with each
  // filter over the host frame and score the result against TurboWarp. This is
  // what the frame would look like if only the filter changed.
  results.composite = compositeAllTiles({ project, projectDir: args.project, trace: args.trace, frame: args.frame, ref, got });

  console.log(JSON.stringify(results, null, 1));
  if (args.json) {
    fs.writeFileSync(args.json, JSON.stringify(results, null, 1));
  }
}

// Every visible bitmap clone of `Thumbn` on this frame, rendered with each
// filter and pasted over the host frame, scored against TurboWarp inside the
// region those tiles cover. The ghost clone is skipped: it is already baked
// into the host frame, so compositing it again would double-draw it.
function compositeAllTiles({ project, projectDir, trace, frame, ref, got }) {
  const lines = fs.readFileSync(trace, "utf8").split("\n").filter(Boolean);
  let entry = null;
  for (const line of lines) {
    const parsed = JSON.parse(line);
    if (parsed.frame === frame) {
      entry = parsed;
      break;
    }
  }
  if (!entry) {
    return null;
  }
  const sprite = project.targets.find((t) => t.name === "Thumbn");
  const clones = entry.targets.filter(
    (t) => t.name === "Thumbn" && t.visible && !(t.effects && t.effects.ghost)
  );
  const out = {};
  const boxes = [];
  for (const filter of ["bilinear", "nearest"]) {
    const buf = Buffer.from(got.data);
    boxes.length = 0;
    for (const clone of clones) {
      const costume = sprite.costumes[clone.costume - 1];
      // Only bitmap costumes are resampled by the blit; the SVG backdrop is
      // rasterised at the render scale and blitted 1:1.
      if (costume.dataFormat !== "png") {
        continue;
      }
      const src = loadPng(path.join(projectDir, costume.md5ext));
      const rendered = renderCostume({
        src,
        logicalW: src.width / costume.bitmapResolution,
        logicalH: src.height / costume.bitmapResolution,
        rotationCentreX: costume.rotationCenterX / costume.bitmapResolution,
        rotationCentreY: costume.rotationCenterY / costume.bitmapResolution,
        size: clone.size,
        x: clone.x,
        y: clone.y,
        stageW: ref.width,
        stageH: ref.height,
        filter,
      });
      const [x0, y0, x1, y1] = rendered.box;
      boxes.push(rendered.box);
      for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
          const o = (y * ref.width + x) * 3;
          const i = (y * ref.width + x) * 4;
          for (let c = 0; c < 3; c++) {
            buf[i + c] = Math.max(0, Math.min(255, Math.round(rendered.out[o + c])));
          }
        }
      }
    }
    out[filter] = scoreRegion(ref, buf, boxes);
  }
  out.host = scoreRegion(ref, got.data, boxes);
  out.outside = scoreOutside(ref, got.data, boxes);
  out.region_pixels = boxes.reduce((a, [x0, y0, x1, y1]) => a + (x1 - x0) * (y1 - y0), 0);
  out.stage_pixels = ref.width * ref.height;
  return out;
}

// MAE over every pixel that no tile box covers.
function scoreOutside(ref, buf, boxes) {
  const covered = new Uint8Array(ref.width * ref.height);
  for (const [x0, y0, x1, y1] of boxes) {
    for (let y = y0; y < y1; y++) {
      for (let x = x0; x < x1; x++) {
        covered[y * ref.width + x] = 1;
      }
    }
  }
  let sum = 0;
  let max = 0;
  let n = 0;
  for (let y = 0; y < ref.height; y++) {
    for (let x = 0; x < ref.width; x++) {
      if (covered[y * ref.width + x]) {
        continue;
      }
      const i = (y * ref.width + x) * 4;
      const d =
        (Math.abs(ref.data[i] - buf[i]) +
          Math.abs(ref.data[i + 1] - buf[i + 1]) +
          Math.abs(ref.data[i + 2] - buf[i + 2])) /
        3;
      sum += d;
      if (d > max) max = d;
      n++;
    }
  }
  return { mae: n ? Number((sum / n).toFixed(4)) : null, max: Number(max.toFixed(2)), pixels: n };
}

// MAE over the union of `boxes`.
function scoreRegion(ref, buf, boxes) {
  let sum = 0;
  let over = 0;
  let max = 0;
  let n = 0;
  for (const [x0, y0, x1, y1] of boxes) {
    for (let y = y0; y < y1; y++) {
      for (let x = x0; x < x1; x++) {
        const i = (y * ref.width + x) * 4;
        const d =
          (Math.abs(ref.data[i] - buf[i]) +
            Math.abs(ref.data[i + 1] - buf[i + 1]) +
            Math.abs(ref.data[i + 2] - buf[i + 2])) /
          3;
        sum += d;
        if (d > 32) over++;
        if (d > max) max = d;
        n++;
      }
    }
  }
  return {
    mae: n ? Number((sum / n).toFixed(4)) : null,
    pct_over_tol: n ? Number(((over / n) * 100).toFixed(4)) : null,
    max: n ? Number(max.toFixed(2)) : null,
    pixels: n,
  };
}

main();
