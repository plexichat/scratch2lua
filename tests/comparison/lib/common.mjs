// Shared constants and process helpers for the comparison suite.

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const HERE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const REPO = path.resolve(HERE, '..', '..');
export const HOME = process.env.HOME || process.env.USERPROFILE || os.homedir();
export const EXE = process.platform === 'win32' ? '.exe' : '';

export const PROJECTS = ['blank', 'game2048', 'physics', 'mast3d'];
export const PERF_PROJECTS = ['game2048', 'mast3d'];
export const THRESHOLDS = {
    blank: { maeMax: 1.0, tolShareMax: 0.02, minUnique: 12, minCoverage: 0.02 },
    game2048: { maeMax: 0.5, tolShareMax: 0.005, minUnique: 2, minCoverage: 0.004 },
    physics: { maeMax: 3.0, tolShareMax: 0.05, minUnique: 12, minCoverage: 0.01 },
    mast3d: { maeMax: 1.0, tolShareMax: 0.02, minUnique: 12, minCoverage: 0.02 }
};
export const CELL = 20;
export const CELL_SHARE_MAX = 0.75;
export const TOL = 32;
export const CAPTURE_FRAMES = 60;
export const CAPTURE_FPS = 30;
export const CAPTURE_SEED = 0;
export const EXPECTED_PATH = path.join(HERE, 'expected.json');
export const CORPUS_DIR = path.join(HERE, 'fuzz', 'corpus');

export const S2L = path.join(REPO, 'bin', `s2l${EXE}`);
export const HOST = path.join(REPO, 'build', 'host', `scratchhost${EXE}`);
export const VERIFY = path.join(REPO, 'build', 'host', `s2l-verify${EXE}`);
export const BENCH = path.join(REPO, 'build', 'bench', `bench${EXE}`);

export class SetupError extends Error {}

export function log(line) {
    process.stdout.write(line + '\n');
}

export function tail(text, max = 2000) {
    if (!text) return '';
    const trimmed = text.trim();
    return trimmed.length > max ? trimmed.slice(trimmed.length - max) : trimmed;
}

export function run(cmd, args, options = {}) {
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

export function runChecked(label, cmd, args, options = {}) {
    const res = run(cmd, args, options);
    if (res.status !== 0) {
        throw new SetupError(`${label} failed (exit ${res.status}): ${tail(res.stderr || res.stdout)}`);
    }
    return res;
}

export function requireFile(file, label) {
    if (!fs.existsSync(file)) throw new SetupError(`${label} not found: ${file}`);
}

export function requireDir(dir, label) {
    if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) {
        throw new SetupError(`${label} not found: ${dir}`);
    }
}

export function sha256File(file) {
    return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

export function shortHash(hash) {
    return hash ? hash.slice(0, 12) : '';
}

export function parseJsonOutput(text) {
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
