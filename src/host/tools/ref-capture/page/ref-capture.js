/*
 * Reference capture harness: upstream scratch-vm + scratch-render in a browser.
 *
 * Loaded as a classic script after the published UMD bundles
 * (scratch-vm, scratch-render, scratch-storage) by page/index.html.
 * capture.mjs drives it through window.__refCapture.
 *
 * Frame semantics deliberately mirror tests/harness/run_sb3.js:
 *   - Date.now()/performance.now() are a virtual clock advanced by 1000/fps.
 *   - Math.random() is the SPEC 4 LCG (1664525, 1013904223); VM-internal id
 *     generation draws from a second stream so it cannot desync the project's
 *     sequence.
 *   - setTimeout()/clearTimeout() are a virtual queue keyed on the virtual clock.
 *   - runtime.sequencer.timer allows exactly one pass over the thread list per
 *     frame, and warp procedures run to completion within that pass
 *     (TurboWarp-like: with the frozen clock their timers never expire), with a
 *     hard block-execution cap per warp thread that aborts the capture loudly
 *     instead of silently truncating.
 *   - The unbound "is TurboWarp?" reporter returns true and "is compiled?"
 *     false, matching TurboWarp's runtime without its compiler.
 *   - "days since 2000" and "current ()" read a fixed virtual instant
 *     (state.clockBase) plus the frame's virtual time instead of the real clock.
 *   - runtime._step() is called exactly once per frame and vm.greenFlag() runs
 *     before frame 0.
 */
