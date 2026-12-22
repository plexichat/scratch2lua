#ifndef BENCH_ENGINE_H
#define BENCH_ENGINE_H

#include <stddef.h>

/* In-process engine step timing.
 *
 * The C Lua engine runs its entry point on a Windows fiber, so a run cannot be
 * stepped from outside: bench_engine_run() owns the whole loop and reports the
 * totals. Startup is the time from VM creation to the first frame being ready
 * (package.path setup, require("scratch"), require("project"), project
 * validation); step is the time spent inside scratch.step() only.
 *
 * The engine is driven through the same public Lua surface the host uses
 * (scratch.step), so the number is the interpreter's real per-frame cost with
 * the real stdlib. It does not include the host's snapshot serialisation. */

/* Monotonic wall clock in milliseconds, shared with the rest of the harness. */
double bench_now_ms(void);

typedef struct VM VM;

/* Instrumentation around the timed step loop. `before_step` runs on the
 * engine's own fiber immediately before scratch.run() is called and
 * `after_step` immediately after it returns, so a sampler can be armed for
 * exactly the frames being timed and disarmed before the VM is torn down.
 * Both may be NULL. */
typedef struct bench_engine_hooks {
    void (*before_step)(void *arg, VM *vm);
    void (*after_step)(void *arg, VM *vm);
    /* Called once after the warmup frames, before the timed frames begin. */
    void (*after_warmup)(void *arg, VM *vm);
    void *arg;
} bench_engine_hooks;

typedef struct bench_engine_result {
    int frames;            /* frames actually stepped */
    double startup_ms;     /* VM + require + project load */
    double step_ms_total; /* sum of scratch.step() calls, excluding warmup */
    int error;            /* 0 ok, -1 failed */
    char err[512];
} bench_engine_result;

/* Run `frames` frames of the project in `project_dir` (a decompiled project
 * directory holding project.lua, assets/ and stdlib/). Returns 0 on success,
 * -1 with out->err filled on failure. */
int bench_engine_run(const char *project_dir, int frames, bench_engine_result *out);

/* As bench_engine_run, with `hooks` called around the timed step loop. */
int bench_engine_run_hooked(const char *project_dir, int frames,
                            const bench_engine_hooks *hooks, bench_engine_result *out);

/* As bench_engine_run_hooked, with the runtime's fencing option and work-time
 * budget (fraction of the step interval; 0 disables) set before the stdlib
 * loads. `warmup` leading frames run before the timed frames and are excluded
 * from step_ms_total; hooks->after_warmup fires between the two. */
int bench_engine_run_opts(const char *project_dir, int frames, int fencing, int warmup,
                          double work_time, const bench_engine_hooks *hooks,
                          bench_engine_result *out);

#endif
