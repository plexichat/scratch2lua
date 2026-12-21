#!/usr/bin/env node
/*
 * tw-parity-extras - record what TurboWarp's real runtime extras do.
 *
 * Loads the real implementations and drives them over a grid of inputs:
 *
 *   fencing        scratch-render src/RenderWebGL.js getFencedPositionOfDrawable
 *                  called on a stub renderer, so the real arithmetic runs
 *   interpolation  TurboWarp/scratch-vm src/engine/tw-interpolate.js with a
 *                  stub renderer that records every updateDrawable* call
 *   constants      the pen size range and sound effect ranges, read out of the
 *                  real source files so a test fails if upstream changes them
 *
 * The output is the fixture test_limits.c and test_interpolate.c replay.
 *
 * Usage:
 *   node run.js [--out fixtures.json]
 *
 * The reference checkout is $TW_REF_ROOT (default ~/.capy/work/ref) with
 * tw-scratch-vm/ inside it and scratch-render in node_modules/.
 */

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const refRoot = process.env.TW_REF_ROOT || path.join(os.homedir(), '.capy', 'work', 'ref');
const vmRoot = path.join(refRoot, 'tw-scratch-vm');
const renderRoot = path.join(refRoot, 'node_modules', 'scratch-render');
const require = createRequire(import.meta.url);

const outIndex = process.argv.indexOf('--out');
const outPath = outIndex >= 0 ? process.argv[outIndex + 1] : path.join(here, 'fixtures.json');

const RenderWebGLSource = fs.readFileSync(path.join(renderRoot, 'src', 'RenderWebGL.js'), 'utf8');
const interpolate = require(path.join(vmRoot, 'src', 'engine', 'tw-interpolate.js'));

/* RenderWebGL pulls in browser-only modules, so the method is lifted out of the
 * real source text and evaluated on its own. The body is the reference
 * implementation byte for byte; only its surroundings are stubbed. */
const extractMethod = (source, name) => {
    const start = source.indexOf(`${name} (drawableID, position) {`);
    if (start < 0) {
        throw new Error(`cannot find ${name} in RenderWebGL.js`);
    }
    const open = source.indexOf('{', start);
    let depth = 0;
    for (let i = open; i < source.length; i++) {
        if (source[i] === '{') depth++;
        else if (source[i] === '}') {
            depth--;
            if (depth === 0) {
                return source.slice(open + 1, i);
            }
        }
    }
    throw new Error(`unbalanced braces in ${name}`);
};

const fenceWidthMatch = RenderWebGLSource.match(/const FENCE_WIDTH = ([\d.]+);/);
const FENCE_WIDTH = fenceWidthMatch ? Number(fenceWidthMatch[1]) : 15;
const fenceBody = extractMethod(RenderWebGLSource, 'getFencedPositionOfDrawable');
const getFencedPositionOfDrawable = new Function('drawableID', 'position', `
    const FENCE_WIDTH = ${FENCE_WIDTH};
    const __fenceBounds = {};
    ${fenceBody}
`);

const STAGE_WIDTH = 480;
const STAGE_HEIGHT = 360;

/* ------------------------------------------------------------------------- */
/* Fencing                                                                   */
/* ------------------------------------------------------------------------- */

const fenceCases = [];
const sizes = [
    { width: 20, height: 20 },
    { width: 60, height: 40 },
    { width: 200, height: 100 },
    { width: 480, height: 360 },
    { width: 8, height: 300 },
];
const positions = [
    { current: [0, 0], requested: [0, 0] },
    { current: [0, 0], requested: [300, 0] },
    { current: [0, 0], requested: [-300, 0] },
    { current: [0, 0], requested: [0, 200] },
    { current: [0, 0], requested: [0, -200] },
    { current: [100, 50], requested: [400, 300] },
    { current: [100, 50], requested: [-400, -300] },
    { current: [230, 170], requested: [231, 171] },
    { current: [0, 0], requested: [1000, 1000] },
    { current: [0, 0], requested: [-1000, -1000] },
];

for (const size of sizes) {
    for (const position of positions) {
        const [cx, cy] = position.current;
        const [rx, ry] = position.requested;
        const aabb = {
            left: cx - size.width / 2,
            top: cy + size.height / 2,
            right: cx + size.width / 2,
            bottom: cy - size.height / 2,
            width: size.width,
            height: size.height,
        };
        const stub = {
            _xRight: STAGE_WIDTH / 2,
            _yTop: STAGE_HEIGHT / 2,
            _allDrawables: {
                0: {
                    _position: [cx, cy],
                    _skin: { getFenceBounds: () => aabb },
                },
            },
        };
        const fenced = getFencedPositionOfDrawable.call(stub, 0, [rx, ry]);
        fenceCases.push({
            stage_width: STAGE_WIDTH,
            stage_height: STAGE_HEIGHT,
            width: size.width,
            height: size.height,
            current_x: cx,
            current_y: cy,
            requested_x: rx,
            requested_y: ry,
            expected_x: fenced[0],
            expected_y: fenced[1],
        });
    }
}

/* ------------------------------------------------------------------------- */
/* Interpolation                                                             */
/* ------------------------------------------------------------------------- */

