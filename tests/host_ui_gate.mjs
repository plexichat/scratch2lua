#!/usr/bin/env node
// Host UI gate: on-stage monitors, ask input, window chrome and CLI flags.
//
// Part A runs the ui_gate fixture headlessly (--live --no-window) with the
// answer/pause/ask-text flags and checks the rendered frames never contain
// the pause control.
// Part B packs the fixture into a standalone exe, launches it with --hidden,
// types an answer through the real window message path (test_input inject),
// checks the log shows the answer and the ask clearing, toggles pause with
// Alt+X and with a click on the pause button in the toolbar above the stage,
// and checks the screenshot has the button in the chrome outside the stage.
//
//   node tests/host_ui_gate.mjs [--host scratchhost.exe] [--injector test_input.exe]
//                               [--out DIR] [--keep]
//
// Exit status: 0 all cases pass; 1 any case failed or setup failed; 2 bad usage.

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const IS_WIN = process.platform === 'win32';
const EXE = IS_WIN ? '.exe' : '';

const READY_TIMEOUT_MS = 10000;
const LOG_TIMEOUT_MS = 10000;
const EXIT_TIMEOUT_MS = 10000;
const KILL_TIMEOUT_MS = 5000;
const CONTROL_IDLE_MS = 1000;
const TOOLBAR_IDLE_MS = 300;

const activeChildren = new Set();

function usage() {
    return [
        'Usage: node tests/host_ui_gate.mjs [options]',
        '',
        'Options:',
        `  --host PATH       scratchhost exe (default: build/host/scratchhost${EXE})`,
        `  --injector PATH   test_input exe with inject mode (default: build/host/test_input${EXE})`,
        '  --out DIR         working directory (default: build/ui-gate)',
        '  --keep            keep the working directory and its logs',
        '  --help            show this help'
    ].join('\n');
}

function parseArgs(argv) {
    const opts = {
        host: path.join(ROOT, 'build', 'host', `scratchhost${EXE}`),
        injector: path.join(ROOT, 'build', 'host', `test_input${EXE}`),
        out: path.join(ROOT, 'build', 'ui-gate'),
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

function decodePng(file) {
    const buf = fs.readFileSync(file);
    if (buf.length < 8 || buf.readUInt32BE(0) !== 0x89504e47) {
        throw new Error(`not a PNG: ${file}`);
    }
    let pos = 8;
    let width = 0, height = 0, bitDepth = 0, colorType = 0, interlace = 0;
    const idat = [];
    while (pos + 8 <= buf.length) {
        const len = buf.readUInt32BE(pos);
        const type = buf.toString('ascii', pos + 4, pos + 8);
        const data = buf.subarray(pos + 8, pos + 8 + len);
        pos += 12 + len;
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
    if (bitDepth !== 8 || colorType !== 6 || interlace !== 0) {
        throw new Error(`unsupported PNG format in ${file}: depth ${bitDepth} type ${colorType} interlace ${interlace}`);
    }
    const raw = zlib.inflateSync(Buffer.concat(idat));
    const bpp = 4;
    const stride = width * bpp;
    const out = Buffer.alloc(stride * height);
    let rp = 0;
    for (let y = 0; y < height; y++) {
        const filter = raw[rp++];
        const row = out.subarray(y * stride, (y + 1) * stride);
        const prev = y > 0 ? out.subarray((y - 1) * stride, y * stride) : null;
        for (let x = 0; x < stride; x++) {
            const v = raw[rp++];
            const a = x >= bpp ? row[x - bpp] : 0;
            const b = prev ? prev[x] : 0;
            const c = prev && x >= bpp ? prev[x - bpp] : 0;
            let pred = 0;
            if (filter === 1) pred = a;
            else if (filter === 2) pred = b;
            else if (filter === 3) pred = (a + b) >> 1;
            else if (filter === 4) {
                const p = a + b - c;
                const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
                pred = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c);
            } else if (filter !== 0) {
                throw new Error(`bad PNG filter ${filter} in ${file}`);
            }
            row[x] = (v + pred) & 0xff;
        }
    }
    return { width, height, data: out };
}

function pixelAt(img, x, y) {
    const at = (y * img.width + x) * 4;
    return [img.data[at], img.data[at + 1], img.data[at + 2], img.data[at + 3]];
}

function countRegion(img, rect, pred) {
    let count = 0;
    const x0 = Math.max(0, Math.round(rect.x));
    const y0 = Math.max(0, Math.round(rect.y));
    const x1 = Math.min(img.width, Math.round(rect.x + rect.w));
    const y1 = Math.min(img.height, Math.round(rect.y + rect.h));
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const at = (y * img.width + x) * 4;
            if (pred(img.data[at], img.data[at + 1], img.data[at + 2], img.data[at + 3])) count++;
        }
    }
    return count;
}

