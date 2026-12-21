// Write a side-by-side crop of two frames: reference | host | amplified diff.
//
//   node crop.js --ref <tw.png> --got <host.png> --x 96 --y 36 --w 48 --h 48 \
//                --scale 8 --out crop.png [--gain 4]
//
// The third panel is |ref - got| multiplied by --gain and clamped, so a
// difference that is invisible at 1:1 becomes legible without changing where
// it is. The panels are separated by a two-pixel black gutter.

const fs = require("fs");
const { PNG } = require("pngjs");

function loadPng(file) {
  const png = PNG.sync.read(fs.readFileSync(file));
  return { width: png.width, height: png.height, data: png.data };
}

function parseArgs(argv) {
  const args = { scale: 8, gain: 4, x: 0, y: 0, w: 64, h: 64 };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--ref") args.ref = argv[++i];
    else if (a === "--got") args.got = argv[++i];
    else if (a === "--x") args.x = Number(argv[++i]);
    else if (a === "--y") args.y = Number(argv[++i]);
    else if (a === "--w") args.w = Number(argv[++i]);
    else if (a === "--h") args.h = Number(argv[++i]);
    else if (a === "--scale") args.scale = Number(argv[++i]);
    else if (a === "--gain") args.gain = Number(argv[++i]);
    else if (a === "--out") args.out = argv[++i];
  }
  return args;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.ref || !args.got || !args.out) {
    console.error("usage: node crop.js --ref PNG --got PNG --x X --y Y --w W --h H --scale S --out PNG");
    process.exit(2);
  }
  const ref = loadPng(args.ref);
  const got = loadPng(args.got);
  const s = args.scale;
  const gutter = 2;
  const panelW = args.w * s;
  const outW = panelW * 3 + gutter * 2;
  const outH = args.h * s;
  const out = new PNG({ width: outW, height: outH });

  for (let py = 0; py < outH; py++) {
    for (let px = 0; px < outW; px++) {
      const o = (py * outW + px) * 4;
      const panel = px < panelW ? 0 : px < panelW + gutter ? -1 : px < panelW * 2 + gutter ? 1 : px < panelW * 2 + gutter * 2 ? -1 : 2;
      if (panel < 0) {
        out.data[o] = 0;
        out.data[o + 1] = 0;
        out.data[o + 2] = 0;
        out.data[o + 3] = 255;
        continue;
      }
      const localX = panel === 0 ? px : panel === 1 ? px - panelW - gutter : px - panelW * 2 - gutter * 2;
      const sx = args.x + Math.floor(localX / s);
      const sy = args.y + Math.floor(py / s);
      const i = (sy * ref.width + sx) * 4;
      if (panel === 2) {
        const d = Math.min(
          255,
          Math.round(
            ((Math.abs(ref.data[i] - got.data[i]) +
              Math.abs(ref.data[i + 1] - got.data[i + 1]) +
              Math.abs(ref.data[i + 2] - got.data[i + 2])) /
              3) *
              args.gain
          )
        );
        out.data[o] = d;
        out.data[o + 1] = d;
        out.data[o + 2] = d;
      } else {
        const src = panel === 0 ? ref : got;
        out.data[o] = src.data[i];
        out.data[o + 1] = src.data[i + 1];
        out.data[o + 2] = src.data[i + 2];
      }
      out.data[o + 3] = 255;
    }
  }
  fs.writeFileSync(args.out, PNG.sync.write(out));
  console.log(`wrote ${args.out} (${outW}x${outH}, ref | host | diff x${args.gain})`);
}

main();
