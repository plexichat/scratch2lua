// Time a packed TurboWarp project in Chromium on this machine.
//
// Reports the same shape of number the C harness reports: milliseconds per
// frame split into VM step and render, plus the achieved frame rate. The VM
// step is timed by wrapping Runtime.prototype._step before the project starts;
// the render is timed by wrapping the renderer's draw call.
//
// Two windows are measured because a Scratch project is not stationary:
//
//   opening  frames 0..N-1, the window the original numbers used
//   steady   frames --skip..--skip+N-1, after the project has settled
//
// `performance.now()` is clamped to 100 us in Chromium, so a 0.1 ms draw is a
// single tick and a median over ticks cannot resolve it. The batch probe times
// blocks of consecutive steps in a tight loop and divides, which gives
// sub-tick resolution; it is reported separately because it runs without the
// frame loop's pacing.
//
// Every run also checks that it measured something: the page is visible, the
// renderer really drew (not just was called), the canvas holds more than one
// colour, and the project's targets, threads and timer are alive.
const { chromium } = require("playwright");
const path = require("path");

const DEFAULTS = {
  frames: 120,
  skip: 180,
  repeat: 3,
  batchBlocks: 24,
  batchSteps: 8,
};

const USAGE = `usage: bench.js <packed.html> [options]

  --frames N       frames per window (default ${DEFAULTS.frames})
  --skip N         frames to discard before the steady window (default ${DEFAULTS.skip})
  --repeat R       fresh page loads per run; reports best and spread (default ${DEFAULTS.repeat})
  --batch-blocks N blocks in the tight-loop probe (default ${DEFAULTS.batchBlocks})
  --batch-steps N  minimum steps per block (default ${DEFAULTS.batchSteps})
  --no-batch       skip the tight-loop probe
  --curve          print the per-frame step and draw series
  --json           machine-readable output
  --keep-open      leave the browser open (debugging)
`;

function parseArgs(argv) {
  const opts = { ...DEFAULTS, batch: true, curve: false, json: false, keepOpen: false };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      const v = argv[++i];
      if (v === undefined) throw new Error(`${a} needs a value`);
      return v;
    };
    switch (a) {
      case "--frames": opts.frames = Number(next()); break;
      case "--skip": opts.skip = Number(next()); break;
      case "--repeat": opts.repeat = Number(next()); break;
      case "--batch-blocks": opts.batchBlocks = Number(next()); break;
      case "--batch-steps": opts.batchSteps = Number(next()); break;
      case "--no-batch": opts.batch = false; break;
      case "--curve": opts.curve = true; break;
      case "--json": opts.json = true; break;
      case "--keep-open": opts.keepOpen = true; break;
      case "-h": case "--help": console.log(USAGE); process.exit(0); break;
      default:
        if (a.startsWith("--")) throw new Error(`unknown option ${a}`);
        positional.push(a);
    }
  }
  if (positional.length !== 1) {
    console.error(USAGE);
    process.exit(2);
  }
  opts.file = positional[0];
  for (const k of ["frames", "skip", "repeat", "batchBlocks", "batchSteps"]) {
    if (!Number.isFinite(opts[k]) || opts[k] < 0) throw new Error(`bad ${k}`);
  }
  if (opts.frames < 1) throw new Error("--frames must be at least 1");
  if (opts.repeat < 1) throw new Error("--repeat must be at least 1");
  return opts;
}

