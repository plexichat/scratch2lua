#!/usr/bin/env node
/*
 * Static server for the scratch2lua browser host.
 *
 * Serves the repository root (so /web/, /wasm/ and /stdlib/ are reachable)
 * and any decompiled project directories passed with --project name=dir under
 * /projects/<name>/. For directories that have no manifest.json on disk, a
 * recursive file listing is synthesised at <dir>/manifest.json and
 * <dir>/?listing=1, so the player can load any project directory over HTTP.
 *
 *   node web/serve.mjs [--port 8123] [--root DIR] [--project NAME=DIR]...
 */

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..');

const args = process.argv.slice(2);
let port = 8123;
let root = repoRoot;
const projects = new Map();
const mounts = new Map();

for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--port' && i + 1 < args.length) {
        port = Number(args[++i]);
    } else if (arg === '--root' && i + 1 < args.length) {
        root = path.resolve(args[++i]);
    } else if (arg === '--project' && i + 1 < args.length) {
        const spec = args[++i];
        const eq = spec.indexOf('=');
        if (eq > 0) {
            projects.set(spec.slice(0, eq), path.resolve(spec.slice(eq + 1)));
        } else {
            projects.set(path.basename(spec), path.resolve(spec));
        }
    } else if (arg === '--mount' && i + 1 < args.length) {
        // --mount /prefix=DIR serves DIR at /prefix/.
        const spec = args[++i];
        const eq = spec.indexOf('=');
        if (eq > 0) {
            mounts.set(spec.slice(0, eq).replace(/^\/|\/$/g, ''), path.resolve(spec.slice(eq + 1)));
        }
    } else if (arg === '--help' || arg === '-h') {
        console.log('usage: node web/serve.mjs [--port 8123] [--root DIR] [--project NAME=DIR]... [--mount /prefix=DIR]...');
        process.exit(0);
    }
}

const MIME = {
    '.html': 'text/html; charset=utf-8',
    '.htm': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.svg': 'image/svg+xml',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.wav': 'audio/wav',
    '.mp3': 'audio/mpeg',
    '.wasm': 'application/wasm',
    '.lua': 'text/plain; charset=utf-8',
    '.txt': 'text/plain; charset=utf-8',
    '.md': 'text/plain; charset=utf-8',
    '.jsonl': 'text/plain; charset=utf-8',
};

function listFiles(dir, rel = '', out = []) {
    let entries;
    try {
        entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
        return out;
    }
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
        if (entry.name.startsWith('.')) continue;
        const childRel = rel ? `${rel}/${entry.name}` : entry.name;
        const childPath = path.join(dir, entry.name);
        if (entry.isDirectory()) {
            listFiles(childPath, childRel, out);
        } else if (entry.isFile()) {
            out.push(childRel);
        }
    }
    return out;
}

function resolveRequestPath(urlPath) {
    const decoded = decodeURIComponent(urlPath);
    const parts = decoded.split('/').filter((p) => p.length > 0);
    if (parts.length > 0 && mounts.has(parts[0])) {
        const dir = mounts.get(parts[0]);
        const rel = parts.slice(1).join('/');
        const target = path.resolve(dir, rel);
        if (target !== dir && !target.startsWith(dir + path.sep)) return null;
        return { target, baseDir: dir };
    }
    if (parts.length > 0 && parts[0] === 'projects' && parts.length >= 2) {
        const dir = projects.get(parts[1]);
        if (!dir) return null;
        const rel = parts.slice(2).join('/');
        const target = path.resolve(dir, rel);
        if (target !== dir && !target.startsWith(dir + path.sep)) return null;
        return { target, baseDir: dir };
    }
    const target = path.resolve(root, parts.join('/'));
    if (target !== root && !target.startsWith(root + path.sep)) return null;
    if (parts.length > 0 && parts[0] === 'projects' && projects.has(parts[1])) return null;
    return { target, baseDir: root };
}

function sendJson(res, value) {
    const body = JSON.stringify(value);
    res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': Buffer.byteLength(body),
        'Cache-Control': 'no-store',
    });
    res.end(body);
}

const server = http.createServer((req, res) => {
    try {
        const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
        if (url.pathname === '/') {
            res.writeHead(302, { Location: '/web/index.html' });
            res.end();
            return;
        }
        const resolved = resolveRequestPath(url.pathname);
        if (!resolved) {
            res.writeHead(403, { 'Content-Type': 'text/plain' });
            res.end('forbidden');
            return;
        }
        const { target, baseDir } = resolved;

        if (url.searchParams.get('listing') === '1') {
            let dir = target;
            let st = null;
            try { st = fs.statSync(dir); } catch { /* missing */ }
            if (!st) {
                dir = path.dirname(dir);
            }
            if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) {
                res.writeHead(404, { 'Content-Type': 'text/plain' });
                res.end('not found');
                return;
            }
            sendJson(res, { files: listFiles(dir) });
            return;
        }

        let st = null;
        try { st = fs.statSync(target); } catch { /* missing */ }

        if (path.basename(target) === 'manifest.json' && (!st || !st.isFile())) {
            // Synthesise a manifest for directories served without one.
            const dir = path.dirname(target);
            if (fs.existsSync(dir) && fs.statSync(dir).isDirectory()) {
                sendJson(res, { files: listFiles(dir) });
                return;
            }
        }

        if (!st) {
            res.writeHead(404, { 'Content-Type': 'text/plain' });
            res.end('not found');
            return;
        }
        if (st.isDirectory()) {
            const index = path.join(target, 'index.html');
            if (fs.existsSync(index)) {
                serveFile(index, res);
                return;
            }
            sendJson(res, { files: listFiles(target) });
            return;
        }
        serveFile(target, res);
    } catch (err) {
        res.writeHead(500, { 'Content-Type': 'text/plain' });
        res.end(String(err && err.stack || err));
    }
});

function serveFile(file, res) {
    const ext = path.extname(file).toLowerCase();
    const type = MIME[ext] || 'application/octet-stream';
    const st = fs.statSync(file);
    res.writeHead(200, {
        'Content-Type': type,
        'Content-Length': st.size,
        'Cache-Control': 'no-store',
    });
    fs.createReadStream(file).pipe(res);
}

server.listen(port, '127.0.0.1', () => {
    console.log(`scratch2lua player: http://127.0.0.1:${port}/web/index.html`);
    for (const [name, dir] of projects) {
        console.log(`  project "${name}" -> /projects/${name}/  (${dir})`);
    }
});
