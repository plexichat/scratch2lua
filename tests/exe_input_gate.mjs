#!/usr/bin/env node
// Packaged-exe input gate.
//
// Packs the input_gate fixture into a standalone exe, launches it headlessly
// with --hidden (a real window exists but is never shown), posts keyboard and
// mouse window messages through test_input's injector mode, and checks that
// the running project observes them by stopping on SEEN-KEY / SEEN-MOUSE.
// A control launch with no injection must stay alive and stay quiet.
//
//   node tests/exe_input_gate.mjs [--host scratchhost.exe] [--injector test_input.exe]
//                                 [--out DIR] [--keep]
//
// Exit status: 0 when control, keyboard and mouse all pass; 1 when any case
// fails or setup fails; 2 on bad usage.

import fs from 'node:fs';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const IS_WIN = process.platform === 'win32';
const EXE = IS_WIN ? '.exe' : '';

const READY_TIMEOUT_MS = 10000;
const INJECT_TIMEOUT_MS = 10000;
const EXIT_TIMEOUT_MS = 10000;
const KILL_TIMEOUT_MS = 5000;
const CONTROL_IDLE_MS = 1000;

const activeChildren = new Set();

function usage() {
    return [
        'Usage: node tests/exe_input_gate.mjs [options]',
        '',
        'Options:',
        `  --host PATH       scratchhost exe (default: build/host/scratchhost${EXE})`,
        `  --injector PATH   test_input exe with inject mode (default: build/host/test_input${EXE})`,
        '  --out DIR         working directory for the packed exe and logs (default: build/exe-input)',
        '  --keep            keep the working directory and its logs',
        '  --help            show this help'
    ].join('\n');
}

function parseArgs(argv) {
    const opts = {
        host: path.join(ROOT, 'build', 'host', `scratchhost${EXE}`),
        injector: path.join(ROOT, 'build', 'host', `test_input${EXE}`),
        out: path.join(ROOT, 'build', 'exe-input'),
        keep: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return path.resolve(argv[++i]);
        };
        switch (arg) {
        case '--host': opts.host = next(); break;
        case '--injector': opts.injector = next(); break;
        case '--out': opts.out = next(); break;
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

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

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

function tail(text, max = 240) {
    const flat = String(text || '').replace(/\r/g, '').replace(/\s+/g, ' ').trim();
    return flat.length <= max ? flat : `...${flat.slice(-max)}`;
}

function killTree(child) {
    if (!child || child.pid === undefined) return;
    if (IS_WIN) {
        const res = spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], {
            stdio: 'ignore',
            timeout: 10000
        });
        if (!res.error && res.status === 0) return;
    } else {
        try {
            process.kill(-child.pid, 'SIGKILL');
        } catch {
            // fall through to killing the direct child
        }
    }
    try {
        child.kill('SIGKILL');
    } catch {
        // already gone
    }
}

function killAllActive() {
    for (const child of activeChildren) {
        killTree(child);
    }
}

function waitForExit(state, timeoutMs) {
    return new Promise((resolve) => {
        if (state.exited) {
            resolve({ timedOut: false, code: state.exitCode, signal: state.signal });
            return;
        }
        let settled = false;
        const timer = setTimeout(() => {
            if (settled) return;
            settled = true;
            resolve({ timedOut: true });
        }, timeoutMs);
        state.exitPromise.then((res) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            resolve({ timedOut: false, code: res.code, signal: res.signal });
        });
    });
}

async function terminate(state) {
    if (state.exited) return true;
    killTree(state.child);
    await waitForExit(state, KILL_TIMEOUT_MS);
    if (state.exited) return true;
    try {
        state.child.kill('SIGKILL');
    } catch {
        // ignore
    }
    await waitForExit(state, 1000);
    return state.exited;
}

function prepareProject(opts) {
    const fixtureDir = path.join(ROOT, 'src', 'host', 'tests', 'input_gate');
    const stdlibDir = path.join(ROOT, 'stdlib');
    for (const required of [
        path.join(fixtureDir, 'project.lua'),
        path.join(fixtureDir, 'stage.lua'),
        path.join(stdlibDir, 'scratch.lua')
    ]) {
        if (!exists(required)) {
            throw new Error(`missing gate input: ${required}`);
        }
    }
    removeDir(opts.out);
    fs.mkdirSync(opts.out, { recursive: true });
    const logsDir = path.join(opts.out, 'logs');
    fs.mkdirSync(logsDir, { recursive: true });
    const projectDir = path.join(opts.out, 'project');
    fs.mkdirSync(projectDir, { recursive: true });
    for (const name of ['project.lua', 'stage.lua']) {
        fs.copyFileSync(path.join(fixtureDir, name), path.join(projectDir, name));
    }
    const assetsDir = path.join(fixtureDir, 'assets');
    if (exists(assetsDir)) {
        fs.cpSync(assetsDir, path.join(projectDir, 'assets'), { recursive: true });
    } else {
        fs.mkdirSync(path.join(projectDir, 'assets'), { recursive: true });
    }
    fs.cpSync(stdlibDir, path.join(projectDir, 'stdlib'), { recursive: true });
    return { projectDir, logsDir };
}

