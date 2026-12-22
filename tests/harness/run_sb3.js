#!/usr/bin/env node
/*
 * Deterministic scratch-vm reference runner for the scratch2lua trace format.
 *
 * Usage:
 *   node tests/harness/run_sb3.js project.sb3 --frames 30 --trace out.jsonl
 *
 * Resolution:
 *   scratch-vm is resolved from NODE_PATH (or a local node_modules).  The
 *   unbundled src/ entry point is preferred because the harness patches the
 *   VM's Timer and RenderedTarget classes; the published dist bundle is used
 *   as a fallback only for loading, without those patches.
 *
 * Determinism:
 *   - Date.now() is a virtual clock advanced by 1000/fps per frame.
 *   - Math.random() is a 32-bit LCG (1664525, 1013904223) matching SPEC 4.
 *     The shared stream is active only while a Scratch-visible random
 *     operation runs; VM-internal id generation uses a second deterministic
 *     stream so it cannot desynchronise the Scratch sequence.
 *   - setTimeout() used by say-for-secs is a virtual timer queue.
 *   - The sequencer is limited to one full thread pass per frame, matching
 *     the one-loop-iteration-per-frame model in the Lua stdlib.
 */

'use strict';

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

// scratch-vm's minilog writes to console.log (stdout).  Keep stdout reserved
// for trace JSON.
console.log = console.error;
console.info = console.error;
console.warn = console.error;

const DEFAULT_FPS = 30;

