/*
 * Browser host for scratch2lua: loads a decompiled project, drives the
 * WebAssembly runtime at the project's frame rate, renders the stage to a
 * canvas and feeds keyboard/mouse input to the engine.
 */

import { StageRenderer } from './renderer.js';
import { InputState } from './input.js';
import {
    TraceEngine,
    DemoEngine,
    WasmEngine,
    loadWasmModule,
    createDemoProject,
} from './engine.js';
import {
    loadProject,
    fetchProjectFromUrl,
    projectFilesFromFileList,
    projectFilesFromDataTransfer,
    withStdlib,
    ProjectFiles,
} from './project.js';

const params = new URLSearchParams(location.search);
const canvas = document.getElementById('stage');
const stageWrap = document.getElementById('stage-wrap');
const flagButton = document.getElementById('btn-flag');
const stopButton = document.getElementById('btn-stop');
const openButton = document.getElementById('btn-open');
const demoButton = document.getElementById('btn-demo');
const fullscreenButton = document.getElementById('btn-fullscreen');
const fileInput = document.getElementById('project-input');
const projectNameEl = document.getElementById('project-name');
const engineBadgeEl = document.getElementById('engine-badge');
const statEl = document.getElementById('stats');
const statusEl = document.getElementById('status');
const dropOverlay = document.getElementById('drop-overlay');

const input = new InputState(canvas, 480, 360);

let renderer = null;
let engine = null;
let engineLabel = 'none';
let currentMeta = null;
let currentProjectName = '';
let playing = false;
let stepping = false;
let rafId = 0;
let lastRafTime = 0;
let accumulator = 0;
let frameCount = 0;
let lastFrame = null;
let loadError = null;
let wasmPromise = null;
let wasmInfo = null;
let pendingTraceText = null;
let frameTimes = [];
let tickInterval = 1000 / 30;
let lastStatsAt = 0;
let lastStatsText = '';

function setStatus(text, kind = 'info') {
    if (!text) {
        statusEl.hidden = true;
        statusEl.textContent = '';
        return;
    }
    statusEl.hidden = false;
    statusEl.textContent = text;
    statusEl.dataset.kind = kind;
}

function updateBadges() {
    projectNameEl.textContent = currentProjectName || 'no project';
    engineBadgeEl.textContent = engineLabel;
    engineBadgeEl.dataset.engine = engineLabel.split(' ')[0];
}

function updateStats(force = false) {
    const now = performance.now();
    if (!force && now - lastStatsAt < 100) return;
    lastStatsAt = now;
    const fpsTarget = currentMeta ? currentMeta.fps : 30;
    let realFps = fpsTarget;
    if (frameTimes.length >= 2) {
        const span = frameTimes[frameTimes.length - 1] - frameTimes[0];
        if (span > 0) realFps = ((frameTimes.length - 1) * 1000) / span;
    }
    const fpsText = playing ? `${realFps.toFixed(0)}/${fpsTarget} fps` : `${fpsTarget} fps`;
    const text = `frame ${frameCount} · ${fpsText}`;
    if (text !== lastStatsText) {
        lastStatsText = text;
        statEl.textContent = text;
    }
}

function getWasm() {
    if (!wasmPromise) {
        const explicit = params.get('wasm');
        wasmPromise = loadWasmModule(explicit || undefined).then((info) => {
            wasmInfo = info;
            return info;
        });
    }
    return wasmPromise;
}

function initialFrame(meta) {
    const targets = meta.targets.map((def) => ({
        name: def.name,
        clone: false,
        x: def.x,
        y: def.y,
        direction: def.direction,
        size: def.size,
        visible: def.visible,
        costume: (def.currentCostume ?? 0) + 1,
        volume: def.volume,
        say: null,
        sayKind: 0,
        ghost: 0,
        brightness: 0,
        saturation: 0,
        hue: 0,
        effectMask: 0,
    }));
    return {
        frame: 0,
        timer: 0,
        mouseX: 0,
        mouseY: 0,
        mouseDown: false,
        answer: '',
        cloneCount: 0,
        targets,
        penOps: [],
        penCumulative: false,
        sounds: [],
        threads: [],
    };
}

