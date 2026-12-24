#!/usr/bin/env node
// Packaged-exe mast3d mouse gate.
//
// Decompiles mast3d fresh, packs it into a standalone exe, launches it hidden
// with a real window, and drives it through window messages:
//
//   - pod arrows: clicking the MOVE right arrow on the welcome document must
//     change "MOVE: WASD" to "MOVE: Arrow Keys".
//   - texture screen: close the welcome document, walk to the pod exit tag,
//     open the load-textures document, and click the low-res option. The
//     hidden documents sprite must see the pointer through touching("_mouse_")
//     (the #147 fix), so the click starts the game.
//
// Screenshots are decoded in-process and checked by region, so the gate does
// not depend on the desktop resolution or the hidden window's zoom.
//
//   node tests/exe_mast3d_mouse_gate.mjs [--host scratchhost.exe]
//        [--injector test_input.exe] [--s2l s2l.exe] [--sb3 mast3d.sb3]
//        [--out DIR] [--keep]
//
// Exit status: 0 when every case passes; 1 when any case fails or setup fails;
// 2 on bad usage.

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const IS_WIN = process.platform === 'win32';
const EXE = IS_WIN ? '.exe' : '';

const READY_TIMEOUT_MS = 20000;
const EXIT_TIMEOUT_MS = 60000;
const KILL_TIMEOUT_MS = 5000;
const DRAG_STEP_MS = 300;
const W_HOLD_FRAMES = 130;
/* The CPU renderer runs mast3d at a few frames per second on a loaded
 * machine, so every wait that spans frames scales with the frame count
 * instead of assuming a fixed frame rate. */
const FRAME_TIMEOUT_MS = 500;
/* Window chrome toolbar above the stage (host_chrome.h HOST_CHROME_HEIGHT). */
const CHROME_HEIGHT = 40;

function frameTimeout(frames) {
    return Math.max(READY_TIMEOUT_MS, frames * FRAME_TIMEOUT_MS);
}

const activeChildren = new Set();

function usage() {
    return [
        'Usage: node tests/exe_mast3d_mouse_gate.mjs [options]',
        '',
        'Options:',
        `  --host PATH       scratchhost exe (default: build/host/scratchhost${EXE})`,
        `  --injector PATH   test_input exe with inject mode (default: build/host/test_input${EXE})`,
        `  --s2l PATH        s2l exe used to decompile mast3d (default: bin/s2l${EXE})`,
        '  --sb3 PATH        mast3d.sb3 (default: build/provisioned/core/mast3d.sb3)',
        '  --out DIR         working directory (default: build/exe-mast3d-mouse)',
        '  --keep            keep the working directory and its logs',
        '  --help            show this help'
    ].join('\n');
}

function parseArgs(argv) {
    const opts = {
        host: path.join(ROOT, 'build', 'host', `scratchhost${EXE}`),
        injector: path.join(ROOT, 'build', 'host', `test_input${EXE}`),
        s2l: path.join(ROOT, 'bin', `s2l${EXE}`),
        sb3: path.join(ROOT, 'build', 'provisioned', 'core', 'mast3d.sb3'),
        out: path.join(ROOT, 'build', 'exe-mast3d-mouse'),
        keep: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return path.resolve(argv[++i]);
        };
        switch (arg) {
        case '--host': opts.host = next(); break;
        case '--injector': opts.injector = next(); break;
        case '--s2l': opts.s2l = next(); break;
        case '--sb3': opts.sb3 = next(); break;
        case '--out': opts.out = next(); break;
        case '--keep': opts.keep = true; break;
        case '--help': case '-h':
            console.log(usage());
            process.exit(0);
            break;
        default:
            throw new Error(`unknown option ${arg}`);
        }
    }
    return opts;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function exists(file) {
    try {
        fs.accessSync(file);
        return true;
    } catch {
        return false;
    }
}

function removeDir(dir) {
    try {
        fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
    } catch {
        // best effort cleanup; a leftover directory must not mask the verdict
    }
}

function tail(text, max = 300) {
    const flat = String(text || '').replace(/\r/g, '').replace(/\s+/g, ' ').trim();
    return flat.length <= max ? flat : `...${flat.slice(-max)}`;
}

