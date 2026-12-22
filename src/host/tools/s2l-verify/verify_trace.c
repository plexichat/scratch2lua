#include "metrics_internal.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "jsmn.h"

/* ------------------------------------------------------------------ */
/* trace parsing (vendor/jsmn.h)                                       */

static int jskip(const jsmntok_t *t, int count, int i)
{
    int end = i + 1;
    if (i < 0 || i >= count) {
        return count;
    }
    if (t[i].type == JSMN_ARRAY || t[i].type == JSMN_OBJECT) {
        int n = t[i].size * (t[i].type == JSMN_OBJECT ? 2 : 1);
        while (n-- > 0 && end < count) {
            end = jskip(t, count, end);
        }
    }
    return end;
}

static int jobj_find(const jsmntok_t *t, int count, const char *js, int obj,
                     const char *key)
{
    if (obj < 0 || obj >= count || t[obj].type != JSMN_OBJECT) {
        return -1;
    }
    int pairs = t[obj].size;
    int i = obj + 1;
    size_t klen = strlen(key);
    for (int k = 0; k < pairs && i < count; k++) {
        int valtok = i + 1;
        if (valtok >= count) {
            return -1;
        }
        size_t len = (size_t)(t[i].end - t[i].start);
        if (t[i].type == JSMN_STRING && len == klen &&
            memcmp(js + t[i].start, key, klen) == 0) {
            return valtok;
        }
        i = jskip(t, count, valtok);
    }
    return -1;
}

static double jtok_num(const jsmntok_t *t, const char *js, int i, double fallback)
{
    if (i < 0 || i >= INT_MAX || t[i].type != JSMN_PRIMITIVE) {
        return fallback;
    }
    const char *s = js + t[i].start;
    size_t len = (size_t)(t[i].end - t[i].start);
    if (len == 0 || len >= 64) {
        return fallback;
    }
    if (s[0] == 'n' || s[0] == 't' || s[0] == 'f') {
        return fallback;
    }
    char buf[64];
    memcpy(buf, s, len);
    buf[len] = '\0';
    char *endp = NULL;
    double v = strtod(buf, &endp);
    return endp == buf ? fallback : v;
}

static int jtok_bool(const jsmntok_t *t, const char *js, int i, int fallback)
{
    if (i < 0 || t[i].type != JSMN_PRIMITIVE) {
        return fallback;
    }
    const char *s = js + t[i].start;
    size_t len = (size_t)(t[i].end - t[i].start);
    if (len == 4 && memcmp(s, "true", 4) == 0) {
        return 1;
    }
    if (len == 5 && memcmp(s, "false", 5) == 0) {
        return 0;
    }
    return fallback;
}

static void jtok_str(const jsmntok_t *t, const char *js, int i, char *out,
                     size_t outlen)
{
    if (outlen == 0) {
        return;
    }
    out[0] = '\0';
    if (i < 0 || t[i].type != JSMN_STRING) {
        return;
    }
    size_t o = 0;
    for (int p = t[i].start; p < t[i].end && o + 4 < outlen; p++) {
        char c = js[p];
        if (c == '\\' && p + 1 < t[i].end) {
            p++;
            char e = js[p];
            switch (e) {
            case 'n': out[o++] = '\n'; break;
            case 't': out[o++] = '\t'; break;
            case 'r': out[o++] = '\r'; break;
            case 'b': out[o++] = '\b'; break;
            case 'f': out[o++] = '\f'; break;
            case '"': out[o++] = '"'; break;
            case '\\': out[o++] = '\\'; break;
            case '/': out[o++] = '/'; break;
            case 'u': {
                if (p + 4 < t[i].end) {
                    unsigned cp = 0;
                    for (int h = 1; h <= 4; h++) {
                        char hc = js[p + h];
                        cp <<= 4;
                        if (hc >= '0' && hc <= '9') {
                            cp |= (unsigned)(hc - '0');
                        } else if (hc >= 'a' && hc <= 'f') {
                            cp |= (unsigned)(hc - 'a' + 10);
                        } else if (hc >= 'A' && hc <= 'F') {
                            cp |= (unsigned)(hc - 'A' + 10);
                        }
                    }
                    p += 4;
                    if (cp < 0x80) {
                        out[o++] = (char)cp;
                    } else if (cp < 0x800) {
                        out[o++] = (char)(0xC0 | (cp >> 6));
                        out[o++] = (char)(0x80 | (cp & 0x3F));
                    } else {
                        out[o++] = (char)(0xE0 | (cp >> 12));
                        out[o++] = (char)(0x80 | ((cp >> 6) & 0x3F));
                        out[o++] = (char)(0x80 | (cp & 0x3F));
                    }
                }
                break;
            }
            default: out[o++] = e; break;
            }
        } else {
            out[o++] = c;
        }
    }
    out[o] = '\0';
}

