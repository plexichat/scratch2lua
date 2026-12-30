#!/usr/bin/env node
// Performance regression gate for the real-project engine workloads.
//
//   node tests/perf_gate.mjs [--projects game2048,physics,mast3d-res3,mast3d-q1,mast3d-q1-exe]
//       [--real DIR] [--work DIR] [--bench PATH] [--host PATH] [--s2l PATH]
//       [--thresholds FILE] [--json]
//
// Every run decompiles a fresh copy of each project with `s2l decompile -O 3`
// under --work, then measures bench workloads with `bench engine --fencing
// --json` and packaged-exe workloads with a fresh `scratchhost build`
// executable run headlessly with `--timing`, comparing the best of the
// configured repeats against tests/perf_thresholds.json.
// A quality-1 key-plan warning is fatal: the gate fails when the q1 or
// q1-exe workload looks too cheap to have fired its keys, even under
// threshold.  Exit status: 0 all workloads within threshold and no fatal
// warnings, 1 any workload over threshold or fatal warning, 2 setup, tool,
// project or measurement error.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const IS_WIN = process.platform === 'win32';
const HOME = process.env.HOME || process.env.USERPROFILE || os.homedir();
const BENCH_HINT = 'cmake -S bench -B build/bench -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build build/bench';
const ALL_WORKLOADS = ['game2048', 'physics', 'mast3d-res3', 'mast3d-q1', 'mast3d-q1-exe'];

function die(message, code = 2) {
    process.stderr.write(`perf_gate: ${message}\n`);
    process.exit(code);
}

function exists(file) {
    try { fs.accessSync(file); return true; } catch { return false; }
}

function isFile(file) {
    try { return fs.statSync(file).isFile(); } catch { return false; }
}

function isDir(dir) {
    try { return fs.statSync(dir).isDirectory(); } catch { return false; }
}

function resolveExe(candidate) {
    if (!candidate) return null;
    if (exists(candidate) && isFile(candidate)) return candidate;
    if (IS_WIN && !/\.exe$/i.test(candidate) && isFile(candidate + '.exe')) return candidate + '.exe';
    if (!IS_WIN && isFile(candidate + '.exe')) return candidate + '.exe';
    return candidate;
}

function tail(text, lines = 8) {
    return String(text || '').replace(/\r/g, '').trimEnd().split('\n').slice(-lines).join('\n');
}

function usage() {
    return [
        'usage: node tests/perf_gate.mjs [options]',
        '',
        '  --projects a,b         workloads to run (default: game2048,physics,mast3d-res3,mast3d-q1,mast3d-q1-exe)',
        '  --real DIR             real projects directory (default: $S2L_REAL_DIR or ~/.capy/work/ref/real)',
        '  --work DIR             scratch directory for fresh decompiles (default: build/perf_gate)',
        '  --bench PATH           bench binary (default: build/bench/bench[.exe])',
        '  --host PATH            scratchhost binary for packaged-exe workloads (default: build/host/scratchhost[.exe])',
        '  --s2l PATH             s2l binary (default: bin/s2l[.exe])',
        '  --thresholds FILE      threshold file (default: tests/perf_thresholds.json)',
        '  --timeout SECONDS      per-command timeout (default: 300)',
        '  --json                 print one machine-readable JSON report',
        '  --help                 show this text',
        '',
        'A missing bench or host binary prints the build command; nothing is built implicitly.',
        'A quality-1 key-plan warning (mast3d-q1 or mast3d-q1-exe) is fatal: the gate fails',
        'even when every workload is under its threshold.'
    ].join('\n');
}