function killTree(child) {
    if (!child || child.pid === undefined) return;
    if (IS_WIN) {
        const res = spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], {
            stdio: 'ignore',
            timeout: 10000
        });
        if (!res.error && res.status === 0) return;
    } else {
        try {
            process.kill(-child.pid, 'SIGKILL');
        } catch {
            // fall through to killing the direct child
        }
    }
    try {
        child.kill('SIGKILL');
    } catch {
        // already gone
    }
}

function killAllActive() {
    for (const child of activeChildren) {
        killTree(child);
    }
}

function waitForExit(state, timeoutMs) {
    return new Promise((resolve) => {
        if (state.exited) {
            resolve({ timedOut: false, code: state.exitCode, signal: state.signal });
            return;
        }
        let settled = false;
        const timer = setTimeout(() => {
            if (settled) return;
            settled = true;
            resolve({ timedOut: true });
        }, timeoutMs);
        state.exitPromise.then((res) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            resolve({ timedOut: false, code: res.code, signal: res.signal });
        });
    });
}

async function terminate(state) {
    if (state.exited) return true;
    killTree(state.child);
    await waitForExit(state, KILL_TIMEOUT_MS);
    if (state.exited) return true;
    try {
        state.child.kill('SIGKILL');
    } catch {
        // ignore
    }
    await waitForExit(state, 1000);
    return state.exited;
}

function prepareProject(opts) {
    for (const [what, file] of [
        ['host executable', opts.host],
        ['injector', opts.injector],
        ['s2l executable', opts.s2l],
        ['mast3d.sb3', opts.sb3]
    ]) {
        if (!exists(file)) {
            throw new Error(`${what} not found: ${file}`);
        }
    }
    removeDir(opts.out);
    fs.mkdirSync(opts.out, { recursive: true });
    const logsDir = path.join(opts.out, 'logs');
    fs.mkdirSync(logsDir, { recursive: true });
    const projectDir = path.join(opts.out, 'project');
    const decompile = spawnSync(opts.s2l, ['decompile', opts.sb3, '-o', projectDir], {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 180000,
        windowsHide: true
    });
    if (decompile.error) {
        throw new Error(`cannot run ${opts.s2l}: ${decompile.error.message}`);
    }
    if (decompile.status !== 0) {
        throw new Error(`decompile failed (exit ${decompile.status}): ${tail(decompile.stderr || decompile.stdout, 600)}`);
    }
    if (!exists(path.join(projectDir, 'project.lua'))) {
        throw new Error(`decompile produced no project.lua in ${projectDir}`);
    }
    return { projectDir, logsDir };
}

function packExe(opts, projectDir) {
    const exePath = path.join(opts.out, `mast3d${EXE}`);
    const build = spawnSync(opts.host, ['build', projectDir, '-o', exePath], {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 180000,
        windowsHide: true
    });
    if (build.error) {
        throw new Error(`cannot run ${opts.host}: ${build.error.message}`);
    }
    if (build.status !== 0) {
        throw new Error(`pack failed (exit ${build.status}): ${tail(build.stderr || build.stdout, 600)}`);
    }
    if (!exists(exePath)) {
        throw new Error(`pack reported success but ${exePath} is missing`);
    }
    const size = fs.statSync(exePath).size;
    if (size === 0) {
        throw new Error(`pack wrote an empty executable: ${exePath}`);
    }
    return { exePath, size };
}