function regionDiff(a, b, rect) {
    let diff = 0;
    const x0 = Math.max(0, Math.round(rect.x));
    const y0 = Math.max(0, Math.round(rect.y));
    const x1 = Math.min(Math.min(a.width, b.width), Math.round(rect.x + rect.w));
    const y1 = Math.min(Math.min(a.height, b.height), Math.round(rect.y + rect.h));
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const at = (y * a.width + x) * 4;
            const bt = (y * b.width + x) * 4;
            if (a.data[at] !== b.data[bt] || a.data[at + 1] !== b.data[bt + 1] ||
                a.data[at + 2] !== b.data[bt + 2]) {
                diff++;
            }
        }
    }
    return diff;
}

const isWhite = (r, g, b) => r >= 225 && g >= 225 && b >= 225;
/* Monitor panels are #E5F0FF, which passes isWhite; bubbles and the ask box are pure white. */
const isPureWhite = (r, g, b) => r >= 250 && g >= 250 && b >= 250;
const isOrange = (r, g, b) => r >= 200 && g >= 80 && g <= 190 && b <= 110;
const isToolbar = (r, g, b) => r === 0x22 && g === 0x22 && b === 0x2b;
const isBackdrop = (r, g, b) => r < 160 && g > 140 && b > 170;

function checkWhiteDrop(series, label, name, errors) {
    for (let i = 0; i < series.length; i++) {
        if (series[i].white <= 100) continue;
        for (let j = i + 1; j < series.length; j++) {
            if (series[j].white < series[i].white / 2) return;
        }
    }
    const peak = series.reduce((best, cur) => (cur.white > best.white ? cur : best), { frame: -1, white: 0 });
    if (peak.white <= 100) {
        errors.push(`${name}: no frame has ${label} white > 100 (max ${peak.white} at frame ${peak.frame})`);
        return;
    }
    const later = series.filter((entry) => entry.frame > peak.frame);
    const low = later.length === 0 ? null : later.reduce((best, cur) => (cur.white < best.white ? cur : best));
    errors.push(low
        ? `${name}: ${label} white never drops below half of frame ${peak.frame} (${peak.white}); lowest later is ${low.white} at frame ${low.frame}`
        : `${name}: ${label} white never drops below half of frame ${peak.frame} (${peak.white}); no later frame`);
}

function checkOffscreenFrames(outDir, frames, name) {
    const errors = [];
    const oldRect = { x: 440, y: 8, w: 32, h: 32 };
    const scoreRect = { x: 0, y: 0, w: 140, h: 40 };
    const itemsRect = { x: 10, y: 40, w: 110, h: 120 };
    const bubbleRect = { x: 0, y: 0, w: 480, h: 300 };
    const askRect = { x: 0, y: 300, w: 480, h: 60 };
    const bubbles = [];
    const asks = [];
    let scoreFailure = null;
    let itemsFailure = null;
    let complete = true;
    for (let i = 0; i < frames; i++) {
        const png = path.join(outDir, `frame_${String(i).padStart(4, '0')}.png`);
        if (!exists(png)) continue;
        let img;
        try {
            img = decodePng(png);
        } catch (err) {
            errors.push(`${name}: frame ${i}: ${err.message}`);
            complete = false;
            break;
        }
        const white = countRegion(img, oldRect, isWhite);
        const orange = countRegion(img, oldRect, isOrange);
        if (white > 0 || orange > 0) {
            errors.push(`${name}: frame ${i}: pause control pixels in the stage (white ${white}, orange ${orange})`);
            complete = false;
            break;
        }
        const scoreOrange = countRegion(img, scoreRect, isOrange);
        if (scoreOrange <= 20 && scoreFailure === null) scoreFailure = { frame: i, count: scoreOrange };
        const itemsOrange = countRegion(img, itemsRect, isOrange);
        if (itemsOrange <= 100 && itemsFailure === null) itemsFailure = { frame: i, count: itemsOrange };
        bubbles.push({ frame: i, white: countRegion(img, bubbleRect, isPureWhite) });
        asks.push({ frame: i, white: countRegion(img, askRect, isPureWhite) });
    }
    if (!complete) return errors;
    if (scoreFailure) errors.push(`${name}: frame ${scoreFailure.frame}: score monitor orange missing (${scoreFailure.count})`);
    if (itemsFailure) errors.push(`${name}: frame ${itemsFailure.frame}: items list monitor orange missing (${itemsFailure.count})`);
    checkWhiteDrop(bubbles, 'bubble', name, errors);
    checkWhiteDrop(asks, 'ask box', name, errors);
    return errors;
}

