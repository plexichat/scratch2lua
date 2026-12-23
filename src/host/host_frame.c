#include "host_frame.h"
#include "host_frame_tokens.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "host_project.h"
#include "host_win32.h"

/* Internal phase profiling, active when S2L_PROFILE is set in the
 * environment: prints one averaged summary line every 60 parses. The split
 * matters because a trace frame is dominated by list payload the renderer
 * never reads, so "parse is slow" is not actionable without knowing which
 * half of it is the tokenise and which half is the conversion. */
static int frame_prof_on(void)
{
    static int on = -1;
    if (on < 0) {
        on = getenv("S2L_PROFILE") != NULL;
    }
    return on;
}

static void frame_prof_report(double tokenise_ms, double convert_ms, double reset_ms, size_t bytes)
{
    static double acc_tokenise, acc_convert, acc_reset, acc_bytes;
    static int calls;
    acc_tokenise += tokenise_ms;
    acc_convert += convert_ms;
    acc_reset += reset_ms;
    acc_bytes += (double)bytes;
    if (++calls < 60) {
        return;
    }
    fprintf(stderr,
            "frame-parse: %d lines, %.2f MB/line | tokenise %.2f ms  convert %.2f ms"
            "  reset %.2f ms  total %.2f ms\n",
            calls, acc_bytes / (double)calls / (1024.0 * 1024.0), acc_tokenise / calls,
            acc_convert / calls, acc_reset / calls,
            (acc_tokenise + acc_convert + acc_reset) / calls);
    acc_tokenise = acc_convert = acc_reset = acc_bytes = 0.0;
    calls = 0;
}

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
            host_list *list = &target->lists[l];
            free(list->key);
            /* Free whatever was allocated, whoever allocated it. The binary
             * codec and the engine bridge fill items[] without going through
             * the lazy path, so the flag alone would leak their payloads. */
            if (list->items != NULL) {
                for (int k = 0; k < list->count; k++) {
                    if (list->items[k].kind == HOST_VAL_STR) {
                        free(list->items[k].str);
                    }
                }
                free(list->items);
            }
        }
        free(target->lists);
    }
    free(frame->targets);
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
    if (frame->monitors != NULL) {
        for (int i = 0; i < frame->monitor_count; i++) {
            host_monitor *monitor = &frame->monitors[i];
            free(monitor->id);
            free(monitor->opcode);
            free(monitor->label);
            free(monitor->sprite_name);
            free(monitor->mode);
            free(monitor->value);
            if (monitor->items != NULL) {
                for (int k = 0; k < monitor->item_count; k++) {
                    free(monitor->items[k]);
                }
                free(monitor->items);
            }
        }
    }
    free(frame->monitors);
    free(frame->question);
    free(frame->answer);
    memset(frame, 0, sizeof(*frame));
}