// Installed before any project code runs. It hooks the VM as soon as the
// packager assigns window.vm, which happens before the project is loaded and
// started, so frame 0 is always caught.
function installInstrumentation() {
  const S = (window.__tw = {
    step: [],
    draw: [],
    frames: 0,
    drawCalls: 0,
    drawReal: 0,
    hooked: false,
    renderer: null,
    webgl: null,
    pixels: null,
    snapshot: null,
    stopAt: 0,
    t0: 0,
    state0: null,
    originalStep: null,
    originalDraw: null,
  });

  const samplePixels = (renderer) => {
    const gl = renderer._gl;
    if (!gl) return { error: "renderer has no _gl" };
    const w = gl.drawingBufferWidth;
    const h = gl.drawingBufferHeight;
    const buf = new Uint8Array(w * h * 4);
    gl.readPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, buf);
    const counts = new Map();
    let n = 0;
    for (let i = 0; i < buf.length; i += 4 * 37) {
      const k = (buf[i] << 16) | (buf[i + 1] << 8) | buf[i + 2];
      counts.set(k, (counts.get(k) || 0) + 1);
      n++;
    }
    let top = 0;
    for (const v of counts.values()) if (v > top) top = v;
    return {
      w,
      h,
      sampled: n,
      distinct: counts.size,
      dominant_share: +(top / n).toFixed(3),
    };
  };

  const hook = () => {
    const vm = window.vm;
    if (!vm || !vm.runtime) return false;
    const runtime = vm.runtime;
    const proto = Object.getPrototypeOf(runtime);
    if (!proto.__twPatched) {
      const originalStep = proto._step;
      proto._step = function (...args) {
        const t0 = performance.now();
        const r = originalStep.apply(this, args);
        S.step.push(performance.now() - t0);
        S.frames++;
        if (S.stopAt && S.frames === S.stopAt && S.snapshot === null) {
          S.snapshot = {
            step: S.step.slice(),
            draw: S.draw.slice(),
            frames: S.frames,
            drawCalls: S.drawCalls,
            drawReal: S.drawReal,
            wallMs: performance.now() - S.t0,
          };
        }
        return r;
      };
      proto.__twPatched = true;
      S.originalStep = originalStep;
    }
    const renderer = runtime.renderer;
    if (renderer && !renderer.__twPatched) {
      const originalDraw = renderer.draw;
      renderer.draw = function (...args) {
        const wasDirty = this.dirty;
        const t0 = performance.now();
        const r = originalDraw.apply(this, args);
        S.draw.push(performance.now() - t0);
        S.drawCalls++;
        if (wasDirty) S.drawReal++;
        if (S.stopAt && S.frames === S.stopAt - 1 && S.pixels === null) {
          try {
            S.pixels = samplePixels(renderer);
          } catch (e) {
            S.pixels = { error: String(e) };
          }
        }
        return r;
      };
      renderer.__twPatched = true;
      S.originalDraw = originalDraw;
      S.renderer = renderer;
      const gl = renderer._gl;
      S.webgl = gl ? gl.getParameter(gl.VERSION) : null;
    }
    S.hooked = true;
    return true;
  };

  // window.vm is assigned before the project loads, so a rAF poll catches the
  // VM before its first step. The interval is a fallback for a throttled rAF.
  const poll = () => {
    if (hook()) return;
    requestAnimationFrame(poll);
  };
  requestAnimationFrame(poll);
  const timer = setInterval(() => {
    if (hook()) clearInterval(timer);
  }, 4);
}

function stats(a) {
  if (!a.length) return { n: 0 };
  const s = a.slice().sort((x, y) => x - y);
  const q = (p) => s[Math.min(s.length - 1, Math.floor(p * s.length))];
  return {
    n: a.length,
    mean: +(a.reduce((x, y) => x + y, 0) / a.length).toFixed(4),
    median: +q(0.5).toFixed(4),
    p10: +q(0.1).toFixed(4),
    p90: +q(0.9).toFixed(4),
    min: +s[0].toFixed(4),
    max: +s[s.length - 1].toFixed(4),
  };
}

// (max - min) / min over the repeats, as a percentage.
function spread(values) {
  const v = values.filter((x) => Number.isFinite(x));
  if (v.length < 2) return 0;
  const lo = Math.min(...v);
  const hi = Math.max(...v);
  if (lo <= 0) return 0;
  return +(((hi - lo) / lo) * 100).toFixed(1);
}

function medianOf(a) {
  const s = a.slice().sort((x, y) => x - y);
  return s[Math.floor(s.length / 2)];
}

async function loadFresh(page, url) {
  await page.goto(url, { waitUntil: "load" });
  await page.waitForFunction(
    () => window.__tw && window.__tw.hooked && window.__tw.frames > 0,
    null,
    { timeout: 120000 }
  );
}

