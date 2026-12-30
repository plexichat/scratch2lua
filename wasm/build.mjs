#!/usr/bin/env node
// Build wasm/s2l_engine.wasm with zig cc (wasm32-wasi).
//
//   node wasm/build.mjs [--opt 2] [--out wasm/s2l_engine.wasm] [--backend slc|lua54]
//
// The engine is compiled unchanged except for the wasm fiber backend in
// c/src/state.c (JSPI stack switching) and the setjmp/longjmp runtime hooks
// in wasm/setjmp_rt.c.  The native build does not use any of this.
//
// The default backend is lua54: the vendored stock Lua 5.4 backend
// (c/vendor/lua54 + c/lua54).  --backend slc builds the custom C interpreter
// instead; the exported s2lw_* surface and the host_engine.h contract are
// identical.  LuaJIT has no wasm32 target and is rejected.

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const SRC_DIR = path.join(REPO, 'c', 'src');
const LUA54_VENDOR_DIR = path.join(REPO, 'c', 'vendor', 'lua54');
const LUA54_BACKEND_DIR = path.join(REPO, 'c', 'lua54');

function parseArgs(argv) {
  const opts = {
    opt: '2',
    out: path.join(HERE, 's2l_engine.wasm'),
    zig: process.env.ZIG || 'zig',
    backend: 'lua54'
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--opt' && i + 1 < argv.length) opts.opt = argv[++i];
    else if (arg === '--out' && i + 1 < argv.length) opts.out = path.resolve(argv[++i]);
    else if (arg === '--zig' && i + 1 < argv.length) opts.zig = argv[++i];
    else if (arg === '--backend' && i + 1 < argv.length) opts.backend = argv[++i];
    else if (arg === '-h' || arg === '--help') {
      console.log('usage: node wasm/build.mjs [--opt 0..3] [--out FILE] [--zig PATH] [--backend slc|lua54]');
      process.exit(0);
    } else {
      console.error(`unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  if (opts.backend === 'luajit') {
    console.error('backend luajit has no wasm32 target; use slc or lua54');
    process.exit(2);
  }
  if (opts.backend !== 'slc' && opts.backend !== 'lua54') {
    console.error(`unknown backend: ${opts.backend} (expected slc or lua54)`);
    process.exit(2);
  }
  return opts;
}

const opts = parseArgs(process.argv.slice(2));
fs.mkdirSync(path.dirname(opts.out), { recursive: true });
let sources;
let includeDirs;
if (opts.backend === 'lua54') {
  sources = fs.readdirSync(LUA54_VENDOR_DIR)
    .filter((name) => name.endsWith('.c'))
    .sort()
    .map((name) => path.join(LUA54_VENDOR_DIR, name));
  sources.push(...fs.readdirSync(LUA54_BACKEND_DIR)
    .filter((name) => name.endsWith('.c'))
    .sort()
    .map((name) => path.join(LUA54_BACKEND_DIR, name)));
  includeDirs = [LUA54_VENDOR_DIR, LUA54_BACKEND_DIR, SRC_DIR];
} else {
  sources = fs.readdirSync(SRC_DIR)
    .filter((name) => name.endsWith('.c') && name !== 'main.c' && name !== 'sb3.c')
    .sort()
    .map((name) => path.join(SRC_DIR, name));
  includeDirs = [SRC_DIR];
}
sources.push(path.join(HERE, 'wasm_api.c'), path.join(HERE, 'setjmp_rt.c'), path.join(HERE, 'setjmp_tag.c'));
if (opts.backend === 'lua54') {
  sources.push(path.join(HERE, 'lua54_stubs.c'));
}

const exports = [
  's2lw_open', 's2lw_close', 's2lw_step', 's2lw_error', 's2lw_snapshot', 's2lw_input',
  'malloc', 'free', 's2lw_memory_kb'
];
if (opts.backend === 'lua54') {
  exports.push('s2lw_set_lean_snapshot');
}

const args = [
  'cc',
  '-target', 'wasm32-wasi',
  '-mcpu=baseline+exception_handling',
  `-O${opts.opt}`,
  '-fwasm-exceptions',
  '-D__wasm_exception_handling__=1',
  '-mllvm', '-wasm-enable-sjlj',
  // Computed-goto dispatch lowers poorly to wasm; the switch dispatch
  // (br_table) is ~13% faster in V8.
  '-DLUA_USE_JUMPTABLE=0',
  ...(opts.backend === 'lua54' ? [
    '-D_WASI_EMULATED_SIGNAL', '-lwasi-emulated-signal',
    '-D_WASI_EMULATED_PROCESS_CLOCKS', '-lwasi-emulated-process-clocks',
    '-DLUA_TMPNAMBUFSIZE=32', '-Dlua_tmpnam(b,e)={ (void)(b); e = 1; }'
  ] : []),
  ...includeDirs.flatMap((dir) => ['-I', dir]),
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
