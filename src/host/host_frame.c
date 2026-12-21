#include "host_frame.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "host_project.h"
#include "host_win32.h"

void host_frame_init(host_frame *frame)
{
    memset(frame, 0, sizeof(*frame));
}

void host_frame_free(host_frame *frame)
{
    if (frame == NULL) {
        return;
    }
    for (int i = 0; i < frame->target_count; i++) {
        host_target_state *target = &frame->targets[i];
        free(target->name);
        free(target->say);
        for (int v = 0; v < target->var_count; v++) {
            free(target->vars[v].key);
            if (target->vars[v].val.kind == HOST_VAL_STR) {
                free(target->vars[v].val.str);
            }
        }
        free(target->vars);
        for (int l = 0; l < target->list_count; l++) {
            free(target->lists[l].key);
            for (int k = 0; k < target->lists[l].count; k++) {
                if (target->lists[l].items[k].kind == HOST_VAL_STR) {
                    free(target->lists[l].items[k].str);
                }
            }
            free(target->lists[l].items);
        }
        free(target->lists);
    }
    free(frame->targets);
    for (int i = 0; i < frame->pen_count; i++) {
        /* pen ops own no strings */
    }
    free(frame->pen);
    for (int i = 0; i < frame->sound_count; i++) {
        free(frame->sounds[i].asset);
    }
    free(frame->sounds);
    for (int i = 0; i < frame->thread_count; i++) {
        free(frame->threads[i].target);
        free(frame->threads[i].script);
    }
    free(frame->threads);
    free(frame->answer);
    memset(frame, 0, sizeof(*frame));
}

void host_frame_reset(host_frame *frame)
{
    host_frame_free(frame);
}

static char *dup_text(const char *text)
{
    if (text == NULL) {
        return NULL;
    }
    size_t len = strlen(text);
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, text, len + 1);
    }
    return copy;
}

static host_val val_from_json(const hj_value *value)
{
    host_val out;
    memset(&out, 0, sizeof(out));
    if (value == NULL || value->kind == HJ_NULL) {
        out.kind = HOST_VAL_NULL;
    } else if (value->kind == HJ_NUM) {
        out.kind = HOST_VAL_NUM;
        out.num = value->num;
    } else if (value->kind == HJ_BOOL) {
        out.kind = HOST_VAL_BOOL;
        out.num = value->boolean ? 1.0 : 0.0;
    } else if (value->kind == HJ_STR) {
        out.kind = HOST_VAL_STR;
        out.str = dup_text(value->str);
    } else {
        out.kind = HOST_VAL_NULL;
    }
    return out;
}

static void read_effects(const hj_value *effects, host_effects *out)
{
    memset(out, 0, sizeof(*out));
    if (effects == NULL) {
        return;
    }
    if (effects->kind == HJ_OBJ) {
        for (int i = 0; i < effects->count; i++) {
            const char *key = effects->keys[i];
            double value = hj_num(effects->items[i], 0.0);
            if (strcmp(key, "color") == 0 || strcmp(key, "COLOR") == 0) {
                out->color = value;
                out->have |= HOST_FX_COLOR;
            } else if (strcmp(key, "ghost") == 0) {
                out->ghost = value;
                out->have |= HOST_FX_GHOST;
            } else if (strcmp(key, "brightness") == 0) {
                out->brightness = value;
                out->have |= HOST_FX_BRIGHTNESS;
            } else if (strcmp(key, "saturation") == 0) {
                out->saturation = value;
                out->have |= HOST_FX_SATURATION;
            } else if (strcmp(key, "pixelate") == 0) {
                out->pixelate = value;
                out->have |= HOST_FX_PIXELATE;
            } else if (strcmp(key, "fisheye") == 0) {
                out->fisheye = value;
                out->have |= HOST_FX_FISHEYE;
            } else if (strcmp(key, "whirl") == 0) {
                out->whirl = value;
                out->have |= HOST_FX_WHIRL;
            } else if (strcmp(key, "mosaic") == 0) {
                out->mosaic = value;
                out->have |= HOST_FX_MOSAIC;
            }
        }
        return;
    }
    /* Some producers emit effects as an array: ["color", 10, "ghost", 50]. */
    if (effects->kind == HJ_ARR) {
        for (int i = 0; i + 1 < effects->count; i += 2) {
            const char *key = hj_str(effects->items[i], NULL);
            double value = hj_num(effects->items[i + 1], 0.0);
            if (key == NULL) {
                continue;
            }
            if (strcmp(key, "color") == 0) {
                out->color = value;
                out->have |= HOST_FX_COLOR;
            } else if (strcmp(key, "ghost") == 0) {
                out->ghost = value;
                out->have |= HOST_FX_GHOST;
            } else if (strcmp(key, "brightness") == 0) {
                out->brightness = value;
                out->have |= HOST_FX_BRIGHTNESS;
            } else if (strcmp(key, "saturation") == 0) {
                out->saturation = value;
                out->have |= HOST_FX_SATURATION;
            }
        }
    }
}

