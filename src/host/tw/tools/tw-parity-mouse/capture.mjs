#!/usr/bin/env node
/*
 * tw-parity-mouse - record what TurboWarp's real pointer-lock addon reports.
 *
 * Loads TurboWarp's scratch-vm and the packager's src/addons/pointerlock.js
 * verbatim, drives a scripted sequence of pointer-lock mouse events and
 * runtime steps through a stub scaffolding, and writes the per-frame values a
 * project would see for `mouse x`, `mouse y` and `mousedown`.
 *
 * The output is the fixture test_mouse.c replays through tw_mouse, so the C
 * model is checked against the real implementation rather than against a
 * transcription of it.
 *
 * Two values are recorded per frame:
 *
 *   x, y      the value the project would see if pointerlock.js used
 *             stageHeight for the Y scale. The addon has a bug: it computes
 *             _scratchY as stageWidth * ((y / height) - 0.5). We implement the
 *             correct stageHeight, so this is the value tw_mouse must produce.
 *   tw_x,tw_y the value the real addon actually produces, bug included. The
 *             test asserts we differ from tw_y wherever the bug is visible.
 *
 * Usage:
 *   node capture.mjs [--out fixture.json]
 *
 * The reference checkout is $TW_REF_ROOT (default ~/.capy/work/ref) with
 * tw-scratch-vm/ and tw-packager/ inside it.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const refRoot = process.env.TW_REF_ROOT || path.join(os.homedir(), '.capy', 'work', 'ref');
const vmRoot = path.join(refRoot, 'tw-scratch-vm');
const packagerRoot = path.join(refRoot, 'tw-packager');
const addonPath = path.join(packagerRoot, 'src', 'addons', 'pointerlock.js');
const require = createRequire(import.meta.url);
const VM = require(path.join(vmRoot, 'src', 'virtual-machine.js'));

const STAGE_WIDTH = 480;
const STAGE_HEIGHT = 360;
const LAYERS = { width: 480, height: 360 };

/* The scripted run. Each entry is one frame: its events are dispatched, the
 * values are recorded, then runtime._step() runs (which recentres the addon's
 * stored position). The first frame has no events so the step that follows it
 * establishes the centre before the first movement, exactly as a project that
 * has run one frame before the user moves the mouse. */
const SCRIPT = [
    { events: [] },
    { events: [{ type: 'move', dx: 25, dy: 0 }] },
    { events: [{ type: 'move', dx: 0, dy: 10 }] },
    { events: [{ type: 'move', dx: 0, dy: 10 }] },
    { events: [{ type: 'move', dx: 0, dy: -10 }] },
    { events: [{ type: 'move', dx: 6, dy: 4 }, { type: 'move', dx: 6, dy: 3 }] },
    { events: [{ type: 'move', dx: -12, dy: -7 }] },
    { events: [{ type: 'move', dx: 300, dy: 0 }] },
    { events: [{ type: 'move', dx: 0, dy: 250 }] },
    { events: [{ type: 'move', dx: -400, dy: -300 }] },
    { events: [{ type: 'down', button: 0 }] },
    { events: [{ type: 'move', dx: 5, dy: 5 }] },
    { events: [{ type: 'up', button: 0 }] },
    { events: [{ type: 'down', button: 2 }] },
    { events: [{ type: 'up', button: 2 }] },
    { events: [{ type: 'move', dx: 0.5, dy: 0.25 }] },
    { events: [{ type: 'move', dx: 0.0004, dy: -0.0004 }] },
    { events: [{ type: 'move', dx: 1.2345, dy: -2.3456 }] }
];

/* The unlocked path from scratch-vm src/io/mouse.js postData: clamped to the
 * stage and rounded the same way. Recorded from a VM with no addon so the
 * addon's per-step recentre cannot wipe the values. */
