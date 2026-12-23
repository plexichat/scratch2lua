// scratch2lua WebAssembly runtime.
//
// Loads the C Lua engine compiled to wasm32-wasi, feeds it a decompiled
// project's files through an in-memory WASI filesystem, and steps frames.
// Coroutines are stackful in the engine; on wasm each coroutine runs on its
// own WebAssembly stack switched through JSPI (WebAssembly.Suspending /
// WebAssembly.promising).  Node 24 needs --experimental-wasm-jspi; browsers
// with JSPI enabled expose the same API by default.

import { WasiVfs, WasiExit } from './wasi.mjs';

const DEFAULT_WASM_URL = new URL('./s2l_engine.wasm', import.meta.url);

function requireJspi() {
  if (typeof WebAssembly.Suspending !== 'function' || typeof WebAssembly.promising !== 'function') {
    throw new Error(
      'scratch2lua wasm runtime requires WebAssembly JSPI (WebAssembly.Suspending/promising). ' +
      'In Node 24 run with --experimental-wasm-jspi (or --experimental-wasm-stack-switching); ' +
      'in a browser use one with JSPI enabled.'
    );
  }
}

async function loadWasmBytes(options) {
  if (options.wasmBytes) {
    return options.wasmBytes instanceof Uint8Array
      ? options.wasmBytes
      : new Uint8Array(options.wasmBytes);
  }
  const url = options.wasmUrl ? new URL(options.wasmUrl, import.meta.url) : DEFAULT_WASM_URL;
  if (url.protocol === 'file:') {
    const fs = await import('node:fs/promises');
    const { fileURLToPath } = await import('node:url');
    return new Uint8Array(await fs.readFile(fileURLToPath(url)));
  }
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`cannot fetch ${url}: ${response.status} ${response.statusText}`);
  }
  return new Uint8Array(await response.arrayBuffer());
}

class FiberScheduler {
  constructor() {
    this.fibers = new Map();
    this.promisingCoEntry = null;
    this.onError = null;
  }

  beginMain(ptr) {
    this.fibers.set(ptr, { resolver: null, started: true, promise: null });
  }

  drop(ptr) {
    this.fibers.delete(ptr);
  }

  switch(from, to) {
    return new Promise((resolve) => {
      let fiber = this.fibers.get(from);
      if (!fiber) {
        fiber = { resolver: null, started: true, promise: null };
        this.fibers.set(from, fiber);
      }
      fiber.resolver = resolve;
      if (globalThis.process?.env?.S2L_WASM_DEBUG) console.error(`[sched] switch ${from} -> ${to}`);
      queueMicrotask(() => this.resume(to));
    });
  }

  finish(from, to) {
    return new Promise((resolve) => {
      let fiber = this.fibers.get(from);
      if (!fiber) {
        fiber = { resolver: null, started: true, promise: null };
        this.fibers.set(from, fiber);
      }
      fiber.resolver = resolve;
      queueMicrotask(() => {
        this.resume(to);
        // Let the dead coroutine's wasm stack unwind and complete so V8 can
        // reclaim its stack memory.
        queueMicrotask(() => {
          const done = fiber.resolver;
          if (done) {
            fiber.resolver = null;
            done(undefined);
          }
        });
      });
    });
  }

  resume(ptr) {
    let fiber = this.fibers.get(ptr);
    if (!fiber) {
      fiber = { resolver: null, started: false, promise: null };
      this.fibers.set(ptr, fiber);
    }
    if (fiber.resolver) {
      const resolve = fiber.resolver;
      fiber.resolver = null;
      if (globalThis.process?.env?.S2L_WASM_DEBUG) console.error(`[sched] resume ${ptr}`);
      resolve(undefined);
    } else if (!fiber.started) {
      fiber.started = true;
      if (globalThis.process?.env?.S2L_WASM_DEBUG) console.error(`[sched] start ${ptr}`);
      const promise = this.promisingCoEntry(ptr);
      fiber.promise = promise;
      promise.then(
        () => {
          if (globalThis.process?.env?.S2L_WASM_DEBUG) console.error(`[sched] done ${ptr}`);
          this.fibers.delete(ptr);
        },
        (error) => {
          this.fibers.delete(ptr);
          if (this.onError) this.onError(error);
        }
      );
    }
  }
}