function launch(opts, exePath, logsDir, name, frames, screenshotFrame) {
    const logPath = path.join(logsDir, `${name}.log`);
    const shotPath = path.join(logsDir, `${name}.png`);
    const inputLogPath = path.join(logsDir, `${name}.input.log`);
    try {
        fs.rmSync(logPath, { force: true });
        fs.rmSync(shotPath, { force: true });
        fs.rmSync(inputLogPath, { force: true });
    } catch {
        // stale files are overwritten by the host
    }
    const child = spawn(
        exePath,
        [
            '--hidden', '--no-overlay', '--no-audio', '--renderer', 'cpu',
            '--frames', String(frames),
            '--screenshot', shotPath,
            '--screenshot-frame', String(screenshotFrame),
            '--log', logPath,
            '--input-log', inputLogPath
        ],
        {
            cwd: opts.out,
            stdio: ['ignore', 'pipe', 'pipe'],
            windowsHide: true
        }
    );
    const state = {
        name,
        child,
        logPath,
        shotPath,
        inputLogPath,
        stdout: '',
        stderr: '',
        exited: false,
        exitCode: null,
        signal: null,
        spawnError: null,
        exitPromise: null
    };
    activeChildren.add(child);
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
        state.stdout += chunk;
    });
    child.stderr.on('data', (chunk) => {
        state.stderr += chunk;
    });
    state.exitPromise = new Promise((resolve) => {
        let settled = false;
        const finish = (code, signal, err) => {
            if (settled) return;
            settled = true;
            state.exited = true;
            state.exitCode = code;
            state.signal = signal;
            if (err) state.spawnError = err;
            activeChildren.delete(child);
            resolve({ code, signal });
        };
        child.once('error', (err) => finish(-1, null, err.message || String(err)));
        child.once('close', (code, signal) => finish(code, signal, null));
    });
    return state;
}

function currentFrame(state) {
    const matches = [...state.stdout.matchAll(/frame (\d+) /g)];
    return matches.length > 0 ? Number(matches[matches.length - 1][1]) : -1;
}

async function waitFrame(state, frame, timeoutMs = frameTimeout(frame)) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (currentFrame(state) >= frame) return true;
        if (state.exited) return false;
        await sleep(50);
    }
    return currentFrame(state) >= frame;
}

function readInputState(state) {
    try {
        const text = fs.readFileSync(state.inputLogPath, 'utf8');
        const lines = text.trim().split(/\r?\n/);
        for (let i = lines.length - 1; i >= 0; i--) {
            const match = lines[i].match(/^frame (\d+): pressed=(\d+) held=(\d+)/);
            if (match) {
                return {
                    frame: Number(match[1]),
                    pressed: Number(match[2]),
                    held: Number(match[3])
                };
            }
        }
    } catch {
        // the host creates the input log on its first frame
    }
    return null;
}

async function waitInput(state, predicate, timeoutMs = READY_TIMEOUT_MS) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        const current = readInputState(state);
        if (current && predicate(current)) return current;
        if (state.exited) return null;
        await sleep(20);
    }
    const current = readInputState(state);
    return current && predicate(current) ? current : null;
}

async function holdKeyFrames(opts, state, vk, frames) {
    inject(opts, state, ['keydown', String(vk)]);
    const down = await waitInput(state, (current) => current.held > 0, frameTimeout(2));
    if (!down) throw new Error(`${state.name}: key ${vk} never registered as held`);
    const target = down.frame + frames - 1;
    const reached = await waitInput(state, (current) => current.frame >= target, frameTimeout(frames));
    if (!reached) throw new Error(`${state.name}: input log did not reach frame ${target}`);
    inject(opts, state, ['keyup', String(vk)]);
    const up = await waitInput(state, (current) => current.held === 0, frameTimeout(2));
    if (!up) throw new Error(`${state.name}: key ${vk} never registered as released`);
}

function inject(opts, state, args) {
    const res = spawnSync(opts.injector, ['inject', ...args, '--pid', String(state.child.pid)], {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 15000,
        windowsHide: true
    });
    if (res.error) {
        throw new Error(`injector failed: ${res.error.message}`);
    }
    if (res.status !== 0) {
        throw new Error(`inject ${args.join(' ')} failed: ${tail(res.stderr || res.stdout || `exit ${res.status}`, 200)}`);
    }
}

async function drag(opts, state, x1, y1, x2, y2) {
    inject(opts, state, ['mouse', String(x1), String(y1), 'down']);
    await sleep(DRAG_STEP_MS);
    inject(opts, state, ['mouse', String(x2), String(y2)]);
    await sleep(DRAG_STEP_MS);
    inject(opts, state, ['mouse', String(x2), String(y2), 'up']);
    await sleep(DRAG_STEP_MS);
}

