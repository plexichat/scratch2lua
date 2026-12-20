# Host embedding contract

The host (window, renderer, audio, input, debug overlay, `.exe` packaging) links
the C Lua engine from `c/src` as a library. The authoritative header is
`src/host/host_engine.h` on the host branch (`feat/c-host`); this document
records the surface the engine must provide.

## Surface

```c
S2LEngine *s2l_engine_open(const S2LEngineConfig *config,
                           char *err, size_t errlen);
int  s2l_engine_step(S2LEngine *engine);          /* one scheduler pass */
int  s2l_host_snapshot(S2LEngine *engine,
                       const char **json, size_t *len);
int  s2l_host_input(S2LEngine *engine, const S2LInput *input);
void s2l_engine_close(S2LEngine *engine);
```

- `s2l_engine_open` loads the project through `main.lua`'s path logic using
  `fps`, `seed` and `project_dir` from the config. It executes no frames.
- `s2l_engine_step` advances exactly one frame (one scheduler pass). It returns
  the live thread count, `0` when every thread is finished, or `-1` on a Lua
  error.
- `s2l_host_snapshot` returns the current frame as one JSON object in
  `docs/SPEC.md` 4.1 form, plus per-frame:
  - `pen`: ordered `line`/`dot`/`stamp`/`clear` ops with geometry and colour;
  - `sounds`: ordered events with `md5ext`, `volume`, `loops`;
  - `threads`: `target`, `script`, `running`/`waiting`/`done`;
  - `say_kind` per bubble.
- `s2l_host_input` sets keys held, mouse position/down, click and the
  ask-and-wait answer for the next step.

## Invariants

- The engine never reads the wall clock or OS input. Stepping is driven entirely
  from outside, so a windowed run and a headless run of the same input are
  identical frame for frame.
- Pen and sound events are order-stable within a frame; they are verified as
  pixels.
- The engine does not open an audio device. The host installs a backend and
  receives `sounds` events.
- `slc` is a separate `main` and is not linked by the host.

## Build

```sh
make -C c lib        # c/libslc.a (or slc.lib on Windows)
```

The host links `c/libslc.a` and includes `src/host/host_engine.h`.
