#!/usr/bin/env node
// Provision the pinned real Scratch projects used by the real-project gates.
//
//   node tests/fetch_projects.mjs --out build/provisioned
//   node tests/fetch_projects.mjs --out build/provisioned --verify-only
//   node tests/fetch_projects.mjs --out build/provisioned --set core --module-dir build/sbdl
//   node tests/fetch_projects.mjs --out build/provisioned --only raycaster,game2048 --force
//
// Options:
//   --out DIR        output root; writes DIR/core/<name>.sb3 and DIR/breadth/<name>.sb3
//                    (default build/provisioned)
//   --manifest FILE  project manifest (default tests/projects_manifest.json)
//   --set core|breadth|all  project set to provision (default all)
//   --only a,b       restrict to these project names
//   --module-dir DIR directory whose node_modules contains @turbowarp/sbdl
//                    (default: resolve from the repository root)
//   --verify-only    only check the files already under --out; never downloads
//   --force          re-fetch or re-copy every selected project
//
// Scratch sources are downloaded with @turbowarp/sbdl and every archive is
// checked against the SHA-256 pinned in the manifest. A project whose
// shaCheck is "warn" reports upstream drift without failing; strict projects,
// missing Scratch IDs, missing local sources and missing module dependencies
// are hard errors. Exit codes: 0 all selected projects are present and
// verified, 1 any project failed, 2 usage error.

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const DEFAULT_MANIFEST = path.join(HERE, 'projects_manifest.json');
const DEFAULT_OUT = path.join(ROOT, 'build', 'provisioned');
const SET_NAMES = ['core', 'breadth'];

function usage() {
    return [
        'Usage: node tests/fetch_projects.mjs [options]',
        '',
        '  --out DIR         output root (default build/provisioned)',
        '  --manifest FILE   manifest (default tests/projects_manifest.json)',
        '  --set NAME        core, breadth or all (default all)',
        '  --only a,b        restrict to these project names',
        '  --module-dir DIR  node_modules parent with @turbowarp/sbdl',
        '  --verify-only     verify existing output only; never downloads',
        '  --force           re-fetch or re-copy every selected project',
        '  --help            show this help'
    ].join('\n');
}

function usageError(message) {
    process.stderr.write(`fetch_projects: ${message}\n\n${usage()}\n`);
    process.exit(2);
}

function parseArgs(argv) {
    const opts = {
        out: DEFAULT_OUT,
        manifest: DEFAULT_MANIFEST,
        set: 'all',
        only: null,
        moduleDir: null,
        verifyOnly: false,
        force: false
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const next = () => {
            if (i + 1 >= argv.length) usageError(`${arg} needs a value`);
            return argv[++i];
        };
        switch (arg) {
        case '--out': opts.out = path.resolve(next()); break;
        case '--manifest': opts.manifest = path.resolve(next()); break;
        case '--set': opts.set = next(); break;
        case '--only':
            opts.only = next().split(',').map(name => name.trim()).filter(Boolean);
            if (opts.only.length === 0) usageError('--only needs at least one project name');
            break;
        case '--module-dir': opts.moduleDir = path.resolve(next()); break;
        case '--verify-only': opts.verifyOnly = true; break;
        case '--force': opts.force = true; break;
        case '--help': case '-h':
            console.log(usage());
            process.exit(0);
            break;
        default:
            usageError(`unknown option ${arg}`);
        }
    }
    if (opts.set !== 'all' && !SET_NAMES.includes(opts.set)) {
        usageError(`--set must be core, breadth or all (got ${opts.set})`);
    }
    if (opts.verifyOnly && opts.force) {
        usageError('--force and --verify-only are mutually exclusive');
    }
    return opts;
}