async function finishRun(state, frames = 0) {
    const exit = await waitForExit(state, Math.max(EXIT_TIMEOUT_MS, frameTimeout(frames)));
    const gone = await terminate(state);
    if (!gone) {
        throw new Error(`${state.name}: process did not exit after kill`);
    }
    if (exit.timedOut) {
        throw new Error(`${state.name}: timed out waiting for exit`);
    }
    if (exit.code !== 0) {
        throw new Error(`${state.name}: exit ${exit.code}: ${tail(state.stderr || state.stdout, 400)}`);
    }
    if (!exists(state.shotPath)) {
        throw new Error(`${state.name}: no screenshot written to ${state.shotPath}`);
    }
    return fs.readFileSync(state.shotPath);
}

function decodePng(buffer) {
    if (buffer.length < 8 || buffer.readUInt32BE(0) !== 0x89504e47) {
        throw new Error('not a PNG');
    }
    let pos = 8;
    let width = 0;
    let height = 0;
    let bitDepth = 0;
    let colorType = 0;
    let interlace = 0;
    const idat = [];
    while (pos + 8 <= buffer.length) {
        const length = buffer.readUInt32BE(pos);
        const type = buffer.toString('ascii', pos + 4, pos + 8);
        const data = buffer.subarray(pos + 8, pos + 8 + length);
        pos += 12 + length;
        if (type === 'IHDR') {
            width = data.readUInt32BE(0);
            height = data.readUInt32BE(4);
            bitDepth = data[8];
            colorType = data[9];
            interlace = data[12];
        } else if (type === 'IDAT') {
            idat.push(data);
        } else if (type === 'IEND') {
            break;
        }
    }
    if (bitDepth !== 8 || interlace !== 0 || (colorType !== 6 && colorType !== 2)) {
        throw new Error(`unsupported PNG (depth ${bitDepth}, type ${colorType}, interlace ${interlace})`);
    }
    const bpp = colorType === 6 ? 4 : 3;
    const raw = zlib.inflateSync(Buffer.concat(idat));
    const stride = width * bpp;
    const out = new Uint8Array(width * height * 4);
    let prev = new Uint8Array(stride);
    let off = 0;
    for (let y = 0; y < height; y++) {
        const filter = raw[off++];
        const row = raw.subarray(off, off + stride);
        off += stride;
        const cur = new Uint8Array(stride);
        for (let x = 0; x < stride; x++) {
            const a = x >= bpp ? cur[x - bpp] : 0;
            const b = prev[x];
            const c = x >= bpp ? prev[x - bpp] : 0;
            let v = row[x];
            if (filter === 1) {
                v = (v + a) & 255;
            } else if (filter === 2) {
                v = (v + b) & 255;
            } else if (filter === 3) {
                v = (v + ((a + b) >> 1)) & 255;
            } else if (filter === 4) {
                const p = a + b - c;
                const pa = Math.abs(p - a);
                const pb = Math.abs(p - b);
                const pc = Math.abs(p - c);
                const pr = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c);
                v = (v + pr) & 255;
            } else if (filter !== 0) {
                throw new Error(`bad PNG filter ${filter}`);
            }
            cur[x] = v;
        }
        for (let x = 0; x < width; x++) {
            const si = x * bpp;
            const di = (y * width + x) * 4;
            out[di] = cur[si];
            out[di + 1] = cur[si + 1];
            out[di + 2] = cur[si + 2];
            out[di + 3] = bpp === 4 ? cur[si + 3] : 255;
        }
        prev = cur;
    }
    return { width, height, data: out };
}

function cropAverage(img, x0, y0, x1, y1) {
    let r = 0;
    let g = 0;
    let b = 0;
    let n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const i = (y * img.width + x) * 4;
            r += img.data[i];
            g += img.data[i + 1];
            b += img.data[i + 2];
            n++;
        }
    }
    return n > 0 ? [r / n, g / n, b / n] : [0, 0, 0];
}

