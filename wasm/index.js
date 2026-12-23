// scratch2lua WebAssembly runtime — browser entry point.
//
// The C Lua engine (c/src, the same code the native host links) is compiled to
// wasm32-wasi.  Projects run exactly as they do natively: the decompiled
// project's files are served through an in-memory WASI filesystem and the
// engine steps one frame at a time, returning the host frame payload.
//
// Coroutines are stackful in the engine, so each one runs on its own
// WebAssembly stack switched through JSPI.  Node 24 needs
// --experimental-wasm-jspi; browsers need JSPI enabled.
//
// The player (web/js/engine.js) expects a factory taking
//   { files: Map<path, Uint8Array>, fps, seed, projectDir }
// and returning a controller with step(input) -> frame | null, reset() and
// close().  step() is asynchronous because of JSPI: the controller keeps one
// frame in flight and hands back the most recently completed frame, so the
// renderer always gets a real frame object.

import { WasiVfs, WasiExit } from './wasi.mjs';
import { WasmEngine, WasmProject, loadEngine } from './s2l_wasm.mjs';

export { WasiVfs, WasiExit, WasmEngine, WasmProject, loadEngine };

const DEFAULT_WASM_URL = new URL('./s2l_engine.wasm', import.meta.url);

let cachedEngine = null;

async function engineFor(options) {
  if (options.wasmUrl || options.wasmBytes) {
    return loadEngine({ wasmUrl: options.wasmUrl, wasmBytes: options.wasmBytes });
  }
  if (!cachedEngine) {
    cachedEngine = loadEngine({ wasmUrl: DEFAULT_WASM_URL });
  }
  return cachedEngine;
}

class Player {
  constructor(engine, project) {
    this.engine = engine;
    this.project = project;
    this.latest = null;
    this.inFlight = false;
    this.pendingInput = null;
    this.finished = false;
    this.closed = false;
    this.lastError = null;
  }

  advance() {
    if (this.inFlight || this.finished || this.closed) return;
    this.inFlight = true;
    const input = this.pendingInput;
    this.pendingInput = null;
    this.project.step(input)
      .then((frame) => {
        this.latest = frame;
        if (this.project.liveThreads === 0) this.finished = true;
      })
      .catch((error) => {
        this.lastError = error;
        this.finished = true;
      })
      .finally(() => {
        this.inFlight = false;
      });
  }

  /** Frame produced by the most recent completed advance, or null. */
  step(input) {
    this.pendingInput = input ?? null;
    this.advance();
    return this.latest;
  }

  /** Await one frame advance (headless and test use). */
  async stepAsync(input) {
    if (this.closed) return null;
    try {
      return await this.project.step(input ?? null);
    } catch (error) {
      this.lastError = error;
      this.finished = true;
      return null;
    }
  }

  /** Restart from frame 0 with the same project files. */
  reset() {
    if (this.closed) return;
    const files = this.files;
    this.project.close();
    this.project = null;
    this.latest = null;
    this.finished = false;
    return openProject(this.engine, files, this.options).then((project) => {
      this.project = project;
      return undefined;
    });
  }

  close() {
    this.closed = true;
    if (this.project) this.project.close();
    this.project = null;
  }
}

async function openProject(engine, files, options) {
  return engine.openProject(files, {
    fps: options.fps,
    seed: options.seed,
    projectDir: options.projectDir || '/project',
    tracePen: options.tracePen,
    traceLists: options.traceLists,
    fencing: options.fencing,
    miscLimits: options.miscLimits,
    maxClones: options.maxClones,
    stageWidth: options.stageWidth,
    stageHeight: options.stageHeight,
    leanSnapshot: options.leanSnapshot,
    onWrite: options.onWrite
  });
}

/**
 * Open a decompiled project in the wasm engine.
 *
 * @param {{files: Map<string, Uint8Array>|Object, fps?: number, seed?: number,
 *          projectDir?: string, wasmUrl?: string|URL, wasmBytes?: Uint8Array}} config
 */
export async function createEngine(config = {}) {
  const files = config.files instanceof Map ? config.files : new Map(Object.entries(config.files || {}));
  const engine = await engineFor(config);
  const project = await openProject(engine, files, config);
  const player = new Player(engine, project);
  player.files = files;
  player.options = config;
  return player;
}

export const openEngine = createEngine;
export const open = createEngine;
export default createEngine;
