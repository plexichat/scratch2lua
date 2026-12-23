/* Live-play bridge backed by stock Lua 5.4.
 *
 * Implements the host contract in c/src/host_engine.h on top of the stock
 * Lua 5.4 C API (vendored under c/vendor/lua54).  The Lua side is unchanged:
 * s2l_engine_open requires the project's stdlib, loads project.lua and calls
 * scratch.run(project, { frames = 0 }); every s2l_engine_step calls
 * scratch.step(project) once and turns the returned snapshot table into the
 * borrowed-view payload the host renders from.
 */

#include "host_engine_lua54.h"

#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

char *s2l_l54_dupz(const char *s)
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
        return s2l_l54_dupz(name);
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

void s2l_l54_set_error(s2l_engine *e, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(e->error, sizeof(e->error), fmt, ap);
    va_end(ap);
}

void s2l_l54_set_op_error(s2l_engine *e, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(e->op_error, sizeof(e->op_error), fmt, ap);
    va_end(ap);
}

const char *s2l_l54_error_from_stack(s2l_engine *e, lua_State *L, int idx)
{
    idx = lua_absindex(L, idx);
    const char *msg;
    if (lua_type(L, idx) == LUA_TSTRING) {
        msg = lua_tostring(L, idx);
        s2l_l54_set_op_error(e, "%s", msg);
    } else {
        msg = luaL_typename(L, idx);
        s2l_l54_set_op_error(e, "(error object is a %s value)", msg);
    }
    return msg;
}

/* ------------------------------------------------------------------ */
/* Table readers                                                       */
/* ------------------------------------------------------------------ */

void s2l_l54_push_root(s2l_engine *e)
{
    lua_rawgeti(e->L, LUA_REGISTRYINDEX, e->root_ref);
}

int s2l_l54_push_table_field(lua_State *L, int idx, const char *key)
{
    idx = lua_absindex(L, idx);
    if (idx <= 0 || !lua_istable(L, idx)) {
        return 0;
    }
    lua_getfield(L, idx, key);
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        return 0;
    }
    return 1;
}

double s2l_l54_tbl_num(lua_State *L, int idx, const char *key, double def)
{
    idx = lua_absindex(L, idx);
    if (idx <= 0 || !lua_istable(L, idx)) {
        return def;
    }
    lua_getfield(L, idx, key);
    double out = def;
    if (lua_type(L, -1) == LUA_TNUMBER) {
        out = (double)lua_tonumber(L, -1);
    }
    lua_pop(L, 1);
    return out;
}

int s2l_l54_tbl_bool(lua_State *L, int idx, const char *key, int def)
{
    idx = lua_absindex(L, idx);
    if (idx <= 0 || !lua_istable(L, idx)) {
        return def;
    }
    lua_getfield(L, idx, key);
    int out = def;
    if (lua_type(L, -1) == LUA_TBOOLEAN) {
        out = lua_toboolean(L, -1);
    }
    lua_pop(L, 1);
    return out;
}

const char *s2l_l54_tbl_str(lua_State *L, int idx, const char *key)
{
    idx = lua_absindex(L, idx);
    if (idx <= 0 || !lua_istable(L, idx)) {
        return NULL;
    }
    lua_getfield(L, idx, key);
    const char *out = NULL;
    if (lua_type(L, -1) == LUA_TSTRING) {
        out = lua_tostring(L, -1);
    }
    lua_pop(L, 1);
    return out;
}

int s2l_l54_tbl_is_set(lua_State *L, int idx, const char *key)
{
    idx = lua_absindex(L, idx);
    if (idx <= 0 || !lua_istable(L, idx)) {
        return 0;
    }
    lua_getfield(L, idx, key);
    int set = !lua_isnil(L, -1);
    lua_pop(L, 1);
    return set;
}

/* ------------------------------------------------------------------ */
/* Payload growth                                                      */
/* ------------------------------------------------------------------ */

int s2l_l54_grow_pending(s2l_engine *e, int need)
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