function cropDiffCount(a, b, x0, y0, x1, y1, threshold = 30) {
    let count = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const i = (y * a.width + x) * 4;
            const dr = Math.abs(a.data[i] - b.data[i]);
            const dg = Math.abs(a.data[i + 1] - b.data[i + 1]);
            const db = Math.abs(a.data[i + 2] - b.data[i + 2]);
            if (Math.max(dr, dg, db) > threshold) count++;
        }
    }
    return count;
}

function scaledRect(scale, x0, y0, x1, y1) {
    return [
        Math.round(x0 * scale),
        CHROME_HEIGHT + Math.round(y0 * scale),
        Math.round(x1 * scale),
        CHROME_HEIGHT + Math.round(y1 * scale)
    ];
}

async function runPodBaseline(opts, exePath, logsDir) {
    const state = launch(opts, exePath, logsDir, 'pod-baseline', 100, 80);
    try {
        const png = await finishRun(state, 100);
        const img = decodePng(png);
        const scale = img.width / 480;
        if (!Number.isInteger(scale) || scale < 1 || img.height !== 360 * scale + CHROME_HEIGHT) {
            throw new Error(`unexpected screenshot size ${img.width}x${img.height}`);
        }
        return { img, scale };
    } catch (err) {
        await terminate(state);
        throw err;
    }
}

async function runPodClick(opts, exePath, logsDir, scale) {
    const state = launch(opts, exePath, logsDir, 'pod-click', 100, 80);
    try {
        const ready = await waitFrame(state, 60);
        if (!ready) {
            throw new Error(`pod-click: host did not reach frame 60: ${tail(state.stderr || state.stdout, 300)}`);
        }
        const x = Math.round(109 * scale);
        const y = CHROME_HEIGHT + Math.round(196 * scale);
        inject(opts, state, ['mouse', String(x), String(y), 'click']);
        const png = await finishRun(state, 100);
        return decodePng(png);
    } catch (err) {
        await terminate(state);
        throw err;
    }
}

async function runTexture(opts, exePath, logsDir, scale, clickHalf) {
    const name = clickHalf ? 'texture-click' : 'texture-baseline';
    const state = launch(opts, exePath, logsDir, name, 500, 470);
    try {
        const ready = await waitFrame(state, 60);
        if (!ready) {
            throw new Error(`${name}: host did not reach frame 60: ${tail(state.stderr || state.stdout, 300)}`);
        }
        inject(opts, state, ['key', '69', '150']);
        await sleep(500);
        const dragStartX = Math.round(150 * scale);
        const dragStartY = CHROME_HEIGHT + Math.round(180 * scale);
        await drag(
            opts, state,
            dragStartX, dragStartY,
            Math.round(271.5 * scale), CHROME_HEIGHT + Math.round(200 * scale)
        );
        await holdKeyFrames(opts, state, 87, W_HOLD_FRAMES);
        await sleep(250);
        await drag(
            opts, state,
            dragStartX, dragStartY,
            Math.round(238.8 * scale), CHROME_HEIGHT + Math.round(195 * scale)
        );
        inject(opts, state, ['key', '69', '150']);
        await sleep(500);
        if (clickHalf) {
            inject(opts, state, [
                'mouse',
                String(Math.round(240 * scale)),
                String(CHROME_HEIGHT + Math.round(140 * scale)),
                'click'
            ]);
        }
        const png = await finishRun(state, 500);
        return decodePng(png);
    } catch (err) {
        await terminate(state);
        throw err;
    }
}

function printTable(results) {
    const width = Math.max(7, ...results.map((r) => r.name.length));
    console.log('');
    console.log(`${'case'.padEnd(width)}  result  detail`);
    console.log(`${'-'.repeat(width)}  ------  ------`);
    for (const r of results) {
        console.log(`${r.name.padEnd(width)}  ${r.pass ? 'PASS' : 'FAIL'}    ${r.detail}`);
    }
    const passed = results.filter((r) => r.pass).length;
    console.log(`\nexe mast3d mouse gate: ${passed}/${results.length} passed`);
}

