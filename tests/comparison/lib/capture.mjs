// Reference capture, profile comparison, rendering and parity/motion/pen gates.

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import readline from 'node:readline';
import { once } from 'node:events';
import {
    REPO, PROJECTS, THRESHOLDS, CELL, CELL_SHARE_MAX, TOL,
    CAPTURE_FPS, CAPTURE_SEED, EXPECTED_PATH, HOST, VERIFY,
    SetupError, log, tail, run, requireFile, sha256File, shortHash, parseJsonOutput
} from './common.mjs';

export async function captureProject(opts, p) {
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
    ], { timeout: 900000 });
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

export function computeProfile(captureDir, projectFile) {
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

export function firstDiff(a, b, prefix = '') {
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

export function compareProfile(expected, actual) {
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

export function loadExpected() {
    if (!fs.existsSync(EXPECTED_PATH)) return null;
    return JSON.parse(fs.readFileSync(EXPECTED_PATH, 'utf8'));
}

export function writeExpected(profiles, opts) {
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

export async function writeGateTrace(captureDir) {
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

export async function writePenTrace(captureDir) {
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

export function prepareRefFrames(opts, p, captureDir) {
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

export function renderProject(opts, p, captureDir) {
    const projectFile = path.join(opts.real, `${p}.sb3`);
    const trace = path.join(captureDir, 'trace.jsonl');
    const results = {};
    for (const renderer of ['cpu', 'gpu']) {
        const out = path.join(opts.work, 'render', p, renderer);
        /* The blank GPU run is the tightest form of the startup handoff: the
         * D3D11 prefetch thread is started just before a tiny project loads.
         * Repeat it so an intermittent startup crash fails the gate. */
        const attempts = p === 'blank' && renderer === 'gpu' ? 3 : 1;
        let res = null;
        let seconds = '0.0';
        for (let attempt = 0; attempt < attempts; attempt++) {
            fs.rmSync(out, { recursive: true, force: true });
            fs.mkdirSync(out, { recursive: true });
            const started = Date.now();
            res = run(HOST, [
                'render', projectFile,
                '--trace', trace,
                '--frames', String(opts.frames),
                '--out', out,
                '--renderer', renderer,
                '--ids',
                '--scale', '1',
                '--username', 'player0000'
            ]);
            seconds = ((Date.now() - started) / 1000).toFixed(1);
            if (res.status === 0 || res.status === 3) continue;
            break;
        }
        const missingFile = path.join(out, 'missing-assets.txt');
        const hasMissing = fs.existsSync(missingFile);
        const ok = res.status === 0 || res.status === 3;
        log(`render ${p} ${renderer}: ${seconds}s, exit ${res.status}${hasMissing ? ' (missing-assets.txt)' : ''}${attempts > 1 ? ` (${attempts} attempts)` : ''}`);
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

export function renderNoPen(opts, p, captureDir, renderer) {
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

export function compareProject(opts, p, captureDir, refDir, render) {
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

export function summarizeCompare(result) {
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

export function motionProject(opts, p, captureDir, render) {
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

export function penProject(opts, p, captureDir, render, penTrace) {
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
