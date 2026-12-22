/* Live-play bridge: the C Lua engine behind the host contract in
 * host_engine.h.
 *
 * The engine owns one VM and one project runtime.  `s2l_engine_open` loads
 * <project_dir>/project.lua, requires the stdlib and initialises the runtime
 * with `scratch.run(project, { frames = 0 })`, which starts the green-flag
 * hats without executing a frame.  Every `s2l_engine_step` then calls
 * `scratch.step(project)` exactly once and turns the returned snapshot into
 * the borrowed-view payload the host renders from.
 *
 * Nothing here reads the wall clock or OS input unless the opt-in work-time
 * budget is on (work_time > 0), which reads os.clock() to cap a frame's work.
 * The host feeds keys, mouse and ask-and-wait answers through `s2l_host_input`;
 * the engine copies them into the runtime's input table before the step, so a
 * windowed run and a headless run of the same input produce identical frames
 * while the budget is off.
 *
 * The VM runs each entry on its own fiber (lua_run_main), so a step is one
 * fiber switch in and out.  The Lua state, the project table and the runtime
 * live in the VM's globals and survive between steps.
 */

#include "lua.h"
#include "host_engine.h"

#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

static char *dupz(const char *s)
{
    if (s == NULL) {
        return NULL;
    }
    size_t n = strlen(s) + 1;
    char *copy = (char *)malloc(n);
    if (copy != NULL) {
        memcpy(copy, s, n);
    }
    return copy;
}

static int is_absolute(const char *p)
{
    if (p == NULL || *p == '\0') {
        return 0;
    }
#ifdef _WIN32
    if (p[0] == '/' || p[0] == '\\') {
        return 1;
    }
    if (((p[0] >= 'a' && p[0] <= 'z') || (p[0] >= 'A' && p[0] <= 'Z')) && p[1] == ':') {
        return 1;
    }
#else
    if (p[0] == '/') {
        return 1;
    }
#endif
    return 0;
}

static char *join_path(const char *dir, const char *name)
{
    if (name == NULL) {
        return NULL;
    }
    if (dir == NULL || *dir == '\0' || is_absolute(name)) {
        return dupz(name);
    }
    size_t a = strlen(dir);
    size_t b = strlen(name);
    int slash = dir[a - 1] == '/' || dir[a - 1] == '\\';
    char *p = (char *)malloc(a + b + 2);
    if (p == NULL) {
        return NULL;
    }
    memcpy(p, dir, a);
    if (!slash) {
        p[a++] = '/';
    }
    memcpy(p + a, name, b + 1);
    return p;
}

/* ------------------------------------------------------------------ */
/* Engine state                                                        */
/* ------------------------------------------------------------------ */

typedef struct pending_sound {
    char *asset;
    double volume;
    int loops;
    int target;
} pending_sound;

typedef struct thread_mark {
    int sequence;
    int target;
    char *script;
    int line;
} thread_mark;

enum { OP_NONE = 0, OP_OPEN, OP_STEP };

typedef struct arena_chunk {
    struct arena_chunk *next;
    size_t used;
    size_t cap;
    char data[];
} arena_chunk;

struct s2l_engine {
    VM *vm;
    lua_State *L;

    int fps;
    unsigned seed;
    int trace_pen;
    int trace_lists;
    int opened;
    int live;

    /* TurboWarp-compatible engine options.  The runtime exposes no knobs for
     * fencing, misc limits, stage size or interpolation yet, so these are
     * recorded here and applied by the runtime once it grows the options. */
    int fencing;
    int misc_limits;
    int max_clones;
    int turbo;
    int stage_width;
    int stage_height;
    int interpolation;
    double work_time;

    char error[1024];
    char op_error[1024];
    int op;
    int op_result;

    char *project_dir;
    char *main_lua;

    TValue root; /* __s2l_engine table: project, options, inputs, snapshot */

    /* input for the next step */
    char *keys;
    char *answer;
    char *username;
    int click;
    int mouse_down;
    double mouse_x;
    double mouse_y;

    /* payload */
    s2l_frame frame;
    s2l_target *targets;
    int target_cap;
    s2l_var *vars;
    int var_cap;
    s2l_var *lists;
    int list_cap;
    s2l_pen_op *pen_ops;
    int pen_cap;
    s2l_sound_event *sounds;
    int sound_cap;
    s2l_thread_info *threads;
    int thread_cap;

    /* ordered runtime targets, rebuilt each frame */
    TValue *ordered;
    int ordered_cap;
    int ordered_count_cached;

    /* formatted strings, valid until the next frame; chunked so growing the
     * arena never moves a string already handed out this frame */
    arena_chunk *arena;
    arena_chunk *arena_cur;

    /* snapshot JSON, built on demand by s2l_host_snapshot. */
    char *json;
    size_t json_len;
    size_t json_cap;
    int json_valid;

    /* pen bookkeeping */
    int pen_seen;
    long pen_count_seen;

    /* sounds captured during the step */
    pending_sound *pending;
    int pending_count;
    int pending_cap;

    /* threads seen last frame, for one frame of DONE */
    thread_mark *marks;
    int mark_count;
    int mark_cap;
};

static void set_error(s2l_engine *e, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(e->error, sizeof(e->error), fmt, ap);
    va_end(ap);
}

static void set_op_error(s2l_engine *e, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(e->op_error, sizeof(e->op_error), fmt, ap);
    va_end(ap);
}

static void set_error_from_errval(s2l_engine *e)
{
    TValue ev = e->L->errval;
    if (ttisstring(ev)) {
        set_op_error(e, "%s", vstr(ev)->data);
    } else {
        set_op_error(e, "(error object is a %s value)", v_typename(ev));
    }
}

/* ------------------------------------------------------------------ */
/* Arena                                                               */
/* ------------------------------------------------------------------ */

static void arena_reset(s2l_engine *e)
{
    for (arena_chunk *c = e->arena; c != NULL; c = c->next) {
        c->used = 0;
    }
    e->arena_cur = e->arena;
}

static char *arena_put(s2l_engine *e, const char *s, size_t n)
{
    size_t need = n + 1;
    arena_chunk *c = e->arena_cur;
    if (c == NULL || c->cap - c->used < need) {
        if (c != NULL && c->next != NULL && c->next->cap - c->next->used >= need) {
            c = c->next;
            e->arena_cur = c;
        } else {
            size_t cap = 65536;
            if (cap < need) {
                cap = need;
            }
            arena_chunk *fresh = (arena_chunk *)malloc(sizeof(arena_chunk) + cap);
            if (fresh == NULL) {
                return NULL;
            }
            fresh->next = c != NULL ? c->next : NULL;
            fresh->used = 0;
            fresh->cap = cap;
            if (c != NULL) {
                c->next = fresh;
            } else {
                e->arena = fresh;
            }
            c = fresh;
            e->arena_cur = c;
        }
    }
    char *p = c->data + c->used;
    if (n > 0) {
        memcpy(p, s, n);
    }
    p[n] = '\0';
    c->used += need;
    return p;
}

static void arena_free(s2l_engine *e)
{
    arena_chunk *c = e->arena;
    while (c != NULL) {
        arena_chunk *next = c->next;
        free(c);
        c = next;
    }
    e->arena = NULL;
    e->arena_cur = NULL;
}

static char *arena_str(s2l_engine *e, const char *s)
{
    return arena_put(e, s, strlen(s));
}

/* ------------------------------------------------------------------ */
/* JSON writer                                                         */
/* ------------------------------------------------------------------ */

static void jw_reserve(s2l_engine *e, size_t extra)
{
    if (e->json_len + extra + 1 <= e->json_cap) {
        return;
    }
    size_t cap = e->json_cap ? e->json_cap : 8192;
    while (cap < e->json_len + extra + 1) {
        cap *= 2;
    }
    char *grown = (char *)realloc(e->json, cap);
    if (grown == NULL) {
        return;
    }
    e->json = grown;
    e->json_cap = cap;
}

static void jw_put(s2l_engine *e, const char *s, size_t n)
{
    jw_reserve(e, n);
    if (e->json == NULL) {
        return;
    }
    memcpy(e->json + e->json_len, s, n);
    e->json_len += n;
    e->json[e->json_len] = '\0';
}

static void jw_cstr(s2l_engine *e, const char *s)
{
    jw_put(e, s, strlen(s));
}

