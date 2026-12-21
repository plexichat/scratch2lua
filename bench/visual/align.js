// Find which reference frame each captured frame actually corresponds to.
//
//   node align.js <ref-dir> <got-dir> [--frames N] [--prefix ref_]
//
// TurboWarp's simulation timing does not match scratch-vm's, so frame N on one
// side is often a different project state from frame N on the other. This
// reports, for every frame in <got-dir>, the frame in <ref-dir> with the
// smallest mean absolute difference. A constant offset means the two runs are
// the same simulation at a different phase; a scattered or large minimum means
// they genuinely diverge.
const fs = require("fs");
const path = require("path");
const { PNG } = require("pngjs");

function parseArgs(argv) {
  const args = { frames: 0, prefix: "frame_" };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--frames") args.frames = Number(argv[++i]);
    else if (arg === "--prefix") args.prefix = argv[++i];
    else positional.push(arg);
  }
  args.ref = positional[0];
  args.got = positional[1];
  return args;
}

function load(dir, prefix) {
  const pattern = new RegExp("^" + prefix + "\\d+\\.png$");
  return fs
    .readdirSync(dir)
    .filter((name) => pattern.test(name))
    .sort()
    .map((name) => ({ name, png: PNG.sync.read(fs.readFileSync(path.join(dir, name))) }));
}

function mae(a, b) {
  const width = Math.min(a.width, b.width);
  const height = Math.min(a.height, b.height);
  let sum = 0;
  let count = 0;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * a.width + x) * 4;
      const j = (y * b.width + x) * 4;
      sum +=
        Math.abs(a.data[i] - b.data[j]) +
        Math.abs(a.data[i + 1] - b.data[j + 1]) +
        Math.abs(a.data[i + 2] - b.data[j + 2]);
      count += 3;
    }
  }
  return sum / count;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.ref || !args.got) {
    console.error("usage: align.js <ref-dir> <got-dir> [--frames N] [--prefix ref_]");
    process.exit(2);
  }
  const refs = load(args.ref, args.prefix);
  const gots = load(args.got, "frame_");
  const limit = args.frames > 0 ? Math.min(args.frames, gots.length) : gots.length;
  const rows = [];
  for (let i = 0; i < limit; i++) {
    let best = { index: -1, mae: Infinity };
    for (let j = 0; j < refs.length; j++) {
      const value = mae(refs[j].png, gots[i].png);
      if (value < best.mae) best = { index: j, mae: value };
    }
    rows.push({
      frame: i,
      best_ref: best.index,
      offset: best.index - i,
      mae: Number(best.mae.toFixed(4)),
    });
  }
  const offsets = rows.map((row) => row.offset);
  const aligned = rows.filter((row) => row.mae < 1.0).length;
  console.log(
    JSON.stringify(
      {
        frames: rows.length,
        aligned_under_mae_1: aligned,
        offset_min: Math.min(...offsets),
        offset_max: Math.max(...offsets),
        rows,
      },
      null,
      1
    )
  );
}

main();
