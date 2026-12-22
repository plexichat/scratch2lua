#include "bench_engine.h"

#include "lua.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#endif

double bench_now_ms(void)
{
#ifdef _WIN32
    static LARGE_INTEGER freq;
    static int have_freq = 0;
    LARGE_INTEGER counter;
    if (!have_freq) {
        QueryPerformanceFrequency(&freq);
        have_freq = 1;
    }
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
#endif
}

typedef struct engine_run {
    const char *project_dir;
    int frames;
    int warmup;
    int fencing;
    double work_time;
    bench_engine_result *out;
    VM *vm;
    const bench_engine_hooks *hooks;
    double step_start_ms;
    double warmup_ms;
} engine_run;

static engine_run *g_engine_run;

static int engine_warmup_done(lua_State *L, TValue *args, int nargs)
{
    (void)args;
    (void)nargs;
    engine_run *run = g_engine_run;
    if (run != NULL) {
        run->warmup_ms = bench_now_ms() - run->step_start_ms;
        if (run->hooks != NULL && run->hooks->after_warmup != NULL) {
            run->hooks->after_warmup(run->hooks->arg, L->vm);
        }
    }
    return 0;
}

/* Build "<dir>/stdlib/?.lua;<dir>/?/init.lua;<dir>/?.lua;" so require() finds
 * the project's own stdlib copy first, exactly as the generated main.lua does.
 * A project directory without its own stdlib/ copy (the blank fixture, for one)
 * falls back to the repository's stdlib. */
static char *project_path(const char *dir)
{
    size_t n = strlen(dir);
    size_t cap = n * 3 + 512;
    char *path = (char *)malloc(cap);
    if (path == NULL) {
        return NULL;
    }
    snprintf(path, cap, "%s/stdlib/?.lua;%s/?/init.lua;%s/?.lua;", dir, dir, dir);
#ifdef BENCH_STDLIB_DIR
    {
        size_t used = strlen(path);
        snprintf(path + used, cap - used, "%s/?.lua;%s/?/init.lua;", BENCH_STDLIB_DIR,
                 BENCH_STDLIB_DIR);
    }
#endif
    return path;
}

static int require_module(lua_State *L, const char *name, TValue *out, char *err, size_t errlen)
{
    VM *vm = L->vm;
    TValue require_fn = lua_get_global(L, "require");
    if (!ttisfunction(require_fn)) {
        snprintf(err, errlen, "engine: require is not available");
        return -1;
    }
    TValue arg = tv_str(ts_newz(vm, name));
    int base = L->tstop;
    if (lua_protected_call(L, require_fn, &arg, 1, base) != 0) {
        TValue e = L->errval;
        if (e.tt == TV_STR) {
            snprintf(err, errlen, "engine: require(\"%s\"): %s", name, vstr(e)->data);
        } else {
            snprintf(err, errlen, "engine: require(\"%s\") failed", name);
        }
        return -1;
    }
    if (L->tstop <= base) {
        snprintf(err, errlen, "engine: require(\"%s\") returned nothing", name);
        return -1;
    }
    *out = L->ts[base];
    L->tstop = base;
    return 0;
}