static void jw_char(s2l_engine *e, char c)
{
    jw_put(e, &c, 1);
}

static void jw_escaped(s2l_engine *e, const char *s)
{
    if (s == NULL) {
        jw_cstr(e, "null");
        return;
    }
    jw_char(e, '"');
    for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
        switch (*p) {
        case '"':
            jw_cstr(e, "\\\"");
            break;
        case '\\':
            jw_cstr(e, "\\\\");
            break;
        case '\b':
            jw_cstr(e, "\\b");
            break;
        case '\f':
            jw_cstr(e, "\\f");
            break;
        case '\n':
            jw_cstr(e, "\\n");
            break;
        case '\r':
            jw_cstr(e, "\\r");
            break;
        case '\t':
            jw_cstr(e, "\\t");
            break;
        default:
            if (*p < 0x20) {
                char buf[8];
                snprintf(buf, sizeof(buf), "\\u%04x", (unsigned)*p);
                jw_cstr(e, buf);
            } else {
                jw_char(e, (char)*p);
            }
            break;
        }
    }
    jw_char(e, '"');
}

/* JavaScript's Number#toString, which is what the runtime's trace encoder
 * uses.  Matching it keeps live snapshots byte-comparable with recorded
 * traces. */
static void js_number(char *out, size_t cap, double value)
{
    if (isnan(value) || isinf(value)) {
        snprintf(out, cap, "null");
        return;
    }
    if (value == 0) {
        snprintf(out, cap, "0");
        return;
    }
    int negative = value < 0;
    double magnitude = fabs(value);
    char text[128];

    if (magnitude < 1e21 && magnitude == floor(magnitude)) {
        snprintf(text, sizeof(text), "%.0f", magnitude);
    } else {
        int found = 0;
        for (int p = 1; p <= 17; p++) {
            char candidate[64];
            snprintf(candidate, sizeof(candidate), "%.*g", p, magnitude);
            if (strtod(candidate, NULL) == magnitude) {
                snprintf(text, sizeof(text), "%s", candidate);
                found = 1;
                break;
            }
        }
        if (!found) {
            snprintf(text, sizeof(text), "%.17g", magnitude);
        }
        char *ep = strchr(text, 'e');
        if (ep == NULL) {
            ep = strchr(text, 'E');
        }
        if (ep != NULL) {
            char mantissa[64];
            size_t mlen = (size_t)(ep - text);
            if (mlen >= sizeof(mantissa)) {
                mlen = sizeof(mantissa) - 1;
            }
            memcpy(mantissa, text, mlen);
            mantissa[mlen] = '\0';
            int exponent = atoi(ep + 1);
            if (exponent >= -6 && exponent <= 20) {
                char digits[64];
                int di = 0;
                int intlen = 0;
                int seen_dot = 0;
                for (const char *p = mantissa; *p != '\0' && di < (int)sizeof(digits) - 1; p++) {
                    if (*p == '.') {
                        seen_dot = 1;
                        continue;
                    }
                    if (!seen_dot) {
                        intlen++;
                    }
                    digits[di++] = *p;
                }
                digits[di] = '\0';
                int point = intlen + exponent;
                char expanded[160];
                if (point <= 0) {
                    int zeros = -point;
                    if (zeros > 40) {
                        zeros = 40;
                    }
                    snprintf(expanded, sizeof(expanded), "0.%0*d%s", zeros, 0, digits);
                } else if (point >= di) {
                    int zeros = point - di;
                    if (zeros > 40) {
                        zeros = 40;
                    }
                    snprintf(expanded, sizeof(expanded), "%s%0*d", digits, zeros, 0);
                } else {
                    snprintf(expanded, sizeof(expanded), "%.*s.%s", point, digits, digits + point);
                }
                char *dot = strchr(expanded, '.');
                if (dot != NULL) {
                    char *end = expanded + strlen(expanded);
                    while (end > dot + 1 && end[-1] == '0') {
                        end--;
                    }
                    if (end == dot + 1) {
                        end = dot;
                    }
                    *end = '\0';
                }
                snprintf(text, sizeof(text), "%s", expanded);
            } else {
                char suffix[32];
                snprintf(suffix, sizeof(suffix), "e%c%d", exponent >= 0 ? '+' : '-',
                         abs(exponent));
                snprintf(text, sizeof(text), "%s%s", mantissa, suffix);
            }
        }
    }
    if (negative) {
        snprintf(out, cap, "-%s", text);
    } else {
        snprintf(out, cap, "%s", text);
    }
}

static void jw_number(s2l_engine *e, double value)
{
    char buf[192];
    js_number(buf, sizeof(buf), value);
    jw_cstr(e, buf);
}

static void jw_bool(s2l_engine *e, int value)
{
    jw_cstr(e, value ? "true" : "false");
}

/* ------------------------------------------------------------------ */
/* Table readers                                                       */
/* ------------------------------------------------------------------ */

static double tbl_num(VM *vm, Table *t, const char *key, double def)
{
    if (t == NULL) {
        return def;
    }
    TValue v = table_getstr(vm, t, key);
    if (ttisnum(v)) {
        return v.u.n;
    }
    if (ttisint(v)) {
        return (double)v.u.i;
    }
    return def;
}

static int tbl_bool(VM *vm, Table *t, const char *key, int def)
{
    if (t == NULL) {
        return def;
    }
    TValue v = table_getstr(vm, t, key);
    if (ttisbool(v)) {
        return v.u.b;
    }
    return def;
}

static const char *tbl_str(VM *vm, Table *t, const char *key)
{
    if (t == NULL) {
        return NULL;
    }
    TValue v = table_getstr(vm, t, key);
    if (ttisstring(v)) {
        return vstr(v)->data;
    }
    return NULL;
}

static Table *tbl_table(VM *vm, Table *t, const char *key)
{
    if (t == NULL) {
        return NULL;
    }
    TValue v = table_getstr(vm, t, key);
    if (ttistable(v)) {
        return vtable(v);
    }
    return NULL;
}

static int cmp_strings(const void *a, const void *b)
{
    const TString *sa = *(const TString *const *)a;
    const TString *sb = *(const TString *const *)b;
    return strcmp(sa->data, sb->data);
}

/* ------------------------------------------------------------------ */
/* Payload growth                                                      */
/* ------------------------------------------------------------------ */

static int grow_targets(s2l_engine *e, int need)
{
    if (need <= e->target_cap) {
        return 0;
    }
    int cap = e->target_cap ? e->target_cap : 8;
    while (cap < need) {
        cap *= 2;
    }
    s2l_target *grown = (s2l_target *)realloc(e->targets, (size_t)cap * sizeof(s2l_target));
    if (grown == NULL) {
        return -1;
    }
    e->targets = grown;
    e->target_cap = cap;
    return 0;
}

static int grow_vars(s2l_engine *e, int need)
{
    if (need <= e->var_cap) {
        return 0;
    }
    int cap = e->var_cap ? e->var_cap : 32;
    while (cap < need) {
        cap *= 2;
    }
    s2l_var *grown = (s2l_var *)realloc(e->vars, (size_t)cap * sizeof(s2l_var));
    if (grown == NULL) {
        return -1;
    }
    e->vars = grown;
    e->var_cap = cap;
    return 0;
}

static int grow_lists(s2l_engine *e, int need)
{
    if (need <= e->list_cap) {
        return 0;
    }
    int cap = e->list_cap ? e->list_cap : 16;
    while (cap < need) {
        cap *= 2;
    }
    s2l_var *grown = (s2l_var *)realloc(e->lists, (size_t)cap * sizeof(s2l_var));
    if (grown == NULL) {
        return -1;
    }
    e->lists = grown;
    e->list_cap = cap;
    return 0;
}

static int grow_pen(s2l_engine *e, int need)
{
    if (need <= e->pen_cap) {
        return 0;
    }
    int cap = e->pen_cap ? e->pen_cap : 64;
    while (cap < need) {
        cap *= 2;
    }
    s2l_pen_op *grown = (s2l_pen_op *)realloc(e->pen_ops, (size_t)cap * sizeof(s2l_pen_op));
    if (grown == NULL) {
        return -1;
    }
    e->pen_ops = grown;
    e->pen_cap = cap;
    return 0;
}

