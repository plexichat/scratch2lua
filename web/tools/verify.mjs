#!/usr/bin/env node
/*
 * Headless verification for the browser host.
 *
 * Serves a decompiled project, renders the same trace frames with the native
 * host (scratchhost render --renderer cpu) and with the browser player in
 * headless Chromium, writes both frame sets as PNGs and runs the pixel gates
 * (s2l-verify compare; a JS fallback implements the same metrics when the
 * verifier binary is not built).
 *
 *   node web/tools/verify.mjs --project <dir> [--trace <trace.jsonl>]
 *        [--frames 10] [--start N] [--out DIR] [--port N]
 *
 * With --trace the page replays the recorded frames; without it the page runs
 * the project live on the WebAssembly runtime and the native host runs the
 * same project live (`scratchhost run --live --no-window`), so the gate
 * compares two live engines.
 */

import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import net from 'node:net';
import { spawn, spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..');
const require = createRequire(import.meta.url);

function loadModule(name) {
    const candidates = [];
    if (process.env.S2L_NODE_MODULES) {
        candidates.push(path.join(process.env.S2L_NODE_MODULES, name));
    }
    candidates.push(name);
    candidates.push(path.join(repoRoot, 'node_modules', name));
    candidates.push(path.join(os.homedir(), '.capy', 'work', 'ref', 'refcap-warp', 'node_modules', name));
    for (const candidate of candidates) {
        try {
            return require(candidate);
        } catch (_) { /* next */ }
    }
    throw new Error(`cannot load ${name}; set S2L_NODE_MODULES or install it`);
}

function parseArgs(argv) {
    const opts = {
        project: null,
        trace: null,
        frames: 10,
        out: null,
        port: 0,
        renderer: 'cpu',
        screenshot: true,
        start: 0,
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === '--project') opts.project = argv[++i];
        else if (arg === '--trace') opts.trace = argv[++i];
        else if (arg === '--frames') opts.frames = Number(argv[++i]);
        else if (arg === '--out') opts.out = argv[++i];
        else if (arg === '--port') opts.port = Number(argv[++i]);
        else if (arg === '--renderer') opts.renderer = argv[++i];
        else if (arg === '--start') opts.start = Number(argv[++i]);
        else if (arg === '--help' || arg === '-h') {
            console.log('usage: node web/tools/verify.mjs --project DIR [--trace FILE] [--frames N] [--start N] [--out DIR] [--port N]');
            process.exit(0);
        }
    }
    if (!opts.project) {
        console.error('verify: --project DIR is required');
        process.exit(2);
    }
    opts.project = path.resolve(opts.project);
    if (opts.trace) opts.trace = path.resolve(opts.trace);
    if (!opts.out) {
        opts.out = path.join(os.homedir(), '.capy', 'work', 'scra30', 'verify', path.basename(opts.project));
    }
    opts.out = path.resolve(opts.out);
    return opts;
}

function freePort() {
    return new Promise((resolve, reject) => {
        const srv = net.createServer();
        srv.on('error', reject);
        srv.listen(0, '127.0.0.1', () => {
            const port = srv.address().port;
            srv.close(() => resolve(port));
        });
    });
}

