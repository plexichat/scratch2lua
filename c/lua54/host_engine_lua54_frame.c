/* Frame payload extraction for the stock Lua 5.4 engine backend.
 *
 * Reads the snapshot table returned by scratch.step(project) through the stock
 * Lua C API and fills the borrowed-view s2l_frame payload defined in
 * c/src/host_engine.h. */

#include "host_engine_lua54.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __has_include
#if LUA_VERSION_NUM == 501 && __has_include("luajit.h") && \
    __has_include("lj_obj.h") && __has_include("lj_tab.h")
#include "luajit.h"
#include "lj_obj.h"
#include "lj_tab.h"
#define S2L_LUA54_FLAT_ARRAY 1
#endif
#endif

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

/* ------------------------------------------------------------------ */
/* String buffer for list rendering                                    */
/* ------------------------------------------------------------------ */

typedef struct sbuf {
    char *b;
    size_t len;
    size_t cap;
} sbuf;

static void sbuf_init(sbuf *s)
{
    s->b = NULL;
    s->len = 0;
    s->cap = 0;
}

static void sbuf_add(sbuf *s, const char *p, size_t n)
{
    if (s->len + n + 1 > s->cap) {
        size_t cap = s->cap ? s->cap : 64;
        while (cap < s->len + n + 1) {
            cap *= 2;
        }
        char *grown = (char *)realloc(s->b, cap);
        if (grown == NULL) {
            return;
        }
        s->b = grown;
        s->cap = cap;
    }
    memcpy(s->b + s->len, p, n);
    s->len += n;
    s->b[s->len] = '\0';
}

static void sbuf_addz(sbuf *s, const char *p)
{
    sbuf_add(s, p, strlen(p));
}

static void sbuf_free(sbuf *s)
{
    free(s->b);
    s->b = NULL;
    s->len = 0;
    s->cap = 0;
}

/* ------------------------------------------------------------------ */
/* Variables and lists                                                 */
/* ------------------------------------------------------------------ */

static int cmp_names(const void *a, const void *b)
{
    const char *sa = *(const char *const *)a;
    const char *sb = *(const char *const *)b;
    return strcmp(sa, sb);
}

static int count_entries(s2l_engine *e, int map)
{
    lua_State *L = e->L;
    if (map <= 0 || !lua_istable(L, map)) {
        return 0;
    }
    int count = 0;
    lua_pushnil(L);
    while (lua_next(L, map) != 0) {
        if (lua_type(L, -2) == LUA_TSTRING) {
            count++;
        }
        lua_pop(L, 1);
    }
    return count;
}

static int collect_names(lua_State *L, int map, const char **names, int cap)
{
    int at = 0;
    lua_pushnil(L);
    while (lua_next(L, map) != 0) {
        if (lua_type(L, -2) == LUA_TSTRING && at < cap) {
            names[at++] = lua_tostring(L, -2);
        }
        lua_pop(L, 1);
    }
    return at;
}

static void fill_vars(s2l_engine *e, int map, s2l_var **out, int *out_count, int *offset)
{
    lua_State *L = e->L;
    *out = NULL;
    *out_count = 0;
    if (map <= 0) {
        return;
    }
    int count = count_entries(e, map);
    if (count == 0) {
        return;
    }
    const char **names = (const char **)malloc((size_t)count * sizeof(const char *));
    if (names == NULL) {
        return;
    }
    int at = collect_names(L, map, names, count);
    qsort(names, (size_t)at, sizeof(const char *), cmp_names);

    s2l_var *slice = e->vars + *offset;
    for (int i = 0; i < at; i++) {
        s2l_var *var = &slice[i];
        var->name = names[i];
        var->is_number = 0;
        var->number = 0;
        var->string = NULL;
        lua_getfield(L, map, names[i]);
        int t = lua_type(L, -1);
        if (t == LUA_TNUMBER) {
            var->is_number = 1;
            var->number = (double)lua_tonumber(L, -1);
        } else if (t == LUA_TSTRING) {
            var->string = lua_tostring(L, -1);
        } else if (t == LUA_TBOOLEAN) {
            var->string = lua_toboolean(L, -1) ? "true" : "false";
        }
        lua_pop(L, 1);
    }
    free(names);
    *out = slice;
    *out_count = at;
    *offset += at;
}

