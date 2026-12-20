# Host embedding contract

The host (window, renderer, audio, input, debug overlay, `.exe` packaging) links
the C Lua engine from `c/src` as a library. It does not modify the engine, the
translators, `stdlib/`, or the root build's existing targets.

## Build

The engine is built as a static library:

```sh
make -C c lib        # c/libslc.a (or slc.lib on Windows)
```

The host links `c/libslc.a` and includes `c/src/slc_api.h`.

## Lifecycle

```c
typedef struct SlcHost SlcHost;

/* Load a generated project directory (main.lua + project.lua + stdlib/).
   Returns NULL on error and writes a message to err. */
SlcHost *slc_host_open(const char *project_dir, char *err, size_t err_size);

/* Advance exactly one frame.  Returns 1 if a frame ran, 0 when no threads
   remain, -1 on a runtime error (err is filled). */
int slc_host_step(SlcHost *host, char *err, size_t err_size);

/* Per-frame snapshot as UTF-8 JSON, valid until the next step/free.
   Schema is the same record the trace emits:
   { frame, targets:[{name, clone, x, y, direction, size, visible, costume,
     volume, effects, variables, lists, say, pen_down}], timer, answer,
     mouse:{x,y,down}, clones, pen_count, pen_hash }
   plus optional "audio":[{asset, loops, action}] events for this frame. */
const char *slc_host_trace_json(SlcHost *host);

/* Stable frame index (0-based). */
int slc_host_frame(SlcHost *host);

/* Stop all scripts and release the VM. */
void slc_host_close(SlcHost *host);
```

`slc_host_step` is deterministic for a fixed seed and input table. The host may
call it at display refresh; it must not call it re-entrantly.

## Input

```c
/* Replace the input record used by the next frame.  Keys are Scratch key
   names ("space", "up arrow", "a"); mouse coordinates are Scratch stage
   coordinates.  click is a one-frame mouse-down. */
void slc_host_set_input(SlcHost *host, const SlcInput *input);
```

The input record is copied; the caller may free its strings after the call.

## Audio

The runtime calls `scratch.audio_backend(asset, loops)` when a sound starts.
The host installs a backend before the first step:

```c
void slc_host_set_audio(SlcHost *host,
                        void (*play)(void *user, const char *asset, int loops),
                        void *user);
```

The engine never opens an audio device itself. `asset` is the file name inside
the project's `assets/` directory. MP3 is timing-only; WAV is decoded by the
host (or by `stdlib/scratch/audio.lua` if the host prefers the OS player).

## Rendering

The host reads `slc_host_trace_json` for target state and renders costumes from
`<project_dir>/assets/`. Pen geometry is available only when the trace is
configured with `pen = "full"`; the default trace reports `pen_count` and
`pen_hash` only, to keep memory bounded on pen-heavy projects.

## Error handling

All functions are non-throwing. Errors are reported through `err` and a negative
return; the host may continue after a runtime error only by reopening the
project. The engine's `slc` CLI is a separate `main` and is not linked by the
host.