const makeTarget = (state) => ({
    isStage: false,
    visible: true,
    x: state.x,
    y: state.y,
    direction: state.direction,
    size: state.size,
    currentCostume: state.costume,
    effects: { ghost: state.ghost },
    drawableID: 0,
    interpolationData: null,
    _getRenderedDirectionAndScale () {
        const factor = this.size / 100;
        return { direction: this.direction, scale: [factor, factor] };
    },
});

const interpolationCases = [];
const states = [
    { x: 0, y: 0, direction: 90, size: 100, costume: 0, ghost: 0 },
    { x: 10, y: 0, direction: 90, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 10, direction: 90, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 0, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 90, size: 150, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 90, size: 100, costume: 0, ghost: 20 },
    { x: 0, y: 0, direction: 90, size: 100, costume: 1, ghost: 0 },
    { x: 0, y: 0, direction: 45, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 180, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 90, size: 100, costume: 0, ghost: 0 },
    { x: 500, y: 0, direction: 90, size: 100, costume: 0, ghost: 0 },
    { x: 0, y: 0, direction: 90, size: 100, costume: 0, ghost: 30 },
];
const times = [0, 0.25, 0.5, 1];

for (const endState of states) {
    for (const time of times) {
        const target = makeTarget(endState);
        const startState = { x: 0, y: 0, direction: 90, size: 100, costume: 0, ghost: 0 };
        target.interpolationData = {
            x: startState.x,
            y: startState.y,
            direction: startState.direction,
            scale: [startState.size / 100, startState.size / 100],
            costume: startState.costume,
            ghost: startState.ghost,
        };
        const calls = [];
        const runtime = {
            targets: [target],
            renderer: {
                _allDrawables: {
                    0: {
                        getAABB: () => ({ width: 40, height: 40 }),
                    },
                },
                updateDrawablePosition: (id, position) => calls.push({ op: 'position', x: position[0], y: position[1] }),
                updateDrawableEffect: (id, effect, value) => calls.push({ op: 'effect', effect, value }),
                updateDrawableDirectionScale: (id, direction, scale) => calls.push({ op: 'direction_scale', direction, scale_x: scale[0], scale_y: scale[1] }),
            },
        };
        interpolate.interpolate(runtime, time);
        const position = calls.find((call) => call.op === 'position');
        const effect = calls.find((call) => call.op === 'effect');
        const directionScale = calls.find((call) => call.op === 'direction_scale');
        interpolationCases.push({
            start: startState,
            end: endState,
            time,
            position_x: position ? position.x : null,
            position_y: position ? position.y : null,
            ghost: effect ? effect.value : null,
            direction: directionScale ? directionScale.direction : null,
            scale_x: directionScale ? directionScale.scale_x : null,
            scale_y: directionScale ? directionScale.scale_y : null,
        });
    }
}

/* ------------------------------------------------------------------------- */
/* Constants read out of the real sources                                    */
/* ------------------------------------------------------------------------- */

const penSource = fs.readFileSync(path.join(vmRoot, 'src', 'extensions', 'scratch3_pen', 'index.js'), 'utf8');
const soundSource = fs.readFileSync(path.join(vmRoot, 'src', 'blocks', 'scratch3_sound.js'), 'utf8');
const mouseSource = fs.readFileSync(path.join(vmRoot, 'src', 'io', 'mouse.js'), 'utf8');

const penRange = penSource.match(/PEN_SIZE_RANGE \(\) \{\s*return \{min: (-?[\d.]+), max: (-?[\d.]+)\}/);
const effectRange = soundSource.match(/EFFECT_RANGE \(\) \{\s*return \{([\s\S]*?)\};/);
const largerRange = soundSource.match(/LARGER_EFFECT_RANGE \(\) \{\s*return \{([\s\S]*?)\};/);

const parseRange = (block) => {
    const result = {};
    for (const match of block.matchAll(/(\w+)\s*:\s*\{\s*min:\s*(-?[\d.]+),\s*max:\s*(-?[\d.]+)/g)) {
        result[match[1]] = { min: Number(match[2]), max: Number(match[3]) };
    }
    return result;
};

const constants = {
    pen_size_min: penRange ? Number(penRange[1]) : null,
    pen_size_max: penRange ? Number(penRange[2]) : null,
    effect_range: effectRange ? parseRange(effectRange[1]) : null,
    larger_effect_range: largerRange ? parseRange(largerRange[1]) : null,
    mouse_rounds_three_decimals: /roundToThreeDecimals/.test(mouseSource),
};

const fixture = {
    generated_by: 'tw-parity-extras/run.js',
    vm_version: require(path.join(vmRoot, 'package.json')).version,
    render_version: require(path.join(renderRoot, 'package.json')).version,
    stage_width: STAGE_WIDTH,
    stage_height: STAGE_HEIGHT,
    fence_cases: fenceCases,
    interpolation_cases: interpolationCases,
    constants,
};

fs.writeFileSync(outPath, JSON.stringify(fixture, null, 1) + '\n');
console.log(`wrote ${outPath}: ${fenceCases.length} fence cases, ${interpolationCases.length} interpolation cases`);
