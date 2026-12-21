// Generate a controlled .sb3 and a one-line-per-frame trace for the typography
// sweep: the same text at a range of font sizes, in every font family Scratch
// ships, plus a scale() transform case and multi-character advance cases.
//
//   node sweep.js <out-dir>
//
// Writes <out-dir>/sweep.sb3, <out-dir>/trace.jsonl and <out-dir>/regions.json.
// The trace is hand-written rather than recorded: the project has no scripts,
// so every frame is just the sprite layout, and both renderers can be driven
// from the same state without a simulation.
//
// The SVGs put the text position in transform="translate(...)" because that is
// the form the host's SVG text scanner reads; the x/y attributes are ignored by
// the host and would silently move the text in TurboWarp only.
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const JSZip = require("jszip");

const STAGE_W = 480;
const STAGE_H = 360;

const SANS = "Sans Serif";
const FAMILIES = ["Sans Serif", "Serif", "Handwriting", "Marker", "Curly", "Pixel", "Scratch"];

function md5(buffer) {
  return crypto.createHash("md5").update(buffer).digest("hex");
}

// One text run in an SVG sized to hold it. `scale` is applied to the text
// transform, not to the font size, so the host's transform bug shows up.
// `background` paints an opaque rect first: the host's GDI text pass forces
// alpha to 255 over the text extent, so text on a transparent costume becomes
// an opaque box there; an opaque background keeps the sweep measurable and
// leaves the transparent case as its own test.
function textSvg({ text, family, size, scale = 1, fill = "#000000", background = "#ffffff" }) {
  const width = Math.ceil(text.length * size * 0.75 + 8);
  const height = Math.ceil(size * 1.6 + 4);
  const baseline = Math.round(size * 1.15);
  const transform = scale === 1
    ? `translate(4,${baseline})`
    : `translate(4,${baseline}) scale(${scale},${scale})`;
  const rect = background ? `<rect width="${width}" height="${height}" fill="${background}"/>` : "";
  return {
    width,
    height,
    svg:
      `<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="${width}" height="${height}" ` +
      `viewBox="0 0 ${width} ${height}">` + rect +
      `<text transform="${transform}" font-family="${family}" font-size="${size}" ` +
      `fill="${fill}" xml:space="preserve">${text}</text></svg>`,
  };
}

function stageSvg() {
  return `<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="${STAGE_W}" height="${STAGE_H}" ` +
    `viewBox="0 0 ${STAGE_W} ${STAGE_H}"><rect width="${STAGE_W}" height="${STAGE_H}" fill="#ffffff"/></svg>`;
}

// A real project SVG, used as-is. Its width/height attributes give the costume
// size; the text inside keeps whatever transform the project authored.
function rawSvg(file) {
  const svg = fs.readFileSync(file, "utf8");
  const width = Number((svg.match(/\bwidth="([\d.]+)"/) || [])[1] || 100);
  const height = Number((svg.match(/\bheight="([\d.]+)"/) || [])[1] || 100);
  const textTag = (svg.match(/<text\b[^>]*>/) || [])[0] || "";
  const fill = (textTag.match(/\bfill="(#[0-9a-fA-F]{6})"/) || [])[1] || "#000000";
  return { width, height, svg, fill };
}

