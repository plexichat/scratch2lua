#!/usr/bin/env node
// Host project-loader render gate.
//
// Freshly decompiles real projects with s2l, then loads each decompiled
// project through scratchhost's live project loader and renders frames
// headlessly. With --exe it also packs each project into a standalone
// executable and runs that executable headlessly, so the packaged loader is
// covered too.
//
// Every run is offscreen (--no-window), CPU-rendered and audio-disabled. The
// gate asserts that the host reports the CPU renderer, disabled audio, a
// positive rendered-frame count and a positive target peak, and that no frame
// payload or Lua error occurred.
//
//   node tests/host_loader_gate.mjs [--host scratchhost.exe] [--s2l s2l.exe]
//                                   [--real DIR] [--out DIR] [--frames N]
//                                   [--projects game2048,mast3d] [--exe] [--keep]
//
// Exit status: 0 all selected projects passed; 1 any project failed or setup
// failed; 2 bad usage.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const IS_WIN = process.platform === 'win32';
const EXE = IS_WIN ? '.exe' : '';
const HOME = process.env.HOME || process.env.USERPROFILE || os.homedir();

const DEFAULT_PROJECTS = ['game2048', 'mast3d'];
const DECOMPILE_TIMEOUT_MS = 180000;
const RUN_TIMEOUT_MS = 180000;
const PACK_TIMEOUT_MS = 180000;

function usage() {
    return [
        'Usage: node tests/host_loader_gate.mjs [options]',
        '',
        'Options:',
        `  --host PATH       scratchhost executable (default: build/host/scratchhost${EXE})`,
        `  --s2l PATH        s2l executable (default: bin/s2l${EXE})`,
        '  --real DIR        directory containing the .sb3 projects (default: build/provisioned/core)',
        '  --out DIR         working directory (default: build/host-loader)',
        '  --frames N        frames to render per project (default: 20)',
        '  --projects LIST   comma-separated project names (default: game2048,mast3d)',
        '  --exe             also pack each project and run the packaged executable',
        '  --keep            keep the working directory and logs',
        '  --help            show this help'
    ].join('\n');
}

function parseArgs(argv) {
    const opts = {
        host: path.join(ROOT, 'build', 'host', `scratchhost${EXE}`),
        s2l: path.join(ROOT, 'bin', `s2l${EXE}`),
        real: path.join(ROOT, 'build', 'provisioned', 'core'),
        out: path.join(ROOT, 'build', 'host-loader'),
        frames: 20,
        projects: DEFAULT_PROJECTS.slice(),
        exe: false,
        keep: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--host': opts.host = path.resolve(next()); break;
        case '--s2l': opts.s2l = path.resolve(next()); break;
        case '--real': opts.real = path.resolve(next()); break;
        case '--out': opts.out = path.resolve(next()); break;
        case '--frames': {
            const value = Number(next());
            if (!Number.isInteger(value) || value <= 0) throw new Error('--frames must be a positive integer');
            opts.frames = value;
            break;
        }
        case '--projects':
            opts.projects = next().split(',').map((name) => name.trim()).filter(Boolean);
            if (opts.projects.length === 0) throw new Error('--projects needs at least one name');
            break;
        case '--exe': opts.exe = true; break;
        case '--keep': opts.keep = true; break;
        case '--help': case '-h':
            console.log(usage());
            process.exit(0);
            break;
        default:
            throw new Error(`unknown option ${arg}`);
        }
    }
    return opts;
}

function exists(file) {
    try {
        fs.accessSync(file);
        return true;
    } catch {
        return false;
    }
}

function removeDir(dir) {
    try {
        fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
    } catch {
        // best effort cleanup; a leftover directory must not mask the verdict
    }
}

function tail(text, max = 600) {
    const flat = String(text || '').replace(/\r/g, '').replace(/\s+/g, ' ').trim();
    return flat.length <= max ? flat : `...${flat.slice(-max)}`;
}