function packExe(opts, projectDir) {
    const exePath = path.join(opts.out, `input_gate${EXE}`);
    const build = spawnSync(opts.host, ['build', projectDir, '-o', exePath], {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 120000,
        windowsHide: true
    });
    if (build.error) {
        throw new Error(`cannot run ${opts.host}: ${build.error.message}`);
    }
    if (build.status !== 0) {
        throw new Error(`pack failed (exit ${build.status}): ${tail(build.stderr || build.stdout, 600)}`);
    }
    if (!exists(exePath)) {
        throw new Error(`pack reported success but ${exePath} is missing`);
    }
    const size = fs.statSync(exePath).size;
    if (size === 0) {
        throw new Error(`pack wrote an empty executable: ${exePath}`);
    }
    return { exePath, size };
}

function launch(opts, exePath, logsDir, name) {
    const logPath = path.join(logsDir, `${name}.log`);
    try {
        fs.rmSync(logPath, { force: true });
    } catch {
        // a stale log is overwritten by the host
    }
    const child = spawn(
        exePath,
        ['--hidden', '--no-overlay', '--no-audio', '--renderer', 'cpu', '--log', logPath],
        {
            cwd: opts.out,
            stdio: ['ignore', 'pipe', 'pipe'],
            windowsHide: true
        }
    );
    const state = {
        name,
        child,
        logPath,
        stdout: '',
        stderr: '',
        exited: false,
        exitCode: null,
        signal: null,
        spawnError: null,
        exitPromise: null
    };
    activeChildren.add(child);
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
        state.stdout += chunk;
    });
    child.stderr.on('data', (chunk) => {
        state.stderr += chunk;
    });
    state.exitPromise = new Promise((resolve) => {
        let settled = false;
        const finish = (code, signal, err) => {
            if (settled) return;
            settled = true;
            state.exited = true;
            state.exitCode = code;
            state.signal = signal;
            if (err) state.spawnError = err;
            activeChildren.delete(child);
            resolve({ code, signal });
        };
        child.once('error', (err) => finish(-1, null, err.message || String(err)));
        child.once('close', (code, signal) => finish(code, signal, null));
    });
    return state;
}

async function waitReady(state, timeoutMs) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        if (/^project: input_gate\b/m.test(state.stdout)) return true;
        if (state.exited) return false;
        await sleep(25);
    }
    return /^project: input_gate\b/m.test(state.stdout);
}

function readLog(state) {
    try {
        return fs.readFileSync(state.logPath, 'utf8');
    } catch {
        return '';
    }
}

function errorOutput(state) {
    return `${state.stderr}\n${readLog(state)}`;
}

function allOutput(state) {
    return `${state.stdout}\n${state.stderr}\n${readLog(state)}`;
}

function saveCapture(state, logsDir) {
    try {
        fs.writeFileSync(path.join(logsDir, `${state.name}.stdout.txt`), state.stdout);
        fs.writeFileSync(path.join(logsDir, `${state.name}.stderr.txt`), state.stderr);
    } catch {
        // captures are diagnostics only
    }
}

function runInjector(opts, args, pid) {
    const injectArgs = ['inject', ...args, '--pid', String(pid)];
    return spawnSync(opts.injector, injectArgs, {
        cwd: ROOT,
        encoding: 'utf8',
        timeout: 15000,
        windowsHide: true
    });
}

async function injectWithRetry(opts, state, args) {
    const deadline = Date.now() + INJECT_TIMEOUT_MS;
    let lastError = 'timed out waiting for the host window';
    while (Date.now() < deadline) {
        if (state.exited) {
            return { ok: false, detail: `host exited before injection (code ${state.exitCode})` };
        }
        const res = runInjector(opts, args, state.child.pid);
        if (res.error) {
            lastError = res.error.message;
        } else if (res.status === 0) {
            return { ok: true, output: tail(res.stdout, 120) };
        } else {
            lastError = tail(res.stderr || res.stdout || `exit ${res.status}`, 180);
        }
        await sleep(50);
    }
    return { ok: false, detail: lastError };
}

async function runControl(opts, exePath, logsDir) {
    let state = null;
    let result = { name: 'control', pass: false, detail: 'not run' };
    try {
        state = launch(opts, exePath, logsDir, 'control');
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            const why = state.exited
                ? `exited before ready (code ${state.exitCode})`
                : 'hidden window did not become ready in time';
            result = { name: 'control', pass: false, detail: `${why}: ${tail(state.stderr || state.stdout)}` };
        } else {
            await sleep(CONTROL_IDLE_MS);
            const marker = allOutput(state).match(/SEEN-[A-Z]+/);
            if (state.exited) {
                result = {
                    name: 'control',
                    pass: false,
                    detail: `exited during the idle window (code ${state.exitCode})`
                };
            } else if (marker) {
                result = {
                    name: 'control',
                    pass: false,
                    detail: `no input was injected but the project reported ${marker[0]}`
                };
            } else {
                result = {
                    name: 'control',
                    pass: true,
                    detail: `still running after ${CONTROL_IDLE_MS} ms, no SEEN- marker`
                };
            }
        }
    } catch (err) {
        result = { name: 'control', pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            const gone = await terminate(state);
            saveCapture(state, logsDir);
            if (!gone && result && result.pass) {
                result = { ...result, pass: false, detail: `${result.detail}; process did not exit after kill` };
            }
        }
    }
    return result;
}