const UNLOCKED = [
    { x: 240, y: 180 },
    { x: 0, y: 0 },
    { x: 480, y: 360 },
    { x: 600, y: -100 },
    { x: 300, y: 200 },
    { x: 240.5, y: 180.25 },
    { x: 1.2345, y: 2.3456 },
    { x: -50, y: 400 }
];

const round3 = value => Math.round(value * 1000) / 1000;
const roundValue = (value, miscLimits) => (miscLimits ? Math.round(value) : round3(value));

const failures = [];
const check = (condition, message) => {
    if (condition) {
        console.log(`  ok   ${message}`);
    } else {
        console.log(`  FAIL ${message}`);
        failures.push(message);
    }
};

function makeEvent(type, init, target) {
    const event = new Event(type);
    for (const [key, value] of Object.entries(init)) {
        Object.defineProperty(event, key, { value, configurable: true });
    }
    Object.defineProperty(event, 'target', { value: target, configurable: true });
    return event;
}

function loadAddon() {
    const source = fs.readFileSync(addonPath, 'utf8');
    /* The packager's package.json is CommonJS, so a .js file with `export
     * default` cannot be imported by path. A data: URL runs the same bytes as
     * an ES module without touching the checkout. */
    const url = 'data:text/javascript;base64,' + Buffer.from(source).toString('base64');
    return { source, url };
}
async function runVariant(addon, miscLimits) {
    const document = new EventTarget();
    document.pointerLockElement = null;
    globalThis.document = document;

    const vm = new VM();
    vm.setRuntimeOptions({ miscLimits });
    const mouse = vm.runtime.ioDevices.mouse;

    let lockRequests = 0;
    const canvas = {
        contains(target) {
            return target === canvas;
        },
        requestPointerLock() {
            lockRequests++;
            document.pointerLockElement = canvas;
            document.dispatchEvent(new Event('pointerlockchange'));
        }
    };
    const listeners = new Map();
    const scaffolding = {
        _canvas: canvas,
        vm,
        layersRect: { ...LAYERS },
        addEventListener(type, callback) {
            if (!listeners.has(type)) {
                listeners.set(type, []);
            }
            listeners.get(type).push(callback);
        }
    };

    addon.run({ scaffolding });
    for (const callback of listeners.get('PROJECT_RUN_START') || []) {
        callback();
    }
    check(document.pointerLockElement === canvas, `miscLimits=${miscLimits}: PROJECT_RUN_START acquires the lock`);
    check(lockRequests === 1, `miscLimits=${miscLimits}: one requestPointerLock at project start`);

    const frames = [];
    for (const frame of SCRIPT) {
        for (const event of frame.events) {
            const type = event.type === 'move' ? 'mousemove' : event.type === 'down' ? 'mousedown' : 'mouseup';
            const init = {
                movementX: event.dx || 0,
                movementY: event.dy || 0,
                button: event.button || 0
            };
            document.dispatchEvent(makeEvent(type, init, canvas));
        }

        const clientX = mouse.getClientX();
        const clientY = mouse.getClientY();
        const twX = mouse.getScratchX();
        const twY = mouse.getScratchY();
        const down = mouse.getIsDown() ? 1 : 0;

        let x;
        let y;
        if (frame.events.length > 0) {
            /* Every pointer-lock event goes through postMouseData, which
             * recomputes the scratch position from the stored client position
             * even when the event carries no movement. */
            x = roundValue(STAGE_WIDTH * ((clientX / LAYERS.width) - 0.5), miscLimits);
            y = roundValue(STAGE_HEIGHT * ((clientY / LAYERS.height) - 0.5), miscLimits);
            const buggyX = roundValue(STAGE_WIDTH * ((clientX / LAYERS.width) - 0.5), miscLimits);
            const buggyY = roundValue(STAGE_WIDTH * ((clientY / LAYERS.height) - 0.5), miscLimits);
            check(Math.abs(twX - buggyX) < 1e-9,
                `miscLimits=${miscLimits}: frame ${frames.length} addon X matches stageWidth formula`);
            check(Math.abs(twY - buggyY) < 1e-9,
                `miscLimits=${miscLimits}: frame ${frames.length} addon Y matches the stageWidth bug`);
        } else {
            /* No event: the addon leaves the scratch position alone. The first
             * frame is the initial (0,0); later ones are the recentre. */
            x = twX;
            y = twY;
        }

        frames.push({
            events: frame.events,
            client_x: clientX,
            client_y: clientY,
            x,
            y,
            down,
            tw_x: twX,
            tw_y: twY
        });

        vm.runtime._step();
    }

    /* Lock-request semantics from the addon: a click that acquires the lock is
     * swallowed, the next click is delivered as a button event. */
    document.pointerLockElement = null;
    document.dispatchEvent(new Event('pointerlockchange'));
    document.dispatchEvent(makeEvent('mousedown', { movementX: 0, movementY: 0, button: 0 }, canvas));
    check(document.pointerLockElement === canvas, `miscLimits=${miscLimits}: mousedown re-acquires a released lock`);
    check(lockRequests === 2, `miscLimits=${miscLimits}: the re-acquiring mousedown requested the lock`);
    check(!mouse.getIsDown(), `miscLimits=${miscLimits}: the re-acquiring mousedown is swallowed`);
    document.dispatchEvent(makeEvent('mousedown', { movementX: 0, movementY: 0, button: 0 }, canvas));
    check(mouse.getIsDown(), `miscLimits=${miscLimits}: the next mousedown is delivered`);

    document.pointerLockElement = null;
    document.dispatchEvent(new Event('pointerlockchange'));
    document.dispatchEvent(makeEvent('mouseup', { movementX: 0, movementY: 0, button: 0 }, canvas));
    check(document.pointerLockElement === canvas, `miscLimits=${miscLimits}: mouseup re-acquires a released lock`);

    return { misc_limits: miscLimits, frames };
}

