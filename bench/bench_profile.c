#include "bench_profile.h"

#include "bench_engine.h"
#include "lua.h"

#include <mmsystem.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Sample capture                                                            */
/* ------------------------------------------------------------------------- */

/* Deep enough for the stdlib's block helpers on top of a project script; the
 * physics project nests about a dozen frames. Truncation is counted. */
#define PROF_MAX_DEPTH 24
#define PROF_RING 16384

typedef struct prof_frame_rec {
    const char *chunk; /* Chunk->name, owned by the VM */
    const char *func;  /* Proto->name->data, owned by the VM */
    int line;
    int op; /* opcode at the frame's pc, -1 when unknown */
} prof_frame_rec;

typedef struct prof_sample_rec {
    unsigned char depth;
    unsigned char in_c;
    unsigned char is_main;
    unsigned char blocked_in_c;
    unsigned char call_setup;
    const char *cfunc; /* L->cfuncname while a C closure runs */
    prof_frame_rec frames[PROF_MAX_DEPTH];
} prof_sample_rec;

typedef struct prof_sampler {
    HANDLE thread;
    DWORD target_tid;
    volatile LONG running;
    volatile LONG active;
    volatile LONG head;
    volatile LONG dropped;
    volatile LONG truncated;
    VM *vm;
    prof_sample_rec *ring;
    int hz;
    /* Every Proto the VM has compiled, sorted. SuspendThread does not stop the
     * target synchronously, so a frame can be popped and its stack slot reused
     * between the suspend and the read; a frame whose proto is not in this set
     * is stale and the walk stops there instead of dereferencing it. */
    Proto **protos;
    int nprotos;
} prof_sampler;

static void prof_collect_protos(Proto *p, Proto ***out, int *n, int *cap)
{
    if (p == NULL) {
        return;
    }
    if (*n == *cap) {
        int next = *cap > 0 ? *cap * 2 : 256;
        Proto **grown = (Proto **)realloc(*out, sizeof(Proto *) * (size_t)next);
        if (grown == NULL) {
            return;
        }
        *out = grown;
        *cap = next;
    }
    (*out)[(*n)++] = p;
    for (int i = 0; i < p->nprotos; i++) {
        prof_collect_protos(p->protos[i], out, n, cap);
    }
}

