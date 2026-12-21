# s2l-verify — C pixel comparator and gate tool

Verifies the C renderer against scratch-vm reference frames. It reads two
directories of PNG frames (reference = scratch-vm capture, got = our
renderer), optionally our per-target ID maps and the per-frame trace, and
reports measured numbers plus gate verdicts. Nothing here is Python or Node;
the only third-party code is `vendor/stb_image.h` (PNG decode) and
`vendor/stb_image_write.h` (synthetic selftest fixtures).

Frames are `frame_%04u.png` in every frame directory; ID maps are
`ids_%04u.png` with the same index. An ID-map pixel belongs to the frame
target `R - 1` when `R != 0`; `G = 255` marks clones, `B` is unused. The ID
`R` byte bounds one run at 254 analysable targets.

## Build

From the repository root (git-bash; native tools need Windows paths, so wrap
MSYS paths with `cygpath -m`):

```sh
gcc -std=c11 -O2 -I$(cygpath -m src/host) -I$(cygpath -m src/host/vendor) \
    src/host/tools/s2l-verify/*.c -o build/s2l-verify.exe -lm
```

Add `-static` to drop the `libwinpthread-1.dll` runtime dependency; the
verified binary links only `KERNEL32.dll` and `msvcrt.dll`.

## CLI

```
s2l-verify compare --ref REFDIR --got GOTDIR [--frames N] [--start-at F]
                   [--got-nopen DIR] [--ids DIR] [--trace TRACE.jsonl]
                   [--tol 32] [--mae-max 12] [--tol-share-max 0.10]
                   [--expect-blank] [--json OUT.json] [--markdown OUT.md]
                   [--collect-only]

s2l-verify motion --trace TRACE.jsonl --ids DIR [--frames N] [--stage 480x360]
                  [--json OUT.json] [--markdown OUT.md]

s2l-verify pen --trace TRACE.jsonl --got DIR --got-nopen DIR [--frames N]
               [--stage 480x360] [--tol 48] [--json OUT.json] [--markdown OUT.md]

s2l-verify selftest
```

Exit codes: **0** all gates pass, **1** a gate failed, **2** usage/IO error
(missing frames at the start of a range, unreadable trace, dimension mismatch
between a ref/got or got/nopen pair, unknown option). Frame iteration stops
at the first missing frame and says so in the report note.

`compare` iterates file indices `start_at .. start_at+frames-1` (frames 0 =
all present). `motion` and `pen` iterate the first N trace lines and use each
line's `frame` field (line index when absent) as the PNG index. In `compare`,
`--ids` and `--trace` are informational only: they add `id_targets` (distinct
targets in the ID map) and `trace_targets` (targets on that trace line) per
frame. `--got-nopen` adds `pen_pixels` (pixels differing between the pen and
no-pen renders), informational in `compare`, load-bearing in `pen`.

## Metrics (per frame)

- `mae` — mean absolute difference over all pixels and R,G,B (0..255).
- `pct_over_tol` — share of pixels where any channel differs by more than
  `--tol`.
- `coverage_ref` / `coverage_got` — share of pixels that are not the
  *reference frame's* modal colour (its most common exact RGB, first-seen
  wins ties), computed for ref and got separately. The modal colour is the
  background estimate.
- `unique_ref` / `unique_colours` — distinct RGB555 buckets (`(r>>3)<<10 |
  (g>>3)<<5 | (b>>3)`) of ref and got.
- `entropy` — Shannon entropy in bits of got's luminance histogram
  (luminance = `(299r + 587g + 114b) / 1000`, 32 bins).
- `variance` — population variance of got's luminance.

Aggregates report `mean`, `worst`, `worst_frame` per metric. The worst
direction is the one gates care about: max for `mae` and `pct_over_tol`, min
for the coverage, colour, entropy and variance metrics.

## Gates (compare)

1. **not-blank** (default): every got frame has `unique_colours >= 12`,
   `coverage_got >= 0.02` and `variance >= 8`; one failing frame fails the
   gate and is named.
2. **blank-sanity** (`--expect-blank`): every got and ref frame has
   `unique <= 3` and `coverage <= 0.002`. This gate *replaces* not-blank:
   the two are inverse assertions and `--expect-blank` declares blank frames
   to be correct.
3. **agreement**: mean `mae <= --mae-max` and mean `pct_over_tol <=
   --tol-share-max`; both numbers and the worst frames are reported even when
   passing.
4. **coverage-agreement**: mean `|coverage_ref - coverage_got| <= 0.05`.

`--collect-only` writes metrics, skips gate verdicts (`"gates": []`,
`"pass": null`) and always exits 0 — calibration mode.

## Motion

For every trace frame and every ID-map target: pixel count, centroid, bbox,
compared against the trace target with the same index (frame `targets` order
== ID index; index 0 is the stage and is skipped). Stage→pixel mapping is
exact: `px = (x + stage_w/2) * img_w / stage_w`,
`py = (stage_h/2 - y) * img_h / stage_h`, with image size taken from the ID
map itself.

- raw error `|centroid - mapped| <= 12 px` every frame the target is drawn;
- the drawn shape's centroid is not the rotation centre, so the per-target
  offset is measured on the first frame it appears and must stay within 4 px
  afterwards (both raw and offset-corrected errors are reported);
- displacement agreement: when the trace moves the target more than 1 px
  between consecutive frames, `|(centroid[f]-centroid[f-1]) -
  (mapped[f]-mapped[f-1])| <= 3 px`; frames where the target is absent break
  the chain and are skipped;
- `MOVES_INVISIBLY` — net trace displacement over the frames seen > 5 px
  while the centroid's net displacement < 1 px;
