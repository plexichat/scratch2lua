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

// Keep VM-internal uid() draws out of the Scratch random stream, matching
// tests/harness/run_sb3.js.  The shared stream is reset to the seed just
// before the green flag.
function installRandom (runtime, seed) {
    const shared = { state: 0, depth: 0 };
    let internalState = 0;
    const draw = value => (value * 1664525 + 1013904223) >>> 0;
    const reset = () => {
        const truncated = Math.trunc(seed);
        shared.state = ((truncated % 4294967296) + 4294967296) % 4294967296;
        internalState = (shared.state ^ 0x9e3779b9) >>> 0;
    };
    reset();
    Math.random = () => {
        if (shared.depth > 0) {
            shared.state = draw(shared.state);
            return shared.state / 4294967296;
        }
        internalState = draw(internalState);
        return internalState / 4294967296;
    };
    const randomOpcodes = [
        "operator_random",
        "motion_goto",
        "motion_glideto",
        "motion_pointtowards",
        "data_itemoflist",
        "data_deleteoflist",
        "data_insertatlist",
        "data_replaceitemoflist",
        "looks_switchbackdropto",
        "looks_switchbackdroptoandwait",
    ];
    for (const opcode of randomOpcodes) {
        const original = runtime._primitives[opcode];
        if (typeof original !== "function") continue;
        runtime._primitives[opcode] = function (...args) {
            shared.depth++;
            try {
                return original.apply(this, args);
            } finally {
                shared.depth--;
            }
        };
    }
    return reset;
}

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
            draggable: target.draggable,
            tempo: target.tempo,
            costumes: target.getCostumes().map(costume => ({
                name: costume.name,
                bitmapResolution: costume.bitmapResolution,
                rotationCenterX: costume.rotationCenterX,
                rotationCenterY: costume.rotationCenterY,
            })),
            variables,
            lists,
            comments: Object.values(target.comments || {}).map(comment => ({
                text: comment.text,
                blockId: comment.blockId || null,
            })),
            procedures: Object.values((target.blocks && target.blocks._blocks) || {})
                .filter(block => block.opcode === "procedures_prototype")
                .map(block => ({
                    proccode: block.mutation && block.mutation.proccode,
                    warp: !!(block.mutation && block.mutation.warp === "true"),
                }))
                .sort((a, b) => (a.proccode < b.proccode ? -1 : a.proccode > b.proccode ? 1 : 0)),
            opcodes: Object.values((target.blocks && target.blocks._blocks) || {})
                .map(block => block.opcode)
                .filter(Boolean)
                .sort(),
            stop_options: Object.values((target.blocks && target.blocks._blocks) || {})
                .filter(block => block.opcode === "control_stop")
                .map(block => block.fields && block.fields.STOP_OPTION && block.fields.STOP_OPTION.value)
                .filter(Boolean)
                .sort(),
            layer_directions: Object.values((target.blocks && target.blocks._blocks) || {})
                .filter(block => block.opcode === "looks_goforwardbackwardlayers")
                .map(block => block.fields && block.fields.FORWARD_BACKWARD && block.fields.FORWARD_BACKWARD.value)
                .filter(Boolean)
                .sort(),
            touching_objects: Object.values((target.blocks && target.blocks._blocks) || {})
                .filter(block => block.opcode === "event_touchingobjectmenu")
                .map(block => block.fields && block.fields.TOUCHINGOBJECTMENU && block.fields.TOUCHINGOBJECTMENU.value)
                .filter(Boolean)
                .sort(),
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
    const vm = new VM();
    vm.runtime.currentStepTime = FRAME_MS;
    const data = fs.readFileSync(args.file);
    await vm.loadProject(data);
    const resetRandom = installRandom(vm.runtime, args.seed);
    resetRandom();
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
