"use strict";

// Trace reader and the stage-space geometry the host renderer uses, so the
// measurements can predict where a sprite should land without guessing.

const fs = require("fs");
const readline = require("readline");

const STAGE_W = 480;
const STAGE_H = 360;

async function readFrames(file, maxFrame) {
  const frames = [];
  const rl = readline.createInterface({
    input: fs.createReadStream(file, { encoding: "utf8" }),
    crlfDelay: Infinity,
  });
  for await (const line of rl) {
    if (!line) continue;
    const frame = JSON.parse(line);
    frames.push(frame);
    if (maxFrame !== undefined && frame.frame >= maxFrame) {
      break;
    }
  }
  return frames;
}

// Where a target's costume lands on the canvas, in canvas pixels.
//
// Mirrors src/host/host_render.c draw_target: the sprite position is the
// costume's rotation centre, the costume is scaled by size/100, and the image
// is rotated about that centre.
function targetRect(target, costume, scale) {
  const sizeFactor = target.size / 100;
  const drawW = costume.w * sizeFactor * scale;
  const drawH = costume.h * sizeFactor * scale;
  const originX = (STAGE_W * 0.5 + target.x) * scale;
  const originY = (STAGE_H * 0.5 - target.y) * scale;
  let direction = target.direction;
  if (direction > 180) direction -= 360;
  if (direction < -180) direction += 360;
  let angle = 0;
  if (target.rotationStyle === 1) {
    angle = 0;
  } else if (target.rotationStyle === 2) {
    angle = 0;
  } else {
    angle = ((direction - 90) * Math.PI) / 180;
  }
  const deltaX = (costume.cx - costume.w * 0.5) * sizeFactor * scale;
  const deltaY = (costume.cy - costume.h * 0.5) * sizeFactor * scale;
  const rotDx = deltaX * Math.cos(angle) - deltaY * Math.sin(angle);
  const rotDy = deltaX * Math.sin(angle) + deltaY * Math.cos(angle);
  const centreX = originX - rotDx;
  const centreY = originY - rotDy;
  return {
    left: centreX - drawW * 0.5,
    top: centreY - drawH * 0.5,
    width: drawW,
    height: drawH,
    centreX,
    centreY,
    angle,
  };
}

// Stage coordinates to canvas pixels.
function stageToCanvas(x, y, scale) {
  return { x: (STAGE_W * 0.5 + x) * scale, y: (STAGE_H * 0.5 - y) * scale };
}

// Pair trace targets with project targets. Clones share their sprite's name, so
// the nth clone of a name maps to the nth trace entry with that name.
function matchTargets(frame, project) {
  const byName = new Map();
  for (const def of project.targets) {
    if (!byName.has(def.name)) byName.set(def.name, []);
    byName.get(def.name).push(def);
  }
  const seen = new Map();
  const out = [];
  for (const state of frame.targets) {
    const defs = byName.get(state.name);
    if (!defs) continue;
    const n = seen.get(state.name) || 0;
    seen.set(state.name, n + 1);
    out.push({ state, def: defs[Math.min(n, defs.length - 1)] });
  }
  return out;
}

module.exports = { readFrames, targetRect, stageToCanvas, matchTargets, STAGE_W, STAGE_H };