static void trace_frame_free(vtrace_frame *f)
{
    free(f->targets);
    free(f->pen);
    f->targets = NULL;
    f->target_count = 0;
    f->pen = NULL;
    f->pen_count = 0;
}

int vtrace_load(const char *path, int max_frames, vtrace *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    FILE *fp = fopen(path, "rb");
    if (fp == NULL) {
        set_err(err, errlen, "cannot open trace '%s'", path);
        return -1;
    }
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        set_err(err, errlen, "cannot read trace '%s'", path);
        return -1;
    }
    long size = ftell(fp);
    if (size < 0) {
        fclose(fp);
        set_err(err, errlen, "cannot read trace '%s'", path);
        return -1;
    }
    rewind(fp);
    char *text = (char *)malloc((size_t)size + 1);
    if (text == NULL) {
        fclose(fp);
        set_err(err, errlen, "out of memory reading trace '%s'", path);
        return -1;
    }
    size_t got = fread(text, 1, (size_t)size, fp);
    fclose(fp);
    text[got] = '\0';

    int cap = 64;
    out->frames = (vtrace_frame *)calloc((size_t)cap, sizeof(vtrace_frame));
    if (out->frames == NULL) {
        free(text);
        set_err(err, errlen, "out of memory");
        return -1;
    }

    int toks_cap = 1024;
    jsmntok_t *toks = (jsmntok_t *)malloc((size_t)toks_cap * sizeof(jsmntok_t));
    if (toks == NULL) {
        free(text);
        free(out->frames);
        out->frames = NULL;
        set_err(err, errlen, "out of memory");
        return -1;
    }

    int line_no = 0;
    size_t pos = 0;
    while (pos < got) {
        size_t eol = pos;
        while (eol < got && text[eol] != '\n') {
            eol++;
        }
        size_t len = eol - pos;
        size_t line_start = pos;
        pos = eol + 1;
        while (len > 0 && (text[line_start + len - 1] == '\r' ||
                           text[line_start + len - 1] == ' ' ||
                           text[line_start + len - 1] == '\t')) {
            len--;
        }
        size_t s = 0;
        while (s < len && (text[line_start + s] == ' ' || text[line_start + s] == '\t')) {
            s++;
        }
        if (s >= len) {
            continue; /* blank line */
        }
        line_no++;
        if (max_frames > 0 && out->frame_count >= max_frames) {
            break;
        }

        const char *js = text + line_start + s;
        int r = 0;
        for (;;) {
            jsmn_parser p;
            jsmn_init(&p);
            r = jsmn_parse(&p, js, len - s, toks, (unsigned)toks_cap);
            if (r == JSMN_ERROR_NOMEM) {
                toks_cap *= 2;
                jsmntok_t *nt = (jsmntok_t *)realloc(toks, (size_t)toks_cap * sizeof(jsmntok_t));
                if (nt == NULL) {
                    free(toks);
                    free(text);
                    set_err(err, errlen, "out of memory parsing trace '%s'", path);
                    return -1;
                }
                toks = nt;
                continue;
            }
            break;
        }
        if (r < 0) {
            set_err(err, errlen, "trace '%s' line %d: JSON parse error", path, line_no);
            goto fail;
        }
        if (r == 0 || toks[0].type != JSMN_OBJECT) {
            set_err(err, errlen, "trace '%s' line %d: not a JSON object", path, line_no);
            goto fail;
        }

        if (out->frame_count == cap) {
            cap *= 2;
            vtrace_frame *nf = (vtrace_frame *)realloc(out->frames, (size_t)cap * sizeof(vtrace_frame));
            if (nf == NULL) {
                set_err(err, errlen, "out of memory");
                goto fail;
            }
            out->frames = nf;
        }
        vtrace_frame *dst = &out->frames[out->frame_count];
        memset(dst, 0, sizeof(*dst));

        int ftok = jobj_find(toks, r, js, 0, "frame");
        dst->frame = ftok >= 0 ? (int)jtok_num(toks, js, ftok, (double)out->frame_count)
                               : out->frame_count;

        int targets = jobj_find(toks, r, js, 0, "targets");
        if (targets >= 0 && toks[targets].type == JSMN_ARRAY && toks[targets].size > 0) {
            int n = toks[targets].size;
            dst->targets = (vtrace_target *)calloc((size_t)n, sizeof(vtrace_target));
            if (dst->targets == NULL) {
                set_err(err, errlen, "out of memory");
                goto fail;
            }
            dst->target_count = n;
            int i = targets + 1;
            for (int k = 0; k < n && i < r; k++) {
                int el = i;
                i = jskip(toks, r, el);
                vtrace_target *tt = &dst->targets[k];
                jtok_str(toks, js, jobj_find(toks, r, js, el, "name"), tt->name, sizeof(tt->name));
                tt->clone = jtok_bool(toks, js, jobj_find(toks, r, js, el, "clone"), 0);
                tt->x = jtok_num(toks, js, jobj_find(toks, r, js, el, "x"), 0.0);
                tt->y = jtok_num(toks, js, jobj_find(toks, r, js, el, "y"), 0.0);
                tt->size = jtok_num(toks, js, jobj_find(toks, r, js, el, "size"), 100.0);
                tt->visible = jtok_bool(toks, js, jobj_find(toks, r, js, el, "visible"), 1);
            }
        }

        int pen = jobj_find(toks, r, js, 0, "pen");
        if (pen >= 0 && toks[pen].type == JSMN_ARRAY && toks[pen].size > 0) {
            int n = toks[pen].size;
            dst->pen = (vtrace_pen *)calloc((size_t)n, sizeof(vtrace_pen));
            if (dst->pen == NULL) {
                set_err(err, errlen, "out of memory");
                goto fail;
            }
            int made = 0;
            int i = pen + 1;
            for (int k = 0; k < n && i < r; k++) {
                int el = i;
                i = jskip(toks, r, el);
                vtrace_pen *slot = &dst->pen[made];
                memset(slot, 0, sizeof(*slot));
                slot->target = -1;
                int optok = jobj_find(toks, r, js, el, "op");
                if (optok >= 0) {
                    char opname[16];
                    jtok_str(toks, js, optok, opname, sizeof(opname));
                    if (strcmp(opname, "clear") == 0) {
                        slot->kind = V_PEN_CLEAR;
                    } else if (strcmp(opname, "line") == 0) {
                        slot->kind = V_PEN_LINE;
                        slot->x1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "x1"), 0.0);
                        slot->y1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y1"), 0.0);
                        slot->x2 = jtok_num(toks, js, jobj_find(toks, r, js, el, "x2"), 0.0);
                        slot->y2 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y2"), 0.0);
                    } else if (strcmp(opname, "dot") == 0 || strcmp(opname, "point") == 0) {
                        slot->kind = V_PEN_DOT;
                        slot->x1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "x"),
                                            jtok_num(toks, js, jobj_find(toks, r, js, el, "x1"), 0.0));
                        slot->y1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y"),
                                            jtok_num(toks, js, jobj_find(toks, r, js, el, "y1"), 0.0));
                    } else if (strcmp(opname, "stamp") == 0) {
                        slot->kind = V_PEN_STAMP;
                        slot->x1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "x"), 0.0);
                        slot->y1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y"), 0.0);
                        slot->target = (int)jtok_num(toks, js, jobj_find(toks, r, js, el, "target"), -1.0);
                    } else {
                        continue;
                    }
                    slot->color = (uint32_t)jtok_num(toks, js, jobj_find(toks, r, js, el, "color"), 0.0);
                    slot->alpha = jtok_num(toks, js, jobj_find(toks, r, js, el, "a"), 1.0);
                    slot->size = jtok_num(toks, js, jobj_find(toks, r, js, el, "size"), 1.0);
                } else {
                    /* docs/SPEC.md 4.1 cumulative stroke form */
                    int x1t = jobj_find(toks, r, js, el, "x1");
                    if (x1t < 0) {
                        continue;
                    }
                    slot->kind = V_PEN_LINE;
                    slot->x1 = jtok_num(toks, js, x1t, 0.0);
                    slot->y1 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y1"), 0.0);
                    slot->x2 = jtok_num(toks, js, jobj_find(toks, r, js, el, "x2"), 0.0);
                    slot->y2 = jtok_num(toks, js, jobj_find(toks, r, js, el, "y2"), 0.0);
                    slot->color = (uint32_t)jtok_num(toks, js, jobj_find(toks, r, js, el, "color"), 0.0);
                    slot->alpha = jtok_num(toks, js, jobj_find(toks, r, js, el, "a"), 1.0);
                    slot->size = jtok_num(toks, js, jobj_find(toks, r, js, el, "size"), 1.0);
                }
                made++;
            }
            dst->pen_count = made;
        }

        out->frame_count++;
    }

    free(toks);
    free(text);
    return 0;

fail:
    free(toks);
    free(text);
    vtrace_free(out);
    return -1;
}

void vtrace_free(vtrace *tr)
{
    if (tr == NULL) {
        return;
    }
    for (int i = 0; i < tr->frame_count; i++) {
        trace_frame_free(&tr->frames[i]);
    }
    free(tr->frames);
    memset(tr, 0, sizeof(*tr));
}

int trace_find_frame(const vtrace *tr, int frameno)
{
    for (int i = 0; i < tr->frame_count; i++) {
        if (tr->frames[i].frame == frameno) {
            return i;
        }
    }
    return -1;
}
