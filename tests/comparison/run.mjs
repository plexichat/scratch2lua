#!/usr/bin/env node
// Reproducible comparison suite for scratch2lua.
//
// One command regenerates the reference captures with the committed
// ref-capture tool, renders the C host with both renderers, runs the parity
// and motion gates, checks the capture profile against expected.json, compares
// performance against TurboWarp on game2048 and mast3d, and runs the seeded
// differential fuzzer with its failure corpus.
//
//   node tests/comparison/run.mjs
//
// Everything is written under --work (default build/comparison, gitignored):
//   capture/<project>/            ref-capture output (frames/, trace.jsonl, meta.json)
//   ref/<project>/frame_%04u.png  renamed reference frames for s2l-verify
//   render/<project>/<renderer>/  scratchhost render output (frames + ids)
//   compare/<project>_<renderer>.json
//   motion/<project>_<renderer>.json
//   perf/*.json                   bench and TurboWarp results
//   report.md, report.json        the report printed to stdout
//
// Exit codes: 0 all gates pass, 1 a gate or profile check failed, 2 setup
// error (missing tool, project, or dependency).

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import readline from 'node:readline';
import { once } from 'node:events';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { runFuzz } from './fuzz.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..', '..');
const HOME = process.env.HOME || process.env.USERPROFILE || os.homedir();
const EXE = process.platform === 'win32' ? '.exe' : '';

const PROJECTS = ['blank', 'game2048', 'physics', 'mast3d'];
const PERF_PROJECTS = ['game2048', 'mast3d'];
const THRESHOLDS = {
    blank: { maeMax: 1.0, tolShareMax: 0.02, minUnique: 12, minCoverage: 0.02 },
    game2048: { maeMax: 0.5, tolShareMax: 0.005, minUnique: 2, minCoverage: 0.004 },
    physics: { maeMax: 3.0, tolShareMax: 0.05, minUnique: 12, minCoverage: 0.01 },
    mast3d: { maeMax: 1.0, tolShareMax: 0.02, minUnique: 12, minCoverage: 0.02 }
};
const CELL = 20;
const CELL_SHARE_MAX = 0.75;
const TOL = 32;
const CAPTURE_FRAMES = 60;
const CAPTURE_FPS = 30;
const CAPTURE_SEED = 0;
const EXPECTED_PATH = path.join(HERE, 'expected.json');
const CORPUS_DIR = path.join(HERE, 'fuzz', 'corpus');

const S2L = path.join(REPO, 'bin', `s2l${EXE}`);
const HOST = path.join(REPO, 'build', 'host', `scratchhost${EXE}`);
const VERIFY = path.join(REPO, 'build', 'host', `s2l-verify${EXE}`);
const BENCH = path.join(REPO, 'build', 'bench', `bench${EXE}`);

class SetupError extends Error {}

function log(line) {
    process.stdout.write(line + '\n');
}

function tail(text, max = 2000) {
    if (!text) return '';
    const trimmed = text.trim();
    return trimmed.length > max ? trimmed.slice(trimmed.length - max) : trimmed;
}

function run(cmd, args, options = {}) {
    const res = spawnSync(cmd, args, {
        encoding: 'utf8',
        maxBuffer: 512 * 1024 * 1024,
        cwd: options.cwd || REPO,
        env: options.env ? { ...process.env, ...options.env } : process.env,
        timeout: options.timeout || 0
    });
    if (res.error) {
        return { status: -1, stdout: res.stdout || '', stderr: String(res.error) };
    }
    return { status: res.status === null ? -1 : res.status, stdout: res.stdout || '', stderr: res.stderr || '' };
}