function run(command, args, options = {}) {
    const started = Date.now();
    const res = spawnSync(command, args, {
        cwd: options.cwd || ROOT,
        encoding: 'utf8',
        timeout: options.timeoutMs || RUN_TIMEOUT_MS,
        windowsHide: true,
        env: options.env || process.env
    });
    return {
        status: res.status,
        signal: res.signal,
        error: res.error,
        stdout: res.stdout || '',
        stderr: res.stderr || '',
        durationMs: Date.now() - started
    };
}

function parseRunOutput(text) {
    const rendered = /rendered (\d+) frames at (\d+)x(\d+)/.exec(text);
    const targets = /targets: peak (\d+) threads (\d+) clones (\d+)/.exec(text);
    return {
        rendered: rendered ? Number(rendered[1]) : null,
        width: rendered ? Number(rendered[2]) : null,
        height: rendered ? Number(rendered[3]) : null,
        peakTargets: targets ? Number(targets[1]) : null,
        peakThreads: targets ? Number(targets[2]) : null,
        peakClones: targets ? Number(targets[3]) : null
    };
}

function checkRun(label, res, frames) {
    const errors = [];
    const combined = `${res.stdout}\n${res.stderr}`;
    if (res.error) {
        errors.push(`could not run: ${res.error.message}`);
        return errors;
    }
    if (res.status !== 0) {
        errors.push(`exit ${res.status}${res.signal ? ` (${res.signal})` : ''}: ${tail(combined)}`);
    }
    if (!/renderer: cpu/.test(res.stdout)) {
        errors.push('host did not report the CPU renderer');
    }
    if (!/audio: disabled/.test(res.stdout)) {
        errors.push('host did not report disabled audio');
    }
    if (/engine could not read the frame payload/i.test(combined)) {
        errors.push('engine could not read the frame payload');
    }
    if (/lua error/i.test(combined)) {
        errors.push(`lua error: ${tail(combined)}`);
    }
    if (/audio unavailable/i.test(combined)) {
        errors.push('headless run tried to open an audio device');
    }
    if (/missing-asset/i.test(combined)) {
        errors.push(`missing asset: ${tail(combined)}`);
    }
    const parsed = parseRunOutput(res.stdout);
    if (parsed.rendered === null) {
        errors.push('host did not report a rendered frame count');
    } else if (parsed.rendered <= 0) {
        errors.push(`rendered ${parsed.rendered} frames`);
    } else if (parsed.rendered > frames) {
        errors.push(`rendered ${parsed.rendered} frames, more than requested ${frames}`);
    }
    if (parsed.peakTargets === null) {
        errors.push('host did not report a target peak');
    } else if (parsed.peakTargets <= 0) {
        errors.push(`target peak ${parsed.peakTargets}`);
    }
    if (parsed.width !== null && parsed.height !== null &&
        (parsed.width <= 0 || parsed.height <= 0)) {
        errors.push(`invalid stage size ${parsed.width}x${parsed.height}`);
    }
    return errors;
}