void host_frame_reset(host_frame *frame)
{
    host_frame_free(frame);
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

static void read_effects(const char *text, const jsmntok_t *t, int i, host_effects *out)
{
    memset(out, 0, sizeof(*out));
    if (i < 0) {
        return;
    }
    if (t[i].type == JSMN_OBJECT) {
        int j = i + 1;
        for (int k = 0; k < t[i].size; k++) {
            int key = j;
            int val = j + 1;
            double value = tok_num(text, t, val, 0.0);
            if (tok_key_is(text, t, key, "color") || tok_key_is(text, t, key, "COLOR")) {
                out->color = value;
                out->have |= HOST_FX_COLOR;
            } else if (tok_key_is(text, t, key, "ghost")) {
                out->ghost = value;
                out->have |= HOST_FX_GHOST;
            } else if (tok_key_is(text, t, key, "brightness")) {
                out->brightness = value;
                out->have |= HOST_FX_BRIGHTNESS;
            } else if (tok_key_is(text, t, key, "saturation")) {
                out->saturation = value;
                out->have |= HOST_FX_SATURATION;
            } else if (tok_key_is(text, t, key, "pixelate")) {
                out->pixelate = value;
                out->have |= HOST_FX_PIXELATE;
            } else if (tok_key_is(text, t, key, "fisheye")) {
                out->fisheye = value;
                out->have |= HOST_FX_FISHEYE;
            } else if (tok_key_is(text, t, key, "whirl")) {
                out->whirl = value;
                out->have |= HOST_FX_WHIRL;
            } else if (tok_key_is(text, t, key, "mosaic")) {
                out->mosaic = value;
                out->have |= HOST_FX_MOSAIC;
            }
            j = tok_end(t, val);
        }
        return;
    }
    /* Some producers emit effects as an array: ["color", 10, "ghost", 50]. */
    if (t[i].type == JSMN_ARRAY) {
        int j = i + 1;
        for (int k = 0; k + 1 < t[i].size; k += 2) {
            int key = j;
            int val = j + 1;
            double value = tok_num(text, t, val, 0.0);
            if (tok_key_is(text, t, key, "color")) {
                out->color = value;
                out->have |= HOST_FX_COLOR;
            } else if (tok_key_is(text, t, key, "ghost")) {
                out->ghost = value;
                out->have |= HOST_FX_GHOST;
            } else if (tok_key_is(text, t, key, "brightness")) {
                out->brightness = value;
                out->have |= HOST_FX_BRIGHTNESS;
            } else if (tok_key_is(text, t, key, "saturation")) {
                out->saturation = value;
                out->have |= HOST_FX_SATURATION;
            }
            j = tok_end(t, val);
        }
    }
}

static int read_vars(const char *text, const jsmntok_t *t, int i, host_target_state *target)
{
    if (i < 0 || t[i].type != JSMN_OBJECT || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    target->vars = (host_named_val *)calloc((size_t)count, sizeof(host_named_val));
    if (target->vars == NULL) {
        return -1;
    }
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int key = j;
        int val = j + 1;
        host_named_val *slot = &target->vars[made];
        slot->key = tok_str_dup(text, t, key);
        if (t[val].type == JSMN_STRING) {
            slot->val.kind = HOST_VAL_STR;
            slot->val.str = tok_str_dup(text, t, val);
        } else if (t[val].type == JSMN_PRIMITIVE) {
            int n = t[val].end - t[val].start;
            if (n == 4 && memcmp(text + t[val].start, "true", 4) == 0) {
                slot->val.kind = HOST_VAL_BOOL;
                slot->val.num = 1.0;
            } else if (n == 5 && memcmp(text + t[val].start, "false", 5) == 0) {
                slot->val.kind = HOST_VAL_BOOL;
                slot->val.num = 0.0;
            } else if (n == 4 && memcmp(text + t[val].start, "null", 4) == 0) {
                slot->val.kind = HOST_VAL_NULL;
            } else {
                slot->val.kind = HOST_VAL_NUM;
                slot->val.num = tok_num(text, t, val, 0.0);
            }
        } else {
            slot->val.kind = HOST_VAL_NULL;
        }
        made++;
        j = tok_end(t, val);
    }
    target->var_count = made;
    return 0;
}

/* Lists are recorded, not read: the renderer never looks at them, and on a
 * software-3D project they are 90%+ of the frame's bytes. The byte range
 * points into the frame source's line buffer, which stays alive until the
 * next parse; host_frame_materialise_lists() turns one target's ranges into
 * values when the inspector asks for them. */
static int read_lists(const char *text, const jsmntok_t *t, int i, host_target_state *target)
{
    if (i < 0 || t[i].type != JSMN_OBJECT || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    target->lists = (host_list *)calloc((size_t)count, sizeof(host_list));
    if (target->lists == NULL) {
        return -1;
    }
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int key = j;
        int val = j + 1;
        host_list *list = &target->lists[made];
        list->key = tok_str_dup(text, t, key);
        list->count = t[val].type == JSMN_ARRAY ? t[val].size : 0;
        list->raw = text + t[val].start;
        list->raw_len = t[val].end - t[val].start;
        list->materialised = list->count == 0;
        made++;
        j = tok_end(t, val);
    }
    target->list_count = made;
    return 0;
}

int host_frame_materialise_lists(host_frame *frame, int target_index)
{
    if (frame == NULL || target_index < 0 || target_index >= frame->target_count) {
        return -1;
    }
    host_target_state *target = &frame->targets[target_index];
    for (int l = 0; l < target->list_count; l++) {
        host_list *list = &target->lists[l];
        if (list->materialised || list->raw == NULL) {
            continue;
        }
        char err[128];
        hj_value *array = hj_parse(list->raw, (size_t)list->raw_len, err, sizeof(err));
        if (array == NULL || array->kind != HJ_ARR) {
            hj_free(array);
            return -1;
        }
        int items = array->count;
        if (items > 0) {
            list->items = (host_val *)calloc((size_t)items, sizeof(host_val));
            if (list->items == NULL) {
                hj_free(array);
                return -1;
            }
            for (int k = 0; k < items; k++) {
                list->items[k] = val_from_json(array->items[k]);
            }
        }
        list->count = items;
        list->materialised = 1;
        hj_free(array);
    }
    return 0;
}

static int read_pen(const char *text, const jsmntok_t *t, int i, host_frame *frame)
{
    if (i < 0 || t[i].type != JSMN_ARRAY || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    frame->pen = (host_pen_op *)calloc((size_t)count, sizeof(host_pen_op));
    if (frame->pen == NULL) {
        return -1;
    }
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int op = j;
        j = tok_end(t, op);
        if (t[op].type != JSMN_OBJECT) {
            continue;
        }
        /* One pass over the op's keys. A live Mast 3D frame carries 41,732 pen
         * ops, so looking each field up separately was 35 redundant key scans
         * per op. */
        int kind_tok = -1, x1_tok = -1, y1_tok = -1, x2_tok = -1, y2_tok = -1;
        int x_tok = -1, y_tok = -1, size_tok = -1, a_tok = -1, color_tok = -1;
        int target_tok = -1, costume_tok = -1, direction_tok = -1;
        int cursor = op + 1;
        for (int f = 0; f < t[op].size; f++) {
            int key = cursor;
            int val = cursor + 1;
            cursor = tok_end(t, val);
            if (TOK_KEY_IS(text, t, key, "op")) {
                kind_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "x1")) {
                x1_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "y1")) {
                y1_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "x2")) {
                x2_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "y2")) {
                y2_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "x")) {
                x_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "y")) {
                y_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "size")) {
                size_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "a")) {
                a_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "color")) {
                color_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "target")) {
                target_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "costume")) {
                costume_tok = val;
            } else if (TOK_KEY_IS(text, t, key, "direction")) {
                direction_tok = val;
            }
        }
        host_pen_op *slot = &frame->pen[made];
        slot->target = -1;
        if (kind_tok >= 0) {
            frame->pen_cumulative = 0;
            if (tok_key_is(text, t, kind_tok, "clear")) {
                slot->kind = HOST_PEN_CLEAR;
            } else if (tok_key_is(text, t, kind_tok, "line")) {
                slot->kind = HOST_PEN_LINE;
                slot->x1 = tok_num(text, t, x1_tok, 0.0);
                slot->y1 = tok_num(text, t, y1_tok, 0.0);
                slot->x2 = tok_num(text, t, x2_tok, 0.0);
                slot->y2 = tok_num(text, t, y2_tok, 0.0);
            } else if (tok_key_is(text, t, kind_tok, "dot") ||
                       tok_key_is(text, t, kind_tok, "point")) {
                slot->kind = HOST_PEN_DOT;
                slot->x1 = tok_num(text, t, x_tok, tok_num(text, t, x1_tok, 0.0));
                slot->y1 = tok_num(text, t, y_tok, tok_num(text, t, y1_tok, 0.0));
            } else if (tok_key_is(text, t, kind_tok, "stamp")) {
                slot->kind = HOST_PEN_STAMP;
                slot->x1 = tok_num(text, t, x_tok, 0.0);
                slot->y1 = tok_num(text, t, y_tok, 0.0);
                slot->target = (int)tok_num(text, t, target_tok, -1.0);
                slot->costume = (int)tok_num(text, t, costume_tok, 0.0);
                slot->stamp_size = tok_num(text, t, size_tok, 100.0);
                slot->direction = tok_num(text, t, direction_tok, 90.0);
            } else {
                continue;
            }
            slot->color = (unsigned)tok_num(text, t, color_tok, 0.0);
            slot->alpha = tok_num(text, t, a_tok, 1.0);
            slot->size = tok_num(text, t, size_tok, 1.0);
            made++;
            continue;
        }
        /* Section 4.1 form: a full stroke list of {x1,y1,x2,y2,color,size}. */
        if (x1_tok < 0) {
            continue;
        }
        frame->pen_cumulative = 1;
        slot->kind = HOST_PEN_LINE;
        slot->x1 = tok_num(text, t, x1_tok, 0.0);
        slot->y1 = tok_num(text, t, y1_tok, 0.0);
        slot->x2 = tok_num(text, t, x2_tok, 0.0);
        slot->y2 = tok_num(text, t, y2_tok, 0.0);
        slot->color = (unsigned)tok_num(text, t, color_tok, 0.0);
        slot->alpha = tok_num(text, t, a_tok, 1.0);
        slot->size = tok_num(text, t, size_tok, 1.0);
        made++;
    }
    frame->pen_count = made;
    return 0;
}