static int grow_ordered(s2l_engine *e, int need)
{
    if (need <= e->ordered_cap) {
        return 0;
    }
    int cap = e->ordered_cap ? e->ordered_cap : 16;
    while (cap < need) {
        cap *= 2;
    }
    int *grown = (int *)realloc(e->ordered, (size_t)cap * sizeof(int));
    if (grown == NULL) {
        return -1;
    }
    e->ordered = grown;
    e->ordered_cap = cap;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Ordered targets                                                     */
/* ------------------------------------------------------------------ */

static void free_ordered_refs(s2l_engine *e)
{
    if (e->ordered == NULL) {
        return;
    }
    for (int i = 0; i < e->ordered_count_cached; i++) {
        if (e->ordered[i] != LUA_NOREF) {
            luaL_unref(e->L, LUA_REGISTRYINDEX, e->ordered[i]);
        }
    }
    e->ordered_count_cached = 0;
}

static int ref_top(lua_State *L)
{
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        return LUA_NOREF;
    }
    return luaL_ref(L, LUA_REGISTRYINDEX);
}

static int target_order_cmp(s2l_engine *e, int ref_a, int ref_b)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref_a);
    int ia = lua_gettop(L);
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref_b);
    int ib = lua_gettop(L);
    double la = s2l_l54_tbl_num(L, ia, "layer_order", 0);
    double lb = s2l_l54_tbl_num(L, ib, "layer_order", 0);
    int cmp = 0;
    if (la < lb) {
        cmp = -1;
    } else if (la > lb) {
        cmp = 1;
    } else {
        double xa = s2l_l54_tbl_num(L, ia, "index", 0);
        double xb = s2l_l54_tbl_num(L, ib, "index", 0);
        if (xa < xb) {
            cmp = -1;
        } else if (xa > xb) {
            cmp = 1;
        }
    }
    lua_settop(L, top);
    return cmp;
}

static int clone_order_cmp(s2l_engine *e, int ref_a, int ref_b)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref_a);
    int ia = lua_gettop(L);
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref_b);
    int ib = lua_gettop(L);
    double sa = s2l_l54_tbl_num(L, ia, "clone_sequence", 0);
    double sb = s2l_l54_tbl_num(L, ib, "clone_sequence", 0);
    int cmp = 0;
    if (sa < sb) {
        cmp = -1;
    } else if (sa > sb) {
        cmp = 1;
    }
    lua_settop(L, top);
    return cmp;
}

static void sort_ordered(s2l_engine *e, int *items, int count,
                         int (*cmp)(s2l_engine *, int, int))
{
    for (int i = 1; i < count; i++) {
        int key = items[i];
        int j = i - 1;
        while (j >= 0 && cmp(e, items[j], key) > 0) {
            items[j + 1] = items[j];
            j--;
        }
        items[j + 1] = key;
    }
}

int s2l_l54_build_ordered_targets(s2l_engine *e, int runtime_idx)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    free_ordered_refs(e);
    int originals = 0;
    int clones = 0;
    if (s2l_l54_push_table_field(L, runtime_idx, "originals")) {
        originals = lua_gettop(L);
    }
    if (s2l_l54_push_table_field(L, runtime_idx, "clones")) {
        clones = lua_gettop(L);
    }
    int no = originals ? (int)lua_rawlen(L, originals) : 0;
    int nc = clones ? (int)lua_rawlen(L, clones) : 0;
    int total = 1 + no + nc;
    if (grow_ordered(e, total) != 0) {
        lua_settop(L, top);
        return -1;
    }
    int at = 0;
    if (runtime_idx > 0 && lua_istable(L, runtime_idx)) {
        lua_getfield(L, runtime_idx, "stage");
    } else {
        lua_pushnil(L);
    }
    e->ordered[at++] = ref_top(L);
    for (int i = 0; i < no; i++) {
        lua_geti(L, originals, i + 1);
        e->ordered[at++] = ref_top(L);
    }
    sort_ordered(e, e->ordered + 1, no, target_order_cmp);
    for (int i = 0; i < nc; i++) {
        lua_geti(L, clones, i + 1);
        e->ordered[at++] = ref_top(L);
    }
    sort_ordered(e, e->ordered + 1 + no, nc, clone_order_cmp);
    e->ordered_count_cached = total;
    lua_settop(L, top);
    return total;
}

