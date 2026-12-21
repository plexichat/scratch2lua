# Host embedding contract

The host (window, renderer, audio, input, debug overlay, `.exe` packaging) links
the C Lua engine from `c/src` as a library. The authoritative header is
`c/src/host_engine.h` on `lua-rewrite`; `src/host/host_engine.h` on the host
branch mirrors it.

## Two consumption paths

- **Live path**: `s2l_host_frame(engine, s2l_frame*)` fills a C struct per
  frame. Nothing is serialised; variables and lists are borrowed pointer views.
- **Trace/replay path**: `s2l_host_snapshot(engine, &json, &len)` returns the
  same payload as one JSON object in `docs/SPEC.md` 4.1 form plus the host
  fields (pen ops with `a`, sounds, threads, say_kind).

## Surface

```c
S2LEngine *s2l_engine_open(const S2LEngineConfig *config,
                           char *err, size_t errlen);
void s2l_engine_close(S2LEngine *engine);
int  s2l_engine_step(S2LEngine *engine);          /* one scheduler pass */
int  s2l_host_frame(S2LEngine *engine, s2l_frame *frame);
int  s2l_host_snapshot(S2LEngine *engine,
                       const char **json, size_t *len);
int  s2l_host_input(S2LEngine *engine, const S2LInput *input);
const char *s2l_engine_error(S2LEngine *engine);
```

- `s2l_engine_open` loads the project through `main.lua`'s path logic using
  `fps`, `seed` and `project_dir` from the config. It executes no frames.
- `s2l_engine_step` advances exactly one frame (one scheduler pass). It returns
  the live thread count, `0` when every thread is finished, or `-1` on a Lua
  error.
- `s2l_host_frame` fills the borrowed-view payload; pointers stay valid until
  the next step or close.
- `s2l_host_input` sets keys held, mouse position/down, click and the
  ask-and-wait answer for the next step.

## Invariants

- The engine never reads the wall clock or OS input. Stepping is driven entirely
  from outside, so a windowed run and a headless run of the same input are
  identical frame for frame.
- Pen and sound events are order-stable within a frame; they are verified as
  pixels.
- Pen ops carry `a` (opacity 0..1); a dot at `color:0, size:1200, a:0` must not
  paint.
- The engine does not open an audio device. The host installs a backend and
  receives `sounds` events.
- `slc` is a separate `main` and is not linked by the host.

## Build

```sh
make -C c lib        # c/libslc.a (or slc.lib on Windows)
```

The host links `c/libslc.a` and includes `c/src/host_engine.h`.
