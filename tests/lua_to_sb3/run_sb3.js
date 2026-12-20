#!/usr/bin/env node
/*
 * Minimal deterministic scratch-vm runner used by tests/lua_to_sb3.
 *
 * Usage:
 *   node run_sb3.js project.sb3 --frames N [--seed S]
 *
 * The virtual clock advances 1 ms on every Date.now() query so the VM's
 * work-time budget and wait timers are deterministic, and one frame advances
 * by 1000/30 ms.  Math.random is replaced by a 32-bit LCG so random blocks are
 * reproducible.
 */
"use strict";

const fs = require("fs");
const VM = require("scratch-vm");

// scratch-vm logs missing-storage warnings through console; keep stdout JSON-only.
console.warn = () => {};
console.log = () => {};

let clock = 0;
const FRAME_MS = 1000 / 30;
Date.now = () => {
    clock += 1;
    return clock;
};

let rngState = 0;
Math.random = () => {
    rngState = (1664525 * rngState + 1013904223) % 4294967296;
    return rngState / 4294967296;
};

function parseArgs (argv) {
    const result = { file: null, frames: 30, seed: 1 };
    const rest = argv.slice(2);
    for (let i = 0; i < rest.length; i++) {
        const arg = rest[i];
        if (arg === "--frames") {
            result.frames = Number(rest[++i]);
        } else if (arg === "--seed") {
            result.seed = Number(rest[++i]);
        } else if (!result.file) {
            result.file = arg;
        } else {
            throw new Error(`unexpected argument: ${arg}`);
        }
    }
    if (!result.file) throw new Error("missing project file");
    if (!Number.isFinite(result.frames) || result.frames < 0) {
        throw new Error("--frames must be a non-negative number");
    }
    return result;
}

function snapshot (vm) {
    const targets = vm.runtime.targets.map(target => {
        const variables = {};
        const lists = {};
        for (const id of Object.keys(target.variables)) {
            const variable = target.variables[id];
            if (variable.type === "list") {
                lists[variable.name] = Array.isArray(variable.value)
                    ? variable.value.slice()
                    : [];
            } else if (variable.type !== "broadcast_msg") {
                variables[variable.name] = variable.value;
            }
        }
        return {
            name: target.getName(),
            isStage: target.isStage,
            isClone: !target.isOriginal,
            x: target.x,
            y: target.y,
            direction: target.direction,
            size: target.size,
            visible: target.visible,
            currentCostume: target.currentCostume,
            volume: target.volume,
            variables,
            lists,
        };
    });
    return {
        frames: null,
        clock,
        cloneCount: targets.filter(target => target.isClone).length,
        targets,
    };
}

async function main () {
    const args = parseArgs(process.argv);
    rngState = args.seed >>> 0;
    const vm = new VM();
    vm.runtime.currentStepTime = FRAME_MS;
    const data = fs.readFileSync(args.file);
    await vm.loadProject(data);
    vm.greenFlag();
    for (let frame = 0; frame < args.frames; frame++) {
        clock += FRAME_MS;
        vm.runtime._step();
    }
    const result = snapshot(vm);
    result.frames = args.frames;
    process.stdout.write(`${JSON.stringify(result)}\n`);
}

main().catch(error => {
    process.stderr.write(`${error && error.stack ? error.stack : error}\n`);
    process.exit(1);
});
