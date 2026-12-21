// Time a packed TurboWarp project in Chromium on this machine.
//
// Reports the same shape of number the C harness reports: milliseconds per
// frame split into VM step and render, plus the achieved frame rate. The VM
// step is timed by wrapping Runtime.prototype._step before the project starts;
// the render is timed by wrapping the renderer's draw call.
const { chromium } = require("playwright");
const path = require("path");

const FRAMES = Number(process.env.TW_FRAMES || 120);

async function main() {
  const file = process.argv[2];
  if (!file) {
    console.error("usage: bench.js <packed.html>");
    process.exit(2);
  }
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
  const page = await browser.newPage({ viewport: { width: 480, height: 360 } });
  page.on("console", (msg) => {
    if (msg.type() === "error") console.error("[page]", msg.text());
  });

  // Install the instrumentation before any project code runs.
  await page.addInitScript(() => {
    window.__tw = { step: [], draw: [], frames: 0, renderer: "unknown" };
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
          window.__tw.step.push(performance.now() - t0);
          window.__tw.frames++;
          return r;
        };
        proto.__twPatched = true;
      }
      const renderer = runtime.renderer;
      if (renderer && !renderer.__twPatched) {
        const originalDraw = renderer.draw;
        renderer.draw = function (...args) {
          const t0 = performance.now();
          const r = originalDraw.apply(this, args);
          window.__tw.draw.push(performance.now() - t0);
          return r;
        };
        renderer.__twPatched = true;
        window.__tw.renderer = renderer.constructor ? renderer.constructor.name : "unknown";
      }
      return true;
    };
    const timer = setInterval(() => {
      if (hook()) clearInterval(timer);
    }, 5);
  });

  const url = "file:///" + path.resolve(file).replace(/\\/g, "/");
  await page.goto(url, { waitUntil: "load" });

  // Wait for the VM to appear and start producing frames.
  await page.waitForFunction(() => window.__tw && window.__tw.frames > 0, null, { timeout: 60000 });
  // Let it settle, then measure a clean window.
  await page.evaluate(() => {
    window.__tw.step.length = 0;
    window.__tw.draw.length = 0;
    window.__tw.frames = 0;
  });
  await page.waitForFunction((n) => window.__tw.frames >= n, FRAMES, { timeout: 120000 });

  const result = await page.evaluate(() => {
    const s = window.__tw.step.slice();
    const d = window.__tw.draw.slice();
    const stats = (a) => {
      if (!a.length) return { n: 0, mean: 0, min: 0, median: 0 };
      const sorted = a.slice().sort((x, y) => x - y);
      return {
        n: a.length,
        mean: a.reduce((x, y) => x + y, 0) / a.length,
        min: sorted[0],
        median: sorted[Math.floor(sorted.length / 2)],
      };
    };
    return { step: stats(s), draw: stats(d), renderer: window.__tw.renderer };
  });

  const gl = await page.evaluate(() => {
    const c = document.createElement("canvas");
    const g = c.getContext("webgl2") || c.getContext("webgl");
    if (!g) return "no webgl";
    const dbg = g.getExtension("WEBGL_debug_renderer_info");
    return dbg ? g.getParameter(dbg.UNMASKED_RENDERER_WEBGL) : "unknown";
  });

  console.log(
    JSON.stringify(
      {
        file: path.basename(file),
        frames: result.step.n,
        step_ms_mean: +result.step.mean.toFixed(3),
        step_ms_median: +result.step.median.toFixed(3),
        step_ms_min: +result.step.min.toFixed(3),
        draw_ms_mean: +result.draw.mean.toFixed(3),
        draw_ms_median: +result.draw.median.toFixed(3),
        draw_ms_min: +result.draw.min.toFixed(3),
        renderer: result.renderer,
        webgl: gl,
      },
      null,
      2
    )
  );
  await browser.close();
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
