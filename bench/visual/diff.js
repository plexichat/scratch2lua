// Compare two directories of PNG frames and report where they differ.
//
//   node diff.js <ref-dir> <got-dir> [--frames 31] [--tol 32] [--heatmap DIR]
//                [--region x,y,w,h --region ...]
//
// Frames are frame_%04u.png in both directories. Reports per frame: MAE over
// R,G,B, the share of pixels over the tolerance, and the bounding box of the
// differing pixels. With --heatmap it writes a PNG per frame where the
// difference is amplified, so the eye can find the defect the number hides.
//
// This is the measurement tool for the visual-fidelity comparison; it does not
// touch the renderer.
const fs = require("fs");
const path = require("path");
const { PNG } = require("pngjs");

function parseArgs(argv) {
  const args = { frames: 0, tol: 32, heatmap: null, regions: [], prefix: "frame_" };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--frames") args.frames = Number(argv[++i]);
    else if (arg === "--tol") args.tol = Number(argv[++i]);
    else if (arg === "--heatmap") args.heatmap = argv[++i];
    else if (arg === "--prefix") args.prefix = argv[++i];
    else if (arg === "--region") {
      const [x, y, w, h] = argv[++i].split(",").map(Number);
      args.regions.push({ x, y, w, h });
    } else positional.push(arg);
  }
  args.ref = positional[0];
  args.got = positional[1];
  return args;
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

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.ref || !args.got) {
    console.error("usage: diff.js <ref-dir> <got-dir> [--frames N] [--tol T] [--heatmap DIR]");
    process.exit(2);
  }
  const pattern = new RegExp("^" + args.prefix + "\\d+\\.png$");
  const names = fs
    .readdirSync(args.ref)
    .filter((name) => pattern.test(name))
    .sort();
  const limit = args.frames > 0 ? Math.min(args.frames, names.length) : names.length;
  const rows = [];
  for (let i = 0; i < limit; i++) {
    const name = names[i];
    // The two sides may use different prefixes (ref_0000.png vs frame_0000.png).
    const gotName = args.prefix === "frame_" ? name : name.replace(args.prefix, "frame_");
    const gotFile = path.join(args.got, gotName);
    if (!fs.existsSync(gotFile)) continue;
    const result = compare(readPng(path.join(args.ref, name)), readPng(gotFile), args.tol);
    const row = {
      frame: Number(name.match(/\d+/)[0]),
      mae: Number(result.mae.toFixed(4)),
      over: Number((result.overShare * 100).toFixed(3)),
      bbox: result.bbox,
    };
    if (args.regions.length) {
      row.regions = args.regions.map((region) => {
        const stats = regionStats(result, region);
        return {
          region: `${region.x},${region.y},${region.w},${region.h}`,
          mean: Number(stats.mean.toFixed(3)),
          changed: Number((stats.changedShare * 100).toFixed(2)),
        };
      });
    }
    rows.push(row);
    if (args.heatmap) writeHeatmap(result, path.join(args.heatmap, name));
  }
  const meanMae = rows.reduce((sum, row) => sum + row.mae, 0) / (rows.length || 1);
  const worst = rows.reduce((a, b) => (b.mae > a.mae ? b : a), rows[0] || { mae: 0 });
  console.log(
    JSON.stringify(
      {
        frames: rows.length,
        mean_mae: Number(meanMae.toFixed(4)),
        worst_frame: worst.frame,
        worst_mae: worst.mae,
        rows,
      },
      null,
      1
    )
  );
}

main();