static int grow_sounds(s2l_engine *e, int need)
{
    if (need <= e->sound_cap) {
        return 0;
    }
    int cap = e->sound_cap ? e->sound_cap : 8;
    while (cap < need) {
        cap *= 2;
    }
    s2l_sound_event *grown = (s2l_sound_event *)realloc(e->sounds, (size_t)cap * sizeof(s2l_sound_event));
    if (grown == NULL) {
        return -1;
    }
    e->sounds = grown;
    e->sound_cap = cap;
    return 0;
}

static int grow_threads(s2l_engine *e, int need)
{
    if (need <= e->thread_cap) {
        return 0;
    }
    int cap = e->thread_cap ? e->thread_cap : 16;
    while (cap < need) {
        cap *= 2;
    }
    s2l_thread_info *grown = (s2l_thread_info *)realloc(e->threads, (size_t)cap * sizeof(s2l_thread_info));
    if (grown == NULL) {
        return -1;
    }
    e->threads = grown;
    e->thread_cap = cap;
    return 0;
}

static int grow_ordered(s2l_engine *e, int need)
{
    if (need <= e->ordered_cap) {
        return 0;
    }
    int cap = e->ordered_cap ? e->ordered_cap : 16;
    while (cap < need) {
        cap *= 2;
    }
    TValue *grown = (TValue *)realloc(e->ordered, (size_t)cap * sizeof(TValue));
    if (grown == NULL) {
        return -1;
    }
    e->ordered = grown;
    e->ordered_cap = cap;
    return 0;
}