function build() {
  const assets = new Map(); // name -> Buffer
  const targets = [];
  const regions = [];
  const frames = [];

  const stageAsset = Buffer.from(stageSvg());
  const stageName = md5(stageAsset) + ".svg";
  assets.set(stageName, stageAsset);
  targets.push({
    isStage: true,
    name: "Stage",
    variables: {},
    lists: {},
    broadcasts: {},
    blocks: {},
    comments: {},
    currentCostume: 0,
    costumes: [
      {
        name: "backdrop1",
        dataFormat: "svg",
        assetId: stageName.slice(0, 32),
        md5ext: stageName,
        rotationCenterX: STAGE_W / 2,
        rotationCenterY: STAGE_H / 2,
      },
    ],
    sounds: [],
    volume: 100,
    layerOrder: 0,
    tempo: 60,
    videoTransparency: 50,
    videoState: "on",
    textToSpeechLanguage: null,
  });

  let layer = 1;
  const addSprite = (name, spec, x, y, frame) => {
    const raw = spec.rawSvgPath ? rawSvg(spec.rawSvgPath) : null;
    const { width, height, svg } = raw || textSvg(spec);
    const regionSpec = raw ? { ...spec, fill: raw.fill } : spec;
    const buffer = Buffer.from(svg);
    const assetName = md5(buffer) + ".svg";
    assets.set(assetName, buffer);
    targets.push({
      isStage: false,
      name,
      variables: {},
      lists: {},
      broadcasts: {},
      blocks: {},
      comments: {},
      currentCostume: 0,
      costumes: [
        {
          name: "text",
          dataFormat: "svg",
          assetId: assetName.slice(0, 32),
          md5ext: assetName,
          rotationCenterX: width / 2,
          rotationCenterY: height / 2,
        },
      ],
      sounds: [],
      volume: 100,
      layerOrder: layer++,
      visible: true,
      x,
      y,
      size: 100,
      direction: 90,
      draggable: false,
      rotationStyle: "all around",
    });
    regions.push({ name, frame, x, y, w: width, h: height, spec: regionSpec });
  };

  // Frame 0: Sans Serif at ten sizes, two columns.
  const sizes = [8, 10, 12, 14, 16, 20, 24, 32, 48, 64];
  sizes.forEach((size, i) => {
    const col = i % 2;
    const row = Math.floor(i / 2);
    addSprite(`size-${size}`, { text: "2048", family: SANS, size }, col ? 110 : -110, 140 - row * 70, 0);
  });

  // Frame 1: every family at 20 px, two columns.
  FAMILIES.forEach((family, i) => {
    const col = i % 2;
    const row = Math.floor(i / 2);
    addSprite(`family-${family.replace(/\s+/g, "-")}`, { text: "Scratch 2048", family, size: 20 },
      col ? 110 : -110, 140 - row * 70, 1);
  });

  // Frame 2: scale transform and advance cases.
  addSprite("scale-none", { text: "Scale", family: SANS, size: 40 }, -110, 100, 2);
  addSprite("scale-half", { text: "Scale", family: SANS, size: 40, scale: 0.5 }, 110, 100, 2);
  addSprite("advance-AV", { text: "AVATAR To", family: SANS, size: 20 }, -110, 0, 2);
  addSprite("advance-ii", { text: "iiiiiiii", family: SANS, size: 20 }, 110, 0, 2);
  addSprite("advance-WW", { text: "WWWWWWWW", family: SANS, size: 20 }, -110, -80, 2);
  addSprite("advance-mixed", { text: "Hamburgefonstiv", family: SANS, size: 20 }, 110, -80, 2);

  // Frame 3: text on a transparent costume, where the host's alpha restore
  // turns the text extent into an opaque box.
  addSprite("transparent-text", { text: "Transparent", family: SANS, size: 24, background: null },
    -110, 100, 3);
  addSprite("transparent-white", { text: "Transparent", family: SANS, size: 24, fill: "#ffffff", background: null },
    110, 100, 3);

  // Frame 4: the real project assets whose text carries a scale() transform.
  // 2048's menu buttons and Mast 3D's document labels are authored this way.
  const raw = process.env.SWEEP_RAW || "";
  const rawFiles = raw.split(";").filter(Boolean);
  const rawPositions = [[-150, 120], [100, 120], [-150, 0], [100, 0]];
  rawFiles.forEach((file, i) => {
    const [x, y] = rawPositions[i % rawPositions.length];
    addSprite(`raw-${path.basename(file, ".svg").slice(0, 8)}`, { rawSvgPath: file }, x, y, 4);
  });

  // The trace: one line per frame, every sprite listed with its visibility.
  const frameCount = rawFiles.length > 0 ? 5 : 4;
  for (let frame = 0; frame < frameCount; frame++) {
    const traceTargets = targets.map((target, index) => {
      const region = regions.find((r) => r.name === target.name);
      const visible = target.isStage ? true : region ? region.frame === frame : false;
      return {
        name: target.name,
        clone: false,
        x: target.isStage ? 0 : target.x,
        y: target.isStage ? 0 : target.y,
        direction: 90,
        size: 100,
        visible,
        costume: 1,
        volume: 100,
        effects: {},
        variables: {},
        lists: {},
        say: null,
        say_kind: "say",
        pen_down: false,
      };
    });
    frames.push({
      frame,
      targets: traceTargets,
      timer: frame / 30,
      answer: "",
      mouse: { x: 0, y: 0, down: false },
      clones: 0,
      pen: [],
      sounds: [],
      threads: [],
    });
  }

  return { assets, project: { targets, monitors: [], extensions: [], meta: { semver: "3.0.0", vm: "0.2.0", agent: "" } }, frames, regions };
}

async function main() {
  const out = process.argv[2];
  if (!out) {
    console.error("usage: node sweep.js <out-dir>");
    process.exit(2);
  }
  fs.mkdirSync(out, { recursive: true });
  const { assets, project, frames, regions } = build();
  const zip = new JSZip();
  zip.file("project.json", JSON.stringify(project));
  for (const [name, buffer] of assets) zip.file(name, buffer);
  const data = await zip.generateAsync({ type: "nodebuffer", compression: "DEFLATE" });
  fs.writeFileSync(path.join(out, "sweep.sb3"), data);
  fs.writeFileSync(path.join(out, "trace.jsonl"), frames.map((f) => JSON.stringify(f)).join("\n") + "\n");
  fs.writeFileSync(path.join(out, "regions.json"), JSON.stringify(regions, null, 2));
  console.log(`wrote ${path.join(out, "sweep.sb3")} (${project.targets.length} targets, ${assets.size} assets)`);
  console.log(`wrote ${path.join(out, "trace.jsonl")} (${frames.length} frames)`);
  console.log(`wrote ${path.join(out, "regions.json")} (${regions.length} regions)`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