function checkWindowShot(shot, pauseRect, stageRect, label, expect) {
    const errors = [];
    if (shot.width < 480 || shot.height < 360 + 40) {
        errors.push(`${label}: unexpected screenshot size ${shot.width}x${shot.height}`);
        return errors;
    }
    if (pauseRect.y < 0 || pauseRect.y + pauseRect.h > 40) {
        errors.push(`${label}: pause rect ${pauseRect.y}+${pauseRect.h} is not inside the toolbar`);
    }
    if (stageRect) {
        if (pauseRect.y + pauseRect.h > stageRect.y) {
            errors.push(`${label}: pause rect overlaps the stage (${pauseRect.y + pauseRect.h} > ${stageRect.y})`);
        }
        if (pauseRect.x < stageRect.x || pauseRect.x + pauseRect.w > stageRect.x + stageRect.w) {
            errors.push(`${label}: pause rect is not above the stage`);
        }
        if (stageRect.y !== 40 || stageRect.x !== 0 || stageRect.w !== 480 || stageRect.h !== 360) {
            errors.push(`${label}: unexpected stage rect ${stageRect.x},${stageRect.y} ${stageRect.w}x${stageRect.h}`);
        }
    }
    const white = countRegion(shot, pauseRect, isWhite);
    const orange = countRegion(shot, pauseRect, isOrange);
    if (white < 100) errors.push(`${label}: pause button disc missing in toolbar (white ${white})`);
    if (orange < 5) errors.push(`${label}: pause button icon missing in toolbar (orange ${orange})`);
    const bcx = Math.round(pauseRect.x + pauseRect.w / 2);
    const bcy = Math.round(pauseRect.y + pauseRect.h / 2);
    if (expect && expect.paused) {
        const mid = pixelAt(shot, bcx - 1, bcy);
        if (!isOrange(mid[0], mid[1], mid[2])) {
            errors.push(`${label}: play triangle is not solid at the button centre`);
        }
        const corner = pixelAt(shot, bcx + 4, bcy - 5);
        if (isOrange(corner[0], corner[1], corner[2])) {
            errors.push(`${label}: play icon fills the icon square instead of a triangle`);
        }
    } else {
        const mid = pixelAt(shot, bcx, bcy);
        if (isOrange(mid[0], mid[1], mid[2])) {
            errors.push(`${label}: pause bars are not split at the button centre`);
        }
    }
    const tl = pixelAt(shot, 0, 0);
    const tr = pixelAt(shot, shot.width - 1, 0);
    if (!isToolbar(tl[0], tl[1], tl[2]) || !isToolbar(tr[0], tr[1], tr[2])) {
        errors.push(`${label}: toolbar does not span the client width`);
    }
    if (stageRect) {
        const oldRect = { x: stageRect.x + 440, y: stageRect.y + 8, w: 32, h: 32 };
        const stageWhite = countRegion(shot, oldRect, isWhite);
        const stageOrange = countRegion(shot, oldRect, isOrange);
        if (stageWhite > 0 || stageOrange > 0) {
            errors.push(`${label}: pause control pixels found inside the stage (white ${stageWhite}, orange ${stageOrange})`);
        }
        const corner = pixelAt(shot, stageRect.x + stageRect.w - 4, stageRect.y + stageRect.h - 4);
        if (!isBackdrop(corner[0], corner[1], corner[2])) {
            errors.push(`${label}: stage bottom-right is not the backdrop (${corner[0]},${corner[1]},${corner[2]})`);
        }
        const scoreOrange = countRegion(shot, { x: stageRect.x, y: stageRect.y, w: 140, h: 40 }, isOrange);
        if (scoreOrange <= 20) errors.push(`${label}: score monitor orange missing in the stage (${scoreOrange})`);
        const itemsOrange = countRegion(shot, { x: stageRect.x + 10, y: stageRect.y + 40, w: 110, h: 120 }, isOrange);
        if (itemsOrange <= 100) errors.push(`${label}: items list monitor orange missing in the stage (${itemsOrange})`);
        const bubbleWhite = countRegion(shot, { x: stageRect.x, y: stageRect.y, w: 480, h: 300 }, isPureWhite);
        if (bubbleWhite <= 100) errors.push(`${label}: bubble white missing in the stage (${bubbleWhite})`);
        const askWhite = countRegion(shot, { x: stageRect.x, y: stageRect.y + 300, w: 480, h: 60 }, isPureWhite);
        if (expect && expect.askBox) {
            if (askWhite <= 100) errors.push(`${label}: ask box white missing in the stage (${askWhite})`);
        } else if (askWhite >= 100) {
            errors.push(`${label}: ask box white present in the stage (${askWhite})`);
        }
    }
    return errors;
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
    const fixtureDir = path.join(ROOT, 'src', 'host', 'tests', 'ui_gate');
    const stdlibDir = path.join(ROOT, 'stdlib');
    for (const required of [
        path.join(fixtureDir, 'project.lua'),
        path.join(fixtureDir, 'stage.lua'),
        path.join(fixtureDir, 'sprites', 'Cat.lua'),
        path.join(stdlibDir, 'scratch.lua')
    ]) {
        if (!exists(required)) {
            throw new Error(`missing gate input: ${required}`);
        }
    }
    removeDir(opts.out);
    fs.mkdirSync(opts.out, { recursive: true });
    const logsDir = path.join(opts.out, 'logs');
    fs.mkdirSync(logsDir, { recursive: true });
    const projectDir = path.join(opts.out, 'project');
    fs.mkdirSync(projectDir, { recursive: true });
    for (const name of ['project.lua', 'stage.lua']) {
        fs.copyFileSync(path.join(fixtureDir, name), path.join(projectDir, name));
    }
    fs.cpSync(path.join(fixtureDir, 'sprites'), path.join(projectDir, 'sprites'), { recursive: true });
    fs.cpSync(path.join(fixtureDir, 'assets'), path.join(projectDir, 'assets'), { recursive: true });
    fs.cpSync(stdlibDir, path.join(projectDir, 'stdlib'), { recursive: true });
    return { projectDir, logsDir };
}