int s2l_l54_ordered_index_of(s2l_engine *e, int count, int target_idx)
{
    lua_State *L = e->L;
    if (target_idx <= 0 || !lua_istable(L, target_idx)) {
        return -1;
    }
    int top = lua_gettop(L);
    int found = -1;
    for (int i = 0; i < count; i++) {
        lua_rawgeti(L, LUA_REGISTRYINDEX, e->ordered[i]);
        int eq = lua_rawequal(L, -1, target_idx);
        lua_pop(L, 1);
        if (eq) {
            found = i;
            break;
        }
    }
    lua_settop(L, top);
    return found;
}

/* ------------------------------------------------------------------ */
/* Input                                                               */
/* ------------------------------------------------------------------ */

static void update_inputs_table(s2l_engine *e, int inputs)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_newtable(L);
    int keys = lua_gettop(L);
    int index = 0;
    if (e->keys != NULL) {
        const char *p = e->keys;
        while (*p != '\0') {
            const char *end = strchr(p, '\n');
            size_t n = end != NULL ? (size_t)(end - p) : strlen(p);
            if (n > 0) {
                index++;
                lua_pushlstring(L, p, n);
                lua_seti(L, keys, index);
            }
            if (end == NULL) {
                break;
            }
            p = end + 1;
        }
    }
    lua_setfield(L, inputs, "keys");
    lua_pushnumber(L, e->mouse_x);
    lua_setfield(L, inputs, "mouse_x");
    lua_pushnumber(L, e->mouse_y);
    lua_setfield(L, inputs, "mouse_y");
    lua_pushboolean(L, e->mouse_down);
    lua_setfield(L, inputs, "mouse_down");
    lua_pushboolean(L, e->click);
    lua_setfield(L, inputs, "click");
    if (e->answer != NULL) {
        lua_pushstring(L, e->answer);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, inputs, "answer");
    if (e->username != NULL) {
        lua_pushstring(L, e->username);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, inputs, "username");
    lua_settop(L, top);
}

/* ------------------------------------------------------------------ */
/* Sound capture                                                       */
/* ------------------------------------------------------------------ */

