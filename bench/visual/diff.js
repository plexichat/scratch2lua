// Compare two directories of PNG frames and report where they differ.
//
//   node diff.js <ref-dir> <got-dir> [--frames 31] [--tol 32] [--heatmap DIR]
//                [--prefix P] [--ref-prefix P] [--got-prefix P]
//                [--region name:x,y,w,h]... [--table] [--json FILE]
//                [--crop name:x,y,w,h --crop-frame N --crop-out DIR --crop-scale S]
//
// Frames are frame_%04u.png in both directories. Reports per frame: MAE over
// R,G,B, the share of pixels over the tolerance, and the bounding box of the
// differing pixels. With --heatmap it writes a PNG per frame where the
// difference is amplified, so the eye can find the defect the number hides.
//
// The per-frame numbers answer "how far apart are these two images". The
// per-region numbers answer "in what way", which is what a defect list needs:
// ink counts and ink centroids separate a stroke that is the wrong width from
// one that is drawn half a pixel off, and the mean signed channel difference
// separates a wrong colour from a wrong alpha. Ink is every pixel that is not
// the region's modal colour, so on a flat backdrop it is the stroke.
//
// This is the measurement tool for the visual-fidelity comparison; it does not
// touch the renderer.
const fs = require("fs");
const path = require("path");
const { PNG } = require("pngjs");

function parseArgs(argv) {
  const args = {
    frames: 0,
    tol: 32,
    heatmap: null,
    regions: [],
    prefix: "frame_",
    refPrefix: null,
    gotPrefix: null,
    table: false,
  };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--frames") args.frames = Number(argv[++i]);
    else if (arg === "--tol") args.tol = Number(argv[++i]);
    else if (arg === "--heatmap") args.heatmap = argv[++i];
    else if (arg === "--prefix") args.prefix = argv[++i];
    else if (arg === "--ref-prefix") args.refPrefix = argv[++i];
    else if (arg === "--got-prefix") args.gotPrefix = argv[++i];
    else if (arg === "--region") args.regions.push(parseRegion(argv[++i]));
    else if (arg === "--table") args.table = true;
    else if (arg === "--json") args.json = argv[++i];
    else if (arg === "--crop") args.crop = parseRegion(argv[++i]);
    else if (arg === "--crop-frame") args.cropFrame = Number(argv[++i]);
    else if (arg === "--crop-out") args.cropOut = argv[++i];
    else if (arg === "--crop-scale") args.cropScale = Number(argv[++i]);
    else positional.push(arg);
  }
  args.ref = positional[0];
  args.got = positional[1];
  args.refPrefix = args.refPrefix || args.prefix;
  args.gotPrefix = args.gotPrefix || args.prefix;
  return args;
}

function parseRegion(spec) {
  const colon = spec.indexOf(":");
  const name = colon >= 0 ? spec.slice(0, colon) : "region";
  const nums = (colon >= 0 ? spec.slice(colon + 1) : spec).split(",").map(Number);
  if (nums.length !== 4 || nums.some((n) => !Number.isFinite(n))) {
    console.error(`bad region spec: ${spec} (want name:x,y,w,h)`);
    process.exit(2);
  }
  return { name, x: nums[0], y: nums[1], w: nums[2], h: nums[3] };
}

function readPng(file) {
  return PNG.sync.read(fs.readFileSync(file));
}

function compare(ref, got, tol) {
  const width = Math.min(ref.width, got.width);
  const height = Math.min(ref.height, got.height);
  let sum = 0;
  let over = 0;
  let count = 0;
  let minX = width;
  let minY = height;
  let maxX = -1;
  let maxY = -1;
  const diff = new Uint8Array(width * height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * ref.width + x) * 4;
      const j = (y * got.width + x) * 4;
      const dr = Math.abs(ref.data[i] - got.data[j]);
      const dg = Math.abs(ref.data[i + 1] - got.data[j + 1]);
      const db = Math.abs(ref.data[i + 2] - got.data[j + 2]);
      const worst = Math.max(dr, dg, db);
      sum += dr + dg + db;
      count += 3;
      if (worst > tol) over++;
      diff[y * width + x] = worst;
      if (worst > tol) {
        if (x < minX) minX = x;
        if (y < minY) minY = y;
        if (x > maxX) maxX = x;
        if (y > maxY) maxY = y;
      }
    }
  }
  return {
    mae: sum / count,
    overShare: over / (width * height),
    bbox: maxX >= 0 ? [minX, minY, maxX, maxY] : null,
    diff,
    width,
    height,
  };
}

function regionStats(result, region) {
  let sum = 0;
  let over = 0;
  let count = 0;
  const x1 = Math.min(region.x + region.w, result.width);
  const y1 = Math.min(region.y + region.h, result.height);
  for (let y = region.y; y < y1; y++) {
    for (let x = region.x; x < x1; x++) {
      sum += result.diff[y * result.width + x];
      if (result.diff[y * result.width + x] > 0) over++;
      count++;
    }
  }
  return { mean: count ? sum / count : 0, changedShare: count ? over / count : 0 };
}