static int read_vars(const hj_value *vars, host_target_state *target)
{
    int count = hj_count(vars);
    if (count <= 0) {
        return 0;
    }
    target->vars = (host_named_val *)calloc((size_t)count, sizeof(host_named_val));
    if (target->vars == NULL) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        target->vars[i].key = dup_text(vars->keys[i]);
        target->vars[i].val = val_from_json(vars->items[i]);
    }
    target->var_count = count;
    return 0;
}

static int read_lists(const hj_value *lists, host_target_state *target)
{
    int count = hj_count(lists);
    if (count <= 0) {
        return 0;
    }
    target->lists = (host_list *)calloc((size_t)count, sizeof(host_list));
    if (target->lists == NULL) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        host_list *list = &target->lists[i];
        const hj_value *array = lists->items[i];
        list->key = dup_text(lists->keys[i]);
        int items = hj_count(array);
        if (items > 0) {
            list->items = (host_val *)calloc((size_t)items, sizeof(host_val));
            if (list->items == NULL) {
                return -1;
            }
            for (int k = 0; k < items; k++) {
                list->items[k] = val_from_json(hj_at(array, k));
            }
        }
        list->count = items;
    }
    target->list_count = count;
    return 0;
}

static int read_pen(const hj_value *pen, host_frame *frame)
{
    int count = hj_count(pen);
    if (count <= 0) {
        return 0;
    }
    frame->pen = (host_pen_op *)calloc((size_t)count, sizeof(host_pen_op));
    if (frame->pen == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *op = hj_at(pen, i);
        if (op == NULL || op->kind != HJ_OBJ) {
            continue;
        }
        host_pen_op *slot = &frame->pen[made];
        memset(slot, 0, sizeof(*slot));
        slot->target = -1;
        const char *kind = hj_str(hj_get(op, "op"), NULL);
        if (kind != NULL) {
            frame->pen_cumulative = 0;
            if (strcmp(kind, "clear") == 0) {
                slot->kind = HOST_PEN_CLEAR;
            } else if (strcmp(kind, "line") == 0) {
                slot->kind = HOST_PEN_LINE;
                slot->x1 = hj_num(hj_get(op, "x1"), 0.0);
                slot->y1 = hj_num(hj_get(op, "y1"), 0.0);
                slot->x2 = hj_num(hj_get(op, "x2"), 0.0);
                slot->y2 = hj_num(hj_get(op, "y2"), 0.0);
            } else if (strcmp(kind, "dot") == 0 || strcmp(kind, "point") == 0) {
                slot->kind = HOST_PEN_DOT;
                slot->x1 = hj_num(hj_get(op, "x"), hj_num(hj_get(op, "x1"), 0.0));
                slot->y1 = hj_num(hj_get(op, "y"), hj_num(hj_get(op, "y1"), 0.0));
            } else if (strcmp(kind, "stamp") == 0) {
                slot->kind = HOST_PEN_STAMP;
                slot->x1 = hj_num(hj_get(op, "x"), 0.0);
                slot->y1 = hj_num(hj_get(op, "y"), 0.0);
                slot->target = (int)hj_num(hj_get(op, "target"), -1.0);
                slot->costume = (int)hj_num(hj_get(op, "costume"), 0.0);
                slot->stamp_size = hj_num(hj_get(op, "size"), 100.0);
                slot->direction = hj_num(hj_get(op, "direction"), 90.0);
            } else {
                continue;
            }
            slot->color = (unsigned)hj_num(hj_get(op, "color"), 0.0);
            slot->alpha = hj_num(hj_get(op, "a"), 1.0);
            slot->size = hj_num(hj_get(op, "size"), 1.0);
            made++;
            continue;
        }
        /* Section 4.1 form: a full stroke list of {x1,y1,x2,y2,color,size}. */
        const hj_value *x1 = hj_get(op, "x1");
        if (x1 == NULL) {
            continue;
        }
        frame->pen_cumulative = 1;
        slot->kind = HOST_PEN_LINE;
        slot->x1 = hj_num(x1, 0.0);
        slot->y1 = hj_num(hj_get(op, "y1"), 0.0);
        slot->x2 = hj_num(hj_get(op, "x2"), 0.0);
        slot->y2 = hj_num(hj_get(op, "y2"), 0.0);
        slot->color = (unsigned)hj_num(hj_get(op, "color"), 0.0);
        slot->alpha = hj_num(hj_get(op, "a"), 1.0);
        slot->size = hj_num(hj_get(op, "size"), 1.0);
        made++;
    }
    frame->pen_count = made;
    return 0;
}