static int audio_backend_cb(lua_State *L)
{
    s2l_engine *e = (s2l_engine *)lua_touserdata(L, lua_upvalueindex(1));
    if (e == NULL || lua_gettop(L) < 1 || lua_type(L, 1) != LUA_TSTRING) {
        return 0;
    }
    if (s2l_l54_grow_pending(e, e->pending_count + 1) != 0) {
        return 0;
    }
    pending_sound *slot = &e->pending[e->pending_count];
    slot->asset = s2l_l54_dupz(lua_tostring(L, 1));
    /* Scratch sound blocks never loop on their own: both "play sound" and
     * "play sound until done" play once, and looping comes from scripts
     * re-triggering the block. */
    slot->loops = 0;
    slot->volume = 100.0;
    slot->target = -1;

    /* The callback runs on the script's coroutine, but the engine root and
     * ordered-target registry live on the main state; walk them there and
     * match the running coroutine by its lua_State pointer. */
    lua_State *M = e->L;
    int top = lua_gettop(M);
    s2l_l54_push_root(e);
    int root = lua_gettop(M);
    if (s2l_l54_push_table_field(M, root, "project")) {
        int project = lua_gettop(M);
        if (s2l_l54_push_table_field(M, project, "_rt")) {
            int runtime = lua_gettop(M);
            int ordered_count = s2l_l54_build_ordered_targets(e, runtime);
            if (ordered_count < 0) {
                ordered_count = 0;
            }
            if (s2l_l54_push_table_field(M, runtime, "threads")) {
                int threads = lua_gettop(M);
                int count = (int)lua_rawlen(M, threads);
                for (int i = 0; i < count; i++) {
                    lua_geti(M, threads, i + 1);
                    int thread = lua_gettop(M);
                    if (lua_istable(M, thread)) {
                        lua_getfield(M, thread, "co");
                        int is_self = lua_type(M, -1) == LUA_TTHREAD && lua_tothread(M, -1) == L;
                        lua_pop(M, 1);
                        if (is_self) {
                            if (s2l_l54_push_table_field(M, thread, "target")) {
                                int target = lua_gettop(M);
                                slot->target = s2l_l54_ordered_index_of(e, ordered_count, target);
                                slot->volume = s2l_l54_tbl_num(M, target, "volume", 100.0);
                                lua_pop(M, 1);
                            }
                            lua_pop(M, 1);
                            break;
                        }
                    }
                    lua_pop(M, 1);
                }
            }
        }
    }
    lua_settop(M, top);
    e->pending_count++;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Open                                                                */
/* ------------------------------------------------------------------ */

static void prepend_package_path(s2l_engine *e, const char *dir)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_getglobal(L, "package");
    if (lua_istable(L, -1)) {
        int pkg = lua_gettop(L);
        lua_getfield(L, pkg, "path");
        const char *current = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : NULL;
        size_t cap = strlen(dir) * 4 + 128 + (current != NULL ? strlen(current) : 0);
        char *buf = (char *)malloc(cap);
        if (buf != NULL) {
            snprintf(buf, cap, "%s/stdlib/?.lua;%s/stdlib/?/init.lua;%s/?.lua;%s/?/init.lua;%s",
                     dir, dir, dir, dir, current != NULL ? current : "");
            lua_pop(L, 1);
            lua_pushstring(L, buf);
            lua_setfield(L, pkg, "path");
            free(buf);
        } else {
            lua_pop(L, 1);
        }
    }
    lua_settop(L, top);
}

static double s2l_l54_now_ms(void);