function parseArgs(argv) {
    const opts = {
        projects: ALL_WORKLOADS.slice(),
        real: process.env.S2L_REAL_DIR || path.join(HOME, '.capy', 'work', 'ref', 'real'),
        work: path.join(ROOT, 'build', 'perf_gate'),
        bench: path.join(ROOT, 'build', 'bench', `bench${IS_WIN ? '.exe' : ''}`),
        host: path.join(ROOT, 'build', 'host', `scratchhost${IS_WIN ? '.exe' : ''}`),
        s2l: path.join(ROOT, 'bin', `s2l${IS_WIN ? '.exe' : ''}`),
        thresholds: path.join(HERE, 'perf_thresholds.json'),
        timeout: 300,
        json: false,
        hostExplicit: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) die(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--projects':
            opts.projects = next().split(',').map(s => s.trim()).filter(Boolean);
            if (opts.projects.length === 0) die('--projects needs at least one workload');
            break;
        case '--real': opts.real = path.resolve(next()); break;
        case '--work': opts.work = path.resolve(next()); break;
        case '--bench': opts.bench = path.resolve(next()); break;
        case '--host': opts.host = path.resolve(next()); opts.hostExplicit = true; break;
        case '--s2l': opts.s2l = path.resolve(next()); break;
        case '--thresholds': opts.thresholds = path.resolve(next()); break;
        case '--timeout': {
            const value = Number(next());
            if (!Number.isFinite(value) || value <= 0) die('--timeout needs a positive number of seconds');
            opts.timeout = value;
            break;
        }
        case '--json': opts.json = true; break;
        case '--help': case '-h': console.log(usage()); process.exit(0); break;
        default: die(`unknown option ${arg}\n${usage()}`);
        }
    }
    return opts;
}

function run(exe, args, opts = {}) {
    const started = Date.now();
    const res = spawnSync(exe, args, {
        cwd: opts.cwd || ROOT,
        encoding: 'utf8',
        timeout: opts.timeoutMs || 300000,
        maxBuffer: 64 * 1024 * 1024,
        env: { ...process.env, ...(opts.env || {}) }
    });
    const durationMs = Date.now() - started;
    if (res.error) {
        if (res.error.code === 'ETIMEDOUT') {
            return { status: -2, stdout: res.stdout || '', stderr: `timed out after ${Math.round((opts.timeoutMs || 300000) / 1000)}s`, durationMs };
        }
        return { status: -1, stdout: res.stdout || '', stderr: String(res.error), durationMs };
    }
    return { status: res.status, stdout: res.stdout || '', stderr: res.stderr || '', durationMs };
}

function parseBenchJson(stdout, stderr, workload) {
    const lines = String(stdout || '').replace(/\r/g, '').split('\n').map(s => s.trim()).filter(Boolean);
    for (let i = lines.length - 1; i >= 0; i--) {
        if (lines[i].startsWith('{')) {
            try {
                const parsed = JSON.parse(lines[i]);
                if (typeof parsed.step_ms === 'number') return parsed;
            } catch { /* keep looking */ }
        }
    }
    throw new Error(`bench produced no JSON for ${workload} (exit ${stderr ? 'nonzero' : '0'}): ${tail(stdout + '\n' + stderr)}`);
}

function luaString(value) {
    return JSON.stringify(String(value));
}

function parseKeyPlan(plan) {
    const entries = [];
    for (const token of String(plan || '').split(',')) {
        const item = token.trim();
        if (!item) continue;
        const colon = item.indexOf(':');
        if (colon < 1) throw new Error(`keys entry "${item}" must be frame:key`);
        const frame = Number(item.slice(0, colon));
        const key = item.slice(colon + 1);
        if (!Number.isInteger(frame) || frame < 0 || !key) {
            throw new Error(`keys entry "${item}" must be frame:key`);
        }
        entries.push({ frame, key });
    }
    entries.sort((a, b) => a.frame - b.frame);
    return entries;
}

function writeInputsWrapper(wrapperDir, projectDir, keyPlan) {
    fs.rmSync(wrapperDir, { recursive: true, force: true });
    fs.mkdirSync(wrapperDir, { recursive: true });
    const base = projectDir.replace(/\\/g, '/');
    const planLines = [];
    for (const entry of keyPlan) {
        planLines.push(`  [${entry.frame}] = { keys = { ${luaString(entry.key)} } },`);
    }
    const source = [
        '-- Generated by tests/perf_gate.mjs for the Mast3D quality-1 workload.',
        '-- It loads the fresh decompiled project and supplies the documented',
        '-- scratch.run inputs function so the frame-3 and frame-8 key taps fire.',
        `local base = ${luaString(base)}`,
        'package.path = base .. "/?.lua;" .. base .. "/?/init.lua;" .. base .. "/stdlib/?.lua;" ..',
        '  base .. "/stdlib/?/init.lua;" .. package.path',
        'local project = assert(loadfile(base .. "/project.lua"))()',
        'local scratch = require("scratch")',
        'local original_run = scratch.run',
        'local plan = {',
        ...planLines,
        '}',
        'scratch.run = function(p, options)',
        '  options = options or {}',
        '  options.inputs = function(frame)',
        '    return plan[frame] or {}',
        '  end',
        '  return original_run(p, options)',
        'end',
        'return project',
        ''
    ].join('\n');
    fs.writeFileSync(path.join(wrapperDir, 'project.lua'), source);
}

