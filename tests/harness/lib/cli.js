'use strict';

const fs = require('fs');
const path = require('path');

const DEFAULT_FPS = 30;

function nativePath(file) {
    if (!file) return file;
    let text = String(file);
    if (text === '~') return require('os').homedir();
    if (text.startsWith('~/') || text.startsWith('~' + String.fromCharCode(92))) {
        text = path.join(require('os').homedir(), text.slice(2));
    }
    if (process.platform === 'win32') {
        const match = /^\/([a-zA-Z])\/(.*)$/.exec(text);
        if (match) {
            text = match[1].toUpperCase() + ':' + String.fromCharCode(92) + match[2].replace(/\//g, String.fromCharCode(92));
        }
    }
    return text;
}

function die(message) {
    process.stderr.write(`run_sb3: ${message}\n`);
    process.exit(1);
}

function usage() {
    process.stderr.write(
        'usage: node run_sb3.js PROJECT.sb3 --frames N [--trace FILE] [--seed S]\n' +
        '         [--fps 30] [--inputs FILE] [--summary FILE] [--auto-answer TEXT]\n' +
        '         [--clock-local YYYY-MM-DDTHH:MM:SS] [--loop-mode frame|vm] [--quiet]\n'
    );
}

function parseArgs(argv) {
    if (!argv.length || argv[0] === '--help' || argv[0] === '-h') {
        usage();
        process.exit(argv.length ? 0 : 2);
    }
    const opts = {
        project: nativePath(argv[0]),
        frames: 30,
        trace: null,
        seed: 0,
        fps: DEFAULT_FPS,
        inputs: null,
        summary: null,
        autoAnswer: undefined,
        clockLocal: null,
        loopMode: 'frame',
        fields: 'required',
        varsFilter: 'all',
        listsFilter: 'all',
        quiet: false
    };
    for (let i = 1; i < argv.length; i++) {
        const arg = argv[i];
        const need = () => {
            if (i + 1 >= argv.length) die(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--frames': opts.frames = Number(need()); break;
        case '--trace': opts.trace = nativePath(need()); break;
        case '--seed': opts.seed = Number(need()); break;
        case '--fps': opts.fps = Number(need()); break;
        case '--inputs': opts.inputs = nativePath(need()); break;
        case '--summary': opts.summary = nativePath(need()); break;
        case '--auto-answer': opts.autoAnswer = need(); break;
        case '--clock-local': opts.clockLocal = need(); break;
        case '--loop-mode': opts.loopMode = need(); break;
        case '--fields': opts.fields = need(); break;
        case '--vars': opts.varsFilter = need(); break;
        case '--lists': opts.listsFilter = need(); break;
        case '--quiet': opts.quiet = true; break;
        default: die(`unknown option ${arg}`);
        }
    }
    if (!Number.isFinite(opts.frames) || opts.frames < 0 || Math.floor(opts.frames) !== opts.frames) {
        die('--frames must be a non-negative integer');
    }
    if (!Number.isFinite(opts.fps) || opts.fps <= 0) die('--fps must be positive');
    if (!Number.isFinite(opts.seed)) die('--seed must be a number');
    if (opts.loopMode !== 'frame' && opts.loopMode !== 'vm') {
        die('--loop-mode must be "frame" or "vm"');
    }
    if (opts.fields !== 'required' && opts.fields !== 'all') {
        die('--fields must be "required" or "all"');
    }
    if (!fs.existsSync(opts.project)) die(`project not found: ${opts.project}`);
    return opts;
}

function findVmRoot() {
    const candidates = [];
    try {
        candidates.push(require.resolve('scratch-vm'));
    } catch (err) {
        // NODE_PATH may be unset in the current process; try it explicitly.
    }
    if (process.env.NODE_PATH) {
        for (const dir of process.env.NODE_PATH.split(path.delimiter)) {
            if (!dir) continue;
            candidates.push(path.join(dir, 'scratch-vm'));
        }
    }
    // Development-device fallback used by the task's reference tooling.
    candidates.push(path.join(require('os').homedir(), '.capy', 'work', 'ref',
        'node_modules', 'scratch-vm'));
    for (const candidate of candidates) {
        let dir = candidate;
        try {
            if (fs.statSync(dir).isFile()) dir = path.dirname(dir);
        } catch (err) {
            continue;
        }
        for (;;) {
            const pkgPath = path.join(dir, 'package.json');
            if (fs.existsSync(pkgPath)) {
                try {
                    const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
                    if (pkg.name === 'scratch-vm') return dir;
                } catch (err) {
                    // Keep walking.
                }
            }
            const parent = path.dirname(dir);
            if (parent === dir) break;
            dir = parent;
        }
    }
    throw new Error('scratch-vm not found; set NODE_PATH to a directory containing scratch-vm');
}

function loadVm(root) {
    const sourceEntry = path.join(root, 'src', 'index.js');
    if (!fs.existsSync(sourceEntry)) {
        throw new Error(`scratch-vm source entry not found at ${sourceEntry}`);
    }
    const VM = require(sourceEntry);
    const Timer = require(path.join(root, 'src', 'util', 'timer.js'));
    const RenderedTarget = require(path.join(root, 'src', 'sprites', 'rendered-target.js'));
    return {VM, Timer, RenderedTarget};
}

function normalizeNumber(value) {
    if (typeof value === 'number') {
        if (!Number.isFinite(value)) return null;
        if (Object.is(value, -0)) return 0;
        return value;
    }
    return value;
}

function normalizeValue(value) {
    if (typeof value === 'number') return normalizeNumber(value);
    if (value === undefined) return null;
    return value;
}

function readProjectJson(buffer) {
    try {
        const JSZip = require('jszip');
        return JSZip.loadAsync(buffer).then(zip => {
            const file = zip.file('project.json');
            if (!file) return null;
            return file.async('string').then(text => JSON.parse(text));
        });
    } catch (err) {
        return Promise.resolve(null);
    }
}

module.exports = {
    DEFAULT_FPS,
    nativePath,
    die,
    usage,
    parseArgs,
    findVmRoot,
    loadVm,
    normalizeNumber,
    normalizeValue,
    readProjectJson
};
