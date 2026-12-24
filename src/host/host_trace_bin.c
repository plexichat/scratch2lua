#include "host_trace_bin.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Byte-packed little-endian codec. Every multi-byte field goes through
 * memcpy into or out of a local of the exact type — never a pointer cast
 * into the byte stream: the packing is unaligned by construction, and x86
 * tolerance must not leak into stricter targets. */

/* ---- growable output buffer ---- */

void s2l_bin_buf_free(s2l_bin_buf *buf)
{
    if (buf != NULL) {
        free(buf->data);
        buf->data = NULL;
        buf->len = 0;
        buf->cap = 0;
    }
}

static int buf_reserve(s2l_bin_buf *buf, size_t need, char *err, size_t errlen)
{
    if (buf->failed) {
        return -1;
    }
    if (need <= buf->cap - buf->len) {
        return 0;
    }
    size_t cap = buf->cap > 0 ? buf->cap : 4096;
    while (cap - buf->len < need) {
        cap *= 2;
    }
    uint8_t *grown = (uint8_t *)realloc(buf->data, cap);
    if (grown == NULL) {
        buf->failed = 1;
        if (err != NULL) {
            snprintf(err, errlen, "out of memory writing binary trace");
        }
        return -1;
    }
    buf->data = grown;
    buf->cap = cap;
    return 0;
}

/* Every writer reserves for exactly what it writes, so a call site cannot
 * overflow the buffer by miscounting a bulk reservation. A failed allocation
 * marks the buffer; the frame-level writers report it once at the end. */
static void buf_u8(s2l_bin_buf *buf, uint8_t v)
{
    if (buf_reserve(buf, 1, NULL, 0) != 0) {
        return;
    }
    buf->data[buf->len++] = v;
}

static void buf_u32(s2l_bin_buf *buf, uint32_t v)
{
    if (buf_reserve(buf, 4, NULL, 0) != 0) {
        return;
    }
    memcpy(buf->data + buf->len, &v, 4);
    buf->len += 4;
}

static void buf_i32(s2l_bin_buf *buf, int32_t v)
{
    if (buf_reserve(buf, 4, NULL, 0) != 0) {
        return;
    }
    memcpy(buf->data + buf->len, &v, 4);
    buf->len += 4;
}

static void buf_f64(s2l_bin_buf *buf, double v)
{
    if (buf_reserve(buf, 8, NULL, 0) != 0) {
        return;
    }
    memcpy(buf->data + buf->len, &v, 8);
    buf->len += 8;
}

static void buf_f32(s2l_bin_buf *buf, float v)
{
    if (buf_reserve(buf, 4, NULL, 0) != 0) {
        return;
    }
    memcpy(buf->data + buf->len, &v, 4);
    buf->len += 4;
}

static int buf_str(s2l_bin_buf *buf, const char *text, char *err, size_t errlen)
{
    size_t len = text != NULL ? strlen(text) : 0;
    if (buf_reserve(buf, 4 + len, err, errlen) != 0) {
        return -1;
    }
    buf_u32(buf, (uint32_t)len);
    if (len > 0) {
        memcpy(buf->data + buf->len, text, len);
        buf->len += len;
    }
    return 0;
}

/* ---- reading cursor ---- */

static int cur_bytes(s2l_bin_cursor *cur, size_t need)
{
    return (size_t)(cur->end - cur->p) >= need ? 0 : -1;
}

static uint8_t cur_u8(s2l_bin_cursor *cur, int *rc)
{
    if (*rc != 0 || cur_bytes(cur, 1) != 0) {
        *rc = -1;
        return 0;
    }
    uint8_t v;
    memcpy(&v, cur->p, 1);
    cur->p += 1;
    return v;
}

static uint32_t cur_u32(s2l_bin_cursor *cur, int *rc)
{
    if (*rc != 0 || cur_bytes(cur, 4) != 0) {
        *rc = -1;
        return 0;
    }
    uint32_t v;
    memcpy(&v, cur->p, 4);
    cur->p += 4;
    return v;
}

