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
import { runFuzz } from './fuzz.mjs';
import {
    REPO, HOME, PROJECTS, PERF_PROJECTS, CAPTURE_FRAMES, EXPECTED_PATH, CORPUS_DIR,
    S2L, HOST, VERIFY, BENCH, SetupError, log, run, runChecked, requireFile, requireDir
} from './lib/common.mjs';
import {
    captureProject, computeProfile, compareProfile, loadExpected, writeExpected,
    writeGateTrace, writePenTrace, prepareRefFrames, renderProject, compareProject,
    summarizeCompare, motionProject, penProject
} from './lib/capture.mjs';
import { perfProject } from './lib/perf.mjs';
import { buildReport } from './lib/report.mjs';
import { runTeardownSelfTest } from './teardown_test.mjs';

function firstExistingDir(candidates) {
    for (const candidate of candidates) {
        try {
            if (fs.statSync(candidate).isDirectory()) return candidate;
        } catch {
            // try the next candidate
        }
    }
    return null;
}

function parseArgs(argv) {
    const opts = {
        work: path.join(REPO, 'build', 'comparison'),
        real: path.join(HOME, '.capy', 'work', 'ref', 'real'),
        lua: process.env.LUA || path.join(HOME, '.capy', 'work', 'ref', process.platform === 'win32' ? 'lua.exe' : 'lua'),
        vmRoot: path.join(HOME, '.capy', 'work', 'ref', 'node_modules'),
        captureNodeModules: firstExistingDir([
            path.join(HOME, '.capy', 'work', 'turbowarp', 'node_modules'),
            path.join(HOME, '.capy', 'work', 'ref', 'refcap-warp', 'node_modules')
        ]) || path.join(HOME, '.capy', 'work', 'turbowarp', 'node_modules'),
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
        skipProfile: false,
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
        case '--skip-profile': opts.skipProfile = true; break;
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
                '  --skip-profile             skip the expected.json profile check\n' +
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

function buildAll(opts) {
    const buildBench = !opts.skipPerf && process.platform === 'win32';
    log(`build: host${buildBench ? ', bench' : ''}, s2l`);
    const ninja = run('ninja', ['--version'], { timeout: 10000 }).status === 0;
    const configure = (label, src, build, targets) => {
        const args = ['-S', src, '-B', build, '-DCMAKE_BUILD_TYPE=Release'];
        if (ninja) args.push('-G', 'Ninja');
        runChecked(`cmake configure ${label}`, 'cmake', args);
        runChecked(`cmake build ${label}`, 'cmake', ['--build', build, '--target', ...targets]);
    };
    configure('host', path.join(REPO, 'src', 'host'), path.join(REPO, 'build', 'host'), ['scratchhost', 's2l-verify']);
    if (buildBench) {
        configure('bench', path.join(REPO, 'bench'), path.join(REPO, 'build', 'bench'), ['bench']);
    }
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
    if (!opts.skipPerf) {
        if (process.platform !== 'win32') {
            throw new SetupError('perf comparison needs the Windows bench binary; pass --skip-perf on Linux');
        }
        requireDir(opts.twNodeModules, 'TurboWarp node_modules');
    }
    if (!opts.skipBuild) return;
    requireFile(S2L, 's2l');
    requireFile(HOST, 'scratchhost');
    requireFile(VERIFY, 's2l-verify');
    if (!opts.skipPerf) requireFile(BENCH, 'bench');
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    const projects = selectedProjects(opts);
    const perfProjects = PERF_PROJECTS.filter(p => projects.includes(p));
    fs.mkdirSync(opts.work, { recursive: true });

    if (!opts.skipBuild) buildAll(opts);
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

    try {
        await runTeardownSelfTest();
    } catch (error) {
        state.failures.push(`teardown self-test: ${error && error.message ? error.message : error}`);
    }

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

    if (opts.skipProfile) {
        for (const p of projects) state.profileStatus[p] = 'SKIPPED';
        log('profile: skipped (--skip-profile)');
    } else if (opts.updateProfile) {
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