function runSync(command, args, timeoutMs = 120000) {
    return spawnSync(command, args, {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: timeoutMs,
        windowsHide: true
    });
}

function runOffscreen(opts, projectDir, name, extraArgs, frames) {
    const outDir = path.join(opts.out, name);
    const args = [
        'run', projectDir,
        '--live', '--no-window', '--renderer', 'cpu', '--no-audio',
        '--frames', String(frames), '--out', outDir,
        ...extraArgs
    ];
    const res = runSync(opts.host, args);
    const errors = [];
    const combined = `${res.stdout || ''}\n${res.stderr || ''}`;
    if (res.error) {
        errors.push(`could not run: ${res.error.message}`);
        return { name, pass: false, detail: errors.join('; ') };
    }
    if (res.status !== 0) {
        errors.push(`exit ${res.status}: ${tail(combined)}`);
    }
    if (!/renderer: cpu/.test(res.stdout || '')) {
        errors.push('host did not report the CPU renderer');
    }
    if (!/audio: disabled/.test(res.stdout || '')) {
        errors.push('host did not report disabled audio');
    }
    if (/lua error/i.test(combined)) {
        errors.push(`lua error: ${tail(combined)}`);
    }
    if (/missing-asset/i.test(combined)) {
        errors.push(`missing asset: ${tail(combined)}`);
    }
    const rendered = /rendered (\d+) frames/.exec(res.stdout || '');
    if (!rendered) {
        errors.push('host did not report a rendered frame count');
    } else if (Number(rendered[1]) !== frames) {
        errors.push(`rendered ${rendered[1]} frames, expected ${frames}`);
    }
    for (let i = 0; i < frames; i++) {
        const png = path.join(outDir, `frame_${String(i).padStart(4, '0')}.png`);
        if (!exists(png) || fs.statSync(png).size === 0) {
            errors.push(`missing frame ${i}: ${png}`);
            break;
        }
    }
    if (errors.length === 0) {
        errors.push(...checkOffscreenFrames(outDir, frames, name));
    }
    return {
        name,
        pass: errors.length === 0,
        detail: errors.length === 0
            ? `exit 0, ${frames} frames rendered`
            : errors.join('; ')
    };
}