static int engine_do_open(s2l_engine *e)
{
    lua_State *L = e->L;
    static int profile = -1;
    if (profile < 0) {
        profile = getenv("S2L_PROFILE") != NULL;
    }
    double t0 = profile ? s2l_l54_now_ms() : 0.0;
    prepend_package_path(e, e->project_dir);
    int top = lua_gettop(L);

    /* require("scratch") */
    lua_getglobal(L, "require");
    if (!lua_isfunction(L, -1)) {
        s2l_l54_set_op_error(e, "the base library is missing require");
        lua_settop(L, top);
        return -1;
    }
    lua_pushliteral(L, "scratch");
    if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
        s2l_l54_error_from_stack(e, L, -1);
        lua_settop(L, top);
        return -1;
    }
    if (!lua_istable(L, -1)) {
        s2l_l54_set_op_error(e, "require('scratch') did not return a table");
        lua_settop(L, top);
        return -1;
    }
    int scratch = lua_gettop(L);
    if (profile) {
        double now = s2l_l54_now_ms();
        fprintf(stderr, "engine-open: scratch %.2f ms\n", now - t0);
        t0 = now;
    }

    /* project.lua */
    char *project_path = join_path(e->project_dir, "project.lua");
    if (project_path == NULL) {
        s2l_l54_set_op_error(e, "out of memory");
        lua_settop(L, top);
        return -1;
    }
    int lr = luaL_loadfile(L, project_path);
    free(project_path);
    if (lr != LUA_OK) {
        s2l_l54_error_from_stack(e, L, -1);
        lua_settop(L, top);
        return -1;
    }
    if (lua_pcall(L, 0, 1, 0) != LUA_OK) {
        s2l_l54_error_from_stack(e, L, -1);
        lua_settop(L, top);
        return -1;
    }
    if (!lua_istable(L, -1)) {
        s2l_l54_set_op_error(e, "project.lua did not return a project table");
        lua_settop(L, top);
        return -1;
    }
    /* Idiomatic project.lua returns a plain table; normalize it through
     * scratch.project so the runtime and the frame reader share one table. */
    lua_getfield(L, -1, "_scratch_project");
    int already_normalized = lua_toboolean(L, -1);
    lua_pop(L, 1);
    if (!already_normalized) {
        lua_getfield(L, scratch, "project");
        if (lua_isfunction(L, -1)) {
            lua_pushvalue(L, -2);
            if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
                s2l_l54_error_from_stack(e, L, -1);
                lua_settop(L, top);
                return -1;
            }
            lua_remove(L, -2);
        } else {
            lua_pop(L, 1);
        }
    }
    int project = lua_gettop(L);
    if (profile) {
        double now = s2l_l54_now_ms();
        fprintf(stderr, "engine-open: project %.2f ms\n", now - t0);
        t0 = now;
    }

    /* options: no frames, fixed seed, trace shape for the snapshot */
    lua_newtable(L);
    int options = lua_gettop(L);
    lua_pushinteger(L, 0);
    lua_setfield(L, options, "frames");
    lua_pushnumber(L, (double)e->seed);
    lua_setfield(L, options, "seed");
    lua_newtable(L);
    int trace = lua_gettop(L);
    lua_pushboolean(L, e->trace_lists);
    lua_setfield(L, trace, "lists");
    lua_setfield(L, options, "trace");
    if (e->trace_pen) {
        lua_pushliteral(L, "full");
        lua_setfield(L, options, "trace_pen");
    }
    if (e->pen_merge) {
        lua_pushboolean(L, 1);
        lua_setfield(L, options, "pen_merge");
    }
    lua_newtable(L);
    int inputs = lua_gettop(L);
    lua_pushvalue(L, inputs);
    lua_setfield(L, options, "inputs");

    /* scratch.run(project, options) with frames = 0 initialises the runtime
     * and starts the green-flag hats without executing a frame. */
    lua_getfield(L, scratch, "run");
    if (!lua_isfunction(L, -1)) {
        s2l_l54_set_op_error(e, "scratch.run is missing");
        lua_settop(L, top);
        return -1;
    }
    lua_pushvalue(L, project);
    lua_pushvalue(L, options);
    if (lua_pcall(L, 2, 1, 0) != LUA_OK) {
        s2l_l54_error_from_stack(e, L, -1);
        lua_settop(L, top);
        return -1;
    }
    /* scratch.run returns the normalized project table that carries _rt;
     * scratch.step looks the runtime up there, so keep that table. */
    if (lua_istable(L, -1)) {
        lua_replace(L, project);
    } else {
        lua_pop(L, 1);
    }
    if (profile) {
        fprintf(stderr, "engine-open: run %.2f ms\n", s2l_l54_now_ms() - t0);
    }

    lua_newtable(L);
    int root = lua_gettop(L);
    lua_pushvalue(L, project);
    lua_setfield(L, root, "project");
    lua_pushvalue(L, options);
    lua_setfield(L, root, "options");
    lua_pushvalue(L, inputs);
    lua_setfield(L, root, "inputs");
    lua_pushvalue(L, scratch);
    lua_setfield(L, root, "scratch");
    lua_getfield(L, scratch, "step");
    lua_setfield(L, root, "step");
    e->root_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    lua_rawgeti(L, LUA_REGISTRYINDEX, e->root_ref);
    lua_setglobal(L, "__s2l_engine");

    lua_pushlightuserdata(L, e);
    lua_pushcclosure(L, audio_backend_cb, 1);
    lua_setfield(L, scratch, "audio_backend");

    lua_settop(L, top);
    e->opened = 1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Step                                                                */
/* ------------------------------------------------------------------ */

