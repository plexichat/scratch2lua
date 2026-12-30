#!/usr/bin/env node
// Repeatable reliability run for scratch2lua.
//
// Runs every gate in the repository against the current tree and prints a
// pass/fail table plus the summary line of each gate. Exits 0 only when every
// selected gate passes (a gate whose prerequisites are absent reports SKIP).
//
//   node tests/reliability/run.mjs
//   node tests/reliability/run.mjs --quick
//   node tests/reliability/run.mjs --only fixtures,golden,fuzz
//   node tests/reliability/run.mjs --skip comparison,host
//
// Options:
//   --lua PATH          Lua 5.4 interpreter (default: $LUA, $S2L_LUA,
//                       ~/.capy/work/ref/lua[.exe], lua5.4, lua)
//   --node-path DIR     node_modules with scratch-vm (default: $NODE_PATH,
//                       ~/.capy/work/ref/node_modules)
//   --real DIR          real projects for acceptance (default:
//                       ~/.capy/work/ref/real)
//   --breadth DIR       breadth projects for acceptance (default:
//                       ~/.capy/work/scra37-tmp/provisioned/breadth,
//                       then ~/.capy/work/scra40/projects)
//   --seed N            fuzz seed (default 20261222)
//   --fuzz-cases N      generated fuzz cases (default 40)
//   --fuzz-frames N     frames per fuzz case (default 10)
//   --timeout SECONDS   per-gate timeout (default 1800)
//   --only a,b          run only these gates
//   --skip a,b          skip these gates
//   --quick             skip the heavy gates (layout, golden, acceptance,
//                       acceptance-breadth, idiomatic, e2e, host, wasm,
//                       comparison) and run 5 fuzz cases
//   --no-build          do not build s2l/slc/compile_host when missing
//   --json              print the JSON report to stdout instead of the table
//
// Gates: fixtures, stdlib, stdlib_ext, conformance, compiler, differential,
// roundtrip, golden, helper-defs, layout, acceptance, acceptance-breadth,
// idiomatic, fuzz, e2e, host, wasm, comparison.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..', '..');
const HOME = process.env.HOME || process.env.USERPROFILE || os.homedir();
const IS_WIN = process.platform === 'win32';
const EXE = IS_WIN ? '.exe' : '';

function exists(file) {
    try { fs.accessSync(file); return true; } catch { return false; }
}

function firstExisting(candidates) {
    for (const candidate of candidates) {
        if (candidate && exists(candidate)) return candidate;
    }
    return null;
}

function parseArgs(argv) {
    const opts = {
        lua: null,
        nodePath: null,
        real: path.join(HOME, '.capy', 'work', 'ref', 'real'),
        breadth: firstExisting([
            path.join(HOME, '.capy', 'work', 'scra37-tmp', 'provisioned', 'breadth'),
            path.join(HOME, '.capy', 'work', 'scra40', 'projects')
        ]) || path.join(HOME, '.capy', 'work', 'scra37-tmp', 'provisioned', 'breadth'),
        seed: 20261222,
        fuzzCases: 40,
        fuzzFrames: 10,
        timeout: 1800,
        only: null,
        skip: new Set(),
        quick: false,
        build: true,
        json: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--lua': opts.lua = path.resolve(next()); break;
        case '--node-path': opts.nodePath = path.resolve(next()); break;
        case '--real': opts.real = path.resolve(next()); break;
        case '--breadth': opts.breadth = path.resolve(next()); break;
        case '--seed': opts.seed = Number(next()); break;
        case '--fuzz-cases': opts.fuzzCases = Number(next()); break;
        case '--fuzz-frames': opts.fuzzFrames = Number(next()); break;
        case '--timeout': opts.timeout = Number(next()); break;
        case '--only':
            opts.only = new Set(next().split(',').map(name => name.trim()).filter(Boolean));
            break;
        case '--skip':
            for (const name of next().split(',')) {
                if (name.trim()) opts.skip.add(name.trim());
            }
            break;
        case '--quick': opts.quick = true; break;
        case '--no-build': opts.build = false; break;
        case '--json': opts.json = true; break;
        case '--help': case '-h':
            console.log(fs.readFileSync(fileURLToPath(import.meta.url), 'utf8')
                .split('\n').slice(0, 36).join('\n'));
            process.exit(0);
            break;
        default:
            throw new Error(`unknown option ${arg}`);
        }
    }
    if (opts.quick) {
        for (const name of ['layout', 'golden', 'acceptance', 'acceptance-breadth',
            'idiomatic', 'e2e', 'host', 'wasm', 'comparison']) {
            opts.skip.add(name);
        }
        if (opts.fuzzCases === 40) opts.fuzzCases = 5;
    }
    return opts;
}