function modalColour(img) {
  const counts = new Map();
  let best = 0;
  let bestKey = 0;
  for (let i = 0; i < img.data.length; i += 4) {
    const key = (img.data[i] << 16) | (img.data[i + 1] << 8) | img.data[i + 2];
    const n = (counts.get(key) || 0) + 1;
    counts.set(key, n);
    if (n > best) {
      best = n;
      bestKey = key;
    }
  }
  return { key: bestKey, share: best / (img.width * img.height) };
}

// Ink is every pixel that is not the region's modal colour: for a pen stroke on
// a flat backdrop that is the stroke, and its centroid is the stroke's centre.
function inkStats(img, region, bgKey) {
  let count = 0;
  let sx = 0;
  let sy = 0;
  let sr = 0;
  let sg = 0;
  let sb = 0;
  const x0 = Math.max(0, region.x);
  const y0 = Math.max(0, region.y);
  const x1 = Math.min(img.width, region.x + region.w);
  const y1 = Math.min(img.height, region.y + region.h);
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const i = (y * img.width + x) * 4;
      const key = (img.data[i] << 16) | (img.data[i + 1] << 8) | img.data[i + 2];
      if (key === bgKey) continue;
      count++;
      sx += x + 0.5;
      sy += y + 0.5;
      sr += img.data[i];
      sg += img.data[i + 1];
      sb += img.data[i + 2];
    }
  }
  if (count === 0) return { count: 0, cx: null, cy: null, mean: null };
  return { count, cx: sx / count, cy: sy / count, mean: [sr / count, sg / count, sb / count] };
}

function regionDetail(ref, got, region, tol, bgKey) {
  const x0 = Math.max(0, region.x);
  const y0 = Math.max(0, region.y);
  const x1 = Math.min(ref.width, region.x + region.w);
  const y1 = Math.min(ref.height, region.y + region.h);
  let sum = 0;
  let over = 0;
  let n = 0;
  let sr = 0;
  let sg = 0;
  let sb = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const i = (y * ref.width + x) * 4;
      const dr = got.data[i] - ref.data[i];
      const dg = got.data[i + 1] - ref.data[i + 1];
      const db = got.data[i + 2] - ref.data[i + 2];
      sum += Math.abs(dr) + Math.abs(dg) + Math.abs(db);
      sr += dr;
      sg += dg;
      sb += db;
      if (Math.max(Math.abs(dr), Math.abs(dg), Math.abs(db)) > tol) over++;
      n++;
    }
  }
  const refInk = inkStats(ref, region, bgKey);
  const gotInk = inkStats(got, region, bgKey);
  return {
    mae: n ? sum / (n * 3) : 0,
    over: n ? over / n : 0,
    bias: n ? [sr / n, sg / n, sb / n] : [0, 0, 0],
    ink_ref: refInk.count,
    ink_got: gotInk.count,
    ink_ratio: refInk.count ? gotInk.count / refInk.count : null,
    centroid_delta:
      refInk.count && gotInk.count ? [gotInk.cx - refInk.cx, gotInk.cy - refInk.cy] : null,
  };
}

function writeHeatmap(result, file) {
  const png = new PNG({ width: result.width, height: result.height });
  for (let i = 0; i < result.width * result.height; i++) {
    const v = Math.min(255, result.diff[i] * 4);
    png.data[i * 4] = v;
    png.data[i * 4 + 1] = v > 128 ? 255 - v : 0;
    png.data[i * 4 + 2] = 0;
    png.data[i * 4 + 3] = 255;
  }
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, PNG.sync.write(png));
}

function crop(img, region, scale) {
  const out = new PNG({ width: region.w * scale, height: region.h * scale });
  for (let y = 0; y < region.h * scale; y++) {
    for (let x = 0; x < region.w * scale; x++) {
      const sx = region.x + Math.floor(x / scale);
      const sy = region.y + Math.floor(y / scale);
      const dst = (y * region.w * scale + x) * 4;
      out.data[dst + 3] = 255;
      if (sx < 0 || sy < 0 || sx >= img.width || sy >= img.height) continue;
      const src = (sy * img.width + sx) * 4;
      out.data[dst] = img.data[src];
      out.data[dst + 1] = img.data[src + 1];
      out.data[dst + 2] = img.data[src + 2];
    }
  }
  return out;
}

