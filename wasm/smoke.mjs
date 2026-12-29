#!/usr/bin/env node
// Parity check: run a decompiled project on the wasm engine and on the native
// engine for the same number of frames, then compare the frame snapshots
// byte for byte.
//
//   node wasm/smoke.mjs [--project DIR | --fixture FILE] [--frames N]
//                        [--wasm PATH] [--no-native]
//
// Without --project or --fixture it uses examples/native_counter.lua, a
// self-contained native-Lua project, staged into a temporary directory.
// --fixture stages any Lua project file the same way; --wasm loads a specific
// engine module instead of the committed wasm/s2l_engine.wasm.  The native driver
// (wasm/native_trace.c) links the same c/src engine the host ships and prints
// the identical s2l_host_snapshot JSON per frame.
//
// Exit codes: 0 parity holds, 1 a frame differs, 2 setup error.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { loadEngine } from './s2l_wasm.mjs';
import { readProjectDir } from './node.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const EXE = process.platform === 'win32' ? '.exe' : '';
const BUILD_DIR = path.join(REPO, 'build', 'wasm');

function parseArgs(argv) {
  const opts = { project: null, fixture: null, wasm: null, frames: 60, native: true };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--project' && i + 1 < argv.length) opts.project = argv[++i];
    else if (arg === '--fixture' && i + 1 < argv.length) opts.fixture = argv[++i];
    else if (arg === '--wasm' && i + 1 < argv.length) opts.wasm = argv[++i];
    else if (arg === '--frames' && i + 1 < argv.length) opts.frames = Number(argv[++i]);
    else if (arg === '--no-native') opts.native = false;
    else if (arg === '-h' || arg === '--help') {
      console.log('usage: node wasm/smoke.mjs [--project DIR | --fixture FILE] [--frames N] [--wasm PATH] [--no-native]');
      process.exit(0);
    } else {
      console.error(`unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  if (opts.project && opts.fixture) {
    console.error('--project and --fixture are mutually exclusive');
    process.exit(2);
  }
  return opts;
}

function stageLuaProject(file) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 's2l-wasm-project-'));
  fs.copyFileSync(file, path.join(dir, 'project.lua'));
  fs.cpSync(path.join(REPO, 'stdlib'), path.join(dir, 'stdlib'), { recursive: true });
  return dir;
}

function buildNativeDriver() {
  fs.mkdirSync(BUILD_DIR, { recursive: true });
  const out = path.join(BUILD_DIR, `native_trace${EXE}`);
  const sources = fs.readdirSync(path.join(REPO, 'c', 'src'))
    .filter((name) => name.endsWith('.c') && name !== 'main.c' && name !== 'sb3.c')
    .sort()
    .map((name) => path.join('c', 'src', name));
  const args = [
    '-std=c11', '-O2', '-D_GNU_SOURCE', '-I', 'c/src',
    ...sources, path.join('wasm', 'native_trace.c'), '-o', out, '-lm'
  ];
  const cc = process.env.CC || 'cc';
  const result = spawnSync(cc, args, { cwd: REPO, stdio: 'pipe', encoding: 'utf8' });
  if (result.error || result.status !== 0) {
    const detail = result.error ? result.error.message : (result.stderr || result.stdout || '').trim();
    throw new Error(`cannot build the native driver with ${cc}: ${detail.split('\n').slice(-4).join('\n')}`);
  }
  return out;
}

async function wasmTrace(projectDir, frames, outPath, wasmPath) {
  const engine = wasmPath
    ? await loadEngine({ wasmBytes: fs.readFileSync(wasmPath) })
    : await loadEngine();
  const files = await readProjectDir(projectDir);
  const project = await engine.openProject(files, { traceLists: true });
  const lines = [];
  try {
    for (let i = 0; i < frames; i++) {
      const { json } = await project.stepRaw();
      lines.push(json);
    }
  } finally {
    project.close();
  }
  fs.writeFileSync(outPath, lines.join('\n') + '\n');
  return lines;
}

function nativeTrace(driver, projectDir, frames, outPath) {
  const args = [projectDir, String(frames), outPath,
    '30', '0', '1', '1', '1', '1', '300', '0', '480', '360', '0', '0'];
  const result = spawnSync(driver, args, { encoding: 'utf8' });
  if (result.status !== 0) {
    throw new Error(`native driver failed (exit ${result.status}): ${(result.stderr || '').trim()}`);
  }
  return fs.readFileSync(outPath, 'utf8').trim().split('\n');
}

function firstDifference(a, b) {
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) {
    if (a[i] === b[i]) continue;
    let at = 0;
    while (at < Math.min(a[i].length, b[i].length) && a[i][at] === b[i][at]) at++;
    return `frame ${i} differs at byte ${at}\n  native: ${a[i].slice(Math.max(0, at - 80), at + 120)}\n  wasm  : ${b[i].slice(Math.max(0, at - 80), at + 120)}`;
  }
  if (a.length !== b.length) {
    return `frame counts differ: native ${a.length}, wasm ${b.length}`;
  }
  return null;
}

const opts = parseArgs(process.argv.slice(2));
const wasmPath = opts.wasm ? path.resolve(opts.wasm) : null;
let stagedDir = null;
let workDir = null;

let status = 0;
try {
  if (!opts.project) {
    const fixture = opts.fixture ? path.resolve(opts.fixture) : path.join(REPO, 'examples', 'native_counter.lua');
    stagedDir = stageLuaProject(fixture);
  }
  const projectDir = opts.project ? path.resolve(opts.project) : stagedDir;
  workDir = fs.mkdtempSync(path.join(os.tmpdir(), 's2l-wasm-parity-'));
  const wasmLines = await wasmTrace(projectDir, opts.frames, path.join(workDir, 'wasm.jsonl'), wasmPath);
  console.log(`wasm: ${wasmLines.length} frames from ${projectDir}${wasmPath ? ` (${path.relative(REPO, wasmPath)})` : ''}`);
  if (opts.native) {
    const driver = buildNativeDriver();
    const nativeLines = nativeTrace(driver, projectDir, opts.frames, path.join(workDir, 'native.jsonl'));
    console.log(`native: ${nativeLines.length} frames`);
    const diff = firstDifference(nativeLines, wasmLines);
    if (diff) {
      console.error(`parity FAILED\n${diff}`);
      status = 1;
    } else {
      console.log(`parity OK: ${wasmLines.length} frames byte-identical`);
    }
  }
} catch (error) {
  console.error(`smoke: ${error.message}`);
  status = 2;
} finally {
  if (workDir) fs.rmSync(workDir, { recursive: true, force: true });
  if (stagedDir) fs.rmSync(stagedDir, { recursive: true, force: true });
}
process.exit(status);