function resolveLua(opts) {
    if (opts.lua) return opts.lua;
    const env = process.env.LUA || process.env.S2L_LUA;
    if (env) return env;
    const local = firstExisting([
        path.join(HOME, '.capy', 'work', 'ref', IS_WIN ? 'lua.exe' : 'lua'),
        path.join(HOME, '.capy', 'work', 'ref', 'lua.exe')
    ]);
    if (local) return local;
    return IS_WIN ? 'lua.exe' : 'lua5.4';
}

function resolveNodePath(opts) {
    if (opts.nodePath) return opts.nodePath;
    if (process.env.NODE_PATH) return process.env.NODE_PATH;
    const candidate = path.join(HOME, '.capy', 'work', 'ref', 'node_modules');
    return exists(candidate) ? candidate : null;
}

function resolveMake() {
    if (IS_WIN) {
        const probe = spawnSync('mingw32-make', ['--version'], { encoding: 'utf8' });
        if (probe.status === 0) return 'mingw32-make';
    }
    return 'make';
}

function run(cmd, args, options = {}) {
    const started = Date.now();
    const res = spawnSync(cmd, args, {
        cwd: options.cwd || ROOT,
        encoding: 'utf8',
        maxBuffer: 128 * 1024 * 1024,
        timeout: options.timeout || 1800 * 1000,
        env: { ...process.env, ...(options.env || {}) }
    });
    const duration = Date.now() - started;
    if (res.error) {
        return { status: -1, stdout: res.stdout || '', stderr: String(res.error), duration };
    }
    return { status: res.status, stdout: res.stdout || '', stderr: res.stderr || '', duration };
}

function tailLines(text, count = 12) {
    const lines = (text || '').replace(/\r/g, '').trimEnd().split('\n');
    return lines.slice(-count).join('\n');
}

function summaryLine(text) {
    const lines = (text || '').replace(/\r/g, '').trimEnd().split('\n')
        .map(line => line.trim()).filter(Boolean);
    for (let i = lines.length - 1; i >= 0; i--) {
        const line = lines[i];
        if (/\d+\/\d+/.test(line) || /\bpass(ed)?\b/i.test(line) || /\bok\b/i.test(line)) {
            return line;
        }
    }
    return lines[lines.length - 1] || '';
}

function glob(dir, pattern) {
    const re = new RegExp('^' + pattern.replace(/[.+^${}()|[\]\\]/g, '\\$&')
        .replace(/\*/g, '.*') + '$');
    if (!exists(dir)) return [];
    return fs.readdirSync(dir).filter(name => re.test(name)).sort()
        .map(name => path.join(dir, name));
}

function buildPrerequisites(opts, lua) {
    const s2l = path.join(ROOT, 'bin', `s2l${EXE}`);
    const slc = path.join(ROOT, 'c', 'bin', `slc${EXE}`);
    const compileHost = path.join(ROOT, 'tests', 'c', `compile_host${EXE}`);
    const missing = [];
    if (!exists(s2l)) missing.push('s2l');
    if (!exists(slc)) missing.push('slc');
    if (!exists(compileHost)) missing.push('compile-host');
    if (missing.length === 0 || !opts.build) return { s2l, slc, compileHost, built: false };
    const make = resolveMake();
    const res = run(make, ['CC=gcc', ...missing], { timeout: 900 * 1000 });
    return { s2l, slc, compileHost, built: true, buildStatus: res.status,
        buildOutput: tailLines(res.stdout + res.stderr, 20) };
}