function loadManifest(file) {
    let data;
    try {
        data = JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch (error) {
        usageError(`cannot read manifest ${file}: ${error.message}`);
    }
    if (data.schema !== 1) usageError(`unsupported manifest schema ${data.schema}`);
    if (!data.sets || typeof data.sets !== 'object') usageError('manifest has no sets table');
    const sets = {};
    for (const setName of SET_NAMES) {
        const list = data.sets[setName];
        if (!Array.isArray(list) || list.length === 0) {
            usageError(`manifest set ${setName} is missing or empty`);
        }
        sets[setName] = list;
    }
    const entries = Array.isArray(data.projects) ? data.projects : [];
    const projects = new Map();
    for (const entry of entries) {
        if (!entry || typeof entry.name !== 'string' || !/^[a-z0-9][a-z0-9-]*$/.test(entry.name)) {
            usageError(`invalid project name in manifest: ${JSON.stringify(entry && entry.name)}`);
        }
        if (projects.has(entry.name)) usageError(`duplicate project ${entry.name} in manifest`);
        if (!SET_NAMES.includes(entry.set)) usageError(`${entry.name}: invalid set ${entry.set}`);
        if (entry.source !== 'scratch' && entry.source !== 'local') {
            usageError(`${entry.name}: source must be scratch or local`);
        }
        if (typeof entry.sha256 !== 'string' || !/^[0-9a-fA-F]{64}$/.test(entry.sha256)) {
            usageError(`${entry.name}: sha256 must be 64 hex digits`);
        }
        entry.sha256 = entry.sha256.toLowerCase();
        entry.shaCheck = entry.shaCheck || 'strict';
        if (entry.shaCheck !== 'strict' && entry.shaCheck !== 'warn') {
            usageError(`${entry.name}: shaCheck must be strict or warn`);
        }
        entry.problem = null;
        if (entry.source === 'scratch') {
            if (!(Number.isInteger(entry.id) && entry.id > 0)) {
                entry.problem = 'manifest has no Scratch project ID';
            }
        } else if (typeof entry.path !== 'string' || entry.path.length === 0) {
            entry.problem = 'manifest local source has no path';
        }
        projects.set(entry.name, entry);
    }
    for (const setName of SET_NAMES) {
        const seen = new Set();
        for (const name of sets[setName]) {
            const entry = projects.get(name);
            if (!entry) usageError(`set ${setName} names ${name}, which has no project entry`);
            if (entry.set !== setName) usageError(`${name}: set ${setName} disagrees with project set ${entry.set}`);
            if (seen.has(name)) usageError(`set ${setName} lists ${name} twice`);
            seen.add(name);
        }
        for (const entry of projects.values()) {
            if (entry.set === setName && !seen.has(entry.name)) {
                usageError(`${entry.name}: project is not listed in set ${setName}`);
            }
        }
    }
    return { sets, entries, projects };
}

function selectEntries(manifest, opts) {
    if (opts.only) {
        for (const name of opts.only) {
            if (!manifest.projects.has(name)) usageError(`unknown project ${name}`);
        }
        const wanted = new Set(opts.only);
        return manifest.entries.filter(entry => wanted.has(entry.name));
    }
    const names = [];
    for (const setName of SET_NAMES) {
        if (opts.set === 'all' || opts.set === setName) names.push(...manifest.sets[setName]);
    }
    return names.map(name => manifest.projects.get(name));
}

function sha256Buffer(data) {
    return crypto.createHash('sha256').update(data).digest('hex');
}

function looksLikeSb3(data) {
    if (data.length < 64 || data[0] !== 0x50 || data[1] !== 0x4b || data[2] !== 0x03 || data[3] !== 0x04) {
        return false;
    }
    return data.includes('project.json');
}

function writeFileAtomic(file, data) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const tmp = `${file}.tmp-${process.pid}`;
    fs.writeFileSync(tmp, data);
    try {
        fs.rmSync(file, { force: true });
    } catch {
        // a missing destination is the common case
    }
    fs.renameSync(tmp, file);
}

let cachedSbdl = null;

