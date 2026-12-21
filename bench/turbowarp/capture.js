// Capture the same frames from a real TurboWarp build and from the C host, so
// the two can be compared pixel by pixel.
//
//   node capture.js <project.sb3> <out-dir> --frames 0,10,20,30 [--fps 30]
//
// The TurboWarp side packs the project into a standalone HTML with
// @turbowarp/packager, loads it in Chromium, and drives it with the same
// deterministic clock, LCG random and virtual timer queue the C reference
// capture uses (src/host/tools/ref-capture). That matters: the C host replays
// a trace recorded under those rules, so only a TurboWarp run under the same
// rules is showing the same simulation state at frame N.
//
// Output:
//   <out-dir>/tw/frame_%04u.png   the stage canvas exactly as TurboWarp drew it
//   <out-dir>/tw/meta.json        versions, canvas size, per-frame timings
//
// The C side is captured separately with `scratchhost render`; see
// compare.js for the diff.
const fs = require("fs");
const path = require("path");
const { chromium } = require("playwright");
const Packager = require("@turbowarp/packager");

const STAGE_WIDTH = 480;
const STAGE_HEIGHT = 360;

function parseArgs(argv) {
  const args = { frames: [0, 10, 20, 30], fps: 30, seed: 0 };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--frames") {
      args.frames = argv[++i].split(",").map((n) => Number(n.trim()));
    } else if (arg === "--fps") {
      args.fps = Number(argv[++i]);
    } else if (arg === "--seed") {
      args.seed = Number(argv[++i]);
    } else {
      positional.push(arg);
    }
  }
  args.project = positional[0];
  args.out = positional[1];
  return args;
}

// Installed before any page script runs. Mirrors the C reference capture:
// a virtual clock advanced by 1000/fps per frame and the SPEC 4 LCG for
// Math.random.
//
// Timers are deliberately left real: the packager loads the project through
// promises and timers, and virtualising them before the project is in the VM
// stops it loading at all. Once the project is up the frame loop is stopped and
// every frame is stepped by hand, so no timer can advance the simulation.
function installDeterminism({ fps, seed }) {
  const realNow = performance.now.bind(performance);
  const state = { now: 0, seed: seed >>> 0 };

  const lcg = () => {
    state.seed = (Math.imul(state.seed, 1664525) + 1013904223) >>> 0;
    return state.seed / 4294967296;
  };

  const RealDate = Date;
  class VirtualDate extends RealDate {
    constructor(...args) {
      if (args.length === 0) {
        super(state.now);
      } else {
        super(...args);
      }
    }
    static now() {
      return state.now;
    }
  }
  window.Date = VirtualDate;
  performance.now = () => state.now;
  Math.random = lcg;

  window.__twCapture = {
    state,
    realNow,
    advance(ms) {
      state.now += ms;
    },
  };
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.project || !args.out) {
    console.error("usage: capture.js <project.sb3> <out-dir> [--frames 0,10,20] [--fps 30]");
    process.exit(2);
  }
  const twDir = path.join(args.out, "tw");
  fs.mkdirSync(twDir, { recursive: true });

  const data = fs.readFileSync(args.project);
  const loadedProject = await Packager.loadProject(data);
  const packager = new Packager.Packager();
  packager.project = loadedProject;
  packager.options.target = "html";
  packager.options.autoplay = false;
  packager.options.framerate = args.fps;
  packager.options.app.scale = 1;
  const packed = await packager.package();
  const htmlPath = path.join(args.out, "packed.html");
  fs.writeFileSync(htmlPath, packed.data);

  const browser = await chromium.launch({
    headless: true,
    args: [
      "--use-angle=d3d11",
      "--enable-gpu",
      "--ignore-gpu-blocklist",
      "--enable-unsafe-swiftshader",
      "--autoplay-policy=no-user-gesture-required",
      "--allow-file-access-from-files",
    ],
  });
  const page = await browser.newPage({ viewport: { width: STAGE_WIDTH, height: STAGE_HEIGHT } });
  const errors = [];
  page.on("console", (msg) => {
    if (msg.type() === "error") errors.push(msg.text());
  });
  page.on("pageerror", (err) => errors.push(String(err)));
  await page.addInitScript(installDeterminism, { fps: args.fps, seed: args.seed });
  await page.goto("file://" + htmlPath.replace(/\\/g, "/"), { waitUntil: "load" });

  // The packager loads the project after the load event, so wait for targets
  // rather than for the VM object.
  const ready = await page
    .waitForFunction(
      () =>
        window.vm &&
        window.vm.runtime &&
        window.vm.runtime.renderer &&
        window.vm.runtime.targets &&
        window.vm.runtime.targets.length > 0,
      null,
      { timeout: 60000 }
    )
    .then(() => true)
    .catch(() => false);
  if (!ready) {
    console.error("TurboWarp VM did not start:", errors.slice(0, 5));
    await browser.close();
    process.exit(1);
  }

  const result = await page.evaluate(async ({ frames, fps }) => {
    const vm = window.vm;
    const runtime = vm.runtime;
    // Take the frame loop out of the picture: every frame is stepped here.
    if (runtime.frameLoop && runtime.frameLoop.stop) runtime.frameLoop.stop();
    if (runtime._steppingInterval) clearInterval(runtime._steppingInterval);

    const canvas = runtime.renderer.canvas || document.querySelector("canvas");
    const wanted = new Set(frames);
    const shots = {};
    const timings = [];
    const stepMs = 1000 / fps;

    vm.greenFlag();
    for (let frame = 0; frame <= Math.max(...frames); frame++) {
      const t0 = window.__twCapture.realNow();
      runtime._step();
      runtime.renderer.draw();
      timings.push(window.__twCapture.realNow() - t0);
      if (wanted.has(frame)) {
        shots[frame] = canvas.toDataURL("image/png");
      }
      window.__twCapture.advance(stepMs);
    }
    return {
      shots,
      timings,
      canvasWidth: canvas.width,
      canvasHeight: canvas.height,
      webgl: (() => {
        try {
          const gl = runtime.renderer._gl || runtime.renderer.gl;
          const info = gl && gl.getExtension("WEBGL_debug_renderer_info");
          return info ? gl.getParameter(info.UNMASKED_RENDERER_WEBGL) : "unknown";
        } catch (err) {
          return "unknown";
        }
      })(),
      threads: runtime.threads.length,
      targets: runtime.targets.length,
    };
  }, { frames: args.frames, fps: args.fps });

  for (const frame of args.frames) {
    const dataUrl = result.shots[frame];
    if (!dataUrl) {
      console.error(`frame ${frame} was not captured`);
      continue;
    }
    const base64 = dataUrl.slice(dataUrl.indexOf(",") + 1);
    fs.writeFileSync(path.join(twDir, `frame_${String(frame).padStart(4, "0")}.png`), Buffer.from(base64, "base64"));
  }

  fs.writeFileSync(
    path.join(twDir, "meta.json"),
    JSON.stringify(
      {
        source: "TurboWarp packager + TurboWarp scratch-vm in headless Chromium",
        project: path.basename(args.project),
        fps: args.fps,
        seed: args.seed,
        frames: args.frames,
        canvas: [result.canvasWidth, result.canvasHeight],
        webgl: result.webgl,
        targets: result.targets,
        threads: result.threads,
        step_ms: result.timings.map((t) => Number(t.toFixed(3))),
        console_errors: errors.slice(0, 10),
      },
      null,
      1
    )
  );
  console.log(
    `wrote ${args.frames.length} TurboWarp frames to ${twDir} (${result.canvasWidth}x${result.canvasHeight}, ${result.webgl})`
  );
  await browser.close();
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