function renderCurrent() {
    if (!renderer || !currentMeta) return;
    renderer.render(lastFrame ?? initialFrame(currentMeta));
    updateStats();
}

async function loadProjectData(files, options = {}) {
    stopPlayback();
    setStatus(null);
    loadError = null;
    const parsed = await loadProject(files);
    const meta = parsed.meta;
    currentMeta = meta;
    currentProjectName = options.name || meta.name || 'project';

    renderer = new StageRenderer(canvas, meta);
    await renderer.loadAssets(parsed.assets);

    pendingTraceText = options.traceText ?? null;
    let newEngine = null;
    let label = '';
    if (options.traceText !== undefined && options.traceText !== null) {
        newEngine = new TraceEngine(options.traceText);
        label = 'trace';
    } else {
        const wasm = await getWasm();
        if (wasm) {
            const fullFiles = await withStdlib(files);
            newEngine = new WasmEngine(wasm.module, fullFiles, {
                fps: meta.fps,
                seed: Number(params.get('seed') ?? 0),
            });
            await newEngine.open();
            label = 'wasm';
        } else if (options.demo === true) {
            newEngine = new DemoEngine();
            await newEngine.open();
            label = 'stub';
        } else {
            throw new Error('WebAssembly runtime not found (wasm/): cannot run this project yet. ' +
                'Pass ?trace=<trace.jsonl> to replay a recorded trace, or open the built-in demo.');
        }
    }
    if (engine && engine !== newEngine) engine.close();
    engine = newEngine;
    engineLabel = label;
    frameCount = 0;
    lastFrame = null;
    accumulator = 0;
    frameTimes = [];
    updateBadges();

    if (meta.fps && meta.fps > 0) {
        // Frame interval follows the project's declared rate.
        tickInterval = 1000 / meta.fps;
    }
    renderCurrent();
}

function inputForStep(override) {
    const snap = input.snapshot();
    if (!override) return snap;
    if (override.keys !== undefined) {
        snap.keys = Array.from(override.keys);
    }
    if (override.mouseX !== undefined) snap.mouseX = override.mouseX;
    if (override.mouseY !== undefined) snap.mouseY = override.mouseY;
    if (override.mouseDown !== undefined) snap.mouseDown = !!override.mouseDown;
    if (override.click !== undefined) snap.click = !!override.click;
    return snap;
}

/* One engine step. The wasm runtime's step is asynchronous (JSPI), the trace
 * and stub engines are synchronous; the player awaits either. */
async function stepEngine(override) {
    if (!engine) return null;
    const snapshot = inputForStep(override);
    return engine.asyncStep ? await engine.asyncStep(snapshot) : engine.step(snapshot);
}

async function stepFrame(override) {
    if (!engine) return null;
    const raw = await stepEngine(override);
    if (raw === null) {
        stopPlayback();
        return lastFrame;
    }
    presentFrame(raw);
    return raw;
}

function presentFrame(frame) {
    lastFrame = frame;
    frameCount = frame.frame !== undefined ? frame.frame + 1 : frameCount + 1;
    if (renderer) renderer.render(frame);
    updateStats();
}

async function startPlayback() {
    if (!engine) return;
    await engine.reset();
    if (renderer) renderer.resetPen();
    frameCount = 0;
    lastFrame = null;
    accumulator = 0;
    frameTimes = [];
    playing = true;
    flagButton.classList.add('active');
    stopButton.classList.remove('active');
    await stepFrame(null);
    frameTimes.push(performance.now());
    lastRafTime = 0;
    cancelAnimationFrame(rafId);
    rafId = requestAnimationFrame(rafLoop);
}

function stopPlayback() {
    playing = false;
    cancelAnimationFrame(rafId);
    rafId = 0;
    flagButton.classList.remove('active');
    stopButton.classList.add('active');
    updateStats(true);
}

/* The frame clock: one engine step at a time, started when the accumulator
 * owes a frame, so a slow step never queues work behind itself and the stage
 * keeps the last completed frame on screen (the way TurboWarp drops frames
 * rather than falling behind). */
