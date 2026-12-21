"use strict";

// Builds probe.sb3: a project whose whole job is to draw known geometry, so the
// host and TurboWarp can be compared on shapes whose exact position, size and
// colour are known in advance.
//
//   node build.js [--out probe.sb3]
//
// What it draws:
//   * three solid 100x100 bitmaps at size 100, 50 and 200, for scale accuracy;
//   * pen strokes of size 1, 2 and 3 at whole-pixel and half-pixel positions,
//     for stroke width and centring.
//
// The project is deliberately static: one green-flag script draws everything on
// frame 0 and then stops, so both renderers are looking at the same scene on
// every frame regardless of how their simulations are timed.

const fs = require("fs");
const path = require("path");
const zlib = require("zlib");
const crypto = require("crypto");

const { PNG } = require(path.join(__dirname, "..", "..", "turbowarp", "node_modules", "pngjs"));

const STAGE_W = 480;
const STAGE_H = 360;

// ---------------------------------------------------------------------------
// Assets
// ---------------------------------------------------------------------------

function solidPng(width, height, rgba) {
  const png = new PNG({ width, height });
  for (let i = 0; i < width * height; i++) {
    png.data[i * 4] = rgba[0];
    png.data[i * 4 + 1] = rgba[1];
    png.data[i * 4 + 2] = rgba[2];
    png.data[i * 4 + 3] = rgba[3];
  }
  return PNG.sync.write(png);
}

const BACKDROP_SVG = `<svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="${STAGE_W}" height="${STAGE_H}" viewBox="0 0 ${STAGE_W} ${STAGE_H}"><rect x="0" y="0" width="${STAGE_W}" height="${STAGE_H}" fill="#ffffff"/></svg>`;

// ---------------------------------------------------------------------------
// Blocks
// ---------------------------------------------------------------------------

function num(value) {
  return [1, [4, String(value)]];
}

function colour(hex) {
  return [1, [9, hex]];
}

// Build a vertical chain of blocks and return the id of the first one.
function chain(blocks, prefix, steps) {
  let prev = null;
  let first = null;
  steps.forEach((step, i) => {
    const id = `${prefix}_${i}`;
    blocks[id] = {
      opcode: step.opcode,
      next: null,
      parent: prev,
      inputs: step.inputs || {},
      fields: step.fields || {},
      shadow: false,
      topLevel: false,
    };
    if (prev === null) first = id;
    else blocks[prev].next = id;
    prev = id;
  });
  return first;
}

function hat(blocks, id, next) {
  blocks[id] = {
    opcode: "event_whenflagclicked",
    next,
    parent: null,
    inputs: {},
    fields: {},
    shadow: false,
    topLevel: true,
    x: 0,
    y: 0,
  };
  if (next) blocks[next].parent = id;
}

// Pen strokes, in stage coordinates. Each entry is one straight stroke, spaced
// far enough apart that no two strokes share a pixel column or row.
const PEN_COLOUR = "#ff0000";
const STROKES = [
  // vertical: size 1, 2, 3 at whole-pixel, half-pixel and quarter-pixel x
  { x1: -220, y1: 160, x2: -220, y2: 80, size: 1 },
  { x1: -199.5, y1: 160, x2: -199.5, y2: 80, size: 1 },
  { x1: -179.75, y1: 160, x2: -179.75, y2: 80, size: 1 },
  { x1: -160, y1: 160, x2: -160, y2: 80, size: 2 },
  { x1: -139.5, y1: 160, x2: -139.5, y2: 80, size: 2 },
  { x1: -120, y1: 160, x2: -120, y2: 80, size: 3 },
  { x1: -99.5, y1: 160, x2: -99.5, y2: 80, size: 3 },
  // horizontal: size 1, 2, 3 at whole-pixel and half-pixel y
  { x1: -40, y1: 160, x2: 40, y2: 160, size: 1 },
  { x1: -40, y1: 139.5, x2: 40, y2: 139.5, size: 1 },
  { x1: -40, y1: 120, x2: 40, y2: 120, size: 2 },
  { x1: -40, y1: 99.5, x2: 40, y2: 99.5, size: 2 },
  { x1: -40, y1: 80, x2: 40, y2: 80, size: 3 },
  { x1: -40, y1: 59.5, x2: 40, y2: 59.5, size: 3 },
];