static void fill_lists(s2l_engine *e, int map, s2l_var **out, int *out_count, int *offset)
{
    lua_State *L = e->L;
    *out = NULL;
    *out_count = 0;
    if (map <= 0) {
        return;
    }
    int count = count_entries(e, map);
    if (count == 0) {
        return;
    }
    const char **names = (const char **)malloc((size_t)count * sizeof(const char *));
    if (names == NULL) {
        return;
    }
    int at = collect_names(L, map, names, count);
    qsort(names, (size_t)at, sizeof(const char *), cmp_names);

    s2l_var *slice = e->lists + *offset;
    for (int i = 0; i < at; i++) {
        s2l_var *var = &slice[i];
        var->name = names[i];
        var->is_number = 0;
        var->number = 0;
        var->string = NULL;
        lua_getfield(L, map, names[i]);
        if (lua_istable(L, -1)) {
            int items = lua_gettop(L);
            int n = (int)lua_rawlen(L, items);
            sbuf b;
            sbuf_init(&b);
            for (int k = 1; k <= n; k++) {
                lua_geti(L, items, k);
                if (k > 1) {
                    sbuf_add(&b, ", ", 2);
                }
                int t = lua_type(L, -1);
                if (t == LUA_TSTRING) {
                    size_t len = 0;
                    const char *s = lua_tolstring(L, -1, &len);
                    sbuf_add(&b, s, len);
                } else if (t == LUA_TNUMBER) {
                    char number[192];
                    s2l_l54_js_number(number, sizeof(number), (double)lua_tonumber(L, -1));
                    sbuf_addz(&b, number);
                } else if (t == LUA_TBOOLEAN) {
                    sbuf_addz(&b, lua_toboolean(L, -1) ? "true" : "false");
                }
                lua_pop(L, 1);
            }
            var->string = s2l_l54_arena_put(e, b.b != NULL ? b.b : "", b.len);
            sbuf_free(&b);
        }
        lua_pop(L, 1);
    }
    free(names);
    *out = slice;
    *out_count = at;
    *offset += at;
}

/* ------------------------------------------------------------------ */
/* Targets                                                             */
/* ------------------------------------------------------------------ */