function rafLoop(now) {
    if (!playing) return;
    rafId = requestAnimationFrame(rafLoop);
    // A slow first step (Mast 3D's load frame) can leave the first rAF
    // timestamp older than lastRafTime; never let elapsed go negative.
    const elapsed = lastRafTime > 0 ? Math.max(0, now - lastRafTime) : 0;
    lastRafTime = now;
    accumulator += Math.min(elapsed, tickInterval * 4);
    if (stepping || accumulator < tickInterval) {
        return;
    }
    accumulator -= tickInterval;
    stepping = true;
    stepEngine(null).then((frame) => {
        stepping = false;
        if (!playing) return;
        if (frame === null) {
            stopPlayback();
            return;
        }
        presentFrame(frame);
        frameTimes.push(performance.now());
        if (frameTimes.length > 30) frameTimes.shift();
    }).catch((err) => {
        stepping = false;
        loadError = err;
        setStatus(String((err && err.message) || err), 'error');
        console.error(err);
        stopPlayback();
    });
}

function describeSource(name) {
    return name.replace(/\/+$/, '').split('/').pop() || name;
}

async function loadProjectFromUrl(url, options = {}) {
    setStatus(`loading ${url}…`);
    try {
        const files = await fetchProjectFromUrl(url);
        let traceText;
        if (options.traceUrl) {
            const response = await fetch(options.traceUrl);
            if (!response.ok) throw new Error(`fetch ${options.traceUrl}: HTTP ${response.status}`);
            traceText = await response.text();
        } else if (options.traceText !== undefined) {
            traceText = options.traceText;
        }
        await loadProjectData(files, {
            name: options.name || describeSource(url),
            demo: options.demo === true,
            traceText,
        });
        setStatus(null);
        return true;
    } catch (err) {
        loadError = err;
        setStatus(err.message || String(err), 'error');
        console.error(err);
        return false;
    }
}

async function loadDemo() {
    const wasm = await getWasm();
    // With the wasm runtime present the bundled decompiled demo project runs
    // for real; otherwise fall back to the scripted stub with the same look.
    if (wasm) {
        const ok = await loadProjectFromUrl('./demo/', { name: 'demo', demo: true });
        if (ok) return true;
    }
    try {
        const demo = createDemoProject();
        renderer = new StageRenderer(canvas, demo.meta);
        await renderer.loadAssets(demo.assets);
        if (engine) engine.close();
        engine = new DemoEngine();
        await engine.open();
        engineLabel = 'stub';
        currentMeta = demo.meta;
        currentProjectName = 'demo';
        frameCount = 0;
        lastFrame = null;
        frameTimes = [];
        tickInterval = 1000 / demo.meta.fps;
        updateBadges();
        renderCurrent();
        setStatus(wasm ? null : 'wasm runtime not loaded — running the scripted demo stub', 'info');
        return true;
    } catch (err) {
        loadError = err;
        setStatus(err.message || String(err), 'error');
        console.error(err);
        return false;
    }
}

async function handleFiles(fileList, name) {
    try {
        const files = await projectFilesFromFileList(fileList);
        await loadProjectData(files, { name, demo: false });
        return true;
    } catch (err) {
        loadError = err;
        setStatus(err.message || String(err), 'error');
        console.error(err);
        return false;
    }
}

/* ------------------------------------------------------------------------- */
/* UI wiring                                                                 */
/* ------------------------------------------------------------------------- */

flagButton.addEventListener('click', () => {
    if (!engine) return;
    startPlayback();
});

stopButton.addEventListener('click', () => {
    stopPlayback();
});

openButton.addEventListener('click', () => {
    fileInput.click();
});

demoButton.addEventListener('click', () => {
    loadDemo();
});

fileInput.addEventListener('change', () => {
    if (fileInput.files && fileInput.files.length > 0) {
        const first = fileInput.files[0];
        const rel = first.webkitRelativePath || '';
        const name = rel.includes('/') ? rel.split('/')[0] : 'project';
        handleFiles(fileInput.files, name);
    }
    fileInput.value = '';
});