function penScript() {
  const blocks = {};
  const steps = [
    { opcode: "pen_clear" },
    { opcode: "pen_setPenColorToColor", inputs: { COLOR: colour(PEN_COLOUR) } },
  ];
  let currentSize = null;
  for (const s of STROKES) {
    if (s.size !== currentSize) {
      steps.push({ opcode: "pen_setPenSizeTo", inputs: { SIZE: num(s.size) } });
      currentSize = s.size;
    }
    steps.push({ opcode: "motion_gotoxy", inputs: { X: num(s.x1), Y: num(s.y1) } });
    steps.push({ opcode: "pen_penDown" });
    steps.push({ opcode: "motion_gotoxy", inputs: { X: num(s.x2), Y: num(s.y2) } });
    steps.push({ opcode: "pen_penUp" });
  }
  const first = chain(blocks, "pen", steps);
  hat(blocks, "pen_hat", first);
  return blocks;
}

// ---------------------------------------------------------------------------
// Project
// ---------------------------------------------------------------------------

function buildProject(assets) {
  const box = assets.box;
  const backdrop = assets.backdrop;

  const stage = {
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
        assetId: backdrop.md5,
        md5ext: `${backdrop.md5}.svg`,
        rotationCenterX: STAGE_W / 2,
        rotationCenterY: STAGE_H / 2,
      },
    ],
    sounds: [],
    volume: 100,
    layerOrder: 0,
    tempo: 60,
    videoTransparency: 50,
    videoState: "off",
    textToSpeechLanguage: null,
  };

  const boxCostume = {
    name: "box",
    dataFormat: "png",
    assetId: box.md5,
    md5ext: `${box.md5}.png`,
    bitmapResolution: 1,
    rotationCenterX: 50,
    rotationCenterY: 50,
  };

  const sprite = (name, x, y, size, visible, blocks, layerOrder) => ({
    isStage: false,
    name,
    variables: {},
    lists: {},
    broadcasts: {},
    blocks,
    comments: {},
    currentCostume: 0,
    costumes: [boxCostume],
    sounds: [],
    volume: 100,
    layerOrder,
    visible,
    x,
    y,
    size,
    direction: 90,
    draggable: false,
    rotationStyle: "all around",
  });

  return {
    targets: [
      stage,
      sprite("Box100", 0, -100, 100, true, {}, 1),
      sprite("Box50", 100, -100, 50, true, {}, 2),
      sprite("Box200", -150, -100, 200, true, {}, 3),
      sprite("Pen", 0, 0, 100, false, penScript(), 4),
    ],
    monitors: [],
    extensions: ["pen"],
    meta: { semver: "3.0.0", vm: "0.2.0", agent: "" },
  };
}

// ---------------------------------------------------------------------------
// Zip
// ---------------------------------------------------------------------------

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function writeZip(entries) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const [name, data] of entries) {
    const nameBuf = Buffer.from(name, "utf8");
    const crc = crc32(data);
    const comp = zlib.deflateRawSync(data, { level: 9 });
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0, 6);
    local.writeUInt16LE(8, 8);
    local.writeUInt16LE(0, 10);
    local.writeUInt16LE(0, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(comp.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    local.writeUInt16LE(0, 28);
    locals.push(local, nameBuf, comp);

    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0, 8);
    central.writeUInt16LE(8, 10);
    central.writeUInt16LE(0, 12);
    central.writeUInt16LE(0, 14);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(comp.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(nameBuf.length, 28);
    central.writeUInt16LE(0, 30);
    central.writeUInt16LE(0, 32);
    central.writeUInt16LE(0, 34);
    central.writeUInt16LE(0, 36);
    central.writeUInt32LE(0, 38);
    central.writeUInt32LE(offset, 42);
    centrals.push(central, nameBuf);

    offset += local.length + nameBuf.length + comp.length;
  }
  const centralBuf = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);
  return Buffer.concat([...locals, centralBuf, eocd]);
}

// ---------------------------------------------------------------------------

function main() {
  const argv = process.argv.slice(2);
  const outIndex = argv.indexOf("--out");
  const out = outIndex >= 0 ? argv[outIndex + 1] : path.join(__dirname, "probe.sb3");

  const boxData = solidPng(100, 100, [220, 40, 40, 255]);
  const backdropData = Buffer.from(BACKDROP_SVG, "utf8");
  const assets = {
    box: { md5: crypto.createHash("md5").update(boxData).digest("hex"), data: boxData },
    backdrop: { md5: crypto.createHash("md5").update(backdropData).digest("hex"), data: backdropData },
  };

  const project = buildProject(assets);
  const projectJson = Buffer.from(JSON.stringify(project), "utf8");

  const entries = [
    ["project.json", projectJson],
    [`${assets.box.md5}.png`, assets.box.data],
    [`${assets.backdrop.md5}.svg`, assets.backdrop.data],
  ];
  fs.writeFileSync(out, writeZip(entries));
  console.log(`wrote ${out} (${entries.length} entries, ${STROKES.length} pen strokes)`);
}

main();