static int fill_targets(s2l_engine *e, int snapshot, int runtime)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    int targets = 0;
    int count = 0;
    if (s2l_l54_push_table_field(L, snapshot, "targets")) {
        targets = lua_gettop(L);
        count = (int)lua_rawlen(L, targets);
    }
    if (grow_targets(e, count) != 0) {
        lua_settop(L, top);
        return -1;
    }
    int ordered_count = s2l_l54_build_ordered_targets(e, runtime);
    if (ordered_count < 0) {
        lua_settop(L, top);
        return -1;
    }
    e->ordered_count_cached = ordered_count;

    int total_vars = 0;
    int total_lists = 0;
    for (int i = 0; i < count; i++) {
        lua_geti(L, targets, i + 1);
        int st = lua_gettop(L);
        if (lua_istable(L, st)) {
            if (!e->snapshot_lean && s2l_l54_push_table_field(L, st, "variables")) {
                total_vars += count_entries(e, lua_gettop(L));
                lua_pop(L, 1);
            }
            if (e->trace_lists && s2l_l54_push_table_field(L, st, "lists")) {
                total_lists += count_entries(e, lua_gettop(L));
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
    }
    if (grow_vars(e, total_vars) != 0 || grow_lists(e, total_lists) != 0) {
        lua_settop(L, top);
        return -1;
    }

    int var_offset = 0;
    int list_offset = 0;
    for (int i = 0; i < count; i++) {
        lua_geti(L, targets, i + 1);
        int st = lua_gettop(L);
        s2l_target *dst = &e->targets[i];
        memset(dst, 0, sizeof(*dst));
        if (!lua_istable(L, st)) {
            lua_pop(L, 1);
            continue;
        }
        dst->name = s2l_l54_tbl_str(L, st, "name");
        dst->is_clone = s2l_l54_tbl_bool(L, st, "clone", 0);
        dst->x = s2l_l54_tbl_num(L, st, "x", 0);
        dst->y = s2l_l54_tbl_num(L, st, "y", 0);
        dst->direction = s2l_l54_tbl_num(L, st, "direction", 90);
        dst->size = s2l_l54_tbl_num(L, st, "size", 100);
        dst->visible = s2l_l54_tbl_bool(L, st, "visible", 1);
        dst->costume = (int)s2l_l54_tbl_num(L, st, "costume", 1);
        dst->volume = (int)s2l_l54_tbl_num(L, st, "volume", 100);
        dst->pen_down = s2l_l54_tbl_bool(L, st, "pen_down", 0);
        dst->say = s2l_l54_tbl_str(L, st, "say");

        if (s2l_l54_push_table_field(L, st, "effects")) {
            int effects = lua_gettop(L);
            dst->ghost = s2l_l54_tbl_num(L, effects, "ghost", 0);
            dst->brightness = s2l_l54_tbl_num(L, effects, "brightness", 0);
            dst->saturation = s2l_l54_tbl_num(L, effects, "saturation", 0);
            dst->hue = s2l_l54_tbl_num(L, effects, "color", 0);
            dst->fisheye = s2l_l54_tbl_num(L, effects, "fisheye", 0);
            dst->whirl = s2l_l54_tbl_num(L, effects, "whirl", 0);
            dst->mosaic = s2l_l54_tbl_num(L, effects, "mosaic", 0);
            dst->pixelate = s2l_l54_tbl_num(L, effects, "pixelate", 0);
            lua_pop(L, 1);
        }
        dst->effect_mask = 0;
        if (dst->ghost != 0) dst->effect_mask |= 1u << 0;
        if (dst->brightness != 0) dst->effect_mask |= 1u << 1;
        if (dst->saturation != 0) dst->effect_mask |= 1u << 2;
        if (dst->hue != 0) dst->effect_mask |= 1u << 3;
        if (dst->fisheye != 0) dst->effect_mask |= 1u << 4;
        if (dst->whirl != 0) dst->effect_mask |= 1u << 5;
        if (dst->mosaic != 0) dst->effect_mask |= 1u << 6;
        if (dst->pixelate != 0) dst->effect_mask |= 1u << 7;

        const char *say_type = NULL;
        int rt = 0;
        if (i < ordered_count) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, e->ordered[i]);
            rt = lua_gettop(L);
            if (lua_istable(L, rt)) {
                say_type = s2l_l54_tbl_str(L, rt, "say_type");
                dst->layer_order = (int)s2l_l54_tbl_num(L, rt, "layer_order", 0);
            }
        }
        if (dst->say == NULL) {
            dst->say_kind = S2L_SAY_NONE;
        } else if (say_type != NULL && strcmp(say_type, "think") == 0) {
            dst->say_kind = S2L_SAY_THINK;
        } else {
            dst->say_kind = S2L_SAY_SAY;
        }
        if (rt != 0) {
            lua_pop(L, 1);
        }

        if (!e->snapshot_lean && s2l_l54_push_table_field(L, st, "variables")) {
            fill_vars(e, lua_gettop(L), &dst->vars, &dst->var_count, &var_offset);
            lua_pop(L, 1);
        } else {
            dst->vars = NULL;
            dst->var_count = 0;
        }
        if (e->trace_lists) {
            if (s2l_l54_push_table_field(L, st, "lists")) {
                fill_lists(e, lua_gettop(L), &dst->lists, &dst->list_count, &list_offset);
                lua_pop(L, 1);
            } else {
                dst->lists = NULL;
                dst->list_count = 0;
            }
        } else {
            dst->lists = NULL;
            dst->list_count = 0;
        }
        lua_pop(L, 1);
    }
    e->frame.target_count = count;
    e->frame.targets = e->targets;
    lua_settop(L, top);
    return 0;
}

static int find_stamp_target(s2l_engine *e, int ordered_count, double x, double y,
                             double direction, double size, int costume)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    int found = -1;
    for (int i = 0; i < ordered_count; i++) {
        lua_rawgeti(L, LUA_REGISTRYINDEX, e->ordered[i]);
        int t = lua_gettop(L);
        if (lua_istable(L, t)) {
            if (s2l_l54_tbl_num(L, t, "x", 0) == x &&
                s2l_l54_tbl_num(L, t, "y", 0) == y &&
                s2l_l54_tbl_num(L, t, "direction", 90) == direction &&
                s2l_l54_tbl_num(L, t, "size", 100) == size &&
                (int)s2l_l54_tbl_num(L, t, "current_costume", 0) + 1 == costume) {
                found = i;
                lua_pop(L, 1);
                break;
            }
        }
        lua_pop(L, 1);
    }
    lua_settop(L, top);
    return found;
}

