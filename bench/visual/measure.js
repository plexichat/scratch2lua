// Measure the typography of the text regions that both renders show, frame by
// frame, and print the numbers the report quotes.
//
//   node measure.js <capture-dir> [--out DIR]
//
// <capture-dir> holds tw/frame_%04u.png and host/frame_%04u.png, as written by
// bench/turbowarp/capture.js and `scratchhost render`.
//
// The regions are the parts of each project that are text and nothing else:
// 2048's four digit tiles (the SVG <text> costumes) and Mast 3D's welcome
// lines plus the two persistent yellow labels (the project's pen-drawn bitmap
// font). Each region is measured on its own; the surrounding art never enters
// the numbers.
const fs = require("fs");
const path = require("path");
const tm = require("./textmetrics");

const GREEN = [0, 255, 118];
const YELLOW = [255, 233, 0];
const DIGIT_DARK = [119, 110, 101];
const DIGIT_LIGHT = [249, 248, 244];

const PROJECTS = {
  "2048": {
    frames: [25, 30, 35, 40],
    regions: [
      { name: "digit-2", x: 119, y: 58, w: 100, h: 98, fg: DIGIT_DARK },
      { name: "digit-0", x: 267, y: 58, w: 94, h: 99, fg: DIGIT_LIGHT },
      { name: "digit-4", x: 119, y: 202, w: 100, h: 101, fg: DIGIT_LIGHT },
      { name: "digit-8", x: 267, y: 202, w: 94, h: 101, fg: DIGIT_LIGHT },
    ],
  },
  mast3d: {
    frames: [0],
    regions: [
      { name: "welcome", x: 78, y: 40, w: 68, h: 16, fg: GREEN },
      { name: "situated", x: 78, y: 58, w: 156, h: 14, fg: GREEN },
      { name: "configure", x: 78, y: 76, w: 172, h: 16, fg: GREEN },
      { name: "close-x", x: 448, y: 10, w: 22, h: 12, fg: YELLOW },
      { name: "e-to-close", x: 8, y: 340, w: 67, h: 12, fg: YELLOW },
    ],
  },
};

function parseArgs(argv) {
  const args = { out: null, project: null };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--out") args.out = argv[++i];
    else if (argv[i] === "--project") args.project = argv[++i];
    else positional.push(argv[i]);
  }
  args.capture = positional[0];
  return args;
}

function framePath(dir, frame) {
  return path.join(dir, `frame_${String(frame).padStart(4, "0")}.png`);
}

function round(v, digits = 3) {
  const f = 10 ** digits;
  return Math.round(v * f) / f;
}

function summarise(entry) {
  const { ref, got, shift, alignedIou } = entry;
  const r = ref.stats;
  const g = got.stats;
  return {
    region: entry.region.name,
    refMass: round(r.mass, 1),
    gotMass: round(g.mass, 1),
    massRatio: round(g.mass / r.mass, 3),
    refArea: r.area,
    gotArea: g.area,
    areaRatio: round(g.area / r.area, 3),
    refBbox: r.bbox,
    gotBbox: g.bbox,
    bboxDelta: r.bbox && g.bbox
      ? { x: g.bbox.x - r.bbox.x, y: g.bbox.y - r.bbox.y, w: g.bbox.w - r.bbox.w, h: g.bbox.h - r.bbox.h }
      : null,
    refCentroid: r.centroid && { x: round(r.centroid.x, 2), y: round(r.centroid.y, 2) },
    gotCentroid: g.centroid && { x: round(g.centroid.x, 2), y: round(g.centroid.y, 2) },
    refPartialShare: round(r.partialShare, 3),
    gotPartialShare: round(g.partialShare, 3),
    refRunH: round(ref.runs.horizontalMean, 2),
    gotRunH: round(got.runs.horizontalMean, 2),
    refRunV: round(ref.runs.verticalMean, 2),
    gotRunV: round(got.runs.verticalMean, 2),
    refGlyphs: ref.glyphs.length,
    gotGlyphs: got.glyphs.length,
    shift,
    alignedIou: round(alignedIou, 3),
  };
}

function glyphAdvances(glyphs) {
  const out = [];
  for (let i = 1; i < glyphs.length; i++) out.push(round(glyphs[i].centroidX - glyphs[i - 1].centroidX, 2));
  return out;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.capture) {
    console.error("usage: node measure.js <capture-dir> [--out DIR]");
    process.exit(2);
  }
  const outDir = args.out || path.join(args.capture, "analysis");
  fs.mkdirSync(outDir, { recursive: true });
  const results = {};
  for (const [project, spec] of Object.entries(PROJECTS)) {
    if (args.project && args.project !== project) continue;
    const twDir = path.join(args.capture, "tw");
    const hostDir = path.join(args.capture, "host");
    if (!fs.existsSync(path.join(twDir, "frame_0000.png"))) {
      console.error(`skip ${project}: no tw frames in ${twDir}`);
      continue;
    }
    results[project] = [];
    for (const frame of spec.frames) {
      if (!fs.existsSync(framePath(twDir, frame)) || !fs.existsSync(framePath(hostDir, frame))) {
        console.error(`skip ${project} frame ${frame}: missing capture`);
        continue;
      }
      const tw = tm.readPng(framePath(twDir, frame));
      const host = tm.readPng(framePath(hostDir, frame));
      for (const region of spec.regions) {
        const entry = tm.compareRegion(tw, host, region, { fg: region.fg, maxShift: 6 });
        const row = { frame, ...summarise(entry) };
        row.refAdvances = glyphAdvances(entry.ref.glyphs);
        row.gotAdvances = glyphAdvances(entry.got.glyphs);
        results[project].push(row);
        const tag = `${project}-f${String(frame).padStart(4, "0")}-${region.name}`;
        tm.writePng(path.join(outDir, `${tag}-tw.png`), tm.coveragePng(tm.coverage(tw, region, { fg: region.fg })));
        tm.writePng(path.join(outDir, `${tag}-host.png`), tm.coveragePng(tm.coverage(host, region, { fg: region.fg })));
      }
    }
  }
  fs.writeFileSync(path.join(outDir, "metrics.json"), JSON.stringify(results, null, 2));
  for (const [project, rows] of Object.entries(results)) {
    console.log(`\n== ${project}`);
    for (const row of rows) {
      console.log(
        `f${row.frame} ${row.region.padEnd(12)} mass ${String(row.refMass).padStart(7)} -> ${String(row.gotMass).padStart(7)} (${row.massRatio}x)` +
          `  area ${String(row.refArea).padStart(5)} -> ${String(row.gotArea).padStart(5)} (${row.areaRatio}x)` +
          `  bbox d ${JSON.stringify(row.bboxDelta)}  shift ${row.shift.dx},${row.shift.dy}  IoU ${row.alignedIou}` +
          `  partial ${row.refPartialShare}->${row.gotPartialShare}  runs H ${row.refRunH}->${row.gotRunH} V ${row.refRunV}->${row.gotRunV}` +
          `  glyphs ${row.refGlyphs}->${row.gotGlyphs}`
      );
    }
  }
  console.log(`\nwrote ${path.join(outDir, "metrics.json")}`);
}

main();