static int read_sounds(const hj_value *sounds, host_frame *frame)
{
    int count = hj_count(sounds);
    if (count <= 0) {
        return 0;
    }
    frame->sounds = (host_sound_event *)calloc((size_t)count, sizeof(host_sound_event));
    if (frame->sounds == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *sound = hj_at(sounds, i);
        if (sound == NULL || sound->kind != HJ_OBJ) {
            continue;
        }
        const char *asset = hj_str(hj_get(sound, "asset"), NULL);
        if (asset == NULL) {
            continue;
        }
        host_sound_event *slot = &frame->sounds[made];
        slot->asset = dup_text(asset);
        slot->volume = hj_num(hj_get(sound, "volume"), 100.0);
        slot->loops = (int)hj_num(hj_get(sound, "loops"), 0.0);
        slot->target = (int)hj_num(hj_get(sound, "target"), -1.0);
        made++;
    }
    frame->sound_count = made;
    return 0;
}

static int read_threads(const hj_value *threads, host_frame *frame)
{
    int count = hj_count(threads);
    if (count <= 0) {
        return 0;
    }
    frame->threads = (host_thread_info *)calloc((size_t)count, sizeof(host_thread_info));
    if (frame->threads == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *thread = hj_at(threads, i);
        if (thread == NULL || thread->kind != HJ_OBJ) {
            continue;
        }
        host_thread_info *slot = &frame->threads[made];
        slot->target = dup_text(hj_str(hj_get(thread, "target"), ""));
        slot->script = dup_text(hj_str(hj_get(thread, "script"), ""));
        const char *state = hj_str(hj_get(thread, "state"), "running");
        if (strcmp(state, "waiting") == 0) {
            slot->state = HOST_THREAD_WAITING;
        } else if (strcmp(state, "done") == 0) {
            slot->state = HOST_THREAD_DONE;
        } else {
            slot->state = HOST_THREAD_RUNNING;
        }
        slot->line = (int)hj_num(hj_get(thread, "line"), 0.0);
        slot->warp = hj_bool(hj_get(thread, "warp"), 0);
        made++;
    }
    frame->thread_count = made;
    return 0;
}