/* ------------------------------------------------------------------ */
/* Pen and sounds                                                      */
/* ------------------------------------------------------------------ */

typedef struct pen_flat_reader {
    lua_State *L;
    int flat;
#if defined(S2L_LUA54_FLAT_ARRAY)
    const TValue *array;
    uint32_t asize;
#endif
} pen_flat_reader;

static void pen_flat_reader_init(pen_flat_reader *r, lua_State *L, int flat)
{
    r->L = L;
    r->flat = flat;
#if defined(S2L_LUA54_FLAT_ARRAY)
    r->array = NULL;
    r->asize = 0;
    if (flat > 0 && L->base != NULL) {
        const TValue *tv = L->base + (flat - 1);
        if (tvistab(tv)) {
            GCtab *t = tabV(tv);
            r->array = tvref(t->array);
            r->asize = t->asize;
        }
    }
#endif
    lua_checkstack(L, 256);
}

static int pen_flat_number(const pen_flat_reader *r, long index, double *out)
{
#if defined(S2L_LUA54_FLAT_ARRAY)
    if (r->array != NULL && index >= 1 &&
        (uint64_t)index < (uint64_t)r->asize) {
        const TValue *tv = &r->array[index];
        if (tvisint(tv)) {
            *out = (double)intV(tv);
            return 1;
        }
        if (tvisnum(tv)) {
            *out = numV(tv);
            return 1;
        }
    }
#endif
    lua_State *L = r->L;
    if (lua_gettop(L) >= r->flat + 224) lua_settop(L, r->flat);
    lua_rawgeti(L, r->flat, (lua_Integer)index);
    int ok = 0;
    double value = (double)lua_tonumberx(L, -1, &ok);
    if (ok) *out = value;
    return ok;
}

static double pen_flat_num(const pen_flat_reader *r, long index, double def)
{
    double value;
    return pen_flat_number(r, index, &value) ? value : def;
}