- `TELEPORT` — centroid jumps > 150 px in one frame while the trace moved
  < 5 px;
- `SIZE_UNCHANGED` — trace size changes > 20% between consecutive frames
  while the pixel count stays within 5%.

All displacements are compared in rendered pixel space (the mapping scales
stage units). A target that is occluded simply has no pixels that frame —
absence is not an error. A target the trace calls invisible but the ID map
draws is a failure. The motion gate fails on any raw/corrected/displacement
violation or flag; an ID map with no targets at all also fails.

## Pen

`--got` frames have the pen layer, `--got-nopen` frames are the same frames
rendered without it. Pen pixels per frame = pixels whose RGB differs exactly
between the two renders. Per pen op on trace frame f:

- **line / dot**: some pixel within ±3 px of the op's midpoint (lines: mean
  of the endpoints; dot: the point) whose got colour is within `--tol` per
  channel of the op colour and which is *not* within that tolerance in the
  no-pen frame;
- **stamp**: pixels differing between the renders within ±8 px of the mapped
  stamp position at frame f, still differing at trace frame f+3 (same
  position, even if the stamping target moved); skipped without failure only
  when the trace ends before f+3;
- **clear**: pen pixel count at f must be at most 2% of the count at f-1;
  when f-1 had 0, f must be 0 too (the ratio uses a floor of 1). A clear as
  the very first trace frame is not checked.

Assumptions fixtures must respect: the midpoint/position must not be covered
by a sprite (pen renders under sprites), and a stamping target should move
away or not exactly re-cover its own imprint within 3 frames.

## Reports

JSON keys are stable across runs; non-finite values are `null`. Top level:
`tool`, `mode`, `frames`, mode-specific payload (`options`, `metrics`,
`aggregate` for compare; `targets`, `frames_detail` for motion; `pen_pixels`,
`ops`, `checked` for pen), then `note` (when truncated), `gates`
(`name`/`pass`/`detail`), `failures` (`frame`/`text`), `pass`. Markdown:
aggregate table, gate verdicts, then the failure list.

## Selftest

`s2l-verify selftest` builds six synthetic cases (PNGs + traces) under
`%TEMP%/s2l-verify-selftest-<pid>` and runs the same code paths as the CLI:

1. identical images → mae 0, pct_over_tol 0, gates pass;
2. gradient shifted 4 px → mae > 0 below the limit, pct_over_tol reported;
3. blank vs blank with `--expect-blank` passes; noisy vs blank fails;
4. all-black got vs detailed ref → not-blank fails (exit 1);
5. square moving 3 px/frame with matching ID maps passes; identical ID frames
   with a moving trace flag MOVES_INVISIBLY;
6. pen: stroke present passes; missing stroke and ineffective clear detected.

It prints one line per case and `selftest: N/6 passed`; exit 0 only when all
six pass. The scratch directory is left behind for inspection.

## Regression gates (calibrated 2026-12-21, alpha-era captures)

Per-project compare thresholds, calibrated from the 60-frame alpha-era
baselines at scale 1 (tol 32). Motion and pen run with their internal
gates. All four projects pass with OVERALL rc 0; selftest 6/6.

| project  | --mae-max | --tol-share-max | baseline mae | baseline over-tol |
|----------|-----------|-----------------|--------------|-------------------|
| blank    | 1.0       | 0.02            | 0.2011       | 0.30%             |
| game2048 | 0.5       | 0.005           | 0.0847       | 0.02%             |
| physics  | 3.0       | 0.05            | 1.2140       | 1.22%             |
| mast3d   | 1.0       | 0.02            | 0.3146       | 0.32%             |

Sweep shape (paths per run):

    scratchhost render <sb3> --trace <capture>/trace.jsonl --frames 60 \
        --scale 1 --ids --out <got>          # exit 3 on missing assets
    scratchhost render <sb3> --trace ... --no-pen --out <got-nopen>
    s2l-verify compare --ref <renamed-ref> --got <got> --frames 60 \
        --mae-max <t> --tol-share-max <s> --missing <got>/missing-assets.txt
    s2l-verify motion --trace ... --ids <got> --frames 60
    s2l-verify pen --trace ... --got <got> --got-nopen <got-nopen> --frames 60

Gate semantics locked here:

- compare `not-blank` skips frames the reference is also blank-like in, or
  whose coverage matches the reference within 0.01 (RGB555 bucket noise on
  sparse frames; real content gaps still fail). `--expect-blank` stays a
  synthetic-only assertion: real blank.sb3 is the default project (cat on
  white), not a white frame.
- motion gates: ID-map pixels on a trace-invisible target fail; trace-visible
  sprite targets are reported per frame (existence is a diagnostic — empty
  placeholder costumes draw nothing in scratch-vm too); raw centroid error
  gates at 150 px (gross misplacement; pixel precision lives in compare);
  MOVES_INVISIBLY and TELEPORT gate; offset-corrected and per-step
  displacement errors are diagnostics (costume flips and occlusion make
  centroid-vs-position inexact).
- pen gate: per-op expectations are alpha-aware (`got = a*colour +
  (1-a)*no-pen`), searched along the op extent with a fallback that accepts
  ink overpainted by later ops; ops fully offscreen are exempt (both
  renderers clip identically); ops cleared later in the same frame pass;
  clear leftover-ink gates only when the clear is the frame's last op; stamp
  persistence is a diagnostic (per-frame clears are normal Scratch
  behaviour).
- missing-assets: the renderer reports every unrasterisable costume/backdrop
  (stderr, missing-assets.txt, exit 3 unless --allow-missing) and compare
  gates on the file. Lines prefixed `error:` fail the gate; `warning:`
  (decoded but no visible pixels — legitimate for placeholder costumes) is
  reported without failing.