static int grow_pending(s2l_engine *e, int need)
{
    if (need <= e->pending_cap) {
        return 0;
    }
    int cap = e->pending_cap ? e->pending_cap : 8;
    while (cap < need) {
        cap *= 2;
    }
    pending_sound *grown = (pending_sound *)realloc(e->pending, (size_t)cap * sizeof(pending_sound));
    if (grown == NULL) {
        return -1;
    }
    e->pending = grown;
    e->pending_cap = cap;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Ordered targets                                                     */
/* ------------------------------------------------------------------ */

static int target_order_cmp(s2l_engine *e, TValue a, TValue b)
{
    VM *vm = e->vm;
    Table *ta = vtable(a);
    Table *tb = vtable(b);
    double la = tbl_num(vm, ta, "layer_order", 0);
    double lb = tbl_num(vm, tb, "layer_order", 0);
    if (la < lb) {
        return -1;
    }
    if (la > lb) {
        return 1;
    }
    double ia = tbl_num(vm, ta, "index", 0);
    double ib = tbl_num(vm, tb, "index", 0);
    if (ia < ib) {
        return -1;
    }
    if (ia > ib) {
        return 1;
    }
    return 0;
}

static int clone_order_cmp(s2l_engine *e, TValue a, TValue b)
{
    VM *vm = e->vm;
    double sa = tbl_num(vm, vtable(a), "clone_sequence", 0);
    double sb = tbl_num(vm, vtable(b), "clone_sequence", 0);
    if (sa < sb) {
        return -1;
    }
    if (sa > sb) {
        return 1;
    }
    return 0;
}

static void sort_targets(s2l_engine *e, TValue *items, int count,
                         int (*cmp)(s2l_engine *, TValue, TValue))
{
    for (int i = 1; i < count; i++) {
        TValue key = items[i];
        int j = i - 1;
        while (j >= 0 && cmp(e, items[j], key) > 0) {
            items[j + 1] = items[j];
            j--;
        }
        items[j + 1] = key;
    }
}

/* Mirrors ordered_targets() in stdlib/scratch.lua: stage, then originals by
 * layer_order, then clones in creation order. */
static int build_ordered_targets(s2l_engine *e, Table *runtime)
{
    VM *vm = e->vm;
    Table *originals = tbl_table(vm, runtime, "originals");
    Table *clones = tbl_table(vm, runtime, "clones");
    int no = originals != NULL ? table_len(originals) : 0;
    int nc = clones != NULL ? table_len(clones) : 0;
    int total = 1 + no + nc;
    if (grow_ordered(e, total) != 0) {
        return -1;
    }
    int at = 0;
    TValue stage = table_getstr(vm, runtime, "stage");
    e->ordered[at++] = stage;
    for (int i = 0; i < no; i++) {
        e->ordered[at++] = table_get(originals, tv_int(i + 1));
    }
    sort_targets(e, e->ordered + 1, no, target_order_cmp);
    for (int i = 0; i < nc; i++) {
        e->ordered[at++] = table_get(clones, tv_int(i + 1));
    }
    sort_targets(e, e->ordered + 1 + no, nc, clone_order_cmp);
    return total;
}

static int ordered_index_of(s2l_engine *e, int count, Table *target)
{
    for (int i = 0; i < count; i++) {
        if (ttistable(e->ordered[i]) && vtable(e->ordered[i]) == target) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* Input                                                               */
/* ------------------------------------------------------------------ */

static void update_inputs_table(s2l_engine *e, Table *inputs)
{
    VM *vm = e->vm;
    lua_State *L = e->L;

    Table *keys = table_new(vm);
    int index = 0;
    if (e->keys != NULL) {
        const char *p = e->keys;
        while (*p != '\0') {
            const char *end = strchr(p, '\n');
            size_t n = end != NULL ? (size_t)(end - p) : strlen(p);
            if (n > 0) {
                index++;
                table_set(L, keys, tv_int(index), tv_str(ts_new(vm, p, n)));
            }
            if (end == NULL) {
                break;
            }
            p = end + 1;
        }
    }
    table_setstr(vm, inputs, "keys", tv_table(keys));
    table_setstr(vm, inputs, "mouse_x", tv_num(e->mouse_x));
    table_setstr(vm, inputs, "mouse_y", tv_num(e->mouse_y));
    table_setstr(vm, inputs, "mouse_down", tv_bool(e->mouse_down));
    table_setstr(vm, inputs, "click", tv_bool(e->click));
    if (e->answer != NULL) {
        table_setstr(vm, inputs, "answer", tv_str(ts_newz(vm, e->answer)));
    } else {
        table_setstr(vm, inputs, "answer", tv_nil());
    }
    if (e->username != NULL) {
        table_setstr(vm, inputs, "username", tv_str(ts_newz(vm, e->username)));
    } else {
        table_setstr(vm, inputs, "username", tv_nil());
    }
}

/* ------------------------------------------------------------------ */
/* Sound capture                                                       */
/* ------------------------------------------------------------------ */

static int audio_backend_cb(lua_State *L, TValue *args, int nargs)
{
    CClosure *self = L->cfunc;
    s2l_engine *e = self != NULL ? (s2l_engine *)(intptr_t)self->up[0].u.i : NULL;
    if (e == NULL || nargs < 1 || !ttisstring(args[0])) {
        return 0;
    }
    if (grow_pending(e, e->pending_count + 1) != 0) {
        return 0;
    }
    pending_sound *slot = &e->pending[e->pending_count];
    slot->asset = dupz(vstr(args[0])->data);
    /* Scratch sound blocks never loop on their own: both "play sound" and
     * "play sound until done" play once, and looping comes from scripts
     * re-triggering the block. The bool argument only selects whether the
     * caller waits for the sound, never whether it repeats. */
    slot->loops = 0;
    slot->volume = 100.0;
    slot->target = -1;

    /* The backend is called from inside the script's coroutine, so the
     * running state identifies the target that started the sound. */
    Table *root = vtable(e->root);
    Table *project = tbl_table(e->vm, root, "project");
    Table *runtime = tbl_table(e->vm, project, "_rt");
    Table *threads = tbl_table(e->vm, runtime, "threads");
    if (threads != NULL) {
        int ordered_count = build_ordered_targets(e, runtime);
        if (ordered_count < 0) {
            ordered_count = 0;
        }
        int count = table_len(threads);
        for (int i = 0; i < count; i++) {
            TValue thread = table_get(threads, tv_int(i + 1));
            if (!ttistable(thread)) {
                continue;
            }
            TValue co = table_getstr(e->vm, vtable(thread), "co");
            if (ttisthread(co) && vthread(co) == L) {
                TValue target = table_getstr(e->vm, vtable(thread), "target");
                if (ttistable(target)) {
                    int index = ordered_index_of(e, ordered_count, vtable(target));
                    slot->target = index;
                    slot->volume = tbl_num(e->vm, vtable(target), "volume", 100.0);
                }
                break;
            }
        }
    }
    e->pending_count++;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Open                                                                */
/* ------------------------------------------------------------------ */

static void prepend_package_path(s2l_engine *e, const char *dir)
{
    VM *vm = e->vm;
    lua_State *L = e->L;
    TValue pkg = lua_get_global(L, "package");
    if (!ttistable(pkg)) {
        return;
    }
    Table *t = vtable(pkg);
    TValue current = table_getstr(vm, t, "path");
    Buf b;
    buf_init(&b, vm);
    buf_addf(&b, "%s/stdlib/?.lua;%s/stdlib/?/init.lua;%s/?.lua;%s/?/init.lua;",
             dir, dir, dir, dir);
    if (ttisstring(current)) {
        buf_add(&b, vstr(current)->data, vstr(current)->len);
    }
    table_setstr(vm, t, "path", tv_str(buf_str(&b)));
    buf_free(&b);
}

static int engine_do_open(s2l_engine *e)
{
    VM *vm = e->vm;
    lua_State *L = e->L;
    char err[1024];

    prepend_package_path(e, e->project_dir);

    /* require("scratch") */
    TValue require = lua_get_global(L, "require");
    if (!ttisfunction(require)) {
        set_op_error(e, "the base library is missing require");
        return -1;
    }
    TValue name = tv_str(ts_newz(vm, "scratch"));
    int base = L->tstop;
    if (lua_protected_call(L, require, &name, 1, base) != 0) {
        set_error_from_errval(e);
        return -1;
    }
    TValue scratch = L->ts[base];
    if (!ttistable(scratch)) {
        set_op_error(e, "require('scratch') did not return a table");
        return -1;
    }

    /* project.lua */
    char *project_path = join_path(e->project_dir, "project.lua");
    if (project_path == NULL) {
        set_op_error(e, "out of memory");
        return -1;
    }
    TValue chunk;
    if (luaL_loadfilex(L, project_path, &chunk, err, sizeof(err)) != 0) {
        set_op_error(e, "%s", err);
        free(project_path);
        return -1;
    }
    free(project_path);
    int pbase = L->tstop;
    if (lua_protected_call(L, chunk, NULL, 0, pbase) != 0) {
        set_error_from_errval(e);
        return -1;
    }
    TValue project = L->ts[pbase];
    if (!ttistable(project)) {
        set_op_error(e, "project.lua did not return a project table");
        return -1;
    }

    /* options: no frames, fixed seed, trace shape for the snapshot */
    Table *options = table_new(vm);
    table_setstr(vm, options, "frames", tv_int(0));
    table_setstr(vm, options, "seed", tv_num((double)e->seed));
    Table *trace = table_new(vm);
    table_setstr(vm, trace, "lists", tv_bool(e->trace_lists));
    table_setstr(vm, options, "trace", tv_table(trace));
    if (e->trace_pen) {
        table_setstr(vm, options, "trace_pen", tv_str(ts_newz(vm, "full")));
    }
    Table *inputs = table_new(vm);
    table_setstr(vm, options, "inputs", tv_table(inputs));

    /* scratch.run(project, options) with frames = 0 initialises the runtime
     * and starts the green-flag hats without executing a frame. */
    TValue run = table_getstr(vm, vtable(scratch), "run");
    if (!ttisfunction(run)) {
        set_op_error(e, "scratch.run is missing");
        return -1;
    }
    TValue run_args[2];
    run_args[0] = project;
    run_args[1] = tv_table(options);
    int rbase = L->tstop;
    if (lua_protected_call(L, run, run_args, 2, rbase) != 0) {
        set_error_from_errval(e);
        return -1;
    }

    Table *root = table_new(vm);
    table_setstr(vm, root, "project", project);
    table_setstr(vm, root, "options", tv_table(options));
    table_setstr(vm, root, "inputs", tv_table(inputs));
    table_setstr(vm, root, "scratch", scratch);
    table_setstr(vm, root, "step", table_getstr(vm, vtable(scratch), "step"));
    lua_set_global(L, "__s2l_engine", tv_table(root));
    e->root = tv_table(root);

    CClosure *backend = lua_new_cclosure(vm, audio_backend_cb, "s2l_audio_backend", 1);
    backend->up[0] = tv_int((int64_t)(intptr_t)e);
    table_setstr(vm, vtable(scratch), "audio_backend", tv_cclosure(backend));

    lua_pop_to(L, base);
    e->opened = 1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Step                                                                */
/* ------------------------------------------------------------------ */

static int engine_do_step(s2l_engine *e)
{
    VM *vm = e->vm;
    lua_State *L = e->L;
    Table *root = vtable(e->root);
    Table *inputs = tbl_table(vm, root, "inputs");
    if (inputs != NULL) {
        update_inputs_table(e, inputs);
    }
    TValue step = table_getstr(vm, root, "step");
    TValue project = table_getstr(vm, root, "project");
    if (!ttisfunction(step) || !ttistable(project)) {
        set_op_error(e, "engine is not open");
        return -1;
    }
    int base = L->tstop;
    if (lua_protected_call(L, step, &project, 1, base) != 0) {
        set_error_from_errval(e);
        return -1;
    }
    TValue snapshot = L->ts[base];
    if (!ttistable(snapshot)) {
        set_op_error(e, "scratch.step did not return a snapshot table");
        return -1;
    }
    table_setstr(vm, root, "snapshot", snapshot);
    lua_pop_to(L, base);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Frame fill                                                          */
/* ------------------------------------------------------------------ */

/* The innermost frame that is not the stdlib: the line a debugger should
 * show for a suspended script.  lua_get_callline alone reports the yield
 * inside scratch.lua. */
static int project_line(lua_State *L)
{
#ifdef __wasm__
    /* A suspended thread's C stack belongs to the WebAssembly host runtime,
     * so the line was recorded when the thread last switched away. */
    if (!L->ismain && L->switch_line >= 0) {
        return L->switch_line;
    }
#endif
    int fallback = lua_get_callline(L);
    for (VMFrame *f = L->vmframe; f != NULL; f = f->prev) {
        if (f->chunk == NULL || f->chunk->name == NULL) {
            continue;
        }
        if (strstr(f->chunk->name, "scratch.lua") != NULL) {
            continue;
        }
        if (f->proto != NULL && f->proto->lines != NULL && f->proto->code != NULL) {
            int pc = (int)(f->pc - f->proto->code);
            if (pc >= 0 && pc < f->proto->ncode) {
                return f->proto->lines[pc];
            }
        }
        return fallback;
    }
    return fallback;
}

static const char *hat_description(s2l_engine *e, Table *hat)
{
    VM *vm = e->vm;
    const char *kind = tbl_str(vm, hat, "kind");
    if (kind == NULL) {
        return "script";
    }
    if (strcmp(kind, "green_flag") == 0) {
        return "when green flag clicked";
    }
    if (strcmp(kind, "this_sprite_clicked") == 0) {
        return "when this sprite clicked";
    }
    if (strcmp(kind, "stage_clicked") == 0) {
        return "when stage clicked";
    }
    if (strcmp(kind, "cloned") == 0) {
        return "when I start as a clone";
    }
    if (strcmp(kind, "key_pressed") == 0) {
        const char *key = tbl_str(vm, hat, "key");
        char buf[128];
        snprintf(buf, sizeof(buf), "when key pressed: %s", key != NULL ? key : "?");
        return arena_str(e, buf);
    }
    if (strcmp(kind, "broadcast") == 0) {
        const char *message = tbl_str(vm, hat, "message");
        char buf[256];
        snprintf(buf, sizeof(buf), "when I receive: %s", message != NULL ? message : "?");
        return arena_str(e, buf);
    }
    if (strcmp(kind, "backdrop_switches") == 0) {
        const char *backdrop = tbl_str(vm, hat, "backdrop");
        char buf[256];
        snprintf(buf, sizeof(buf), "when backdrop switches to: %s",
                 backdrop != NULL ? backdrop : "?");
        return arena_str(e, buf);
    }
    if (strcmp(kind, "greater_than") == 0) {
        const char *menu = tbl_str(vm, hat, "menu");
        double value = tbl_num(vm, hat, "value", 0);
        char buf[128];
        char number[64];
        js_number(number, sizeof(number), value);
        snprintf(buf, sizeof(buf), "when %s > %s", menu != NULL ? menu : "?", number);
        return arena_str(e, buf);
    }
    return kind;
}

static void fill_vars(s2l_engine *e, Table *map, s2l_var **out, int *out_count, int *offset)
{
    *out = NULL;
    *out_count = 0;
    if (map == NULL) {
        return;
    }
    int count = 0;
    TValue key = tv_nil();
    TValue outkey, outval;
    while (table_next(e->L, map, key, &outkey, &outval)) {
        if (ttisstring(outkey)) {
            count++;
        }
        key = outkey;
    }
    if (count == 0) {
        return;
    }
    TString **names = (TString **)malloc((size_t)count * sizeof(TString *));
    if (names == NULL) {
        return;
    }
    int at = 0;
    key = tv_nil();
    while (table_next(e->L, map, key, &outkey, &outval)) {
        if (ttisstring(outkey) && at < count) {
            names[at++] = vstr(outkey);
        }
        key = outkey;
    }
    qsort(names, (size_t)at, sizeof(TString *), cmp_strings);

    s2l_var *slice = e->vars + *offset;
    for (int i = 0; i < at; i++) {
        TValue value = table_get(map, tv_str(names[i]));
        s2l_var *var = &slice[i];
        var->name = names[i]->data;
        var->is_number = 0;
        var->number = 0;
        var->string = NULL;
        if (ttisnum(value)) {
            var->is_number = 1;
            var->number = value.u.n;
        } else if (ttisint(value)) {
            var->is_number = 1;
            var->number = (double)value.u.i;
        } else if (ttisstring(value)) {
            var->string = vstr(value)->data;
        } else if (ttisbool(value)) {
            var->string = value.u.b ? "true" : "false";
        }
    }
    free(names);
    *out = slice;
    *out_count = at;
    *offset += at;
}

static void fill_lists(s2l_engine *e, Table *map, s2l_var **out, int *out_count, int *offset)
{
    VM *vm = e->vm;
    *out = NULL;
    *out_count = 0;
    if (map == NULL) {
        return;
    }
    int count = 0;
    TValue key = tv_nil();
    TValue outkey, outval;
    while (table_next(e->L, map, key, &outkey, &outval)) {
        if (ttisstring(outkey)) {
            count++;
        }
        key = outkey;
    }
    if (count == 0) {
        return;
    }
    TString **names = (TString **)malloc((size_t)count * sizeof(TString *));
    if (names == NULL) {
        return;
    }
    int at = 0;
    key = tv_nil();
    while (table_next(e->L, map, key, &outkey, &outval)) {
        if (ttisstring(outkey) && at < count) {
            names[at++] = vstr(outkey);
        }
        key = outkey;
    }
    qsort(names, (size_t)at, sizeof(TString *), cmp_strings);

    s2l_var *slice = e->lists + *offset;
    for (int i = 0; i < at; i++) {
        TValue value = table_get(map, tv_str(names[i]));
        s2l_var *var = &slice[i];
        var->name = names[i]->data;
        var->is_number = 0;
        var->number = 0;
        var->string = NULL;
        if (!ttistable(value)) {
            continue;
        }
        Table *items = vtable(value);
        int n = table_len(items);
        Buf b;
        buf_init(&b, vm);
        for (int k = 1; k <= n; k++) {
            TValue item = table_get(items, tv_int(k));
            if (k > 1) {
                buf_add(&b, ", ", 2);
            }
            if (ttisstring(item)) {
                buf_add(&b, vstr(item)->data, vstr(item)->len);
            } else if (ttisnum(item) || ttisint(item)) {
                char number[192];
                js_number(number, sizeof(number), ttisnum(item) ? item.u.n : (double)item.u.i);
                buf_addz(&b, number);
            } else if (ttisbool(item)) {
                buf_addz(&b, item.u.b ? "true" : "false");
            }
        }
        var->string = arena_put(e, b.b != NULL ? b.b : "", b.len);
        buf_free(&b);
    }
    free(names);
    *out = slice;
    *out_count = at;
    *offset += at;
}

static int count_entries(s2l_engine *e, Table *map)
{
    if (map == NULL) {
        return 0;
    }
    int count = 0;
    TValue key = tv_nil();
    TValue outkey, outval;
    while (table_next(e->L, map, key, &outkey, &outval)) {
        if (ttisstring(outkey)) {
            count++;
        }
        key = outkey;
    }
    return count;
}

static int fill_targets(s2l_engine *e, Table *snapshot, Table *runtime)
{
    VM *vm = e->vm;
    Table *targets = tbl_table(vm, snapshot, "targets");
    int count = targets != NULL ? table_len(targets) : 0;
    if (grow_targets(e, count) != 0) {
        return -1;
    }
    int ordered_count = build_ordered_targets(e, runtime);
    if (ordered_count < 0) {
        return -1;
    }
    e->ordered_count_cached = ordered_count;

    int total_vars = 0;
    int total_lists = 0;
    for (int i = 0; i < count; i++) {
        TValue tv = table_get(targets, tv_int(i + 1));
        if (!ttistable(tv)) {
            continue;
        }
        Table *st = vtable(tv);
        total_vars += count_entries(e, tbl_table(vm, st, "variables"));
        if (e->trace_lists) {
            total_lists += count_entries(e, tbl_table(vm, st, "lists"));
        }
    }
    if (grow_vars(e, total_vars) != 0 || grow_lists(e, total_lists) != 0) {
        return -1;
    }

    int var_offset = 0;
    int list_offset = 0;
    for (int i = 0; i < count; i++) {
        TValue tv = table_get(targets, tv_int(i + 1));
        s2l_target *dst = &e->targets[i];
        memset(dst, 0, sizeof(*dst));
        if (!ttistable(tv)) {
            continue;
        }
        Table *st = vtable(tv);
        dst->name = tbl_str(vm, st, "name");
        dst->is_clone = tbl_bool(vm, st, "clone", 0);
        dst->x = tbl_num(vm, st, "x", 0);
        dst->y = tbl_num(vm, st, "y", 0);
        dst->direction = tbl_num(vm, st, "direction", 90);
        dst->size = tbl_num(vm, st, "size", 100);
        dst->visible = tbl_bool(vm, st, "visible", 1);
        dst->costume = (int)tbl_num(vm, st, "costume", 1);
        dst->volume = (int)tbl_num(vm, st, "volume", 100);
        dst->pen_down = tbl_bool(vm, st, "pen_down", 0);
        dst->say = tbl_str(vm, st, "say");

        Table *effects = tbl_table(vm, st, "effects");
        dst->ghost = tbl_num(vm, effects, "ghost", 0);
        dst->brightness = tbl_num(vm, effects, "brightness", 0);
        dst->saturation = tbl_num(vm, effects, "saturation", 0);
        dst->hue = tbl_num(vm, effects, "color", 0);
        dst->fisheye = tbl_num(vm, effects, "fisheye", 0);
        dst->whirl = tbl_num(vm, effects, "whirl", 0);
        dst->mosaic = tbl_num(vm, effects, "mosaic", 0);
        dst->pixelate = tbl_num(vm, effects, "pixelate", 0);
        /* The runtime's effect snapshot only carries non-zero effects, so a
         * set bit means "present and non-zero" here. */
        dst->effect_mask = 0;
        if (dst->ghost != 0) dst->effect_mask |= 1u << 0;
        if (dst->brightness != 0) dst->effect_mask |= 1u << 1;
        if (dst->saturation != 0) dst->effect_mask |= 1u << 2;
        if (dst->hue != 0) dst->effect_mask |= 1u << 3;
        if (dst->fisheye != 0) dst->effect_mask |= 1u << 4;
        if (dst->whirl != 0) dst->effect_mask |= 1u << 5;
        if (dst->mosaic != 0) dst->effect_mask |= 1u << 6;
        if (dst->pixelate != 0) dst->effect_mask |= 1u << 7;

        Table *rt = (i < ordered_count && ttistable(e->ordered[i])) ? vtable(e->ordered[i]) : NULL;
        const char *say_type = tbl_str(vm, rt, "say_type");
        if (dst->say == NULL) {
            dst->say_kind = S2L_SAY_NONE;
        } else if (say_type != NULL && strcmp(say_type, "think") == 0) {
            dst->say_kind = S2L_SAY_THINK;
        } else {
            dst->say_kind = S2L_SAY_SAY;
        }
        dst->layer_order = (int)tbl_num(vm, rt, "layer_order", 0);

        fill_vars(e, tbl_table(vm, st, "variables"), &dst->vars, &dst->var_count, &var_offset);
        if (e->trace_lists) {
            fill_lists(e, tbl_table(vm, st, "lists"), &dst->lists, &dst->list_count, &list_offset);
        } else {
            dst->lists = NULL;
            dst->list_count = 0;
        }
    }
    e->frame.target_count = count;
    e->frame.targets = e->targets;
    return 0;
}

static int find_stamp_target(s2l_engine *e, int ordered_count, double x, double y,
                             double direction, double size, int costume)
{
    VM *vm = e->vm;
    for (int i = 0; i < ordered_count; i++) {
        if (!ttistable(e->ordered[i])) {
            continue;
        }
        Table *t = vtable(e->ordered[i]);
        if (tbl_num(vm, t, "x", 0) != x || tbl_num(vm, t, "y", 0) != y) {
            continue;
        }
        if (tbl_num(vm, t, "direction", 90) != direction) {
            continue;
        }
        if (tbl_num(vm, t, "size", 100) != size) {
            continue;
        }
        if ((int)tbl_num(vm, t, "current_costume", 0) + 1 != costume) {
            continue;
        }
        return i;
    }
    return -1;
}

static int fill_pen(s2l_engine *e, Table *runtime)
{
    VM *vm = e->vm;
    Table *entries = tbl_table(vm, runtime, "pen_entries");
    int count = entries != NULL ? table_len(entries) : 0;
    long pen_count = (long)tbl_num(vm, runtime, "pen_count", 0);

    int op_count = 0;
    if (pen_count < e->pen_count_seen) {
        if (grow_pen(e, 1) != 0) {
            return -1;
        }
        s2l_pen_op *op = &e->pen_ops[0];
        memset(op, 0, sizeof(*op));
        op->op = S2L_PEN_CLEAR;
        op->target = -1;
        op_count = 1;
        e->pen_seen = 0;
    }
    e->pen_count_seen = pen_count;

    if (count < e->pen_seen) {
        e->pen_seen = 0;
    }
    int fresh = count - e->pen_seen;
    if (fresh > 0) {
        if (grow_pen(e, op_count + fresh) != 0) {
            return -1;
        }
        for (int i = 0; i < fresh; i++) {
            TValue ev = table_get(entries, tv_int(e->pen_seen + i + 1));
            if (!ttistable(ev)) {
                continue;
            }
            Table *entry = vtable(ev);
            s2l_pen_op *op = &e->pen_ops[op_count];
            memset(op, 0, sizeof(*op));
            op->target = -1;
            op->a = tbl_num(vm, entry, "a", 1.0);
            if (table_getstr(vm, entry, "x1").tt != TV_NIL) {
                op->op = S2L_PEN_LINE;
                op->x1 = tbl_num(vm, entry, "x1", 0);
                op->y1 = tbl_num(vm, entry, "y1", 0);
                op->x2 = tbl_num(vm, entry, "x2", 0);
                op->y2 = tbl_num(vm, entry, "y2", 0);
                op->color = (long)tbl_num(vm, entry, "color", 0);
                op->size = tbl_num(vm, entry, "size", 1);
            } else if (tbl_bool(vm, entry, "stamp", 0)) {
                op->op = S2L_PEN_STAMP;
                op->x = tbl_num(vm, entry, "x", 0);
                op->y = tbl_num(vm, entry, "y", 0);
                op->direction = tbl_num(vm, entry, "direction", 90);
                op->size = tbl_num(vm, entry, "size", 100);
                op->costume = (int)tbl_num(vm, entry, "costume", 1);
                op->target = find_stamp_target(e, e->ordered_count_cached, op->x, op->y,
                                               op->direction, op->size, op->costume);
            } else if (table_getstr(vm, entry, "text").tt != TV_NIL) {
                op->op = S2L_PEN_TEXT;
                op->text = tbl_str(vm, entry, "text");
                op->x = tbl_num(vm, entry, "x", 0);
                op->y = tbl_num(vm, entry, "y", 0);
                op->size = tbl_num(vm, entry, "size", 100);
            } else {
                op->op = S2L_PEN_DOT;
                op->x = tbl_num(vm, entry, "x", 0);
                op->y = tbl_num(vm, entry, "y", 0);
                op->color = (long)tbl_num(vm, entry, "color", 0);
                op->size = tbl_num(vm, entry, "size", 1);
            }
            op_count++;
        }
    }
    e->pen_seen = count;
    /* The trace path drops the frame's pen array in emit_frame once it is
     * emitted; the live path consumes the same array here, so it has to drop
     * it too or every frame replays the whole history. */
    table_setstr(vm, runtime, "pen_entries", tv_table(table_new(vm)));
    e->pen_seen = 0;
    e->frame.pen_op_count = op_count;
    e->frame.pen_ops = e->pen_ops;
    e->frame.pen_count = pen_count;
    e->frame.pen_hash = (long)tbl_num(vm, runtime, "pen_hash", 0);
    return 0;
}

static int fill_sounds(s2l_engine *e)
{
    int count = e->pending_count;
    if (grow_sounds(e, count) != 0) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        e->sounds[i].asset = e->pending[i].asset;
        e->sounds[i].volume = e->pending[i].volume;
        e->sounds[i].loops = e->pending[i].loops;
        e->sounds[i].target = e->pending[i].target;
    }
    e->frame.sound_count = count;
    e->frame.sounds = e->sounds;
    return 0;
}

static void free_marks(s2l_engine *e)
{
    for (int i = 0; i < e->mark_count; i++) {
        free(e->marks[i].script);
    }
    e->mark_count = 0;
}

static int mark_cap_ensure(s2l_engine *e, int need)
{
    if (need <= e->mark_cap) {
        return 0;
    }
    int cap = e->mark_cap ? e->mark_cap : 16;
    while (cap < need) {
        cap *= 2;
    }
    thread_mark *grown = (thread_mark *)realloc(e->marks, (size_t)cap * sizeof(thread_mark));
    if (grown == NULL) {
        return -1;
    }
    e->marks = grown;
    e->mark_cap = cap;
    return 0;
}

static int fill_threads(s2l_engine *e, Table *runtime)
{
    VM *vm = e->vm;
    Table *threads = tbl_table(vm, runtime, "threads");
    int count = threads != NULL ? table_len(threads) : 0;
    int ordered_count = e->ordered_count_cached;

    /* One frame of DONE for threads that finished during this step. */
    int done = 0;
    for (int i = 0; i < e->mark_count; i++) {
        int found = 0;
        for (int j = 0; j < count; j++) {
            TValue tv = table_get(threads, tv_int(j + 1));
            if (ttistable(tv) && (int)tbl_num(vm, vtable(tv), "sequence", 0) == e->marks[i].sequence) {
                found = 1;
                break;
            }
        }
        if (!found) {
            done++;
        }
    }

    if (grow_threads(e, count + done) != 0) {
        return -1;
    }
    int at = 0;
    for (int i = 0; i < count; i++) {
        TValue tv = table_get(threads, tv_int(i + 1));
        if (!ttistable(tv)) {
            continue;
        }
        Table *thread = vtable(tv);
        s2l_thread_info *dst = &e->threads[at];
        memset(dst, 0, sizeof(*dst));
        TValue target = table_getstr(vm, thread, "target");
        dst->target = ttistable(target) ? ordered_index_of(e, ordered_count, vtable(target)) : -1;
        dst->script = hat_description(e, tbl_table(vm, thread, "hat"));
        dst->state = tbl_bool(vm, thread, "frame_waiting", 0) ? S2L_THREAD_WAITING : S2L_THREAD_RUNNING;
        TValue co = table_getstr(vm, thread, "co");
        dst->line = ttisthread(co) ? project_line(vthread(co)) : -1;
        dst->warp = tbl_num(vm, thread, "warp_depth", 0) > 0 ? 1 : 0;
        at++;
    }
    for (int i = 0; i < e->mark_count; i++) {
        int found = 0;
        for (int j = 0; j < count; j++) {
            TValue tv = table_get(threads, tv_int(j + 1));
            if (ttistable(tv) && (int)tbl_num(vm, vtable(tv), "sequence", 0) == e->marks[i].sequence) {
                found = 1;
                break;
            }
        }
        if (found) {
            continue;
        }
        s2l_thread_info *dst = &e->threads[at];
        memset(dst, 0, sizeof(*dst));
        dst->target = e->marks[i].target;
        dst->script = arena_str(e, e->marks[i].script != NULL ? e->marks[i].script : "script");
        dst->state = S2L_THREAD_DONE;
        dst->line = e->marks[i].line;
        at++;
    }

    /* Remember this frame's live threads for the next DONE pass. */
    free_marks(e);
    if (mark_cap_ensure(e, count) != 0) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        TValue tv = table_get(threads, tv_int(i + 1));
        if (!ttistable(tv)) {
            continue;
        }
        Table *thread = vtable(tv);
        thread_mark *mark = &e->marks[e->mark_count++];
        mark->sequence = (int)tbl_num(vm, thread, "sequence", 0);
        TValue target = table_getstr(vm, thread, "target");
        mark->target = ttistable(target) ? ordered_index_of(e, ordered_count, vtable(target)) : -1;
        mark->script = dupz(hat_description(e, tbl_table(vm, thread, "hat")));
        TValue co = table_getstr(vm, thread, "co");
        mark->line = ttisthread(co) ? project_line(vthread(co)) : -1;
    }

    e->frame.thread_count = at;
    e->frame.threads = e->threads;
    e->live = count;
    return 0;
}

static void build_json(s2l_engine *e)
{
    e->json_len = 0;
    jw_reserve(e, 256);
    if (e->json == NULL) {
        return;
    }
    e->json[0] = '\0';

    jw_cstr(e, "{\"frame\":");
    jw_number(e, (double)e->frame.frame);
    jw_cstr(e, ",\"targets\":[");
    for (int i = 0; i < e->frame.target_count; i++) {
        s2l_target *t = &e->targets[i];
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"name\":");
        jw_escaped(e, t->name);
        jw_cstr(e, ",\"clone\":");
        jw_bool(e, t->is_clone);
        jw_cstr(e, ",\"x\":");
        jw_number(e, t->x);
        jw_cstr(e, ",\"y\":");
        jw_number(e, t->y);
        jw_cstr(e, ",\"direction\":");
        jw_number(e, t->direction);
        jw_cstr(e, ",\"size\":");
        jw_number(e, t->size);
        jw_cstr(e, ",\"visible\":");
        jw_bool(e, t->visible);
        jw_cstr(e, ",\"costume\":");
        jw_number(e, (double)t->costume);
        jw_cstr(e, ",\"volume\":");
        jw_number(e, (double)t->volume);
        jw_cstr(e, ",\"effects\":{");
        int first = 1;
        if (t->ghost != 0) {
            jw_cstr(e, "\"ghost\":");
            jw_number(e, t->ghost);
            first = 0;
        }
        if (t->brightness != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"brightness\":");
            jw_number(e, t->brightness);
            first = 0;
        }
        if (t->hue != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"color\":");
            jw_number(e, t->hue);
            first = 0;
        }
        if (t->fisheye != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"fisheye\":");
            jw_number(e, t->fisheye);
            first = 0;
        }
        if (t->whirl != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"whirl\":");
            jw_number(e, t->whirl);
            first = 0;
        }
        if (t->mosaic != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"mosaic\":");
            jw_number(e, t->mosaic);
            first = 0;
        }
        if (t->pixelate != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"pixelate\":");
            jw_number(e, t->pixelate);
        }
        jw_cstr(e, "},\"variables\":{");
        for (int v = 0; v < t->var_count; v++) {
            if (v > 0) {
                jw_char(e, ',');
            }
            jw_escaped(e, t->vars[v].name);
            jw_char(e, ':');
            if (t->vars[v].is_number) {
                jw_number(e, t->vars[v].number);
            } else {
                jw_escaped(e, t->vars[v].string);
            }
        }
        jw_cstr(e, "}");
        if (e->trace_lists) {
            jw_cstr(e, ",\"lists\":{");
            for (int l = 0; l < t->list_count; l++) {
                if (l > 0) {
                    jw_char(e, ',');
                }
                jw_escaped(e, t->lists[l].name);
                jw_char(e, ':');
                jw_escaped(e, t->lists[l].string);
            }
            jw_cstr(e, "}");
        }
        jw_cstr(e, ",\"say\":");
        jw_escaped(e, t->say);
        jw_cstr(e, ",\"say_kind\":");
        jw_escaped(e, t->say_kind == S2L_SAY_THINK ? "think"
                      : (t->say_kind == S2L_SAY_SAY ? "say" : "none"));
        jw_cstr(e, ",\"pen_down\":");
        jw_bool(e, t->pen_down);
        jw_char(e, '}');
    }
    jw_cstr(e, "],\"timer\":");
    jw_number(e, e->frame.timer);
    jw_cstr(e, ",\"answer\":");
    jw_escaped(e, e->frame.answer);
    jw_cstr(e, ",\"mouse\":{\"x\":");
    jw_number(e, e->frame.mouse_x);
    jw_cstr(e, ",\"y\":");
    jw_number(e, e->frame.mouse_y);
    jw_cstr(e, ",\"down\":");
    jw_bool(e, e->frame.mouse_down);
    jw_cstr(e, "},\"clones\":");
    jw_number(e, (double)e->frame.clone_count);
    jw_cstr(e, ",\"pen_count\":");
    jw_number(e, (double)e->frame.pen_count);
    jw_cstr(e, ",\"pen_hash\":");
    jw_number(e, (double)e->frame.pen_hash);
    if (e->trace_pen) {
        jw_cstr(e, ",\"pen\":[");
        for (int i = 0; i < e->frame.pen_op_count; i++) {
            s2l_pen_op *op = &e->pen_ops[i];
            if (i > 0) {
                jw_char(e, ',');
            }
            switch (op->op) {
            case S2L_PEN_LINE:
                jw_cstr(e, "{\"op\":\"line\",\"x1\":");
                jw_number(e, op->x1);
                jw_cstr(e, ",\"y1\":");
                jw_number(e, op->y1);
                jw_cstr(e, ",\"x2\":");
                jw_number(e, op->x2);
                jw_cstr(e, ",\"y2\":");
                jw_number(e, op->y2);
                jw_cstr(e, ",\"color\":");
                jw_number(e, (double)op->color);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_DOT:
                jw_cstr(e, "{\"op\":\"dot\",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"color\":");
                jw_number(e, (double)op->color);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_STAMP:
                jw_cstr(e, "{\"op\":\"stamp\",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"direction\":");
                jw_number(e, op->direction);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"costume\":");
                jw_number(e, (double)op->costume);
                jw_cstr(e, ",\"target\":");
                jw_number(e, (double)op->target);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_TEXT:
                jw_cstr(e, "{\"op\":\"text\",\"text\":");
                jw_escaped(e, op->text);
                jw_cstr(e, ",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_CLEAR:
            default:
                jw_cstr(e, "{\"op\":\"clear\"}");
                break;
            }
        }
        jw_char(e, ']');
    }
    jw_cstr(e, ",\"sounds\":[");
    for (int i = 0; i < e->frame.sound_count; i++) {
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"asset\":");
        jw_escaped(e, e->sounds[i].asset);
        jw_cstr(e, ",\"volume\":");
        jw_number(e, e->sounds[i].volume);
        jw_cstr(e, ",\"loops\":");
        jw_number(e, (double)e->sounds[i].loops);
        jw_cstr(e, ",\"target\":");
        jw_number(e, (double)e->sounds[i].target);
        jw_char(e, '}');
    }
    jw_cstr(e, "],\"threads\":[");
    for (int i = 0; i < e->frame.thread_count; i++) {
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"target\":");
        if (e->threads[i].target >= 0 && e->threads[i].target < e->frame.target_count) {
            jw_escaped(e, e->targets[e->threads[i].target].name);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"script\":");
        jw_escaped(e, e->threads[i].script);
        jw_cstr(e, ",\"state\":");
        jw_escaped(e, e->threads[i].state == S2L_THREAD_WAITING ? "waiting"
                      : (e->threads[i].state == S2L_THREAD_DONE ? "done" : "running"));
        jw_cstr(e, ",\"line\":");
        jw_number(e, (double)e->threads[i].line);
        jw_char(e, '}');
    }
    jw_cstr(e, "]}");
}

