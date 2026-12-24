#!/usr/bin/env node
/*
 * Reference frame capture for scratch2lua: runs upstream scratch-vm inside a
 * headless Chromium page and writes the stage canvas plus a per-frame trace.
 *
 *   node capture.mjs --project game.sb3 --frames 60 --out out/game
 *
 * Output:
 *   <out>/frames/ref_0000.png ... one PNG per frame, the stage canvas exactly
 *                                 as scratch-render drew it (480x360)
 *   <out>/trace.jsonl            docs/SPEC.md 4.1 plus the host fields from
 *                                 src/host/host_engine.h (pen, sounds, threads)
 *   <out>/meta.json              versions, canvas size, timings, counts, flags
 *
 * Determinism: virtual Date.now/performance.now advancing 1000/fps per frame,
 * the SPEC 4 LCG for Math.random, a virtual setTimeout queue, exactly one
 * vm.runtime._step() per frame and vm.greenFlag() before frame 0. No wall
 * clock is read by the simulation and no audio device is opened.
 */

import fs from 'node:fs';
import fsp from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {fileURLToPath} from 'node:url';

import {chromium} from 'playwright';

import {closeBrowser, closeServer} from './teardown.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PAGE_DIR = path.join(HERE, 'page');

const USAGE = `usage: node capture.mjs --project FILE.sb3 --frames N --out DIR
                        [--fps 30] [--start-at 0] [--seed 0] [--warp-budget N]
                        [--vm-root DIR] [--auto-answer TEXT] [--headful] [--quiet]

  --project FILE     .sb3 (or project.json) to run
  --frames N         frames to capture (after --start-at)
  --out DIR          output directory (frames/, trace.jsonl, meta.json)
  --fps N            frame rate of the virtual clock (default 30)
  --start-at F       first frame index to write; earlier frames still run
  --seed N           SPEC 4 LCG seed (default 0)
  --warp-budget N    block-execution cap per warp thread per frame (default
                     50000000); exceeding it aborts the capture with the
                     offending thread named in the error
  --vm-root DIR      directory containing scratch-vm/scratch-render (default:
                     $REF_VM_ROOT, ~/.capy/work/ref/node_modules, ./node_modules)
  --auto-answer TEXT answers ask-and-wait immediately with TEXT
  --headful          run a visible browser (debugging only)
`;

function die (message) {
    process.stderr.write(`ref-capture: ${message}\n`);
    process.exit(1);
}

function expandHome (file) {
    if (!file) return file;
    if (file === '~') return os.homedir();
    if (file.startsWith('~/') || file.startsWith('~' + path.sep)) {
        return path.join(os.homedir(), file.slice(2));
    }
    // git-bash/MSYS paths: /c/Users/... -> C:\Users\...
    if (process.platform === 'win32') {
        const match = /^\/([a-zA-Z])\/(.*)$/.exec(file);
        if (match) {
            return `${match[1].toUpperCase()}:${path.sep}${match[2].replace(/\//g, path.sep)}`;
        }
    }
    return file;
}