function loadSbdl(moduleDir) {
    if (cachedSbdl) return cachedSbdl;
    const base = moduleDir || ROOT;
    const req = createRequire(path.join(base, 'noop.js'));
    let loaded;
    try {
        loaded = req('@turbowarp/sbdl');
    } catch (error) {
        throw new Error(`cannot load @turbowarp/sbdl from ${base}: ${error.message}; ` +
            'install it with "npm install --no-save --no-package-lock --prefix build/sbdl @turbowarp/sbdl@7.0.0" ' +
            'and pass --module-dir build/sbdl');
    }
    if (typeof loaded.downloadProjectFromID !== 'function') {
        throw new Error('@turbowarp/sbdl does not export downloadProjectFromID');
    }
    cachedSbdl = loaded;
    return loaded;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function downloadScratch(entry, moduleDir) {
    const sbdl = loadSbdl(moduleDir);
    let lastError = null;
    for (let attempt = 1; attempt <= 2; attempt++) {
        try {
            const project = await sbdl.downloadProjectFromID(String(entry.id), {});
            const data = Buffer.from(project.arrayBuffer);
            if (!looksLikeSb3(data)) throw new Error('download is not a valid sb3 archive');
            return data;
        } catch (error) {
            lastError = error;
            if (attempt < 2) await sleep(1000);
        }
    }
    throw lastError;
}

async function provisionProject(entry, opts) {
    const target = path.join(opts.out, entry.set, `${entry.name}.sb3`);
    const label = `${entry.set}/${entry.name}.sb3`;
    const expected = entry.sha256;
    const warnOnly = entry.shaCheck === 'warn';
    const result = {
        name: entry.name,
        set: entry.set,
        source: entry.source,
        label,
        expected,
        status: 'failed',
        detail: '',
        sha256: null,
        error: null
    };
    if (entry.problem) {
        result.error = entry.problem;
        return result;
    }

    if (entry.source === 'local') {
        const sourcePath = path.resolve(ROOT, entry.path);
        if (!fs.existsSync(sourcePath)) {
            result.error = `local source is missing: ${entry.path}`;
            return result;
        }
    }

    if (!opts.force && fs.existsSync(target)) {
        const existing = fs.readFileSync(target);
        const actual = sha256Buffer(existing);
        result.sha256 = actual;
        if (actual === expected) {
            result.status = 'ok';
            result.detail = 'present';
            return result;
        }
        if (warnOnly && looksLikeSb3(existing)) {
            result.status = 'drift';
            result.detail = 'present';
            return result;
        }
        if (opts.verifyOnly) {
            result.error = `sha256 mismatch: expected ${expected}, got ${actual}`;
            return result;
        }
    } else if (opts.verifyOnly) {
        result.error = `missing ${path.relative(ROOT, target).replace(/\\/g, '/')}`;
        return result;
    }

    let data;
    try {
        if (entry.source === 'scratch') {
            data = await downloadScratch(entry, opts.moduleDir);
        } else {
            data = fs.readFileSync(path.resolve(ROOT, entry.path));
        }
    } catch (error) {
        result.error = `fetch failed: ${error.message || error}`;
        return result;
    }
    const actual = sha256Buffer(data);
    result.sha256 = actual;
    if (actual !== expected && !warnOnly) {
        result.error = `sha256 mismatch: expected ${expected}, got ${actual}`;
        return result;
    }
    try {
        writeFileAtomic(target, data);
    } catch (error) {
        result.error = `cannot write ${target}: ${error.message}`;
        return result;
    }
    result.detail = 'fetched';
    result.status = actual === expected ? 'ok' : 'drift';
    return result;
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    const manifest = loadManifest(opts.manifest);
    const selected = selectEntries(manifest, opts);
    const started = Date.now();
    const results = [];
    for (const entry of selected) {
        results.push(await provisionProject(entry, opts));
    }
    let ok = 0;
    let drifted = 0;
    let failed = 0;
    for (const result of results) {
        if (result.status === 'failed') {
            failed++;
            console.error(`FAIL  ${result.label}: ${result.error}`);
        } else if (result.status === 'drift') {
            drifted++;
            console.log(`WARN  ${result.label}: sha256 drift (${result.detail}); expected ${result.expected}, got ${result.sha256} (kept)`);
        } else {
            ok++;
            console.log(`OK    ${result.label} (${result.detail}, sha256 ${result.sha256.slice(0, 12)})`);
        }
    }
    const seconds = ((Date.now() - started) / 1000).toFixed(1);
    console.log(`fetch_projects: ${ok} verified, ${drifted} drifted, ${failed} failed in ${seconds}s (out: ${path.relative(ROOT, opts.out).replace(/\\/g, '/') || '.'})`);
    if (failed > 0) {
        console.error(`fetch_projects: ${failed} required project(s) failed: ` +
            results.filter(result => result.status === 'failed').map(result => result.name).join(', '));
        process.exit(1);
    }
    process.exit(0);
}

main().catch((error) => {
    console.error(`fetch_projects: ${error && error.stack ? error.stack : error}`);
    process.exit(1);
});