static int prof_cmp_proto(const void *a, const void *b)
{
    uintptr_t x = (uintptr_t)*(const Proto *const *)a;
    uintptr_t y = (uintptr_t)*(const Proto *const *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static void prof_build_protos(prof_sampler *s, VM *vm)
{
    free(s->protos);
    s->protos = NULL;
    s->nprotos = 0;
    int cap = 0;
    for (GCObject *o = vm->all; o != NULL; o = o->gcnext) {
        if (o->gctype != GC_CHUNK) {
            continue;
        }
        prof_collect_protos(((Chunk *)o)->root, &s->protos, &s->nprotos, &cap);
    }
    if (s->nprotos > 1) {
        qsort(s->protos, (size_t)s->nprotos, sizeof(Proto *), prof_cmp_proto);
    }
}

static int prof_known_proto(const prof_sampler *s, const Proto *p)
{
    int lo = 0;
    int hi = s->nprotos - 1;
    uintptr_t key = (uintptr_t)p;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        uintptr_t v = (uintptr_t)s->protos[mid];
        if (v == key) {
            return 1;
        }
        if (v < key) {
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    return 0;
}

static void prof_capture(prof_sampler *s, HANDLE target)
{
    if (SuspendThread(target) == (DWORD)-1) {
        return;
    }
    VM *vm = s->vm;
    lua_State *L = vm != NULL ? vm->current : NULL;
    LONG head = s->head;
    if (head < PROF_RING) {
        prof_sample_rec *rec = &s->ring[head];
        rec->depth = 0;
        rec->in_c = 0;
        rec->is_main = 0;
        rec->blocked_in_c = 0;
        rec->call_setup = 0;
        rec->cfunc = NULL;
        if (L != NULL) {
            rec->is_main = (unsigned char)(L == vm->mainthread);
            if (L->cfuncname != NULL) {
                rec->in_c = 1;
                rec->cfunc = L->cfuncname;
            }
            int d = 0;
            for (VMFrame *f = L->vmframe; f != NULL; f = f->prev) {
                /* The chain is read from a thread that was just suspended, so
                 * a frame can be caught between its stack slot being reused and
                 * its fields being written. A real frame lives on its state's
                 * own C stack, its proto is a heap pointer, and that proto's
                 * chunk is a live GC chunk; anything else means the chain is
                 * not walkable and the sample stops here. */
                if (L->stack_low != NULL && L->stack_size > 0 &&
                    ((char *)f < L->stack_low ||
                     (char *)f >= L->stack_low + L->stack_size)) {
                    s->truncated++;
                    break;
                }
                if (f->proto == NULL || !prof_known_proto(s, f->proto)) {
                    s->truncated++;
                    break;
                }
                Chunk *chunk = f->proto->chunk;
                if (chunk == NULL) {
                    s->truncated++;
                    break;
                }
                if (d >= PROF_MAX_DEPTH) {
                    s->truncated++;
                    break;
                }
                rec->frames[d].chunk = chunk->name;
                rec->frames[d].func =
                    f->proto->name != NULL ? f->proto->name->data : NULL;
                rec->frames[d].line = 0;
                rec->frames[d].op = -1;
                if (f->proto->lines != NULL && f->proto->code != NULL && f->pc != NULL) {
                    long pc = (long)(f->pc - f->proto->code);
                    if (pc >= 0 && pc < f->proto->ncode) {
                        rec->frames[d].line = f->proto->lines[pc];
                        const Instr *ins = &f->proto->code[pc];
                        rec->frames[d].op = ins->op;
                        if (d == 0 &&
                            (ins->op == OP_CALL || ins->op == OP_TAILCALL ||
                             ins->op == OP_TFORCALL)) {
                            /* frame.pc is the instruction being executed, so a
                             * Lua frame sitting on a call opcode is blocked in
                             * its callee. Which callee decides the attribution:
                             * a C closure means the time is that C function's
                             * (cfuncname names it); a Lua closure means the
                             * sample landed in vm_run_closure's setup, which is
                             * the caller's call cost. Reading cfuncname alone
                             * would blame the nearest enclosing C function --
                             * pcall, for every custom block -- for all of it.
                             *
                             * The callee cannot be read from the register: a
                             * stack_grow inside the callee leaves the caller's
                             * frame.reg pointing at freed memory. Instead use
                             * the invariant that a frame's registers end exactly
                             * at L->stacktop while it runs, and that
                             * vm_run_closure has already moved stacktop onto the
                             * callee's registers by the time its frame is up. */
                            if (f->reg + f->nreg == L->stack + L->stacktop) {
                                rec->blocked_in_c = 1;
                            } else {
                                rec->call_setup = 1;
                            }
                        }
                    }
                }
                d++;
            }
            rec->depth = (unsigned char)d;
        }
        s->head = head + 1;
    } else {
        s->dropped++;
    }
    ResumeThread(target);
}

static DWORD WINAPI prof_thread_main(LPVOID arg)
{
    prof_sampler *s = (prof_sampler *)arg;
    HANDLE target = OpenThread(THREAD_SUSPEND_RESUME, FALSE, s->target_tid);
    if (target == NULL) {
        return 1;
    }
    timeBeginPeriod(1);
    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    double period = (double)freq.QuadPart / (double)(s->hz > 0 ? s->hz : 1000);
    LARGE_INTEGER next;
    QueryPerformanceCounter(&next);
    while (s->running) {
        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        double wait = (double)(next.QuadPart - now.QuadPart);
        if (wait <= 0.0) {
            next.QuadPart = now.QuadPart + (LONGLONG)period;
            if (s->active) {
                prof_capture(s, target);
            }
        } else if (wait > (double)freq.QuadPart / 1000.0) {
            Sleep(1);
        } else {
            Sleep(0);
        }
    }
    timeEndPeriod(1);
    CloseHandle(target);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Aggregation                                                               */
/* ------------------------------------------------------------------------- */

typedef struct prof_self_site {
    char *chunk;
    char *func;
    int line;
    long count;
} prof_self_site;

typedef struct prof_incl_site {
    char *chunk;
    char *func;
    long count;
} prof_incl_site;

typedef struct prof_table {
    prof_self_site *self;
    int nself, capself;
    int *self_slots;
    int nself_slots;

    prof_incl_site *incl;
    int nincl, capincl;
    int *incl_slots;
    int nincl_slots;

    long samples;
    long outside_step;
    long in_c;
    long call_setup;
} prof_table;

static char *prof_strdup(const char *s)
{
    if (s == NULL) {
        return NULL;
    }
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p != NULL) {
        memcpy(p, s, n);
    }
    return p;
}

/* "C:/x/stdlib/scratch/pen.lua" -> "stdlib/scratch/pen.lua";
 * "C:/x/out_physics/project.lua" -> "project.lua". */
static const char *prof_short_name(const char *path)
{
    if (path == NULL) {
        return "(unknown)";
    }
    const char *marker = NULL;
    for (const char *p = path; (p = strstr(p, "stdlib/")) != NULL; p++) {
        marker = p;
    }
    if (marker != NULL) {
        return marker;
    }
    const char *base = path;
    for (const char *p = path; *p != '\0'; p++) {
        if (*p == '/' || *p == '\\') {
            base = p + 1;
        }
    }
    return base;
}

static unsigned prof_hash(const char *chunk, const char *func, int line)
{
    unsigned h = 2166136261u;
    for (const char *p = chunk != NULL ? chunk : ""; *p != '\0'; p++) {
        h = (h ^ (unsigned char)*p) * 16777619u;
    }
    h = (h ^ 0xffu) * 16777619u;
    for (const char *p = func != NULL ? func : ""; *p != '\0'; p++) {
        h = (h ^ (unsigned char)*p) * 16777619u;
    }
    h = (h ^ (unsigned)line) * 16777619u;
    return h;
}

static int prof_same(const char *a, const char *b)
{
    if (a == NULL || b == NULL) {
        return a == b;
    }
    return strcmp(a, b) == 0;
}

static void prof_self_grow_slots(prof_table *t)
{
    int n = t->nself_slots > 0 ? t->nself_slots * 2 : 256;
    int *slots = (int *)calloc((size_t)n, sizeof(int));
    if (slots == NULL) {
        return;
    }
    for (int i = 0; i < t->nself; i++) {
        unsigned h = prof_hash(t->self[i].chunk, t->self[i].func, t->self[i].line);
        int s = (int)(h & (unsigned)(n - 1));
        while (slots[s] != 0) {
            s = (s + 1) & (n - 1);
        }
        slots[s] = i + 1;
    }
    free(t->self_slots);
    t->self_slots = slots;
    t->nself_slots = n;
}

static prof_self_site *prof_self_find(prof_table *t, const char *chunk, const char *func,
                                      int line)
{
    if (t->nself_slots == 0 || (t->nself + 1) * 2 > t->nself_slots) {
        prof_self_grow_slots(t);
        if (t->nself_slots == 0) {
            return NULL;
        }
    }
    unsigned h = prof_hash(chunk, func, line);
    int mask = t->nself_slots - 1;
    int s = (int)(h & (unsigned)mask);
    while (t->self_slots[s] != 0) {
        prof_self_site *site = &t->self[t->self_slots[s] - 1];
        if (site->line == line && prof_same(site->chunk, chunk) && prof_same(site->func, func)) {
            return site;
        }
        s = (s + 1) & mask;
    }
    if (t->nself == t->capself) {
        int cap = t->capself > 0 ? t->capself * 2 : 256;
        prof_self_site *grown = (prof_self_site *)realloc(t->self, sizeof(prof_self_site) * (size_t)cap);
        if (grown == NULL) {
            return NULL;
        }
        t->self = grown;
        t->capself = cap;
    }
    prof_self_site *site = &t->self[t->nself];
    site->chunk = prof_strdup(chunk);
    site->func = prof_strdup(func);
    site->line = line;
    site->count = 0;
    t->nself++;
    t->self_slots[s] = t->nself;
    return site;
}

static void prof_incl_grow_slots(prof_table *t)
{
    int n = t->nincl_slots > 0 ? t->nincl_slots * 2 : 256;
    int *slots = (int *)calloc((size_t)n, sizeof(int));
    if (slots == NULL) {
        return;
    }
    for (int i = 0; i < t->nincl; i++) {
        unsigned h = prof_hash(t->incl[i].chunk, t->incl[i].func, 0);
        int s = (int)(h & (unsigned)(n - 1));
        while (slots[s] != 0) {
            s = (s + 1) & (n - 1);
        }
        slots[s] = i + 1;
    }
    free(t->incl_slots);
    t->incl_slots = slots;
    t->nincl_slots = n;
}

static prof_incl_site *prof_incl_find(prof_table *t, const char *chunk, const char *func)
{
    if (t->nincl_slots == 0 || (t->nincl + 1) * 2 > t->nincl_slots) {
        prof_incl_grow_slots(t);
        if (t->nincl_slots == 0) {
            return NULL;
        }
    }
    unsigned h = prof_hash(chunk, func, 0);
    int mask = t->nincl_slots - 1;
    int s = (int)(h & (unsigned)mask);
    while (t->incl_slots[s] != 0) {
        prof_incl_site *site = &t->incl[t->incl_slots[s] - 1];
        if (prof_same(site->chunk, chunk) && prof_same(site->func, func)) {
            return site;
        }
        s = (s + 1) & mask;
    }
    if (t->nincl == t->capincl) {
        int cap = t->capincl > 0 ? t->capincl * 2 : 256;
        prof_incl_site *grown = (prof_incl_site *)realloc(t->incl, sizeof(prof_incl_site) * (size_t)cap);
        if (grown == NULL) {
            return NULL;
        }
        t->incl = grown;
        t->capincl = cap;
    }
    prof_incl_site *site = &t->incl[t->nincl];
    site->chunk = prof_strdup(chunk);
    site->func = prof_strdup(func);
    site->count = 0;
    t->nincl++;
    t->incl_slots[s] = t->nincl;
    return site;
}

static int prof_in_step(const prof_sample_rec *rec)
{
    /* The step loop runs on the main thread and calls into a coroutine per
     * script, so a sample taken inside a coroutine is always inside the step.
     * On the main thread the loop is the only place step_runtime is on the
     * stack; the one-off start_project before it is not. */
    if (!rec->is_main) {
        return 1;
    }
    for (int i = 0; i < rec->depth; i++) {
        if (rec->frames[i].func != NULL && strcmp(rec->frames[i].func, "step_runtime") == 0) {
            return 1;
        }
    }
    return 0;
}

static void prof_merge(prof_table *t, const prof_sample_rec *ring, long n)
{
    for (long i = 0; i < n; i++) {
        const prof_sample_rec *rec = &ring[i];
        t->samples++;
        if (!prof_in_step(rec)) {
            t->outside_step++;
        }
        if (rec->blocked_in_c) {
            t->in_c++;
            /* No C function is active here: the sample landed in call_c's
             * prologue or in the result-copying epilogue, which is the VM's
             * per-C-call overhead rather than any library function's. */
            prof_self_site *site = prof_self_find(t, "(c)", rec->cfunc != NULL ? rec->cfunc
                                                                              : "<call overhead>",
                                                  0);
            if (site != NULL) {
                site->count++;
            }
        } else if (rec->depth > 0) {
            if (rec->call_setup) {
                t->call_setup++;
            }
            const prof_frame_rec *top = &rec->frames[0];
            prof_self_site *site =
                prof_self_find(t, prof_short_name(top->chunk), top->func, top->line);
            if (site != NULL) {
                site->count++;
            }
        }
        for (int d = 0; d < rec->depth; d++) {
            int seen = 0;
            for (int e = 0; e < d; e++) {
                if (rec->frames[e].chunk == rec->frames[d].chunk &&
                    rec->frames[e].func == rec->frames[d].func) {
                    seen = 1;
                    break;
                }
            }
            if (seen) {
                continue;
            }
            prof_incl_site *site = prof_incl_find(t, prof_short_name(rec->frames[d].chunk),
                                                  rec->frames[d].func);
            if (site != NULL) {
                site->count++;
            }
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Reporting                                                                 */
/* ------------------------------------------------------------------------- */

static int prof_cmp_self(const void *a, const void *b)
{
    const prof_self_site *x = (const prof_self_site *)a;
    const prof_self_site *y = (const prof_self_site *)b;
    if (x->count != y->count) {
        return x->count < y->count ? 1 : -1;
    }
    return 0;
}

static int prof_cmp_incl(const void *a, const void *b)
{
    const prof_incl_site *x = (const prof_incl_site *)a;
    const prof_incl_site *y = (const prof_incl_site *)b;
    if (x->count != y->count) {
        return x->count < y->count ? 1 : -1;
    }
    return 0;
}

typedef struct prof_bucket {
    const char *label;
    long count;
} prof_bucket;

static const char *prof_file_bucket(const char *chunk)
{
    if (chunk == NULL) {
        return "(unknown)";
    }
    if (strcmp(chunk, "(c)") == 0) {
        return "C (engine + libs)";
    }
    /* Everything the decompiler emits for the project sits outside stdlib/:
     * project.lua, stage.lua, green_flag.lua, procedures_N.lua, sprites/. */
    if (strncmp(chunk, "stdlib/", 7) == 0) {
        return "stdlib Lua";
    }
    return "project Lua";
}

static void prof_report(const char *project_dir, const bench_profile_opts *opts,
                        const prof_table *t, double step_ms_per_frame, double hz)
{
    double total = t->samples > 0 ? (double)t->samples : 1.0;
    double ms = step_ms_per_frame;

    prof_bucket buckets[3] = {{"stdlib Lua", 0},
                              {"project Lua", 0},
                              {"C (engine + libs)", 0}};
    for (int i = 0; i < t->nself; i++) {
        const char *label = prof_file_bucket(t->self[i].chunk);
        for (int b = 0; b < 3; b++) {
            if (strcmp(buckets[b].label, label) == 0) {
                buckets[b].count += t->self[i].count;
                break;
            }
        }
    }

    prof_self_site *self_sorted = NULL;
    if (t->nself > 0) {
        self_sorted = (prof_self_site *)malloc(sizeof(prof_self_site) * (size_t)t->nself);
        if (self_sorted != NULL) {
            memcpy(self_sorted, t->self, sizeof(prof_self_site) * (size_t)t->nself);
            qsort(self_sorted, (size_t)t->nself, sizeof(prof_self_site), prof_cmp_self);
        }
    }
    prof_incl_site *incl_sorted = NULL;
    if (t->nincl > 0) {
        incl_sorted = (prof_incl_site *)malloc(sizeof(prof_incl_site) * (size_t)t->nincl);
        if (incl_sorted != NULL) {
            memcpy(incl_sorted, t->incl, sizeof(prof_incl_site) * (size_t)t->nincl);
            qsort(incl_sorted, (size_t)t->nincl, sizeof(prof_incl_site), prof_cmp_incl);
        }
    }

    if (opts->json) {
        printf("{\"workload\":\"profile\",\"project\":\"%s\",\"frames\":%d,\"repeat\":%d,"
               "\"samples\":%ld,\"hz\":%.1f,\"step_ms\":%.3f,\"by_file\":{",
               project_dir, opts->frames, opts->repeat, t->samples, hz, ms);
        for (int b = 0; b < 3; b++) {
            printf("%s\"%s\":%.2f", b > 0 ? "," : "", buckets[b].label,
                   (double)buckets[b].count / total * 100.0);
        }
        printf("},\"self\":[");
        int n = self_sorted != NULL ? t->nself : 0;
        for (int i = 0; i < n && i < opts->top; i++) {
            printf("%s{\"chunk\":\"%s\",\"func\":\"%s\",\"line\":%d,\"pct\":%.2f,\"ms\":%.3f}",
                   i > 0 ? "," : "", self_sorted[i].chunk != NULL ? self_sorted[i].chunk : "",
                   self_sorted[i].func != NULL ? self_sorted[i].func : "", self_sorted[i].line,
                   (double)self_sorted[i].count / total * 100.0,
                   (double)self_sorted[i].count / total * ms);
        }
        printf("],\"incl\":[");
        n = incl_sorted != NULL ? t->nincl : 0;
        for (int i = 0; i < n && i < opts->top; i++) {
            printf("%s{\"chunk\":\"%s\",\"func\":\"%s\",\"pct\":%.2f,\"ms\":%.3f}",
                   i > 0 ? "," : "", incl_sorted[i].chunk != NULL ? incl_sorted[i].chunk : "",
                   incl_sorted[i].func != NULL ? incl_sorted[i].func : "",
                   (double)incl_sorted[i].count / total * 100.0,
                   (double)incl_sorted[i].count / total * ms);
        }
        printf("]}\n");
        free(self_sorted);
        free(incl_sorted);
        return;
    }

    printf("bench profile: %s  %d frames x %d repeats\n", project_dir, opts->frames,
           opts->repeat);
    printf("samples %ld at %.0f Hz  step %.3f ms/frame (sampled run)\n", t->samples, hz, ms);
    printf("\nself time by file\n");
    for (int b = 0; b < 3; b++) {
        printf("  %-22s %6.2f%%  %6.3f ms/frame\n", buckets[b].label,
               (double)buckets[b].count / total * 100.0, (double)buckets[b].count / total * ms);
    }
    printf("  %-22s %6.2f%%  %6.3f ms/frame\n", "(outside step_runtime)",
           (double)t->outside_step / total * 100.0, (double)t->outside_step / total * ms);
    printf("  %-22s %6.2f%%  %6.3f ms/frame\n", "  of which Lua call setup",
           (double)t->call_setup / total * 100.0, (double)t->call_setup / total * ms);

    printf("\ntop self\n");
    printf("  %6s %9s  %s\n", "%", "ms/frame", "site");
    for (int i = 0; i < t->nself && i < opts->top; i++) {
        printf("  %6.2f %9.3f  %s:%d  %s\n", (double)self_sorted[i].count / total * 100.0,
               (double)self_sorted[i].count / total * ms,
               self_sorted[i].chunk != NULL ? self_sorted[i].chunk : "?",
               self_sorted[i].line, self_sorted[i].func != NULL ? self_sorted[i].func : "?");
    }

    printf("\ninclusive\n");
    printf("  %6s %9s  %s\n", "%", "ms/frame", "function");
    for (int i = 0; i < t->nincl && i < opts->top; i++) {
        printf("  %6.2f %9.3f  %s  %s\n", (double)incl_sorted[i].count / total * 100.0,
               (double)incl_sorted[i].count / total * ms,
               incl_sorted[i].chunk != NULL ? incl_sorted[i].chunk : "?",
               incl_sorted[i].func != NULL ? incl_sorted[i].func : "?");
    }
    free(self_sorted);
    free(incl_sorted);
}

/* ------------------------------------------------------------------------- */
/* Driver                                                                    */
/* ------------------------------------------------------------------------- */

typedef struct prof_run {
    prof_sampler sampler;
    prof_table *table;
    const bench_profile_opts *opts;
    int dumped;
    double hz;
} prof_run;

static void prof_before_step(void *arg, VM *vm)
{
    prof_run *run = (prof_run *)arg;
    prof_sampler *s = &run->sampler;
    s->vm = vm;
    s->target_tid = GetCurrentThreadId();
    s->head = 0;
    s->dropped = 0;
    s->truncated = 0;
    prof_build_protos(s, vm);
    s->running = 1;
    s->active = run->opts != NULL && run->opts->warmup > 0 ? 0 : 1;
    s->thread = CreateThread(NULL, 0, prof_thread_main, s, 0, NULL);
    if (s->thread != NULL) {
        SetThreadPriority(s->thread, THREAD_PRIORITY_LOWEST);
    }
}

static void prof_after_warmup(void *arg, VM *vm)
{
    (void)vm;
    prof_run *run = (prof_run *)arg;
    run->sampler.active = 1;
}

static void prof_after_step(void *arg, VM *vm)
{
    (void)vm;
    prof_run *run = (prof_run *)arg;
    prof_sampler *s = &run->sampler;
    s->active = 0;
    s->running = 0;
    if (s->thread != NULL) {
        WaitForSingleObject(s->thread, 5000);
        CloseHandle(s->thread);
        s->thread = NULL;
    }
    LONG n = s->head;
    if (n > PROF_RING) {
        n = PROF_RING;
    }
    if (run->opts != NULL && run->opts->dump > run->dumped) {
        for (LONG i = 0; i < n && run->dumped < run->opts->dump; i++, run->dumped++) {
            const prof_sample_rec *rec = &s->ring[i];
            printf("stack %d: %s%s\n", run->dumped,
                   rec->blocked_in_c ? "C:" : "",
                   rec->blocked_in_c && rec->cfunc != NULL ? rec->cfunc : "");
            for (int d = 0; d < rec->depth; d++) {
                printf("    %s:%d %s (op %d)\n", prof_short_name(rec->frames[d].chunk),
                       rec->frames[d].line,
                       rec->frames[d].func != NULL ? rec->frames[d].func : "?",
                       rec->frames[d].op);
            }
        }
    }
    prof_merge(run->table, s->ring, n);
    s->head = 0;
}

int bench_profile_run(const char *project_dir, const bench_profile_opts *opts)
{
    if (project_dir == NULL) {
        fprintf(stderr, "bench profile: need a project directory\n");
        return 2;
    }
    int frames = opts->frames > 0 ? opts->frames : 60;
    int repeat = opts->repeat > 0 ? opts->repeat : 1;
    int hz = opts->hz > 0 ? opts->hz : 1000;

    prof_run run;
    memset(&run, 0, sizeof(run));
    run.sampler.hz = hz;
    run.sampler.ring = (prof_sample_rec *)calloc(PROF_RING, sizeof(prof_sample_rec));
    if (run.sampler.ring == NULL) {
        fprintf(stderr, "bench profile: out of memory\n");
        return 1;
    }
    prof_table table;
    memset(&table, 0, sizeof(table));
    run.table = &table;
    run.opts = opts;

    bench_engine_hooks hooks;
    hooks.before_step = prof_before_step;
    hooks.after_step = prof_after_step;
    hooks.after_warmup = prof_after_warmup;
    hooks.arg = &run;

    double step_ms_total = 0.0;
    int stepped = 0;
    double wall_ms = 0.0;
    double *per_repeat = (double *)calloc((size_t)repeat, sizeof(double));
    for (int i = 0; i < repeat; i++) {
        bench_engine_result r;
        double t0 = bench_now_ms();
        if (bench_engine_run_opts(project_dir, frames, opts->fencing, opts->warmup, opts->work_time,
                                  &hooks, &r) != 0) {
            fprintf(stderr, "bench: %s\n", r.err);
            free(per_repeat);
            free(run.sampler.ring);
            return 1;
        }
        wall_ms += bench_now_ms() - t0;
        step_ms_total += r.step_ms_total;
        if (per_repeat != NULL && r.frames > 0) {
            per_repeat[i] = r.step_ms_total / (double)r.frames;
        }
        stepped += r.frames;
    }
    double step_ms_per_frame = stepped > 0 ? step_ms_total / (double)stepped : 0.0;
    double hz_actual = wall_ms > 0.0 ? (double)table.samples / (wall_ms / 1000.0) : 0.0;

    if (per_repeat != NULL && repeat > 1) {
        double lo = per_repeat[0], hi = per_repeat[0];
        for (int i = 1; i < repeat; i++) {
            if (per_repeat[i] < lo) lo = per_repeat[i];
            if (per_repeat[i] > hi) hi = per_repeat[i];
        }
        if (!opts->json) {
            printf("step over %d repeats: best %.3f ms/frame, worst %.3f, spread %.1f%%\n",
                   repeat, lo, hi, lo > 0.0 ? (hi - lo) / lo * 100.0 : 0.0);
        }
    }
    free(per_repeat);

    prof_report(project_dir, opts, &table, step_ms_per_frame, hz_actual);
    if (run.sampler.dropped > 0) {
        fprintf(stderr, "bench profile: %ld samples dropped (ring full)\n",
                (long)run.sampler.dropped);
    }
    if (run.sampler.truncated > 0) {
        fprintf(stderr, "bench profile: %ld stacks truncated at %d frames\n",
                (long)run.sampler.truncated, PROF_MAX_DEPTH);
    }

    for (int i = 0; i < table.nself; i++) {
        free(table.self[i].chunk);
        free(table.self[i].func);
    }
    for (int i = 0; i < table.nincl; i++) {
        free(table.incl[i].chunk);
        free(table.incl[i].func);
    }
    free(table.self);
    free(table.self_slots);
    free(table.incl);
    free(table.incl_slots);
    free(run.sampler.ring);
    return 0;
}
