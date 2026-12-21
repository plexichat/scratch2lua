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
    bench_engine_result *out;
    VM *vm;
} engine_run;

/* Build "<dir>/stdlib/?.lua;<dir>/?/init.lua;<dir>/?.lua;" so require() finds
 * the project's own stdlib copy first, exactly as the generated main.lua does. */
static char *project_path(const char *dir)
{
    size_t n = strlen(dir);
    size_t cap = n * 3 + 64; /* three copies of dir plus the separators */
    char *path = (char *)malloc(cap);
    if (path == NULL) {
        return NULL;
    }
    snprintf(path, cap, "%s/stdlib/?.lua;%s/?/init.lua;%s/?.lua;", dir, dir, dir);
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
    out->startup_ms = bench_now_ms() - t0;

    for (int i = 0; i < run->frames; i++) {
        int base = L->tstop;
        double s0 = bench_now_ms();
        int rc = lua_protected_call(L, step, &project, 1, base);
        out->step_ms_total += bench_now_ms() - s0;
        if (rc != 0) {
            TValue e = L->errval;
            if (e.tt == TV_STR) {
                snprintf(out->err, sizeof(out->err), "engine: frame %d: %s", i, vstr(e)->data);
            } else {
                snprintf(out->err, sizeof(out->err), "engine: frame %d raised a non-string error", i);
            }
            out->error = -1;
            return 1;
        }
        L->tstop = base;
        out->frames = i + 1;
    }
    return 0;
}

int bench_engine_run(const char *project_dir, int frames, bench_engine_result *out)
{
    memset(out, 0, sizeof(*out));
    if (frames < 0) {
        snprintf(out->err, sizeof(out->err), "engine: frames must be >= 0");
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
    run.out = out;
    run.vm = vm;
    lua_set_main_entry(vm, engine_entry, &run);
    lua_run_main(vm);
    fflush(stdout);
    fflush(stderr);
    vm_free(vm);
    return out->error;
}
