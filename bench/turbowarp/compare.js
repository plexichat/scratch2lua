// Compare the TurboWarp reference against the C runtime, project by project.
//
// Reads the TurboWarp results that bench.js wrote (`results/<name>.json`) and
// runs `bench engine` and `bench replay` on the matching fixture, then prints
// one table with the ratios.
//
//   node compare.js [--fixtures DIR] [--results DIR] [--bench PATH]
//                   [--frames N] [--repeat R] [--json]
//
// `--fixtures` is the directory holding cur_2048, out_physics and out_blank.
// The C bench is run `--repeat` times per workload and the best run is quoted,
// because contention on this machine can only add time.
const { spawnSync } = require("child_process");
const fs = require("fs");
const path = require("path");

const PROJECTS = [
  {
    name: "game2048",
    fixture: "cur_2048",
    traces: ["pen_trace.steady.jsonl", "pen_trace.jsonl", "bench_trace.jsonl"],
  },
  {
    name: "physics",
    fixture: "out_physics",
    traces: ["bench_trace.steady.jsonl", "bench_trace.jsonl"],
  },
  {
    name: "blank",
    fixture: "out_blank",
    traces: ["bench_trace.steady.jsonl", "bench_trace.jsonl"],
  },
];

const DEFAULTS = {
  fixtures: process.env.S2L_FIXTURES || "C:/Users/dboyn/AppData/Local/Temp",
  results: path.join(__dirname, "results"),
  bench: path.resolve(__dirname, "..", "..", "build", "bench", "bench.exe"),
  frames: 120,
  repeat: 5,
};

function parseArgs(argv) {
  const opts = { ...DEFAULTS, json: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      const v = argv[++i];
      if (v === undefined) throw new Error(`${a} needs a value`);
      return v;
    };
    switch (a) {
      case "--fixtures": opts.fixtures = next(); break;
      case "--results": opts.results = next(); break;
      case "--bench": opts.bench = next(); break;
      case "--frames": opts.frames = Number(next()); break;
      case "--repeat": opts.repeat = Number(next()); break;
      case "--json": opts.json = true; break;
      case "-h": case "--help":
        console.log(
          "usage: compare.js [--fixtures DIR] [--results DIR] [--bench PATH] [--frames N] [--repeat R] [--json]"
        );
        process.exit(0);
        break;
      default: throw new Error(`unknown option ${a}`);
    }
  }
  return opts;
}

function findTrace(fixtureDir, candidates) {
  for (const c of candidates) {
    const p = path.join(fixtureDir, c);
    if (fs.existsSync(p)) return p;
  }
  return null;
}

// One JSON line per run; returns the parsed objects.
function runBench(args) {
  const res = spawnSync(args[0], args.slice(1), { encoding: "utf8" });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error(`${args.join(" ")} failed: ${(res.stderr || "").trim()}`);
  }
  return (res.stdout || "")
    .split(/\r?\n/)
    .filter((l) => l.startsWith("{"))
    .map((l) => JSON.parse(l));
}

function bestOf(values) {
  const v = values.filter((x) => Number.isFinite(x));
  if (!v.length) return null;
  return Math.min(...v);
}

function spreadOf(values) {
  const v = values.filter((x) => Number.isFinite(x));
  if (v.length < 2) return 0;
  const lo = Math.min(...v);
  const hi = Math.max(...v);
  if (lo <= 0) return 0;
  return +(((hi - lo) / lo) * 100).toFixed(1);
}

function measureC(opts, project, trace) {
  const dir = path.join(opts.fixtures, project.fixture);
  const engineRuns = [];
  const replayRuns = [];
  for (let i = 0; i < opts.repeat; i++) {
    const e = runBench([
      opts.bench, "engine", dir, "--frames", String(opts.frames), "--repeat", "1", "--json",
    ]);
    if (e.length) engineRuns.push(e[e.length - 1].step_ms);
    if (trace) {
      const r = runBench([
        opts.bench, "replay", dir, "--trace", trace, "--frames", String(opts.frames),
        "--repeat", "1", "--json",
      ]);
      if (r.length) replayRuns.push(r[r.length - 1].render_ms);
    }
  }
  return {
    engine_ms: bestOf(engineRuns),
    engine_spread: spreadOf(engineRuns),
    render_ms: bestOf(replayRuns),
    render_spread: spreadOf(replayRuns),
    trace: trace ? path.basename(trace) : null,
  };
}

