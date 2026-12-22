// Performance measurement against TurboWarp and number formatting.

import fs from 'node:fs';
import path from 'node:path';
import {
    REPO, BENCH, S2L, SetupError, log, tail, run, runChecked, parseJsonOutput
} from './common.mjs';

export function runEngine(opts, p, projDir, frames, repeat, warmup = 0) {
    const args = [
        'engine', projDir,
        '--frames', String(frames),
        '--repeat', String(repeat),
        '--fencing',
        '--json'
    ];
    if (warmup > 0) args.push('--warmup', String(warmup));
    const res = run(BENCH, args, { timeout: 180000 });
    const data = parseJsonOutput(res.stdout);
    if (res.status !== 0 || !data || typeof data.step_ms !== 'number') {
        throw new SetupError(`bench engine ${p} (${frames} frames) failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return data;
}

export function runEngineWithRetry(opts, p, projDir, frames, repeat, warmup = 0) {
    let lastError = null;
    for (let attempt = 1; attempt <= 3; attempt++) {
        try {
            return runEngine(opts, p, projDir, frames, repeat, warmup);
        } catch (error) {
            lastError = error;
            if (attempt < 3) log(`${error.message}; retrying`);
        }
    }
    throw lastError;
}

export function perfProject(opts, p, captureDir) {
    const projectFile = path.join(opts.real, `${p}.sb3`);
    const projDir = path.join(opts.work, 'decompiled', p);
    const perfDir = path.join(opts.work, 'perf');
    fs.rmSync(projDir, { recursive: true, force: true });
    fs.mkdirSync(perfDir, { recursive: true });
    runChecked(`decompile ${p}`, S2L, ['decompile', projectFile, '-o', projDir, '-O', '3']);

    let engine;
    let engineInfo;
    if (p === 'mast3d') {
        // Frame 0 decodes the texture lists (~10 s). --warmup 1 runs it untimed
        // and the 9 timed frames are the steady step directly. Subtracting a
        // separate frame-0 run from a 30-frame run is unreliable (the second
        // run's frame 0 is faster on a warm cache, which drove the derived
        // steady step negative) and 20+ frame runs intermittently hit the C
        // VM's fiber allocation failure ("not enough memory").
        const steadyFrames = 9;
        log(`perf ${p}: bench engine ${steadyFrames} frames after 1 warmup (frame 0 texture decode), windowed ${opts.frames} frames x ${opts.repeat}, TurboWarp 120/180 x ${opts.repeat}`);
        const raw = runEngineWithRetry(opts, p, projDir, steadyFrames, 1, 1);
        engineInfo = {
            harness: 'bench engine --fencing --warmup 1',
            frames: steadyFrames,
            repeats: 1,
            warmupFrames: 1,
            steadyFrames,
            steadyDerived: false,
            stepMs: raw.step_ms
        };
        engine = { stepMs: raw.step_ms, bestStepMs: raw.step_ms, spreadPct: null, raw };
    } else {
        const engineFrames = 300;
        log(`perf ${p}: bench engine ${engineFrames} frames x ${opts.repeat}, windowed ${opts.frames} frames x ${opts.repeat}, TurboWarp 120/180 x ${opts.repeat}`);
        const raw = runEngine(opts, p, projDir, engineFrames, opts.repeat);
        const best = typeof raw.max_fps === 'number' && raw.max_fps > 0 ? 1000 / raw.max_fps : raw.step_ms;
        engineInfo = {
            harness: 'bench engine --fencing',
            frames: engineFrames,
            repeats: opts.repeat,
            stepMsMedian: raw.step_ms,
            stepMsBest: best,
            spreadPct: raw.spread_pct ?? null,
            startupMs: raw.startup_ms ?? null,
            steadyDerived: false,
            stepMs: raw.step_ms
        };
        engine = { stepMs: raw.step_ms, bestStepMs: best, spreadPct: raw.spread_pct ?? null, raw };
    }
    fs.writeFileSync(path.join(perfDir, `${p}_engine.json`), JSON.stringify({ ...engineInfo, raw: engine.raw }, null, 2) + '\n');

    const windowedPath = path.join(perfDir, `${p}_windowed.json`);
    const windowedRes = run(BENCH, [
        'windowed', projDir,
        '--trace', path.join(captureDir, 'trace.jsonl'),
        '--frames', String(opts.frames),
        '--renderer', 'gpu',
        '--no-ui',
        '--repeat', String(opts.repeat),
        '--json'
    ]);
    const windowed = parseJsonOutput(windowedRes.stdout);
    if (windowedRes.status !== 0 || !windowed) {
        throw new SetupError(`bench windowed ${p} failed (exit ${windowedRes.status}): ${tail(windowedRes.stderr || windowedRes.stdout)}`);
    }
    fs.writeFileSync(windowedPath, JSON.stringify(windowed, null, 2) + '\n');

    const twDir = path.join(opts.work, 'turbowarp');
    fs.mkdirSync(twDir, { recursive: true });
    const html = path.join(twDir, `${p}.html`);
    runChecked(`pack ${p}`, process.execPath, [
        path.join(REPO, 'bench', 'turbowarp', 'pack.js'), projectFile, html
    ], { env: { NODE_PATH: opts.twNodeModules }, timeout: 180000 });
    const twRes = run(process.execPath, [
        path.join(REPO, 'bench', 'turbowarp', 'bench.js'), html,
        '--frames', '120', '--skip', '180', '--repeat', String(opts.repeat), '--json'
    ], { env: { NODE_PATH: opts.twNodeModules } });
    const tw = parseJsonOutput(twRes.stdout);
    if (twRes.status !== 0 || !tw) {
        throw new SetupError(`TurboWarp bench ${p} failed (exit ${twRes.status}): ${tail(twRes.stderr || twRes.stdout)}`);
    }
    const twPath = path.join(perfDir, `${p}_turbowarp.json`);
    fs.writeFileSync(twPath, JSON.stringify(tw, null, 2) + '\n');

    const engineStep = engine.stepMs;
    const ourFrame = windowed.frame_ms;
    const twStep = tw.steady.step_ms_median;
    const twDraw = tw.steady.draw_ms_median;
    const twFrame = twStep + twDraw;
    const twStepOnly = tw.batch.step_excl_draw_ms;
    const twDrawHot = tw.batch.draw_hot_ms;
    return {
        project: p,
        engine: engineInfo,
        windowed: {
            frameMs: windowed.frame_ms,
            renderMs: windowed.render_ms,
            presentMs: windowed.present_ms,
            fps: windowed.fps,
            frames: windowed.frames,
            direct: windowed.direct
        },
        ours: {
            stepMs: engineStep,
            bestStepMs: engine.bestStepMs,
            stepSpreadPct: engine.spreadPct,
            drawMs: windowed.render_ms,
            frameMs: ourFrame
        },
        turbowarp: {
            steadyStepMs: twStep,
            steadyDrawMs: twDraw,
            steadyFrameMs: twFrame,
            batchStepOnlyMs: twStepOnly,
            batchDrawHotMs: twDrawHot,
            checks: tw.checks,
            fps: tw.fps
        },
        ratios: {
            stepVsTwSteady: engineStep / twStep,
            drawVsTwSteady: windowed.render_ms / twDraw,
            frameVsTwSteady: windowed.frame_ms / twFrame,
            stepVsTwBatch: engineStep / twStepOnly,
            drawVsTwBatch: windowed.render_ms / twDrawHot
        }
    };
}

export function formatNumber(value, digits = 4) {
    if (value === null || value === undefined || !Number.isFinite(value)) return '—';
    return Number(value).toFixed(digits);
}

export function formatPercent(value, digits = 4) {
    if (value === null || value === undefined || !Number.isFinite(value)) return '—';
    return `${(value * 100).toFixed(digits)}%`;
}