function parseArgs (argv) {
    const opts = {
        project: null,
        frames: 60,
        out: null,
        fps: 30,
        startAt: 0,
        seed: 0,
        vmRoot: null,
        autoAnswer: null,
        warpBudget: 50000000,
        headful: false,
        quiet: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const need = () => {
            if (i + 1 >= argv.length) die(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--project': opts.project = expandHome(need()); break;
        case '--frames': opts.frames = Number(need()); break;
        case '--out': opts.out = expandHome(need()); break;
        case '--fps': opts.fps = Number(need()); break;
        case '--start-at': opts.startAt = Number(need()); break;
        case '--seed': opts.seed = Number(need()); break;
        case '--warp-budget': opts.warpBudget = Number(need()); break;
        case '--vm-root': opts.vmRoot = expandHome(need()); break;
        case '--auto-answer': opts.autoAnswer = need(); break;
        case '--headful': opts.headful = true; break;
        case '--quiet': opts.quiet = true; break;
        case '--help': case '-h': process.stdout.write(USAGE); process.exit(0); break;
        default: die(`unknown option ${arg}`);
        }
    }
    if (!opts.project) die('--project is required');
    if (!opts.out) die('--out is required');
    if (!fs.existsSync(opts.project)) die(`project not found: ${opts.project}`);
    if (!Number.isInteger(opts.frames) || opts.frames <= 0) die('--frames must be a positive integer');
    if (!Number.isInteger(opts.startAt) || opts.startAt < 0) die('--start-at must be a non-negative integer');
    if (!Number.isFinite(opts.fps) || opts.fps <= 0) die('--fps must be positive');
    if (!Number.isFinite(opts.seed)) die('--seed must be a number');
    if (!Number.isFinite(opts.warpBudget) || opts.warpBudget <= 0) die('--warp-budget must be a positive number');
    return opts;
}

function readPackage (dir, name) {
    const file = path.join(dir, name, 'package.json');
    try {
        return JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch (err) {
        return null;
    }
}

function findVmRoot (explicit) {
    const candidates = [];
    if (explicit) candidates.push(explicit);
    if (process.env.REF_VM_ROOT) candidates.push(process.env.REF_VM_ROOT);
    candidates.push(path.join(os.homedir(), '.capy', 'work', 'ref', 'node_modules'));
    candidates.push(path.join(HERE, 'node_modules'));
    candidates.push(path.join(process.cwd(), 'node_modules'));
    for (const candidate of candidates) {
        const vm = path.join(candidate, 'scratch-vm', 'dist', 'web', 'scratch-vm.js');
        const render = path.join(candidate, 'scratch-render', 'dist', 'web', 'scratch-render.js');
        if (fs.existsSync(vm) && fs.existsSync(render)) return candidate;
    }
    throw new Error('scratch-vm/scratch-render not found; pass --vm-root or set REF_VM_ROOT ' +
        '(expected <root>/scratch-vm/dist/web/scratch-vm.js)');
}

const MIME = {
    '.html': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.png': 'image/png',
    '.sb3': 'application/octet-stream'
};

function startServer ({vmRoot, projectFile}) {
    const vendor = {
        '/vendor/scratch-vm.js': path.join(vmRoot, 'scratch-vm', 'dist', 'web', 'scratch-vm.js'),
        '/vendor/scratch-render.js': path.join(vmRoot, 'scratch-render', 'dist', 'web', 'scratch-render.js'),
        '/vendor/scratch-storage.js': path.join(vmRoot, 'scratch-storage', 'dist', 'web', 'scratch-storage.js'),
        // Bitmap costumes with bitmapResolution != 1 need the V2 adapter from
        // scratch-svg-renderer (scratch-vm rejects them without it).
        '/vendor/scratch-svg-renderer.js': path.join(vmRoot, 'scratch-svg-renderer', 'dist', 'web', 'scratch-svg-renderer.js')
    };
    for (const [route, file] of Object.entries(vendor)) {
        if (!fs.existsSync(file)) throw new Error(`missing ${route} source: ${file}`);
    }
    const pageFiles = {
        '/': path.join(PAGE_DIR, 'index.html'),
        '/index.html': path.join(PAGE_DIR, 'index.html'),
        '/page/ref-capture.js': path.join(PAGE_DIR, 'ref-capture.js')
    };

    const server = http.createServer((req, res) => {
        const url = new URL(req.url, 'http://127.0.0.1');
        const route = url.pathname;
        const send = (file, status = 200) => {
            if (!fs.existsSync(file)) {
                res.writeHead(404, {'content-type': 'text/plain'});
                res.end('not found');
                return;
            }
            const stat = fs.statSync(file);
            res.writeHead(status, {
                'content-type': MIME[path.extname(file).toLowerCase()] || 'application/octet-stream',
                'content-length': stat.size,
                'cache-control': 'no-store'
            });
            if (req.method === 'HEAD') {
                res.end();
                return;
            }
            fs.createReadStream(file).pipe(res);
        };
        if (route === '/project.sb3') {
            send(projectFile);
            return;
        }
        if (vendor[route]) {
            send(vendor[route]);
            return;
        }
        if (pageFiles[route]) {
            send(pageFiles[route]);
            return;
        }
        res.writeHead(404, {'content-type': 'text/plain'});
        res.end('not found');
    });

    return new Promise((resolve, reject) => {
        server.on('error', reject);
        server.listen(0, '127.0.0.1', () => {
            const {port} = server.address();
            resolve({server, port, url: `http://127.0.0.1:${port}`});
        });
    });
}

const LAUNCH_FLAGS = [
    '--use-gl=angle',
    '--use-angle=swiftshader',
    '--enable-unsafe-swiftshader',
    '--disable-gpu-sandbox',
    '--ignore-gpu-blocklist',
    '--enable-webgl',
    '--disable-dev-shm-usage',
    '--mute-audio',
    '--autoplay-policy=no-user-gesture-required',
    '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding',
    '--disable-backgrounding-occluded-windows',
    '--force-color-profile=srgb',
    '--disable-lcd-text',
    '--hide-scrollbars'
];

function pngSize (buffer) {
    if (buffer.length < 24) return null;
    if (buffer.readUInt32BE(0) !== 0x89504e47 || buffer.readUInt32BE(4) !== 0x0d0a1a0a) return null;
    if (buffer.toString('ascii', 12, 16) !== 'IHDR') return null;
    return {width: buffer.readUInt32BE(16), height: buffer.readUInt32BE(20)};
}

function sha256 (buffer) {
    return crypto.createHash('sha256').update(buffer).digest('hex');
}

async function capture (opts) {
    const vmRoot = findVmRoot(opts.vmRoot);
    const project = readPackage(vmRoot, 'scratch-vm');
    const render = readPackage(vmRoot, 'scratch-render');
    const storage = readPackage(vmRoot, 'scratch-storage');
    const svgRenderer = readPackage(vmRoot, 'scratch-svg-renderer');

    const outDir = path.resolve(opts.out);
    const framesDir = path.join(outDir, 'frames');
    await fsp.rm(framesDir, {recursive: true, force: true});
    await fsp.mkdir(framesDir, {recursive: true});

    const projectBuffer = await fsp.readFile(opts.project);
    const server = await startServer({vmRoot, projectFile: opts.project});
    const pageErrors = [];
    const consoleMessages = [];
    let browserServer = null;
    let browser = null;

    const wallStarted = Date.now();
    try {
        browserServer = await chromium.launchServer({
            headless: !opts.headful,
            channel: 'chromium',
            args: LAUNCH_FLAGS,
            timeout: 120000
        });
        browser = await chromium.connect(browserServer.wsEndpoint());
        const browserVersion = browser.version();
        const context = await browser.newContext({
            viewport: {width: 480, height: 360},
            deviceScaleFactor: 1,
            bypassCSP: true
        });
        const page = await context.newPage();
        page.setDefaultTimeout(600000);
        page.on('pageerror', error => {
            pageErrors.push(String(error && error.stack ? error.stack : error));
        });
        page.on('console', message => {
            const text = `${message.type()}: ${message.text()}`;
            consoleMessages.push(text);
            if (!opts.quiet && message.type() === 'error') process.stderr.write(`page console ${text}\n`);
        });

        await page.goto(`${server.url}/`, {waitUntil: 'load', timeout: 120000});
        await page.waitForFunction('typeof window.__refCapture === "object"', null, {timeout: 120000});

        const initInfo = await page.evaluate(async options => {
            return await window.__refCapture.init(options);
        }, {
            fps: opts.fps,
            seed: opts.seed,
            projectUrl: '/project.sb3',
            autoAnswer: opts.autoAnswer === null ? '' : opts.autoAnswer,
            warpBudget: opts.warpBudget
        });
        if (!initInfo.gl || !initInfo.gl.version || initInfo.gl.contextLost) {
            throw new Error(`WebGL did not initialise: ${JSON.stringify(initInfo.gl)}`);
        }

        const stepTimes = [];
        const penCounts = [];
        const soundCounts = [];
        const threadCounts = [];
        const cloneCounts = [];
        const sizes = new Set();
        // Streamed per frame: mast3d's trace lines run ~1 MB each, and
        // accumulating them blows V8's max string length on long runs.
        const traceStream = fs.createWriteStream(path.join(outDir, 'trace.jsonl'));
        const lastFrame = opts.startAt + opts.frames;
        let written = 0;

        for (let frame = 0; frame < lastFrame; frame++) {
            const result = await page.evaluate(async f => {
                const out = await window.__refCapture.step(f);
                return out;
            }, frame);
            if (pageErrors.length > 0) {
                throw new Error(`page error during frame ${frame}: ${pageErrors.join('\n')}`);
            }
            if (!result.png) {
                throw new Error(`frame ${frame}: renderer produced no snapshot ` +
                    '(renderer.draw() did not run or the canvas was not readable)');
            }
            const base64 = result.png.slice(result.png.indexOf(',') + 1);
            const png = Buffer.from(base64, 'base64');
            const size = pngSize(png);
            if (!size) throw new Error(`frame ${frame}: snapshot is not a PNG`);
            if (size.width !== 480 || size.height !== 360) {
                throw new Error(`frame ${frame}: stage canvas is ${size.width}x${size.height}, expected 480x360`);
            }
            sizes.add(`${size.width}x${size.height}`);
            stepTimes.push(result.stepMs);
            penCounts.push(result.penOps);
            soundCounts.push(result.sounds);
            threadCounts.push(result.trace.threads.length);
            cloneCounts.push(result.trace.clones);

            if (frame >= opts.startAt) {
                await fsp.writeFile(path.join(framesDir, `ref_${String(frame).padStart(4, '0')}.png`), png);
                if (!traceStream.write(JSON.stringify(result.trace) + '\n')) {
                    await new Promise(resolve => traceStream.once('drain', resolve));
                }
                written++;
            }
        }

        const metaInfo = await page.evaluate(async () => await window.__refCapture.meta());

        await new Promise((resolve, reject) => {
            traceStream.end(resolve);
            traceStream.once('error', reject);
        });

        const sum = values => values.reduce((total, value) => total + value, 0);
        const mean = values => (values.length ? sum(values) / values.length : 0);
        const stepTotal = sum(stepTimes);
        const wallMs = Date.now() - wallStarted;

        const meta = {
            tool: 'src/host/tools/ref-capture/capture.mjs',
            created: new Date().toISOString(),
            project: {
                name: path.basename(opts.project).replace(/\.(sb3|json)$/i, ''),
                file: path.resolve(opts.project),
                bytes: projectBuffer.length,
                sha256: sha256(projectBuffer)
            },
            capture: {
                fps: opts.fps,
                frames: written,
                startAt: opts.startAt,
                seed: opts.seed,
                steps: lastFrame,
                loopMode: 'one-sequencer-pass-per-frame',
                warpSemantics: 'warp procedures run to completion per frame (TurboWarp-like); ' +
                    'hard cap of ' + opts.warpBudget + ' block executions per warp thread per ' +
                    'frame aborts the capture when exceeded',
                turboWarpFlags: 'is TurboWarp?=true, is compiled?=false',
                virtualDate: 'days since 2000 / current () read 2020-01-01T00:00:00Z (fixed base) ' +
                    'plus the frame virtual time',
                virtualClock: 'Date.now/performance.now advance 1000/fps per frame',
                random: 'SPEC 4 LCG 1664525/1013904223, seed ' + opts.seed,
                autoAnswer: opts.autoAnswer
            },
            versions: {
                node: process.version,
                playwright: readPackage(path.join(HERE, 'node_modules'), 'playwright')?.version ?? null,
                scratchVm: project ? project.version : null,
                scratchRender: render ? render.version : null,
                scratchStorage: storage ? storage.version : null,
                scratchSvgRenderer: svgRenderer ? svgRenderer.version : null,
                chromium: browserVersion
            },
            stage: {
                canvasWidth: initInfo.gl.canvasWidth,
                canvasHeight: initInfo.gl.canvasHeight,
                devicePixelRatio: initInfo.gl.devicePixelRatio,
                background: initInfo.gl.background,
                pngSizes: Array.from(sizes)
            },
            webgl: {
                version: initInfo.gl.version,
                shadingLanguageVersion: initInfo.gl.shadingLanguageVersion,
                vendor: initInfo.gl.vendor,
                renderer: initInfo.gl.renderer,
                maxTextureSize: initInfo.gl.maxTextureSize,
                contextLost: initInfo.gl.contextLost
            },
            browser: {
                headless: !opts.headful,
                launchFlags: LAUNCH_FLAGS
            },
            timing: {
                initMs: Number(initInfo.initMs.toFixed(2)),
                loadMs: Number(initInfo.loadMs.toFixed(2)),
                stepMsTotal: Number(stepTotal.toFixed(2)),
                stepMsMean: Number(mean(stepTimes).toFixed(3)),
                stepMsMax: Number(Math.max(...stepTimes).toFixed(3)),
                wallMsTotal: wallMs,
                wallMsPerFrame: Number((wallMs / Math.max(1, lastFrame)).toFixed(2))
            },
            counts: {
                penOpsTotal: sum(penCounts),
                penOpsPerFrameMean: Number(mean(penCounts).toFixed(2)),
                penOpsMax: penCounts.length ? Math.max(...penCounts) : 0,
                soundEventsTotal: sum(soundCounts),
                soundEventsPerFrameMean: Number(mean(soundCounts).toFixed(2)),
                unresolvedStamps: metaInfo.unresolvedStamps,
                threadsMax: threadCounts.length ? Math.max(...threadCounts) : 0,
                monitorThreads: metaInfo.monitorThreads,
                clonesMax: cloneCounts.length ? Math.max(...cloneCounts) : 0,
                targets: metaInfo.targets
            },
            pageErrors,
            consoleMessages: consoleMessages.slice(0, 50),
            notes: [
                'Pen operations are recorded from the renderer pen API in stage units, in call order.',
                'Line and dot ops carry "a", the alpha of penAttributes.color4f (1 opaque, 0 fully transparent); scratch-render premultiplies RGB by it.',
                'PenSkin.drawLine offsets endpoints by +0.5 when the pen diameter is 1 or 3 (Scratch 2 compatibility).',
                'Threads omit monitor threads; thread.target is the target name, thread.target_index its index in targets.',
                'Sounds are recorded at SoundBank.playSound; loops is 1 (core sound blocks never loop).'
            ]
        };
        await fsp.writeFile(path.join(outDir, 'meta.json'), JSON.stringify(meta, null, 2) + '\n');

        if (pageErrors.length > 0) throw new Error(`page errors:\n${pageErrors.join('\n')}`);

        return {meta, written, outDir};
    } finally {
        await closeBrowser(browser, browserServer);
        closeServer(server.server);
    }
}

async function main () {
    const opts = parseArgs(process.argv.slice(2));
    const started = Date.now();
    const {meta, written, outDir} = await capture(opts);
    if (!opts.quiet) {
        process.stdout.write(
            `${meta.project.name}: ${meta.capture.frames} frames ` +
            `(${meta.stage.pngSizes.join(',')}) in ${Date.now() - started} ms wall; ` +
            `step ${meta.timing.stepMsMean} ms/frame, pen ${meta.counts.penOpsTotal}, ` +
            `sounds ${meta.counts.soundEventsTotal}, ` +
            `webgl ${meta.webgl.renderer}\n` +
            `  -> ${path.join(outDir, 'frames')} (${meta.capture.frames} png), ` +
            `trace.jsonl (${written} lines), meta.json\n`);
    }
}

main().then(
    () => process.exit(0),
    error => {
        process.stderr.write(`ref-capture: ${error && error.stack ? error.stack : error}\n`);
        process.exit(1);
    }
);
