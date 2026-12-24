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

#include "host_engine_internal.h"

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

char *dupz(const char *s)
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

void arena_reset(s2l_engine *e)
{
    for (arena_chunk *c = e->arena; c != NULL; c = c->next) {
        c->used = 0;
    }
    e->arena_cur = e->arena;
}

char *arena_put(s2l_engine *e, const char *s, size_t n)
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

void arena_free(s2l_engine *e)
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

char *arena_str(s2l_engine *e, const char *s)
{
    return arena_put(e, s, strlen(s));
}

/* ------------------------------------------------------------------ */
/* Table readers                                                       */
/* ------------------------------------------------------------------ */

double tbl_num(VM *vm, Table *t, const char *key, double def)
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

int tbl_bool(VM *vm, Table *t, const char *key, int def)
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

const char *tbl_str(VM *vm, Table *t, const char *key)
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

Table *tbl_table(VM *vm, Table *t, const char *key)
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

/* ------------------------------------------------------------------ */
/* Input                                                               */
/* ------------------------------------------------------------------ */

void update_inputs_table(s2l_engine *e, Table *inputs)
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
/* Monitors                                                            */
/* ------------------------------------------------------------------ */

/* The snapshot table stays alive in root.snapshot until the next step, so
 * every string borrowed here remains valid for the frame. */
int fill_monitors(s2l_engine *e, Table *snapshot)
{
    VM *vm = e->vm;
    Table *monitors = tbl_table(vm, snapshot, "monitors");
    int count = monitors != NULL ? table_len(monitors) : 0;
    if (grow_monitors(e, count) != 0) {
        return -1;
    }
    int total_items = 0;
    for (int i = 0; i < count; i++) {
        TValue mv = table_get(monitors, tv_int(i + 1));
        if (!ttistable(mv)) {
            continue;
        }
        Table *items = tbl_table(vm, vtable(mv), "items");
        if (items != NULL) {
            total_items += table_len(items);
        }
    }
    if (grow_monitor_items(e, total_items) != 0) {
        return -1;
    }
    int item_offset = 0;
    int made = 0;
    for (int i = 0; i < count; i++) {
        TValue mv = table_get(monitors, tv_int(i + 1));
        if (!ttistable(mv)) {
            continue;
        }
        Table *m = vtable(mv);
        s2l_monitor *dst = &e->monitors[made];
        memset(dst, 0, sizeof(*dst));
        dst->id = tbl_str(vm, m, "id");
        dst->opcode = tbl_str(vm, m, "opcode");
        dst->label = tbl_str(vm, m, "label");
        dst->sprite_name = tbl_str(vm, m, "sprite_name");
        dst->mode = tbl_str(vm, m, "mode");
        dst->category = (int)tbl_num(vm, m, "category", 0);
        dst->x = tbl_num(vm, m, "x", 0);
        dst->y = tbl_num(vm, m, "y", 0);
        dst->has_position = tbl_bool(vm, m, "has_position", 0);
        dst->visible = tbl_bool(vm, m, "visible", 1);
        dst->width = tbl_num(vm, m, "width", 0);
        dst->height = tbl_num(vm, m, "height", 0);
        dst->slider_min = tbl_num(vm, m, "slider_min", 0);
        dst->slider_max = tbl_num(vm, m, "slider_max", 100);
        dst->is_discrete = tbl_bool(vm, m, "is_discrete", 1);
        dst->value = tbl_str(vm, m, "value");
        Table *items = tbl_table(vm, m, "items");
        int n = items != NULL ? table_len(items) : 0;
        if (n > 0) {
            dst->items = e->monitor_items + item_offset;
            int at = 0;
            for (int k = 0; k < n; k++) {
                TValue iv = table_get(items, tv_int(k + 1));
                dst->items[at++] = ttisstring(iv) ? vstr(iv)->data : "";
            }
            dst->item_count = at;
            item_offset += at;
        }
        made++;
    }
    e->frame.monitor_count = made;
    e->frame.monitors = e->monitors;
    e->frame.question = tbl_str(vm, snapshot, "question");
    e->frame.question_in_bubble = tbl_bool(vm, snapshot, "question_in_bubble", 0);
    return 0;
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
    table_setstr(vm, options, "live", tv_bool(1));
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
    /* scratch.run returns the normalized project table that carries _rt;
     * scratch.step looks the runtime up there, so keep that table. */
    if (ttistable(L->ts[rbase])) {
        project = L->ts[rbase];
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
    free(e->monitors);
    free(e->monitor_items);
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
    int rc = run_op(e, OP_STEP);
    free(e->answer);
    e->answer = NULL;
    if (rc != 0) {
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
