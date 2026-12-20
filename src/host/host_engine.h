#ifndef HOST_ENGINE_H
#define HOST_ENGINE_H

/* The host's contract with the C Lua engine (slc), owned by the engine thread.
 * The host never simulates Scratch semantics itself: it asks the engine for a
 * frame and renders the frame. Anything the host needs that section 4.1 of
 * docs/SPEC.md does not carry is listed in the comment on s2l_host_snapshot.
 *
 * Build with -DS2L_HAVE_ENGINE=1 and link the engine to enable live play.
 * Without it the host still opens projects in replay mode (see --trace) and
 * reports "engine not linked" for live runs instead of pretending to run.
 */

#include <stddef.h>

typedef struct s2l_engine s2l_engine;

typedef struct s2l_input {
    const char *keys_down;   /* newline separated key names held this frame */
    int click;               /* a click happened this frame */
    int mouse_down;
    double mouse_x, mouse_y; /* stage coordinates */
    const char *answer;      /* answer to an ask-and-wait, or NULL */
} s2l_input;

typedef struct s2l_engine_config {
    int fps;
    unsigned seed;
    const char *project_dir; /* directory holding project.lua and stdlib/ */
    const char *main_lua;    /* entry point; NULL means <project_dir>/main.lua */
    int trace_pen;           /* include pen geometry in snapshots */
} s2l_engine_config;

/* Open a project. Returns NULL and fills err on failure.
 * Loading must execute the project file only; no frame may advance here. */
s2l_engine *s2l_engine_open(const s2l_engine_config *cfg, char *err, size_t errlen);
void s2l_engine_close(s2l_engine *engine);

/* Advance exactly one frame. Returns the number of live script threads after
 * the step, 0 when every thread has finished, or -1 on a Lua runtime error
 * (message via s2l_engine_error). */
int s2l_engine_step(s2l_engine *engine);

const char *s2l_engine_error(s2l_engine *engine);

/* The current frame snapshot as one JSON object, as specified by
 * docs/SPEC.md 4.1, plus these host fields so the window and the offscreen
 * renderer can draw everything the project produced:
 *
 *   "pen":   array of pen operations applied *during this frame*, in order:
 *            {"op":"line","x1":..,"y1":..,"x2":..,"y2":..,"color":N,"size":S}
 *            {"op":"dot","x":..,"y":..,"color":N,"size":S}
 *            {"op":"stamp","x":..,"y":..,"target":I,"costume":C,"size":P,"direction":D}
 *            {"op":"clear"}
 *   "sounds": array of {"asset":"<md5ext>","volume":V,"loops":N,"target":I}
 *   "threads": array of {"target":I,"script":"<name>","state":"running"|"waiting"|"done","line":N}
 *   "say_kind": "say"|"think" on each target that has a bubble.
 *
 * Within one frame both arrays are emitted in the order the project performed
 * the operations, and that order must be stable across runs of the same
 * inputs: the host rasterises pen ops in order and diffs the result against
 * reference frames, so reordering silently changes pixels.
 *
 * The pointer stays valid until the next step or close. Returns 0 on success. */
int s2l_host_snapshot(s2l_engine *engine, const char **json, size_t *len);

/* Input for the next step. The host calls this every frame; the engine must
 * not read wall-clock time or OS input itself, so a windowed run and a
 * headless run of the same inputs produce identical frames. */
void s2l_host_input(s2l_engine *engine, const s2l_input *input);

#endif