function packExe(opts, projectDir) {
    const exePath = path.join(opts.out, `ui_gate${EXE}`);
    const build = runSync(opts.host, ['build', projectDir, '-o', exePath]);
    if (build.error) {
        throw new Error(`cannot run ${opts.host}: ${build.error.message}`);
    }
    if (build.status !== 0) {
        throw new Error(`pack failed (exit ${build.status}): ${tail(build.stderr || build.stdout, 600)}`);
    }
    if (!exists(exePath) || fs.statSync(exePath).size === 0) {
        throw new Error(`pack wrote no executable: ${exePath}`);
    }
    return exePath;
}

function launch(opts, exePath, logsDir, name, extraArgs = []) {
    const logPath = path.join(logsDir, `${name}.log`);
    try {
        fs.rmSync(logPath, { force: true });
    } catch {
        // a stale log is overwritten by the host
    }
    const child = spawn(
        exePath,
        ['--hidden', '--no-audio', '--renderer', 'cpu', '--log', logPath, ...extraArgs],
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

async function waitReady(state, timeoutMs) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (/^project: ui_gate\b/m.test(state.stdout)) return true;
        if (state.exited) return false;
        await sleep(25);
    }
    return /^project: ui_gate\b/m.test(state.stdout);
}

function readLog(state) {
    try {
        return fs.readFileSync(state.logPath, 'utf8');
    } catch {
        return '';
    }
}

async function waitForLog(state, needle, timeoutMs = LOG_TIMEOUT_MS) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (readLog(state).includes(needle)) return true;
        if (state.exited) return false;
        await sleep(40);
    }
    return readLog(state).includes(needle);
}

function countOccurrences(text, needle) {
    let count = 0;
    let at = 0;
    while (true) {
        const found = text.indexOf(needle, at);
        if (found < 0) break;
        count++;
        at = found + needle.length;
    }
    return count;
}

async function waitForLogCount(state, needle, minCount, timeoutMs = LOG_TIMEOUT_MS) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (countOccurrences(readLog(state), needle) >= minCount) return true;
        if (state.exited) return false;
        await sleep(40);
    }
    return countOccurrences(readLog(state), needle) >= minCount;
}

async function waitForFile(file, timeoutMs = LOG_TIMEOUT_MS) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (exists(file) && fs.statSync(file).size > 0) return true;
        await sleep(40);
    }
    return exists(file) && fs.statSync(file).size > 0;
}

function injectSync(opts, args, pid) {
    return spawnSync(opts.injector, ['inject', ...args, '--pid', String(pid)], {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 15000,
        windowsHide: true
    });
}

async function injectWithRetry(opts, state, args) {
    const deadline = Date.now() + LOG_TIMEOUT_MS;
    let lastError = 'timed out waiting for the host window';
    while (Date.now() < deadline) {
        if (state.exited) {
            return { ok: false, detail: `host exited before injection (code ${state.exitCode})` };
        }
        const res = injectSync(opts, args, state.child.pid);
        if (res.error) {
            lastError = res.error.message;
        } else if (res.status === 0) {
            return { ok: true };
        } else {
            lastError = tail(res.stderr || res.stdout || `exit ${res.status}`, 180);
        }
        await sleep(50);
    }
    return { ok: false, detail: lastError };
}

