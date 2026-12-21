// Capture the same frames from a real TurboWarp build and from the C host, so
// the two can be compared pixel by pixel.
//
//   node capture.js <project.sb3> <out-dir> --trace <trace.jsonl> --frames 0,10,20,30
//
// The C host does not simulate: `scratchhost render` replays a recorded trace
// and draws each frame's target state and pen operations. So the only fair
// TurboWarp comparison is the same thing - force the recorded state into the
// VM, replay the recorded pen ops, draw, capture. Simulating TurboWarp instead
// would compare two different project states and call the difference a
// rendering defect.
//
// The trace is streamed to the page over a loopback HTTP server rather than
// passed through page.evaluate: a real project's trace is hundreds of
// megabytes, and Playwright's DevTools pipe dies at 100 MB.
//
// Output:
//   <out-dir>/tw/frame_%04u.png   the stage canvas exactly as TurboWarp drew it
//   <out-dir>/tw/meta.json        versions, canvas size, per-frame diagnostics
//
// The C side is captured separately with `scratchhost render`; see diff.js for
// the comparison.
const fs = require("fs");
const http = require("http");
const path = require("path");
const crypto = require("crypto");
const { chromium } = require("playwright");
const Packager = require("@turbowarp/packager");

const STAGE_WIDTH = 480;
const STAGE_HEIGHT = 360;

function parseArgs(argv) {
  const args = { frames: [0, 10, 20, 30], fps: 30, trace: null };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--frames") {
      args.frames = argv[++i].split(",").map((n) => Number(n.trim()));
    } else if (arg === "--fps") {
      args.fps = Number(argv[++i]);
    } else if (arg === "--trace") {
      args.trace = argv[++i];
    } else {
      positional.push(arg);
    }
  }
  args.project = positional[0];
  args.out = positional[1];
  return args;
}