(function () {
    'use strict';

    const STAGE_WIDTH = 480;
    const STAGE_HEIGHT = 360;

    // Captured before the virtual clock replaces them, so the harness can
    // measure real time and yield to the browser's own task queue.
    const realNow = performance.now.bind(performance);
    const realSetTimeout = window.setTimeout.bind(window);

    const state = {
        fps: 30,
        seed: 0,
        virtualNow: 0,
        virtualTimers: new Map(),
        nextTimerId: 1,
        penOps: [],
        soundEvents: [],
        stepTimes: [],
        lastAnswer: '',
        pendingQuestions: 0,
        penTotal: 0,
        soundTotal: 0,
        unresolvedStamps: 0,
        monitorThreads: 0,
        warpBudget: 50000000,
        warpOverrun: null,
        clockBase: 1577836800000,
        frame: -1,
        lastPng: null,
        initMs: 0,
        loadMs: 0,
        skinWarmAttempts: 0,
        vm: null,
        runtime: null,
        renderer: null,
        canvas: null,
        audioEngine: null,
        timerClass: null,
        glInfo: null,
        error: null
    };

    // -----------------------------------------------------------------
    // JSON value normalisation (same rules as tests/harness/run_sb3.js)
    // -----------------------------------------------------------------

    function normalizeNumber (value) {
        if (typeof value === 'number') {
            if (!Number.isFinite(value)) return null;
            if (Object.is(value, -0)) return 0;
            return value;
        }
        return value;
    }

    function normalizeValue (value) {
        if (typeof value === 'number') return normalizeNumber(value);
        if (value === undefined) return null;
        return value;
    }

    // -----------------------------------------------------------------
    // Deterministic clock, timers and randomness
    // -----------------------------------------------------------------

    function installVirtualClock () {
        Date.now = () => state.virtualNow;
        performance.now = () => state.virtualNow;
    }

    function installVirtualTimers () {
        const setVirtualTimeout = (fn, ms) => {
            const id = state.nextTimerId++;
            const delay = Number.isFinite(Number(ms)) ? Math.max(0, Number(ms)) : 0;
            state.virtualTimers.set(id, {id, due: state.virtualNow + delay, fn});
            return id;
        };
        const clearVirtualTimeout = id => {
            state.virtualTimers.delete(id);
        };
        const runDueTimers = now => {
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
        state.setVirtualTimeout = setVirtualTimeout;
        state.clearVirtualTimeout = clearVirtualTimeout;
        state.runDueTimers = runDueTimers;
        window.setTimeout = setVirtualTimeout;
        window.clearTimeout = clearVirtualTimeout;
    }

    function installRandom (runtime, seed) {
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
        // Scratch-visible operations that consume randomness. Wrapping only
        // these keeps VM-internal uid() generation off the shared stream.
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

    function installSequencer (runtime, fps) {
        runtime.currentStepTime = 1000 / fps;
        // One full pass over the thread list per frame: the first budget check
        // sees 0 ms elapsed, every later one is far past the work budget.
        // Every live thread therefore advances once per frame, and threads that
        // were started mid-pass still get their first step in the same pass
        // (the pass loop re-reads the live thread list).
        runtime.sequencer.timer = {
            start () { this._calls = 0; },
            timeElapsed () { return this._calls++ === 0 ? 0 : 1e9; }
        };
        // Warp semantics: TurboWarp runs warp ("run without screen refresh")
        // procedures to completion within one frame. With the virtual clock
        // frozen, the sequencer's own checks against Sequencer.WARP_TIME always
        // see 0 elapsed, so warp threads already run to completion here; the
        // installWarpGuard below replaces the old per-frame tick budget with a
        // hard block-execution cap that aborts the capture loudly if a warp
        // thread would spin forever.
    }

    // -----------------------------------------------------------------
    // TurboWarp semantics: how the project detects its runtime
    // -----------------------------------------------------------------

    function installTurboWarpFlags (runtime) {
        // Upstream scratch-vm falls back to 0 for an unbound argument reporter.
        // TurboWarp additionally answers its own runtime probes: an unbound
        // "is TurboWarp?" reporter is true and "is compiled?" is true only when
        // its compiler is enabled. This capture runs the interpreter, so
        // "is TurboWarp?" is true (TurboWarp-like semantics, e.g. mast3d's
        // resolution branch) and "is compiled?" is false.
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

    // -----------------------------------------------------------------
    // Virtual date blocks: days since 2000 and current ()
    // -----------------------------------------------------------------

    function installVirtualDateBlocks (runtime) {
        // Upstream reads the real clock through `new Date()`, which ignores the
        // virtual Date.now/performance.now. Both blocks read a fixed virtual
        // instant instead: state.clockBase (2020-01-01T00:00:00Z) plus the
        // frame's virtual milliseconds, so every run sees the same calendar and
        // per-frame deltas (dt) land exactly on 1000/fps. Anything that only
        // consumes differences, like mast3d's "dt", is unaffected by the base.
        const epoch2000 = new Date(2000, 0, 1); // months are 0-indexed, like upstream
        const virtualDate = () => new Date(state.clockBase + state.virtualNow);
        const msPerDay = 24 * 60 * 60 * 1000;

        runtime._primitives['sensing_dayssince2000'] = function () {
            const today = virtualDate();
            const dstAdjust = today.getTimezoneOffset() - epoch2000.getTimezoneOffset();
            let msSinceStart = today.valueOf() - epoch2000.valueOf();
            msSinceStart += ((today.getTimezoneOffset() - dstAdjust) * 60 * 1000);
            return msSinceStart / msPerDay;
        };

        runtime._primitives['sensing_current'] = function (args) {
            const menuOption = String(args.CURRENTMENU).toLowerCase();
            const date = virtualDate();
            switch (menuOption) {
            case 'year': return date.getFullYear();
            case 'month': return date.getMonth() + 1;
            case 'date': return date.getDate();
            case 'dayofweek': return date.getDay() + 1;
            case 'hour': return date.getHours();
            case 'minute': return date.getMinutes();
            case 'second': return date.getSeconds();
            }
            return 0;
        };
    }

    // -----------------------------------------------------------------
    // Warp runaway guard: hard block-execution cap per warp thread
    // -----------------------------------------------------------------

    function installWarpGuard (runtime) {
        // Every block execution runs a primitive, so wrapping all primitives
        // counts blocks exactly. Only warp frames count, per thread, per frame.
        // The cap is generous (50,000,000 by default): heavy real work such as
        // mast3d's textured fill is under a million blocks per frame, so hitting
        // the cap means a warp thread would spin forever against the frozen
        // clock, and that must abort the capture loudly rather than silently
        // truncate. installWarpGuard runs last so it wraps every other patch.
        state.warpExecCounts = new Map();
        for (const opcode of Object.keys(runtime._primitives)) {
            const original = runtime._primitives[opcode];
            runtime._primitives[opcode] = function (args, util) {
                const thread = util && util.thread;
                if (thread) {
                    const frame = thread.peekStackFrame ? thread.peekStackFrame() : null;
                    if (frame && frame.warpMode) {
                        let count = (state.warpExecCounts.get(thread) || 0) + 1;
                        state.warpExecCounts.set(thread, count);
                        if (count > state.warpBudget) {
                            if (!state.warpOverrun) {
                                state.warpOverrun = {
                                    frame: state.frame,
                                    opcode,
                                    target: thread.target ? thread.target.getName() : 'unknown target',
                                    script: describeScript(thread),
                                    executions: count
                                };
                            }
                            const overrun = state.warpOverrun;
                            throw new Error('warp thread exceeded the block-execution cap ' +
                                `(${overrun.executions} > ${state.warpBudget}) on ${overrun.target}` +
                                ` [${overrun.script}] at ${overrun.opcode}; the capture is aborted ` +
                                'rather than silently truncated');
                        }
                    }
                }
                return original.call(this, args, util);
            };
        }
        state.clearWarpExecCounts = () => state.warpExecCounts.clear();
    }

    function installSynchronousSoundPatch (runtime) {
        // Volume/effect blocks hand back an already-resolved promise in
        // scratch-vm, which costs a frame each. SPEC 4 does not list them as
        // yielding blocks, so drop the promise and keep the state update.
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

    // -----------------------------------------------------------------
    // Audio: an engine with no device, recording every play call
    // -----------------------------------------------------------------

    function makeAudioEngine () {
        // No audio device and no decoding: scratch-vm copies soundPlayer.buffer
        // back onto the sound record (load-sound.js), so returning the project's
        // own metadata here keeps sound.sampleCount/sound.rate exactly as the
        // sb3 declares them, which is what play_sound_until_done waits on
        // (docs/SPEC.md 4: "the sound duration from asset metadata").
        let nextPlayerId = 1;

        class RecordingSoundBank {
            constructor () {
                this.players = new Map();
            }
            addSoundPlayer (player) {
                this.players.set(player.id, player);
                return player.id;
            }
            getSoundPlayer (id) {
                return this.players.get(id);
            }
            playSound (target, soundId) {
                const player = this.players.get(soundId);
                let durationMs = 1000 / state.fps;
                if (player && player.buffer && Number.isFinite(player.buffer.sampleRate) &&
                    player.buffer.sampleRate > 0 && player.buffer.length > 0) {
                    durationMs = Math.max(durationMs,
                        1000 * player.buffer.length / player.buffer.sampleRate);
                }
                // The target index into the frame's targets array is only known
                // after the step (clones may appear this frame); record the
                // drawable and soundId now, resolve both in buildSnapshot.
                state.soundEvents.push({
                    drawableId: target ? target.drawableID : -1,
                    soundId,
                    volume: normalizeNumber(target ? target.volume : 100),
                    loops: 1
                });
                state.soundTotal++;
                return new Promise(resolve => {
                    state.setVirtualTimeout(resolve, durationMs);
                });
            }
            stopAllSounds () {}
            stop () {}
            // deprecated RenderedTarget#audioPlayer alias
            play (target, soundId) {
                return this.playSound(target, soundId);
            }
            setEffects () {}
            setVolume () {}
            dispose () {}
        }

        const engine = {
            decodeSoundPlayer (sound) {
                return Promise.resolve({
                    id: nextPlayerId++,
                    buffer: {
                        sampleRate: Number(sound && sound.rate) || 44100,
                        length: Number(sound && sound.sampleCount) || 0
                    }
                });
            },
            createBank () {
                return new RecordingSoundBank();
            },
            getLoudness () {
                return 0;
            },
            setVolume () {},
            dispose () {}
        };
        return engine;
    }

    // -----------------------------------------------------------------
    // Pen capture: wrap the renderer's pen API
    // -----------------------------------------------------------------

    function penColorInt (attributes) {
        const color = (attributes && attributes.color4f) || [0, 0, 1, 1];
        const channel = value => Math.max(0, Math.min(255, Math.round(Number(value) * 255) || 0));
        return (channel(color[0]) << 16) | (channel(color[1]) << 8) | channel(color[2]);
    }

    // Pen alpha from penAttributes.color4f[3]: 1 - transparency/100 in
    // scratch-vm (1 = opaque, 0 = fully transparent). scratch-render
    // premultiplies RGB by this, so a transparent "fog" op paints nothing.
    function penAlpha (attributes) {
        const color = (attributes && attributes.color4f) || [0, 0, 1, 1];
        const alpha = Number(color[3]);
        return Number.isFinite(alpha) ? Math.round(alpha * 1e6) / 1e6 : 1;
    }

    function penSize (attributes) {
        const diameter = attributes && attributes.diameter;
        return Number.isFinite(diameter) ? diameter : 1;
    }

    function findTargetByDrawable (drawableId) {
        if (!state.runtime || drawableId < 0) return null;
        for (const target of state.runtime.targets) {
            if (target && target.drawableID === drawableId) return target;
        }
        return null;
    }

    function installPenCapture (renderer) {
        const originalLine = renderer.penLine.bind(renderer);
        const originalPoint = renderer.penPoint.bind(renderer);
        const originalStamp = renderer.penStamp.bind(renderer);
        const originalClear = renderer.penClear.bind(renderer);
        const round = value => (Number.isFinite(value) ? value : 0);

        renderer.penLine = function (penSkinId, attributes, x0, y0, x1, y1) {
            state.penOps.push({
                op: 'line',
                x1: round(x0),
                y1: round(y0),
                x2: round(x1),
                y2: round(y1),
                color: penColorInt(attributes),
                a: penAlpha(attributes),
                size: penSize(attributes)
            });
            state.penTotal++;
            return originalLine(penSkinId, attributes, x0, y0, x1, y1);
        };

        renderer.penPoint = function (penSkinId, attributes, x, y) {
            state.penOps.push({
                op: 'dot',
                x: round(x),
                y: round(y),
                color: penColorInt(attributes),
                a: penAlpha(attributes),
                size: penSize(attributes)
            });
            state.penTotal++;
            return originalPoint(penSkinId, attributes, x, y);
        };

        renderer.penStamp = function (penSkinId, stampId) {
            const target = findTargetByDrawable(stampId);
            state.penOps.push({
                op: 'stamp',
                x: target ? round(target.x) : 0,
                y: target ? round(target.y) : 0,
                drawableId: stampId,
                costume: target ? target.currentCostume + 1 : 1,
                size: target ? round(target.size) : 100,
                direction: target ? round(target.direction) : 90
            });
            state.penTotal++;
            return originalStamp(penSkinId, stampId);
        };

        renderer.penClear = function (penSkinId) {
            state.penOps.push({op: 'clear'});
            state.penTotal++;
            return originalClear(penSkinId);
        };
    }

    // -----------------------------------------------------------------
    // Frame snapshot (docs/SPEC.md 4.1 + host extensions)
    // -----------------------------------------------------------------

    function orderedTargets (runtime) {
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

    let drawableIndex = new Map();

    function indexOfDrawable (drawableId) {
        const index = drawableIndex.get(drawableId);
        return index === undefined ? -1 : index;
    }

    function targetSnapshot (target) {
        const variables = [];
        const lists = [];
        for (const id of Object.keys(target.variables).sort()) {
            const variable = target.variables[id];
            if (!variable || variable.type === 'broadcast_msg') continue;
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

        return {
            name: target.getName(),
            clone: !target.isOriginal,
            x: normalizeNumber(target.x),
            y: normalizeNumber(target.y),
            direction: normalizeNumber(target.direction),
            size: normalizeNumber(target.size),
            visible: !!target.visible,
            costume: target.currentCostume + 1,
            volume: normalizeNumber(target.volume),
            effects: Object.fromEntries(effects),
            variables: Object.fromEntries(variables),
            lists: Object.fromEntries(lists),
            say: sayText === '' ? null : sayText,
            say_kind: bubble && typeof bubble.type === 'string' ? bubble.type : null,
            pen_down: !!(penState && penState.penDown)
        };
    }

    const HAT_DESCRIPTIONS = {
        event_whenflagclicked: () => 'whenflagclicked',
        event_whenthisspriteclicked: () => 'whenthisspriteclicked',
        event_whenstageclicked: () => 'whenstageclicked',
        control_start_as_clone: () => 'whenIstartasaclone',
        event_whenbroadcastreceived: block => {
            const field = block.fields && block.fields.BROADCAST_OPTION;
            return `whenbroadcastreceived:${field ? field.value : ''}`;
        },
        event_whenkeypressed: block => {
            const field = block.fields && block.fields.KEY_OPTION;
            return `whenkeypressed:${field ? field.value : ''}`;
        },
        event_whenbackdropswitchesto: block => {
            const field = block.fields && block.fields.BACKDROP;
            return `whenbackdropswitchesto:${field ? field.value : ''}`;
        },
        event_whengreaterthan: block => {
            const field = block.fields && block.fields.WHENGREATERTHANMENU;
            return `whengreaterthan:${field ? field.value : ''}`;
        },
        procedures_definition: block => {
            const proccode = block.mutation && block.mutation.proccode;
            return `define:${proccode || ''}`;
        }
    };

    function describeScript (thread) {
        const target = thread.target;
        const blocks = target && target.blocks;
        const block = blocks && thread.topBlock ? blocks.getBlock(thread.topBlock) : null;
        if (!block) return thread.topBlock ? `unknown:${thread.topBlock}` : 'unknown';
        const describe = HAT_DESCRIPTIONS[block.opcode];
        return describe ? describe(block) : block.opcode;
    }

    function threadState (status) {
        switch (status) {
        case 0: return 'running'; // STATUS_RUNNING
        case 1: return 'waiting'; // STATUS_PROMISE_WAIT: waiting on a timer/promise
        case 2: return 'running'; // STATUS_YIELD: resumes next frame
        case 3: return 'running'; // STATUS_YIELD_TICK: resumes next frame
        case 4: return 'done';
        default: return 'waiting';
        }
    }

    function buildPenOps () {
        return state.penOps.map(record => {
            if (record.op !== 'stamp') return record;
            const index = indexOfDrawable(record.drawableId);
            if (index < 0) state.unresolvedStamps++;
            return {
                op: 'stamp',
                x: record.x,
                y: record.y,
                target: index,
                costume: record.costume,
                size: record.size,
                direction: record.direction
            };
        });
    }

    function buildSnapshot (frame) {
        const runtime = state.runtime;
        const targets = orderedTargets(runtime);
        drawableIndex = new Map();
        targets.forEach((target, index) => {
            if (target && target.drawableID !== undefined) drawableIndex.set(target.drawableID, index);
        });

        const resolveSoundEvent = record => {
            const target = findTargetByDrawable(record.drawableId);
            const sounds = (target && target.sprite && target.sprite.sounds) || [];
            const sound = sounds.find(candidate => candidate.soundId === record.soundId);
            return {
                asset: sound ? String(sound.md5 || `${sound.assetId}.${sound.dataFormat}`) : null,
                volume: record.volume,
                loops: record.loops,
                target: indexOfDrawable(record.drawableId)
            };
        };

        const threadList = runtime.threads;
        state.monitorThreads = 0;
        const threads = [];
        for (const thread of threadList) {
            if (thread.updateMonitor) {
                state.monitorThreads++;
                continue;
            }
            const target = thread.target;
            threads.push({
                target: target ? target.getName() : null,
                target_index: target ? indexOfDrawable(target.drawableID) : -1,
                script: describeScript(thread),
                state: threadState(thread.status)
            });
        }

        const mouse = runtime.ioDevices.mouse;
        return {
            frame,
            targets: targets.map(targetSnapshot),
            timer: normalizeNumber(runtime.ioDevices.clock.projectTimer()),
            answer: state.lastAnswer,
            mouse: {
                x: normalizeNumber(mouse.getScratchX()),
                y: normalizeNumber(mouse.getScratchY()),
                down: !!mouse.getIsDown()
            },
            clones: runtime.targets.filter(target => !target.isOriginal).length,
            pen: buildPenOps(),
            sounds: state.soundEvents.map(resolveSoundEvent),
            threads
        };
    }

    // -----------------------------------------------------------------
    // Public API
    // -----------------------------------------------------------------

    async function init (options) {
        const started = realNow();
        state.fps = Number(options.fps) > 0 ? Number(options.fps) : 30;
        state.seed = Number.isFinite(Number(options.seed)) ? Number(options.seed) : 0;
        if (Number.isFinite(Number(options.warpBudget)) && Number(options.warpBudget) > 0) {
            state.warpBudget = Math.floor(Number(options.warpBudget));
        }

        installVirtualClock();

        const canvas = document.getElementById('stage');
        if (!canvas) throw new Error('stage canvas missing');
        canvas.width = STAGE_WIDTH;
        canvas.height = STAGE_HEIGHT;
        state.canvas = canvas;

        const renderer = new window.ScratchRender(canvas);
        if (!renderer || !renderer.gl) {
            throw new Error('scratch-render could not create a WebGL context');
        }
        state.renderer = renderer;

        const gl = renderer.gl;
        const debugInfo = gl.getExtension('WEBGL_debug_renderer_info');
        state.glInfo = {
            version: gl.getParameter(gl.VERSION),
            shadingLanguageVersion: gl.getParameter(gl.SHADING_LANGUAGE_VERSION),
            vendor: debugInfo ? gl.getParameter(debugInfo.UNMASKED_VENDOR_WEBGL) : gl.getParameter(gl.VENDOR),
            renderer: debugInfo ? gl.getParameter(debugInfo.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER),
            maxTextureSize: gl.getParameter(gl.MAX_TEXTURE_SIZE),
            contextLost: gl.isContextLost(),
            canvasWidth: canvas.width,
            canvasHeight: canvas.height,
            background: Array.from(renderer._backgroundColor4f || [1, 1, 1, 1]),
            devicePixelRatio: window.devicePixelRatio
        };

        const vm = new window.VirtualMachine();
        state.vm = vm;
        const runtime = vm.runtime;
        state.runtime = runtime;
        state.timerClass = runtime.sequencer.timer.constructor;

        // The scratch-storage UMD build exposes the class as a named export
        // of its namespace object.
        const StorageNamespace = window.ScratchStorage;
        const StorageCtor = StorageNamespace.ScratchStorage ||
            StorageNamespace.default || StorageNamespace;
        vm.attachStorage(new StorageCtor());
        vm.attachRenderer(renderer);
        // Bitmap costumes with bitmapResolution != 1 need the V2 bitmap
        // adapter, exactly as the Scratch GUI provides it.
        const SvgNamespace = window.ScratchSVGRenderer;
        const BitmapAdapterCtor = SvgNamespace.BitmapAdapter ||
            (SvgNamespace.default && SvgNamespace.default.BitmapAdapter);
        if (typeof BitmapAdapterCtor === 'function') {
            runtime.v2BitmapAdapter = new BitmapAdapterCtor();
        }
        state.audioEngine = makeAudioEngine();
        vm.attachAudioEngine(state.audioEngine);

        installSequencer(runtime, state.fps);

        runtime.on('QUESTION', question => {
            if (question !== null && question !== undefined) state.pendingQuestions++;
        });
        runtime.on('ANSWER', answer => {
            state.lastAnswer = String(answer);
        });

        const loadStarted = realNow();
        const response = await fetch(options.projectUrl, {cache: 'no-store'});
        if (!response.ok) throw new Error(`project fetch failed: ${response.status}`);
        const buffer = await response.arrayBuffer();
        await vm.loadProject(buffer);
        state.loadMs = realNow() - loadStarted;

        // scratch-render creates SVG skins synchronously but decodes each SVG
        // image asynchronously; loadProject resolves before those decodes
        // finish, so frame 0 can otherwise draw before the SVG costumes exist
        // (physics frame 0 comes out as the bare backdrop). Wait for every SVG
        // skin to finish loading before the first frame runs.
        const skinWaitStarted = realNow();
        for (;;) {
            const pending = Object.values(renderer._allSkins || {}).some(skin =>
                skin && skin._svgImage && !skin._svgImageLoaded && !skin._svgImage.complete);
            if (!pending) break;
            if (realNow() - skinWaitStarted > 30000) {
                throw new Error('SVG costumes did not finish loading before frame 0');
            }
            await new Promise(resolve => realSetTimeout(resolve, 10));
        }

        // scratch-vm leaves the scratch-coordinate mouse fields undefined
        // until the first postData call; SPEC 4.1 starts the mouse at (0, 0).
        // Set them directly, as tests/harness/run_sb3.js does, so no click
        // pick/hat activation happens during setup.
        const mouseDevice = runtime.ioDevices.mouse;
        mouseDevice._clientX = STAGE_WIDTH / 2;
        mouseDevice._clientY = STAGE_HEIGHT / 2;
        mouseDevice._scratchX = 0;
        mouseDevice._scratchY = 0;

        installPenCapture(renderer);
        installVirtualTimers();
        installSynchronousSoundPatch(runtime);
        const resetRandom = installRandom(runtime, state.seed);
        installVirtualDateBlocks(runtime);
        installTurboWarpFlags(runtime);
        installWarpGuard(runtime);
        if (typeof options.autoAnswer === 'string' && options.autoAnswer !== '') {
            runtime.on('QUESTION', question => {
                if (question === null || question === undefined) return;
                state.pendingQuestions = Math.max(0, state.pendingQuestions - 1);
                state.lastAnswer = options.autoAnswer;
                runtime.emit('ANSWER', state.lastAnswer);
            });
        }
        resetRandom();
        await warmSkins();
        vm.greenFlag();

        state.initMs = realNow() - started;
        return {
            initMs: state.initMs,
            loadMs: state.loadMs,
            gl: state.glInfo,
            targets: runtime.targets.length,
            extensions: Object.keys(runtime._primitives).filter(opcode =>
                opcode.indexOf('pen_') === 0).length > 0 ? ['pen'] : []
        };
    }

    /* A costume skin is rasterised asynchronously, so a draw that lands before
     * it is resident silently drops that sprite: the first captured frame then
     * shows the stage without the sprites it should have. Draw until every
     * visible target has a skin of its own, so frame 0 is a drawn frame. */
    async function warmSkins () {
        const renderer = state.renderer;
        const runtime = state.runtime;
        for (let attempt = 0; attempt < 400; attempt++) {
            let ready = true;
            for (const target of runtime.targets) {
                if (target.isStage || !target.visible) continue;
                let size = null;
                try {
                    size = renderer.getCurrentSkinSize(target.drawableID);
                } catch (error) {
                    size = null;
                }
                if (!size || !(size[0] > 0) || !(size[1] > 0)) {
                    ready = false;
                    break;
                }
            }
            renderer.draw();
            if (ready) {
                state.skinWarmAttempts = attempt;
                return;
            }
            await new Promise(resolve => realSetTimeout(resolve, 5));
        }
        state.skinWarmAttempts = -1;
    }

    async function step (frame) {
        state.frame = frame;
        state.virtualNow = frame * 1000 / state.fps;
        state.penOps.length = 0;
        state.soundEvents.length = 0;
        state.lastPng = null;

        state.runDueTimers(state.virtualNow);
        // Let promise resolutions from the previous frame land before stepping,
        // mirroring the harness's setImmediate drain.
        await new Promise(resolve => realSetTimeout(resolve, 0));

        const renderer = state.renderer;
        renderer.requestSnapshot(png => {
            state.lastPng = png;
        });
        const started = realNow();
        state.runtime._step();
        state.clearWarpExecCounts();
        if (state.warpOverrun) {
            const overrun = state.warpOverrun;
            throw new Error('warp thread exceeded the block-execution cap ' +
                `(${overrun.executions} > ${state.warpBudget}) on ${overrun.target}` +
                ` [${overrun.script}] at ${overrun.opcode} in frame ${overrun.frame}; ` +
                'the capture is aborted rather than silently truncated');
        }
        const elapsed = realNow() - started;
        state.stepTimes.push(elapsed);

        const trace = buildSnapshot(frame);
        return {
            png: state.lastPng,
            trace,
            stepMs: elapsed,
            penOps: trace.pen.length,
            sounds: trace.sounds.length
        };
    }

    async function meta () {
        const runtime = state.runtime;
        return {
            gl: state.glInfo,
            canvas: {width: state.canvas.width, height: state.canvas.height},
            initMs: state.initMs,
            loadMs: state.loadMs,
            skinWarmAttempts: state.skinWarmAttempts,
            penTotal: state.penTotal,
            soundTotal: state.soundTotal,
            unresolvedStamps: state.unresolvedStamps,
            monitorThreads: state.monitorThreads,
            targets: runtime ? runtime.targets.length : 0,
            projectTimer: runtime ? normalizeNumber(runtime.ioDevices.clock.projectTimer()) : null,
            imports: runtime ? runtime.importedProjects || null : null,
            devicePixelRatio: window.devicePixelRatio,
            error: state.error
        };
    }

    window.__refCapture = {init, step, meta, state};
})();