static int fill_frame(s2l_engine *e)
{
    VM *vm = e->vm;
    Table *root = vtable(e->root);
    TValue snapv = table_getstr(vm, root, "snapshot");
    if (!ttistable(snapv)) {
        return -1;
    }
    Table *snapshot = vtable(snapv);
    Table *project = tbl_table(vm, root, "project");
    Table *runtime = tbl_table(vm, project, "_rt");
    if (runtime == NULL) {
        return -1;
    }

    arena_reset(e);

    e->frame.frame = (int)tbl_num(vm, snapshot, "frame", 0);
    e->frame.timer = tbl_num(vm, snapshot, "timer", 0);
    e->frame.clone_count = (int)tbl_num(vm, snapshot, "clones", 0);
    e->frame.answer = tbl_str(vm, snapshot, "answer");
    Table *mouse = tbl_table(vm, snapshot, "mouse");
    e->frame.mouse_x = tbl_num(vm, mouse, "x", 0);
    e->frame.mouse_y = tbl_num(vm, mouse, "y", 0);
    e->frame.mouse_down = tbl_bool(vm, mouse, "down", 0);

    if (fill_targets(e, snapshot, runtime) != 0) {
        return -1;
    }
    if (fill_pen(e, runtime) != 0) {
        return -1;
    }
    if (fill_sounds(e) != 0) {
        return -1;
    }
    if (fill_threads(e, runtime) != 0) {
        return -1;
    }
    /* The frame payload is what live play reads. The JSON rendering of it is
     * only wanted by s2l_host_snapshot, so it is built there on demand rather
     * than on every step. */
    e->json_valid = 0;
    return 0;
}