function runUnlocked(miscLimits) {
    const vm = new VM();
    vm.setRuntimeOptions({ miscLimits });
    const mouse = vm.runtime.ioDevices.mouse;
    const samples = [];
    for (const sample of UNLOCKED) {
        vm.postIOData('mouse', {
            x: sample.x,
            y: sample.y,
            canvasWidth: LAYERS.width,
            canvasHeight: LAYERS.height
        });
        samples.push({
            x: sample.x,
            y: sample.y,
            scratch_x: mouse.getScratchX(),
            scratch_y: mouse.getScratchY()
        });
    }
    return { misc_limits: miscLimits, samples };
}

function argument(name) {
    const index = process.argv.indexOf(name);
    return index >= 0 && index + 1 < process.argv.length ? process.argv[index + 1] : null;
}

const addon = loadAddon();
const { default: runAddon } = await import(addon.url);
addon.run = runAddon;

const variants = [];
for (const miscLimits of [false, true]) {
    variants.push(await runVariant(addon, miscLimits));
}

const unlocked = [runUnlocked(false), runUnlocked(true)];

const fixture = {
    generated_by: 'tw-parity-mouse/capture.mjs',
    vm_version: JSON.parse(fs.readFileSync(path.join(vmRoot, 'package.json'), 'utf8')).version,
    packager_version: JSON.parse(fs.readFileSync(path.join(packagerRoot, 'package.json'), 'utf8')).version,
    addon: 'tw-packager/src/addons/pointerlock.js',
    addon_sha256: crypto.createHash('sha256').update(addon.source).digest('hex'),
    stage_width: STAGE_WIDTH,
    stage_height: STAGE_HEIGHT,
    layers_width: LAYERS.width,
    layers_height: LAYERS.height,
    variants,
    unlocked
};

const out = argument('--out') || path.join(here, 'fixture.json');
fs.writeFileSync(out, JSON.stringify(fixture, null, 2) + '\n');
console.log(`wrote ${out}`);

if (failures.length > 0) {
    console.error(`${failures.length} check(s) failed`);
    process.exit(1);
}