function nativePath(file) {
    if (!file) return file;
    let text = String(file);
    if (text === '~') return require('os').homedir();
    if (text.startsWith('~/') || text.startsWith('~' + String.fromCharCode(92))) {
        text = path.join(require('os').homedir(), text.slice(2));
    }
    if (process.platform === 'win32') {
        const match = /^\/([a-zA-Z])\/(.*)$/.exec(text);
        if (match) {
            text = match[1].toUpperCase() + ':' + String.fromCharCode(92) + match[2].replace(/\//g, String.fromCharCode(92));
        }
    }
    return text;
}

function die(message) {
    process.stderr.write(`run_sb3: ${message}\n`);
    process.exit(1);
}

function usage() {
    process.stderr.write(
        'usage: node run_sb3.js PROJECT.sb3 --frames N [--trace FILE] [--seed S]\n' +
        '         [--fps 30] [--inputs FILE] [--summary FILE] [--auto-answer TEXT]\n' +
        '         [--clock-local YYYY-MM-DDTHH:MM:SS] [--loop-mode frame|vm] [--quiet]\n'
    );
}

function parseArgs(argv) {
    if (!argv.length || argv[0] === '--help' || argv[0] === '-h') {
        usage();
        process.exit(argv.length ? 0 : 2);
    }
    const opts = {
        project: nativePath(argv[0]),
        frames: 30,
        trace: null,
        seed: 0,
        fps: DEFAULT_FPS,
        inputs: null,
        summary: null,
        autoAnswer: undefined,
        clockLocal: null,
        loopMode: 'frame',
        fields: 'required',
        varsFilter: 'all',
        listsFilter: 'all',
        quiet: false
    };
    for (let i = 1; i < argv.length; i++) {
        const arg = argv[i];
        const need = () => {
            if (i + 1 >= argv.length) die(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--frames': opts.frames = Number(need()); break;
        case '--trace': opts.trace = nativePath(need()); break;
        case '--seed': opts.seed = Number(need()); break;
        case '--fps': opts.fps = Number(need()); break;
        case '--inputs': opts.inputs = nativePath(need()); break;
        case '--summary': opts.summary = nativePath(need()); break;
        case '--auto-answer': opts.autoAnswer = need(); break;
        case '--clock-local': opts.clockLocal = need(); break;
        case '--loop-mode': opts.loopMode = need(); break;
        case '--fields': opts.fields = need(); break;
        case '--vars': opts.varsFilter = need(); break;
        case '--lists': opts.listsFilter = need(); break;
        case '--quiet': opts.quiet = true; break;
        default: die(`unknown option ${arg}`);
        }
    }
    if (!Number.isFinite(opts.frames) || opts.frames < 0 || Math.floor(opts.frames) !== opts.frames) {
        die('--frames must be a non-negative integer');
    }
    if (!Number.isFinite(opts.fps) || opts.fps <= 0) die('--fps must be positive');
    if (!Number.isFinite(opts.seed)) die('--seed must be a number');
    if (opts.loopMode !== 'frame' && opts.loopMode !== 'vm') {
        die('--loop-mode must be "frame" or "vm"');
    }
    if (opts.fields !== 'required' && opts.fields !== 'all') {
        die('--fields must be "required" or "all"');
    }
    if (!fs.existsSync(opts.project)) die(`project not found: ${opts.project}`);
    return opts;
}

function findVmRoot() {
    const candidates = [];
    try {
        candidates.push(require.resolve('scratch-vm'));
    } catch (err) {
        // NODE_PATH may be unset in the current process; try it explicitly.
    }
    if (process.env.NODE_PATH) {
        for (const dir of process.env.NODE_PATH.split(path.delimiter)) {
            if (!dir) continue;
            candidates.push(path.join(dir, 'scratch-vm'));
        }
    }
    // Development-device fallback used by the task's reference tooling.
    candidates.push(path.join(require('os').homedir(), '.capy', 'work', 'ref',
        'node_modules', 'scratch-vm'));
    for (const candidate of candidates) {
        let dir = candidate;
        try {
            if (fs.statSync(dir).isFile()) dir = path.dirname(dir);
        } catch (err) {
            continue;
        }
        for (;;) {
            const pkgPath = path.join(dir, 'package.json');
            if (fs.existsSync(pkgPath)) {
                try {
                    const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
                    if (pkg.name === 'scratch-vm') return dir;
                } catch (err) {
                    // Keep walking.
                }
            }
            const parent = path.dirname(dir);
            if (parent === dir) break;
            dir = parent;
        }
    }
    throw new Error('scratch-vm not found; set NODE_PATH to a directory containing scratch-vm');
}

function loadVm(root) {
    const sourceEntry = path.join(root, 'src', 'index.js');
    if (!fs.existsSync(sourceEntry)) {
        throw new Error(`scratch-vm source entry not found at ${sourceEntry}`);
    }
    const VM = require(sourceEntry);
    const Timer = require(path.join(root, 'src', 'util', 'timer.js'));
    const RenderedTarget = require(path.join(root, 'src', 'sprites', 'rendered-target.js'));
    return {VM, Timer, RenderedTarget};
}

function normalizeNumber(value) {
    if (typeof value === 'number') {
        if (!Number.isFinite(value)) return null;
        if (Object.is(value, -0)) return 0;
        return value;
    }
    return value;
}

function normalizeValue(value) {
    if (typeof value === 'number') return normalizeNumber(value);
    if (value === undefined) return null;
    return value;
}

function readProjectJson(buffer) {
    try {
        const JSZip = require('jszip');
        return JSZip.loadAsync(buffer).then(zip => {
            const file = zip.file('project.json');
            if (!file) return null;
            return file.async('string').then(text => JSON.parse(text));
        });
    } catch (err) {
        return Promise.resolve(null);
    }
}

// A skin's width and height in stage units, read from the asset itself, the
// way scratch-render's getCurrentSkinSize reports them: a bitmap is its pixel
// size divided by bitmapResolution, a vector is its own width/height.
function assetSize (bytes, costume) {
    if (!bytes || bytes.length < 8) return null;
    if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
        if (bytes.length < 24) return null;
        const resolution = Number(costume.bitmapResolution) || 1;
        return [bytes.readUInt32BE(16) / resolution, bytes.readUInt32BE(20) / resolution];
    }
    const head = bytes.subarray(0, 4096).toString('utf8');
    if (!head.includes('<svg')) return null;
    const tag = /<svg\b[^>]*>/i.exec(head);
    if (!tag) return null;
    const attr = name => {
        const match = new RegExp(`${name}\\s*=\\s*["']([^"']+)["']`, 'i').exec(tag[0]);
        if (!match) return null;
        const value = parseFloat(match[1]);
        return Number.isFinite(value) && value > 0 ? value : null;
    };
    const width = attr('width');
    const height = attr('height');
    if (width === null || height === null) return null;
    return [width, height];
}

function readCostumeSizes (buffer, projectJson) {
    const sizes = new Map();
    if (!projectJson || !Array.isArray(projectJson.targets)) return Promise.resolve(sizes);
    let JSZip;
    try {
        JSZip = require('jszip');
    } catch (err) {
        return Promise.resolve(sizes);
    }
    return JSZip.loadAsync(buffer).then(async zip => {
        for (const target of projectJson.targets) {
            for (const costume of (target && target.costumes) || []) {
                const name = costume && costume.md5ext;
                if (!name || sizes.has(name)) continue;
                const file = zip.file(name);
                if (!file) continue;
                const size = assetSize(await file.async('nodebuffer'), costume);
                if (size) sizes.set(name, size);
            }
        }
        return sizes;
    }).catch(() => sizes);
}

function attachCostumeDimensions(runtime, projectJson, sizes) {
    if (!projectJson || !Array.isArray(projectJson.targets)) return;
    const byName = new Map();
    for (const target of projectJson.targets) {
        if (target && typeof target.name === 'string') {
            byName.set(target.name, target.costumes || []);
        }
    }
    for (const target of runtime.targets) {
        if (!target.isOriginal) continue;
        const sourceCostumes = byName.get(target.getName());
        if (!sourceCostumes) continue;
        const costumes = target.getCostumes();
        for (let i = 0; i < costumes.length && i < sourceCostumes.length; i++) {
            const source = sourceCostumes[i] || {};
            const costume = costumes[i];
            const skin = sizes && source.md5ext ? sizes.get(source.md5ext) : null;
            if (typeof source.w === 'number') costume.w = source.w;
            else if (skin) costume.w = skin[0];
            if (typeof source.h === 'number') costume.h = source.h;
            else if (skin) costume.h = skin[1];
        }
    }
}

function installBoundsPatch(RenderedTarget) {
    if (RenderedTarget.prototype.__s2lBoundsPatched) return;
    RenderedTarget.prototype.__s2lBoundsPatched = true;
    const num = value => (typeof value === 'number' && Number.isFinite(value) ? value : null);

    RenderedTarget.prototype.getBounds = function () {
        if (this.isStage) return null;
        const costumes = this.getCostumes ? this.getCostumes() : [];
        const costume = costumes[this.currentCostume] || costumes[0];
        if (!costume) return null;
        const w = num(costume.w) || 8;
        const h = num(costume.h) || 8;
        const cx = num(costume.rotationCenterX);
        const cy = num(costume.rotationCenterY);
        const scale = (num(this.size) === null ? 100 : this.size) / 100;
        const centerX = cx === null ? w / 2 : cx;
        const centerY = cy === null ? h / 2 : cy;
        return {
            left: this.x - centerX * scale,
            right: this.x + (w - centerX) * scale,
            top: this.y + centerY * scale,
            bottom: this.y - (h - centerY) * scale
        };
    };

    RenderedTarget.prototype.isTouchingEdge = function () {
        const bounds = this.getBounds();
        if (!bounds) return false;
        const halfWidth = this.runtime.constructor.STAGE_WIDTH / 2;
        const halfHeight = this.runtime.constructor.STAGE_HEIGHT / 2;
        return bounds.left < -halfWidth || bounds.right > halfWidth ||
            bounds.top > halfHeight || bounds.bottom < -halfHeight;
    };

    RenderedTarget.prototype.isTouchingPoint = function (clientX, clientY) {
        const bounds = this.getBounds();
        if (!bounds) return false;
        const x = clientX - this.runtime.constructor.STAGE_WIDTH / 2;
        const y = this.runtime.constructor.STAGE_HEIGHT / 2 - clientY;
        return x >= bounds.left && x <= bounds.right &&
            y >= bounds.bottom && y <= bounds.top;
    };

    RenderedTarget.prototype.isTouchingSprite = function (spriteName) {
        const name = String(spriteName);
        const bounds = this.getBounds();
        if (!bounds) return false;
        for (const other of this.runtime.targets) {
            if (other === this || other.getName() !== name) continue;
            const otherBounds = other.getBounds();
            if (!otherBounds) continue;
            if (bounds.left < otherBounds.right && bounds.right > otherBounds.left &&
                bounds.top > otherBounds.bottom && bounds.bottom < otherBounds.top) {
                return true;
            }
        }
        return false;
    };
}

function installMousePatch(runtime) {
    const mouse = runtime.ioDevices.mouse;
    // Headless scratch-vm has no renderer, so Mouse._pickTarget always returns
    // the stage.  Pick the topmost visible sprite whose bounds contain the
    // point instead, matching the Lua runtime's click_target.
    mouse._pickTarget = function (x, y) {
        for (let i = this.runtime.targets.length - 1; i >= 0; i--) {
            const target = this.runtime.targets[i];
            if (target.isStage || !target.visible) continue;
            if (typeof target.isTouchingPoint === 'function' && target.isTouchingPoint(x, y)) {
                return target;
            }
        }
        return this.runtime.getTargetForStage();
    };
    // Reimplement postData with explicit undefined checks: scratch-vm's
    // `if (data.x)` drops client coordinate 0, and its click bounds check
    // needs the event coordinates even when the event carries no x/y.
    mouse.postData = function (data) {
        const width = this.runtime.constructor.STAGE_WIDTH;
        const height = this.runtime.constructor.STAGE_HEIGHT;
        if (data.x !== undefined && data.x !== null) {
            this._clientX = data.x;
            this._scratchX = Math.round(Math.max(-width / 2, Math.min(width / 2,
                width * ((data.x / width) - 0.5))));
        }
        if (data.y !== undefined && data.y !== null) {
            this._clientY = data.y;
            this._scratchY = Math.round(Math.max(-height / 2, Math.min(height / 2,
                -height * ((data.y / height) - 0.5))));
        }
        if (typeof data.isDown !== 'undefined') {
            const previousDownState = this._isDown;
            this._isDown = data.isDown;
            if (previousDownState === this._isDown) return;
            if (data.wasDragged) return;
            const x = data.x !== undefined && data.x !== null ? data.x : this._clientX;
            const y = data.y !== undefined && data.y !== null ? data.y : this._clientY;
            if (!(x > 0 && x < width && y > 0 && y < height)) return;
            const target = this._pickTarget(x, y);
            const isNewMouseDown = !previousDownState && this._isDown;
            const isNewMouseUp = previousDownState && !this._isDown;
            if (target.draggable && isNewMouseUp) {
                this._activateClickHats(target);
            } else if (!target.draggable && isNewMouseDown) {
                this._activateClickHats(target);
            }
        }
    };
}

function installVirtualTimers(state) {
    let nextId = 1;
    state.virtualTimers = new Map();
    state.virtualSetTimeout = (fn, ms) => {
        const id = nextId++;
        const delay = Number.isFinite(Number(ms)) ? Math.max(0, Number(ms)) : 0;
        state.virtualTimers.set(id, {
            id,
            due: state.virtualNow + delay,
            fn
        });
        return id;
    };
    state.virtualClearTimeout = id => {
        state.virtualTimers.delete(id);
    };
    state.runDueTimers = now => {
        for (let guard = 0; guard < 100000; guard++) {
            let next = null;
            for (const timer of state.virtualTimers.values()) {
                if (timer.due > now) continue;
                if (next === null || timer.due < next.due ||
                    (timer.due === next.due && timer.id < next.id)) {
                    next = timer;
                }
            }
            if (next === null) return;
            state.virtualTimers.delete(next.id);
            next.fn();
        }
        throw new Error('virtual timer queue did not drain');
    };
}

function installSoundBanks(runtime, state) {
    class FakeSoundBank {
        constructor (fps) {
            this.fps = fps;
            this.byId = new Map();
            this.pending = new Map();
        }
        addSound (sound, index) {
            sound.soundId = index;
            this.byId.set(index, sound);
        }
        playSound (target, soundId) {
            const sound = this.byId.get(soundId);
            let durationMs = 0;
            if (sound && Number.isFinite(sound.sampleCount) && Number.isFinite(sound.rate) &&
                sound.rate > 0) {
                durationMs = 1000 * sound.sampleCount / sound.rate;
            }
            durationMs = Math.max(1000 / this.fps, durationMs);
            return new Promise(resolve => {
                const timerId = state.virtualSetTimeout(() => {
                    this.pending.delete(timerId);
                    resolve();
                }, durationMs);
                this.pending.set(timerId, {target, resolve});
            });
        }
        stopAllSounds (target) {
            for (const [timerId, entry] of Array.from(this.pending.entries())) {
                if (target && entry.target !== target) continue;
                state.virtualClearTimeout(timerId);
                this.pending.delete(timerId);
                entry.resolve();
            }
        }
        setEffects () {}
        stopSound () {}
    }

    const seen = new Set();
    for (const target of runtime.targets) {
        const sprite = target.sprite;
        if (!sprite || seen.has(sprite)) continue;
        seen.add(sprite);
        const bank = new FakeSoundBank(state.fps || DEFAULT_FPS);
        sprite.soundBank = bank;
        for (let i = 0; i < sprite.sounds.length; i++) {
            bank.addSound(sprite.sounds[i], i);
        }
    }
}

function installLoudnessPatch(runtime, state) {
    // Headless scratch-vm has no audio engine, so sensing_loudness reports
    // -1 and the loudness hat predicate is always false.  Model a host that
    // supplies loudness through the scripted inputs instead.
    runtime.audioEngine = {getLoudness: () => state.loudness};
    runtime._primitives['sensing_loudness'] = () => state.loudness;
}

function installHeadlessSizePatch(RenderedTarget) {
    // Without a renderer scratch-vm's setSize() does nothing.  The trace and
    // the Lua stdlib model size as a logical percentage, so apply the same
    // costume-dimension clamp the renderer would use (and the Lua runtime
    // implements).  Costume w/h come from attachCostumeDimensions; when they
    // are unknown, keep the raw size as the runtime does.
    const originalSetSize = RenderedTarget.prototype.setSize;
    RenderedTarget.prototype.setSize = function (size) {
        if (this.renderer) return originalSetSize.call(this, size);
        if (this.isStage) return;
        const value = Number(size);
        if (Number.isNaN(value)) return;
        const costumes = this.getCostumes ? this.getCostumes() : [];
        const costume = costumes[this.currentCostume] || costumes[0];
        const w = costume && Number.isFinite(Number(costume.w)) && Number(costume.w) > 0
            ? Number(costume.w) : null;
        const h = costume && Number.isFinite(Number(costume.h)) && Number(costume.h) > 0
            ? Number(costume.h) : null;
        if (w !== null && h !== null) {
            const minScale = Math.min(1, Math.max(5 / w, 5 / h));
            const maxScale = Math.min(
                (1.5 * this.runtime.constructor.STAGE_WIDTH) / w,
                (1.5 * this.runtime.constructor.STAGE_HEIGHT) / h);
            this.size = Math.max(minScale, Math.min(maxScale, value / 100)) * 100;
        } else {
            this.size = value;
        }
        this.runtime.requestTargetsUpdate(this);
    };
}

function installSynchronousSoundPatch(runtime) {
    // Scratch VM makes volume/effect blocks return an already-resolved
    // promise, which costs one frame each.  SPEC 4 does not list them as
    // yielding blocks, so drop the promise while keeping the state update.
    for (const opcode of ['sound_setvolumeto', 'sound_changevolumeby',
        'sound_seteffectto', 'sound_changeeffectby']) {
        const original = runtime._primitives[opcode];
        if (typeof original !== 'function') continue;
        runtime._primitives[opcode] = function (...args) {
            const result = original.apply(this, args);
            if (result && typeof result.then === 'function') return undefined;
            return result;
        };
    }
}

function installBackdropWaitPatch(runtime, vmRoot) {
    // scratch-vm 5.0.300 reuses a single BlockUtility instance.  When
    // switch-backdrop-and-wait starts a backdrop hat, startHats() executes
    // that hat synchronously and leaves BlockUtility.thread pointing at the
    // new thread.  The primitive then reads util.stackFrame again and sees
    // the wrong (empty) stack frame.  Capture the frame object once and
    // reimplement the primitive's small waiting loop.
    const Cast = require(path.join(vmRoot, 'src', 'util', 'cast.js'));
    const MathUtil = require(path.join(vmRoot, 'src', 'util', 'math-util.js'));

    const setBackdrop = (stage, requestedBackdrop, zeroIndex) => {
        if (typeof requestedBackdrop === 'number') {
            stage.setCostume(zeroIndex ? requestedBackdrop : requestedBackdrop - 1);
        } else {
            const text = String(requestedBackdrop);
            const costumeIndex = stage.getCostumeIndexByName(text);
            if (costumeIndex !== -1) {
                stage.setCostume(costumeIndex);
            } else if (text === 'next backdrop') {
                stage.setCostume(stage.currentCostume + 1);
            } else if (text === 'previous backdrop') {
                stage.setCostume(stage.currentCostume - 1);
            } else if (text === 'random backdrop') {
                const count = stage.getCostumes().length;
                if (count > 1) {
                    stage.setCostume(MathUtil.inclusiveRandIntWithout(
                        0, count - 1, stage.currentCostume));
                }
            } else if (!(isNaN(text) || Cast.isWhiteSpace(text))) {
                stage.setCostume(zeroIndex ? Number(text) : Number(text) - 1);
            }
        }
        const newName = stage.getCostumes()[stage.currentCostume].name;
        return runtime.startHats('event_whenbackdropswitchesto', {BACKDROP: newName});
    };

    runtime._primitives['looks_switchbackdroptoandwait'] = function (args, util) {
        const stackFrame = util.stackFrame;
        const currentThread = util.thread;
        if (!stackFrame.startedThreads) {
            try {
                stackFrame.startedThreads = setBackdrop(
                    runtime.getTargetForStage(), args.BACKDROP, false);
            } finally {
                // startHats() leaves the shared BlockUtility.thread on the
                // newly-started hat thread; restore the caller before yielding.
                util.thread = currentThread;
            }
            if (stackFrame.startedThreads.length === 0) return;
        }
        const startedThreads = stackFrame.startedThreads;
        const waiting = startedThreads.some(
            thread => runtime.threads.indexOf(thread) !== -1);
        if (waiting) {
            if (startedThreads.every(thread => runtime.isWaitingThread(thread))) {
                util.yieldTick();
            } else {
                util.yield();
            }
        }
    };
}

function installRandom(runtime, seed) {
    const shared = {state: 0, depth: 0};
    let internalState = 0;
    const draw = value => (value * 1664525 + 1013904223) >>> 0;
    const reset = () => {
        const truncated = Math.trunc(seed);
        shared.state = ((truncated % 4294967296) + 4294967296) % 4294967296;
        internalState = (shared.state ^ 0x9e3779b9) >>> 0;
    };
    reset();
    Math.random = function () {
        if (shared.depth > 0) {
            shared.state = draw(shared.state);
            return shared.state / 4294967296;
        }
        internalState = draw(internalState);
        return internalState / 4294967296;
    };
    // These are the Scratch-visible operations that consume randomness.
    // Wrapping them (rather than leaving Math.random globally active) keeps
    // VM-internal uid() generation from consuming draws in the shared stream.
    const randomOpcodes = [
        'operator_random',
        'motion_goto',
        'motion_glideto',
        'motion_pointtowards',
        'data_itemoflist',
        'data_deleteoflist',
        'data_insertatlist',
        'data_replaceitemoflist',
        'looks_switchbackdropto',
        'looks_switchbackdroptoandwait'
    ];
    for (const opcode of randomOpcodes) {
        const original = runtime._primitives[opcode];
        if (typeof original !== 'function') continue;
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

function loadInputs(opts) {
    let file = opts.inputs;
    if (!file) {
        const sidecar = opts.project.replace(/\.sb3$/i, '.inputs.json');
        if (fs.existsSync(sidecar)) file = sidecar;
    }
    if (!file) return {keys: [], mouse: [], answers: [], clicks: [], username: [], loudness: []};
    let parsed;
    try {
        parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch (err) {
        die(`cannot read inputs ${file}: ${err.message}`);
    }
    const asArray = value => (Array.isArray(value) ? value.slice() : []);
    return {
        keys: asArray(parsed.keys),
        mouse: asArray(parsed.mouse),
        answers: asArray(parsed.answers),
        clicks: asArray(parsed.clicks),
        username: asArray(parsed.username),
        loudness: asArray(parsed.loudness)
    };
}

const DOM_KEYS = {
    'space': ' ',
    'left arrow': 'ArrowLeft',
    'up arrow': 'ArrowUp',
    'right arrow': 'ArrowRight',
    'down arrow': 'ArrowDown',
    'enter': 'Enter'
};

function toDomKey(key) {
    const text = String(key);
    return DOM_KEYS[text.toLowerCase()] || text;
}

function mouseClientX(runtime, x) {
    return runtime.constructor.STAGE_WIDTH / 2 + Number(x);
}

function mouseClientY(runtime, y) {
    return runtime.constructor.STAGE_HEIGHT / 2 - Number(y);
}

function applyInputs(runtime, inputs, frame, state) {
    // A click is a one-frame mouse-down: release it at the next frame so the
    // reference and the Lua inputs.lua contract both see down=true then
    // down=false.
    while (state.pendingClickReleases.length > 0 &&
           state.pendingClickReleases[0] <= frame) {
        state.pendingClickReleases.shift();
        const mouse = runtime.ioDevices.mouse;
        mouse.postData({
            x: mouseClientX(runtime, mouse.getScratchX()),
            y: mouseClientY(runtime, mouse.getScratchY()),
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT,
            isDown: false
        });
    }
    while (state.keyIndex < inputs.keys.length &&
           Number(inputs.keys[state.keyIndex].frame || 0) <= frame) {
        const event = inputs.keys[state.keyIndex++];
        runtime.ioDevices.keyboard.postData({
            key: toDomKey(event.key),
            isDown: event.down !== false
        });
    }
    while (state.mouseIndex < inputs.mouse.length &&
           Number(inputs.mouse[state.mouseIndex].frame || 0) <= frame) {
        const event = inputs.mouse[state.mouseIndex++];
        const data = {
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT
        };
        if (event.x !== undefined) data.x = mouseClientX(runtime, Number(event.x));
        if (event.y !== undefined) data.y = mouseClientY(runtime, Number(event.y));
        if (event.down !== undefined) data.isDown = !!event.down;
        runtime.ioDevices.mouse.postData(data);
    }
    while (state.clickIndex < inputs.clicks.length &&
           Number(inputs.clicks[state.clickIndex].frame || 0) <= frame) {
        const event = inputs.clicks[state.clickIndex++];
        const data = {
            x: mouseClientX(runtime, Number(event.x || 0)),
            y: mouseClientY(runtime, Number(event.y || 0)),
            canvasWidth: runtime.constructor.STAGE_WIDTH,
            canvasHeight: runtime.constructor.STAGE_HEIGHT,
            isDown: true
        };
        runtime.ioDevices.mouse.postData(data);
        state.pendingClickReleases.push(frame + 1);
    }
    while (state.usernameIndex < inputs.username.length &&
           Number(inputs.username[state.usernameIndex].frame || 0) <= frame) {
        const event = inputs.username[state.usernameIndex++];
        runtime.ioDevices.userData.postData({
            username: String(event.username === undefined ? '' : event.username)
        });
    }
    while (state.loudnessIndex < inputs.loudness.length &&
           Number(inputs.loudness[state.loudnessIndex].frame || 0) <= frame) {
        const event = inputs.loudness[state.loudnessIndex++];
        state.loudness = Number(event.loudness);
    }
    while (state.answerIndex < inputs.answers.length) {
        const event = inputs.answers[state.answerIndex];
        const due = event.frame === undefined ? 0 : Number(event.frame);
        if (due > frame) break;
        if (state.pendingQuestions <= 0 && !event.force) break;
        state.answerIndex++;
        if (state.pendingQuestions > 0) state.pendingQuestions--;
        state.lastAnswer = String(event.answer === undefined ? '' : event.answer);
        runtime.emit('ANSWER', state.lastAnswer);
    }
    if (state.autoAnswer !== undefined && state.pendingQuestions > 0) {
        state.pendingQuestions--;
        state.lastAnswer = String(state.autoAnswer);
        runtime.emit('ANSWER', state.lastAnswer);
    }
}

function globMatch(pattern, name) {
    let patternIndex = 0;
    let nameIndex = 0;
    let starIndex = -1;
    let matchIndex = 0;
    while (nameIndex < name.length) {
        if (patternIndex < pattern.length && pattern[patternIndex] === name[nameIndex]) {
            patternIndex++;
            nameIndex++;
        } else if (patternIndex < pattern.length && pattern[patternIndex] === '*') {
            starIndex = patternIndex++;
            matchIndex = nameIndex;
        } else if (starIndex !== -1) {
            patternIndex = starIndex + 1;
            nameIndex = ++matchIndex;
        } else {
            return false;
        }
    }
    while (patternIndex < pattern.length && pattern[patternIndex] === '*') patternIndex++;
    return patternIndex === pattern.length;
}

function matchesFilter(name, filter) {
    if (filter === 'all') return true;
    if (filter === 'none' || filter === '') return false;
    const patterns = String(filter).split(',').map(part => part.trim()).filter(Boolean);
    for (const pattern of patterns) {
        if (pattern === name || (pattern.includes('*') && globMatch(pattern, name))) {
            return true;
        }
    }
    return false;
}

function targetSnapshot(target, state) {
    const variables = [];
    const lists = [];
    for (const id of Object.keys(target.variables).sort()) {
        const variable = target.variables[id];
        if (!variable || variable.type === 'broadcast_msg') continue;
        const filter = variable.type === 'list' ? state.listsFilter : state.varsFilter;
        if (!matchesFilter(variable.name, filter)) continue;
        if (variable.type === 'list') {
            lists.push([variable.name, Array.isArray(variable.value) ?
                variable.value.map(normalizeValue) : []]);
        } else {
            variables.push([variable.name, normalizeValue(variable.value)]);
        }
    }
    const byName = (a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0);
    variables.sort(byName);
    lists.sort(byName);

    const effects = [];
    if (target.effects) {
        for (const key of Object.keys(target.effects).sort()) {
            const value = normalizeNumber(target.effects[key]);
            if (value === 0 || value === null) continue;
            effects.push([key, value]);
        }
    }

    const bubble = target.getCustomState ? target.getCustomState('Scratch.looks') : null;
    const sayText = bubble && typeof bubble.text === 'string' ? bubble.text : '';
    const penState = target.getCustomState ? target.getCustomState('Scratch.pen') : null;

    const snapshot = {
        name: target.getName(),
        clone: !target.isOriginal,
        x: normalizeNumber(target.x),
        y: normalizeNumber(target.y),
        direction: normalizeNumber(target.direction),
        size: normalizeNumber(target.size),
        visible: !!target.visible,
        costume: target.currentCostume + 1,
        variables: Object.fromEntries(variables),
        lists: Object.fromEntries(lists)
    };
    if (state.fields === 'all') {
        snapshot.volume = normalizeNumber(target.volume);
        snapshot.effects = Object.fromEntries(effects);
        snapshot.say = sayText === '' ? null : sayText;
        snapshot.pen_down = !!(penState && penState.penDown);
    }
    return snapshot;
}

function orderedTargets(runtime) {
    const stage = runtime.targets.find(target => target.isStage);
    const executable = runtime.executableTargets || [];
    const executableIndex = new Map();
    executable.forEach((target, index) => executableIndex.set(target, index));
    const creationIndex = new Map();
    runtime.targets.forEach((target, index) => creationIndex.set(target, index));

    const originals = runtime.targets.filter(target => !target.isStage && target.isOriginal);
    originals.sort((a, b) => {
        const ai = executableIndex.has(a) ? executableIndex.get(a) : 1e9;
        const bi = executableIndex.has(b) ? executableIndex.get(b) : 1e9;
        if (ai !== bi) return ai - bi;
        return (creationIndex.get(a) || 0) - (creationIndex.get(b) || 0);
    });
    const clones = runtime.targets.filter(target => !target.isOriginal);
    clones.sort((a, b) => (creationIndex.get(a) || 0) - (creationIndex.get(b) || 0));
    return [stage].concat(originals, clones).filter(Boolean);
}

function snapshot(runtime, frame, state) {
    const mouse = runtime.ioDevices.mouse;
    const targets = orderedTargets(runtime).map(target => targetSnapshot(target, state));
    return {
        frame,
        targets,
        timer: normalizeNumber(runtime.ioDevices.clock.projectTimer()),
        answer: state.lastAnswer,
        mouse: {
            x: normalizeNumber(mouse.getScratchX()),
            y: normalizeNumber(mouse.getScratchY()),
            down: !!mouse.getIsDown()
        },
        clones: runtime.targets.filter(target => !target.isOriginal).length
    };
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    const vmRoot = findVmRoot();
    const {VM, Timer, RenderedTarget} = loadVm(vmRoot);

    const RealDate = Date;
    const state = {
        virtualNow: 0,
        virtualTimers: new Map(),
        lastAnswer: '',
        pendingQuestions: 0,
        keyIndex: 0,
        mouseIndex: 0,
        answerIndex: 0,
        clickIndex: 0,
        usernameIndex: 0,
        loudnessIndex: 0,
        loudness: 0,
        clockMs: 0,
        pendingClickReleases: [],
        fps: opts.fps,
        autoAnswer: opts.autoAnswer,
        fields: opts.fields,
        varsFilter: opts.varsFilter,
        listsFilter: opts.listsFilter
    };

    if (opts.clockLocal) {
        const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})$/.exec(opts.clockLocal);
        if (!match) die('--clock-local must be YYYY-MM-DDTHH:MM:SS');
        state.clockMs = new RealDate(Number(match[1]), Number(match[2]) - 1,
            Number(match[3]), Number(match[4]), Number(match[5]),
            Number(match[6])).getTime();
    }

    // SPEC 4: the virtual clock starts at 0.  Date.now() stays relative so
    // timer arithmetic keeps full precision; new Date() uses the optional
    // pinned local clock for sensing_current and days_since_2000.
    class VirtualDate extends RealDate {
        constructor(...args) {
            if (args.length === 0) super(state.clockMs + state.virtualNow);
            else super(...args);
        }
        static now () { return state.virtualNow; }
    }
    global.Date = VirtualDate;

    const vm = new VM();
    const runtime = vm.runtime;
    runtime.currentStepTime = 1000 / opts.fps;

    // Warp timers use the VM's default Timer.  They must count block
    // executions, not wall-clock time, or a warp loop would never exhaust
    // Scratch's 500 ms budget while the virtual clock is frozen.
    const originalTimeElapsed = Timer.prototype.timeElapsed;
    Timer.prototype.timeElapsed = function () {
        if (runtime.threads && runtime.threads.some(thread => thread.warpTimer === this)) {
            this._s2lWarpTicks = (this._s2lWarpTicks || 0) + 1;
            return this._s2lWarpTicks;
        }
        return originalTimeElapsed.call(this);
    };

    if (opts.loopMode === 'frame') {
        // One complete pass over the thread list per frame.  This is the
        // one-loop-iteration-per-frame model used by the Lua stdlib.
        runtime.sequencer.timer = {
            start () { this._calls = 0; },
            timeElapsed () { return this._calls++ === 0 ? 0 : 1e9; }
        };
    } else {
        // Native VM-ish budget: 25 synthetic milliseconds per frame.
        runtime.sequencer.timer = {
            start () { this._calls = 0; },
            timeElapsed () { return this._calls++; }
        };
    }

    const buffer = fs.readFileSync(opts.project);
    const projectJson = await readProjectJson(buffer);
    const costumeSizes = await readCostumeSizes(buffer, projectJson);
    await vm.loadProject(buffer);

    // scratch-vm leaves the scratch-coordinate mouse fields undefined until
    // the first postData call; SPEC 4.1 starts the mouse at (0, 0).
    const mouseDevice = runtime.ioDevices.mouse;
    mouseDevice._clientX = runtime.constructor.STAGE_WIDTH / 2;
    mouseDevice._clientY = runtime.constructor.STAGE_HEIGHT / 2;
    mouseDevice._scratchX = 0;
    mouseDevice._scratchY = 0;

    attachCostumeDimensions(runtime, projectJson, costumeSizes);
    installBoundsPatch(RenderedTarget);
    installMousePatch(runtime);
    installHeadlessSizePatch(RenderedTarget);
    installVirtualTimers(state);
    installSoundBanks(runtime, state);
    installLoudnessPatch(runtime, state);
    installBackdropWaitPatch(runtime, vmRoot);
    installSynchronousSoundPatch(runtime);
    const resetRandom = installRandom(runtime, opts.seed);

    const inputs = loadInputs(opts);
    runtime.on('QUESTION', question => {
        if (question !== null && question !== undefined) state.pendingQuestions++;
    });
    runtime.on('ANSWER', answer => {
        state.lastAnswer = String(answer);
    });

    global.setTimeout = state.virtualSetTimeout;
    global.clearTimeout = state.virtualClearTimeout;

    resetRandom();
    vm.greenFlag();

    const drain = () => new Promise(resolve => setImmediate(resolve));
    const lines = [];
    let finalSnapshot = null;

    for (let frame = 0; frame < opts.frames; frame++) {
        state.virtualNow = frame * 1000 / opts.fps;
        applyInputs(runtime, inputs, frame, state);
        state.runDueTimers(state.virtualNow);
        await drain();
        runtime._step();
        finalSnapshot = snapshot(runtime, frame, state);
        const line = JSON.stringify(finalSnapshot);
        lines.push(line);
        if (opts.trace) {
            // Written in one batch below.
        } else {
            process.stdout.write(line + '\n');
        }
        await drain();
    }

    if (!finalSnapshot) finalSnapshot = snapshot(runtime, 0, state);
    if (opts.trace) {
        fs.writeFileSync(opts.trace, lines.length ? lines.join('\n') + '\n' : '');
    }

    const summary = {
        summary: {
            frames: opts.frames,
            fps: opts.fps,
            seed: opts.seed,
            loop_mode: opts.loopMode,
            target_count: runtime.targets.length,
            clones: finalSnapshot.clones,
            active_threads: runtime.threads.length,
            timer: finalSnapshot.timer,
            trace_sha256: crypto.createHash('sha256')
                .update(lines.length ? lines.join('\n') + '\n' : '')
                .digest('hex'),
            final: finalSnapshot
        }
    };
    const summaryText = JSON.stringify(summary) + '\n';
    if (opts.summary) {
        fs.writeFileSync(opts.summary, summaryText);
    } else if (!opts.quiet) {
        process.stderr.write(summaryText);
    }
}

main().catch(err => {
    process.stderr.write(`run_sb3: ${err && err.stack ? err.stack : err}\n`);
    process.exit(1);
});