/* ------------------------------------------------------------------ */
/* VM entry                                                            */
/* ------------------------------------------------------------------ */

static int engine_entry(void *arg)
{
    s2l_engine *e = (s2l_engine *)arg;
    switch (e->op) {
    case OP_OPEN:
        e->op_result = engine_do_open(e);
        break;
    case OP_STEP:
        e->op_result = engine_do_step(e);
        break;
    default:
        e->op_result = 0;
        break;
    }
    return e->op_result;
}

static int run_op(s2l_engine *e, int op)
{
    e->op = op;
    e->op_result = -1;
    e->op_error[0] = '\0';
    lua_run_main(e->vm);
    e->op = OP_NONE;
    if (e->op_result != 0) {
        if (e->op_error[0] == '\0') {
            set_error_from_errval(e);
        }
        set_error(e, "%s", e->op_error[0] != '\0' ? e->op_error : "engine error");
        return -1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Public surface                                                      */
/* ------------------------------------------------------------------ */

s2l_engine *s2l_engine_open(const s2l_engine_config *cfg, char *err, size_t errlen)
{
    if (cfg == NULL || cfg->project_dir == NULL || cfg->project_dir[0] == '\0') {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "engine needs a project directory");
        }
        return NULL;
    }
    s2l_engine *e = (s2l_engine *)calloc(1, sizeof(s2l_engine));
    if (e == NULL) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory");
        }
        return NULL;
    }
    e->fps = cfg->fps > 0 ? cfg->fps : 30;
    e->seed = cfg->seed;
    e->trace_pen = cfg->trace_pen;
    e->trace_lists = cfg->trace_lists;
    e->fencing = cfg->fencing;
    e->misc_limits = cfg->misc_limits;
    e->max_clones = cfg->max_clones;
    e->turbo = cfg->turbo;
    e->stage_width = cfg->stage_width > 0 ? cfg->stage_width : 480;
    e->stage_height = cfg->stage_height > 0 ? cfg->stage_height : 360;
    e->interpolation = cfg->interpolation;
    e->work_time = cfg->work_time > 0.0 ? cfg->work_time : 0.0;
    e->project_dir = dupz(cfg->project_dir);
    e->main_lua = cfg->main_lua != NULL ? dupz(cfg->main_lua) : NULL;
    e->frame.frame = -1;

    e->vm = vm_new(0, NULL);
    e->L = e->vm->mainthread;
    lua_open_base(e->L);
    lua_open_string(e->L);
    lua_open_table(e->L);
    lua_open_math(e->L);
    lua_open_os(e->L);
    lua_open_io(e->L);
    lua_open_coroutine(e->L);
    lua_open_package(e->L);
    lua_set_main_entry(e->vm, engine_entry, e);

    /* The stdlib reads its runtime options from this global when scratch.lua
     * loads, so it must exist before main.lua runs. Zero-valued fields fall
     * back to the stdlib's defaults (max_clones 0 -> 300 and so on). */
    Table *engine_config = table_new(e->vm);
    table_setstr(e->vm, engine_config, "fencing", tv_bool(e->fencing));
    table_setstr(e->vm, engine_config, "misc_limits", tv_bool(e->misc_limits));
    table_setstr(e->vm, engine_config, "max_clones", tv_int(e->max_clones));
    table_setstr(e->vm, engine_config, "turbo", tv_bool(e->turbo));
    table_setstr(e->vm, engine_config, "stage_width", tv_int(e->stage_width));
    table_setstr(e->vm, engine_config, "stage_height", tv_int(e->stage_height));
    table_setstr(e->vm, engine_config, "interpolation", tv_bool(e->interpolation));
    table_setstr(e->vm, engine_config, "work_time", tv_num(e->work_time));
    lua_set_global(e->L, "S2L_ENGINE_CONFIG", tv_table(engine_config));

    if (run_op(e, OP_OPEN) != 0) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s", e->error);
        }
        s2l_engine_close(e);
        return NULL;
    }
    return e;
}