function serve(htmlPath, tracePath) {
  const server = http.createServer((req, res) => {
    const url = req.url.split("?")[0];
    const file = url === "/trace.jsonl" ? tracePath : url === "/packed.html" ? htmlPath : null;
    if (!file) {
      res.writeHead(404);
      res.end();
      return;
    }
    res.writeHead(200, { "content-type": url === "/trace.jsonl" ? "application/json" : "text/html" });
    fs.createReadStream(file).pipe(res);
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve({ server, port: server.address().port }));
  });
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!args.project || !args.out || !args.trace) {
    console.error("usage: capture.js <project.sb3> <out-dir> --trace <trace.jsonl> [--frames 0,10,20]");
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
  packager.options.compiler = { enabled: false, warpTimer: false };
  const packed = await packager.package();
  const htmlPath = path.join(args.out, "packed.html");
  fs.writeFileSync(htmlPath, packed.data);

  const { server, port } = await serve(htmlPath, args.trace);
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
  const page = await browser.newPage({ viewport: { width: STAGE_WIDTH, height: STAGE_HEIGHT } });
  const errors = [];
  page.on("console", (msg) => {
    if (msg.type() === "error") errors.push(msg.text());
  });
  page.on("pageerror", (err) => errors.push(String(err)));
  await page.goto(`http://127.0.0.1:${port}/packed.html`, { waitUntil: "load" });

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
    server.close();
    process.exit(1);
  }

  const result = await page.evaluate(async ({ frames }) => {
    try {
      const runtime = window.vm.runtime;
      if (runtime.frameLoop && runtime.frameLoop.stop) runtime.frameLoop.stop();
      if (runtime._steppingInterval) clearInterval(runtime._steppingInterval);

      const renderer = runtime.renderer;
      const canvas = renderer.canvas || document.querySelector("canvas");
      // The pen layer only exists once the extension has made it, and the pen
      // blocks need a target to carry the pen state and to move the pen.
      const pen = runtime.ext_pen;
      if (pen) pen._getPenLayerID();
      const penTargetOf = () => runtime.targets.find((target) => !target.isStage) || runtime.targets[0];

      // Trace targets are matched to VM targets by name, in order, so a clone
      // lines up with the clone of the same sprite. The trace can hold more
      // clones than the VM has, because the project's own scripts never ran to
      // create them, so clones are made on demand.
      const pool = new Map();
      for (const target of runtime.targets) {
        const name = target.getName();
        if (!pool.has(name)) pool.set(name, []);
        pool.get(name).push(target);
      }

      // The trace records the size the project actually had. A sprite whose
      // size came from project.json and was never touched by a `set size to`
      // block never went through setSize, so scratch-vm's 1.5x-stage fence
      // never applied to it. Re-applying it here would render that sprite
      // smaller than the project ever did, so fencing is off for the replay.
      runtime.runtimeOptions.fencing = false;

      const applyState = (target, state) => {
        target.setXY(state.x, state.y);
        target.setDirection(state.direction);
        target.setSize(state.size);
        target.setVisible(!!state.visible);
        const costumes = target.getCostumes();
        if (state.costume >= 1 && state.costume <= costumes.length) {
          target.setCostume(state.costume - 1);
        }
        // The trace only records non-zero effects, so anything left over from
        // an earlier frame has to be cleared or it sticks.
        target.clearEffects();
        for (const name of Object.keys(state.effects || {})) {
          target.setEffect(name, state.effects[name]);
        }
        for (const name of Object.keys(state.variables || {})) {
          const variable = target.lookupVariableByNameAndType(name, "");
          if (variable) variable.value = state.variables[name];
        }
        for (const name of Object.keys(state.lists || {})) {
          const list = target.lookupVariableByNameAndType(name, "list");
          if (list) list.value = state.lists[name].slice();
        }
      };

      const wanted = new Set(frames);
      const maxFrame = Math.max(...frames);
      const shots = {};
      const diagnostics = [];
      let matched = new Map();
      let unmatched = [];

      const replayFrame = (frame) => {
        matched = new Map();
        unmatched = [];
        const cursor = new Map();
        for (const entry of frame.targets) {
          const list = pool.get(entry.name);
          const next = cursor.get(entry.name) || 0;
          if (list && next >= list.length && entry.clone) {
            const clone = list[0].makeClone();
            if (clone) list.push(clone);
          }
          if (list && next < list.length) {
            matched.set(entry, list[next]);
            cursor.set(entry.name, next + 1);
          } else {
            unmatched.push(entry.name);
          }
        }
        const used = new Set(matched.values());
        for (const list of pool.values()) {
          for (const target of list) if (!used.has(target)) target.setVisible(false);
        }
        for (const state of frame.targets) {
          const target = matched.get(state);
          if (target) applyState(target, state);
        }

        const penTarget = penTargetOf();
        const setPen = (op) => {
          pen.setPenSizeTo({ SIZE: op.size }, { target: penTarget });
          pen.setPenColorToColor({ COLOR: "#" + (op.color & 0xffffff).toString(16).padStart(6, "0") }, { target: penTarget });
          pen.setPenColorParamTo({ COLOR_PARAM: "transparency", VALUE: (1 - op.a) * 100 }, { target: penTarget });
        };
        for (const op of pen ? frame.pen || [] : []) {
          if (op.op === "clear") {
            pen.clear({}, { target: penTarget });
          } else if (op.op === "dot") {
            setPen(op);
            penTarget.setXY(op.x, op.y);
            pen.penDown({}, { target: penTarget });
            pen.penUp({}, { target: penTarget });
          } else if (op.op === "line") {
            setPen(op);
            penTarget.setXY(op.x1, op.y1);
            pen.penDown({}, { target: penTarget });
            penTarget.setXY(op.x2, op.y2);
            pen.penUp({}, { target: penTarget });
          } else if (op.op === "stamp") {
            const target = matched.get(frame.targets[op.target]);
            if (!target) continue;
            const saved = {
              x: target.x,
              y: target.y,
              direction: target.direction,
              size: target.size,
              visible: target.visible,
              costume: target.currentCostume,
            };
            target.setXY(op.x, op.y);
            target.setDirection(op.direction);
            target.setSize(op.size);
            target.setVisible(true);
            const costumes = target.getCostumes();
            if (op.costume >= 1 && op.costume <= costumes.length) target.setCostume(op.costume - 1);
            pen.stamp({}, { target });
            target.setXY(saved.x, saved.y);
            target.setDirection(saved.direction);
            target.setSize(saved.size);
            target.setVisible(saved.visible);
            target.setCostume(saved.costume);
          }
        }

        renderer.draw();
        if (wanted.has(frame.frame)) {
          shots[frame.frame] = canvas.toDataURL("image/png");
          diagnostics.push({
            frame: frame.frame,
            targets: matched.size,
            unmatched: unmatched.slice(0, 8),
            pen_ops: (frame.pen || []).length,
          });
        }
      };

      const response = await fetch("/trace.jsonl");
      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      let last = -1;
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let newline;
        while ((newline = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, newline);
          buffer = buffer.slice(newline + 1);
          if (!line.trim()) continue;
          const frame = JSON.parse(line);
          replayFrame(frame);
          last = frame.frame;
          if (last >= maxFrame) {
            reader.cancel();
            break;
          }
        }
        if (last >= maxFrame) break;
      }

      return {
        shots,
        diagnostics,
        lastFrame: last,
        canvasWidth: canvas.width,
        canvasHeight: canvas.height,
        webgl: (() => {
          try {
            const gl = renderer._gl || renderer.gl;
            const info = gl && gl.getExtension("WEBGL_debug_renderer_info");
            return info ? gl.getParameter(info.UNMASKED_RENDERER_WEBGL) : "unknown";
          } catch (err) {
            return "unknown";
          }
        })(),
        targets: runtime.targets.length,
      };
    } catch (err) {
      return { error: String(err && err.message ? err.message : err), stack: String(err && err.stack ? err.stack : "") };
    }
  }, { frames: args.frames });

  await browser.close();
  server.close();

  if (result.error) {
    console.error("TurboWarp capture failed:", result.error);
    console.error(result.stack);
    process.exit(1);
  }

  const md5 = (dataUrl) =>
    crypto
      .createHash("md5")
      .update(Buffer.from(dataUrl.slice(dataUrl.indexOf(",") + 1), "base64"))
      .digest("hex")
      .slice(0, 12);
  for (const frame of args.frames) {
    const dataUrl = result.shots[frame];
    if (!dataUrl) {
      console.error(`frame ${frame} was not captured`);
      continue;
    }
    fs.writeFileSync(
      path.join(twDir, `frame_${String(frame).padStart(4, "0")}.png`),
      Buffer.from(dataUrl.slice(dataUrl.indexOf(",") + 1), "base64")
    );
  }
  for (const entry of result.diagnostics) {
    entry.md5 = md5(result.shots[entry.frame]);
  }

  fs.writeFileSync(
    path.join(twDir, "meta.json"),
    JSON.stringify(
      {
        source: "TurboWarp packager + TurboWarp scratch-vm in headless Chromium, trace replay",
        project: path.basename(args.project),
        trace: path.basename(args.trace),
        frames: args.frames,
        last_frame: result.lastFrame,
        canvas: [result.canvasWidth, result.canvasHeight],
        webgl: result.webgl,
        targets: result.targets,
        diagnostics: result.diagnostics,
        console_errors: errors.slice(0, 10),
      },
      null,
      1
    )
  );
  console.log(
    `wrote ${args.frames.length} TurboWarp frames to ${twDir} (${result.canvasWidth}x${result.canvasHeight}, ${result.webgl})`
  );
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
