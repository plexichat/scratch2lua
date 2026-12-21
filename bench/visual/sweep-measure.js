// Measure the controlled typography sweep: the same text at ten font sizes,
// in every Scratch font family, with a scale() transform, and on a transparent
// costume. Reads the regions.json written by sweep.js and compares the
// TurboWarp and host renders of the same trace frame.
//
//   node sweep-measure.js <sweep-dir> [--out DIR]
const fs = require("fs");
const path = require("path");
const tm = require("./textmetrics");

const STAGE_W = 480;
const STAGE_H = 360;

function parseArgs(argv) {
  const args = { out: null };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--out") args.out = argv[++i];
    else positional.push(argv[i]);
  }
  args.dir = positional[0];
  return args;
}

function round(v, digits = 3) {
  const f = 10 ** digits;
  return Math.round(v * f) / f;
}

function screenRect(region) {
  return {
    x: Math.round(STAGE_W / 2 + region.x - region.w / 2),
    y: Math.round(STAGE_H / 2 - region.y - region.h / 2),
    w: Math.round(region.w),
    h: Math.round(region.h),
  };
}

function parseFill(fill) {
  if (typeof fill !== "string" || !/^#[0-9a-fA-F]{6}$/.test(fill)) return [0, 0, 0];
  return [parseInt(fill.slice(1, 3), 16), parseInt(fill.slice(3, 5), 16), parseInt(fill.slice(5, 7), 16)];
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.dir) {
    console.error("usage: node sweep-measure.js <sweep-dir> [--out DIR]");
    process.exit(2);
  }
  const outDir = args.out || path.join(args.dir, "analysis");
  fs.mkdirSync(outDir, { recursive: true });
  const regions = JSON.parse(fs.readFileSync(path.join(args.dir, "regions.json"), "utf8"));
  const rows = [];
  for (const region of regions) {
    const twPath = path.join(args.dir, "tw", `frame_${String(region.frame).padStart(4, "0")}.png`);
    const hostPath = path.join(args.dir, "host", `frame_${String(region.frame).padStart(4, "0")}.png`);
    if (!fs.existsSync(twPath) || !fs.existsSync(hostPath)) continue;
    const tw = tm.readPng(twPath);
    const host = tm.readPng(hostPath);
    const rect = screenRect(region);
    const fg = parseFill(region.spec.fill);
    const entry = tm.compareRegion(tw, host, rect, { fg, maxShift: 4, border: 2 });
    const r = entry.ref.stats;
    const g = entry.got.stats;
    const row = {
      name: region.name,
      frame: region.frame,
      spec: region.spec,
      rect,
      refMass: round(r.mass, 1),
      gotMass: round(g.mass, 1),
      massRatio: r.mass > 0 ? round(g.mass / r.mass, 3) : null,
      refArea: r.area,
      gotArea: g.area,
      refBbox: r.bbox,
      gotBbox: g.bbox,
      bboxDelta: r.bbox && g.bbox
        ? { x: g.bbox.x - r.bbox.x, y: g.bbox.y - r.bbox.y, w: g.bbox.w - r.bbox.w, h: g.bbox.h - r.bbox.h }
        : null,
      refPartial: round(r.partialShare, 3),
      gotPartial: round(g.partialShare, 3),
      refRunH: round(entry.ref.runs.horizontalMean, 2),
      gotRunH: round(entry.got.runs.horizontalMean, 2),
      refRunV: round(entry.ref.runs.verticalMean, 2),
      gotRunV: round(entry.got.runs.verticalMean, 2),
      refGlyphs: entry.ref.glyphs.length,
      gotGlyphs: entry.got.glyphs.length,
      refAdvances: entry.ref.glyphs.slice(1).map((gl, i) => round(gl.centroidX - entry.ref.glyphs[i].centroidX, 2)),
      gotAdvances: entry.got.glyphs.slice(1).map((gl, i) => round(gl.centroidX - entry.got.glyphs[i].centroidX, 2)),
      shift: entry.shift,
      iou: round(entry.alignedIou, 3),
    };
    rows.push(row);
    const tag = `f${region.frame}-${region.name}`;
    tm.writePng(path.join(outDir, `${tag}-tw.png`), tm.coveragePng(tm.coverage(tw, rect, { fg })));
    tm.writePng(path.join(outDir, `${tag}-host.png`), tm.coveragePng(tm.coverage(host, rect, { fg })));
  }
  fs.writeFileSync(path.join(outDir, "sweep-metrics.json"), JSON.stringify(rows, null, 2));
  for (const row of rows) {
    console.log(
      `${row.name.padEnd(22)} mass ${String(row.refMass).padStart(8)} -> ${String(row.gotMass).padStart(8)} (${row.massRatio}x)` +
        `  area ${String(row.refArea).padStart(5)} -> ${String(row.gotArea).padStart(5)}` +
        `  bbox ${JSON.stringify(row.bboxDelta)}  shift ${row.shift.dx},${row.shift.dy}  IoU ${row.iou}` +
        `  partial ${row.refPartial}->${row.gotPartial}  runs H ${row.refRunH}->${row.gotRunH} V ${row.refRunV}->${row.gotRunV}` +
        `  glyphs ${row.refGlyphs}->${row.gotGlyphs}`
    );
  }
  console.log(`\nwrote ${path.join(outDir, "sweep-metrics.json")}`);
}

main();
