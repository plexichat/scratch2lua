#!/usr/bin/env node
/*
 * Checks captured reference frames for real content.
 *
 *   node verify.mjs --dir ~/.capy/work/ref/capture/game2048
 *   node verify.mjs --dir .../blank --expect blank
 *
 * For every PNG it decodes the pixels and reports unique colour count, the
 * modal (background) colour, coverage outside that colour and luminance
 * variance. A frame with fewer than --min-unique colours or less than
 * --min-coverage non-background pixels is a failure for --expect content.
 *
 * It also cross-checks trace.jsonl against meta.json: frame count, required
 * SPEC 4.1 fields, pen/sound totals and per-frame counts.
 */

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import {PNG} from 'pngjs';

// Accept ~ and git-bash /c/... paths like capture.mjs does.
function expandHome (file) {
    if (!file) return file;
    if (file === '~') return os.homedir();
    if (file.startsWith('~/') || file.startsWith('~' + path.sep)) {
        return path.join(os.homedir(), file.slice(2));
    }
    if (process.platform === 'win32') {
        const match = /^\/([a-zA-Z])\/(.*)$/.exec(file);
        if (match) {
            return `${match[1].toUpperCase()}${path.sep}${match[2].replace(/\//g, path.sep)}`;
        }
    }
    return file;
}

const USAGE = `usage: node verify.mjs --dir DIR [--expect content|blank|backdrop]
                        [--min-unique 12] [--min-coverage 0.02] [--json]

  --dir DIR            a capture output directory (frames/, trace.jsonl, meta.json)
  --expect content     frames must show content (default)
  --expect blank       frames must be essentially one colour
  --expect backdrop    frames must have a uniform 1px border in the modal colour
                       (proves the canvas clear colour is the project's backdrop)
  --min-unique N       minimum unique colours per frame for content (default 12)
  --min-coverage F     minimum non-background pixel share for content (default 0.02)
  --json               print the full metrics object
`;

function die (message) {
    process.stderr.write(`ref-verify: ${message}\n`);
    process.exit(2);
}