async function main() {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (err) {
        console.error(`exe mast3d mouse gate: ${err.message}`);
        console.error(usage());
        process.exitCode = 2;
        return;
    }
    const results = [];
    let setupFailed = false;
    try {
        let packed = null;
        let logsDir = null;
        try {
            const prepared = prepareProject(opts);
            logsDir = prepared.logsDir;
            packed = packExe(opts, prepared.projectDir);
            console.log(`packed ${packed.exePath} (${packed.size} bytes)`);
        } catch (err) {
            console.error(`exe mast3d mouse gate: ${err.message || err}`);
            setupFailed = true;
        }
        if (!setupFailed) {
            let scale = 1;
            let baseline = null;
            try {
                baseline = await runPodBaseline(opts, packed.exePath, logsDir);
                scale = baseline.scale;
                console.log(`hidden window scale: ${scale}x (${baseline.img.width}x${baseline.img.height})`);
            } catch (err) {
                results.push({ name: 'pod-baseline', pass: false, detail: `error: ${err.message || err}` });
            }
            if (baseline !== null) {
                try {
                    const clicked = await runPodClick(opts, packed.exePath, logsDir, scale);
                    const [x0, y0, x1, y1] = scaledRect(scale, 160, 190, 220, 205);
                    const diff = cropDiffCount(baseline.img, clicked, x0, y0, x1, y1, 30);
                    const pass = diff > 50 * scale;
                    results.push({
                        name: 'pod-arrow',
                        pass,
                        detail: pass
                            ? `MOVE line changed after clicking the right arrow (${diff} pixels)`
                            : `MOVE line did not change after clicking the right arrow (${diff} pixels)`
                    });
                } catch (err) {
                    results.push({ name: 'pod-arrow', pass: false, detail: `error: ${err.message || err}` });
                }
            }
            let textureBaseline = null;
            try {
                textureBaseline = await runTexture(opts, packed.exePath, logsDir, scale, false);
                const [x0, y0, x1, y1] = scaledRect(scale, 150, 40, 330, 350);
                const [r, g, b] = cropAverage(textureBaseline, x0, y0, x1, y1);
                const pass = g > r + 30 && b > r + 30;
                results.push({
                    name: 'texture-screen',
                    pass,
                    detail: pass
                        ? `load-textures document is open (panel avg rgb ${r.toFixed(0)},${g.toFixed(0)},${b.toFixed(0)})`
                        : `load-textures document did not open (panel avg rgb ${r.toFixed(0)},${g.toFixed(0)},${b.toFixed(0)})`
                });
            } catch (err) {
                results.push({ name: 'texture-screen', pass: false, detail: `error: ${err.message || err}` });
            }
            if (textureBaseline !== null) {
                try {
                    const clicked = await runTexture(opts, packed.exePath, logsDir, scale, true);
                    const [x0, y0, x1, y1] = scaledRect(scale, 150, 40, 330, 350);
                    const [r, g, b] = cropAverage(clicked, x0, y0, x1, y1);
                    const diff = cropDiffCount(textureBaseline, clicked, x0, y0, x1, y1, 30);
                    const dark = g - r < 15 && b - r < 15;
                    const pass = dark && diff > 20000 * scale * scale;
                    results.push({
                        name: 'texture-click',
                        pass,
                        detail: pass
                            ? `clicking low-res textures started the game (panel avg rgb ${r.toFixed(0)},${g.toFixed(0)},${b.toFixed(0)}, ${diff} pixels changed)`
                            : `clicking low-res textures did not start the game (panel avg rgb ${r.toFixed(0)},${g.toFixed(0)},${b.toFixed(0)}, ${diff} pixels changed)`
                    });
                } catch (err) {
                    results.push({ name: 'texture-click', pass: false, detail: `error: ${err.message || err}` });
                }
            }
        }
    } finally {
        killAllActive();
        if (results.length > 0) printTable(results);
        if (setupFailed) console.error('exe mast3d mouse gate: FAILED (setup)');
        if (!opts.keep) removeDir(opts.out);
    }
    if (setupFailed) {
        process.exitCode = 1;
        return;
    }
    const allPassed = results.length === 3 && results.every((r) => r.pass);
    process.exitCode = allPassed ? 0 : 1;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
        killAllActive();
        process.exit(130);
    });
}

await main();