function ratio(a, b) {
  if (a === null || b === null || !Number.isFinite(a) || !Number.isFinite(b) || b <= 0) return null;
  return +(a / b).toFixed(1);
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const rows = [];

  for (const project of PROJECTS) {
    const twPath = path.join(opts.results, `${project.name}.json`);
    if (!fs.existsSync(twPath)) {
      rows.push({ project: project.name, error: `missing ${twPath}` });
      continue;
    }
    const tw = JSON.parse(fs.readFileSync(twPath, "utf8"));
    const trace = findTrace(path.join(opts.fixtures, project.fixture), project.traces);
    const c = measureC(opts, project, trace);

    const twStep = tw.steady.step_ms_median;
    const twDraw = tw.steady.draw_ms_median;
    const rawStepOnly =
      tw.batch && tw.batch.step_excl_draw_ms !== null ? tw.batch.step_excl_draw_ms : null;
    // The batch probe cannot resolve a step that is smaller than its own
    // noise floor; a negative difference means "below resolution", not "free".
    const twStepOnly = rawStepOnly !== null && rawStepOnly < 0 ? 0 : rawStepOnly;
    const twDrawHot = tw.batch ? tw.batch.draw_hot_ms : null;

    rows.push({
      project: project.name,
      tw_step_ms: twStep,
      tw_draw_ms: twDraw,
      tw_step_only_ms: twStepOnly,
      tw_draw_hot_ms: twDrawHot,
      tw_spread_pct: tw.spread_pct.steady_step,
      tw_frames: tw.frames,
      tw_skip: tw.skip,
      tw_repeat: tw.repeat,
      tw_targets: `${tw.checks.targets_start}->${tw.checks.targets_end}`,
      tw_threads: `${tw.checks.threads_start}->${tw.checks.threads_end}`,
      c_engine_ms: c.engine_ms,
      c_render_ms: c.render_ms,
      c_engine_spread_pct: c.engine_spread,
      c_render_spread_pct: c.render_spread,
      c_trace: c.trace,
      ratio_step: ratio(c.engine_ms, twStepOnly),
      ratio_draw: ratio(c.render_ms, twDrawHot),
      ratio_total: ratio(
        c.engine_ms !== null && c.render_ms !== null ? c.engine_ms + c.render_ms : null,
        twStep
      ),
    });
  }

  if (opts.json) {
    console.log(JSON.stringify({ rows }, null, 2));
    return;
  }

  const f = (x, d = 3) => (x === null || x === undefined ? "—" : x.toFixed(d));
  const r = (x) => (x === null || x === undefined ? "—" : `${x}x`);

  console.log(
    `TurboWarp steady window: frames ${rows[0] ? rows[0].tw_frames : "?"} after skipping ` +
      `${rows[0] ? rows[0].tw_skip : "?"}, ${rows[0] ? rows[0].tw_repeat : "?"} repeats.`
  );
  console.log(
    `C runtime: bench engine / bench replay, best of ${opts.repeat}, ${opts.frames} frames.\n`
  );
  console.log(
    "| project | TW step | TW draw | TW step-only | TW draw hot | ours engine | ours render | step ratio | draw ratio | total ratio | TW targets |"
  );
  console.log("|---|---|---|---|---|---|---|---|---|---|---|");
  for (const row of rows) {
    if (row.error) {
      console.log(`| ${row.project} | ${row.error} | | | | | | | | | |`);
      continue;
    }
    console.log(
      `| ${row.project} | ${f(row.tw_step_ms)} | ${f(row.tw_draw_ms)} | ${f(
        row.tw_step_only_ms
      )} | ${f(row.tw_draw_hot_ms)} | ${f(row.c_engine_ms)} | ${f(row.c_render_ms)} | ${r(
        row.ratio_step
      )} | ${r(row.ratio_draw)} | ${r(row.ratio_total)} | ${row.tw_targets} |`
    );
  }
  console.log(
    "\nAll figures are milliseconds per frame. TW step includes TW draw (the runtime draws " +
      "inside _step); TW step-only is the batch probe's step minus draw, which is the " +
      "like-for-like column against bench engine. TW draw hot is the batch probe's draw, " +
      "against bench replay."
  );
  const spreads = rows
    .filter((x) => !x.error)
    .map(
      (x) =>
        `${x.project}: TW ${x.tw_spread_pct}%, engine ${x.c_engine_spread_pct}%, render ${x.c_render_spread_pct}%`
    );
  console.log(`Spread across repeats — ${spreads.join("; ")}.`);
}

main();