const UTF8 = new TextDecoder();

function readCString(mem, ptr) {
  if (!ptr) return '';
  mem.sync();
  let end = ptr;
  while (end < mem.u8.length && mem.u8[end] !== 0) end++;
  return UTF8.decode(mem.u8.subarray(ptr, end));
}

export class WasmProject {
  constructor(parts) {
    Object.assign(this, parts);
    this.closed = false;
    this.liveThreads = 0;
  }

  writeCString(text) {
    const bytes = new TextEncoder().encode(text);
    const ptr = this.exports.malloc(bytes.length + 1);
    if (!ptr) throw new Error('wasm out of memory');
    this.vfs.mem.writeBytes(ptr, bytes);
    this.vfs.mem.writeU8(ptr + bytes.length, 0);
    return ptr;
  }

  async callPromising(fn, args) {
    let rejectOp;
    const guard = new Promise((_, reject) => { rejectOp = reject; });
    this.scheduler.onError = (error) => rejectOp(error);
    try {
      return await Promise.race([fn(...args), guard]);
    } finally {
      this.scheduler.onError = null;
    }
  }

  setInput(input) {
    if (this.closed) throw new Error('project is closed');
    if (!input) {
      this.exports.s2lw_input(this.engine, 0, 0, 0, 0, 0, 0, 0);
      return;
    }
    const keysText = input.keysDown != null ? String(input.keysDown) : '';
    const keys = keysText.length > 0 ? this.writeCString(keysText) : 0;
    const answerText = input.answer != null ? String(input.answer) : '';
    const answer = answerText.length > 0 ? this.writeCString(answerText) : 0;
    const usernameText = input.username != null ? String(input.username) : '';
    const username = usernameText.length > 0 ? this.writeCString(usernameText) : 0;
    try {
      this.exports.s2lw_input(
        this.engine,
        keys,
        input.click ? 1 : 0,
        input.mouseDown ? 1 : 0,
        Number(input.mouseX || 0),
        Number(input.mouseY || 0),
        answer,
        username
      );
    } finally {
      if (keys) this.exports.free(keys);
      if (answer) this.exports.free(answer);
      if (username) this.exports.free(username);
    }
  }

  snapshotRaw() {
    if (this.closed) throw new Error('project is closed');
    const rc = this.exports.s2lw_snapshot(this.engine, this.outBuf, this.outBuf + 4);
    if (rc !== 0) throw new Error('engine could not produce a frame snapshot');
    const ptr = this.vfs.mem.readU32(this.outBuf);
    const len = this.vfs.mem.readU32(this.outBuf + 4);
    this.vfs.mem.sync();
    return UTF8.decode(this.vfs.mem.u8.subarray(ptr, ptr + len));
  }

  async stepRaw(input = null) {
    if (this.closed) throw new Error('project is closed');
    if (input) this.setInput(input);
    const live = await this.callPromising(this.promisingStep, [this.engine]);
    if (live < 0) {
      const message = readCString(this.vfs.mem, this.exports.s2lw_error(this.engine));
      throw new Error(`engine step failed: ${message || 'unknown error'}`);
    }
    this.liveThreads = live;
    const json = this.snapshotRaw();
    return { live, json };
  }

  async step(input = null) {
    const { json } = await this.stepRaw(input);
    return JSON.parse(json);
  }

  async run(frames, options = {}) {
    const collected = options.collect === false ? null : [];
    for (let i = 0; i < frames; i++) {
      const input = options.input ? options.input(i) : null;
      const { live, json } = await this.stepRaw(input);
      if (options.onFrame) await options.onFrame(json, live, i);
      if (collected) collected.push(options.raw ? json : JSON.parse(json));
      if (options.stopWhenDone && live === 0) break;
    }
    return collected;
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    try {
      this.exports.s2lw_close(this.engine);
    } finally {
      this.scheduler.fibers.clear();
      if (this.errBuf) this.exports.free(this.errBuf);
      if (this.outBuf) this.exports.free(this.outBuf);
      this.errBuf = 0;
      this.outBuf = 0;
    }
  }
}

export class WasmEngine {
  constructor(module) {
    this.module = module;
  }

