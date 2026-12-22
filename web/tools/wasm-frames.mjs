/*
 * Live wasm check: steps a decompiled project on the WebAssembly runtime and
 * prints the frame fields the browser host consumes, so the adapter can be
 * checked against what the engine really returns (and compared with the trace
 * harness's normalized shape).
 *
 *   node --experimental-wasm-jspi web/tools/wasm-frames.mjs --project DIR [--frames N]
 */

import path from 'node:path';

import { createEngine } from '../../wasm/index.js';
import { readProjectDir } from '../../wasm/node.mjs';
import { normalizeWasmFrame } from '../js/engine.js';

const args = process.argv.slice(2);
const opts = { project: null, frames: 3 };
for (let i = 0; i < args.length; i++) {
    if (args[i] === '--project') opts.project = args[++i];
    else if (args[i] === '--frames') opts.frames = Number(args[++i]);
}
if (!opts.project) {
    console.error('usage: node --experimental-wasm-jspi web/tools/wasm-frames.mjs --project DIR [--frames N]');
    process.exit(2);
}

const files = await readProjectDir(path.resolve(opts.project));
const engine = await createEngine({ files, fps: 30, seed: 0 });
let normalized = null;
for (let i = 0; i < opts.frames; i++) {
    const raw = await engine.stepAsync({ keysDown: '', click: 0, mouseDown: 0, mouseX: 0, mouseY: 0 });
    if (!raw) break;
    normalized = normalizeWasmFrame(raw);
    console.log(JSON.stringify({
        frame: normalized.frame,
        targets: normalized.targets.length,
        visible: normalized.targets.filter((t) => t.visible).length,
        pen: normalized.penOps.length,
        penKinds: Array.from(new Set(normalized.penOps.map((op) => op.op))),
        say: normalized.targets.map((t) => t.say).filter(Boolean),
        first: normalized.targets[1] ? {
            name: normalized.targets[1].name,
            x: normalized.targets[1].x,
            y: normalized.targets[1].y,
            costume: normalized.targets[1].costume,
            effectMask: normalized.targets[1].effectMask,
            ghost: normalized.targets[1].ghost,
        } : null,
    }));
}
engine.close();