static int32_t cur_i32(s2l_bin_cursor *cur, int *rc)
{
    return (int32_t)cur_u32(cur, rc);
}

static double cur_f64(s2l_bin_cursor *cur, int *rc)
{
    if (*rc != 0 || cur_bytes(cur, 8) != 0) {
        *rc = -1;
        return 0.0;
    }
    double v;
    memcpy(&v, cur->p, 8);
    cur->p += 8;
    return v;
}

static float cur_f32(s2l_bin_cursor *cur, int *rc)
{
    if (*rc != 0 || cur_bytes(cur, 4) != 0) {
        *rc = -1;
        return 0.0f;
    }
    float v;
    memcpy(&v, cur->p, 4);
    cur->p += 4;
    return v;
}

static char *cur_str(s2l_bin_cursor *cur, int *rc)
{
    if (*rc != 0) {
        return NULL;
    }
    uint32_t len = cur_u32(cur, rc);
    if (*rc != 0 || cur_bytes(cur, len) != 0) {
        *rc = -1;
        return NULL;
    }
    char *text = (char *)malloc((size_t)len + 1);
    if (text == NULL) {
        *rc = -1;
        return NULL;
    }
    if (len > 0) {
        memcpy(text, cur->p, len);
    }
    text[len] = '\0';
    cur->p += len;
    return text;
}

static char *dup_text(const char *text)
{
    size_t len = text != NULL ? strlen(text) : 0;
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, text != NULL ? text : "", len);
        copy[len] = '\0';
    }
    return copy;
}

/* ---- header ---- */