function injectAsync(opts, args, pid) {
    return new Promise((resolve) => {
        const child = spawn(opts.injector, ['inject', ...args, '--pid', String(pid)], {
            cwd: ROOT,
            stdio: 'ignore',
            windowsHide: true
        });
        activeChildren.add(child);
        let settled = false;
        const finish = (ok, detail) => {
            if (settled) return;
            settled = true;
            activeChildren.delete(child);
            resolve({ ok, detail });
        };
        child.once('error', (err) => finish(false, err.message || String(err)));
        child.once('close', (code) => finish(code === 0, `exit ${code}`));
        setTimeout(() => {
            killTree(child);
            finish(false, 'timed out');
        }, 10000);
    });
}

async function injectChord(opts, state, vkA, vkB) {
    /* The injector holds a key for 120 ms; give the modifier a head start so
     * the chord cannot race the other way round on a slow machine. */
    const first = injectAsync(opts, ['key', String(vkA)], state.child.pid);
    await sleep(40);
    const second = injectAsync(opts, ['key', String(vkB)], state.child.pid);
    const [a, b] = await Promise.all([first, second]);
    return { ok: a.ok && b.ok, detail: `${a.detail}/${b.detail}` };
}

function parsePauseRect(log) {
    const m = /controls: pause rect (-?\d+),(-?\d+) (\d+)x(\d+)/.exec(log);
    if (!m) return null;
    return { x: Number(m[1]), y: Number(m[2]), w: Number(m[3]), h: Number(m[4]) };
}

function parseStageRect(log) {
    const m = /controls: stage rect (-?\d+),(-?\d+) (\d+)x(\d+)/.exec(log);
    if (!m) return null;
    return { x: Number(m[1]), y: Number(m[2]), w: Number(m[3]), h: Number(m[4]) };
}

async function runExeCase(opts, exePath, logsDir) {
    const name = 'exe-input';
    let state = null;
    let result = { name, pass: false, detail: 'not run' };
    const screenshot = path.join(opts.out, 'exe-shot.png');
    try {
        state = launch(opts, exePath, logsDir, name, [
            '--screenshot', screenshot, '--screenshot-frame', '8'
        ]);
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            result = {
                name,
                pass: false,
                detail: `not ready: ${tail(state.stderr || state.stdout)}`
            };
            return result;
        }
        const asked = await waitForLog(state, 'question "What is your name?"');
        if (!asked) {
            result = { name, pass: false, detail: `ask prompt never appeared: ${tail(readLog(state))}` };
            return result;
        }
        const shot = await waitForFile(screenshot);
        for (const vk of [72, 73, 13]) {
            const injected = await injectWithRetry(opts, state, ['key', String(vk)]);
            if (!injected.ok) {
                result = { name, pass: false, detail: `typing failed: ${injected.detail}` };
                return result;
            }
        }
        const answered = await waitForLog(state, 'answer "hi"');
        const cleared = await waitForLog(state, 'question cleared');
        const log = readLog(state);
        const errors = [];
        if (!answered) errors.push(`answer "hi" missing from log: ${tail(log)}`);
        if (!cleared) errors.push('question cleared missing from log');
        if (!shot) errors.push('screenshot was not written');
        const pauseRect = parsePauseRect(log);
        const stageRect = parseStageRect(log);
        if (!pauseRect) errors.push('pause rect missing from log');
        if (!stageRect) errors.push('stage rect missing from log');
        if (shot && pauseRect && stageRect) {
            try {
                const img = decodePng(screenshot);
                errors.push(...checkWindowShot(img, pauseRect, stageRect, 'exe-shot', { askBox: true }));
            } catch (err) {
                errors.push(`cannot decode screenshot: ${err.message}`);
            }
        }
        if (errors.length > 0) {
            result = { name, pass: false, detail: errors.join('; ') };
            return result;
        }
        result = { name, pass: true, detail: 'typed hi + Enter answered the ask, screenshot has chrome outside the stage' };
    } catch (err) {
        result = { name, pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            await terminate(state);
        }
    }
    return result;
}