int host_trace_parse_opts(const char *line, size_t len, int want_lists, host_frame *out,
                          char *err, size_t errlen)
{
    /* S2L_PROFILE splits the parse cost: JSON DOM build vs conversion into
     * host_frame structures, printed every 60 lines. */
    static int prof_on = -1;
    static double prof_json, prof_convert;
    static double prof_targets, prof_vars, prof_lists, prof_pen, prof_domfree, prof_reset;
    static int prof_calls;
    double prof_start = 0.0;
    if (prof_on < 0) {
        prof_on = getenv("S2L_PROFILE") != NULL;
    }
    if (prof_on) {
        prof_start = host_window_seconds();
    }
    hj_value *root = hj_parse(line, len, err, errlen);
    if (root == NULL) {
        return -1;
    }
    if (prof_on) {
        prof_json += (host_window_seconds() - prof_start) * 1000.0;
        prof_start = host_window_seconds();
    }
    host_frame frame;
    host_frame_init(&frame);
    frame.frame = (int)hj_num(hj_get(root, "frame"), 0.0);
    frame.timer = hj_num(hj_get(root, "timer"), 0.0);
    frame.clones = (int)hj_num(hj_get(root, "clones"), 0.0);
    frame.answer = dup_text(hj_str(hj_get(root, "answer"), ""));
    const hj_value *mouse = hj_get(root, "mouse");
    frame.mouse_x = hj_num(hj_get(mouse, "x"), 0.0);
    frame.mouse_y = hj_num(hj_get(mouse, "y"), 0.0);
    frame.mouse_down = hj_bool(hj_get(mouse, "down"), 0);

    const hj_value *targets = hj_get(root, "targets");
    int count = hj_count(targets);
    if (count <= 0) {
        hj_free(root);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "trace line has no targets");
        }
        return -1;
    }
    frame.targets = (host_target_state *)calloc((size_t)count, sizeof(host_target_state));
    if (frame.targets == NULL) {
        hj_free(root);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory");
        }
        return -1;
    }
    frame.target_count = count;
    int ok = 1;
    double t_targets = prof_on ? host_window_seconds() : 0.0;
    for (int i = 0; i < count && ok; i++) {
        const hj_value *source = hj_at(targets, i);
        if (source == NULL || source->kind != HJ_OBJ) {
            ok = 0;
            break;
        }
        host_target_state *target = &frame.targets[i];
        target->name = dup_text(hj_str(hj_get(source, "name"), ""));
        target->clone = hj_bool(hj_get(source, "clone"), 0);
        target->def_index = -1;
        target->x = hj_num(hj_get(source, "x"), 0.0);
        target->y = hj_num(hj_get(source, "y"), 0.0);
        target->direction = hj_num(hj_get(source, "direction"), 90.0);
        target->size = hj_num(hj_get(source, "size"), 100.0);
        target->volume = hj_num(hj_get(source, "volume"), 100.0);
        target->visible = hj_bool(hj_get(source, "visible"), 1);
        target->pen_down = hj_bool(hj_get(source, "pen_down"), 0);
        target->costume = (int)hj_num(hj_get(source, "costume"), 1.0);
        const char *say = hj_str(hj_get(source, "say"), NULL);
        if (say != NULL && say[0] != '\0') {
            target->say = dup_text(say);
        }
        const char *say_kind = hj_str(hj_get(source, "say_kind"), "say");
        target->say_think = strcmp(say_kind, "think") == 0;
        read_effects(hj_get(source, "effects"), &target->fx);
        double t_vars = prof_on ? host_window_seconds() : 0.0;
        if (read_vars(hj_get(source, "variables"), target) != 0) {
            ok = 0;
        }
        if (prof_on) {
            double now = host_window_seconds();
            prof_vars += (now - t_vars) * 1000.0;
            t_vars = now;
        }
        if (ok && want_lists && read_lists(hj_get(source, "lists"), target) != 0) {
            ok = 0;
        }
        if (prof_on) {
            prof_lists += (host_window_seconds() - t_vars) * 1000.0;
        }
    }
    if (prof_on) {
        prof_targets += (host_window_seconds() - t_targets) * 1000.0;
        t_targets = host_window_seconds();
    }
    if (ok && read_pen(hj_get(root, "pen"), &frame) != 0) {
        ok = 0;
    }
    if (prof_on) {
        prof_pen += (host_window_seconds() - t_targets) * 1000.0;
        t_targets = host_window_seconds();
    }
    if (ok && read_sounds(hj_get(root, "sounds"), &frame) != 0) {
        ok = 0;
    }
    if (ok && read_threads(hj_get(root, "threads"), &frame) != 0) {
        ok = 0;
    }
    hj_free(root);
    if (prof_on) {
        prof_domfree += (host_window_seconds() - t_targets) * 1000.0;
        prof_convert += (host_window_seconds() - prof_start) * 1000.0;
        prof_calls++;
        if (prof_calls % 60 == 0) {
            double jsmn_ms = 0.0, dom_ms = 0.0;
            long dom_allocs = 0;
            hj_profile(&jsmn_ms, &dom_ms, &dom_allocs);
            fprintf(stderr,
                    "trace-parse: %d lines, json %.2f ms (jsmn %.2f, dom %.2f), "
                    "convert %.2f ms (targets %.2f, vars %.2f, lists %.2f, pen %.2f), "
                    "dom-free %.2f ms, frame-free %.2f ms/line, dom objects/line %ld\n",
                    prof_calls, prof_json / prof_calls, jsmn_ms / prof_calls,
                    dom_ms / prof_calls, prof_convert / prof_calls,
                    prof_targets / prof_calls, prof_vars / prof_calls,
                    prof_lists / prof_calls, prof_pen / prof_calls,
                    prof_domfree / prof_calls, prof_reset / prof_calls,
                    dom_allocs / prof_calls);
        }
    }
    if (!ok) {
        host_frame_free(&frame);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory parsing trace line");
        }
        return -1;
    }
    if (prof_on) {
        double t_reset = host_window_seconds();
        host_frame_reset(out);
        prof_reset += (host_window_seconds() - t_reset) * 1000.0;
    } else {
        host_frame_reset(out);
    }
    *out = frame;
    return 0;
}

int host_trace_parse(const char *line, size_t len, host_frame *out, char *err, size_t errlen)
{
    return host_trace_parse_opts(line, len, 1, out, err, errlen);
}

int host_frame_find_target(const host_frame *frame, const char *name, int clone)
{
    if (frame == NULL || name == NULL) {
        return -1;
    }
    for (int i = 0; i < frame->target_count; i++) {
        if (frame->targets[i].clone == clone && frame->targets[i].name != NULL &&
            strcmp(frame->targets[i].name, name) == 0) {
            return i;
        }
    }
    return -1;
}

void host_frame_bind(host_frame *frame, const struct host_project *project)
{
    if (frame == NULL || project == NULL) {
        return;
    }
    for (int i = 0; i < frame->target_count; i++) {
        const char *name = frame->targets[i].name;
        frame->targets[i].def_index = host_project_target_index(project, name);
    }
}