  async openProject(files, options = {}) {
    requireJspi();
    const vfs = new WasiVfs(options);
    vfs.addFiles(files);
    if (options.stdlibFiles) {
      for (const [name, data] of Object.entries(options.stdlibFiles)) {
        const path = name.startsWith('/') ? name : '/project/stdlib/' + name;
        vfs.addFile(path, data);
      }
    }

    const scheduler = new FiberScheduler();
    const imports = {
      wasi_snapshot_preview1: vfs.imports(),
      env: {
        s2l_fiber_switch: new WebAssembly.Suspending((from, to) => scheduler.switch(from, to)),
        s2l_fiber_finish: new WebAssembly.Suspending((from, to) => scheduler.finish(from, to)),
        s2l_fiber_begin_main: (ptr) => scheduler.beginMain(ptr),
        s2l_fiber_drop: (ptr) => scheduler.drop(ptr)
      }
    };

    const instance = await WebAssembly.instantiate(this.module, imports);
    const exports = instance.exports;
    vfs.attachMemory(exports.memory);
    scheduler.promisingCoEntry = typeof exports.s2l_wasm_co_entry === 'function'
      ? WebAssembly.promising(exports.s2l_wasm_co_entry)
      : null;

    const errBuf = exports.malloc(1024);
    const outBuf = exports.malloc(8);
    if (!errBuf || !outBuf) {
      if (errBuf) exports.free(errBuf);
      if (outBuf) exports.free(outBuf);
      throw new Error('wasm out of memory');
    }
    vfs.mem.zero(errBuf, 1024);

    const project = new WasmProject({
      exports,
      vfs,
      scheduler,
      engine: 0,
      errBuf,
      outBuf,
      promisingStep: WebAssembly.promising(exports.s2lw_step)
    });

    const cfg = {
      fps: options.fps ?? 30,
      seed: (options.seed ?? 0) >>> 0,
      tracePen: options.tracePen ?? true,
      traceLists: options.traceLists ?? true,
      fencing: options.fencing ?? true,
      miscLimits: options.miscLimits ?? true,
      maxClones: options.maxClones ?? 300,
      turbo: options.turbo ?? false,
      stageWidth: options.stageWidth ?? 480,
      stageHeight: options.stageHeight ?? 360,
      interpolation: options.interpolation ?? false,
      workTime: options.workTime ?? 0,
      leanSnapshot: options.leanSnapshot ?? false
    };

    const projectDirPtr = project.writeCString(options.projectDir || '/project');
    const promisingOpen = WebAssembly.promising(exports.s2lw_open);
    let enginePtr;
    try {
      enginePtr = await project.callPromising(promisingOpen, [
        projectDirPtr,
        cfg.fps,
        cfg.seed,
        cfg.tracePen ? 1 : 0,
        cfg.traceLists ? 1 : 0,
        cfg.fencing ? 1 : 0,
        cfg.miscLimits ? 1 : 0,
        cfg.maxClones,
        cfg.turbo ? 1 : 0,
        cfg.stageWidth,
        cfg.stageHeight,
        cfg.interpolation ? 1 : 0,
        cfg.workTime,
        errBuf,
        1024
      ]);
    } catch (error) {
      exports.free(projectDirPtr);
      exports.free(errBuf);
      exports.free(outBuf);
      if (error instanceof WasiExit) {
        throw new Error(`engine exited during open (code ${error.code})`);
      }
      throw error;
    }
    exports.free(projectDirPtr);

    if (!enginePtr) {
      const message = readCString(vfs.mem, errBuf);
      exports.free(errBuf);
      exports.free(outBuf);
      throw new Error(`engine open failed: ${message || 'unknown error'}`);
    }
    project.engine = enginePtr;
    if (cfg.leanSnapshot && typeof exports.s2lw_set_lean_snapshot === 'function') {
      exports.s2lw_set_lean_snapshot(enginePtr, 1);
    }
    return project;
  }
}

export async function loadEngine(options = {}) {
  requireJspi();
  const bytes = await loadWasmBytes(options);
  const module = await WebAssembly.compile(bytes);
  return new WasmEngine(module);
}

export { WasiVfs, WasiExit };
