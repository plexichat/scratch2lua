/*
 * Headless browser frame-time probe: loads a decompiled project in the real
 * player (wasm engine + canvas renderer) inside headless Chrome driven over
 * the DevTools protocol, and reports per-frame milliseconds for
 *   - fullStepRenderMs: engine step + normalisation + render, as the player runs
 *   - engineStepMs:     engine step + normalisation only
 *   - renderMs:         renderer.render() over collected frames, no flush
 *   - renderFlushMs:    renderer.render() plus a 1x1 getImageData flush, so the
 *                       canvas raster cost is inside the measurement
 *
 *   node web/tools/browser-time.mjs --project DIR [--frames N] [--warm N] [--chrome PATH]
 *
 * Needs only a Chrome/Chromium binary (no playwright): it talks CDP over the
 * WebSocket global built into node 22+.
 */

import path from 'node:path';
import os from 'node:os';
import fsp from 'node:fs/promises';
import { spawn } from 'node:child_process';

const repoRoot = path.resolve(import.meta.dirname, '..', '..');
const opts = { project: null, frames: 60, warm: 10, chrome: null, port: 0 };
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--project') opts.project = argv[++i];
    else if (arg === '--frames') opts.frames = Number(argv[++i]);
    else if (arg === '--warm') opts.warm = Number(argv[++i]);
    else if (arg === '--chrome') opts.chrome = argv[++i];
    else if (arg === '--port') opts.port = Number(argv[++i]);
    else if (arg === '--help' || arg === '-h') {
        console.log('usage: node web/tools/browser-time.mjs --project DIR [--frames N] [--warm N] [--chrome PATH]');
        process.exit(0);
    }
}
if (!opts.project) {
    console.error('browser-time: --project DIR is required');
    process.exit(2);
}
opts.project = path.resolve(opts.project);

const chromePath = opts.chrome || process.env.CHROME || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const port = opts.port || 39200 + (process.pid % 400);
const name = 'project';

async function startServer() {
    const child = spawn(process.execPath, [
        path.join(repoRoot, 'web', 'serve.mjs'),
        '--port', String(port),
        '--project', `${name}=${opts.project}`,
    ], { stdio: ['ignore', 'pipe', 'pipe'] });
    await new Promise((resolve, reject) => {
        let log = '';
        const onData = (c) => {
            log += c;
            if (log.includes('scratch2lua player:')) resolve();
        };
        child.stdout.on('data', onData);
        child.stderr.on('data', onData);
        setTimeout(() => reject(new Error(`server start timeout: ${log}`)), 15000);
    });
    return child;
}

async function startChrome() {
    const userDir = path.join(os.tmpdir(), `s2l-chrome-${process.pid}`);
    const child = spawn(chromePath, [
        '--headless=new', '--remote-debugging-port=0', `--user-data-dir=${userDir}`,
        '--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--disable-gpu-sandbox',
        '--ignore-gpu-blocklist', '--disable-dev-shm-usage', '--mute-audio', '--no-first-run',
        '--disable-background-timer-throttling', '--disable-renderer-backgrounding',
        '--disable-backgrounding-occluded-windows', '--window-size=1100,820', 'about:blank',
    ], { stdio: ['ignore', 'pipe', 'pipe'] });
    const wsUrl = await new Promise((resolve, reject) => {
        let buf = '';
        const onData = (c) => {
            buf += c;
            const m = buf.match(/DevTools listening on (ws:\/\/\S+)/);
            if (m) resolve(m[1]);
        };
        child.stderr.on('data', onData);
        child.stdout.on('data', onData);
        setTimeout(() => reject(new Error(`chrome start timeout: ${buf.slice(-400)}`)), 30000);
    });
    return { child, wsUrl, userDir };
}

function connect(wsUrl) {
    const ws = new WebSocket(wsUrl);
    let nextId = 1;
    const pending = new Map();
    ws.addEventListener('message', (ev) => {
        const msg = JSON.parse(ev.data);
        if (msg.id && pending.has(msg.id)) {
            pending.get(msg.id)(msg);
            pending.delete(msg.id);
        }
    });
    const send = (method, params = {}) => new Promise((resolve) => {
        const id = nextId++;
        pending.set(id, resolve);
        ws.send(JSON.stringify({ id, method, params }));
    });
    const ready = new Promise((resolve) => ws.addEventListener('open', resolve));
    return { ws, send, ready };
}

const server = await startServer();
const chrome = await startChrome();
let exitCode = 0;
try {
    const httpBase = chrome.wsUrl.replace('ws://', 'http://').replace(/\/devtools\/browser\/.*/, '');
    const target = await (await fetch(`${httpBase}/json/new?${encodeURIComponent('about:blank')}`, { method: 'PUT' })).json();
    const cdp = connect(target.webSocketDebuggerUrl);
    await cdp.ready;
    const evaluate = async (expression) => {
        const res = await cdp.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
        if (res.result?.exceptionDetails) {
            throw new Error(JSON.stringify(res.result.exceptionDetails).slice(0, 800));
        }
        return res.result?.result?.value;
    };
    await cdp.send('Page.enable');
    await cdp.send('Page.navigate', { url: `http://127.0.0.1:${port}/web/index.html?blank=1` });
    await new Promise((r) => setTimeout(r, 1500));
    await evaluate('window.__player.ready');
    const loaded = await evaluate(`window.__player.loadProjectUrl('/projects/${name}/', { name: 'project' })`);
    if (!loaded) throw new Error(`project failed to load: ${JSON.stringify(await evaluate('window.__player.getStats()'))}`);
    const result = await evaluate(`(async () => {
        const p = window.__player, frames = ${opts.frames}, warm = ${opts.warm};
        const renderer = p.getRenderer();
        await p.runFrames(warm);
        const list = [];
        for (let i = 0; i < frames; i++) { await p.stepFrame(null); list.push(p.getFrame()); }
        const t0 = performance.now();
        await p.runFrames(frames);
        const full = (performance.now() - t0) / frames;
        const ctx = p.canvas.getContext('2d');
        const rt = [], fl = [];
        for (const f of list) { const a = performance.now(); renderer.render(f); rt.push(performance.now() - a); }
        for (const f of list) { const a = performance.now(); renderer.render(f); ctx.getImageData(0, 0, 1, 1); fl.push(performance.now() - a); }
        const st = [];
        const eng = p.getEngine();
        for (let i = 0; i < frames; i++) { const a = performance.now(); await eng.asyncStep(null); st.push(performance.now() - a); }
        const mean = (a) => a.reduce((x, y) => x + y, 0) / a.length;
        return {
            engine: p.getStats().engine,
            fullStepRenderMs: +full.toFixed(3),
            engineStepMs: +mean(st).toFixed(3),
            renderMs: +mean(rt).toFixed(3),
            renderFlushMs: +mean(fl).toFixed(3),
            targets: list[0].targets.length,
            penOps: list[0].penOps.length,
            frame: p.getFrame()?.frame,
        };
    })()`);
    console.log(JSON.stringify(result));
    cdp.ws.close();
} catch (err) {
    console.error(`browser-time: ${err && err.message ? err.message : err}`);
    exitCode = 1;
} finally {
    chrome.child.kill();
    server.kill();
    await fsp.rm(chrome.userDir, { recursive: true, force: true }).catch(() => {});
}
process.exit(exitCode);