static int read_sounds(const char *text, const jsmntok_t *t, int i, host_frame *frame)
{
    if (i < 0 || t[i].type != JSMN_ARRAY || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    frame->sounds = (host_sound_event *)calloc((size_t)count, sizeof(host_sound_event));
    if (frame->sounds == NULL) {
        return -1;
    }
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int sound = j;
        j = tok_end(t, sound);
        if (t[sound].type != JSMN_OBJECT) {
            continue;
        }
        char *asset = tok_str_dup(text, t, tok_get(text, t, sound, "asset"));
        if (asset == NULL) {
            continue;
        }
        host_sound_event *slot = &frame->sounds[made];
        slot->asset = asset;
        slot->volume = tok_num(text, t, tok_get(text, t, sound, "volume"), 100.0);
        slot->loops = (int)tok_num(text, t, tok_get(text, t, sound, "loops"), 0.0);
        slot->target = (int)tok_num(text, t, tok_get(text, t, sound, "target"), -1.0);
        made++;
    }
    frame->sound_count = made;
    return 0;
}

static int read_threads(const char *text, const jsmntok_t *t, int i, host_frame *frame)
{
    if (i < 0 || t[i].type != JSMN_ARRAY || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    frame->threads = (host_thread_info *)calloc((size_t)count, sizeof(host_thread_info));
    if (frame->threads == NULL) {
        return -1;
    }
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int thread = j;
        j = tok_end(t, thread);
        if (t[thread].type != JSMN_OBJECT) {
            continue;
        }
        host_thread_info *slot = &frame->threads[made];
        char *target = tok_str_dup(text, t, tok_get(text, t, thread, "target"));
        char *script = tok_str_dup(text, t, tok_get(text, t, thread, "script"));
        slot->target = target != NULL ? target : dup_text("");
        slot->script = script != NULL ? script : dup_text("");
        int state = tok_get(text, t, thread, "state");
        if (state >= 0 && tok_key_is(text, t, state, "waiting")) {
            slot->state = HOST_THREAD_WAITING;
        } else if (state >= 0 && tok_key_is(text, t, state, "done")) {
            slot->state = HOST_THREAD_DONE;
        } else {
            slot->state = HOST_THREAD_RUNNING;
        }
        slot->line = (int)tok_num(text, t, tok_get(text, t, thread, "line"), 0.0);
        slot->warp = tok_bool(text, t, tok_get(text, t, thread, "warp"), 0);
        made++;
    }
    frame->thread_count = made;
    return 0;
}