static int fill_pen(s2l_engine *e, int runtime)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    int flat = 0;
    long flat_n = 0;
    if (s2l_l54_push_table_field(L, runtime, "pen_flat")) {
        flat = lua_gettop(L);
        flat_n = (long)s2l_l54_tbl_num(L, runtime, "pen_n", 0);
    }
    pen_flat_reader flat_reader;
    pen_flat_reader_init(&flat_reader, L, flat);
    long pen_count = (long)s2l_l54_tbl_num(L, runtime, "pen_count", 0);

    int op_count = 0;
    int saw_clear = 0;
    if (flat_n < e->pen_seen) {
        e->pen_seen = 0;
    }
    long fresh = flat_n - e->pen_seen;
    if (fresh > 0) {
        if (grow_pen(e, (int)fresh + 1) != 0) {
            lua_settop(L, top);
            return -1;
        }
        long i = e->pen_seen;
        while (i < flat_n) {
            int tag = (int)pen_flat_num(&flat_reader, i + 1, 0);
            s2l_pen_op *op = &e->pen_ops[op_count];
            memset(op, 0, sizeof(*op));
            op->target = -1;
            if (tag == 1) {
                op->op = S2L_PEN_LINE;
                op->x1 = pen_flat_num(&flat_reader, i + 2, 0);
                op->y1 = pen_flat_num(&flat_reader, i + 3, 0);
                op->x2 = pen_flat_num(&flat_reader, i + 4, 0);
                op->y2 = pen_flat_num(&flat_reader, i + 5, 0);
                op->color = (long)pen_flat_num(&flat_reader, i + 6, 0);
                op->size = pen_flat_num(&flat_reader, i + 7, 1);
                op->a = pen_flat_num(&flat_reader, i + 8, 1.0);
                i += 8;
            } else if (tag == 2) {
                op->op = S2L_PEN_DOT;
                op->x = pen_flat_num(&flat_reader, i + 2, 0);
                op->y = pen_flat_num(&flat_reader, i + 3, 0);
                op->color = (long)pen_flat_num(&flat_reader, i + 4, 0);
                op->size = pen_flat_num(&flat_reader, i + 5, 1);
                op->a = pen_flat_num(&flat_reader, i + 6, 1.0);
                i += 6;
            } else if (tag == 3) {
                op->op = S2L_PEN_STAMP;
                op->x = pen_flat_num(&flat_reader, i + 2, 0);
                op->y = pen_flat_num(&flat_reader, i + 3, 0);
                op->direction = pen_flat_num(&flat_reader, i + 4, 90);
                op->size = pen_flat_num(&flat_reader, i + 5, 100);
                op->costume = (int)pen_flat_num(&flat_reader, i + 6, 1);
                double target_value;
                if (pen_flat_number(&flat_reader, i + 7, &target_value)) {
                    op->target = (int)target_value;
                } else {
                    op->target = find_stamp_target(e, e->ordered_count_cached, op->x, op->y,
                                                   op->direction, op->size, op->costume);
                }
                op->a = pen_flat_num(&flat_reader, i + 8, 1.0);
                i += 8;
            } else if (tag == 4) {
                op->op = S2L_PEN_TEXT;
                lua_rawgeti(L, flat, (lua_Integer)(i + 2));
                op->text = lua_tolstring(L, -1, NULL);
                lua_pop(L, 1);
                op->x = pen_flat_num(&flat_reader, i + 3, 0);
                op->y = pen_flat_num(&flat_reader, i + 4, 0);
                op->size = pen_flat_num(&flat_reader, i + 5, 100);
                op->a = pen_flat_num(&flat_reader, i + 6, 1.0);
                i += 6;
            } else if (tag == 5) {
                op->op = S2L_PEN_CLEAR;
                saw_clear = 1;
                i += 1;
            } else if (tag == 6) {
                i += 2;
                continue;
            } else {
                i += 1;
                continue;
            }
            op_count++;
        }
    }
    e->pen_seen = flat_n;
    if (pen_count < e->pen_count_seen && !saw_clear) {
        if (grow_pen(e, op_count + 1) != 0) {
            lua_settop(L, top);
            return -1;
        }
        if (op_count > 0) {
            memmove(&e->pen_ops[1], &e->pen_ops[0], (size_t)op_count * sizeof(s2l_pen_op));
        }
        s2l_pen_op *op = &e->pen_ops[0];
        memset(op, 0, sizeof(*op));
        op->op = S2L_PEN_CLEAR;
        op->target = -1;
        op_count++;
    }
    e->pen_count_seen = pen_count;
    /* The live path consumes the frame's pen ops here, so reset the flat
     * array's count for the next frame; the array itself is reused. */
    lua_pushinteger(L, 0); lua_setfield(L, runtime, "pen_n"); lua_pushinteger(L, 0); lua_setfield(L, runtime, "pen_segments"); lua_pushinteger(L, 0); lua_setfield(L, runtime, "pen_stamp_n"); lua_pushinteger(L, -1); lua_setfield(L, runtime, "pen_tail_n"); lua_pushboolean(L, 0); lua_setfield(L, runtime, "pen_tail_target");
    e->pen_seen = 0;
    e->frame.pen_op_count = op_count;
    e->frame.pen_ops = e->pen_ops;
    e->frame.pen_count = pen_count;
    e->frame.pen_hash = s2l_l54_tbl_num(L, runtime, "pen_hash", 0);
    lua_settop(L, top);
    return 0;
}

