#include "host_engine_internal.h"

/* ------------------------------------------------------------------ */
/* Payload growth                                                      */
/* ------------------------------------------------------------------ */

int grow_targets(s2l_engine *e, int need)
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

int grow_vars(s2l_engine *e, int need)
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

int grow_lists(s2l_engine *e, int need)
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

int grow_pen(s2l_engine *e, int need)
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

int grow_sounds(s2l_engine *e, int need)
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

int grow_threads(s2l_engine *e, int need)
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

int grow_monitors(s2l_engine *e, int need)
{
    if (need <= e->monitor_cap) {
        return 0;
    }
    int cap = e->monitor_cap ? e->monitor_cap : 8;
    while (cap < need) {
        cap *= 2;
    }
    s2l_monitor *grown = (s2l_monitor *)realloc(e->monitors, (size_t)cap * sizeof(s2l_monitor));
    if (grown == NULL) {
        return -1;
    }
    e->monitors = grown;
    e->monitor_cap = cap;
    return 0;
}

int grow_monitor_items(s2l_engine *e, int need)
{
    if (need <= e->monitor_item_cap) {
        return 0;
    }
    int cap = e->monitor_item_cap ? e->monitor_item_cap : 32;
    while (cap < need) {
        cap *= 2;
    }
    const char **grown = (const char **)realloc(e->monitor_items,
                                                (size_t)cap * sizeof(const char *));
    if (grown == NULL) {
        return -1;
    }
    e->monitor_items = grown;
    e->monitor_item_cap = cap;
    return 0;
}

int grow_ordered(s2l_engine *e, int need)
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

int grow_pending(s2l_engine *e, int need)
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
int build_ordered_targets(s2l_engine *e, Table *runtime)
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

int ordered_index_of(s2l_engine *e, int count, Table *target)
{
    for (int i = 0; i < count; i++) {
        if (ttistable(e->ordered[i]) && vtable(e->ordered[i]) == target) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* Frame fill                                                          */
/* ------------------------------------------------------------------ */

static int cmp_strings(const void *a, const void *b)
{
    const TString *sa = *(const TString *const *)a;
    const TString *sb = *(const TString *const *)b;
    return strcmp(sa->data, sb->data);
}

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
    if (strcmp(kind, "touching") == 0) {
        const char *object = tbl_str(vm, hat, "object");
        char buf[128];
        snprintf(buf, sizeof(buf), "when touching: %s", object != NULL ? object : "?");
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

static inline TValue flat_slot(Table *flat, int64_t index)
{
    if (index >= 1 && index <= (int64_t)flat->asize) {
        return flat->array[index - 1];
    }
    return table_get(flat, tv_int(index));
}

static double flat_num(Table *flat, int64_t index, double def)
{
    TValue v = flat_slot(flat, index);
    if (ttisnum(v)) {
        return v.u.n;
    }
    if (ttisint(v)) {
        return (double)v.u.i;
    }
    return def;
}

static int fill_pen(s2l_engine *e, Table *runtime)
{
    VM *vm = e->vm;
    Table *flat = tbl_table(vm, runtime, "pen_flat");
    long flat_n = flat != NULL ? (long)tbl_num(vm, runtime, "pen_n", 0) : 0;
    long pen_count = (long)tbl_num(vm, runtime, "pen_count", 0);

    int op_count = 0;
    int saw_clear = 0;
    if (flat_n < e->pen_seen) {
        e->pen_seen = 0;
    }
    long fresh = flat_n - e->pen_seen;
    if (fresh > 0) {
        if (grow_pen(e, (int)fresh + 1) != 0) {
            return -1;
        }
        long i = e->pen_seen;
        while (i < flat_n) {
            TValue tagv = flat_slot(flat, i + 1);
            int tag = ttisint(tagv) ? (int)tagv.u.i :
                      (ttisnum(tagv) ? (int)tagv.u.n : 0);
            s2l_pen_op *op = &e->pen_ops[op_count];
            memset(op, 0, sizeof(*op));
            op->target = -1;
            if (tag == 1) {
                op->op = S2L_PEN_LINE;
                op->x1 = flat_num(flat, i + 2, 0);
                op->y1 = flat_num(flat, i + 3, 0);
                op->x2 = flat_num(flat, i + 4, 0);
                op->y2 = flat_num(flat, i + 5, 0);
                op->color = (long)flat_num(flat, i + 6, 0);
                op->size = flat_num(flat, i + 7, 1);
                op->a = flat_num(flat, i + 8, 1.0);
                i += 8;
            } else if (tag == 2) {
                op->op = S2L_PEN_DOT;
                op->x = flat_num(flat, i + 2, 0);
                op->y = flat_num(flat, i + 3, 0);
                op->color = (long)flat_num(flat, i + 4, 0);
                op->size = flat_num(flat, i + 5, 1);
                op->a = flat_num(flat, i + 6, 1.0);
                i += 6;
            } else if (tag == 3) {
                op->op = S2L_PEN_STAMP;
                op->x = flat_num(flat, i + 2, 0);
                op->y = flat_num(flat, i + 3, 0);
                op->direction = flat_num(flat, i + 4, 90);
                op->size = flat_num(flat, i + 5, 100);
                op->costume = (int)flat_num(flat, i + 6, 1);
                TValue refv = flat_slot(flat, i + 7);
                if (ttisint(refv)) {
                    op->target = (int)refv.u.i;
                } else if (ttisnum(refv)) {
                    op->target = (int)refv.u.n;
                } else {
                    op->target = find_stamp_target(e, e->ordered_count_cached, op->x, op->y,
                                                   op->direction, op->size, op->costume);
                }
                op->a = flat_num(flat, i + 8, 1.0);
                i += 8;
            } else if (tag == 4) {
                op->op = S2L_PEN_TEXT;
                TValue textv = flat_slot(flat, i + 2);
                op->text = ttisstring(textv) ? vstr(textv)->data : NULL;
                op->x = flat_num(flat, i + 3, 0);
                op->y = flat_num(flat, i + 4, 0);
                op->size = flat_num(flat, i + 5, 100);
                op->a = flat_num(flat, i + 6, 1.0);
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
    table_setstr(vm, runtime, "pen_n", tv_int(0));
    table_setstr(vm, runtime, "pen_segments", tv_int(0));
    table_setstr(vm, runtime, "pen_stamp_n", tv_int(0));
    table_setstr(vm, runtime, "pen_tail_n", tv_int(-1));
    table_setstr(vm, runtime, "pen_tail_target", tv_bool(0));
    e->pen_seen = 0;
    e->frame.pen_op_count = op_count;
    e->frame.pen_ops = e->pen_ops;
    e->frame.pen_count = pen_count;
    e->frame.pen_hash = tbl_num(vm, runtime, "pen_hash", 0);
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

void free_marks(s2l_engine *e)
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

int fill_frame(s2l_engine *e)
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
    if (fill_monitors(e, snapshot) != 0) {
        return -1;
    }
    /* The frame payload is what live play reads. The JSON rendering of it is
     * only wanted by s2l_host_snapshot, so it is built there on demand rather
     * than on every step. */
    e->json_valid = 0;
    return 0;
}