function runChecked(label, cmd, args, options = {}) {
    const res = run(cmd, args, options);
    if (res.status !== 0) {
        throw new SetupError(`${label} failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return res;
}

function requireFile(file, label) {
    if (!fs.existsSync(file)) throw new SetupError(`${label} not found: ${file}`);
}

function requireDir(dir, label) {
    if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) {
        throw new SetupError(`${label} not found: ${dir}`);
    }
}

function sha256File(file) {
    return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

function shortHash(hash) {
    return hash ? hash.slice(0, 12) : '';
}

function parseJsonOutput(text) {
    const trimmed = text.trim();
    if (!trimmed) return null;
    try {
        return JSON.parse(trimmed);
    } catch {
        const lines = trimmed.split(/\r?\n/).filter(line => line.trim().startsWith('{'));
        for (let i = lines.length - 1; i >= 0; i--) {
            try {
                return JSON.parse(lines[i]);
            } catch {
                // keep looking
            }
        }
        return null;
    }
}

function parseArgs(argv) {
    const opts = {
        work: path.join(REPO, 'build', 'comparison'),
        real: path.join(HOME, '.capy', 'work', 'ref', 'real'),
        lua: process.env.LUA || path.join(HOME, '.capy', 'work', 'ref', process.platform === 'win32' ? 'lua.exe' : 'lua'),
        vmRoot: path.join(HOME, '.capy', 'work', 'ref', 'node_modules'),
        captureNodeModules: path.join(HOME, '.capy', 'work', 'ref', 'refcap-warp', 'node_modules'),
        twNodeModules: path.join(HOME, '.capy', 'work', 'turbowarp', 'node_modules'),
        seed: 20261222,
        fuzzCases: 40,
        fuzzFrames: 10,
        frames: CAPTURE_FRAMES,
        repeat: 3,
        only: null,
        skipBuild: false,
        skipCaptures: false,
        skipRender: false,
        skipPerf: false,
        skipFuzz: false,
        pen: false,
        strictFuzz: false,
        updateProfile: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) throw new SetupError(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--work': opts.work = path.resolve(next()); break;
        case '--real': opts.real = path.resolve(next()); break;
        case '--lua': opts.lua = path.resolve(next()); break;
        case '--vm-root': opts.vmRoot = path.resolve(next()); break;
        case '--capture-node-modules': opts.captureNodeModules = path.resolve(next()); break;
        case '--tw-node-modules': opts.twNodeModules = path.resolve(next()); break;
        case '--seed': opts.seed = Number(next()); break;
        case '--fuzz-cases': opts.fuzzCases = Number(next()); break;
        case '--fuzz-frames': opts.fuzzFrames = Number(next()); break;
        case '--frames': opts.frames = Number(next()); break;
        case '--repeat': opts.repeat = Number(next()); break;
        case '--only':
            opts.only = next().split(',').map(name => name.trim()).filter(Boolean);
            break;
        case '--skip-build': opts.skipBuild = true; break;
        case '--skip-captures': opts.skipCaptures = true; break;
        case '--skip-render': opts.skipRender = true; break;
        case '--skip-perf': opts.skipPerf = true; break;
        case '--skip-fuzz': opts.skipFuzz = true; break;
        case '--pen': opts.pen = true; break;
        case '--strict-fuzz': opts.strictFuzz = true; break;
        case '--update-profile': opts.updateProfile = true; break;
        case '--help': case '-h':
            process.stdout.write(
                'usage: node tests/comparison/run.mjs [options]\n' +
                '  --work DIR                 output directory (default build/comparison)\n' +
                '  --real DIR                 directory with blank/game2048/physics/mast3d .sb3\n' +
                '  --lua PATH                 Lua 5.4 interpreter for decompiled projects\n' +
                '  --vm-root DIR              node_modules with scratch-vm (capture + fuzz)\n' +
                '  --capture-node-modules DIR node_modules with playwright + pngjs for ref-capture\n' +
                '  --tw-node-modules DIR      node_modules with @turbowarp/packager + playwright\n' +
                '  --seed N                   fuzz seed (default 20261222)\n' +
                '  --fuzz-cases N             generated fuzz cases (default 40)\n' +
                '  --fuzz-frames N            frames per fuzz case (default 10)\n' +
                '  --frames N                 capture frames (default 60)\n' +
                '  --repeat N                 performance repeats (default 3)\n' +
                '  --only a,b                 restrict projects\n' +
                '  --skip-build --skip-captures --skip-render --skip-perf --skip-fuzz\n' +
                '  --pen                      also run the pen gate (slow on mast3d)\n' +
                '  --strict-fuzz              fail on known corpus failures too\n' +
                '  --update-profile           rewrite expected.json from this capture\n'
            );
            process.exit(0);
            break;
        default:
            throw new SetupError(`unknown option ${arg}`);
        }
    }
    if (!Number.isInteger(opts.frames) || opts.frames <= 0) throw new SetupError('--frames must be a positive integer');
    if (!Number.isInteger(opts.fuzzCases) || opts.fuzzCases < 0) throw new SetupError('--fuzz-cases must be a non-negative integer');
    if (!Number.isInteger(opts.repeat) || opts.repeat <= 0) throw new SetupError('--repeat must be a positive integer');
    if (opts.only) {
        const unknown = opts.only.filter(name => !PROJECTS.includes(name));
        if (unknown.length > 0) throw new SetupError(`unknown project(s): ${unknown.join(', ')}`);
    }
    return opts;
}

function selectedProjects(opts) {
    return opts.only ? PROJECTS.filter(name => opts.only.includes(name)) : [...PROJECTS];
}

function findMake() {
    for (const name of ['make', 'mingw32-make', 'gmake']) {
        const res = run(name, ['--version'], { timeout: 10000 });
        if (res.status === 0) return name;
    }
    throw new SetupError('no make found (tried make, mingw32-make, gmake)');
}

function buildAll() {
    log('build: host, bench, s2l');
    const ninja = run('ninja', ['--version'], { timeout: 10000 }).status === 0;
    const configure = (label, src, build, targets) => {
        const args = ['-S', src, '-B', build, '-DCMAKE_BUILD_TYPE=Release'];
        if (ninja) args.push('-G', 'Ninja');
        runChecked(`cmake configure ${label}`, 'cmake', args);
        runChecked(`cmake build ${label}`, 'cmake', ['--build', build, '--target', ...targets]);
    };
    configure('host', path.join(REPO, 'src', 'host'), path.join(REPO, 'build', 'host'), ['scratchhost', 's2l-verify']);
    configure('bench', path.join(REPO, 'bench'), path.join(REPO, 'build', 'bench'), ['bench']);
    const make = findMake();
    runChecked('make s2l', make, ['CC=gcc', 's2l']);
}

function ensureCaptureNodeModules(opts) {
    const target = path.join(REPO, 'src', 'host', 'tools', 'ref-capture', 'node_modules');
    let exists = false;
    try {
        fs.lstatSync(target);
        exists = fs.existsSync(target);
    } catch {
        exists = false;
    }
    if (exists) return;
    requireDir(opts.captureNodeModules, 'capture node_modules');
    try {
        fs.unlinkSync(target);
    } catch {
        // nothing to remove
    }
    fs.symlinkSync(opts.captureNodeModules, target, process.platform === 'win32' ? 'junction' : 'dir');
}

function checkSetup(opts, projects) {
    for (const p of projects) {
        requireFile(path.join(opts.real, `${p}.sb3`), `${p}.sb3`);
    }
    requireFile(opts.lua, 'Lua interpreter');
    requireDir(opts.vmRoot, 'scratch-vm node_modules');
    requireDir(opts.captureNodeModules, 'capture node_modules');
    if (!opts.skipPerf) requireDir(opts.twNodeModules, 'TurboWarp node_modules');
    if (!opts.skipBuild) return;
    requireFile(S2L, 's2l');
    requireFile(HOST, 'scratchhost');
    requireFile(VERIFY, 's2l-verify');
    if (!opts.skipPerf) requireFile(BENCH, 'bench');
}

async function captureProject(opts, p) {
    const projectFile = path.join(opts.real, `${p}.sb3`);
    const dir = path.join(opts.work, 'capture', p);
    fs.rmSync(dir, { recursive: true, force: true });
    fs.mkdirSync(dir, { recursive: true });
    const started = Date.now();
    log(`capture ${p}: ${projectFile}`);
    const capture = run(process.execPath, [
        path.join(REPO, 'src', 'host', 'tools', 'ref-capture', 'capture.mjs'),
        '--project', projectFile,
        '--frames', String(opts.frames),
        '--out', dir,
        '--fps', String(CAPTURE_FPS),
        '--seed', String(CAPTURE_SEED),
        '--vm-root', opts.vmRoot,
        '--quiet'
    ]);
    if (capture.status !== 0) {
        throw new SetupError(`capture ${p} failed (exit ${capture.status}): ${tail(capture.stderr || capture.stdout)}`);
    }
    const seconds = ((Date.now() - started) / 1000).toFixed(1);
    const verify = run(process.execPath, [
        path.join(REPO, 'src', 'host', 'tools', 'ref-capture', 'verify.mjs'),
        '--dir', dir,
        '--expect', 'content',
        '--min-unique', String(THRESHOLDS[p].minUnique),
        '--min-coverage', String(THRESHOLDS[p].minCoverage),
        '--json'
    ], { timeout: 180000 });
    const verifyJson = parseJsonOutput(verify.stdout);
    if (verifyJson) fs.writeFileSync(path.join(dir, 'verify.json'), JSON.stringify(verifyJson, null, 2) + '\n');
    const verifyOk = verify.status === 0 && verifyJson !== null && verifyJson.ok === true;
    const verifyError = verifyOk ? null :
        (verifyJson && Array.isArray(verifyJson.failures) && verifyJson.failures.length > 0
            ? verifyJson.failures.join('; ')
            : tail(verify.stderr || verify.stdout));
    log(`capture ${p}: ${seconds}s, verify ${verifyOk ? 'PASS' : 'FAIL'}`);
    return {
        dir,
        seconds: Number(seconds),
        verifyOk,
        verify: verifyJson,
        verifyError
    };
}

function computeProfile(captureDir, projectFile) {
    const meta = JSON.parse(fs.readFileSync(path.join(captureDir, 'meta.json'), 'utf8'));
    const framesDir = path.join(captureDir, 'frames');
    const frameFiles = fs.readdirSync(framesDir).filter(name => /^ref_\d{4}\.png$/.test(name)).sort();
    const frameHashes = [];
    const framesHash = crypto.createHash('sha256');
    for (const name of frameFiles) {
        const bytes = fs.readFileSync(path.join(framesDir, name));
        frameHashes.push(crypto.createHash('sha256').update(bytes).digest('hex'));
        framesHash.update(bytes);
    }
    const profile = {
        project: { name: meta.project.name, bytes: meta.project.bytes, sha256: meta.project.sha256 },
        capture: meta.capture,
        versions: meta.versions,
        stage: meta.stage,
        webgl: meta.webgl,
        browser: meta.browser,
        counts: meta.counts,
        notes: meta.notes,
        pageErrors: meta.pageErrors
    };
    const profileSha = crypto.createHash('sha256').update(JSON.stringify(profile)).digest('hex');
    return {
        project_sha256: sha256File(projectFile),
        trace_sha256: sha256File(path.join(captureDir, 'trace.jsonl')),
        frames_sha256: framesHash.digest('hex'),
        frame_count: frameFiles.length,
        frame_hashes: frameHashes,
        profile_sha256: profileSha,
        profile
    };
}

function firstDiff(a, b, prefix = '') {
    if (a === b) return null;
    if (typeof a !== typeof b || a === null || b === null || typeof a !== 'object') {
        return prefix || '(root)';
    }
    if (Array.isArray(a) !== Array.isArray(b)) return prefix || '(root)';
    if (Array.isArray(a)) {
        const n = Math.max(a.length, b.length);
        for (let i = 0; i < n; i++) {
            const diff = firstDiff(a[i], b[i], `${prefix}[${i}]`);
            if (diff) return diff;
        }
        return null;
    }
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    for (const key of keys) {
        const diff = firstDiff(a[key], b[key], prefix ? `${prefix}.${key}` : key);
        if (diff) return diff;
    }
    return null;
}

function compareProfile(expected, actual) {
    const diffs = [];
    for (const key of ['project_sha256', 'trace_sha256', 'frames_sha256', 'frame_count', 'profile_sha256']) {
        if (expected[key] !== actual[key]) {
            diffs.push(`${key} expected ${shortHash(String(expected[key]))} got ${shortHash(String(actual[key]))}`);
        }
    }
    if (Array.isArray(expected.frame_hashes) && Array.isArray(actual.frame_hashes)) {
        const n = Math.max(expected.frame_hashes.length, actual.frame_hashes.length);
        for (let i = 0; i < n; i++) {
            if (expected.frame_hashes[i] !== actual.frame_hashes[i]) {
                diffs.push(`frame ${i} hash differs (expected ${shortHash(expected.frame_hashes[i])} got ${shortHash(actual.frame_hashes[i])})`);
                break;
            }
        }
    }
    if (expected.profile_sha256 !== actual.profile_sha256) {
        const where = firstDiff(expected.profile, actual.profile);
        if (where) diffs.push(`profile.${where} differs`);
    }
    return diffs;
}

function loadExpected() {
    if (!fs.existsSync(EXPECTED_PATH)) return null;
    return JSON.parse(fs.readFileSync(EXPECTED_PATH, 'utf8'));
}

function writeExpected(profiles, opts) {
    const existing = loadExpected();
    const projects = existing && existing.projects ? { ...existing.projects } : {};
    for (const [name, profile] of Object.entries(profiles)) projects[name] = profile;
    const ordered = {};
    for (const name of PROJECTS) {
        if (projects[name]) ordered[name] = projects[name];
    }
    const doc = {
        schema: 1,
        frames: opts.frames,
        fps: CAPTURE_FPS,
        seed: CAPTURE_SEED,
        projects: ordered
    };
    fs.writeFileSync(EXPECTED_PATH, JSON.stringify(doc, null, 2) + '\n');
}

async function writeGateTrace(captureDir) {
    const src = path.join(captureDir, 'trace.jsonl');
    const dst = path.join(captureDir, 'trace-gate.jsonl');
    const rl = readline.createInterface({ input: fs.createReadStream(src), crlfDelay: Infinity });
    const out = fs.createWriteStream(dst);
    for await (const line of rl) {
        if (!line.trim()) continue;
        const frame = JSON.parse(line);
        const gate = {
            frame: frame.frame,
            targets: (frame.targets || []).map(target => ({
                name: target.name,
                clone: target.clone,
                x: target.x,
                y: target.y,
                size: target.size,
                visible: target.visible
            }))
        };
        if (!out.write(JSON.stringify(gate) + '\n')) await once(out, 'drain');
    }
    out.end();
    await once(out, 'finish');
    return dst;
}

async function writePenTrace(captureDir) {
    const src = path.join(captureDir, 'trace.jsonl');
    const dst = path.join(captureDir, 'trace-pen.jsonl');
    const rl = readline.createInterface({ input: fs.createReadStream(src), crlfDelay: Infinity });
    const out = fs.createWriteStream(dst);
    for await (const line of rl) {
        if (!line.trim()) continue;
        const frame = JSON.parse(line);
        if (!out.write(JSON.stringify({ frame: frame.frame, pen: frame.pen || [] }) + '\n')) {
            await once(out, 'drain');
        }
    }
    out.end();
    await once(out, 'finish');
    return dst;
}

function prepareRefFrames(opts, p, captureDir) {
    const refDir = path.join(opts.work, 'ref', p);
    fs.rmSync(refDir, { recursive: true, force: true });
    fs.mkdirSync(refDir, { recursive: true });
    for (let i = 0; i < opts.frames; i++) {
        const name = String(i).padStart(4, '0');
        const src = path.join(captureDir, 'frames', `ref_${name}.png`);
        const dst = path.join(refDir, `frame_${name}.png`);
        try {
            fs.linkSync(src, dst);
        } catch {
            fs.copyFileSync(src, dst);
        }
    }
    return refDir;
}

function renderProject(opts, p, captureDir) {
    const projectFile = path.join(opts.real, `${p}.sb3`);
    const trace = path.join(captureDir, 'trace.jsonl');
    const results = {};
    for (const renderer of ['cpu', 'gpu']) {
        const out = path.join(opts.work, 'render', p, renderer);
        fs.rmSync(out, { recursive: true, force: true });
        fs.mkdirSync(out, { recursive: true });
        const started = Date.now();
        const res = run(HOST, [
            'render', projectFile,
            '--trace', trace,
            '--frames', String(opts.frames),
            '--out', out,
            '--renderer', renderer,
            '--ids',
            '--scale', '1',
            '--username', 'player0000'
        ]);
        const seconds = ((Date.now() - started) / 1000).toFixed(1);
        const missingFile = path.join(out, 'missing-assets.txt');
        const hasMissing = fs.existsSync(missingFile);
        const ok = res.status === 0 || res.status === 3;
        log(`render ${p} ${renderer}: ${seconds}s, exit ${res.status}${hasMissing ? ' (missing-assets.txt)' : ''}`);
        results[renderer] = {
            dir: out,
            seconds: Number(seconds),
            status: res.status,
            ok,
            missingFile: hasMissing ? missingFile : null,
            missing: hasMissing ? fs.readFileSync(missingFile, 'utf8') : '',
            stderr: tail(res.stderr),
            stdout: tail(res.stdout)
        };
    }
    return results;
}

function renderNoPen(opts, p, captureDir, renderer) {
    const projectFile = path.join(opts.real, `${p}.sb3`);
    const out = path.join(opts.work, 'render', p, `${renderer}_nopen`);
    fs.rmSync(out, { recursive: true, force: true });
    fs.mkdirSync(out, { recursive: true });
    const res = run(HOST, [
        'render', projectFile,
        '--trace', path.join(captureDir, 'trace.jsonl'),
        '--frames', String(opts.frames),
        '--out', out,
        '--renderer', renderer,
        '--ids',
        '--scale', '1',
        '--username', 'player0000',
        '--no-pen'
    ]);
    if (res.status !== 0 && res.status !== 3) {
        throw new SetupError(`render ${p} ${renderer} --no-pen failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return out;
}

function compareProject(opts, p, captureDir, refDir, render) {
    const results = {};
    for (const renderer of ['cpu', 'gpu']) {
        const got = render[renderer];
        const jsonPath = path.join(opts.work, 'compare', `${p}_${renderer}.json`);
        fs.mkdirSync(path.dirname(jsonPath), { recursive: true });
        const args = [
            'compare',
            '--ref', refDir,
            '--got', got.dir,
            '--frames', String(opts.frames),
            '--tol', String(TOL),
            '--mae-max', String(THRESHOLDS[p].maeMax),
            '--tol-share-max', String(THRESHOLDS[p].tolShareMax),
            '--cell', String(CELL),
            '--cell-share-max', String(CELL_SHARE_MAX),
            '--ids', got.dir,
            '--trace', path.join(captureDir, 'trace-gate.jsonl'),
            '--json', jsonPath
        ];
        if (got.missingFile) args.push('--missing', got.missingFile);
        const res = run(VERIFY, args, { timeout: 180000 });
        let json = null;
        try {
            json = JSON.parse(fs.readFileSync(jsonPath, 'utf8'));
        } catch {
            // missing or unreadable JSON
        }
        results[renderer] = {
            status: res.status,
            json,
            stdout: tail(res.stdout),
            stderr: tail(res.stderr)
        };
    }
    return results;
}

function summarizeCompare(result) {
    const json = result.json;
    if (!json) {
        return {
            pass: false,
            mae: null,
            pctOverTol: null,
            worstCell: null,
            worstCellAt: null,
            worstCellFrame: null,
            coverageDelta: null,
            gates: [],
            failedGates: ['compare-json-missing']
        };
    }
    const metrics = json.metrics || [];
    let worstCell = -1;
    let worstCellAt = null;
    let worstCellFrame = null;
    let coverageDelta = 0;
    for (const metric of metrics) {
        if (typeof metric.cell_over === 'number' && metric.cell_over > worstCell) {
            worstCell = metric.cell_over;
            worstCellAt = metric.cell_at || null;
            worstCellFrame = metric.frame;
        }
        coverageDelta += Math.abs((metric.coverage_ref || 0) - (metric.coverage_got || 0));
    }
    coverageDelta = metrics.length > 0 ? coverageDelta / metrics.length : null;
    const gates = json.gates || [];
    return {
        pass: json.pass === true && result.status === 0,
        mae: json.aggregate && json.aggregate.mae ? json.aggregate.mae.mean : null,
        pctOverTol: json.aggregate && json.aggregate.pct_over_tol ? json.aggregate.pct_over_tol.mean : null,
        worstCell: worstCell >= 0 ? worstCell : null,
        worstCellAt,
        worstCellFrame,
        coverageDelta,
        gates,
        failedGates: gates.filter(gate => !gate.pass).map(gate => gate.name)
    };
}

function motionProject(opts, p, captureDir, render) {
    const results = {};
    for (const renderer of ['cpu', 'gpu']) {
        const jsonPath = path.join(opts.work, 'motion', `${p}_${renderer}.json`);
        fs.mkdirSync(path.dirname(jsonPath), { recursive: true });
        const res = run(VERIFY, [
            'motion',
            '--trace', path.join(captureDir, 'trace-gate.jsonl'),
            '--ids', render[renderer].dir,
            '--frames', String(opts.frames),
            '--json', jsonPath
        ], { timeout: 180000 });
        let json = null;
        try {
            json = JSON.parse(fs.readFileSync(jsonPath, 'utf8'));
        } catch {
            // missing or unreadable JSON
        }
        let worstRaw = null;
        let worstCorrected = null;
        if (json && Array.isArray(json.targets)) {
            for (const target of json.targets) {
                if (typeof target.max_raw_error === 'number' && (worstRaw === null || target.max_raw_error > worstRaw)) {
                    worstRaw = target.max_raw_error;
                }
                if (typeof target.max_corrected_error === 'number' &&
                    (worstCorrected === null || target.max_corrected_error > worstCorrected)) {
                    worstCorrected = target.max_corrected_error;
                }
            }
        }
        results[renderer] = {
            status: res.status,
            pass: res.status === 0 && json !== null && json.pass === true,
            json,
            worstRaw,
            worstCorrected,
            failures: json && Array.isArray(json.failures) ? json.failures.length : null,
            stdout: tail(res.stdout),
            stderr: tail(res.stderr)
        };
    }
    return results;
}

function penProject(opts, p, captureDir, render, penTrace) {
    const results = {};
    for (const renderer of ['cpu', 'gpu']) {
        const nopen = renderNoPen(opts, p, captureDir, renderer);
        const res = run(VERIFY, [
            'pen',
            '--trace', penTrace,
            '--got', render[renderer].dir,
            '--got-nopen', nopen,
            '--frames', String(opts.frames)
        ]);
        const summary = (res.stdout || '').trim().split(/\r?\n/).filter(Boolean).pop() || '';
        results[renderer] = {
            status: res.status,
            pass: res.status === 0,
            summary,
            stdout: tail(res.stdout),
            stderr: tail(res.stderr)
        };
    }
    return results;
}

function runEngine(opts, p, projDir, frames, repeat, warmup = 0) {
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

function runEngineWithRetry(opts, p, projDir, frames, repeat, warmup = 0) {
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

function perfProject(opts, p, captureDir) {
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

function formatNumber(value, digits = 4) {
    if (value === null || value === undefined || !Number.isFinite(value)) return '—';
    return Number(value).toFixed(digits);
}

function formatPercent(value, digits = 4) {
    if (value === null || value === undefined || !Number.isFinite(value)) return '—';
    return `${(value * 100).toFixed(digits)}%`;
}

function buildReport(opts, state) {
    const lines = [];
    lines.push('# scratch2lua comparison report');
    lines.push('');
    lines.push(`Projects: ${state.projects.join(', ')}; capture ${opts.frames} frames at ${CAPTURE_FPS} fps, seed ${CAPTURE_SEED}.`);
    lines.push('');

    lines.push('## Capture profile');
    lines.push('');
    lines.push('| project | frames | trace sha256 | frames sha256 | profile sha256 | profile | verify | pen ops | targets | threads max | clones max |');
    lines.push('|---|---|---|---|---|---|---|---|---|---|---|');
    for (const p of state.projects) {
        const cap = state.captures[p];
        const profile = state.profiles[p];
        const counts = profile ? profile.profile.counts : null;
        lines.push(`| ${p} | ${profile ? profile.frame_count : '—'} | ${profile ? shortHash(profile.trace_sha256) : '—'} | ` +
            `${profile ? shortHash(profile.frames_sha256) : '—'} | ${profile ? shortHash(profile.profile_sha256) : '—'} | ` +
            `${state.profileStatus[p] || '—'} | ${cap ? (cap.verifyOk ? 'PASS' : 'FAIL') : '—'} | ` +
            `${counts ? counts.penOpsTotal : '—'} | ${counts ? counts.targets : '—'} | ` +
            `${counts ? counts.threadsMax : '—'} | ${counts ? counts.clonesMax : '—'} |`);
    }
    lines.push('');
    if (state.profileDiffs.length > 0) {
        lines.push('Profile mismatches:');
        for (const diff of state.profileDiffs) lines.push(`- ${diff}`);
    } else if (state.profileChecked) {
        lines.push('Profile: PASS (regenerated capture hashes match expected.json).');
    } else {
        lines.push('Profile: not checked (--skip-captures or --update-profile).');
    }
    lines.push('');

    lines.push('## Parity (host vs regenerated scratch-vm reference)');
    lines.push('');
    lines.push(`Thresholds: tol ${TOL}, cell ${CELL}x${CELL}, cell-share-max ${CELL_SHARE_MAX}; ` +
        `per-project mae-max / tol-share-max: ` +
        PROJECTS.map(p => `${p} ${THRESHOLDS[p].maeMax}/${THRESHOLDS[p].tolShareMax}`).join(', ') + '.');
    lines.push('');
    lines.push('| project | renderer | MAE mean | pct over tol | worst cell | coverage delta | gates |');
    lines.push('|---|---|---|---|---|---|---|');
    for (const p of state.projects) {
        for (const renderer of ['cpu', 'gpu']) {
            const summary = state.parity[p] && state.parity[p][renderer];
            if (!summary) {
                lines.push(`| ${p} | ${renderer} | — | — | — | — | not run |`);
                continue;
            }
            const cell = summary.worstCell === null ? '—' :
                `${formatNumber(summary.worstCell, 3)} at (${summary.worstCellAt ? summary.worstCellAt.join(',') : '?'}) f${summary.worstCellFrame}`;
            const gates = summary.gates.length === 0 ? '—' :
                summary.gates.map(gate => `${gate.name}:${gate.pass ? 'PASS' : 'FAIL'}`).join(' ');
            lines.push(`| ${p} | ${renderer} | ${formatNumber(summary.mae)} | ${formatPercent(summary.pctOverTol)} | ` +
                `${cell} | ${formatNumber(summary.coverageDelta)} | ${gates} |`);
        }
    }
    lines.push('');
    if (state.parityFailures.length > 0) {
        lines.push('Gate failures:');
        for (const failure of state.parityFailures) lines.push(`- ${failure}`);
    } else if (state.parityChecked) {
        lines.push('Gate failures: none.');
    }
    lines.push('');

    lines.push('## Motion');
    lines.push('');
    lines.push('| project | renderer | verdict | worst raw px | worst corrected px | failures |');
    lines.push('|---|---|---|---|---|---|');
    for (const p of state.projects) {
        for (const renderer of ['cpu', 'gpu']) {
            const motion = state.motion[p] && state.motion[p][renderer];
            if (!motion) {
                lines.push(`| ${p} | ${renderer} | not run | — | — | — |`);
                continue;
            }
            lines.push(`| ${p} | ${renderer} | ${motion.pass ? 'PASS' : 'FAIL'} | ${formatNumber(motion.worstRaw, 2)} | ` +
                `${formatNumber(motion.worstCorrected, 2)} | ${motion.failures === null ? '—' : motion.failures} |`);
        }
    }
    lines.push('');
    if (state.motionFailures.length > 0) {
        lines.push('Motion failures:');
        for (const failure of state.motionFailures) lines.push(`- ${failure}`);
    }
    lines.push('');

    if (state.penChecked) {
        lines.push('## Pen');
        lines.push('');
        lines.push('| project | renderer | verdict | summary |');
        lines.push('|---|---|---|---|');
        for (const p of state.projects) {
            for (const renderer of ['cpu', 'gpu']) {
                const pen = state.pen[p] && state.pen[p][renderer];
                if (!pen) {
                    lines.push(`| ${p} | ${renderer} | not run | — |`);
                    continue;
                }
                lines.push(`| ${p} | ${renderer} | ${pen.pass ? 'PASS' : 'FAIL'} | ${pen.summary.replace(/\|/g, '\\|')} |`);
            }
        }
        lines.push('');
        if (state.penFailures.length > 0) {
            lines.push('Pen failures:');
            for (const failure of state.penFailures) lines.push(`- ${failure}`);
        }
        lines.push('');
    }

    if (state.perfChecked) {
        lines.push('## Performance vs TurboWarp');
        lines.push('');
        lines.push('Step is `bench engine --fencing`; draw and frame are `bench windowed --renderer gpu --no-ui` ' +
            '(best repeat). The windowed frame is the render+present path and does not include the engine step; ' +
            'the TurboWarp steady frame is step + draw. `bench leak` is not used: it steps through `s2l_engine_step` ' +
            'and includes the live snapshot, which the engine and TurboWarp steps do not.');
        lines.push('');
        lines.push('| project | side | step ms | draw ms | frame ms | notes |');
        lines.push('|---|---|---|---|---|---|');
        for (const p of state.perfProjects) {
            const perf = state.perf[p];
            if (!perf) {
                lines.push(`| ${p} | — | — | — | — | not run |`);
                continue;
            }
            const engineNote = perf.engine.steadyDerived
                ? `engine 1f frame 0 + ${perf.engine.frames}f total (frames 1-${perf.engine.steadyFrames} derived steady)`
                : `engine ${perf.engine.frames}f x ${perf.engine.repeats}` +
                    (perf.engine.warmupFrames ? ` after ${perf.engine.warmupFrames} warmup` : '');
            lines.push(`| ${p} | TurboWarp steady | ${formatNumber(perf.turbowarp.steadyStepMs, 3)} | ` +
                `${formatNumber(perf.turbowarp.steadyDrawMs, 3)} | ${formatNumber(perf.turbowarp.steadyFrameMs, 3)} | ` +
                `120 frames, skip 180, ${opts.repeat} repeats; frame = step + draw; draw is inside step |`);
            lines.push(`| ${p} | TurboWarp batch | ${formatNumber(perf.turbowarp.batchStepOnlyMs, 4)} | ` +
                `${formatNumber(perf.turbowarp.batchDrawHotMs, 4)} | — | step excl draw / draw hot (sub-tick probe) |`);
            lines.push(`| ${p} | scratch2lua | ${formatNumber(perf.ours.stepMs, 3)} | ${formatNumber(perf.ours.drawMs, 3)} | ` +
                `${formatNumber(perf.ours.frameMs, 3)} | ${engineNote}; ` +
                `windowed ${perf.windowed.frames}f x ${opts.repeat} GPU --no-ui; frame = windowed frame |`);
        }
        lines.push('');
        for (const p of state.perfProjects) {
            const perf = state.perf[p];
            if (!perf) continue;
            lines.push(`- ${p}: step ${formatNumber(perf.ratios.stepVsTwSteady, 2)}x vs TW steady step ` +
                `(${formatNumber(perf.ratios.stepVsTwBatch, 2)}x vs TW batch step-only); ` +
                `draw ${formatNumber(perf.ratios.drawVsTwSteady, 2)}x vs TW steady draw ` +
                `(${formatNumber(perf.ratios.drawVsTwBatch, 2)}x vs TW batch draw-hot); ` +
                `windowed frame ${formatNumber(perf.ratios.frameVsTwSteady, 2)}x vs TW steady frame (step + draw).`);
            if (perf.engine.steadyDerived) {
                lines.push(`  - engine: frame 0 ${formatNumber(perf.engine.frame0StepMs, 1)} ms ` +
                    `(texture decode), ${perf.engine.frames}-frame average ${formatNumber(perf.engine.multiFrameAverageMs, 1)} ms; ` +
                    `frames 1-${perf.engine.steadyFrames} derived steady ${formatNumber(perf.ours.stepMs, 3)} ms ` +
                    `(bench engine --fencing; single run each).`);
            } else {
                const spread = perf.ours.stepSpreadPct;
                lines.push(`  - engine: ${perf.engine.frames} frames x ${perf.engine.repeats} repeats; ` +
                    `median ${formatNumber(perf.ours.stepMs, 3)} ms, best ${formatNumber(perf.ours.bestStepMs, 3)} ms` +
                    `${spread !== null && spread !== undefined ? `, spread ${formatNumber(spread, 1)}%` : ''}.`);
            }
            lines.push(`  - windowed: ${perf.windowed.frames} frames, frame ${formatNumber(perf.windowed.frameMs, 3)} ms, ` +
                `render ${formatNumber(perf.windowed.renderMs, 3)} ms, present ${formatNumber(perf.windowed.presentMs, 3)} ms, ` +
                `${formatNumber(perf.windowed.fps, 1)} fps, direct=${perf.windowed.direct}.`);
            const checks = perf.turbowarp.checks || {};
            lines.push(`  - TurboWarp checks: hidden=${checks.hidden}, draw_per_step=${checks.draw_per_step}, ` +
                `targets ${checks.targets_start}->${checks.targets_end}, threads ${checks.threads_start}->${checks.threads_end}, ` +
                `webgl=${checks.webgl || '?'}.`);
        }
        lines.push('');
        if (state.perfFailures.length > 0) {
            lines.push('Performance failures:');
            for (const failure of state.perfFailures) lines.push(`- ${failure}`);
        }
        lines.push('');
    }

    if (state.fuzzChecked) {
        lines.push('## Differential fuzzing');
        lines.push('');
        const fuzz = state.fuzz;
        lines.push(`Seed ${fuzz.seed}, ${fuzz.generated.length} generated cases, ${fuzz.corpus.length} corpus cases, ` +
            `${fuzz.knownFailures.length} known failure(s), ${fuzz.newFailures.length} new failure(s).`);
        lines.push('');
        const failures = [...fuzz.corpus.filter(r => r.kind !== 'pass'), ...fuzz.generated.filter(r => r.kind !== 'pass')];
        const seen = new Set();
        if (failures.length > 0) {
            lines.push('| case | kind | summary |');
            lines.push('|---|---|---|');
            for (const failure of failures) {
                if (seen.has(failure.id)) continue;
                seen.add(failure.id);
                const summary = (failure.diff || '').split(/\r?\n/).slice(0, 2).join(' ').replace(/\|/g, '\\|');
                lines.push(`| ${failure.id} | ${failure.kind} | ${summary} |`);
            }
        } else {
            lines.push('No failures.');
        }
        lines.push('');
    }

    lines.push('## Result');
    lines.push('');
    lines.push(state.failures.length === 0 ? 'PASS — all gates passed.' : `FAIL — ${state.failures.length} failure(s):`);
    for (const failure of state.failures) lines.push(`- ${failure}`);
    lines.push('');
    return lines.join('\n');
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    const projects = selectedProjects(opts);
    const perfProjects = PERF_PROJECTS.filter(p => projects.includes(p));
    fs.mkdirSync(opts.work, { recursive: true });

    if (!opts.skipBuild) buildAll();
    checkSetup(opts, projects);
    ensureCaptureNodeModules(opts);

    const state = {
        projects,
        perfProjects,
        captures: {},
        profiles: {},
        profileStatus: {},
        profileDiffs: [],
        profileChecked: false,
        parity: {},
        parityFailures: [],
        parityChecked: false,
        motion: {},
        motionFailures: [],
        pen: {},
        penFailures: [],
        penChecked: false,
        perf: {},
        perfFailures: [],
        perfChecked: false,
        fuzz: null,
        fuzzChecked: false,
        failures: []
    };

    for (const p of projects) {
        let captureDir;
        if (opts.skipCaptures) {
            captureDir = path.join(opts.work, 'capture', p);
            requireFile(path.join(captureDir, 'trace.jsonl'), `${p} capture trace`);
            requireFile(path.join(captureDir, 'meta.json'), `${p} capture meta`);
            const verifyPath = path.join(captureDir, 'verify.json');
            const verify = fs.existsSync(verifyPath) ? JSON.parse(fs.readFileSync(verifyPath, 'utf8')) : null;
            state.captures[p] = {
                dir: captureDir,
                seconds: null,
                verifyOk: verify ? verify.ok === true : false,
                verify,
                verifyError: verify ? null : 'verify.json missing'
            };
        } else {
            state.captures[p] = await captureProject(opts, p);
        }
        captureDir = state.captures[p].dir;
        if (!state.captures[p].verifyOk) {
            state.failures.push(`capture ${p}: verify failed${state.captures[p].verifyError ? ` (${state.captures[p].verifyError})` : ''}`);
        }
        const profile = computeProfile(captureDir, path.join(opts.real, `${p}.sb3`));
        state.profiles[p] = profile;
        if (profile.frame_count !== opts.frames) {
            state.failures.push(`capture ${p}: ${profile.frame_count} frames, expected ${opts.frames}`);
        }
        await writeGateTrace(captureDir);
    }

    if (opts.updateProfile) {
        writeExpected(state.profiles, opts);
        for (const p of projects) state.profileStatus[p] = 'UPDATED';
        log(`profile: wrote ${EXPECTED_PATH}`);
    } else {
        const expected = loadExpected();
        if (!expected) {
            throw new SetupError(`expected.json missing at ${EXPECTED_PATH}; run once with --update-profile`);
        }
        state.profileChecked = true;
        for (const p of projects) {
            const exp = expected.projects && expected.projects[p];
            if (!exp) {
                state.profileStatus[p] = 'MISSING';
                state.profileDiffs.push(`${p}: missing from expected.json`);
                continue;
            }
            const diffs = compareProfile(exp, state.profiles[p]);
            if (diffs.length === 0) {
                state.profileStatus[p] = 'PASS';
            } else {
                state.profileStatus[p] = 'FAIL';
                for (const diff of diffs) state.profileDiffs.push(`${p}: ${diff}`);
            }
        }
        for (const diff of state.profileDiffs) state.failures.push(`profile: ${diff}`);
        log(`profile: ${state.profileDiffs.length === 0 ? 'PASS' : `FAIL (${state.profileDiffs.length} mismatch(es))`}`);
    }

    if (!opts.skipRender) {
        state.parityChecked = true;
        for (const p of projects) {
            const captureDir = state.captures[p].dir;
            const render = renderProject(opts, p, captureDir);
            for (const renderer of ['cpu', 'gpu']) {
                if (!render[renderer].ok) {
                    const failure = `render ${p} ${renderer}: exit ${render[renderer].status} (${render[renderer].stderr || render[renderer].stdout})`;
                    state.parityFailures.push(failure);
                    state.failures.push(failure);
                }
            }
            const refDir = prepareRefFrames(opts, p, captureDir);
            const compare = compareProject(opts, p, captureDir, refDir, render);
            state.parity[p] = {};
            for (const renderer of ['cpu', 'gpu']) {
                const summary = summarizeCompare(compare[renderer]);
                state.parity[p][renderer] = summary;
                if (!summary.pass) {
                    const detail = summary.failedGates.length > 0
                        ? summary.failedGates.join(', ')
                        : `exit ${compare[renderer].status}`;
                    const failure = `parity ${p} ${renderer}: ${detail}`;
                    state.parityFailures.push(failure);
                    state.failures.push(failure);
                }
            }
            const motion = motionProject(opts, p, captureDir, render);
            state.motion[p] = {};
            for (const renderer of ['cpu', 'gpu']) {
                state.motion[p][renderer] = motion[renderer];
                if (!motion[renderer].pass) {
                    const failure = `motion ${p} ${renderer}: ${motion[renderer].stderr || motion[renderer].stdout || `exit ${motion[renderer].status}`}`;
                    state.motionFailures.push(failure);
                    state.failures.push(failure);
                }
            }
            if (opts.pen) {
                const penOps = state.profiles[p].profile.counts.penOpsTotal;
                if (penOps > 0) {
                    const penTrace = await writePenTrace(captureDir);
                    const pen = penProject(opts, p, captureDir, render, penTrace);
                    state.pen[p] = pen;
                    for (const renderer of ['cpu', 'gpu']) {
                        if (!pen[renderer].pass) {
                            const failure = `pen ${p} ${renderer}: ${pen[renderer].summary || pen[renderer].stderr || `exit ${pen[renderer].status}`}`;
                            state.penFailures.push(failure);
                            state.failures.push(failure);
                        }
                    }
                }
            }
        }
        state.penChecked = opts.pen;
    }

    if (!opts.skipPerf && perfProjects.length > 0) {
        state.perfChecked = true;
        for (const p of perfProjects) {
            const perf = perfProject(opts, p, state.captures[p].dir);
            state.perf[p] = perf;
            const checks = perf.turbowarp.checks || {};
            if (checks.hidden !== false) state.perfFailures.push(`${p}: TurboWarp page hidden`);
            if (Array.isArray(checks.page_errors) && checks.page_errors.length > 0) {
                state.perfFailures.push(`${p}: TurboWarp page errors: ${checks.page_errors.join('; ')}`);
            }
            if (checks.draw_per_step !== undefined && checks.draw_per_step !== 1) {
                state.perfFailures.push(`${p}: TurboWarp draw_per_step ${checks.draw_per_step}`);
            }
        }
        for (const failure of state.perfFailures) state.failures.push(`perf: ${failure}`);
    }

    if (!opts.skipFuzz) {
        state.fuzzChecked = true;
        log(`fuzz: seed ${opts.seed}, ${opts.fuzzCases} cases, corpus ${CORPUS_DIR}`);
        const summary = runFuzz({
            root: REPO,
            work: opts.work,
            lua: opts.lua,
            nodePath: opts.vmRoot,
            s2l: S2L,
            seed: opts.seed,
            cases: opts.fuzzCases,
            frames: opts.fuzzFrames,
            traceSeed: 12345,
            corpusDir: CORPUS_DIR,
            log: line => log(line)
        });
        const knownFailures = summary.corpus.filter(result => result.kind !== 'pass');
        state.fuzz = {
            seed: summary.seed,
            cases: summary.cases,
            frames: summary.frames,
            traceSeed: summary.traceSeed,
            generated: summary.generated,
            corpus: summary.corpus,
            knownFailures,
            newFailures: summary.newFailures
        };
        for (const failure of summary.newFailures) {
            state.failures.push(`fuzz: new failure ${failure.id} (${failure.kind})`);
        }
        if (opts.strictFuzz) {
            for (const failure of knownFailures) {
                state.failures.push(`fuzz: known failure ${failure.id} (${failure.kind})`);
            }
        }
        log(`fuzz: ${summary.generated.length} generated, ${summary.corpus.length} corpus, ` +
            `${knownFailures.length} known failure(s), ${summary.newFailures.length} new failure(s)`);
    }

    const report = buildReport(opts, state);
    fs.writeFileSync(path.join(opts.work, 'report.md'), report);
    const jsonReport = {
        options: {
            frames: opts.frames,
            repeat: opts.repeat,
            seed: opts.seed,
            fuzzCases: opts.fuzzCases,
            fuzzFrames: opts.fuzzFrames,
            projects,
            perfProjects
        },
        captures: Object.fromEntries(projects.map(p => [p, {
            seconds: state.captures[p].seconds,
            verifyOk: state.captures[p].verifyOk,
            verify: state.captures[p].verify
        }])),
        profiles: Object.fromEntries(projects.map(p => [p, {
            project_sha256: state.profiles[p].project_sha256,
            trace_sha256: state.profiles[p].trace_sha256,
            frames_sha256: state.profiles[p].frames_sha256,
            profile_sha256: state.profiles[p].profile_sha256,
            frame_count: state.profiles[p].frame_count,
            counts: state.profiles[p].profile.counts,
            versions: state.profiles[p].profile.versions,
            webgl_renderer: state.profiles[p].profile.webgl.renderer
        }])),
        profileStatus: state.profileStatus,
        profileDiffs: state.profileDiffs,
        parity: state.parity,
        motion: state.motion,
        pen: state.pen,
        perf: state.perf,
        fuzz: state.fuzz ? {
            seed: state.fuzz.seed,
            cases: state.fuzz.cases,
            frames: state.fuzz.frames,
            traceSeed: state.fuzz.traceSeed,
            corpusCount: state.fuzz.corpus.length,
            knownFailures: state.fuzz.knownFailures.map(r => ({ id: r.id, kind: r.kind, diff: r.diff })),
            newFailures: state.fuzz.newFailures.map(r => ({ id: r.id, kind: r.kind, diff: r.diff })),
            generated: state.fuzz.generated.map(r => ({ id: r.id, kind: r.kind }))
        } : null,
        failures: state.failures,
        pass: state.failures.length === 0
    };
    fs.writeFileSync(path.join(opts.work, 'report.json'), JSON.stringify(jsonReport, null, 2) + '\n');
    process.stdout.write('\n' + report + '\n');
    process.exit(state.failures.length === 0 ? 0 : 1);
}

main().catch(err => {
    if (err instanceof SetupError) {
        process.stderr.write(`comparison: ${err.message}\n`);
        process.exit(2);
    }
    process.stderr.write(`comparison: ${err && err.stack ? err.stack : err}\n`);
    process.exit(2);
});