function parseArgs (argv) {
    const opts = {
        dir: null,
        expect: 'content',
        minUnique: 12,
        minCoverage: 0.02,
        json: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const need = () => {
            if (i + 1 >= argv.length) die(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--dir': opts.dir = expandHome(need()); break;
        case '--expect': opts.expect = need(); break;
        case '--min-unique': opts.minUnique = Number(need()); break;
        case '--min-coverage': opts.minCoverage = Number(need()); break;
        case '--json': opts.json = true; break;
        case '--help': case '-h': process.stdout.write(USAGE); process.exit(0); break;
        default: die(`unknown option ${arg}`);
        }
    }
    if (!opts.dir) die('--dir is required');
    if (!['content', 'blank', 'backdrop'].includes(opts.expect)) die('--expect must be content, blank or backdrop');
    if (!fs.existsSync(opts.dir)) die(`no such directory: ${opts.dir}`);
    return opts;
}

function frameMetrics (file) {
    const png = PNG.sync.read(fs.readFileSync(file));
    const counts = new Map();
    let sumLuma = 0;
    let sumLumaSq = 0;
    const total = png.width * png.height;
    const borderColours = new Set();
    for (let i = 0; i < total; i++) {
        const offset = i * 4;
        const rgb = (png.data[offset] << 16) | (png.data[offset + 1] << 8) | png.data[offset + 2];
        counts.set(rgb, (counts.get(rgb) || 0) + 1);
        const x = i % png.width;
        const y = (i - x) / png.width;
        if (x === 0 || y === 0 || x === png.width - 1 || y === png.height - 1) {
            borderColours.add(rgb);
        }
        const luma = 0.2126 * png.data[offset] + 0.7152 * png.data[offset + 1] + 0.0722 * png.data[offset + 2];
        sumLuma += luma;
        sumLumaSq += luma * luma;
    }
    let modal = 0;
    let modalCount = 0;
    for (const [rgb, count] of counts) {
        if (count > modalCount || (count === modalCount && rgb < modal)) {
            modal = rgb;
            modalCount = count;
        }
    }
    const meanLuma = sumLuma / total;
    return {
        width: png.width,
        height: png.height,
        unique: counts.size,
        modal,
        modalShare: modalCount / total,
        coverage: 1 - modalCount / total,
        lumaVariance: sumLumaSq / total - meanLuma * meanLuma,
        meanLuma,
        borderColours: Array.from(borderColours)
    };
}

function hex (rgb) {
    return `#${rgb.toString(16).padStart(6, '0')}`;
}

function mean (values) {
    return values.length ? values.reduce((total, value) => total + value, 0) / values.length : 0;
}

const REQUIRED_TARGET_FIELDS = ['name', 'clone', 'x', 'y', 'direction', 'size', 'visible',
    'costume', 'variables', 'lists'];
const REQUIRED_FRAME_FIELDS = ['frame', 'targets', 'timer', 'answer', 'mouse', 'clones'];

async function checkTrace (dir) {
    const tracePath = path.join(dir, 'trace.jsonl');
    if (!fs.existsSync(tracePath)) return {error: 'trace.jsonl missing'};
    const problems = [];
    let penOps = 0;
    let clears = 0;
    let stamps = 0;
    let sounds = 0;
    let maxThreads = 0;
    const frames = [];
    // Streamed line by line: full-project traces run into the hundreds of
    // megabytes (mast3d with a loaded world), past V8's max string length, so
    // the file must never be read into one string.
    const rl = readline.createInterface({
        input: fs.createReadStream(tracePath, {encoding: 'utf8'}),
        crlfDelay: Infinity
    });
    let index = 0;
    for await (const line of rl) {
        if (line.trim() === '') {
            index++;
            continue;
        }
        let record;
        try {
            record = JSON.parse(line);
        } catch (err) {
            problems.push(`line ${index + 1}: invalid JSON (${err.message})`);
            index++;
            continue;
        }
        for (const field of REQUIRED_FRAME_FIELDS) {
            if (!(field in record)) problems.push(`line ${index + 1}: missing "${field}"`);
        }
        if (!Array.isArray(record.targets)) {
            problems.push(`line ${index + 1}: targets is not an array`);
        } else {
            record.targets.forEach((target, targetIndex) => {
                for (const field of REQUIRED_TARGET_FIELDS) {
                    if (!(field in target)) {
                        problems.push(`line ${index + 1} target ${targetIndex}: missing "${field}"`);
                    }
                }
            });
        }
        const pen = Array.isArray(record.pen) ? record.pen : [];
        for (const op of pen) {
            if (!op || typeof op.op !== 'string') {
                problems.push(`line ${index + 1}: pen op without "op"`);
                continue;
            }
            if (op.op === 'line' && ['x1', 'y1', 'x2', 'y2', 'color', 'size'].some(k => !(k in op))) {
                problems.push(`line ${index + 1}: line op missing fields`);
            }
            if (op.op === 'dot' && ['x', 'y', 'color', 'size'].some(k => !(k in op))) {
                problems.push(`line ${index + 1}: dot op missing fields`);
            }
            if (op.op === 'stamp') {
                stamps++;
                if (['x', 'y', 'target', 'costume', 'size', 'direction'].some(k => !(k in op))) {
                    problems.push(`line ${index + 1}: stamp op missing fields`);
                }
            }
            if (op.op === 'clear') clears++;
        }
        penOps += pen.length;
        const frameSounds = Array.isArray(record.sounds) ? record.sounds : [];
        for (const event of frameSounds) {
            if (!event || typeof event.asset !== 'string' || !('volume' in event) ||
                !('loops' in event) || !('target' in event)) {
                problems.push(`line ${index + 1}: sound event missing fields`);
            }
        }
        sounds += frameSounds.length;
        const threads = Array.isArray(record.threads) ? record.threads : [];
        maxThreads = Math.max(maxThreads, threads.length);
        for (const thread of threads) {
            if (!('target' in thread) || !('script' in thread) || !('state' in thread)) {
                problems.push(`line ${index + 1}: thread entry missing fields`);
            }
            if (!['running', 'waiting', 'done'].includes(thread.state)) {
                problems.push(`line ${index + 1}: thread state "${thread.state}" unknown`);
            }
        }
        frames.push(record.frame);
        index++;
    }
    return {lines: index, frames, penOps, clears, stamps, sounds, maxThreads, problems};
}

async function main () {
    const opts = parseArgs(process.argv.slice(2));
    const dir = path.resolve(opts.dir);
    const framesDir = path.join(dir, 'frames');
    if (!fs.existsSync(framesDir)) die(`no frames directory in ${dir}`);
    const metaPath = path.join(dir, 'meta.json');
    const meta = fs.existsSync(metaPath) ? JSON.parse(fs.readFileSync(metaPath, 'utf8')) : null;

    const files = fs.readdirSync(framesDir).filter(name => /^ref_\d+\.png$/.test(name)).sort();
    if (files.length === 0) die(`no frames in ${framesDir}`);

    const metrics = files.map(name => {
        const result = frameMetrics(path.join(framesDir, name));
        result.file = name;
        return result;
    });

    const failures = [];
    for (const result of metrics) {
        if (result.width !== 480 || result.height !== 360) {
            failures.push(`${result.file}: ${result.width}x${result.height} canvas, expected 480x360`);
        }
        if (opts.expect === 'blank') {
            if (result.unique > 2) failures.push(`${result.file}: ${result.unique} unique colours, expected <= 2`);
        } else if (opts.expect === 'backdrop') {
            if (result.borderColours.length !== 1) {
                failures.push(`${result.file}: border has ${result.borderColours.length} colours ` +
                    `(${result.borderColours.slice(0, 6).map(hex).join(', ')}), expected 1`);
            } else if (result.borderColours[0] !== result.modal) {
                failures.push(`${result.file}: border ${hex(result.borderColours[0])} is not the modal colour ` +
                    `${hex(result.modal)}`);
            }
        } else {
            if (result.unique < opts.minUnique) {
                failures.push(`${result.file}: ${result.unique} unique colours (< ${opts.minUnique})`);
            }
            if (result.coverage < opts.minCoverage) {
                failures.push(`${result.file}: coverage ${(result.coverage * 100).toFixed(2)}% (< ${(opts.minCoverage * 100).toFixed(0)}%)`);
            }
        }
    }

    const trace = await checkTrace(dir);
    if (trace.error) {
        failures.push(trace.error);
    } else {
        if (meta && meta.capture && meta.capture.frames !== trace.lines) {
            failures.push(`trace.jsonl has ${trace.lines} lines, meta says ${meta.capture.frames} frames`);
        }
        if (trace.lines !== files.length) {
            failures.push(`${files.length} PNGs but ${trace.lines} trace lines`);
        }
        if (meta && meta.counts && meta.counts.penOpsTotal !== trace.penOps) {
            failures.push(`meta penOpsTotal ${meta.counts.penOpsTotal} != trace ${trace.penOps}`);
        }
        if (meta && meta.counts && meta.counts.soundEventsTotal !== trace.sounds) {
            failures.push(`meta soundEventsTotal ${meta.counts.soundEventsTotal} != trace ${trace.sounds}`);
        }
        failures.push(...trace.problems.slice(0, 20));
    }

    const uniques = metrics.map(m => m.unique);
    const coverages = metrics.map(m => m.coverage);
    const variances = metrics.map(m => m.lumaVariance);
    const summary = {
        dir,
        project: meta ? meta.project.name : path.basename(dir),
        expect: opts.expect,
        frames: metrics.length,
        canvas: `${metrics[0].width}x${metrics[0].height}`,
        unique: {
            mean: Number(mean(uniques).toFixed(2)),
            min: Math.min(...uniques),
            max: Math.max(...uniques)
        },
        coverage: {
            mean: Number(mean(coverages).toFixed(4)),
            min: Number(Math.min(...coverages).toFixed(4)),
            max: Number(Math.max(...coverages).toFixed(4))
        },
        lumaVariance: {
            mean: Number(mean(variances).toFixed(2)),
            min: Number(Math.min(...variances).toFixed(2))
        },
        backdrop: {colour: hex(metrics[0].modal), documented: meta && meta.stage && meta.stage.background ?
            hex((Math.round(meta.stage.background[0] * 255) << 16) |
                (Math.round(meta.stage.background[1] * 255) << 8) |
                Math.round(meta.stage.background[2] * 255)) : null},
        trace: trace.error ? trace : {
            lines: trace.lines,
            penOps: trace.penOps,
            penOpsPerFrame: Number((trace.penOps / Math.max(1, trace.lines)).toFixed(2)),
            clears: trace.clears,
            stamps: trace.stamps,
            sounds: trace.sounds,
            maxThreads: trace.maxThreads
        },
        failures,
        ok: failures.length === 0
    };

    if (opts.json) {
        process.stdout.write(JSON.stringify(summary, null, 2) + '\n');
    } else {
        const percent = value => `${(value * 100).toFixed(2)}%`;
        process.stdout.write(
            `${summary.project}: ${summary.frames} frames ${summary.canvas}, ` +
            `unique colours mean ${summary.unique.mean} (min ${summary.unique.min}, max ${summary.unique.max}), ` +
            `coverage mean ${percent(summary.coverage.mean)} (min ${percent(summary.coverage.min)}), ` +
            `luma variance mean ${summary.lumaVariance.mean} (min ${summary.lumaVariance.min})\n` +
            `  backdrop ${summary.backdrop.colour}  ` +
            `pen ops ${summary.trace.penOps} (${summary.trace.penOpsPerFrame}/frame, ` +
            `${summary.trace.clears} clear, ${summary.trace.stamps} stamp)  ` +
            `sounds ${summary.trace.sounds}  max threads ${summary.trace.maxThreads}\n` +
            `  ${summary.ok ? 'OK' : `FAIL (${failures.length}):\n    ${failures.slice(0, 20).join('\n    ')}`}\n`);
    }
    process.exit(summary.ok ? 0 : 1);
}

await main();