static int fill_sounds(s2l_engine *e)
{
    if (e->snapshot_lean) {
        e->frame.sound_count = 0;
        e->frame.sounds = e->sounds;
        return 0;
    }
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

/* ------------------------------------------------------------------ */
/* Threads                                                             */
/* ------------------------------------------------------------------ */

void s2l_l54_free_marks(s2l_engine *e)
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

static const char *hat_description(s2l_engine *e, int hat)
{
    lua_State *L = e->L;
    const char *kind = s2l_l54_tbl_str(L, hat, "kind");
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
        const char *key = s2l_l54_tbl_str(L, hat, "key");
        char buf[128];
        snprintf(buf, sizeof(buf), "when key pressed: %s", key != NULL ? key : "?");
        return s2l_l54_arena_str(e, buf);
    }
    if (strcmp(kind, "broadcast") == 0) {
        const char *message = s2l_l54_tbl_str(L, hat, "message");
        char buf[256];
        snprintf(buf, sizeof(buf), "when I receive: %s", message != NULL ? message : "?");
        return s2l_l54_arena_str(e, buf);
    }
    if (strcmp(kind, "backdrop_switches") == 0) {
        const char *backdrop = s2l_l54_tbl_str(L, hat, "backdrop");
        char buf[256];
        snprintf(buf, sizeof(buf), "when backdrop switches to: %s",
                 backdrop != NULL ? backdrop : "?");
        return s2l_l54_arena_str(e, buf);
    }
    if (strcmp(kind, "greater_than") == 0) {
        const char *menu = s2l_l54_tbl_str(L, hat, "menu");
        double value = s2l_l54_tbl_num(L, hat, "value", 0);
        char buf[128];
        char number[64];
        s2l_l54_js_number(number, sizeof(number), value);
        snprintf(buf, sizeof(buf), "when %s > %s", menu != NULL ? menu : "?", number);
        return s2l_l54_arena_str(e, buf);
    }
    if (strcmp(kind, "touching") == 0) {
        const char *object = s2l_l54_tbl_str(L, hat, "object");
        char buf[128];
        snprintf(buf, sizeof(buf), "when touching: %s", object != NULL ? object : "?");
        return s2l_l54_arena_str(e, buf);
    }
    return kind;
}

static int thread_sequence_at(lua_State *L, int threads, int index)
{
    lua_geti(L, threads, index + 1);
    int seq = -1;
    if (lua_istable(L, -1)) {
        seq = (int)s2l_l54_tbl_num(L, -1, "sequence", 0);
    }
    lua_pop(L, 1);
    return seq;
}