void s2l_engine_close(s2l_engine *e)
{
    if (e == NULL) {
        return;
    }
    free_marks(e);
    for (int i = 0; i < e->pending_count; i++) {
        free(e->pending[i].asset);
    }
    free(e->pending);
    free(e->targets);
    free(e->vars);
    free(e->lists);
    free(e->pen_ops);
    free(e->sounds);
    free(e->threads);
    free(e->ordered);
    arena_free(e);
    free(e->json);
    free(e->marks);
    free(e->keys);
    free(e->answer);
    free(e->username);
    free(e->project_dir);
    free(e->main_lua);
    if (e->vm != NULL) {
        vm_free(e->vm);
    }
    free(e);
}

int s2l_engine_step(s2l_engine *e)
{
    if (e == NULL || !e->opened) {
        return -1;
    }
    for (int i = 0; i < e->pending_count; i++) {
        free(e->pending[i].asset);
    }
    e->pending_count = 0;
    if (run_op(e, OP_STEP) != 0) {
        return -1;
    }
    if (fill_frame(e) != 0) {
        set_error(e, "engine could not read the frame payload");
        return -1;
    }
    return e->live;
}

const char *s2l_engine_error(s2l_engine *e)
{
    if (e == NULL) {
        return "engine is not open";
    }
    return e->error;
}