async function measureWindow(page, opts) {
  const total = opts.skip + opts.frames;
  await page.evaluate((n) => {
    const S = window.__tw;
    const rt = window.vm.runtime;
    S.step.length = 0;
    S.draw.length = 0;
    S.frames = 0;
    S.drawCalls = 0;
    S.drawReal = 0;
    S.pixels = null;
    S.snapshot = null;
    S.stopAt = n;
    S.t0 = performance.now();
    S.state0 = {
      targets: rt.targets.length,
      threads: rt.threads.length,
      timer: rt.ioDevices.clock.projectTimer(),
    };
  }, total);
  await page.waitForFunction(() => window.__tw.snapshot !== null, null, { timeout: 300000 });
  return await page.evaluate(() => {
    const S = window.__tw;
    const rt = window.vm.runtime;
    return {
      ...S.snapshot,
      pixels: S.pixels,
      webgl: S.webgl,
      hidden: document.hidden,
      visibility: document.visibilityState,
      fpsTarget: rt.frameLoop ? rt.frameLoop.framerate : null,
      stepBudgetMs: rt.currentStepTime,
      state0: S.state0,
      state1: {
        targets: rt.targets.length,
        threads: rt.threads.length,
        timer: rt.ioDevices.clock.projectTimer(),
      },
    };
  });
}

// Time blocks of consecutive steps and draws in a tight loop. Each block is
// one performance.now() pair, so the resolution is the clock tick divided by
// the block length. Step and draw blocks alternate so both see the same
// project state; the probe advances the project, so it runs after the live
// windows.
//
// Renderer.draw() returns immediately when nothing changed (`if (!this.dirty)
// return`), so a naive draw loop measures nothing. The probe forces `dirty`
// for the draw and for the with-draw step, and leaves it alone for the
// step-only figure.
async function batchProbe(page, opts) {
  return await page.evaluate(
    ({ blocks, steps }) => {
      const S = window.__tw;
      const runtime = window.vm.runtime;
      const renderer = S.renderer;
      const stepFn = S.originalStep;
      const drawFn = S.originalDraw;
      if (!stepFn || !drawFn) return { error: "not hooked" };

      const timeBlock = (fn, self, n, forceDirty) => {
        const t0 = performance.now();
        for (let i = 0; i < n; i++) {
          if (forceDirty) self.dirty = true;
          fn.call(self);
        }
        return (performance.now() - t0) / n;
      };

      // A block shorter than a few ticks reads as zero or as one tick, so grow
      // the block until it is long enough for the clock to resolve it.
      const calibrate = (fn, self, forceDirty) => {
        let n = steps;
        for (let guard = 0; guard < 24; guard++) {
          const t0 = performance.now();
          for (let i = 0; i < n; i++) {
            if (forceDirty) self.dirty = true;
            fn.call(self);
          }
          const dt = performance.now() - t0;
          if (dt >= 2 || n >= 20000) return n;
          n *= 2;
        }
        return n;
      };

      const frameStart = S.frames;
      const stepN = calibrate(stepFn, runtime, true);
      const drawN = calibrate(drawFn, renderer, true);
      for (let i = 0; i < 2; i++) {
        timeBlock(stepFn, runtime, stepN, false);
        timeBlock(stepFn, runtime, stepN, true);
        timeBlock(drawFn, renderer, drawN, true);
      }
      const stepBlocks = [];
      const stepDirtyBlocks = [];
      const drawBlocks = [];
      for (let b = 0; b < blocks; b++) {
        stepBlocks.push(timeBlock(stepFn, runtime, stepN, false));
        stepDirtyBlocks.push(timeBlock(stepFn, runtime, stepN, true));
        drawBlocks.push(timeBlock(drawFn, renderer, drawN, true));
      }
      return {
        step: stepBlocks,
        stepDirty: stepDirtyBlocks,
        draw: drawBlocks,
        stepN,
        stepDirtyN: stepN,
        drawN,
        frames: S.frames - frameStart,
        state: {
          targets: runtime.targets.length,
          threads: runtime.threads.length,
        },
      };
    },
    { blocks: opts.batchBlocks, steps: opts.batchSteps }
  );
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const browser = await chromium.launch({
    headless: true,
    args: [
      "--use-angle=d3d11",
      "--enable-gpu",
      "--ignore-gpu-blocklist",
      "--enable-unsafe-swiftshader",
      "--autoplay-policy=no-user-gesture-required",
    ],
  });
  try {
    return await run(browser, opts);
  } finally {
    await browser.close().catch(() => {});
  }
}