static int engine_entry(void *arg)
{
    engine_run *run = (engine_run *)arg;
    bench_engine_result *out = run->out;
    lua_State *L = run->vm->mainthread;
    VM *vm = run->vm;

    char *path = project_path(run->project_dir);
    if (path == NULL) {
        snprintf(out->err, sizeof(out->err), "engine: out of memory");
        out->error = -1;
        return 1;
    }
    TValue pkg = lua_get_global(L, "package");
    if (!ttistable(pkg)) {
        snprintf(out->err, sizeof(out->err), "engine: package table is missing");
        out->error = -1;
        free(path);
        return 1;
    }
    table_setstr(vm, vtable(pkg), "path", tv_str(ts_newz(vm, path)));
    free(path);

    double t0 = bench_now_ms();
    /* The stdlib reads its runtime options from this global when scratch.lua
     * loads, so install it before the require. Only fencing is exposed here;
     * everything else keeps the stdlib's defaults. */
    Table *engine_config = table_new(vm);
    table_setstr(vm, engine_config, "fencing", tv_bool(run->fencing));
    table_setstr(vm, engine_config, "work_time", tv_num(run->work_time));
    lua_set_global(L, "S2L_ENGINE_CONFIG", tv_table(engine_config));
    TValue scratch;
    if (require_module(L, "scratch", &scratch, out->err, sizeof(out->err)) != 0) {
        out->error = -1;
        return 1;
    }
    TValue project;
    if (require_module(L, "project", &project, out->err, sizeof(out->err)) != 0) {
        out->error = -1;
        return 1;
    }
    TValue step = table_getstr(vm, vtable(scratch), "step");
    if (!ttisfunction(step)) {
        snprintf(out->err, sizeof(out->err), "engine: scratch.step is not a function");
        out->error = -1;
        return 1;
    }
    TValue run_fn = table_getstr(vm, vtable(scratch), "run");
    if (!ttisfunction(run_fn)) {
        snprintf(out->err, sizeof(out->err), "engine: scratch.run is not a function");
        out->error = -1;
        return 1;
    }
    out->startup_ms = bench_now_ms() - t0;

    /* Drive the whole run through scratch.run(project, {frames = N}), the same
     * entry point the generated main.lua uses. With no trace option the stdlib
     * builds no per-frame snapshot, so this is the simulation cost alone; the
     * host's snapshot serialisation is a separate line item. */
    Table *options = table_new(vm);
    table_setstr(vm, options, "frames", tv_int(run->frames));
    if (run->warmup > 0) {
        table_setstr(vm, options, "warmup", tv_int(run->warmup));
        CClosure *cb = lua_new_cclosure(vm, engine_warmup_done, "warmup_done", 0);
        table_setstr(vm, options, "on_warmup", tv_cclosure(cb));
    }
    TValue args[2];
    args[0] = project;
    args[1] = tv_table(options);
    int base = L->tstop;
    if (run->hooks != NULL && run->hooks->before_step != NULL) {
        run->hooks->before_step(run->hooks->arg, vm);
    }
    g_engine_run = run;
    double s0 = bench_now_ms();
    run->step_start_ms = s0;
    run->warmup_ms = 0.0;
    int rc = lua_protected_call(L, run_fn, args, 2, base);
    g_engine_run = NULL;
    out->step_ms_total = bench_now_ms() - s0 - run->warmup_ms;
    if (run->hooks != NULL && run->hooks->after_step != NULL) {
        run->hooks->after_step(run->hooks->arg, vm);
    }
    if (rc != 0) {
        TValue e = L->errval;
        if (e.tt == TV_STR) {
            snprintf(out->err, sizeof(out->err), "engine: %s", vstr(e)->data);
        } else {
            snprintf(out->err, sizeof(out->err), "engine: run raised a non-string error");
        }
        out->error = -1;
        return 1;
    }
    L->tstop = base;
    out->frames = run->frames;
    return 0;
}

int bench_engine_run(const char *project_dir, int frames, bench_engine_result *out)
{
    return bench_engine_run_hooked(project_dir, frames, NULL, out);
}

int bench_engine_run_hooked(const char *project_dir, int frames,
                            const bench_engine_hooks *hooks, bench_engine_result *out)
{
    return bench_engine_run_opts(project_dir, frames, 0, 0, 0.0, hooks, out);
}

int bench_engine_run_opts(const char *project_dir, int frames, int fencing, int warmup,
                          double work_time, const bench_engine_hooks *hooks,
                          bench_engine_result *out)
{
    memset(out, 0, sizeof(*out));
    if (frames < 0) {
        snprintf(out->err, sizeof(out->err), "engine: frames must be >= 0");
        out->error = -1;
        return -1;
    }
    if (warmup < 0) {
        snprintf(out->err, sizeof(out->err), "engine: warmup must be >= 0");
        out->error = -1;
        return -1;
    }
    char *argv[1] = {(char *)"bench"};
    VM *vm = vm_new(1, argv);
    if (vm == NULL) {
        snprintf(out->err, sizeof(out->err), "engine: cannot create VM");
        out->error = -1;
        return -1;
    }
    lua_State *L = vm->mainthread;
    lua_open_base(L);
    lua_open_string(L);
    lua_open_table(L);
    lua_open_math(L);
    lua_open_os(L);
    lua_open_io(L);
    lua_open_coroutine(L);
    lua_open_package(L);

    engine_run run;
    memset(&run, 0, sizeof(run));
    run.project_dir = project_dir;
    run.frames = frames;
    run.warmup = warmup;
    run.fencing = fencing;
    run.work_time = work_time;
    run.out = out;
    run.vm = vm;
    run.hooks = hooks;
    lua_set_main_entry(vm, engine_entry, &run);
    lua_run_main(vm);
    fflush(stdout);
    fflush(stderr);
    vm_free(vm);
    return out->error;
}