function makeGates(ctx) {
    const { lua, nodePath, opts, s2l, slc, compileHost } = ctx;
    const nodeEnv = { ...(nodePath ? { NODE_PATH: nodePath } : {}), LUA: lua };
    const luaRun = (args, extra = {}) => run(lua, args, { env: { ...nodeEnv, ...(extra.env || {}) },
        timeout: extra.timeout || opts.timeout * 1000 });
    const nodeRun = (args, extra = {}) => run(process.execPath, args, {
        env: { ...nodeEnv, ...(extra.env || {}) }, timeout: extra.timeout || opts.timeout * 1000 });

    const gates = [];
    const add = (name, fn) => gates.push({ name, fn });

    add('fixtures', () => luaRun(['tests/fixtures/verify.lua']));

    add('stdlib', () => {
        const tests = glob(path.join(ROOT, 'tests', 'stdlib'), 'test_*.lua')
            .map(file => path.relative(ROOT, file).replace(/\\/g, '/'));
        return luaRun(['tests/stdlib/run.lua', ...tests]);
    });

    add('stdlib_ext', () => luaRun(['tests/stdlib_ext/run.lua']));

    add('conformance', () => {
        if (!exists(slc)) {
            return { status: 77, stdout: '', stderr: 'c/bin/slc is missing; build slc first', duration: 0 };
        }
        const scripts = glob(path.join(ROOT, 'tests', 'clua', 'conformance'), '*.lua')
            .map(file => path.relative(ROOT, file).replace(/\\/g, '/'));
        return luaRun(['tests/clua/run_conformance.lua', ...scripts], {
            env: { LUA_REF: lua, SLC: slc }
        });
    });

    add('compiler', () => {
        if (!exists(compileHost)) {
            return { status: 77, stdout: '', stderr: 'tests/c/compile_host is missing', duration: 0 };
        }
        return luaRun(['tests/lua_to_sb3/run.lua']);
    });

    add('differential', () => luaRun(['tests/harness/differential.lua']));
    add('roundtrip', () => luaRun(['tests/harness/roundtrip.lua']));
    add('golden', () => luaRun(['tests/c_decompiler/golden.lua']));
    add('helper-defs', () => luaRun(['tests/c_decompiler/helper_defs.lua']));
    add('layout', () => luaRun(['tests/c_decompiler/run.lua']));

    add('acceptance', () => {
        if (!exists(opts.real)) {
            return { status: 77, stdout: '', stderr: `no real projects in ${opts.real}`, duration: 0 };
        }
        return luaRun(['tests/acceptance_real.lua', '--dir', opts.real]);
    });

    add('acceptance-breadth', () => {
        if (!exists(opts.breadth)) {
            return { status: 77, stdout: '', stderr: `no breadth projects in ${opts.breadth}`, duration: 0 };
        }
        return luaRun(['tests/acceptance_real.lua', '--dir', opts.breadth]);
    });

    add('idiomatic', () => {
        if (!exists(opts.real) && !exists(opts.breadth)) {
            return { status: 77, stdout: '', stderr: 'no real or breadth projects available', duration: 0 };
        }
        return luaRun(['tests/idiomatic_lua.lua', '--real', opts.real, '--breadth', opts.breadth]);
    });

    add('fuzz', () => nodeRun([
        'tests/comparison/fuzz.mjs',
        '--seed', String(opts.seed),
        '--cases', String(opts.fuzzCases),
        '--frames', String(opts.fuzzFrames),
        '--work', path.join('build', 'reliability', 'fuzz')
    ]));

    add('e2e', () => {
        if (!exists(slc)) {
            return { status: 77, stdout: '', stderr: 'c/bin/slc is missing; build slc first', duration: 0 };
        }
        return luaRun(['tests/lua_to_sb3/run_e2e.lua']);
    });

    add('host', () => {
        const buildDir = path.join(ROOT, 'build', 'reliability', 'host');
        const configure = run('cmake', ['-S', 'src/host', '-B', buildDir, '-G', 'Ninja',
            '-DCMAKE_BUILD_TYPE=Release'], { timeout: opts.timeout * 1000 });
        if (configure.status !== 0) {
            return { ...configure, stderr: configure.stderr + configure.stdout };
        }
        const build = run('cmake', ['--build', buildDir], { timeout: opts.timeout * 1000 });
        if (build.status !== 0) {
            return { ...build, stderr: build.stderr + build.stdout };
        }
        const assetsDir = path.join(ROOT, 'build', 'reliability', 'host-assets');
        const projects = [['game2048', 'out_2048'], ['mast3d', 'out_mast3'], ['physics', 'out_physics']];
        for (const [name, dir] of projects) {
            const project = path.join(opts.real, `${name}.sb3`);
            if (!exists(project)) continue;
            const out = path.join(assetsDir, dir);
            fs.rmSync(out, { recursive: true, force: true });
            const decompile = run(s2l, ['decompile', project, '-o', out], { timeout: opts.timeout * 1000 });
            if (decompile.status !== 0) {
                return { ...decompile, stderr: decompile.stderr + decompile.stdout };
            }
        }
        const ctest = run('ctest', ['--test-dir', buildDir, '--output-on-failure'],
            { timeout: opts.timeout * 1000, env: { TEMP: assetsDir, TMP: assetsDir } });
        if (ctest.status === 0) fs.rmSync(assetsDir, { recursive: true, force: true });
        return ctest;
    });

    add('wasm', () => {
        if (!exists(path.join(ROOT, 'wasm', 's2l_engine.wasm'))) {
            return { status: 77, stdout: '', stderr: 'wasm/s2l_engine.wasm is missing', duration: 0 };
        }
        const jspiFlag = '--experimental-wasm-jspi';
        const hasJspiFlag = spawnSync(process.execPath, [jspiFlag, '-e', '0'], { encoding: 'utf8' }).status === 0;
        return nodeRun([...(hasJspiFlag ? [jspiFlag] : []), 'wasm/smoke.mjs']);
    });

    add('comparison', () => nodeRun(['tests/comparison/run.mjs', '--skip-perf'],
        { timeout: Math.max(opts.timeout, 3600) * 1000 }));

    return gates;
}