function writeCrops(args) {
  const index = args.cropFrame ?? 0;
  const outDir = args.cropOut || ".";
  const scale = args.cropScale || 1;
  fs.mkdirSync(outDir, { recursive: true });
  for (const [side, dir, prefix] of [
    ["ref", args.ref, args.refPrefix],
    ["got", args.got, args.gotPrefix],
  ]) {
    const file = path.join(dir, `${prefix}${String(index).padStart(4, "0")}.png`);
    if (!fs.existsSync(file)) {
      console.error(`${side}: no frame ${index} in ${dir}`);
      process.exit(2);
    }
    const out = path.join(outDir, `${args.crop.name}_${side}_${String(index).padStart(4, "0")}.png`);
    fs.writeFileSync(out, PNG.sync.write(crop(readPng(file), args.crop, scale)));
    console.log(`wrote ${out}`);
  }
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.ref || !args.got) {
    console.error(
      "usage: diff.js <ref-dir> <got-dir> [--frames N] [--tol T] [--heatmap DIR] " +
        "[--region name:x,y,w,h] [--table]"
    );
    process.exit(2);
  }
  if (args.crop) {
    writeCrops(args);
    return;
  }
  const pattern = new RegExp("^" + args.refPrefix + "\\d+\\.png$");
  const names = fs
    .readdirSync(args.ref)
    .filter((name) => pattern.test(name))
    .sort();
  const limit = args.frames > 0 ? Math.min(args.frames, names.length) : names.length;
  const rows = [];
  for (let i = 0; i < limit; i++) {
    const name = names[i];
    // The two sides may use different prefixes (ref_0000.png vs frame_0000.png).
    const gotName = args.gotPrefix + name.slice(args.refPrefix.length);
    const gotFile = path.join(args.got, gotName);
    if (!fs.existsSync(gotFile)) continue;
    const ref = readPng(path.join(args.ref, name));
    const got = readPng(gotFile);
    const result = compare(ref, got, args.tol);
    const row = {
      frame: Number(name.match(/\d+/)[0]),
      mae: Number(result.mae.toFixed(4)),
      over: Number((result.overShare * 100).toFixed(3)),
      bbox: result.bbox,
    };
    if (args.regions.length) {
      const bgKey = modalColour(ref).key;
      row.regions = args.regions.map((region) => {
        const stats = regionStats(result, region);
        const detail = regionDetail(ref, got, region, args.tol, bgKey);
        return {
          region: region.name,
          box: `${region.x},${region.y},${region.w},${region.h}`,
          mean: Number(stats.mean.toFixed(3)),
          changed: Number((stats.changedShare * 100).toFixed(2)),
          over: Number((detail.over * 100).toFixed(3)),
          ink: [detail.ink_ref, detail.ink_got],
          ink_ratio: detail.ink_ratio === null ? null : Number(detail.ink_ratio.toFixed(4)),
          centroid_delta: detail.centroid_delta
            ? detail.centroid_delta.map((v) => Number(v.toFixed(3)))
            : null,
          bias: detail.bias.map((v) => Number(v.toFixed(2))),
        };
      });
    }
    rows.push(row);
    if (args.heatmap) writeHeatmap(result, path.join(args.heatmap, name));
  }
  const meanMae = rows.reduce((sum, row) => sum + row.mae, 0) / (rows.length || 1);
  const worst = rows.reduce((a, b) => (b.mae > a.mae ? b : a), rows[0] || { mae: 0 });
  const summary = {
    frames: rows.length,
    mean_mae: Number(meanMae.toFixed(4)),
    worst_frame: worst.frame,
    worst_mae: worst.mae,
    rows,
  };
  if (args.json) fs.writeFileSync(args.json, JSON.stringify(summary, null, 1));
  if (!args.table) {
    console.log(JSON.stringify(summary, null, 1));
    return;
  }
  for (const row of rows) {
    const bbox = row.bbox ? `${row.bbox[0]},${row.bbox[1]} ${row.bbox[2] - row.bbox[0] + 1}x${row.bbox[3] - row.bbox[1] + 1}` : "none";
    console.log(
      `frame ${String(row.frame).padStart(3)}  mae ${row.mae.toFixed(3).padStart(7)}  ` +
        `over ${row.over.toFixed(2).padStart(6)}%  bbox ${bbox}`
    );
    for (const r of row.regions || []) {
      const delta = r.centroid_delta
        ? `d=(${r.centroid_delta[0].toFixed(2)},${r.centroid_delta[1].toFixed(2)})`
        : "d=n/a";
      console.log(
        `    ${r.region.padEnd(14)} mae ${r.mean.toFixed(2).padStart(6)}  ` +
          `over ${r.over.toFixed(2).padStart(5)}%  ` +
          `ink ${r.ink[0]}/${r.ink[1]} (${r.ink_ratio === null ? "-" : r.ink_ratio.toFixed(3)})  ` +
          `centroid ${delta}  bias ${r.bias.join(",")}`
      );
    }
  }
  console.log(
    `\n${summary.frames} frame(s): mean mae ${summary.mean_mae}, ` +
      `worst ${summary.worst_mae} at frame ${summary.worst_frame}`
  );
}

main();
