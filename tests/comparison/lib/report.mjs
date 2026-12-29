// Markdown report builder for the comparison suite.

import {
    PROJECTS, THRESHOLDS, CELL, CELL_SHARE_MAX, TOL, CAPTURE_FPS, CAPTURE_SEED, shortHash
} from './common.mjs';
import { formatNumber, formatPercent } from './perf.mjs';

export function buildReport(opts, state) {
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
    } else if (opts.skipProfile) {
        lines.push('Profile: skipped (--skip-profile).');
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