static int engine_do_step(s2l_engine *e)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    s2l_l54_push_root(e);
    int root = lua_gettop(L);
    if (s2l_l54_push_table_field(L, root, "inputs")) {
        int inputs = lua_gettop(L);
        update_inputs_table(e, inputs);
        lua_pop(L, 1);
    }
    lua_getfield(L, root, "step");
    if (!lua_isfunction(L, -1)) {
        s2l_l54_set_op_error(e, "engine is not open");
        lua_settop(L, top);
        return -1;
    }
    lua_getfield(L, root, "project");
    if (!lua_istable(L, -1)) {
        s2l_l54_set_op_error(e, "engine is not open");
        lua_settop(L, top);
        return -1;
    }
    if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
        s2l_l54_error_from_stack(e, L, -1);
        lua_settop(L, top);
        return -1;
    }
    if (!lua_istable(L, -1)) {
        s2l_l54_set_op_error(e, "scratch.step did not return a snapshot table");
        lua_settop(L, top);
        return -1;
    }
    lua_setfield(L, root, "snapshot");
    lua_settop(L, top);
    return 0;
}

/* The innermost frame that is not the stdlib: the line a debugger should
 * show for a suspended script. */
int s2l_l54_project_line(lua_State *co)
{
    if (co == NULL) {
        return -1;
    }
    lua_Debug ar;
    int fallback = -1;
    for (int level = 0; lua_getstack(co, level, &ar); level++) {
        if (!lua_getinfo(co, "Sl", &ar)) {
            continue;
        }
        if (ar.currentline <= 0) {
            continue;
        }
        if (fallback < 0) {
            fallback = ar.currentline;
        }
        if (ar.source != NULL && strstr(ar.source, "scratch.lua") == NULL) {
            return ar.currentline;
        }
    }
    return fallback;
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
    e->root_ref = LUA_NOREF;
    e->fps = cfg->fps > 0 ? cfg->fps : 30;
    e->seed = cfg->seed;
    e->trace_pen = cfg->trace_pen;
    e->trace_lists = cfg->trace_lists;
    e->pen_merge = cfg->pen_merge;
    e->fencing = cfg->fencing;
    e->misc_limits = cfg->misc_limits;
    e->max_clones = cfg->max_clones;
    e->turbo = cfg->turbo;
    e->stage_width = cfg->stage_width > 0 ? cfg->stage_width : 480;
    e->stage_height = cfg->stage_height > 0 ? cfg->stage_height : 360;
    e->interpolation = cfg->interpolation;
    e->work_time = cfg->work_time > 0.0 ? cfg->work_time : 0.0;
    e->project_dir = s2l_l54_dupz(cfg->project_dir);
    e->main_lua = cfg->main_lua != NULL ? s2l_l54_dupz(cfg->main_lua) : NULL;
    e->frame.frame = -1;

    int profile = getenv("S2L_PROFILE") != NULL;
    double t0 = profile ? s2l_l54_now_ms() : 0.0;
    e->L = luaL_newstate();
    if (e->L == NULL) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory");
        }
        s2l_engine_close(e);
        return NULL;
    }
    luaL_openlibs(e->L);
    lua_gc(e->L, LUA_GCSETPAUSE, 1000);
#if LUA_VERSION_NUM == 501
    if (luaL_dostring(e->L, "require('jit.opt').start('hotloop=200','hotexit=50')") != 0) {
        lua_pop(e->L, 1);
    }
