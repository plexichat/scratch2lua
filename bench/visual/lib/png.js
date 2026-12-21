"use strict";

// PNG read/write for the visual parity measurements. pngjs is already a
// dependency of bench/turbowarp, so the analysis reuses that install rather
// than adding a second copy of the same decoder.

const fs = require("fs");
const path = require("path");

const { PNG } = require(path.join(__dirname, "..", "..", "turbowarp", "node_modules", "pngjs"));

function readPng(file) {
  const png = PNG.sync.read(fs.readFileSync(file));
  return { width: png.width, height: png.height, data: png.data };
}

function writePng(file, img) {
  const png = new PNG({ width: img.width, height: img.height });
  png.data.set(img.data);
  fs.writeFileSync(file, PNG.sync.write(png));
}

function pixel(img, x, y) {
  const o = (y * img.width + x) * 4;
  return [img.data[o], img.data[o + 1], img.data[o + 2], img.data[o + 3]];
}

module.exports = { readPng, writePng, pixel };