function decompile(opts, project, projectDir) {
    const sb3 = path.join(opts.real, `${project}.sb3`);
    if (!exists(sb3)) {
        throw new Error(`missing project ${sb3}`);
    }
    removeDir(projectDir);
    fs.mkdirSync(path.dirname(projectDir), { recursive: true });
    const res = run(opts.s2l, ['decompile', sb3, '-o', projectDir], { timeoutMs: DECOMPILE_TIMEOUT_MS });
    if (res.error) throw new Error(`cannot run s2l: ${res.error.message}`);
    if (res.status !== 0 || !exists(path.join(projectDir, 'project.lua'))) {
        throw new Error(`decompile failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return { sb3, durationMs: res.durationMs };
}

function runHost(opts, projectDir) {
    return run(opts.host, [
        'run', projectDir,
        '--live',
        '--no-window',
        '--renderer', 'cpu',
        '--frames', String(opts.frames),
        '--no-audio'
    ]);
}

function packExe(opts, projectDir, exePath) {
    removeDir(path.dirname(exePath));
    fs.mkdirSync(path.dirname(exePath), { recursive: true });
    const res = run(opts.host, ['build', projectDir, '-o', exePath], { timeoutMs: PACK_TIMEOUT_MS });
    if (res.error) throw new Error(`cannot run host build: ${res.error.message}`);
    if (res.status !== 0 || !exists(exePath)) {
        throw new Error(`pack failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return res;
}

function runExe(exePath, frames) {
    return run(exePath, [
        '--no-window',
        '--renderer', 'cpu',
        '--frames', String(frames),
        '--no-audio'
    ]);
}

function main() {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (err) {
        process.stderr.write(`host_loader_gate: ${err.message}\n${usage()}\n`);
        process.exit(2);
    }
    if (!exists(opts.host)) {
        process.stderr.write(`host_loader_gate: host executable not found: ${opts.host}\n`);
        process.exit(2);
    }
    if (!exists(opts.s2l)) {
        process.stderr.write(`host_loader_gate: s2l executable not found: ${opts.s2l}\n`);
        process.exit(2);
    }
    if (!exists(opts.real)) {
        process.stderr.write(`host_loader_gate: project directory not found: ${opts.real}\n`);
        process.exit(2);
    }
    removeDir(opts.out);
    fs.mkdirSync(opts.out, { recursive: true });
    const results = [];
    let failed = 0;
    for (const project of opts.projects) {
        const projectDir = path.join(opts.out, project, 'project');
        const result = { project, ok: false, errors: [] };
        try {
            const dec = decompile(opts, project, projectDir);
            result.decompile_ms = dec.durationMs;
            const hostRes = runHost(opts, projectDir);
            result.host = {
                status: hostRes.status,
                duration_ms: hostRes.durationMs,
                stdout: hostRes.stdout,
                stderr: hostRes.stderr
            };
            const hostErrors = checkRun(`${project} host`, hostRes, opts.frames);
            result.errors.push(...hostErrors.map((e) => `host: ${e}`));
            if (opts.exe) {
                const exePath = path.join(opts.out, project, 'exe', `${project}${EXE}`);
                const pack = packExe(opts, projectDir, exePath);
                result.pack_ms = pack.durationMs;
                const exeRes = runExe(exePath, opts.frames);
                result.exe = {
                    status: exeRes.status,
                    duration_ms: exeRes.durationMs,
                    stdout: exeRes.stdout,
                    stderr: exeRes.stderr
                };
                const exeErrors = checkRun(`${project} exe`, exeRes, opts.frames);
                result.errors.push(...exeErrors.map((e) => `exe: ${e}`));
            }
            result.ok = result.errors.length === 0;
        } catch (err) {
            result.errors.push(err.message);
        }
        if (!result.ok) failed++;
        results.push(result);
        const status = result.ok ? 'ok  ' : 'FAIL';
        process.stderr.write(`host_loader_gate: ${status} ${project}${result.ok ? '' : ': ' + result.errors.join('; ')}\n`);
    }
    const report = {
        gate: 'host-loader',
        frames: opts.frames,
        host: opts.host,
        s2l: opts.s2l,
        real: opts.real,
        exe: opts.exe,
        projects: results,
        totals: { projects: results.length, passed: results.length - failed, failed }
    };
    fs.writeFileSync(path.join(opts.out, 'report.json'), JSON.stringify(report, null, 2) + '\n');
    if (!opts.keep) {
        // Keep the report, remove the decompiled projects and packed exes.
        for (const project of opts.projects) {
            removeDir(path.join(opts.out, project));
        }
    }
    console.log(`host_loader_gate: ${results.length - failed}/${results.length} passed`);
    process.exit(failed === 0 ? 0 : 1);
}

main();