async function run(browser, opts) {
  const page = await browser.newPage({ viewport: { width: 480, height: 360 } });
  const pageErrors = [];
  page.on("console", (msg) => {
    if (msg.type() === "error" && !/sandboxed/.test(msg.text())) {
      pageErrors.push(msg.text());
    }
  });
  page.on("pageerror", (err) => pageErrors.push(String(err)));
  await page.addInitScript(installInstrumentation);

  const url = "file:///" + path.resolve(opts.file).replace(/\\/g, "/");

  const runs = [];
  for (let r = 0; r < opts.repeat; r++) {
    await loadFresh(page, url);
    runs.push(await measureWindow(page, opts));
  }

  let batch = null;
  if (opts.batch) {
    await loadFresh(page, url);
    await page.evaluate(() => {
      window.__tw.frames = 0;
      window.__tw.stopAt = 0;
    });
    await page.waitForFunction((n) => window.__tw.frames >= n, opts.skip, { timeout: 300000 });
    batch = await batchProbe(page, opts);
  }

  if (opts.keepOpen) return;

  const openingStep = runs.map((r) => stats(r.step.slice(0, opts.frames)));
  const openingDraw = runs.map((r) => stats(r.draw.slice(0, opts.frames)));
  const steadyStep = runs.map((r) => stats(r.step.slice(opts.skip, opts.skip + opts.frames)));
  const steadyDraw = runs.map((r) => stats(r.draw.slice(opts.skip, opts.skip + opts.frames)));

  const pick = (list, key) => list.map((s) => s[key]).filter(Number.isFinite);
  const best = (list, key) => {
    const v = pick(list, key);
    return v.length ? +Math.min(...v).toFixed(4) : null;
  };
  const med = (list, key) => {
    const v = pick(list, key);
    return v.length ? +medianOf(v).toFixed(4) : null;
  };

  const last = runs[runs.length - 1];
  const achievedFps = runs.map((r) => (r.frames / r.wallMs) * 1000);

  const batchStep = batch && batch.step ? medianOf(batch.step) : null;
  const batchStepDirty = batch && batch.stepDirty ? medianOf(batch.stepDirty) : null;
  const batchDraw = batch && batch.draw ? medianOf(batch.draw) : null;

  const result = {
    file: path.basename(opts.file),
    frames: opts.frames,
    skip: opts.skip,
    repeat: opts.repeat,
    opening: {
      step_ms_median: med(openingStep, "median"),
      step_ms_mean: med(openingStep, "mean"),
      draw_ms_median: med(openingDraw, "median"),
      draw_ms_mean: med(openingDraw, "mean"),
    },
    steady: {
      step_ms_best: best(steadyStep, "median"),
      step_ms_median: med(steadyStep, "median"),
      step_ms_mean: med(steadyStep, "mean"),
      step_ms_p10: med(steadyStep, "p10"),
      step_ms_p90: med(steadyStep, "p90"),
      draw_ms_best: best(steadyDraw, "median"),
      draw_ms_median: med(steadyDraw, "median"),
      draw_ms_mean: med(steadyDraw, "mean"),
      draw_ms_p90: med(steadyDraw, "p90"),
    },
    spread_pct: {
      opening_step: spread(pick(openingStep, "median")),
      opening_draw: spread(pick(openingDraw, "median")),
      steady_step: spread(pick(steadyStep, "median")),
      steady_draw: spread(pick(steadyDraw, "median")),
    },
    batch: batch
      ? {
          step_hot_ms: batchStep === null ? null : +batchStep.toFixed(4),
          step_dirty_ms: batchStepDirty === null ? null : +batchStepDirty.toFixed(4),
          draw_hot_ms: batchDraw === null ? null : +batchDraw.toFixed(4),
          step_excl_draw_ms:
            batchStepDirty === null || batchDraw === null
              ? null
              : +Math.max(0, batchStepDirty - batchDraw).toFixed(4),
          below_resolution:
            batchStepDirty !== null && batchDraw !== null && batchStepDirty - batchDraw < 0,
          blocks: opts.batchBlocks,
          steps_per_block: batch.stepN,
          draw_steps_per_block: batch.drawN,
          frames_advanced: batch.frames,
          targets: batch.state ? batch.state.targets : null,
          threads: batch.state ? batch.state.threads : null,
        }
      : null,
    fps: {
      target: last.fpsTarget,
      achieved_best: +Math.max(...achievedFps).toFixed(2),
      achieved_median: +medianOf(achievedFps).toFixed(2),
    },
    checks: {
      hidden: last.hidden,
      visibility: last.visibility,
      window_frames: last.frames,
      draw_calls: last.drawCalls,
      draw_real: last.drawReal,
      draw_per_step: +(last.drawCalls / Math.max(1, last.frames)).toFixed(3),
      webgl: last.webgl,
      pixels: last.pixels,
      targets_start: last.state0.targets,
      targets_end: last.state1.targets,
      threads_start: last.state0.threads,
      threads_end: last.state1.threads,
      project_timer_start: +last.state0.timer.toFixed(3),
      project_timer_end: +last.state1.timer.toFixed(3),
      step_budget_ms: last.stepBudgetMs,
      page_errors: pageErrors.slice(0, 5),
    },
  };

  if (opts.curve) {
    result.curve = runs.map((r) => ({
      step: r.step.map((x) => +x.toFixed(3)),
      draw: r.draw.map((x) => +x.toFixed(3)),
    }));
  }

  if (opts.json) {
    console.log(JSON.stringify(result, null, 2));
    return;
  }

  const f = (x) => (x === null || x === undefined ? "—" : x.toFixed(3));
  console.log(`${result.file}  frames ${opts.frames}  skip ${opts.skip}  repeat ${opts.repeat}`);
  console.log(
    `  opening  step ${f(result.opening.step_ms_median)} ms  draw ${f(
      result.opening.draw_ms_median
    )} ms   (spread ${result.spread_pct.opening_step}% / ${result.spread_pct.opening_draw}%)`
  );
  console.log(
    `  steady   step ${f(result.steady.step_ms_median)} ms  draw ${f(
      result.steady.draw_ms_median
    )} ms   (spread ${result.spread_pct.steady_step}% / ${result.spread_pct.steady_draw}%)`
  );
  if (result.batch) {
    console.log(
      `  batch    step ${f(result.batch.step_hot_ms)} ms  step+draw ${f(
        result.batch.step_dirty_ms
      )} ms  draw ${f(result.batch.draw_hot_ms)} ms  step-only ${f(
        result.batch.step_excl_draw_ms
      )} ms`
    );
  }
  console.log(
    `  fps      target ${result.fps.target}  achieved ${result.fps.achieved_median} (best ${result.fps.achieved_best})`
  );
  const c = result.checks;
  console.log(
    `  checks   hidden=${c.hidden} steps=${c.window_frames} draws=${c.draw_calls} ` +
      `real=${c.draw_real} targets ${c.targets_start}->${c.targets_end} ` +
      `threads ${c.threads_start}->${c.threads_end} ` +
      `timer ${c.project_timer_start}->${c.project_timer_end}`
  );
  if (c.pixels) {
    console.log(
      `  canvas   ${c.pixels.w}x${c.pixels.h} distinct=${c.pixels.distinct} ` +
        `dominant=${c.pixels.dominant_share}`
    );
  }
  if (c.page_errors.length) console.log(`  errors   ${c.page_errors.join(" | ")}`);
  if (opts.curve) {
    const s = result.curve[0].step;
    const d = result.curve[0].draw;
    console.log("  frame  step_ms  draw_ms");
    for (let i = 0; i < s.length; i++) {
      console.log(`  ${String(i).padStart(5)}  ${f(s[i])}  ${f(d[i])}`);
    }
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
