#ifndef BENCH_PROFILE_H
#define BENCH_PROFILE_H

/* Where the engine step goes.
 *
 * The engine is a register-bytecode VM in c/src driving stdlib/scratch.lua, so
 * "the interpreter" and "the project" are the same instruction stream and
 * cannot be separated by timing the C side alone. This workload samples the
 * VM's own call stack instead: a low-priority thread suspends the engine
 * thread on a fixed interval, walks L->vmframe, and records the innermost
 * Lua function, its source line, and whether the VM was inside a C function.
 * The result is a statistical profile of the step, attributed by file
 * (stdlib vs project), by function and by line.
 *
 * Sampling is statistical: percentages are unbiased but each row carries
 * roughly 1/sqrt(samples) of noise. The sampler perturbs the run it measures,
 * so the ms/frame column is derived from the step time measured in the same
 * run and the sampler's own cost is reported separately by bench engine. */

typedef struct bench_profile_opts {
    int frames;  /* frames per repeat */
    int repeat;  /* repeats, samples are pooled */
    int hz;      /* sampling frequency */
    int top;     /* rows in each ranked table */
    int dump;    /* print this many raw stacks before the tables */
    int json;
    int fencing; /* run the engine with clone fencing, as the host does */
    int warmup;  /* leading frames run before sampling starts */
    double work_time; /* per-frame work-time budget fraction; 0 disables */
} bench_profile_opts;

/* Profile `frames` frames of the project in `project_dir`. Returns 0 on
 * success, 1 on a failed run, 2 on a usage error. */
int bench_profile_run(const char *project_dir, const bench_profile_opts *opts);

#endif
