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
const crypto = require('crypto');
const { performance } = require('perf_hooks');
const { die, parseArgs, findVmRoot, loadVm, readProjectJson, readCostumeSizes } = require('./lib/cli');
const {
    attachCostumeDimensions, installBoundsPatch, installMousePatch,
    installVirtualTimers, installSoundBanks, installLoudnessPatch,
    installHeadlessSizePatch, installSynchronousSoundPatch,
    installBackdropWaitPatch, installRandom
} = require('./lib/patches');
const { loadInputs, applyInputs } = require('./lib/inputs');
const { snapshot } = require('./lib/snapshot');

// scratch-vm's minilog writes to console.log (stdout).  Keep stdout reserved
// for trace JSON.
console.log = console.error;
console.info = console.error;
console.warn = console.error;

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

    // Warp timers use the VM's default Timer, whose clock is Date.now() and
    // therefore frozen by the virtual clock.  Measure real elapsed time for
    // warp timers instead: a fast warp loop must finish in one frame, as it
    // does in Scratch, while an unbounded loop still yields after 500 ms.
    const originalTimeElapsed = Timer.prototype.timeElapsed;
    Timer.prototype.timeElapsed = function () {
        if (runtime.threads && runtime.threads.some(thread => thread.warpTimer === this)) {
            if (this._s2lWarpStart === undefined) this._s2lWarpStart = performance.now();
            return performance.now() - this._s2lWarpStart;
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