static int read_monitors(const char *text, const jsmntok_t *t, int i, host_frame *frame)
{
    if (i < 0 || t[i].type != JSMN_ARRAY || t[i].size <= 0) {
        return 0;
    }
    int count = t[i].size;
    frame->monitors = (host_monitor *)calloc((size_t)count, sizeof(host_monitor));
    if (frame->monitors == NULL) {
        return -1;
    }
    frame->monitor_count = count;
    int made = 0;
    int j = i + 1;
    for (int k = 0; k < count; k++) {
        int monitor = j;
        j = tok_end(t, monitor);
        if (t[monitor].type != JSMN_OBJECT) {
            continue;
        }
        host_monitor *slot = &frame->monitors[made];
        slot->id = tok_str_dup(text, t, tok_get(text, t, monitor, "id"));
        slot->opcode = tok_str_dup(text, t, tok_get(text, t, monitor, "opcode"));
        slot->label = tok_str_dup(text, t, tok_get(text, t, monitor, "label"));
        slot->sprite_name = tok_str_dup(text, t, tok_get(text, t, monitor, "sprite_name"));
        slot->mode = tok_str_dup(text, t, tok_get(text, t, monitor, "mode"));
        slot->category = (int)tok_num(text, t, tok_get(text, t, monitor, "category"), 0.0);
        slot->x = tok_num(text, t, tok_get(text, t, monitor, "x"), 0.0);
        slot->y = tok_num(text, t, tok_get(text, t, monitor, "y"), 0.0);
        slot->has_position = tok_bool(text, t, tok_get(text, t, monitor, "has_position"), 0);
        slot->visible = tok_bool(text, t, tok_get(text, t, monitor, "visible"), 1);
        slot->width = tok_num(text, t, tok_get(text, t, monitor, "width"), 0.0);
        slot->height = tok_num(text, t, tok_get(text, t, monitor, "height"), 0.0);
        slot->slider_min = tok_num(text, t, tok_get(text, t, monitor, "slider_min"), 0.0);
        slot->slider_max = tok_num(text, t, tok_get(text, t, monitor, "slider_max"), 100.0);
        slot->is_discrete = tok_bool(text, t, tok_get(text, t, monitor, "is_discrete"), 1);
        slot->value = tok_str_dup(text, t, tok_get(text, t, monitor, "value"));
        int items = tok_get(text, t, monitor, "items");
        if (items >= 0 && t[items].type == JSMN_ARRAY && t[items].size > 0) {
            int n = t[items].size;
            slot->items = (char **)calloc((size_t)n, sizeof(char *));
            if (slot->items == NULL) {
                return -1;
            }
            int at = 0;
            int cursor = items + 1;
            for (int m = 0; m < n; m++) {
                int item = cursor;
                cursor = tok_end(t, item);
                char *str = tok_str_dup(text, t, item);
                if (str != NULL) {
                    slot->items[at++] = str;
                }
            }
            slot->item_count = at;
        }
        made++;
    }
    frame->monitor_count = made;
    return 0;
}