async function runPauseCase(opts, exePath, logsDir) {
    const name = 'exe-pause';
    let state = null;
    let result = { name, pass: false, detail: 'not run' };
    try {
        state = launch(opts, exePath, logsDir, name);
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            result = { name, pass: false, detail: `not ready: ${tail(state.stderr || state.stdout)}` };
            return result;
        }
        const rectLogged = await waitForLog(state, 'controls: pause rect');
        const rect = parsePauseRect(readLog(state));
        if (!rectLogged || rect === null) {
            result = { name, pass: false, detail: `pause rect missing: ${tail(readLog(state))}` };
            return result;
        }
        if (rect.y < 0 || rect.y + rect.h > 40) {
            result = { name, pass: false, detail: `pause rect ${rect.x},${rect.y} ${rect.w}x${rect.h} is not inside the toolbar` };
            return result;
        }
        const errors = [];
        const chord = await injectChord(opts, state, 18, 88);
        if (!chord.ok) {
            errors.push(`Alt+X injection failed: ${chord.detail}`);
        } else if (!(await waitForLogCount(state, 'paused 1', 1))) {
            errors.push('Alt+X did not pause');
        }
        if (errors.length === 0) {
            const chord2 = await injectChord(opts, state, 18, 88);
            if (!chord2.ok) {
                errors.push(`second Alt+X injection failed: ${chord2.detail}`);
            } else if (!(await waitForLogCount(state, 'paused 0', 2))) {
                errors.push('second Alt+X did not resume');
            }
        }
        if (errors.length === 0) {
            const cx = Math.round(rect.x + rect.w / 2);
            const cy = Math.round(rect.y + rect.h / 2);
            const click = await injectWithRetry(opts, state, ['mouse', String(cx), String(cy), 'down']);
            if (!click.ok) {
                errors.push(`pause click failed: ${click.detail}`);
            } else if (!(await waitForLogCount(state, 'paused 1', 2))) {
                errors.push(`clicking the pause control at ${cx},${cy} did not pause`);
            }
        }
        if (errors.length === 0) {
            const cx = Math.round(rect.x + rect.w / 2);
            const cy = Math.round(rect.y + rect.h / 2);
            const click = await injectWithRetry(opts, state, ['mouse', String(cx), String(cy), 'down']);
            if (!click.ok) {
                errors.push(`second pause click failed: ${click.detail}`);
            } else if (!(await waitForLogCount(state, 'paused 0', 3))) {
                errors.push('second pause click did not resume');
            }
        }
        if (errors.length === 0) {
            const beforePaused1 = countOccurrences(readLog(state), 'paused 1');
            const beforePaused0 = countOccurrences(readLog(state), 'paused 0');
            const click = await injectWithRetry(opts, state, ['mouse', '20', '20', 'down']);
            if (!click.ok) errors.push(`toolbar background click failed: ${click.detail}`);
            else {
                await sleep(TOOLBAR_IDLE_MS);
                const log = readLog(state);
                const afterPaused1 = countOccurrences(log, 'paused 1');
                const afterPaused0 = countOccurrences(log, 'paused 0');
                if (afterPaused1 !== beforePaused1 || afterPaused0 !== beforePaused0) {
                    errors.push(`clicking the empty toolbar at 20,20 toggled pause (paused 1 ${beforePaused1}->${afterPaused1}, paused 0 ${beforePaused0}->${afterPaused0})`);
                }
            }
        }
        result = errors.length === 0
            ? { name, pass: true, detail: 'Alt+X and pause control click toggle pause' }
            : { name, pass: false, detail: errors.join('; ') };
    } catch (err) {
        result = { name, pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            await terminate(state);
        }
    }
    return result;
}

