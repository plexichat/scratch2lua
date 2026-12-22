#!/usr/bin/env node
/*
 * Browser host smoke test: loads the player in headless Chromium, runs the
 * scripted demo through the page's own input wiring (real keyboard and mouse
 * events), and asserts the observable behaviour:
 *   - the stage is not blank and the pen layer paints;
 *   - a say bubble appears in the frame data;
 *   - mouse movement moves the sprite that follows it;
 *   - a key down reaches the engine and a click is consumed exactly once.
 *
 *   node web/tools/smoke.mjs [--out DIR] [--keep-open]
 */

import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import net from 'node:net';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..');
const require = createRequire(import.meta.url);

function loadModule(name) {
    const candidates = [
        process.env.S2L_NODE_MODULES && path.join(process.env.S2L_NODE_MODULES, name),
        name,
        path.join(repoRoot, 'node_modules', name),
        path.join(os.homedir(), '.capy', 'work', 'ref', 'refcap-warp', 'node_modules', name),
    ].filter(Boolean);
    for (const candidate of candidates) {
        try {
            return require(candidate);
        } catch (_) { /* next */ }
    }
    throw new Error(`cannot load ${name}; set S2L_NODE_MODULES or install it`);
}

function parseArgs(argv) {
    const opts = { out: path.join(os.homedir(), '.capy', 'work', 'scra30', 'smoke'), port: 0 };
    for (let i = 0; i < argv.length; i++) {
        if (argv[i] === '--out') opts.out = path.resolve(argv[++i]);
        else if (argv[i] === '--port') opts.port = Number(argv[++i]);
        else if (argv[i] === '--help' || argv[i] === '-h') {
            console.log('usage: node web/tools/smoke.mjs [--out DIR] [--port N]');
            process.exit(0);
        }
    }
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

function startServer(port) {
    const child = spawn(process.execPath, [path.join(repoRoot, 'web', 'serve.mjs'), '--port', String(port)], {
        stdio: ['ignore', 'pipe', 'pipe'],
    });
    let log = '';
    const ready = new Promise((resolve, reject) => {
        child.stdout.on('data', (chunk) => {
            log += chunk.toString();
            if (log.includes('scratch2lua player:')) resolve();
        });
        child.stderr.on('data', (chunk) => { log += chunk.toString(); });
        child.on('exit', (code) => reject(new Error(`server exited ${code}: ${log}`)));
        setTimeout(() => reject(new Error(`server start timeout: ${log}`)), 15000);
    });
    return { child, ready };
}

const opts = parseArgs(process.argv.slice(2));
await fsp.mkdir(opts.out, { recursive: true });
const port = opts.port || await freePort();
const { chromium } = loadModule('playwright');
const server = startServer(port);
const checks = [];
function check(name, pass, detail) {
    checks.push({ name, pass: !!pass, detail });
    console.log(`${pass ? 'PASS' : 'FAIL'} ${name}: ${detail}`);
}

let browser = null;
try {
    await server.ready;
    browser = await chromium.launch({
        headless: true,
        channel: 'chromium',
        args: ['--mute-audio', '--disable-dev-shm-usage', '--disable-background-timer-throttling'],
        timeout: 120000,
    });
    const context = await browser.newContext({ viewport: { width: 1100, height: 820 }, bypassCSP: true });
    const page = await context.newPage();
    page.setDefaultTimeout(120000);
    const pageErrors = [];
    // The player probes a fixed set of wasm module paths; a 404 there is the
    // documented "no runtime yet" answer, not an error. Every other failed
    // request is.
    const wasmProbe404 = [];
    page.on('pageerror', (err) => pageErrors.push(String(err && err.stack ? err.stack : err)));
    page.on('response', (response) => {
        if (response.status() !== 404) return;
        const url = response.url();
        const pathname = new URL(url).pathname;
        if (/^\/wasm\/[A-Za-z0-9_.-]+\.m?js$/.test(pathname)) wasmProbe404.push(url);
        else pageErrors.push(`404 ${url}`);
    });
    page.on('console', (msg) => {
        if (msg.type() !== 'error') return;
        const text = msg.text();
        if (/Failed to load resource: the server responded with a status of 404/.test(text)) return;
        pageErrors.push(`console: ${text}`);
    });

    await page.goto(`http://127.0.0.1:${port}/web/index.html?autoplay=0`, { waitUntil: 'load' });
    await page.evaluate(() => window.__player.ready);
    const stats = await page.evaluate(() => window.__player.getStats());
    check('demo loads', stats.error === null, `engine=${stats.engine} project=${stats.project}`);

    // Green flag: run a batch of frames off the rAF clock. Steps are awaited
    // because the wasm engine's step is asynchronous (JSPI).
    const first = await page.evaluate(async () => {
        await window.__player.start();
        window.__player.stop();
        await window.__player.reset();
        const frames = [];
        for (let i = 0; i < 10; i++) {
            const f = await window.__player.stepFrame();
            frames.push(f ? { frame: f.frame, pen: f.penOps.length, targets: f.targets.length } : null);
        }
        return frames;
    });
    check('frames step', first.every((f) => f !== null) && first[9].frame === 9,
        `frames ${first.map((f) => f && f.frame).join(',')}`);
    check('pen ops emitted', first.reduce((n, f) => n + (f ? f.pen : 0), 0) >= 8,
        `${first.reduce((n, f) => n + (f ? f.pen : 0), 0)} pen ops in 10 frames`);

    const bubble = await page.evaluate(() => {
        const f = window.__player.getFrame();
        return f.targets.map((t) => ({ name: t.name, say: t.say })).filter((t) => t.say);
    });
    check('say bubble present', bubble.length > 0, JSON.stringify(bubble));

    // Canvas is not blank and the pen painted coloured pixels.
    const pixels = await page.evaluate(() => {
        const canvas = window.__player.canvas;
        const ctx = canvas.getContext('2d');
        const data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
        const colours = new Set();
        let nonWhite = 0;
        for (let i = 0; i < data.length; i += 4 * 7) {
            const key = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2];
            colours.add(key);
            if (key !== 0xffffff) nonWhite++;
        }
        return { unique: colours.size, nonWhite };
    });
    check('stage drawn', pixels.unique >= 12 && pixels.nonWhite > 200,
        `${pixels.unique} colours, ${pixels.nonWhite} non-white samples`);

    // Mouse: move the pointer over the stage and confirm the follower moves.
    const box = await page.locator('#stage').boundingBox();
    await page.mouse.move(box.x + box.width * 0.25, box.y + box.height * 0.75);
    const leftX = await page.evaluate(async () => {
        await window.__player.stepFrame();
        const t = window.__player.getFrame().targets.find((t) => t.name === 'Mover');
        return t ? t.x : null;
    });
    await page.mouse.move(box.x + box.width * 0.75, box.y + box.height * 0.75);
    const rightX = await page.evaluate(async () => {
        await window.__player.stepFrame();
        const t = window.__player.getFrame().targets.find((t) => t.name === 'Mover');
        return t ? t.x : null;
    });
    check('mouse drives sprite', leftX !== null && rightX !== null && Math.abs(rightX - leftX) > 50,
        `x ${leftX} -> ${rightX}`);

    // Keyboard: hold a key and confirm the engine sees it as held.
    await page.keyboard.down('Space');
    const keyState = await page.evaluate(() => ({ keys: Array.from(window.__player.input.keys) }));
    await page.keyboard.up('Space');
    const keyUp = await page.evaluate(() => Array.from(window.__player.input.keys));
    check('key down reaches input', keyState.keys.includes('space'), JSON.stringify(keyState.keys));
    check('key up clears input', keyUp.length === 0, JSON.stringify(keyUp));

    // Click: one pointerdown produces exactly one click for the next step.
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
    const click = await page.evaluate(() => {
        const first = window.__player.input.snapshot().click;
        const second = window.__player.input.snapshot().click;
        return { first, second };
    });
    check('click consumed once', click.first === true && click.second === false,
        `first=${click.first} second=${click.second}`);

    // Frame loop: the rAF playback starts fresh and advances at the project's
    // rate (30 fps) on its own.
    const loop = await page.evaluate(async () => {
        await window.__player.start();
        const t0 = performance.now();
        await new Promise((resolve) => setTimeout(resolve, 1000));
        const stats = window.__player.getStats();
        window.__player.stop();
        return { frames: stats.frameCount, ms: performance.now() - t0 };
    });
    const fps = (loop.frames / loop.ms) * 1000;
    check('rAF loop runs at 30 fps', fps > 22 && fps < 40, `${fps.toFixed(1)} fps over ${loop.ms.toFixed(0)} ms`);

    await page.screenshot({ path: path.join(opts.out, 'smoke.png') });
    const stage = await page.evaluate(() => window.__player.canvas.toDataURL('image/png'));
    fs.writeFileSync(path.join(opts.out, 'stage.png'), Buffer.from(stage.split(',')[1], 'base64'));
    check('no page errors', pageErrors.length === 0, pageErrors.join(' | ') || 'none');
    if (wasmProbe404.length > 0) {
        console.log(`note: ${wasmProbe404.length} wasm module probe(s) returned 404 (no runtime in the tree yet)`);
    }
} finally {
    if (browser) await browser.close();
    server.child.kill();
}

const failed = checks.filter((c) => !c.pass);
await fsp.writeFile(path.join(opts.out, 'smoke.json'), JSON.stringify({ checks, pass: failed.length === 0 }, null, 2));
console.log(`out: ${opts.out}`);
process.exit(failed.length === 0 ? 0 : 1);