function startServer(port, projectName, projectDir, mountDir) {
    const args = [
        path.join(repoRoot, 'web', 'serve.mjs'),
        '--port', String(port),
        '--project', `${projectName}=${projectDir}`,
    ];
    if (mountDir) args.push('--mount', `/verifydata=${mountDir}`);
    const child = spawn(process.execPath, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let log = '';
    const ready = new Promise((resolve, reject) => {
        const onData = (chunk) => {
            log += chunk.toString();
            if (log.includes('scratch2lua player:')) resolve();
        };
        child.stdout.on('data', onData);
        child.stderr.on('data', (chunk) => { log += chunk.toString(); });
        child.on('exit', (code) => reject(new Error(`server exited with ${code}: ${log}`)));
        setTimeout(() => reject(new Error(`server start timeout: ${log}`)), 15000);
    });
    return { child, ready };
}

function findExecutable(name) {
    const env = name === 'scratchhost' ? process.env.SCRATCHHOST : process.env.S2L_VERIFY;
    const candidates = [];
    if (env) candidates.push(env);
    candidates.push(path.join(repoRoot, 'build', 'host', name + '.exe'));
    candidates.push(path.join(repoRoot, 'build', 'host', name));
    for (const candidate of candidates) {
        if (fs.existsSync(candidate)) return candidate;
    }
    return null;
}

function renderNative(opts, framesDir) {
    const exe = findExecutable('scratchhost');
    if (!exe) return { ok: false, reason: 'scratchhost not built (build/host/scratchhost.exe)' };
    const args = opts.trace
        ? ['render', opts.project, '--trace', opts.trace]
        : ['run', opts.project, '--live', '--no-window'];
    const result = spawnSync(exe, [
        ...args,
        '--frames', String(opts.frames),
        '--out', framesDir,
        '--renderer', opts.renderer,
    ], { encoding: 'utf8' });
    if (result.status !== 0) {
        return { ok: false, reason: `scratchhost exit ${result.status}: ${result.stderr || result.stdout}` };
    }
    return { ok: true, exe, stdout: result.stdout };
}

function decodePngDataUrl(dataUrl) {
    const comma = dataUrl.indexOf(',');
    return Buffer.from(dataUrl.slice(comma + 1), 'base64');
}

async function captureBrowser(opts, port, projectName, traceUrl) {
    const { chromium } = loadModule('playwright');
    const browser = await chromium.launch({
        headless: true,
        channel: 'chromium',
        args: [
            '--use-gl=angle',
            '--use-angle=swiftshader',
            '--enable-unsafe-swiftshader',
            '--disable-gpu-sandbox',
            '--ignore-gpu-blocklist',
            '--disable-dev-shm-usage',
            '--mute-audio',
            '--disable-background-timer-throttling',
            '--disable-renderer-backgrounding',
            '--disable-backgrounding-occluded-windows',
        ],
        timeout: 120000,
    });
    const pageErrors = [];
    const consoleErrors = [];
    try {
        const context = await browser.newContext({
            viewport: { width: 1100, height: 820 },
            deviceScaleFactor: 1,
            bypassCSP: true,
        });
        const page = await context.newPage();
        page.setDefaultTimeout(180000);
        page.on('pageerror', (err) => pageErrors.push(String(err && err.stack ? err.stack : err)));
        page.on('console', (msg) => {
            if (msg.type() === 'error') consoleErrors.push(msg.text());
        });
        await page.goto(`http://127.0.0.1:${port}/web/index.html?blank=1`, { waitUntil: 'load', timeout: 120000 });
        await page.evaluate(() => window.__player.ready);
        // The trace is fetched by the page, not marshalled through the
        // devtools pipe: a Mast 3D slice is tens of megabytes.
        const loaded = await page.evaluate(async ({ projectUrl, traceUrl }) => {
            return window.__player.loadProjectUrl(projectUrl, { name: 'project', traceUrl });
        }, { projectUrl: `/projects/${projectName}/`, traceUrl });
        if (!loaded) {
            const err = await page.evaluate(() => window.__player.getStats().error);
            throw new Error(`browser failed to load project: ${err}`);
        }
        const gotDir = path.join(opts.out, 'browser');
        await fsp.rm(gotDir, { recursive: true, force: true });
        await fsp.mkdir(gotDir, { recursive: true });
        const frames = [];
        let lastIndex = -1;
        for (let i = 0; i < opts.frames; i++) {
            const frame = await page.evaluate(async () => {
                try {
                    const f = await window.__player.stepFrame();
                    return f
                        ? { frame: f.frame, targets: f.targets.length, pen: f.penOps.length }
                        : { ended: true };
                } catch (err) {
                    return { error: String((err && err.message) || err) };
                }
            });
            if (frame.error) {
                console.error(`verify: engine failed at frame ${i}: ${frame.error}`);
                break;
            }
            if (frame.ended) {
                console.error(`verify: engine finished after ${i} frames`);
                break;
            }
            if (frame.frame <= lastIndex) {
                console.error(`verify: engine stalled at frame ${frame.frame} (step ${i})`);
                break;
            }
            lastIndex = frame.frame;
            frames.push(frame);
            const dataUrl = await page.evaluate(() => window.__player.canvas.toDataURL('image/png'));
            const png = decodePngDataUrl(dataUrl);
            await fsp.writeFile(path.join(gotDir, `frame_${String(i).padStart(4, '0')}.png`), png);
        }
        // Screenshot of the full player page for the handoff.
        if (opts.screenshot) {
            await page.screenshot({ path: path.join(opts.out, 'screenshot.png') });
            const stageUrl = await page.evaluate(() => window.__player.canvas.toDataURL('image/png'));
            await fsp.writeFile(path.join(opts.out, 'stage.png'), decodePngDataUrl(stageUrl));
        }
        const stats = await page.evaluate(() => window.__player.getStats());
        return { frames, pageErrors, consoleErrors, stats };
    } finally {
        await browser.close();
    }
}

/* JS fallback implementing the s2l-verify compare gates. */
async function compareInJs(refDir, gotDir, frames, tol = 32, maeMax = 12, tolShareMax = 0.10) {
    const { PNG } = loadModule('pngjs');
    const rows = [];
    for (let i = 0; i < frames; i++) {
        const refPath = path.join(refDir, `frame_${String(i).padStart(4, '0')}.png`);
        const gotPath = path.join(gotDir, `frame_${String(i).padStart(4, '0')}.png`);
        if (!fs.existsSync(refPath) || !fs.existsSync(gotPath)) break;
        const ref = PNG.sync.read(fs.readFileSync(refPath));
        const got = PNG.sync.read(fs.readFileSync(gotPath));
        if (ref.width !== got.width || ref.height !== got.height) {
            throw new Error(`frame ${i}: dimension mismatch ${ref.width}x${ref.height} vs ${got.width}x${got.height}`);
        }
        const n = ref.width * ref.height;
        let absSum = 0;
        let over = 0;
        const refHist = new Map();
        const gotHist = new Map();
        for (let p = 0; p < n; p++) {
            const o = p * 4;
            const dr = Math.abs(ref.data[o] - got.data[o]);
            const dg = Math.abs(ref.data[o + 1] - got.data[o + 1]);
            const db = Math.abs(ref.data[o + 2] - got.data[o + 2]);
            absSum += dr + dg + db;
            if (dr > tol || dg > tol || db > tol) over++;
            const rk = (ref.data[o] << 16) | (ref.data[o + 1] << 8) | ref.data[o + 2];
            const gk = (got.data[o] << 16) | (got.data[o + 1] << 8) | got.data[o + 2];
            refHist.set(rk, (refHist.get(rk) || 0) + 1);
            gotHist.set(gk, (gotHist.get(gk) || 0) + 1);
        }
        const modal = (hist) => {
            let bestKey = 0;
            let best = -1;
            for (const [k, v] of hist) {
                if (v > best) { best = v; bestKey = k; }
            }
            return bestKey;
        };
        const refModal = modal(refHist);
        const gotModal = modal(gotHist);
        let refCov = 0;
        let gotCov = 0;
        for (let p = 0; p < n; p++) {
            const o = p * 4;
            const rk = (ref.data[o] << 16) | (ref.data[o + 1] << 8) | ref.data[o + 2];
            const gk = (got.data[o] << 16) | (got.data[o + 1] << 8) | got.data[o + 2];
            if (rk !== refModal) refCov++;
            if (gk !== gotModal) gotCov++;
        }
        rows.push({
            frame: i,
            mae: absSum / (n * 3),
            pct_over_tol: over / n,
            coverage_ref: refCov / n,
            coverage_got: gotCov / n,
        });
    }
    const mean = (key) => rows.reduce((s, r) => s + r[key], 0) / Math.max(1, rows.length);
    const mae = mean('mae');
    const pct = mean('pct_over_tol');
    const covDelta = mean('coverage_ref') - mean('coverage_got');
    const gates = [
        { name: 'agreement', pass: mae <= maeMax && pct <= tolShareMax, detail: `mae ${mae.toFixed(4)} (limit ${maeMax}), pct_over_tol ${pct.toFixed(5)} (limit ${tolShareMax})` },
        { name: 'coverage-agreement', pass: Math.abs(covDelta) <= 0.05, detail: `mean |delta| ${Math.abs(covDelta).toFixed(5)} (limit 0.05)` },
    ];
    return { rows, gates, pass: gates.every((g) => g.pass) };
}

function runVerify(refDir, gotDir, frames, outDir) {
    const exe = findExecutable('s2l-verify');
    if (!exe) return null;
    const reportJson = path.join(outDir, 'report.json');
    const reportMd = path.join(outDir, 'report.md');
    const result = spawnSync(exe, [
        'compare',
        '--ref', refDir,
        '--got', gotDir,
        '--frames', String(frames),
        '--json', reportJson,
        '--markdown', reportMd,
    ], { encoding: 'utf8' });
    return {
        exe,
        status: result.status,
        stdout: result.stdout,
        stderr: result.stderr,
        reportJson,
        reportMd,
    };
}

function readTraceSlice(tracePath, start, count) {
    const fd = fs.openSync(tracePath, 'r');
    const chunk = Buffer.alloc(1 << 20);
    let carry = '';
    const lines = [];
    let position = 0;
    try {
        while (lines.length < start + count) {
            const bytes = fs.readSync(fd, chunk, 0, chunk.length, position);
            if (bytes <= 0) break;
            position += bytes;
            const text = carry + chunk.toString('utf8', 0, bytes);
            const parts = text.split('\n');
            carry = parts.pop();
            for (const part of parts) {
                if (part.trim().length > 0) lines.push(part);
                if (lines.length >= start + count) break;
            }
        }
        if (carry.trim().length > 0 && lines.length < start + count) lines.push(carry);
    } finally {
        fs.closeSync(fd);
    }
    const slice = [];
    for (let i = 0; i < count && start + i < lines.length; i++) {
        const raw = JSON.parse(lines[start + i]);
        raw.frame = i;
        if (Array.isArray(raw.targets)) {
            for (const target of raw.targets) {
                delete target.variables;
                delete target.lists;
            }
        }
        delete raw.threads;
        delete raw.sounds;
        slice.push(JSON.stringify(raw));
    }
    return slice;
}

const opts = parseArgs(process.argv.slice(2));
const projectName = path.basename(opts.project).replace(/[^A-Za-z0-9_.-]/g, '_') || 'project';
const port = opts.port || await freePort();
await fsp.mkdir(opts.out, { recursive: true });

let traceText = null;
let traceUrl;
let nativeTracePath = opts.trace;
if (opts.trace) {
    const slice = readTraceSlice(opts.trace, opts.start, opts.frames);
    traceText = slice.join('\n');
    const slicePath = path.join(opts.out, 'trace_slice.jsonl');
    await fsp.writeFile(slicePath, traceText + '\n');
    traceUrl = `/verifydata/${path.basename(slicePath)}`;
    nativeTracePath = slicePath;
}

// Without a trace the native host runs the same project live, so the gate
// compares two live engines frame for frame.
const nativeDir = path.join(opts.out, 'native');
await fsp.rm(nativeDir, { recursive: true, force: true });
const native = renderNative({ ...opts, trace: nativeTracePath }, nativeDir);
if (!native.ok) {
    console.error(`verify: native render failed: ${native.reason}`);
    process.exit(2);
}

const server = startServer(port, projectName, opts.project, opts.out);
let browserResult;
try {
    await server.ready;
    console.log(`server: http://127.0.0.1:${port}/web/index.html  project=/projects/${projectName}/`);
    browserResult = await captureBrowser(opts, port, projectName, traceUrl);
} finally {
    server.child.kill();
}

let exitCode = 0;
// A run that stops short of the requested frames never proves the gate: a
// crashed or stalled engine must fail the check, not pass on fewer frames.
if (browserResult.frames.length < opts.frames) {
    console.error(`verify: only ${browserResult.frames.length} of ${opts.frames} frames were produced`);
    exitCode = 1;
}
const summary = {
    project: opts.project,
    trace: opts.trace,
    framesRequested: opts.frames,
    frames: browserResult.frames.length,
    browser: browserResult.stats,
    pageErrors: browserResult.pageErrors,
    consoleErrors: browserResult.consoleErrors,
};
if (browserResult.pageErrors.length > 0) {
    console.error('page errors:', browserResult.pageErrors.join('\n'));
    exitCode = 1;
}
{
    const refDir = nativeDir;
    const gotDir = path.join(opts.out, 'browser');
    const verify = runVerify(refDir, gotDir, browserResult.frames.length, opts.out);
    if (verify) {
        console.log(verify.stdout);
        if (verify.stderr) console.error(verify.stderr);
        summary.verify = {
            exe: verify.exe,
            status: verify.status,
            reportJson: verify.reportJson,
            reportMd: verify.reportMd,
        };
        if (verify.status !== 0) exitCode = 1;
    } else {
        const js = await compareInJs(refDir, gotDir, browserResult.frames.length);
        for (const gate of js.gates) {
            console.log(`${gate.pass ? 'PASS' : 'FAIL'} ${gate.name}: ${gate.detail}`);
        }
        summary.verify = { exe: null, js };
        if (!js.pass) exitCode = 1;
    }
}
await fsp.writeFile(path.join(opts.out, 'summary.json'), JSON.stringify(summary, null, 2));
console.log(`out: ${opts.out}`);
process.exit(exitCode);