int s2l_bin_write_header(s2l_bin_buf *out, const s2l_trace_header *header, char *err,
                         size_t errlen)
{
    if (buf_reserve(out, 4 + 4 + 8 + 8 + 4 + 4 + 4 + 4 + (header != NULL ? strlen(header->name) : 0),
                    err, errlen) != 0) {
        return -1;
    }
    memcpy(out->data + out->len, S2L_TRACE_MAGIC, 4);
    out->len += 4;
    buf_u32(out, S2L_TRACE_VERSION);
    buf_f64(out, header->stage_w);
    buf_f64(out, header->stage_h);
    buf_u32(out, header->fps);
    buf_u32(out, header->seed);
    buf_u32(out, header->flags);
    if (buf_str(out, header->name, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, header->frame_count);
    if (out->failed) {
        snprintf(err, errlen, "out of memory writing binary trace");
        return -1;
    }
    return 0;
}

int s2l_bin_read_header(s2l_bin_cursor *cur, s2l_trace_header *out, char *err, size_t errlen)
{
    int rc = 0;
    if (cur_bytes(cur, 8) != 0 || memcmp(cur->p, S2L_TRACE_MAGIC, 4) != 0) {
        snprintf(err, errlen, "not a binary trace (bad magic)");
        return -1;
    }
    cur->p += 4;
    uint32_t version = cur_u32(cur, &rc);
    if (rc != 0) {
        snprintf(err, errlen, "truncated binary trace header");
        return -1;
    }
    if (version < S2L_TRACE_VERSION_MIN || version > S2L_TRACE_VERSION) {
        snprintf(err, errlen, "unsupported binary trace version %u", version);
        return -1;
    }
    cur->version = version;
    memset(out, 0, sizeof(*out));
    out->version = version;
    out->stage_w = cur_f64(cur, &rc);
    out->stage_h = cur_f64(cur, &rc);
    out->fps = cur_u32(cur, &rc);
    out->seed = cur_u32(cur, &rc);
    out->flags = cur_u32(cur, &rc);
    char *name = cur_str(cur, &rc);
    if (rc != 0) {
        snprintf(err, errlen, "truncated binary trace header");
        return -1;
    }
    snprintf(out->name, sizeof(out->name), "%s", name != NULL ? name : "");
    free(name);
    out->frame_count = cur_u32(cur, &rc);
    if (rc != 0) {
        snprintf(err, errlen, "truncated binary trace header");
        return -1;
    }
    return 0;
}

/* ---- values, vars, lists ---- */

static int write_val(s2l_bin_buf *buf, const host_val *val, char *err, size_t errlen)
{
    uint8_t kind;
    switch (val->kind) {
    case HOST_VAL_NUM:
        kind = S2L_BIN_VAL_NUM;
        break;
    case HOST_VAL_STR:
        kind = S2L_BIN_VAL_STR;
        break;
    case HOST_VAL_BOOL:
        kind = S2L_BIN_VAL_BOOL;
        break;
    default:
        kind = S2L_BIN_VAL_NUM;
        break;
    }
    if (buf_reserve(buf, 1 + 8, err, errlen) != 0) {
        return -1;
    }
    buf_u8(buf, kind);
    if (kind == S2L_BIN_VAL_STR) {
        return buf_str(buf, val->str, err, errlen);
    }
    if (kind == S2L_BIN_VAL_BOOL) {
        buf_u8(buf, val->num != 0.0);
        return 0;
    }
    buf_f64(buf, val->num);
    return 0;
}

static int read_val(s2l_bin_cursor *cur, host_val *out, int *rc)
{
    memset(out, 0, sizeof(*out));
    uint8_t kind = cur_u8(cur, rc);
    if (*rc != 0) {
        return -1;
    }
    if (kind == S2L_BIN_VAL_STR) {
        out->kind = HOST_VAL_STR;
        out->str = cur_str(cur, rc);
        return *rc == 0 ? 0 : -1;
    }
    if (kind == S2L_BIN_VAL_BOOL) {
        out->kind = HOST_VAL_BOOL;
        out->num = cur_u8(cur, rc) != 0 ? 1.0 : 0.0;
        return *rc == 0 ? 0 : -1;
    }
    out->kind = HOST_VAL_NUM;
    out->num = cur_f64(cur, rc);
    return *rc == 0 ? 0 : -1;
}

/* ---- frame ---- */

static int bin_kind_of(host_pen_kind kind)
{
    switch (kind) {
    case HOST_PEN_LINE:
        return S2L_BIN_PEN_LINE;
    case HOST_PEN_DOT:
        return S2L_BIN_PEN_DOT;
    case HOST_PEN_STAMP:
        return S2L_BIN_PEN_STAMP;
    case HOST_PEN_CLEAR:
        return S2L_BIN_PEN_CLEAR;
    default:
        return -1; /* HOST_PEN_NONE: nothing stored */
    }
}

static void write_target_effects(s2l_bin_buf *buf, const host_effects *fx)
{
    uint8_t mask = 0;
    if (fx->have & HOST_FX_COLOR) {
        mask |= 1u << 0;
    }
    if (fx->have & HOST_FX_GHOST) {
        mask |= 1u << 1;
    }
    if (fx->have & HOST_FX_BRIGHTNESS) {
        mask |= 1u << 2;
    }
    if (fx->have & HOST_FX_SATURATION) {
        mask |= 1u << 3;
    }
    buf_u8(buf, mask);
    buf_f32(buf, (float)fx->color);
    buf_f32(buf, (float)fx->ghost);
    buf_f32(buf, (float)fx->brightness);
    buf_f32(buf, (float)fx->saturation);
}

int s2l_bin_write_frame(s2l_bin_buf *out, const host_frame *frame, char *err, size_t errlen)
{
    if (buf_reserve(out, 64, err, errlen) != 0) {
        return -1;
    }
    buf_i32(out, frame->frame);
    buf_f64(out, frame->timer);
    buf_i32(out, frame->clones);
    buf_f64(out, frame->mouse_x);
    buf_f64(out, frame->mouse_y);
    buf_u8(out, frame->mouse_down != 0);
    if (buf_str(out, frame->answer != NULL ? frame->answer : "", err, errlen) != 0) {
        return -1;
    }
    buf_u8(out, frame->pen_cumulative != 0);

    if (buf_reserve(out, 4, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, (uint32_t)frame->target_count);
    for (int i = 0; i < frame->target_count; i++) {
        const host_target_state *t = &frame->targets[i];
        if (buf_str(out, t->name != NULL ? t->name : "", err, errlen) != 0) {
            return -1;
        }
        if (buf_reserve(out, 1 + 32 + 1 + 16, err, errlen) != 0) {
            return -1;
        }
        uint8_t flags = 0;
        if (t->clone) {
            flags |= 1u << 0;
        }
        if (t->visible) {
            flags |= 1u << 1;
        }
        if (t->pen_down) {
            flags |= 1u << 2;
        }
        if (t->say_think) {
            flags |= 1u << 3;
        }
        buf_u8(out, flags);
        buf_f64(out, t->x);
        buf_f64(out, t->y);
        buf_f64(out, t->direction);
        buf_f64(out, t->size);
        buf_i32(out, t->costume);
        buf_i32(out, (int32_t)t->volume);
        /* layer_order lives in the project definition on the host side; the
         * reader rebuilds def_index via host_frame_bind, so the stored value
         * is informational only here. */
        buf_i32(out, t->def_index >= 0 ? 0 : -1);
        if (buf_str(out, t->say != NULL ? t->say : "", err, errlen) != 0) {
            return -1;
        }
        write_target_effects(out, &t->fx);

        if (buf_reserve(out, 8, err, errlen) != 0) {
            return -1;
        }
        buf_u32(out, (uint32_t)t->var_count);
        for (int v = 0; v < t->var_count; v++) {
            if (buf_str(out, t->vars[v].key, err, errlen) != 0 ||
                write_val(out, &t->vars[v].val, err, errlen) != 0) {
                return -1;
            }
        }
        buf_u32(out, (uint32_t)t->list_count);
        for (int l = 0; l < t->list_count; l++) {
            if (buf_str(out, t->lists[l].key, err, errlen) != 0) {
                return -1;
            }
            if (buf_reserve(out, 4, err, errlen) != 0) {
                return -1;
            }
            buf_u32(out, (uint32_t)t->lists[l].count);
            for (int k = 0; k < t->lists[l].count; k++) {
                if (write_val(out, &t->lists[l].items[k], err, errlen) != 0) {
                    return -1;
                }
            }
        }
    }

    /* Pen ops: skip HOST_PEN_NONE (including text, which the host has no
     * rasteriser for yet — the engine-side writer stores it). */
    int pen_ops = 0;
    for (int i = 0; i < frame->pen_count; i++) {
        if (bin_kind_of(frame->pen[i].kind) >= 0) {
            pen_ops++;
        }
    }
    /* Bulk reservation only: each primitive reserves for itself, so this is
     * a realloc-count optimisation, not a correctness bound. A line op
     * writes at most 69 bytes (kind, 4 doubles, size, direction, colour,
     * alpha, target, costume). */
    if (buf_reserve(out, 4 + (size_t)pen_ops * 72, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, (uint32_t)pen_ops);
    for (int i = 0; i < frame->pen_count; i++) {
        const host_pen_op *op = &frame->pen[i];
        int kind = bin_kind_of(op->kind);
        if (kind < 0) {
            continue;
        }
        buf_u8(out, (uint8_t)kind);
        if (kind == S2L_BIN_PEN_LINE) {
            buf_f64(out, op->x1);
            buf_f64(out, op->y1);
            buf_f64(out, op->x2);
            buf_f64(out, op->y2);
        } else if (kind == S2L_BIN_PEN_DOT || kind == S2L_BIN_PEN_STAMP) {
            buf_f64(out, op->x1);
            buf_f64(out, op->y1);
        }
        buf_f64(out, kind == S2L_BIN_PEN_STAMP ? op->stamp_size : op->size);
        buf_f64(out, op->direction);
        buf_u32(out, op->color);
        buf_f64(out, op->alpha);
        buf_i32(out, op->target);
        buf_i32(out, op->costume);
    }

    if (buf_reserve(out, 4, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, (uint32_t)frame->sound_count);
    for (int i = 0; i < frame->sound_count; i++) {
        if (buf_str(out, frame->sounds[i].asset, err, errlen) != 0) {
            return -1;
        }
        if (buf_reserve(out, 16, err, errlen) != 0) {
            return -1;
        }
        buf_f64(out, frame->sounds[i].volume);
        buf_i32(out, frame->sounds[i].loops);
        buf_i32(out, frame->sounds[i].target);
    }

    if (buf_reserve(out, 4, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, (uint32_t)frame->thread_count);
    for (int i = 0; i < frame->thread_count; i++) {
        const host_thread_info *th = &frame->threads[i];
        int target = -1;
        for (int t = 0; t < frame->target_count; t++) {
            if (frame->targets[t].name != NULL && th->target != NULL &&
                strcmp(frame->targets[t].name, th->target) == 0) {
                target = t;
                break;
            }
        }
        if (buf_reserve(out, 4 + 8, err, errlen) != 0) {
            return -1;
        }
        buf_i32(out, target);
        if (buf_str(out, th->script, err, errlen) != 0) {
            return -1;
        }
        if (buf_reserve(out, 1 + 4 + 1, err, errlen) != 0) {
            return -1;
        }
        buf_u8(out, (uint8_t)th->state);
        buf_i32(out, th->line);
        buf_u8(out, th->warp != 0);
    }

    if (buf_reserve(out, 4, err, errlen) != 0) {
        return -1;
    }
    buf_u32(out, (uint32_t)frame->monitor_count);
    for (int i = 0; i < frame->monitor_count; i++) {
        const host_monitor *m = &frame->monitors[i];
        uint8_t flags = 0;
        if (m->sprite_name != NULL) {
            flags |= 1u;
        }
        if (m->has_position) {
            flags |= 2u;
        }
        if (m->visible) {
            flags |= 4u;
        }
        if (m->is_discrete) {
            flags |= 8u;
        }
        if (buf_reserve(out, 1 + 4 + 48 + 4, err, errlen) != 0) {
            return -1;
        }
        buf_u8(out, flags);
        buf_i32(out, m->category);
        buf_f64(out, m->x);
        buf_f64(out, m->y);
        buf_f64(out, m->width);
        buf_f64(out, m->height);
        buf_f64(out, m->slider_min);
        buf_f64(out, m->slider_max);
        if (buf_str(out, m->id, err, errlen) != 0 ||
            buf_str(out, m->opcode, err, errlen) != 0 ||
            buf_str(out, m->label, err, errlen) != 0) {
            return -1;
        }
        if ((flags & 1u) && buf_str(out, m->sprite_name, err, errlen) != 0) {
            return -1;
        }
        if (buf_str(out, m->mode, err, errlen) != 0 ||
            buf_str(out, m->value, err, errlen) != 0) {
            return -1;
        }
        if (buf_reserve(out, 4, err, errlen) != 0) {
            return -1;
        }
        buf_u32(out, (uint32_t)m->item_count);
        for (int k = 0; k < m->item_count; k++) {
            if (buf_str(out, m->items[k], err, errlen) != 0) {
                return -1;
            }
        }
    }
    if (buf_reserve(out, 2, err, errlen) != 0) {
        return -1;
    }
    buf_u8(out, frame->question != NULL ? 1 : 0);
    if (frame->question != NULL && buf_str(out, frame->question, err, errlen) != 0) {
        return -1;
    }
    buf_u8(out, frame->question_in_bubble != 0);
    if (out->failed) {
        snprintf(err, errlen, "out of memory writing binary trace");
        return -1;
    }
    return 0;
}

static void read_target_effects(s2l_bin_cursor *cur, host_effects *fx, int *rc)
{
    uint8_t mask = cur_u8(cur, rc);
    fx->color = cur_f32(cur, rc);
    fx->ghost = cur_f32(cur, rc);
    fx->brightness = cur_f32(cur, rc);
    fx->saturation = cur_f32(cur, rc);
    if (*rc != 0) {
        return;
    }
    fx->have = 0;
    if (mask & 1u) {
        fx->have |= HOST_FX_COLOR;
    }
    if (mask & 2u) {
        fx->have |= HOST_FX_GHOST;
    }
    if (mask & 4u) {
        fx->have |= HOST_FX_BRIGHTNESS;
    }
    if (mask & 8u) {
        fx->have |= HOST_FX_SATURATION;
    }
}

static int read_list_items(s2l_bin_cursor *cur, host_list *list, int want_lists, int *rc)
{
    list->key = cur_str(cur, rc);
    if (*rc != 0) {
        return -1;
    }
    uint32_t count = cur_u32(cur, rc);
    if (*rc != 0) {
        return -1;
    }
    if (!want_lists) {
        /* Skip the item payloads without materialising them: a big capture
         * list (a 65k-entry framebuffer) costs a length check per item. */
        for (uint32_t k = 0; k < count && *rc == 0; k++) {
            uint8_t kind = cur_u8(cur, rc);
            if (kind == S2L_BIN_VAL_STR) {
                uint32_t len = cur_u32(cur, rc);
                if (*rc == 0) {
                    if (cur_bytes(cur, len) != 0) {
                        *rc = -1;
                    } else {
                        cur->p += len;
                    }
                }
            } else if (kind == S2L_BIN_VAL_BOOL) {
                cur_u8(cur, rc);
            } else {
                cur_f64(cur, rc);
            }
        }
        list->items = NULL;
        list->count = 0;
        return *rc == 0 ? 0 : -1;
    }
    list->count = (int)count;
    if (count > 0) {
        list->items = (host_val *)calloc((size_t)count, sizeof(host_val));
        if (list->items == NULL) {
            *rc = -1;
            return -1;
        }
    }
    for (uint32_t k = 0; k < count; k++) {
        if (read_val(cur, &list->items[k], rc) != 0) {
            return -1;
        }
    }
    return 0;
}

int s2l_bin_read_frame(s2l_bin_cursor *cur, int want_lists, host_frame *out, char *err,
                       size_t errlen)
{
    int rc = 0;
    host_frame frame;
    host_frame_init(&frame);
    frame.frame = cur_i32(cur, &rc);
    frame.timer = cur_f64(cur, &rc);
    frame.clones = cur_i32(cur, &rc);
    frame.mouse_x = cur_f64(cur, &rc);
    frame.mouse_y = cur_f64(cur, &rc);
    frame.mouse_down = cur_u8(cur, &rc) != 0;
    frame.answer = cur_str(cur, &rc);
    frame.pen_cumulative = cur_u8(cur, &rc) != 0;
    if (rc != 0) {
        host_frame_free(&frame);
        snprintf(err, errlen, "truncated binary trace frame");
        return -1;
    }

    uint32_t target_count = cur_u32(cur, &rc);
    if (rc == 0 && target_count > 0) {
        frame.targets = (host_target_state *)calloc((size_t)target_count,
                                                    sizeof(host_target_state));
        if (frame.targets == NULL) {
            rc = -1;
        }
    }
    if (rc == 0) {
        frame.target_count = (int)target_count;
        for (uint32_t i = 0; i < target_count && rc == 0; i++) {
            host_target_state *t = &frame.targets[i];
            t->name = cur_str(cur, &rc);
            uint8_t flags = cur_u8(cur, &rc);
            t->clone = (flags & 1u) != 0;
            t->visible = (flags & 2u) != 0;
            t->pen_down = (flags & 4u) != 0;
            t->say_think = (flags & 8u) != 0;
            t->def_index = -1;
            t->x = cur_f64(cur, &rc);
            t->y = cur_f64(cur, &rc);
            t->direction = cur_f64(cur, &rc);
            t->size = cur_f64(cur, &rc);
            t->costume = cur_i32(cur, &rc);
            t->volume = cur_i32(cur, &rc);
            cur_i32(cur, &rc); /* layer_order: informational; bind rebuilds it */
            t->say = cur_str(cur, &rc);
            if (t->say != NULL && t->say[0] == '\0') {
                free(t->say);
                t->say = NULL;
            }
            read_target_effects(cur, &t->fx, &rc);
            uint32_t var_count = cur_u32(cur, &rc);
            if (rc == 0 && var_count > 0) {
                t->vars = (host_named_val *)calloc((size_t)var_count,
                                                   sizeof(host_named_val));
                if (t->vars == NULL) {
                    rc = -1;
                    break;
                }
            }
            if (rc == 0) {
                t->var_count = (int)var_count;
                for (uint32_t v = 0; v < var_count && rc == 0; v++) {
                    t->vars[v].key = cur_str(cur, &rc);
                    if (rc == 0 && read_val(cur, &t->vars[v].val, &rc) != 0) {
                        rc = -1;
                    }
                }
            }
            uint32_t list_count = cur_u32(cur, &rc);
            if (rc == 0 && list_count > 0) {
                t->lists = (host_list *)calloc((size_t)list_count, sizeof(host_list));
                if (t->lists == NULL) {
                    rc = -1;
                    break;
                }
            }
            if (rc == 0) {
                t->list_count = (int)list_count;
                for (uint32_t l = 0; l < list_count && rc == 0; l++) {
                    if (read_list_items(cur, &t->lists[l], want_lists, &rc) != 0) {
                        rc = -1;
                    }
                }
            }
        }
    }
    if (rc == 0) {
        uint32_t pen_count = cur_u32(cur, &rc);
        if (rc == 0 && pen_count > 0) {
            frame.pen = (host_pen_op *)calloc((size_t)pen_count, sizeof(host_pen_op));
            if (frame.pen == NULL) {
                rc = -1;
            }
        }
        if (rc == 0) {
            int made = 0;
            for (uint32_t i = 0; i < pen_count && rc == 0; i++) {
                uint8_t kind = cur_u8(cur, &rc);
                host_pen_op *slot = &frame.pen[made];
                memset(slot, 0, sizeof(*slot));
                slot->target = -1;
                switch (kind) {
                case S2L_BIN_PEN_LINE:
                    slot->kind = HOST_PEN_LINE;
                    slot->x1 = cur_f64(cur, &rc);
                    slot->y1 = cur_f64(cur, &rc);
                    slot->x2 = cur_f64(cur, &rc);
                    slot->y2 = cur_f64(cur, &rc);
                    break;
                case S2L_BIN_PEN_DOT:
                    slot->kind = HOST_PEN_DOT;
                    slot->x1 = cur_f64(cur, &rc);
                    slot->y1 = cur_f64(cur, &rc);
                    break;
                case S2L_BIN_PEN_STAMP:
                    slot->kind = HOST_PEN_STAMP;
                    slot->x1 = cur_f64(cur, &rc);
                    slot->y1 = cur_f64(cur, &rc);
                    break;
                case S2L_BIN_PEN_CLEAR:
                    slot->kind = HOST_PEN_CLEAR;
                    break;
                default:
                    /* PEN_TEXT: stored on disk, no host rasteriser yet — the
                     * common fields are still consumed below, but the op is
                     * not appended. */
                    slot->kind = HOST_PEN_NONE;
                    break;
                }
                double size = cur_f64(cur, &rc);
                double direction = cur_f64(cur, &rc);
                uint32_t color = cur_u32(cur, &rc);
                double alpha = cur_f64(cur, &rc);
                int32_t target = cur_i32(cur, &rc);
                int32_t costume = cur_i32(cur, &rc);
                if (rc != 0) {
                    break;
                }
                if (kind == S2L_BIN_PEN_STAMP) {
                    slot->stamp_size = size;
                    slot->direction = direction;
                    slot->target = target;
                    slot->costume = costume;
                } else {
                    slot->size = size;
                }
                slot->color = color;
                slot->alpha = alpha;
                if (slot->kind != HOST_PEN_NONE) {
                    made++;
                }
            }
            frame.pen_count = made;
        }
    }
    if (rc == 0) {
        uint32_t sound_count = cur_u32(cur, &rc);
        if (rc == 0 && sound_count > 0) {
            frame.sounds = (host_sound_event *)calloc((size_t)sound_count,
                                                      sizeof(host_sound_event));
            if (frame.sounds == NULL) {
                rc = -1;
            }
        }
        if (rc == 0) {
            frame.sound_count = (int)sound_count;
            for (uint32_t i = 0; i < sound_count && rc == 0; i++) {
                frame.sounds[i].asset = cur_str(cur, &rc);
                frame.sounds[i].volume = cur_f64(cur, &rc);
                frame.sounds[i].loops = cur_i32(cur, &rc);
                frame.sounds[i].target = cur_i32(cur, &rc);
            }
        }
    }
    if (rc == 0) {
        uint32_t thread_count = cur_u32(cur, &rc);
        if (rc == 0 && thread_count > 0) {
            frame.threads = (host_thread_info *)calloc((size_t)thread_count,
                                                       sizeof(host_thread_info));
            if (frame.threads == NULL) {
                rc = -1;
            }
        }
        if (rc == 0) {
            frame.thread_count = (int)thread_count;
            for (uint32_t i = 0; i < thread_count && rc == 0; i++) {
                host_thread_info *th = &frame.threads[i];
                int32_t target = cur_i32(cur, &rc);
                const char *name = (target >= 0 && (int)target < frame.target_count)
                                       ? frame.targets[target].name : NULL;
                th->target = dup_text(name);
                th->script = cur_str(cur, &rc);
                th->state = (host_thread_state)cur_u8(cur, &rc);
                th->line = cur_i32(cur, &rc);
                th->warp = cur_u8(cur, &rc) != 0;
            }
        }
    }
    if (rc == 0 && cur->version >= 2) {
        uint32_t monitor_count = cur_u32(cur, &rc);
        if (rc == 0 && monitor_count > 0) {
            frame.monitors = (host_monitor *)calloc((size_t)monitor_count,
                                                    sizeof(host_monitor));
            if (frame.monitors == NULL) {
                rc = -1;
            } else {
                frame.monitor_count = (int)monitor_count;
            }
        }
        for (uint32_t i = 0; i < monitor_count && rc == 0; i++) {
            host_monitor *m = &frame.monitors[i];
            uint8_t flags = cur_u8(cur, &rc);
            m->category = cur_i32(cur, &rc);
            m->x = cur_f64(cur, &rc);
            m->y = cur_f64(cur, &rc);
            m->width = cur_f64(cur, &rc);
            m->height = cur_f64(cur, &rc);
            m->slider_min = cur_f64(cur, &rc);
            m->slider_max = cur_f64(cur, &rc);
            m->has_position = (flags & 2u) != 0;
            m->visible = (flags & 4u) != 0;
            m->is_discrete = (flags & 8u) != 0;
            m->id = cur_str(cur, &rc);
            m->opcode = cur_str(cur, &rc);
            m->label = cur_str(cur, &rc);
            if (flags & 1u) {
                m->sprite_name = cur_str(cur, &rc);
            }
            m->mode = cur_str(cur, &rc);
            m->value = cur_str(cur, &rc);
            uint32_t item_count = cur_u32(cur, &rc);
            if (rc == 0 && item_count > 0) {
                m->items = (char **)calloc((size_t)item_count, sizeof(char *));
                if (m->items == NULL) {
                    rc = -1;
                    break;
                }
                m->item_count = (int)item_count;
                for (uint32_t k = 0; k < item_count && rc == 0; k++) {
                    m->items[k] = cur_str(cur, &rc);
                }
            }
        }
        if (rc == 0) {
            uint8_t has_question = cur_u8(cur, &rc);
            if (rc == 0 && has_question) {
                frame.question = cur_str(cur, &rc);
            }
            frame.question_in_bubble = cur_u8(cur, &rc) != 0;
        }
    }
    if (rc != 0) {
        host_frame_free(&frame);
        snprintf(err, errlen, "truncated binary trace frame");
        return -1;
    }
    host_frame_reset(out);
    *out = frame;
    return 0;
}
