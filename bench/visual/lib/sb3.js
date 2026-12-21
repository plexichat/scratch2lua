"use strict";

// Minimal .sb3 reader: enough of the zip format to pull project.json and the
// costume assets out, so the measurements can use the same costume geometry the
// renderer does instead of hard-coded numbers.

const fs = require("fs");
const zlib = require("zlib");

const EOCD_SIG = 0x06054b50;
const CD_SIG = 0x02014b50;
const LOCAL_SIG = 0x04034b50;

function readZip(file) {
  const buf = fs.readFileSync(file);
  let eocd = -1;
  const stop = Math.max(0, buf.length - 65557);
  for (let i = buf.length - 22; i >= stop; i--) {
    if (buf.readUInt32LE(i) === EOCD_SIG) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) {
    throw new Error(`${file}: no end-of-central-directory record`);
  }
  const count = buf.readUInt16LE(eocd + 10);
  let offset = buf.readUInt32LE(eocd + 16);
  const entries = new Map();
  for (let i = 0; i < count; i++) {
    if (buf.readUInt32LE(offset) !== CD_SIG) {
      throw new Error(`${file}: bad central directory entry at ${offset}`);
    }
    const method = buf.readUInt16LE(offset + 10);
    const compSize = buf.readUInt32LE(offset + 20);
    const nameLen = buf.readUInt16LE(offset + 28);
    const extraLen = buf.readUInt16LE(offset + 30);
    const commentLen = buf.readUInt16LE(offset + 32);
    const localOffset = buf.readUInt32LE(offset + 42);
    const name = buf.toString("utf8", offset + 46, offset + 46 + nameLen);
    offset += 46 + nameLen + extraLen + commentLen;

    if (buf.readUInt32LE(localOffset) !== LOCAL_SIG) {
      throw new Error(`${file}: bad local header for ${name}`);
    }
    const localNameLen = buf.readUInt16LE(localOffset + 26);
    const localExtraLen = buf.readUInt16LE(localOffset + 28);
    const dataStart = localOffset + 30 + localNameLen + localExtraLen;
    const raw = buf.subarray(dataStart, dataStart + compSize);
    if (method === 0) {
      entries.set(name, raw);
    } else if (method === 8) {
      entries.set(name, zlib.inflateRawSync(raw));
    } else {
      throw new Error(`${file}: unsupported compression method ${method} for ${name}`);
    }
  }
  return entries;
}

function pngSize(buf) {
  if (buf.length < 24 || buf.readUInt32BE(0) !== 0x89504e47) {
    return null;
  }
  return { w: buf.readUInt32BE(16), h: buf.readUInt32BE(20) };
}

function svgSize(buf) {
  const head = buf.toString("utf8", 0, Math.min(buf.length, 4096));
  const tag = /<svg\b[^>]*>/i.exec(head);
  if (!tag) {
    return null;
  }
  const attr = (name) => {
    const m = new RegExp(`\\b${name}\\s*=\\s*"([^"]+)"`, "i").exec(tag[0]);
    return m ? Number(m[1]) : null;
  };
  const w = attr("width");
  const h = attr("height");
  if (Number.isFinite(w) && Number.isFinite(h)) {
    return { w, h };
  }
  const vb = attr("viewBox");
  if (vb) {
    const parts = String(vb).split(/[\s,]+/).map(Number);
    if (parts.length === 4) {
      return { w: parts[2], h: parts[3] };
    }
  }
  return null;
}

// Load a project and normalise every costume to the units the renderer uses:
// logical size in stage units and a rotation centre in the same units.
function loadProject(file) {
  const entries = readZip(file);
  const json = entries.get("project.json");
  if (!json) {
    throw new Error(`${file}: no project.json`);
  }
  const project = JSON.parse(json.toString("utf8"));
  const targets = project.targets.map((target) => {
    const costumes = target.costumes.map((costume) => {
      const asset = entries.get(costume.md5ext);
      const resolution = costume.bitmapResolution || 1;
      let size = null;
      if (asset) {
        size = costume.dataFormat === "svg" ? svgSize(asset) : pngSize(asset);
      }
      return {
        name: costume.name,
        md5ext: costume.md5ext,
        dataFormat: costume.dataFormat,
        resolution,
        w: size ? size.w / resolution : null,
        h: size ? size.h / resolution : null,
        sourceW: size ? size.w : null,
        sourceH: size ? size.h : null,
        cx: costume.rotationCenterX / resolution,
        cy: costume.rotationCenterY / resolution,
        asset,
      };
    });
    return {
      name: target.name,
      isStage: !!target.isStage,
      rotationStyle: target.rotationStyle || "all around",
      costumes,
    };
  });
  return { project, targets, entries };
}

module.exports = { readZip, loadProject, pngSize, svgSize };