function main() {
    const opts = parseArgs(process.argv.slice(2));
    const lua = resolveLua(opts);
    const nodePath = resolveNodePath(opts);
    const prereq = buildPrerequisites(opts, lua);
    const ctx = { lua, nodePath, opts, s2l: prereq.s2l, slc: prereq.slc,
        compileHost: prereq.compileHost };
    const gates = makeGates(ctx).filter(gate =>
        (!opts.only || opts.only.has(gate.name)) && !opts.skip.has(gate.name));

    const results = [];
    const started = Date.now();
    for (const gate of gates) {
        process.stderr.write(`run  ${gate.name} ...\n`);
        let res;
        try {
            res = gate.fn();
        } catch (error) {
            res = { status: -1, stdout: '', stderr: String(error), duration: 0 };
        }
        const verdict = res.status === 0 ? 'PASS' : (res.status === 77 ? 'SKIP' : 'FAIL');
        const output = (res.stdout || '') + (res.stderr ? '\n' + res.stderr : '');
        const result = {
            name: gate.name,
            verdict,
            status: res.status,
            duration_ms: res.duration || 0,
            summary: verdict === 'SKIP' ? (res.stderr || res.stdout || '').trim()
                : summaryLine(res.stdout || res.stderr || ''),
            tail: verdict === 'FAIL' ? tailLines(output, 20) : ''
        };
        results.push(result);
        process.stderr.write(`${verdict} ${gate.name} (${(result.duration_ms / 1000).toFixed(1)}s)\n`);
        if (verdict === 'FAIL') process.stderr.write(result.tail + '\n');
    }

    const report = {
        lua,
        node_path: nodePath,
        built: prereq.built,
        build_status: prereq.buildStatus,
        duration_ms: Date.now() - started,
        gates: results,
        failed: results.filter(r => r.verdict === 'FAIL').map(r => r.name),
        skipped: results.filter(r => r.verdict === 'SKIP').map(r => r.name)
    };
    fs.mkdirSync(path.join(ROOT, 'build', 'reliability'), { recursive: true });
    fs.writeFileSync(path.join(ROOT, 'build', 'reliability', 'report.json'),
        JSON.stringify(report, null, 2) + '\n');

    if (opts.json) {
        console.log(JSON.stringify(report, null, 2));
    } else {
        console.log('');
        console.log('gate                  verdict  time      summary');
        console.log('--------------------  -------  --------  -------');
        for (const r of results) {
            console.log(`${r.name.padEnd(20)}  ${r.verdict.padEnd(7)}  ` +
                `${(r.duration_ms / 1000).toFixed(1).padStart(7)}s  ${r.summary}`);
        }
        console.log('');
        console.log(`reliability: ${results.length - report.failed.length - report.skipped.length} passed, ` +
            `${report.failed.length} failed, ${report.skipped.length} skipped ` +
            `in ${(report.duration_ms / 1000).toFixed(1)}s`);
        if (report.failed.length > 0) console.log(`failed: ${report.failed.join(', ')}`);
        if (report.skipped.length > 0) console.log(`skipped: ${report.skipped.join(', ')}`);
    }
    process.exit(report.failed.length > 0 ? 1 : 0);
}

main();