function decompileFresh(s2l, realDir, source, outDir, timeoutMs) {
    fs.rmSync(outDir, { recursive: true, force: true });
    fs.mkdirSync(path.dirname(outDir), { recursive: true });
    const sb3 = path.join(realDir, source);
    const res = run(s2l, ['decompile', sb3, '-o', outDir, '-O', '3'], { timeoutMs });
    if (res.status !== 0) {
        throw new Error(`decompile ${sb3} failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    if (!isFile(path.join(outDir, 'project.lua'))) {
        throw new Error(`decompile ${sb3} produced no project.lua in ${outDir}`);
    }
    return res.durationMs;
}

function measureBench(workload, cfg, projectDir, bench, timeoutMs) {
    const args = ['engine', projectDir, '--fencing'];
    if (cfg.warmup > 0) args.push('--warmup', String(cfg.warmup));
    args.push('--frames', String(cfg.frames), '--repeat', String(cfg.repeat), '--json');
    const res = run(bench, args, { timeoutMs });
    if (res.status !== 0) {
        throw new Error(`bench engine failed for ${workload} (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    const raw = parseBenchJson(res.stdout, res.stderr, workload);
    const repeat = cfg.repeat > 0 ? cfg.repeat : 1;
    let bestMs = raw.step_ms;
    let medianMs = raw.step_ms;
    let worstMs = raw.step_ms;
    let spreadPct = 0;
    if (repeat > 1) {
        if (typeof raw.max_fps === 'number' && raw.max_fps > 0) bestMs = 1000 / raw.max_fps;
        if (typeof raw.min_fps === 'number' && raw.min_fps > 0) worstMs = 1000 / raw.min_fps;
        spreadPct = typeof raw.spread_pct === 'number' ? raw.spread_pct : (bestMs > 0 ? (worstMs - bestMs) / bestMs * 100 : 0);
    }
    return {
        bestMs,
        medianMs,
        worstMs,
        spreadPct,
        startupMs: typeof raw.startup_ms === 'number' ? raw.startup_ms : null,
        peakMb: typeof raw.peak_mb === 'number' ? raw.peak_mb : null,
        repeats: repeat,
        commandMs: res.durationMs,
        raw
    };
}

function parseTiming(stdout, stderr, workload) {
    const text = String(stdout || '').replace(/\r/g, '');
    const match = /^timing:\s+frames\s+(\d+)\s+step_ms\s+([0-9.]+)\s+render_ms\s+([0-9.]+)\s+step_render_ms\s+([0-9.]+)\s*$/m.exec(text);
    if (!match) {
        throw new Error(`packaged exe produced no timing line for ${workload}: ${tail(stdout + '\n' + stderr)}`);
    }
    const timing = {
        frames: Number(match[1]),
        stepMs: Number(match[2]),
        renderMs: Number(match[3]),
        stepRenderMs: Number(match[4])
    };
    if (![timing.frames, timing.stepMs, timing.renderMs, timing.stepRenderMs].every(Number.isFinite)) {
        throw new Error(`packaged exe produced a non-finite timing line for ${workload}: ${match[0]}`);
    }
    return timing;
}

function measureExe(workload, cfg, projectDir, host, workDir, timeoutMs) {
    const exePath = path.join(workDir, `${workload}${IS_WIN ? '.exe' : ''}`);
    fs.rmSync(exePath, { force: true });
    const pack = run(host, ['build', projectDir, '-o', exePath], { timeoutMs });
    if (pack.status !== 0) {
        throw new Error(`pack failed for ${workload} (exit ${pack.status}): ${tail(pack.stderr || pack.stdout)}`);
    }
    if (!isFile(exePath)) {
        throw new Error(`pack reported success but ${exePath} is missing`);
    }
    const exeSize = fs.statSync(exePath).size;
    if (exeSize === 0) {
        throw new Error(`pack wrote an empty executable: ${exePath}`);
    }
    const repeats = cfg.repeat > 0 ? cfg.repeat : 1;
    const baseArgs = [
        '--no-window', '--renderer', 'cpu', '--no-audio',
        '--frames', String(cfg.frames), '--start-at', String(cfg.warmup || 0)
    ];
    const runOnce = (withKeys) => {
        const args = withKeys
            ? [...baseArgs, '--keys', cfg.keys, '--timing']
            : [...baseArgs, '--timing'];
        const label = withKeys ? workload : `${workload} without keys`;
        const res = run(exePath, args, { timeoutMs });
        if (res.status !== 0) {
            throw new Error(`packaged exe failed for ${label} (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
        }
        if (!/renderer: cpu/.test(res.stdout)) {
            throw new Error(`packaged exe did not report the CPU renderer for ${label}`);
        }
        if (!/audio: disabled/.test(res.stdout)) {
            throw new Error(`packaged exe did not report disabled audio for ${label}`);
        }
        const rendered = /rendered (\d+) frames/.exec(res.stdout);
        if (!rendered || Number(rendered[1]) !== cfg.frames) {
            throw new Error(`packaged exe rendered ${rendered ? rendered[1] : 'no'} frames for ${label}, expected ${cfg.frames}`);
        }
        const timing = parseTiming(res.stdout, res.stderr, label);
        if (timing.frames !== cfg.frames) {
            throw new Error(`packaged exe timed ${timing.frames} frames for ${label}, expected ${cfg.frames}`);
        }
        return { ...timing, durationMs: res.durationMs, stdout: res.stdout, stderr: res.stderr };
    };
    const runs = [];
    for (let i = 0; i < repeats; i++) {
        runs.push(runOnce(true));
    }
    runs.sort((a, b) => a.stepRenderMs - b.stepRenderMs);
    const best = runs[0];
    const worst = runs[runs.length - 1];
    const median = runs[Math.floor((runs.length - 1) / 2)];
    const noKeys = cfg.keys ? runOnce(false) : null;
    return {
        bestMs: best.stepRenderMs,
        medianMs: median.stepRenderMs,
        worstMs: worst.stepRenderMs,
        spreadPct: best.stepRenderMs > 0 ? (worst.stepRenderMs - best.stepRenderMs) / best.stepRenderMs * 100 : 0,
        stepMs: best.stepMs,
        renderMs: best.renderMs,
        noKeysMs: noKeys ? noKeys.stepRenderMs : null,
        noKeysStepMs: noKeys ? noKeys.stepMs : null,
        noKeysRenderMs: noKeys ? noKeys.renderMs : null,
        repeats,
        commandMs: runs.reduce((sum, runResult) => sum + runResult.durationMs, 0) + (noKeys ? noKeys.durationMs : 0),
        packMs: pack.durationMs,
        exeSize,
        raw: best
    };
}

function main() {
    const opts = parseArgs(process.argv.slice(2));
    const bench = resolveExe(opts.bench);
    const s2l = resolveExe(opts.s2l);
    const host = resolveExe(opts.host);

    if (!isFile(s2l)) {
        die(`s2l binary not found at ${opts.s2l} (build it with: ${IS_WIN ? 'mingw32-make s2l' : 'make s2l'})`);
    }
    if (!isDir(opts.real)) {
        die(`real projects directory not found: ${opts.real}`);
    }
    if (opts.hostExplicit && !isFile(host)) {
        die(`--host binary not found: ${opts.host}`);
    }
    if (!isFile(opts.thresholds)) {
        die(`threshold file not found: ${opts.thresholds}`);
    }
    let thresholdDoc;
    try {
        thresholdDoc = JSON.parse(fs.readFileSync(opts.thresholds, 'utf8'));
    } catch (err) {
        die(`cannot parse threshold file ${opts.thresholds}: ${err.message}`);
    }
    const workloads = thresholdDoc && thresholdDoc.workloads;
    if (!workloads || typeof workloads !== 'object') {
        die(`threshold file ${opts.thresholds} has no "workloads" object`);
    }
    for (const name of opts.projects) {
        if (!ALL_WORKLOADS.includes(name)) {
            die(`unknown workload "${name}" (expected one of: ${ALL_WORKLOADS.join(', ')})`);
        }
        const cfg = workloads[name];
        if (!cfg) die(`threshold file ${opts.thresholds} has no entry for workload "${name}"`);
        if (typeof cfg.threshold_ms !== 'number' || !(cfg.threshold_ms > 0)) {
            die(`workload "${name}" needs a positive threshold_ms in ${opts.thresholds}`);
        }
        if (!cfg.source) die(`workload "${name}" needs a source .sb3 in ${opts.thresholds}`);
        const sb3 = path.join(opts.real, cfg.source);
        if (!isFile(sb3)) die(`project not found for workload "${name}": ${sb3}`);
        if (cfg.runner === 'bench-wrapper' && !cfg.keys) {
            die(`workload "${name}" uses bench-wrapper and needs a keys plan`);
        }
        if (cfg.runner === 'exe') {
            if (!cfg.keys) die(`workload "${name}" uses the packaged exe and needs a keys plan`);
            if (!Number.isInteger(cfg.frames) || cfg.frames <= 0) {
                die(`workload "${name}" needs a positive integer frames count`);
            }
            if (!Number.isInteger(cfg.warmup || 0) || (cfg.warmup || 0) < 0) {
                die(`workload "${name}" needs a non-negative integer warmup count`);
            }
            if (!Number.isInteger(cfg.repeat || 1) || (cfg.repeat || 1) <= 0) {
                die(`workload "${name}" needs a positive integer repeat count`);
            }
        }
    }
    const needsBench = opts.projects.some(name => workloads[name].runner === 'bench' || workloads[name].runner === 'bench-wrapper');
    const needsHost = opts.projects.some(name => workloads[name].runner === 'exe');
    if (needsBench && !isFile(bench)) {
        die(`bench binary not found at ${opts.bench}\nbuild it once with:\n  ${BENCH_HINT}`);
    }
    if (needsHost && !isFile(host)) {
        die(`host binary not found at ${opts.host} (build it with: cmake -S src/host -B build/host -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build build/host)`);
    }

    fs.mkdirSync(opts.work, { recursive: true });
    const timeoutMs = opts.timeout * 1000;
    const note = (text) => { if (!opts.json) process.stderr.write(`perf_gate: ${text}\n`); };
    const started = Date.now();
    const freshDirs = new Map();
    const freshTimings = new Map();
    const results = [];
    let failed = 0;

    try {
        for (const name of opts.projects) {
            const cfg = workloads[name];
            const source = cfg.source;
            let projectDir = freshDirs.get(source);
            if (!projectDir) {
                projectDir = path.join(opts.work, source.replace(/\.sb3$/i, ''));
                note(`decompiling ${source} fresh into ${projectDir}`);
                const ms = decompileFresh(s2l, opts.real, source, projectDir, timeoutMs);
                freshDirs.set(source, projectDir);
                freshTimings.set(source, ms);
            }
            let measureDir = projectDir;
            if (cfg.runner === 'bench-wrapper') {
                measureDir = path.join(opts.work, `${name}-wrapper`);
                writeInputsWrapper(measureDir, projectDir, parseKeyPlan(cfg.keys));
            } else if (cfg.runner !== 'bench' && cfg.runner !== 'exe') {
                throw new Error(`workload "${name}" has unknown runner "${cfg.runner}"`);
            }
            note(`measuring ${name}: ${cfg.frames} frames x ${cfg.repeat} repeats${cfg.warmup ? ` after ${cfg.warmup} warmup` : ''}${cfg.runner === 'exe' ? ' (packaged exe)' : ''}`);
            const measured = cfg.runner === 'exe'
                ? measureExe(name, cfg, projectDir, host, opts.work, timeoutMs)
                : measureBench(name, cfg, measureDir, bench, timeoutMs);
            if (cfg.runner === 'bench-wrapper' && cfg.keys) {
                const baseline = measureBench(`${name} without keys`, cfg, projectDir, bench, timeoutMs);
                measured.noKeysMs = baseline.bestMs;
                measured.noKeysStepMs = baseline.stepMs;
                measured.noKeysRenderMs = null;
            }
            const ok = measured.bestMs <= cfg.threshold_ms;
            if (!ok) failed++;
            results.push({
                workload: name,
                source,
                runner: cfg.runner,
                frames: cfg.frames,
                repeats: cfg.repeat,
                warmup: cfg.warmup || 0,
                keys: cfg.keys || null,
                best_ms: Number(measured.bestMs.toFixed(4)),
                median_ms: Number(measured.medianMs.toFixed(4)),
                worst_ms: Number(measured.worstMs.toFixed(4)),
                spread_pct: Number(measured.spreadPct.toFixed(1)),
                threshold_ms: cfg.threshold_ms,
                headroom: Number((cfg.threshold_ms / measured.bestMs).toFixed(2)),
                ok,
                step_ms: measured.stepMs !== undefined ? Number(measured.stepMs.toFixed(4)) : null,
                render_ms: measured.renderMs !== undefined ? Number(measured.renderMs.toFixed(4)) : null,
                no_keys_ms: measured.noKeysMs !== undefined && measured.noKeysMs !== null
                    ? Number(measured.noKeysMs.toFixed(4)) : null,
                no_keys_step_ms: measured.noKeysStepMs !== undefined && measured.noKeysStepMs !== null
                    ? Number(measured.noKeysStepMs.toFixed(4)) : null,
                pack_ms: measured.packMs !== undefined ? measured.packMs : null,
                exe_bytes: measured.exeSize !== undefined ? measured.exeSize : null,
                baseline_ms: cfg.baseline_ms ?? null,
                observed_notes: cfg.observed_ms ?? null,
                note: cfg.note || '',
                bench_duration_ms: measured.commandMs
            });
        }
    } catch (err) {
        if (opts.json) {
            console.log(JSON.stringify({ gate: 'perf', ok: false, error: err.message, results }, null, 2));
        }
        die(err.message, 2);
    }

    const q1 = results.find(r => r.workload === 'mast3d-q1');
    const q1Exe = results.find(r => r.workload === 'mast3d-q1-exe');
    const res3 = results.find(r => r.workload === 'mast3d-res3');
    const warnings = [];
    if (q1 && q1.no_keys_ms !== null && q1.no_keys_ms !== undefined) {
        if (q1.best_ms < q1.no_keys_ms * 1.15) {
            warnings.push(`mast3d-q1 (${q1.best_ms} ms with keys, ${q1.no_keys_ms} ms without) is not clearly heavier with keys; the quality-1 key plan may not have fired`);
        }
    } else if (q1 && res3 && q1.best_ms < res3.best_ms * 1.5) {
        warnings.push(`mast3d-q1 (${q1.best_ms} ms) is not clearly heavier than mast3d-res3 (${res3.best_ms} ms); the quality-1 key plan may not have fired`);
    }
    if (q1Exe && q1Exe.no_keys_ms !== null && q1Exe.no_keys_ms !== undefined) {
        if (q1Exe.best_ms < q1Exe.no_keys_ms * 1.15) {
            warnings.push(`mast3d-q1-exe (${q1Exe.best_ms} ms with keys, ${q1Exe.no_keys_ms} ms without) is not clearly heavier with keys; the quality-1 key plan may not have fired`);
        }
    } else if (q1Exe && res3 && q1Exe.best_ms < res3.best_ms * 1.1) {
        warnings.push(`mast3d-q1-exe (${q1Exe.best_ms} ms) is not clearly heavier than mast3d-res3 (${res3.best_ms} ms); the quality-1 key plan may not have fired`);
    }

    const ok = failed === 0 && warnings.length === 0;
    const report = {
        gate: 'perf',
        ok,
        thresholds: opts.thresholds,
        real: opts.real,
        work: opts.work,
        bench,
        host,
        duration_ms: Date.now() - started,
        decompile_ms: Object.fromEntries([...freshTimings.entries()]),
        results,
        warnings
    };

    if (opts.json) {
        console.log(JSON.stringify(report, null, 2));
    } else {
        console.log(`perf gate — bench: ${bench} host: ${host}`);
        console.log(`${'workload'.padEnd(13)} ${'best_ms'.padStart(9)} ${'median_ms'.padStart(10)} ${'thresh_ms'.padStart(10)} ${'headroom'.padStart(9)}  status`);
        for (const r of results) {
            console.log(
                `${r.workload.padEnd(13)} ${r.best_ms.toFixed(3).padStart(9)} ${r.median_ms.toFixed(3).padStart(10)} ` +
                `${r.threshold_ms.toFixed(3).padStart(10)} ${(r.headroom.toFixed(2) + 'x').padStart(9)}  ${r.ok ? 'PASS' : 'FAIL'}`
            );
        }
        for (const warning of warnings) console.log(`warning (fatal): ${warning}`);
        if (failed > 0) {
            console.log(`perf gate: ${failed}/${results.length} workloads over threshold`);
        } else if (warnings.length > 0) {
            console.log(`perf gate: ${results.length}/${results.length} workloads within thresholds, ${warnings.length} fatal warning(s)`);
        } else {
            console.log(`perf gate: ${results.length}/${results.length} workloads within thresholds (${(report.duration_ms / 1000).toFixed(1)} s)`);
        }
    }
    process.exit(report.ok ? 0 : 1);
}

main();