#endif
    e->gc_startup = 1;
    if (profile) {
        fprintf(stderr, "engine-open: state %.2f ms\n", s2l_l54_now_ms() - t0);
    }

    /* The stdlib reads its runtime options from this global when scratch.lua
     * loads, so it must exist before project.lua runs. */
    lua_State *L = e->L;
    lua_newtable(L);
    int config = lua_gettop(L);
    lua_pushboolean(L, e->fencing);
    lua_setfield(L, config, "fencing");
    lua_pushboolean(L, e->misc_limits);
    lua_setfield(L, config, "misc_limits");
    lua_pushinteger(L, e->max_clones);
    lua_setfield(L, config, "max_clones");
    lua_pushboolean(L, e->turbo);
    lua_setfield(L, config, "turbo");
    lua_pushinteger(L, e->stage_width);
    lua_setfield(L, config, "stage_width");
    lua_pushinteger(L, e->stage_height);
    lua_setfield(L, config, "stage_height");
    lua_pushboolean(L, e->interpolation);
    lua_setfield(L, config, "interpolation");
    lua_pushnumber(L, e->work_time);
    lua_setfield(L, config, "work_time");
    lua_setglobal(L, "S2L_ENGINE_CONFIG");

    if (engine_do_open(e) != 0) {
        s2l_l54_set_error(e, "%s", e->op_error[0] != '\0' ? e->op_error : "engine error");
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
    s2l_l54_free_marks(e);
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
    s2l_l54_arena_free(e);
    free(e->json);
    free(e->marks);
    free(e->keys);
    free(e->answer);
    free(e->username);
    free(e->project_dir);
    free(e->main_lua);
    if (e->L != NULL) {
        lua_close(e->L);
    }
    free(e);
}

static double s2l_l54_now_ms(void)
{
#ifdef _WIN32
    LARGE_INTEGER freq, now;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    return (double)clock() * 1000.0 / (double)CLOCKS_PER_SEC;
#endif
}

static double s2l_l54_thread_cpu_ms(void)
{
#ifdef _WIN32
    FILETIME creation, exit, kernel, user;
    if (GetThreadTimes(GetCurrentThread(), &creation, &exit, &kernel, &user)) {
        ULARGE_INTEGER k, u;
        k.LowPart = kernel.dwLowDateTime;
        k.HighPart = kernel.dwHighDateTime;
        u.LowPart = user.dwLowDateTime;
        u.HighPart = user.dwHighDateTime;
        return (double)(k.QuadPart + u.QuadPart) / 10000.0;
    }
#endif
    return (double)clock() * 1000.0 / (double)CLOCKS_PER_SEC;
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
    static int profile = -1;
    if (profile < 0) {
        profile = getenv("S2L_PROFILE_ENGINE") != NULL;
    }
    double t0 = profile ? s2l_l54_now_ms() : 0.0;
    double c0 = profile ? s2l_l54_thread_cpu_ms() : 0.0;
    if (engine_do_step(e) != 0) {
        s2l_l54_set_error(e, "%s", e->op_error[0] != '\0' ? e->op_error : "engine error");
        return -1;
    }
    double t1 = profile ? s2l_l54_now_ms() : 0.0;
    double c1 = profile ? s2l_l54_thread_cpu_ms() : 0.0;
    if (s2l_l54_fill_frame(e) != 0) {
        s2l_l54_set_error(e, "engine could not read the frame payload");
        return -1;
    }
    if (e->gc_startup) {
        lua_gc(e->L, LUA_GCSETPAUSE, 200);
#if LUA_VERSION_NUM == 501
        if (luaL_dostring(e->L, "require('jit.opt').start('hotloop=56','hotexit=10')") != 0) {
            lua_pop(e->L, 1);
        }
#endif
        e->gc_startup = 0;
    }
    if (profile) {
        double t2 = s2l_l54_now_ms();
        fprintf(stderr,
                "engine-profile: engine %.2f cpu %.2f convert %.2f pen %ld ops %d\n",
                t1 - t0, c1 - c0, t2 - t1, e->frame.pen_count, e->frame.pen_op_count);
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
        s2l_l54_build_json(e);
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
    e->keys = s2l_l54_dupz(input->keys_down);
    free(e->answer);
    e->answer = s2l_l54_dupz(input->answer);
    free(e->username);
    e->username = s2l_l54_dupz(input->username);
    e->click = input->click;
    e->mouse_down = input->mouse_down;
    e->mouse_x = input->mouse_x;
    e->mouse_y = input->mouse_y;
}