static int fill_threads(s2l_engine *e, int runtime)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    int threads = 0;
    int count = 0;
    if (s2l_l54_push_table_field(L, runtime, "threads")) {
        threads = lua_gettop(L);
        count = (int)lua_rawlen(L, threads);
    }
    if (e->snapshot_lean) {
        e->frame.thread_count = 0;
        e->frame.threads = e->threads;
        e->live = count;
        lua_settop(L, top);
        return 0;
    }
    int ordered_count = e->ordered_count_cached;

    /* One frame of DONE for threads that finished during this step. */
    int done = 0;
    for (int i = 0; i < e->mark_count; i++) {
        int found = 0;
        for (int j = 0; j < count; j++) {
            if (thread_sequence_at(L, threads, j) == e->marks[i].sequence) {
                found = 1;
                break;
            }
        }
        if (!found) {
            done++;
        }
    }

    if (grow_threads(e, count + done) != 0) {
        lua_settop(L, top);
        return -1;
    }
    int at = 0;
    for (int i = 0; i < count; i++) {
        lua_geti(L, threads, i + 1);
        int thread = lua_gettop(L);
        if (!lua_istable(L, thread)) {
            lua_pop(L, 1);
            continue;
        }
        s2l_thread_info *dst = &e->threads[at];
        memset(dst, 0, sizeof(*dst));
        dst->target = -1;
        if (s2l_l54_push_table_field(L, thread, "target")) {
            dst->target = s2l_l54_ordered_index_of(e, ordered_count, lua_gettop(L));
            lua_pop(L, 1);
        }
        if (s2l_l54_push_table_field(L, thread, "hat")) {
            dst->script = hat_description(e, lua_gettop(L));
            lua_pop(L, 1);
        } else {
            dst->script = hat_description(e, 0);
        }
        dst->state = s2l_l54_tbl_bool(L, thread, "frame_waiting", 0)
                         ? S2L_THREAD_WAITING : S2L_THREAD_RUNNING;
        lua_getfield(L, thread, "co");
        if (lua_type(L, -1) == LUA_TTHREAD) {
            dst->line = s2l_l54_project_line(lua_tothread(L, -1));
        } else {
            dst->line = -1;
        }
        lua_pop(L, 1);
        dst->warp = s2l_l54_tbl_num(L, thread, "warp_depth", 0) > 0 ? 1 : 0;
        at++;
        lua_pop(L, 1);
    }
    for (int i = 0; i < e->mark_count; i++) {
        int found = 0;
        for (int j = 0; j < count; j++) {
            if (thread_sequence_at(L, threads, j) == e->marks[i].sequence) {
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
        dst->script = s2l_l54_arena_str(e, e->marks[i].script != NULL ? e->marks[i].script : "script");
        dst->state = S2L_THREAD_DONE;
        dst->line = e->marks[i].line;
        at++;
    }

    /* Remember this frame's live threads for the next DONE pass. */
    s2l_l54_free_marks(e);
    if (mark_cap_ensure(e, count) != 0) {
        lua_settop(L, top);
        return -1;
    }
    for (int i = 0; i < count; i++) {
        lua_geti(L, threads, i + 1);
        int thread = lua_gettop(L);
        if (!lua_istable(L, thread)) {
            lua_pop(L, 1);
            continue;
        }
        thread_mark *mark = &e->marks[e->mark_count++];
        mark->sequence = (int)s2l_l54_tbl_num(L, thread, "sequence", 0);
        mark->target = -1;
        if (s2l_l54_push_table_field(L, thread, "target")) {
            mark->target = s2l_l54_ordered_index_of(e, ordered_count, lua_gettop(L));
            lua_pop(L, 1);
        }
        if (s2l_l54_push_table_field(L, thread, "hat")) {
            mark->script = s2l_l54_dupz(hat_description(e, lua_gettop(L)));
            lua_pop(L, 1);
        } else {
            mark->script = s2l_l54_dupz(hat_description(e, 0));
        }
        lua_getfield(L, thread, "co");
        if (lua_type(L, -1) == LUA_TTHREAD) {
            mark->line = s2l_l54_project_line(lua_tothread(L, -1));
        } else {
            mark->line = -1;
        }
        lua_pop(L, 1);
        lua_pop(L, 1);
    }

    e->frame.thread_count = at;
    e->frame.threads = e->threads;
    e->live = count;
    lua_settop(L, top);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Frame fill                                                          */
/* ------------------------------------------------------------------ */

void s2l_l54_set_lean_snapshot(s2l_engine *e, int on)
{
    if (e != NULL) {
        e->snapshot_lean = on ? 1 : 0;
    }
}

int s2l_l54_fill_frame(s2l_engine *e)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    s2l_l54_push_root(e);
    int root = lua_gettop(L);
    lua_getfield(L, root, "snapshot");
    int snapshot = lua_gettop(L);
    if (!lua_istable(L, snapshot)) { lua_settop(L, top); return -1; }
    lua_getfield(L, root, "project");
    int project = lua_gettop(L);
    if (!lua_istable(L, project) || !s2l_l54_push_table_field(L, project, "_rt")) { lua_settop(L, top); return -1; }
    int runtime = lua_gettop(L);

    s2l_l54_arena_reset(e);

    e->frame.frame = (int)s2l_l54_tbl_num(L, snapshot, "frame", 0);
    e->frame.timer = s2l_l54_tbl_num(L, snapshot, "timer", 0);
    e->frame.clone_count = (int)s2l_l54_tbl_num(L, snapshot, "clones", 0);
    e->frame.answer = s2l_l54_tbl_str(L, snapshot, "answer");
    if (s2l_l54_push_table_field(L, snapshot, "mouse")) {
        int mouse = lua_gettop(L);
        e->frame.mouse_x = s2l_l54_tbl_num(L, mouse, "x", 0);
        e->frame.mouse_y = s2l_l54_tbl_num(L, mouse, "y", 0);
        e->frame.mouse_down = s2l_l54_tbl_bool(L, mouse, "down", 0);
        lua_pop(L, 1);
    } else {
        e->frame.mouse_x = 0;
        e->frame.mouse_y = 0;
        e->frame.mouse_down = 0;
    }

    if (fill_targets(e, snapshot, runtime) != 0) {
        lua_settop(L, top);
        return -1;
    }
    if (fill_pen(e, runtime) != 0) {
        lua_settop(L, top);
        return -1;
    }
    if (fill_sounds(e) != 0) {
        lua_settop(L, top);
        return -1;
    }
    if (fill_threads(e, runtime) != 0) {
        lua_settop(L, top);
        return -1;
    }
    if (s2l_l54_fill_monitors(e, snapshot) != 0) {
        lua_settop(L, top);
        return -1;
    }
    e->json_valid = 0;
    lua_settop(L, top);
    return 0;
}