fullscreenButton.addEventListener('click', () => {
    if (document.fullscreenElement) document.exitFullscreen();
    else stageWrap.requestFullscreen?.();
});

document.addEventListener('dragover', (event) => {
    event.preventDefault();
    dropOverlay.hidden = false;
});

document.addEventListener('dragleave', (event) => {
    if (event.relatedTarget === null) dropOverlay.hidden = true;
});

document.addEventListener('drop', async (event) => {
    event.preventDefault();
    dropOverlay.hidden = true;
    if (!event.dataTransfer) return;
    try {
        const files = await projectFilesFromDataTransfer(event.dataTransfer);
        await loadProjectData(files, { name: 'project', demo: false });
    } catch (err) {
        loadError = err;
        setStatus(err.message || String(err), 'error');
        console.error(err);
    }
});

/* ------------------------------------------------------------------------- */
/* Startup                                                                   */
/* ------------------------------------------------------------------------- */

input.attach();

const playerApi = {
    canvas,
    input,
    ready: null,
    loadError: null,
    loadProjectUrl: loadProjectFromUrl,
    loadDemo,
    loadFromFileList: handleFiles,
    async loadProjectFiles(files) {
        const projectFiles = files instanceof ProjectFiles ? files : new ProjectFiles(files);
        await loadProjectData(projectFiles, { name: currentProjectName || 'project' });
        return true;
    },
    async loadTrace(projectUrl, traceUrl) {
        return loadProjectFromUrl(projectUrl, { traceUrl });
    },
    start: startPlayback,
    stop: stopPlayback,
    async reset() {
        if (!engine) return;
        await engine.reset();
        if (renderer) renderer.resetPen();
        frameCount = 0;
        lastFrame = null;
        renderCurrent();
    },
    stepFrame,
    async runFrames(n, inputs) {
        if (playing) stopPlayback();
        let frame = null;
        for (let i = 0; i < n; i++) {
            const before = lastFrame ? lastFrame.frame : -1;
            frame = await stepFrame(inputs ? inputs[i] : null);
            if (frame === null) break;
            if (frame.frame <= before) {
                throw new Error(`engine produced no new frame (still ${frame.frame}) at step ${i}`);
            }
        }
        return frame;
    },
    getFrame() {
        return lastFrame;
    },
    getMeta() {
        return currentMeta;
    },
    getStats() {
        return {
            frameCount,
            playing,
            engine: engineLabel,
            project: currentProjectName,
            error: loadError ? String(loadError.message || loadError) : null,
            wasm: wasmInfo ? wasmInfo.url : null,
        };
    },
    getEngine() {
        return engine;
    },
    getRenderer() {
        return renderer;
    },
    setInput(state) {
        if (!state) return;
        if (state.keys !== undefined) {
            input.keys = new Set(state.keys);
        }
        if (state.mouseX !== undefined) input.mouseX = state.mouseX;
        if (state.mouseY !== undefined) input.mouseY = state.mouseY;
        if (state.mouseDown !== undefined) input.mouseDown = !!state.mouseDown;
        if (state.click) input.clickPending = true;
    },
    pressKey(name, down = true) {
        input.setKey(name, down);
    },
};

window.__player = playerApi;

async function startup() {
    if (params.get('blank') === '1') {
        renderer = null;
        const ctx = canvas.getContext('2d');
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(0, 0, canvas.width, canvas.height);
        updateBadges();
        return true;
    }
    const projectUrl = params.get('project');
    const traceUrl = params.get('trace');
    const autoplay = params.get('autoplay') !== '0';
    let ok = true;
    if (projectUrl) {
        ok = await loadProjectFromUrl(projectUrl, {
            name: params.get('name') || undefined,
            traceUrl: traceUrl || undefined,
        });
    } else {
        ok = await loadDemo();
    }
    playerApi.loadError = loadError;
    if (ok && autoplay && engine) {
        startPlayback();
    } else if (ok) {
        renderCurrent();
    }
    return ok;
}

playerApi.ready = startup();
