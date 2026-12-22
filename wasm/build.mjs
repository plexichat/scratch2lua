#!/usr/bin/env node
// Build wasm/s2l_engine.wasm from c/src with zig cc (wasm32-wasi).
//
//   node wasm/build.mjs [--opt 2] [--out wasm/s2l_engine.wasm]
//
// The engine is compiled unchanged except for the wasm fiber backend in
// c/src/state.c (JSPI stack switching) and the setjmp/longjmp runtime hooks
// in wasm/setjmp_rt.c.  The native build does not use any of this.

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const SRC_DIR = path.join(REPO, 'c', 'src');

function parseArgs(argv) {
  const opts = { opt: '2', out: path.join(HERE, 's2l_engine.wasm'), zig: process.env.ZIG || 'zig' };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--opt' && i + 1 < argv.length) opts.opt = argv[++i];
    else if (arg === '--out' && i + 1 < argv.length) opts.out = path.resolve(argv[++i]);
    else if (arg === '--zig' && i + 1 < argv.length) opts.zig = argv[++i];
    else if (arg === '-h' || arg === '--help') {
      console.log('usage: node wasm/build.mjs [--opt 0..3] [--out FILE] [--zig PATH]');
      process.exit(0);
    } else {
      console.error(`unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  return opts;
}

const opts = parseArgs(process.argv.slice(2));
const sources = fs.readdirSync(SRC_DIR)
  .filter((name) => name.endsWith('.c') && name !== 'main.c' && name !== 'sb3.c')
  .sort()
  .map((name) => path.join(SRC_DIR, name));
sources.push(path.join(HERE, 'wasm_api.c'), path.join(HERE, 'setjmp_rt.c'));

const exports = [
  's2lw_open', 's2lw_close', 's2lw_step', 's2lw_error', 's2lw_snapshot', 's2lw_input',
  'malloc', 'free', 's2lw_memory_kb'
];

const args = [
  'cc',
  '-target', 'wasm32-wasi',
  '-mcpu=baseline+exception_handling',
  `-O${opts.opt}`,
  '-fwasm-exceptions',
  '-D__wasm_exception_handling__=1',
  '-mllvm', '-wasm-enable-sjlj',
  '-I', SRC_DIR,
  '-Wl,--no-entry',
  ...exports.map((name) => `-Wl,--export=${name}`),
  ...sources,
  '-o', opts.out
];

const result = spawnSync(opts.zig, args, { stdio: 'inherit', cwd: REPO });
if (result.error) {
  console.error(`wasm/build.mjs: cannot run ${opts.zig}: ${result.error.message}`);
  process.exit(1);
}
if (result.status !== 0) {
  process.exit(result.status ?? 1);
}
const size = fs.statSync(opts.out).size;
console.log(`built ${path.relative(REPO, opts.out)} (${size} bytes)`);