async function runPausedStartCase(opts, exePath, logsDir) {
    const name = 'exe-paused-start';
    let state = null;
    let result = { name, pass: false, detail: 'not run' };
    const screenshot = path.join(opts.out, 'exe-paused.png');
    try {
        state = launch(opts, exePath, logsDir, name, [
            '--paused', '--screenshot', screenshot, '--screenshot-frame', '0'
        ]);
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            result = { name, pass: false, detail: `not ready: ${tail(state.stderr || state.stdout)}` };
            return result;
        }
        const paused = await waitForLog(state, 'paused 1');
        const shot = await waitForFile(screenshot);
        const log = readLog(state);
        const errors = [];
        if (!paused) errors.push(`paused 1 missing from log: ${tail(log)}`);
        if (!shot) errors.push('paused screenshot was not written');
        const pauseRect = parsePauseRect(log);
        const stageRect = parseStageRect(log);
        if (!pauseRect) errors.push('pause rect missing from log');
        if (!stageRect) errors.push('stage rect missing from log');
        if (shot && pauseRect && stageRect) {
            try {
                const img = decodePng(screenshot);
                errors.push(...checkWindowShot(img, pauseRect, stageRect, 'exe-paused', { askBox: false, paused: true }));
                const runningShot = path.join(opts.out, 'exe-shot.png');
                if (exists(runningShot)) {
                    const running = decodePng(runningShot);
                    if (regionDiff(img, running, pauseRect) <= 10) {
                        errors.push('paused button icon does not differ from the running button');
                    }
                }
            } catch (err) {
                errors.push(`cannot decode screenshot: ${err.message}`);
            }
        }
        result = errors.length === 0
            ? { name, pass: true, detail: '--paused starts paused and renders frame 0 with the play button in the toolbar' }
            : { name, pass: false, detail: errors.join('; ') };
    } catch (err) {
        result = { name, pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            await terminate(state);
        }
    }
    return result;
}

async function runControlCase(opts, exePath, logsDir) {
    const name = 'exe-control';
    let state = null;
    let result = { name, pass: false, detail: 'not run' };
    try {
        state = launch(opts, exePath, logsDir, name);
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            result = { name, pass: false, detail: `not ready: ${tail(state.stderr || state.stdout)}` };
            return result;
        }
        await waitForLog(state, 'question "What is your name?"', 4000);
        await sleep(CONTROL_IDLE_MS);
        const log = readLog(state);
        if (state.exited) {
            result = { name, pass: false, detail: `exited during idle (code ${state.exitCode})` };
        } else if (/answer "/.test(log)) {
            result = { name, pass: false, detail: `no input was injected but the log shows an answer: ${tail(log)}` };
        } else {
            result = { name, pass: true, detail: 'still running, ask pending, no answer logged' };
        }
    } catch (err) {
        result = { name, pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            await terminate(state);
        }
    }
    return result;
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
    console.log(`\nhost ui gate: ${passed}/${results.length} passed`);
}

async function main() {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (err) {
        console.error(`host ui gate: ${err.message}`);
        console.error(usage());
        process.exitCode = 2;
        return;
    }
    const results = [];
    let setupFailed = false;
    try {
        for (const [what, file] of [['host executable', opts.host], ['injector', opts.injector]]) {
            if (!exists(file)) {
                console.error(`host ui gate: ${what} not found: ${file}`);
                console.error('build it first: cmake -S src/host -B build/host -G Ninja ' +
                    '-DCMAKE_BUILD_TYPE=Release && cmake --build build/host');
                setupFailed = true;
                break;
            }
        }
        if (!setupFailed) {
            let packed = null;
            try {
                const { projectDir, logsDir } = prepareProject(opts);
                results.push(runOffscreen(opts, projectDir, 'frames-answer', [
                    '--answer', 'Dennis',
                    '--pause-at', '10', '--ask-text', 'Den'
                ], 20));
                results.push(runOffscreen(opts, projectDir, 'frames-answers', [
                    '--answers', '7:Dennis',
                    '--paused', '--ask-text', 'Den'
                ], 12));
                packed = packExe(opts, projectDir);
                console.log(`packed ${packed} (${fs.statSync(packed).size} bytes)`);
                results.push(await runControlCase(opts, packed, logsDir));
                results.push(await runExeCase(opts, packed, logsDir));
                results.push(await runPauseCase(opts, packed, logsDir));
                results.push(await runPausedStartCase(opts, packed, logsDir));
            } catch (err) {
                console.error(`host ui gate: ${err.message || err}`);
                setupFailed = true;
            }
        }
    } finally {
        killAllActive();
        if (results.length > 0) printTable(results);
        if (setupFailed) console.error('host ui gate: FAILED (setup)');
        if (!opts.keep) removeDir(opts.out);
    }
    if (setupFailed) {
        process.exitCode = 1;
        return;
    }
    const allPassed = results.length === 6 && results.every((r) => r.pass);
    process.exitCode = allPassed ? 0 : 1;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
        killAllActive();
        process.exit(130);
    });
}

await main();