int s2l_host_frame(s2l_engine *e, s2l_frame *frame)
{
    if (e == NULL || frame == NULL || !e->opened) {
        return -1;
    }
    *frame = e->frame;
    return 0;
}

int s2l_host_snapshot(s2l_engine *e, const char **json, size_t *len)
{
    if (e == NULL || json == NULL || len == NULL) {
        return -1;
    }
    if (!e->json_valid) {
        build_json(e);
        e->json_valid = 1;
    }
    if (e->json == NULL) {
        return -1;
    }
    *json = e->json;
    *len = e->json_len;
    return 0;
}

void s2l_host_input(s2l_engine *e, const s2l_input *input)
{
    if (e == NULL) {
        return;
    }
    if (input == NULL) {
        free(e->keys);
        e->keys = NULL;
        free(e->answer);
        e->answer = NULL;
        free(e->username);
        e->username = NULL;
        e->click = 0;
        e->mouse_down = 0;
        return;
    }
    free(e->keys);
    e->keys = dupz(input->keys_down);
    free(e->answer);
    e->answer = dupz(input->answer);
    free(e->username);
    e->username = dupz(input->username);
    e->click = input->click;
    e->mouse_down = input->mouse_down;
    e->mouse_x = input->mouse_x;
    e->mouse_y = input->mouse_y;
}
