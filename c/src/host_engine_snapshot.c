#include "host_engine_internal.h"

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
void js_number(char *out, size_t cap, double value)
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
/* Snapshot                                                            */
/* ------------------------------------------------------------------ */

void build_json(s2l_engine *e)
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
    jw_number(e, e->frame.pen_hash);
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
    jw_cstr(e, "],\"monitors\":[");
    for (int i = 0; i < e->frame.monitor_count; i++) {
        s2l_monitor *m = &e->monitors[i];
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"id\":");
        jw_escaped(e, m->id);
        jw_cstr(e, ",\"opcode\":");
        jw_escaped(e, m->opcode);
        jw_cstr(e, ",\"label\":");
        jw_escaped(e, m->label);
        jw_cstr(e, ",\"sprite_name\":");
        jw_escaped(e, m->sprite_name);
        jw_cstr(e, ",\"mode\":");
        jw_escaped(e, m->mode);
        jw_cstr(e, ",\"category\":");
        jw_number(e, (double)m->category);
        jw_cstr(e, ",\"x\":");
        if (m->has_position) {
            jw_number(e, m->x);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"y\":");
        if (m->has_position) {
            jw_number(e, m->y);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"has_position\":");
        jw_bool(e, m->has_position);
        jw_cstr(e, ",\"visible\":");
        jw_bool(e, m->visible);
        jw_cstr(e, ",\"width\":");
        jw_number(e, m->width);
        jw_cstr(e, ",\"height\":");
        jw_number(e, m->height);
        jw_cstr(e, ",\"slider_min\":");
        jw_number(e, m->slider_min);
        jw_cstr(e, ",\"slider_max\":");
        jw_number(e, m->slider_max);
        jw_cstr(e, ",\"is_discrete\":");
        jw_bool(e, m->is_discrete);
        jw_cstr(e, ",\"value\":");
        jw_escaped(e, m->value);
        jw_cstr(e, ",\"items\":[");
        for (int k = 0; k < m->item_count; k++) {
            if (k > 0) {
                jw_char(e, ',');
            }
            jw_escaped(e, m->items[k]);
        }
        jw_cstr(e, "]}");
    }
    jw_cstr(e, "],\"question\":");
    jw_escaped(e, e->frame.question);
    jw_cstr(e, ",\"question_in_bubble\":");
    jw_bool(e, e->frame.question_in_bubble);
    jw_cstr(e, "}");
}