int host_trace_parse_opts(const char *line, size_t len, int want_lists, host_frame *out,
                          char *err, size_t errlen)
{
    static trace_tokens tokens;
    int prof = frame_prof_on();
    double prof_t0 = prof ? host_window_seconds() : 0.0;
    if (tokens_build(&tokens, line, len, err, errlen) != 0) {
        return -1;
    }
    const char *text = line;
    const jsmntok_t *t = tokens.toks;
    if (tokens.count <= 0 || t[0].type != JSMN_OBJECT) {
        snprintf(err, errlen, "trace line is not a JSON object");
        return -1;
    }
    double prof_tokenise = prof ? (host_window_seconds() - prof_t0) * 1000.0 : 0.0;
    if (prof) {
        prof_t0 = host_window_seconds();
    }

    host_frame frame;
    host_frame_init(&frame);
    frame.frame = (int)tok_num(text, t, tok_get(text, t, 0, "frame"), 0.0);
    frame.timer = tok_num(text, t, tok_get(text, t, 0, "timer"), 0.0);
    frame.clones = (int)tok_num(text, t, tok_get(text, t, 0, "clones"), 0.0);
    frame.answer = tok_str_dup(text, t, tok_get(text, t, 0, "answer"));
    frame.question = tok_str_dup(text, t, tok_get(text, t, 0, "question"));
    frame.question_in_bubble = tok_bool(text, t, tok_get(text, t, 0, "question_in_bubble"), 0);
    int mouse = tok_get(text, t, 0, "mouse");
    frame.mouse_x = tok_num(text, t, tok_get(text, t, mouse, "x"), 0.0);
    frame.mouse_y = tok_num(text, t, tok_get(text, t, mouse, "y"), 0.0);
    frame.mouse_down = tok_bool(text, t, tok_get(text, t, mouse, "down"), 0);

    int targets = tok_get(text, t, 0, "targets");
    int count = targets >= 0 && t[targets].type == JSMN_ARRAY ? t[targets].size : 0;
    if (count <= 0) {
        snprintf(err, errlen, "trace line has no targets");
        return -1;
    }
    frame.targets = (host_target_state *)calloc((size_t)count, sizeof(host_target_state));
    if (frame.targets == NULL) {
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    frame.target_count = count;
    int ok = 1;
    int cursor = targets + 1;
    for (int i = 0; i < count && ok; i++) {
        int source = cursor;
        cursor = tok_end(t, source);
        if (t[source].type != JSMN_OBJECT) {
            ok = 0;
            break;
        }
        host_target_state *target = &frame.targets[i];
        target->def_index = -1;
        target->direction = 90.0;
        target->size = 100.0;
        target->volume = 100.0;
        target->visible = 1;
        target->costume = 1;
        int j = source + 1;
        for (int k = 0; k < t[source].size; k++) {
            int key = j;
            int val = j + 1;
            j = tok_end(t, val);
            if (tok_key_is(text, t, key, "name")) {
                target->name = tok_str_dup(text, t, val);
            } else if (tok_key_is(text, t, key, "clone")) {
                target->clone = tok_bool(text, t, val, 0);
            } else if (tok_key_is(text, t, key, "x")) {
                target->x = tok_num(text, t, val, 0.0);
            } else if (tok_key_is(text, t, key, "y")) {
                target->y = tok_num(text, t, val, 0.0);
            } else if (tok_key_is(text, t, key, "direction")) {
                target->direction = tok_num(text, t, val, 90.0);
            } else if (tok_key_is(text, t, key, "size")) {
                target->size = tok_num(text, t, val, 100.0);
            } else if (tok_key_is(text, t, key, "volume")) {
                target->volume = tok_num(text, t, val, 100.0);
            } else if (tok_key_is(text, t, key, "visible")) {
                target->visible = tok_bool(text, t, val, 1);
            } else if (tok_key_is(text, t, key, "pen_down")) {
                target->pen_down = tok_bool(text, t, val, 0);
            } else if (tok_key_is(text, t, key, "costume")) {
                target->costume = (int)tok_num(text, t, val, 1.0);
            } else if (tok_key_is(text, t, key, "say")) {
                char *say = tok_str_dup(text, t, val);
                if (say != NULL && say[0] != '\0') {
                    target->say = say;
                } else {
                    free(say);
                }
            } else if (tok_key_is(text, t, key, "say_kind")) {
                target->say_think = tok_key_is(text, t, val, "think");
            } else if (tok_key_is(text, t, key, "effects")) {
                read_effects(text, t, val, &target->fx);
            } else if (tok_key_is(text, t, key, "variables")) {
                if (read_vars(text, t, val, target) != 0) {
                    ok = 0;
                }
            } else if (tok_key_is(text, t, key, "lists")) {
                if (read_lists(text, t, val, target) != 0) {
                    ok = 0;
                }
            }
        }
        if (target->name == NULL) {
            target->name = dup_text("");
        }
    }
    if (ok && read_pen(text, t, tok_get(text, t, 0, "pen"), &frame) != 0) {
        ok = 0;
    }
    if (ok && read_sounds(text, t, tok_get(text, t, 0, "sounds"), &frame) != 0) {
        ok = 0;
    }
    if (ok && read_threads(text, t, tok_get(text, t, 0, "threads"), &frame) != 0) {
        ok = 0;
    }
    if (ok && read_monitors(text, t, tok_get(text, t, 0, "monitors"), &frame) != 0) {
        ok = 0;
    }
    /* want_lists is the caller saying it will read list contents. The reader
     * leaves them as byte ranges by default because the renderer never looks
     * at them; the inspector materialises the one target it shows. */
    if (ok && want_lists) {
        for (int i = 0; i < frame.target_count && ok; i++) {
            if (host_frame_materialise_lists(&frame, i) != 0) {
                ok = 0;
            }
        }
    }
    double prof_convert = prof ? (host_window_seconds() - prof_t0) * 1000.0 : 0.0;
    if (!ok) {
        host_frame_free(&frame);
        snprintf(err, errlen, "out of memory parsing trace line");
        return -1;
    }
    if (prof) {
        prof_t0 = host_window_seconds();
    }
    host_frame_reset(out);
    *out = frame;
    if (prof) {
        frame_prof_report(prof_tokenise, prof_convert,
                          (host_window_seconds() - prof_t0) * 1000.0, len);
    }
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
