'use strict';

const path = require('path');
const { DEFAULT_FPS } = require('./cli');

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

function installTurboWarpFlags(runtime) {
    const original = runtime._primitives['argument_reporter_boolean'];
    if (typeof original !== 'function') return;
    runtime._primitives['argument_reporter_boolean'] = function (args, util) {
        const value = util.getParam(args.VALUE);
        if (value === null) {
            const lower = String(args.VALUE).toLowerCase();
            if (lower === 'is turbowarp?') return true;
            return 0;
        }
        return value;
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

module.exports = {
    attachCostumeDimensions,
    installBoundsPatch,
    installMousePatch,
    installVirtualTimers,
    installSoundBanks,
    installLoudnessPatch,
    installHeadlessSizePatch,
    installTurboWarpFlags,
    installSynchronousSoundPatch,
    installBackdropWaitPatch,
    installRandom
};