async function runInputCase(opts, exePath, logsDir, { name, args, marker, label }) {
    let state = null;
    let result = { name, pass: false, detail: 'not run' };
    try {
        state = launch(opts, exePath, logsDir, name);
        const ready = await waitReady(state, READY_TIMEOUT_MS);
        if (!ready) {
            const why = state.exited
                ? `exited before ready (code ${state.exitCode})`
                : 'hidden window did not become ready in time';
            result = { name, pass: false, detail: `${why}: ${tail(state.stderr || state.stdout)}` };
        } else {
            const injected = await injectWithRetry(opts, state, args);
            const exit = injected.ok ? await waitForExit(state, EXIT_TIMEOUT_MS) : null;
            const errors = errorOutput(state);
            if (!injected.ok) {
                result = { name, pass: false, detail: `injection failed: ${injected.detail}` };
            } else if (exit.timedOut) {
                result = {
                    name,
                    pass: false,
                    detail: `did not exit within ${EXIT_TIMEOUT_MS} ms after ${label}: ${tail(errors)}`
                };
            } else if (typeof exit.code !== 'number' || exit.code === 0) {
                const how = exit.code === 0 ? 'exit 0' : `terminated by signal ${exit.signal}`;
                result = {
                    name,
                    pass: false,
                    detail: `${label} produced ${how}, not a nonzero exit: ${tail(errors)}`
                };
            } else if (!errors.includes(marker)) {
                result = {
                    name,
                    pass: false,
                    detail: `exit ${exit.code}, but ${marker} is absent from stderr and log: ${tail(errors)}`
                };
            } else {
                result = {
                    name,
                    pass: true,
                    detail: `exit ${exit.code}, ${marker} reported after ${label}`
                };
            }
        }
    } catch (err) {
        result = { name, pass: false, detail: `error: ${err.message || err}` };
    } finally {
        if (state) {
            const gone = await terminate(state);
            saveCapture(state, logsDir);
            if (!gone && result && result.pass) {
                result = { ...result, pass: false, detail: `${result.detail}; process did not exit after kill` };
            }
        }
    }
    return result;
}

function printTable(results) {
    const width = Math.max(7, ...results.map((r) => r.name.length));
    console.log('');
    console.log(`${'case'.padEnd(width)}  result  detail`);
    console.log(`${'-'.repeat(width)}  ------  ------`);
    for (const r of results) {
        console.log(`${r.name.padEnd(width)}  ${r.pass ? 'PASS' : 'FAIL'}    ${r.detail}`);
    }
    const passed = results.filter((r) => r.pass).length;
    console.log(`\nexe input gate: ${passed}/${results.length} passed`);
}

async function main() {
    let opts;
    try {
        opts = parseArgs(process.argv.slice(2));
    } catch (err) {
        console.error(`exe input gate: ${err.message}`);
        console.error(usage());
        process.exitCode = 2;
        return;
    }
    const results = [];
    let setupFailed = false;
    try {
        for (const [what, file] of [['host executable', opts.host], ['injector', opts.injector]]) {
            if (!exists(file)) {
                console.error(`exe input gate: ${what} not found: ${file}`);
                console.error('build it first: cmake -S src/host -B build/host -G Ninja ' +
                    '-DCMAKE_BUILD_TYPE=Release && cmake --build build/host');
                setupFailed = true;
                break;
            }
        }
        if (!setupFailed) {
            let packed = null;
            try {
                const { projectDir, logsDir } = prepareProject(opts);
                packed = packExe(opts, projectDir);
                console.log(`packed ${packed.exePath} (${packed.size} bytes)`);
                results.push(await runControl(opts, packed.exePath, logsDir));
                results.push(await runInputCase(opts, packed.exePath, logsDir, {
                    name: 'keyboard',
                    args: ['key', '32'],
                    marker: 'SEEN-KEY',
                    label: 'inject key 32'
                }));
                results.push(await runInputCase(opts, packed.exePath, logsDir, {
                    name: 'mouse',
                    args: ['mouse', '240', '180', 'down'],
                    marker: 'SEEN-MOUSE',
                    label: 'inject mouse 240 180 down'
                }));
            } catch (err) {
                console.error(`exe input gate: ${err.message || err}`);
                setupFailed = true;
            }
        }
    } finally {
        killAllActive();
        if (results.length > 0) printTable(results);
        if (setupFailed) console.error('exe input gate: FAILED (setup)');
        if (!opts.keep) removeDir(opts.out);
    }
    if (setupFailed) {
        process.exitCode = 1;
        return;
    }
    const allPassed = results.length === 3 && results.every((r) => r.pass);
    process.exitCode = allPassed ? 0 : 1;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
        killAllActive();
        process.exit(130);
    });
}

await main();
