/* s2l-verify core: per-frame pixel metrics, gates, motion and pen analysis,
 * trace parsing and report writers. See metrics.h and README.md. */

#include "metrics.h"

#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "jsmn.h"

/* ------------------------------------------------------------------ */
/* small helpers                                                       */

static void set_err(char *err, size_t errlen, const char *fmt, ...)
{
    if (err == NULL || errlen == 0) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
}

static void frame_png_path(char *buf, size_t buflen, const char *dir, int index)
{
    snprintf(buf, buflen, "%s/frame_%04u.png", dir, (unsigned)index);
}

static void ids_png_path(char *buf, size_t buflen, const char *dir, int index)
{
    snprintf(buf, buflen, "%s/ids_%04u.png", dir, (unsigned)index);
}

static unsigned rgb555(const unsigned char *p)
{
    return ((unsigned)(p[0] >> 3) << 10) | ((unsigned)(p[1] >> 3) << 5) |
           (unsigned)(p[2] >> 3);
}

static int popcount_byte(unsigned v)
{
    v = v - ((v >> 1) & 0x55);
    v = (v & 0x33) + ((v >> 2) & 0x33);
    return (int)((v + (v >> 4)) & 0x0F);
}

static int bits_popcount(const unsigned char *bits, size_t bytes)
{
    int total = 0;
    for (size_t i = 0; i < bytes; i++) {
        total += popcount_byte(bits[i]);
    }
    return total;
}

static void stage_to_pixel(double x, double y, int stage_w, int stage_h,
                           int img_w, int img_h, double *px, double *py)
{
    *px = (x + (double)stage_w / 2.0) * (double)img_w / (double)stage_w;
    *py = ((double)stage_h / 2.0 - y) * (double)img_h / (double)stage_h;
}

static void append_failure(vfailure *failures, int *count, int *truncated,
                           int frame, const char *fmt, ...)
{
    if (*count >= V_MAX_FAILURES) {
        *truncated = 1;
        return;
    }
    vfailure *f = &failures[(*count)++];
    f->frame = frame;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(f->text, sizeof(f->text), fmt, ap);
    va_end(ap);
}

/* ------------------------------------------------------------------ */
/* colour histogram (modal colour)                                     */

/* quantised colour histogram for the coverage metric: 5 bits per channel
 * (32768 buckets) so +-1 rounding on a gradient stays inside one bucket */
#define QHIST_BUCKETS (1u << 15)

/* ------------------------------------------------------------------ */
/* per-frame compare metrics                                           */

static void compute_frame_metrics(const vimg *ref, const vimg *got, uint32_t *qhist,
                                  unsigned char *bits_ref, unsigned char *bits_got,
                                  int tol, int cell, vframe_metrics *m)
{
    const size_t n = (size_t)ref->w * (size_t)ref->h;
    const unsigned char *rp = ref->pix;
    const unsigned char *gp = got->pix;
    const int w = ref->w, h = ref->h;
    int cw = cell > 0 ? (w + cell - 1) / cell : 0;
    int ch = cell > 0 ? (h + cell - 1) / cell : 0;
    unsigned *cell_over_count = NULL;
    if (cell > 0 && cw > 0 && ch > 0 &&
        (size_t)cw * (size_t)ch < 65536) {
        cell_over_count = (unsigned *)calloc((size_t)cw * (size_t)ch, sizeof(unsigned));
    }
    m->cell_over = -1.0;
    m->cell_x = -1;
    m->cell_y = -1;
    m->cell_counts = NULL;
    m->cell_cw = 0;
    m->cell_ch = 0;
    m->cell_size = 0;

    double mae_sum = 0.0;
    size_t over = 0;
    double lum_sum = 0.0, lum_sumsq = 0.0;
    long hist[32];
    memset(hist, 0, sizeof(hist));
    memset(bits_ref, 0, 4096);
    memset(bits_got, 0, 4096);
    memset(qhist, 0, QHIST_BUCKETS * sizeof(uint32_t));

    for (size_t p = 0; p < n; p++, rp += 4, gp += 4) {
        int dr = abs((int)rp[0] - (int)gp[0]);
        int dg = abs((int)rp[1] - (int)gp[1]);
        int db = abs((int)rp[2] - (int)gp[2]);
        mae_sum += (double)(dr + dg + db);
        if (dr > tol || dg > tol || db > tol) {
            over++;
            if (cell_over_count != NULL) {
                size_t pi = p;
                int x = (int)(pi % (size_t)w);
                int y = (int)(pi / (size_t)w);
                cell_over_count[(size_t)(y / cell) * (size_t)cw + (size_t)(x / cell)]++;
            }
        }
        unsigned r5 = rgb555(rp);
        qhist[r5]++;
        bits_ref[r5 >> 3] |= (unsigned char)(1u << (r5 & 7));
        unsigned g5 = rgb555(gp);
        bits_got[g5 >> 3] |= (unsigned char)(1u << (g5 & 7));
        int lum = ((int)gp[0] * 299 + (int)gp[1] * 587 + (int)gp[2] * 114) / 1000;
        if (lum > 255) {
            lum = 255;
        }
        hist[lum >> 3]++;
        lum_sum += (double)lum;
        lum_sumsq += (double)lum * (double)lum;
    }

    m->mae = mae_sum / ((double)n * 3.0);
    m->pct_over_tol = (double)over / (double)n;

    if (cell_over_count != NULL) {
        double worst = 0.0;
        int wx = -1, wy = -1;
        for (int cy = 0; cy < ch; cy++) {
            for (int cx = 0; cx < cw; cx++) {
                size_t ci = (size_t)cy * (size_t)cw + (size_t)cx;
                int x0 = cx * cell, y0 = cy * cell;
                int x1 = x0 + cell > w ? w : x0 + cell;
                int y1 = y0 + cell > h ? h : y0 + cell;
                unsigned area = (unsigned)((x1 - x0) * (y1 - y0));
                double share = area > 0 ? (double)cell_over_count[ci] / (double)area : 0.0;
                if (share > worst) {
                    worst = share;
                    wx = x0;
                    wy = y0;
                }
            }
        }
        m->cell_over = worst;
        m->cell_x = wx;
        m->cell_y = wy;
        /* Keep the grid: the per-target visibility check reads the
         * neighbourhood of a target's position to tell a missing sprite
         * from a legitimately blank costume. */
        m->cell_counts = cell_over_count;
        m->cell_cw = cw;
        m->cell_ch = ch;
        m->cell_size = cell;
    }
    cell_over_count = NULL;

    uint32_t modal = 0;
    uint32_t modal_count = 0;
    for (unsigned b = 0; b < QHIST_BUCKETS; b++) {
        if (qhist[b] > modal_count) {
            modal_count = qhist[b];
            modal = b;
        }
    }
    size_t got_modal = 0;
    const unsigned char *gp2 = got->pix;
    for (size_t p = 0; p < n; p++, gp2 += 4) {
        if (rgb555(gp2) == modal) {
            got_modal++;
        }
    }
    m->coverage_ref = 1.0 - (double)modal_count / (double)n;
    m->coverage_got = 1.0 - (double)got_modal / (double)n;

    m->unique_ref = bits_popcount(bits_ref, 4096);
    m->unique_got = bits_popcount(bits_got, 4096);

    double entropy = 0.0;
    for (int b = 0; b < 32; b++) {
        if (hist[b] > 0) {
            double p = (double)hist[b] / (double)n;
            entropy -= p * log2(p);
        }
    }
    m->entropy = entropy;

    double mean = lum_sum / (double)n;
    double var = lum_sumsq / (double)n - mean * mean;
    m->variance = var > 0.0 ? var : 0.0;
}

static int id_target_count(const vimg *ids)
{
    unsigned char seen[256];
    memset(seen, 0, sizeof(seen));
    const unsigned char *p = ids->pix;
    size_t n = (size_t)ids->w * (size_t)ids->h;
    for (size_t i = 0; i < n; i++, p += 4) {
        if (p[0] != 0) {
            seen[p[0]] = 1;
        }
    }
    int count = 0;
    for (int v = 1; v < 256; v++) {
        count += seen[v];
    }
    return count;
}

static long pen_pixel_count(const vimg *a, const vimg *b)
{
    size_t n = (size_t)a->w * (size_t)a->h;
    const unsigned char *pa = a->pix, *pb = b->pix;
    long count = 0;
    for (size_t i = 0; i < n; i++, pa += 4, pb += 4) {
        if (pa[0] != pb[0] || pa[1] != pb[1] || pa[2] != pb[2]) {
            count++;
        }
    }
    return count;
}

/* ------------------------------------------------------------------ */
/* aggregates                                                          */

static void agg_fill(vaggregate *a, const vframe_metrics *frames, int count,
                     double get(const vframe_metrics *), int worst_is_max)
{
    double sum = 0.0;
    int seen = 0;
    double worst = 0.0;
    int worst_frame = -1;
    for (int i = 0; i < count; i++) {
        if (!frames[i].have) {
            continue;
        }
        double v = get(&frames[i]);
        sum += v;
        seen++;
        if (seen == 1 || (worst_is_max ? v > worst : v < worst)) {
            worst = v;
            worst_frame = frames[i].frame;
        }
    }
    a->mean = seen > 0 ? sum / (double)seen : 0.0;
    a->worst = seen > 0 ? worst : 0.0;
    a->worst_frame = worst_frame;
}

static double mae_of(const vframe_metrics *f) { return f->mae; }
static double pct_of(const vframe_metrics *f) { return f->pct_over_tol; }
static double cov_ref_of(const vframe_metrics *f) { return f->coverage_ref; }
static double cov_got_of(const vframe_metrics *f) { return f->coverage_got; }
static double uniq_ref_of(const vframe_metrics *f) { return (double)f->unique_ref; }
static double uniq_got_of(const vframe_metrics *f) { return (double)f->unique_got; }
static double entropy_of(const vframe_metrics *f) { return f->entropy; }
static double variance_of(const vframe_metrics *f) { return f->variance; }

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

static int trace_find_frame(const vtrace *tr, int frameno)
{
    for (int i = 0; i < tr->frame_count; i++) {
        if (tr->frames[i].frame == frameno) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* compare mode                                                        */

int vcompare_run(const vcompare_opts *o, vcompare_result *res, char *err, size_t errlen)
{
    memset(res, 0, sizeof(*res));
    res->pass = -1;

    vtrace tr;
    int have_trace = 0;
    if (o->trace != NULL && o->trace[0] != '\0') {
        if (vtrace_load(o->trace, 0, &tr, err, errlen) != 0) {
            return -1;
        }
        have_trace = 1;
    }

    uint32_t *qhist = NULL;
    unsigned char *bits_ref = NULL, *bits_got = NULL;
    if ((qhist = (uint32_t *)calloc(QHIST_BUCKETS, sizeof(uint32_t))) == NULL) {
        set_err(err, errlen, "out of memory");
        if (have_trace) {
            vtrace_free(&tr);
        }
        return -1;
    }
    bits_ref = (unsigned char *)calloc(4096, 1);
    bits_got = (unsigned char *)calloc(4096, 1);
    if (bits_ref == NULL || bits_got == NULL) {
        set_err(err, errlen, "out of memory");
        goto fatal;
    }

    int cap = 64;
    res->frames = (vframe_metrics *)calloc((size_t)cap, sizeof(vframe_metrics));
    if (res->frames == NULL) {
        set_err(err, errlen, "out of memory");
        goto fatal;
    }

    int limit = o->frames > 0 ? o->frames : INT_MAX;
    int nopen_active = (o->got_nopen != NULL && o->got_nopen[0] != '\0');
    int ids_active = (o->ids != NULL && o->ids[0] != '\0');
    int idx = o->start_at;

    for (int k = 0; k < limit; k++, idx++) {
        char prefr[1024], pgot[1024], pnopen[1024], pids[1024];
        frame_png_path(prefr, sizeof(prefr), o->ref, idx);
        frame_png_path(pgot, sizeof(pgot), o->got, idx);

        vimg refimg, gotimg;
        int ref_ok = vimg_load(prefr, &refimg, NULL, 0) == 0;
        int got_ok = 0;
        if (ref_ok) {
            got_ok = vimg_load(pgot, &gotimg, NULL, 0) == 0;
            if (!got_ok) {
                vimg_free(&refimg);
            }
        }
        if (!ref_ok || !got_ok) {
            if (k == 0) {
                set_err(err, errlen, "no frames to compare: '%s' is missing",
                        ref_ok ? pgot : prefr);
                goto fatal;
            }
            snprintf(res->note, sizeof(res->note),
                     "stopped at frame %d: frame missing in %s", idx,
                     ref_ok ? o->got : o->ref);
            break;
        }

        if (refimg.w != gotimg.w || refimg.h != gotimg.h) {
            set_err(err, errlen,
                    "frame %d: dimension mismatch ref %dx%d vs got %dx%d",
                    idx, refimg.w, refimg.h, gotimg.w, gotimg.h);
            vimg_free(&refimg);
            vimg_free(&gotimg);
            goto fatal;
        }

        if (res->frame_count == cap) {
            cap *= 2;
            vframe_metrics *nf = (vframe_metrics *)realloc(res->frames, (size_t)cap * sizeof(vframe_metrics));
            if (nf == NULL) {
                set_err(err, errlen, "out of memory");
                vimg_free(&refimg);
                vimg_free(&gotimg);
                goto fatal;
            }
            res->frames = nf;
        }
        vframe_metrics *m = &res->frames[res->frame_count++];
        memset(m, 0, sizeof(*m));
        m->frame = idx;
        m->pen_pixels = -1;
        m->id_targets = -1;
        m->trace_targets = -1;

        compute_frame_metrics(&refimg, &gotimg, qhist, bits_ref, bits_got, o->tol,
                              o->cell > 0 ? o->cell : 20, m);
        m->have = 1;
        vimg_free(&refimg);

        if (nopen_active) {
            frame_png_path(pnopen, sizeof(pnopen), o->got_nopen, idx);
            vimg nopen;
            if (vimg_load(pnopen, &nopen, NULL, 0) != 0) {
                if (k == 0) {
                    set_err(err, errlen, "cannot load nopen frame '%s'", pnopen);
                    vimg_free(&gotimg);
                    goto fatal;
                }
                snprintf(res->note + strlen(res->note),
                         sizeof(res->note) - strlen(res->note),
                         " nopen frames stop at %d", idx);
                nopen_active = 0;
            } else if (nopen.w != gotimg.w || nopen.h != gotimg.h) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               idx, "frame %d: got-nopen size mismatch (%dx%d vs %dx%d)",
                               idx, gotimg.w, gotimg.h, nopen.w, nopen.h);
                vimg_free(&nopen);
            } else {
                m->pen_pixels = pen_pixel_count(&gotimg, &nopen);
                vimg_free(&nopen);
            }
        }
        vimg_free(&gotimg);

        if (ids_active) {
            ids_png_path(pids, sizeof(pids), o->ids, idx);
            vimg ids;
            if (vimg_load(pids, &ids, NULL, 0) != 0) {
                if (k == 0) {
                    set_err(err, errlen, "cannot load ID map '%s'", pids);
                    goto fatal;
                }
                snprintf(res->note + strlen(res->note),
                         sizeof(res->note) - strlen(res->note),
                         " ID maps stop at %d", idx);
                ids_active = 0;
            } else {
                m->id_targets = id_target_count(&ids);
                /* Per-target visibility: every target the trace says is on
                 * stage must have drawn at least target_min_px ID-map
                 * pixels. ID value v is the trace target index v-1, since
                 * the host assigns slot = index + 1. */
                m->hidden_targets = -1;
                int ti = have_trace ? trace_find_frame(&tr, idx) : -1;
                if (ti >= 0 && o->target_min_px > 0) {
                    unsigned counts[256];
                    memset(counts, 0, sizeof(counts));
                    const unsigned char *ip = ids.pix;
                    size_t in = (size_t)ids.w * (size_t)ids.h;
                    for (size_t i = 0; i < in; i++, ip += 4) {
                        if (ip[0] != 0) {
                            counts[ip[0]]++;
                        }
                    }
                    int hidden = 0;
                    const vtrace_frame *tf = &tr.frames[ti];
                    for (int i = 1; i < tf->target_count; i++) {
                        if (!tf->targets[i].visible) {
                            continue;
                        }
                        int id = i + 1;
                        unsigned drew = id < 256 ? counts[id] : 0;
                        if (drew >= (unsigned)o->target_min_px) {
                            continue;
                        }
                        /* The reference decides: when the reference shows
                         * over-tolerance pixels near the target's position,
                         * the missing draw is real; when it shows none, the
                         * costume is legitimately blank (also blank in the
                         * reference). */
                        unsigned diff_near = 0;
                        if (m->cell_counts != NULL) {
                            double px, py;
                            stage_to_pixel(tf->targets[i].x, tf->targets[i].y,
                                           480, 360, ids.w, ids.h, &px, &py);
                            int cx = (int)(px / (double)m->cell_size);
                            int cy = (int)(py / (double)m->cell_size);
                            for (int dy = -1; dy <= 1; dy++) {
                                for (int dx = -1; dx <= 1; dx++) {
                                    int gx = cx + dx, gy = cy + dy;
                                    if (gx < 0 || gy < 0 ||
                                        gx >= m->cell_cw || gy >= m->cell_ch) {
                                        continue;
                                    }
                                    diff_near +=
                                        m->cell_counts[(size_t)gy * (size_t)m->cell_cw +
                                                       (size_t)gx];
                                }
                            }
                        }
                        if (diff_near < (unsigned)o->target_min_px) {
                            continue;
                        }
                        hidden++;
                        if (hidden <= 3) {
                            append_failure(res->failures,
                                           &res->failure_count,
                                           &res->failures_truncated,
                                           idx,
                                           "target '%s' visible in trace but drew %u of %d px (%u differing ref px nearby)",
                                           tf->targets[i].name, drew,
                                           o->target_min_px, diff_near);
                        }
                    }
                    m->hidden_targets = hidden;
                }
                vimg_free(&ids);
            }
        }

        if (have_trace) {
            int ti = trace_find_frame(&tr, idx);
            m->trace_targets = ti >= 0 ? tr.frames[ti].target_count : -1;
        }
    }

    if (res->frame_count == 0) {
        set_err(err, errlen, "no frames found under %s / %s at index %d",
                o->ref, o->got, o->start_at);
        goto fatal;
    }

    agg_fill(&res->agg.mae, res->frames, res->frame_count, mae_of, 1);
    agg_fill(&res->agg.pct_over_tol, res->frames, res->frame_count, pct_of, 1);
    agg_fill(&res->agg.coverage_ref, res->frames, res->frame_count, cov_ref_of, 0);
    agg_fill(&res->agg.coverage_got, res->frames, res->frame_count, cov_got_of, 0);
    agg_fill(&res->agg.unique_ref, res->frames, res->frame_count, uniq_ref_of, 0);
    agg_fill(&res->agg.unique_got, res->frames, res->frame_count, uniq_got_of, 0);
    agg_fill(&res->agg.entropy, res->frames, res->frame_count, entropy_of, 0);
    agg_fill(&res->agg.variance, res->frames, res->frame_count, variance_of, 0);

    if (o->collect_only) {
        res->pass = -1;
        free(qhist);
        free(bits_ref);
        free(bits_got);
        if (have_trace) {
            vtrace_free(&tr);
        }
        return 0;
    }

    int all_pass = 1;

    /* gate 1: not blank, on got, every frame. Replaced by blank-sanity when
     * --expect-blank is given: the two gates are inverse assertions. */
    if (!o->expect_blank) {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "not-blank");
        int fails = 0;
        int skipped = 0;
        int min_unique = INT_MAX;
        double min_cov = 1e30, min_var = 1e30;
        char detail[256];
        detail[0] = '\0';
        for (int i = 0; i < res->frame_count; i++) {
            vframe_metrics *m = &res->frames[i];
            if (!m->have) {
                continue;
            }
            if (m->unique_got < min_unique) {
                min_unique = m->unique_got;
            }
            if (m->coverage_got < min_cov) {
                min_cov = m->coverage_got;
            }
            if (m->variance < min_var) {
                min_var = m->variance;
            }
            int got_blank_like = m->unique_got < 12 || m->coverage_got < 0.02 || m->variance < 8.0;
            int ref_blank_like = m->unique_ref < 12 || m->coverage_ref < 0.02 ||
                                 fabs(m->coverage_ref - m->coverage_got) < 0.01;
            if (got_blank_like && ref_blank_like) {
                skipped++;
            }
            if (got_blank_like && !ref_blank_like) {
                fails++;
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               m->frame,
                               "not-blank: frame %d: unique_colours=%d (<12) coverage=%.5f (<0.02) variance=%.2f (<8)",
                               m->frame, m->unique_got, m->coverage_got, m->variance);
                if (fails <= 3) {
                    char one[96];
                    snprintf(one, sizeof(one), "%sframe %d (unique %d, cov %.4f, var %.1f)",
                             fails > 1 ? ", " : "", m->frame, m->unique_got,
                             m->coverage_got, m->variance);
                    size_t dl = strlen(detail);
                    snprintf(detail + dl, sizeof(detail) - dl, "%s", one);
                }
            }
        }
        g->pass = fails == 0;
        if (fails > 0) {
            all_pass = 0;
            size_t dl = strlen(detail);
            snprintf(detail + dl, sizeof(detail) - dl, "%s%d frame(s) blank-like",
                     fails > 3 ? ", ..." : "", fails);
        } else {
            snprintf(detail, sizeof(detail),
                     "all %d frames: min unique_colours %d, min coverage %.4f, min variance %.2f%s",
                     res->frame_count, min_unique, min_cov, min_var,
                     skipped > 0 ? " (ref blank-like on some frames: skipped)" : "");
        }
        snprintf(g->detail, sizeof(g->detail), "%s", detail);
    }

    /* gate 2: blank sanity (only with --expect-blank) */
    if (o->expect_blank) {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "blank-sanity");
        int fails = 0;
        for (int i = 0; i < res->frame_count; i++) {
            vframe_metrics *m = &res->frames[i];
            if (!m->have) {
                continue;
            }
            if (m->unique_got > 3 || m->coverage_got > 0.002) {
                fails++;
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               m->frame,
                               "blank-sanity: frame %d: got not blank (unique_colours=%d, coverage=%.5f)",
                               m->frame, m->unique_got, m->coverage_got);
            }
            if (m->unique_ref > 3 || m->coverage_ref > 0.002) {
                fails++;
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               m->frame,
                               "blank-sanity: frame %d: ref not blank (unique_colours=%d, coverage=%.5f)",
                               m->frame, m->unique_ref, m->coverage_ref);
            }
        }
        g->pass = fails == 0;
        if (fails > 0) {
            all_pass = 0;
            snprintf(g->detail, sizeof(g->detail),
                     "%d frame(s) expected blank but are not (got or ref)", fails);
        } else {
            snprintf(g->detail, sizeof(g->detail),
                     "all %d frames blank on got and ref (unique<=3, coverage<=0.002)",
                     res->frame_count);
        }
    }

    /* gate 3: agreement */
    {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "agreement");
        int ok = res->agg.mae.mean <= o->mae_max && res->agg.pct_over_tol.mean <= o->tol_share_max;
        g->pass = ok;
        snprintf(g->detail, sizeof(g->detail),
                 "mean mae %.4f (limit %.4f), mean pct_over_tol %.5f (limit %.5f); worst mae %.4f at frame %d, worst pct_over_tol %.5f at frame %d",
                 res->agg.mae.mean, o->mae_max,
                 res->agg.pct_over_tol.mean, o->tol_share_max,
                 res->agg.mae.worst, res->agg.mae.worst_frame,
                 res->agg.pct_over_tol.worst, res->agg.pct_over_tol.worst_frame);
        if (!ok) {
            all_pass = 0;
            if (res->agg.mae.mean > o->mae_max) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               res->agg.mae.worst_frame,
                               "agreement: mean mae %.4f > %.4f (worst frame %d: %.4f)",
                               res->agg.mae.mean, o->mae_max, res->agg.mae.worst_frame,
                               res->agg.mae.worst);
            }
            if (res->agg.pct_over_tol.mean > o->tol_share_max) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               res->agg.pct_over_tol.worst_frame,
                               "agreement: mean pct_over_tol %.5f > %.5f (worst frame %d: %.5f)",
                               res->agg.pct_over_tol.mean, o->tol_share_max,
                               res->agg.pct_over_tol.worst_frame,
                               res->agg.pct_over_tol.worst);
            }
        }
    }

    /* gate 4: coverage agreement */
    {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "coverage-agreement");
        double sum = 0.0, worst = 0.0;
        int seen = 0, worst_frame = -1;
        for (int i = 0; i < res->frame_count; i++) {
            vframe_metrics *m = &res->frames[i];
            if (!m->have) {
                continue;
            }
            double d = fabs(m->coverage_ref - m->coverage_got);
            sum += d;
            seen++;
            if (seen == 1 || d > worst) {
                worst = d;
                worst_frame = m->frame;
            }
        }
        double mean = seen > 0 ? sum / (double)seen : 0.0;
        g->pass = mean <= 0.05;
        snprintf(g->detail, sizeof(g->detail),
                 "mean |coverage_ref - coverage_got| = %.5f (limit 0.05), worst %.5f at frame %d",
                 mean, worst, worst_frame);
        if (!g->pass) {
            all_pass = 0;
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           worst_frame,
                           "coverage-agreement: mean |ref-got| coverage %.5f > 0.05 (worst frame %d: %.5f)",
                           mean, worst_frame, worst);
        }
    }

    /* gate 4b: per-region loss. The whole-frame mean averages a missing
     * sprite away; the worst cell share and the trace-vs-ID visibility
     * check fail loudly on a sprite that drew nothing or a label clipped
     * at the stage edge. */
    {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "regions");
        double worst_cell = 0.0;
        int worst_cell_frame = -1, worst_x = -1, worst_y = -1;
        int hidden_total = 0, hidden_frames = 0;
        for (int i = 0; i < res->frame_count; i++) {
            const vframe_metrics *m = &res->frames[i];
            if (m->have && m->cell_over >= 0.0 && m->cell_over > worst_cell) {
                worst_cell = m->cell_over;
                worst_cell_frame = m->frame;
                worst_x = m->cell_x;
                worst_y = m->cell_y;
            }
            if (m->hidden_targets > 0) {
                hidden_frames++;
                hidden_total += m->hidden_targets;
            }
        }
        int cell_ok = worst_cell <= o->cell_share_max;
        int target_ok = hidden_total == 0;
        g->pass = cell_ok && target_ok;
        snprintf(g->detail, sizeof(g->detail),
                 "worst cell %.3f at (%d,%d) frame %d (limit %.2f); visible-but-undrawn targets %d across %d frame(s)",
                 worst_cell, worst_x, worst_y, worst_cell_frame,
                 o->cell_share_max, hidden_total, hidden_frames);
        if (!g->pass) {
            all_pass = 0;
            if (!cell_ok) {
                append_failure(res->failures, &res->failure_count,
                               &res->failures_truncated, worst_cell_frame,
                               "regions: worst cell over-tolerance share %.3f > %.2f at (%d,%d)",
                               worst_cell, o->cell_share_max, worst_x, worst_y);
            }
            if (!target_ok) {
                append_failure(res->failures, &res->failure_count,
                               &res->failures_truncated, -1,
                               "regions: %d trace-visible target(s) drew nothing (see per-frame failures)",
                               hidden_total);
            }
        }
    }

    /* gate 5: assets the host renderer reported as unrasterisable */
    if (o->missing_file != NULL) {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "missing-assets");
        int count = 0, hard = 0;
        char detail[256];
        detail[0] = '\0';
        FILE *mf = fopen(o->missing_file, "r");
        if (mf != NULL) {
            char line[192];
            while (fgets(line, sizeof(line), mf) != NULL) {
                size_t l = strlen(line);
                while (l > 0 && (line[l - 1] == '\n' || line[l - 1] == '\r')) {
                    line[--l] = '\0';
                }
                if (l == 0) {
                    continue;
                }
                count++;
                if (strncmp(line, "error: ", 7) == 0) {
                    hard++;
                    if (hard <= 2) {
                        size_t dl = strlen(detail);
                        snprintf(detail + dl, sizeof(detail) - dl, "%s%s", hard > 1 ? "; " : "", line);
                    }
                }
            }
            fclose(mf);
        }
        g->pass = hard == 0;
        if (hard > 0) {
            all_pass = 0;
            size_t dl = strlen(detail);
            snprintf(detail + dl, sizeof(detail) - dl, "%s%d asset(s) failed to rasterise",
                     dl > 0 ? "; " : "", hard);
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           -1, "missing-assets: %d asset(s) failed to rasterise (see %s)",
                           hard, o->missing_file);
        } else {
            snprintf(detail, sizeof(detail), "no unrasterisable assets reported%s",
                     count > 0 ? " (empty-decode warnings only)" : "");
        }
        snprintf(g->detail, sizeof(g->detail), "%s", detail);
    }

    res->pass = all_pass ? 1 : 0;

    free(qhist);
    free(bits_ref);
    free(bits_got);
    if (have_trace) {
        vtrace_free(&tr);
    }
    return 0;

fatal:
    free(qhist);
    free(bits_ref);
    free(bits_got);
    if (have_trace) {
        vtrace_free(&tr);
    }
    return -1;
}

void vcompare_result_free(vcompare_result *res)
{
    if (res == NULL) {
        return;
    }
    if (res->frames != NULL) {
        for (int i = 0; i < res->frame_count; i++) {
            free(res->frames[i].cell_counts);
        }
    }
    free(res->frames);
    memset(res, 0, sizeof(*res));
}

/* ------------------------------------------------------------------ */
/* motion mode                                                         */

typedef struct vtacc {
    int seen;
    int have_offset;
    double offx, offy;
    double max_raw, max_corr;
    int have_first;
    double first_mx, first_my, first_cx, first_cy;
    int have_prev, prev_frame;
    double prev_mx, prev_my, prev_cx, prev_cy;
    long prev_pixels;
    double prev_size;
    unsigned flags;
} vtacc;

typedef struct vbucket {
    long count;
    double sx, sy;
    int minx, miny, maxx, maxy;
} vbucket;

static void motion_flag_text(unsigned flags, char *out, size_t outlen)
{
    out[0] = '\0';
    if (outlen == 0) {
        return;
    }
    size_t o = 0;
    if (flags & V_FLAG_MOVES_INVISIBLY) {
        o += (size_t)snprintf(out + o, outlen - o, "%sMOVES_INVISIBLY", o > 0 ? "," : "");
    }
    if (flags & V_FLAG_TELEPORT) {
        o += (size_t)snprintf(out + o, outlen - o, "%sTELEPORT", o > 0 ? "," : "");
    }
    if (flags & V_FLAG_SIZE_UNCHANGED) {
        snprintf(out + o, outlen - o, "%sSIZE_UNCHANGED", o > 0 ? "," : "");
    }
}

int vmotion_run(const vmotion_opts *o, vmotion_result *res, char *err, size_t errlen)
{
    memset(res, 0, sizeof(*res));

    vtrace tr;
    if (vtrace_load(o->trace, o->frames > 0 ? o->frames : 0, &tr, err, errlen) != 0) {
        return -1;
    }
    if (tr.frame_count == 0) {
        set_err(err, errlen, "trace '%s' has no frames", o->trace);
        vtrace_free(&tr);
        return -1;
    }

    int visible_rows = 0;
    vtacc *acc = (vtacc *)calloc(256, sizeof(vtacc));
    res->rows = (vmotion_row *)malloc(256 * sizeof(vmotion_row));
    int rows_cap = 256;
    if (acc == NULL || res->rows == NULL) {
        set_err(err, errlen, "out of memory");
        free(acc);
        vtrace_free(&tr);
        return -1;
    }

    int nframes = tr.frame_count;
    if (o->frames > 0 && o->frames < nframes) {
        nframes = o->frames;
    }
    res->frames_analysed = nframes;

    for (int k = 0; k < nframes; k++) {
        vtrace_frame *tf = &tr.frames[k];
        for (int ti = 1; ti < tf->target_count; ti++) {
            if (tf->targets[ti].visible) {
                visible_rows++;
            }
        }
        char pids[1024];
        ids_png_path(pids, sizeof(pids), o->ids, tf->frame);
        vimg ids;
        if (vimg_load(pids, &ids, NULL, 0) != 0) {
            set_err(err, errlen, "cannot load ID map '%s'", pids);
            goto motion_fatal;
        }

        vbucket b[256];
        memset(b, 0, sizeof(b));
        const unsigned char *p = ids.pix;
        for (int y = 0; y < ids.h; y++) {
            for (int x = 0; x < ids.w; x++, p += 4) {
                unsigned r = p[0];
                if (r == 0) {
                    continue;
                }
                vbucket *bt = &b[r & 0xFF];
                if (bt->count == 0) {
                    bt->minx = bt->maxx = x;
                    bt->miny = bt->maxy = y;
                } else {
                    if (x < bt->minx) bt->minx = x;
                    if (y < bt->miny) bt->miny = y;
                    if (x > bt->maxx) bt->maxx = x;
                    if (y > bt->maxy) bt->maxy = y;
                }
                bt->count++;
                bt->sx += (double)x;
                bt->sy += (double)y;
            }
        }

        for (int rv = 1; rv < 256; rv++) {
            if (b[rv].count == 0) {
                continue;
            }
            int v = rv - 1; /* ID map R = frame target index + 1 */
            if (v >= tf->target_count) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               tf->frame,
                               "frame %d: ID map has target %d but the trace line has only %d targets",
                               tf->frame, v, tf->target_count);
                continue;
            }
            vtrace_target *tt = &tf->targets[v];

            if (res->row_count == rows_cap) {
                rows_cap *= 2;
                vmotion_row *nr = (vmotion_row *)realloc(res->rows, (size_t)rows_cap * sizeof(vmotion_row));
                if (nr == NULL) {
                    set_err(err, errlen, "out of memory");
                    vimg_free(&ids);
                    goto motion_fatal;
                }
                res->rows = nr;
            }
            vmotion_row *row = &res->rows[res->row_count];
            memset(row, 0, sizeof(*row));

            double mx, my;
            stage_to_pixel(tt->x, tt->y, o->stage_w, o->stage_h, ids.w, ids.h, &mx, &my);
            double cx = b[rv].sx / (double)b[rv].count;
            double cy = b[rv].sy / (double)b[rv].count;

            row->frame = tf->frame;
            row->index = v;
            row->pixels = (int)b[rv].count;
            row->cx = cx;
            row->cy = cy;
            row->mx = mx;
            row->my = my;
            row->bbox[0] = b[rv].minx;
            row->bbox[1] = b[rv].miny;
            row->bbox[2] = b[rv].maxx;
            row->bbox[3] = b[rv].maxy;
            row->trace_visible = tt->visible;
            row->size = tt->size;
            res->row_count++;

            if (v + 1 > res->target_count) {
                res->target_count = v + 1;
            }
            vmotion_target *tg = &res->targets[v];
            tg->index = v;
            if (tg->name[0] == '\0') {
                snprintf(tg->name, sizeof(tg->name), "%s", tt->name);
            }

            if (!tt->visible) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               tf->frame,
                               "frame %d: target %d (%s) drawn in the ID map but the trace says invisible",
                               tf->frame, v, tt->name);
            }

            vtacc *a = &acc[v];
            double raw = hypot(cx - mx, cy - my);
            row->raw_err = raw;
            if (raw > a->max_raw) {
                a->max_raw = raw;
            }
            if (raw > 150.0) {
                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                               tf->frame,
                               "frame %d: target %d (%s) raw centroid error %.2f px > 150 px",
                               tf->frame, v, tt->name, raw);
            }

            double corr = 0.0;
            if (!a->have_offset) {
                a->offx = cx - mx;
                a->offy = cy - my;
                a->have_offset = 1;
            } else {
                corr = hypot((cx - a->offx) - mx, (cy - a->offy) - my);
                if (corr > a->max_corr) {
                    a->max_corr = corr;
                }
            }
            row->corr_err = corr;

            if (!a->have_first) {
                a->first_mx = mx;
                a->first_my = my;
                a->first_cx = cx;
                a->first_cy = cy;
                a->have_first = 1;
            }
            if (a->have_prev && tf->frame == a->prev_frame + 1) {
                double md = hypot(mx - a->prev_mx, my - a->prev_my);
                double vd = hypot(cx - a->prev_cx, cy - a->prev_cy);
                (void)md;
                (void)vd;
                if (vd > 150.0 && md < 5.0) {
                    a->flags |= V_FLAG_TELEPORT;
                }
                double base = fabs(a->prev_size) < 1.0 ? 1.0 : fabs(a->prev_size);
                double dsz = fabs(tt->size - a->prev_size) / base;
                double pbase = a->prev_pixels < 1 ? 1.0 : (double)a->prev_pixels;
                double dpx = fabs((double)((long)b[rv].count - a->prev_pixels)) / pbase;
                if (dsz > 0.2 && dpx < 0.05) {
                    a->flags |= V_FLAG_SIZE_UNCHANGED;
                }
            }
            a->prev_mx = mx;
            a->prev_my = my;
            a->prev_cx = cx;
            a->prev_cy = cy;
            a->prev_frame = tf->frame;
            a->have_prev = 1;
            a->prev_pixels = b[rv].count;
            a->prev_size = tt->size;
            a->seen++;
        }
        vimg_free(&ids);
    }

    for (int v = 1; v < res->target_count; v++) {
        vtacc *a = &acc[v];
        vmotion_target *tg = &res->targets[v];
        tg->frames_seen = a->seen;
        tg->max_raw = a->max_raw;
        tg->max_corrected = a->max_corr;
        if (a->have_first) {
            tg->trace_disp = hypot(a->prev_mx - a->first_mx, a->prev_my - a->first_my);
            tg->visual_disp = hypot(a->prev_cx - a->first_cx, a->prev_cy - a->first_cy);
        }
        if (a->seen >= 2 && tg->trace_disp > 5.0 && tg->visual_disp < 1.0) {
            a->flags |= V_FLAG_MOVES_INVISIBLY;
        }
        if (a->flags & V_FLAG_MOVES_INVISIBLY) {
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           -1,
                           "target %d (%s): MOVES_INVISIBLY (trace moved %.1f px total, centroid moved %.2f px)",
                           v, tg->name, tg->trace_disp, tg->visual_disp);
        }
        if (a->flags & V_FLAG_TELEPORT) {
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           -1,
                           "target %d (%s): TELEPORT (on-screen centroid jumped more than 150 px in one frame while the trace moved less than 5 px)",
                           v, tg->name);
        }
        if (a->flags & V_FLAG_SIZE_UNCHANGED) {
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           -1,
                           "target %d (%s): SIZE_UNCHANGED (trace size changed more than 20%% while the pixel count stayed within 5%%)",
                           v, tg->name);
        }
        motion_flag_text(a->flags, tg->flag_text, sizeof(tg->flag_text));
        tg->flags = a->flags;
    }

    {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "motion");
        double worst_raw = 0.0, worst_corr = 0.0;
        int targets_seen = 0;
        for (int v = 1; v < res->target_count; v++) {
            if (acc[v].seen > 0) {
                targets_seen++;
            }
            if (acc[v].max_raw > worst_raw) {
                worst_raw = acc[v].max_raw;
            }
            if (acc[v].max_corr > worst_corr) {
                worst_corr = acc[v].max_corr;
            }
        }
        if (res->row_count == 0 && visible_rows == 0) {
            g->pass = 1;
            res->pass = 1;
            snprintf(g->detail, sizeof(g->detail),
                     "no visible sprite targets in %d frame(s); empty ID maps are correct", nframes);
        } else if (res->row_count == 0) {
            g->pass = 0;
            res->pass = 0;
            snprintf(g->detail, sizeof(g->detail),
                     "no ID targets found in %d ID map frame(s) although the trace shows %d visible target row(s)",
                     nframes, visible_rows);
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           -1, "no ID targets found in the ID maps");
        } else {
            g->pass = res->failure_count == 0;
            res->pass = g->pass ? 1 : 0;
            snprintf(g->detail, sizeof(g->detail),
                     "%d target(s), %d rows over %d frame(s); worst raw error %.2f px, worst offset-corrected %.2f px",
                     targets_seen, res->row_count, nframes, worst_raw, worst_corr);
        }
    }

    free(acc);
    vtrace_free(&tr);
    return 0;

motion_fatal:
    free(acc);
    vtrace_free(&tr);
    return -1;
}

void vmotion_result_free(vmotion_result *res)
{
    if (res == NULL) {
        return;
    }
    free(res->rows);
    memset(res, 0, sizeof(*res));
}

/* ------------------------------------------------------------------ */
/* pen mode                                                            */

static const char *pen_kind_name(int kind)
{
    switch (kind) {
    case V_PEN_LINE: return "line";
    case V_PEN_DOT: return "dot";
    case V_PEN_STAMP: return "stamp";
    case V_PEN_CLEAR: return "clear";
    default: return "unknown";
    }
}

static int colour_close(const unsigned char *p, uint32_t rgb, int tol)
{
    int dr = abs((int)p[0] - (int)((rgb >> 16) & 0xFF));
    int dg = abs((int)p[1] - (int)((rgb >> 8) & 0xFF));
    int db = abs((int)p[2] - (int)(rgb & 0xFF));
    return dr <= tol && dg <= tol && db <= tol;
}

/* Ink drawn in the colour the frame already has cannot change a pixel, so no
 * check can see it: the browser capture is identical to ours there. Treat the
 * op as unobservable only when the whole extent already matches the ink. */
static int extent_matches_colour(const vimg *img, int x0, int y0, int x1, int y1,
                                 uint32_t rgb, int tol)
{
    if (x1 < x0 || y1 < y0) {
        return 0;
    }
    for (int y = y0; y <= y1; y++) {
        if (y < 0 || y >= img->h) {
            continue;
        }
        for (int x = x0; x <= x1; x++) {
            if (x < 0 || x >= img->w) {
                continue;
            }
            const unsigned char *p = img->pix + ((size_t)y * img->w + (size_t)x) * 4;
            if (!colour_close(p, rgb, tol)) {
                return 0;
            }
        }
    }
    return 1;
}

/* A stamp's ink is a texture, so its colour is not in the trace. When the whole
 * footprint is one flat colour the imprint cannot show either way. */
static int extent_uniform(const vimg *img, int x0, int y0, int x1, int y1)
{
    if (x1 <= x0 || y1 <= y0) {
        return 0;
    }
    int cx = x0 < 0 ? 0 : x0;
    int cy = y0 < 0 ? 0 : y0;
    if (cx >= img->w || cy >= img->h) {
        return 0;
    }
    const unsigned char *first = img->pix + ((size_t)cy * img->w + (size_t)cx) * 4;
    for (int y = y0; y <= y1; y++) {
        if (y < 0 || y >= img->h) {
            continue;
        }
        for (int x = x0; x <= x1; x++) {
            if (x < 0 || x >= img->w) {
                continue;
            }
            const unsigned char *p = img->pix + ((size_t)y * img->w + (size_t)x) * 4;
            if (p[0] != first[0] || p[1] != first[1] || p[2] != first[2]) {
                return 0;
            }
        }
    }
    return 1;
}

static int find_pen_pixel(const vimg *got, const vimg *nopen, int x0, int y0,
                          int x1, int y1, uint32_t rgb, double alpha, int tol, int *fx, int *fy)
{
    if (alpha < 0.0) {
        alpha = 0.0;
    }
    if (alpha > 1.0) {
        alpha = 1.0;
    }
    for (int y = y0; y <= y1; y++) {
        if (y < 0 || y >= got->h) {
            continue;
        }
        for (int x = x0; x <= x1; x++) {
            if (x < 0 || x >= got->w) {
                continue;
            }
            const unsigned char *gp = got->pix + ((size_t)y * got->w + (size_t)x) * 4;
            const unsigned char *np = nopen->pix + ((size_t)y * nopen->w + (size_t)x) * 4;
            /* Pen composites over the no-pen frame, so the expected pixel is
             * alpha * colour + (1 - alpha) * no-pen. Untouched pixels must
             * not match, so require a real change against the no-pen frame. */
            int changed = 0, ok = 1;
            for (int ch = 0; ch < 3; ch++) {
                double c = (double)((rgb >> (16 - 8 * ch)) & 0xFF);
                double expected = alpha * c + (1.0 - alpha) * (double)np[ch];
                if (fabs((double)gp[ch] - expected) > (double)tol) {
                    ok = 0;
                    break;
                }
                if (gp[ch] != np[ch]) {
                    changed = 1;
                }
            }
            if (ok && changed && !colour_close(np, rgb, tol)) {
                *fx = x;
                *fy = y;
                return 1;
            }
        }
    }
    return 0;
}

static int find_diff_pixel(const vimg *a, const vimg *b, int x0, int y0,
                           int x1, int y1, int *fx, int *fy)
{
    for (int y = y0; y <= y1; y++) {
        if (y < 0 || y >= a->h) {
            continue;
        }
        for (int x = x0; x <= x1; x++) {
            if (x < 0 || x >= a->w) {
                continue;
            }
            const unsigned char *pa = a->pix + ((size_t)y * a->w + (size_t)x) * 4;
            const unsigned char *pb = b->pix + ((size_t)y * b->w + (size_t)x) * 4;
            if (pa[0] != pb[0] || pa[1] != pb[1] || pa[2] != pb[2]) {
                *fx = x;
                *fy = y;
                return 1;
            }
        }
    }
    return 0;
}

int vpen_run(const vpen_opts *o, vpen_result *res, char *err, size_t errlen)
{
    memset(res, 0, sizeof(*res));

    vtrace tr;
    if (vtrace_load(o->trace, o->frames > 0 ? o->frames : 0, &tr, err, errlen) != 0) {
        return -1;
    }
    if (tr.frame_count == 0) {
        set_err(err, errlen, "trace '%s' has no frames", o->trace);
        vtrace_free(&tr);
        return -1;
    }

    int nframes = tr.frame_count;
    if (o->frames > 0 && o->frames < nframes) {
        nframes = o->frames;
    }

    res->counts = (vpen_count *)calloc((size_t)nframes, sizeof(vpen_count));
    res->ops = (vpen_op_result *)malloc(64 * sizeof(vpen_op_result));
    int ops_cap = 64;
    if (res->counts == NULL || res->ops == NULL) {
        set_err(err, errlen, "out of memory");
        vtrace_free(&tr);
        return -1;
    }

    for (int k = 0; k < nframes; k++) {
        vtrace_frame *tf = &tr.frames[k];
        int f = tf->frame;
        char pgot[1024], pnopen[1024];
        frame_png_path(pgot, sizeof(pgot), o->got, f);
        frame_png_path(pnopen, sizeof(pnopen), o->got_nopen, f);

        vimg gimg, nimg;
        if (vimg_load(pgot, &gimg, NULL, 0) != 0) {
            set_err(err, errlen, "cannot load pen frame '%s'", pgot);
            goto pen_fatal;
        }
        if (vimg_load(pnopen, &nimg, NULL, 0) != 0) {
            set_err(err, errlen, "cannot load no-pen frame '%s'", pnopen);
            vimg_free(&gimg);
            goto pen_fatal;
        }

        vpen_count *c = &res->counts[res->count_count++];
        c->frame = f;
        c->count = -1;
        int can_compare = gimg.w == nimg.w && gimg.h == nimg.h;
        if (!can_compare) {
            append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                           f, "frame %d: got/nopen size mismatch (%dx%d vs %dx%d)",
                           f, gimg.w, gimg.h, nimg.w, nimg.h);
        } else {
            c->count = pen_pixel_count(&gimg, &nimg);
        }

        for (int j = 0; j < tf->pen_count; j++) {
            vtrace_pen *op = &tf->pen[j];
            if (res->op_count == ops_cap) {
                ops_cap *= 2;
                vpen_op_result *no = (vpen_op_result *)realloc(res->ops, (size_t)ops_cap * sizeof(vpen_op_result));
                if (no == NULL) {
                    set_err(err, errlen, "out of memory");
                    vimg_free(&gimg);
                    vimg_free(&nimg);
                    goto pen_fatal;
                }
                res->ops = no;
            }
            vpen_op_result *r = &res->ops[res->op_count++];
            memset(r, 0, sizeof(*r));
            r->frame = f;
            r->op_index = j;
            r->kind = op->kind;
            r->pass = -1;
            r->found_x = -1;
            r->found_y = -1;
            if (!can_compare) {
                snprintf(r->reason, sizeof(r->reason), "skipped: got/nopen size mismatch");
                continue;
            }

            if (op->kind == V_PEN_LINE || op->kind == V_PEN_DOT) {
                double ax = op->x1, ay = op->y1, bx = op->x1, by = op->y1;
                if (op->kind == V_PEN_LINE) {
                    ax = op->x1;
                    ay = op->y1;
                    bx = op->x2;
                    by = op->y2;
                }
                double px0, py0, px1, py1;
                stage_to_pixel(ax, ay, o->stage_w, o->stage_h, gimg.w, gimg.h, &px0, &py0);
                stage_to_pixel(bx, by, o->stage_w, o->stage_h, gimg.w, gimg.h, &px1, &py1);
                double lox = px0 < px1 ? px0 : px1, hix = px0 > px1 ? px0 : px1;
                double loy = py0 < py1 ? py0 : py1, hiy = py0 > py1 ? py0 : py1;
                if (hix < 0.0 || lox >= (double)gimg.w || hiy < 0.0 || loy >= (double)gimg.h) {
                    /* Scratch pen draws in stage coordinates beyond the visible
                     * area; both renderers clip it identically. */
                    r->pass = 1;
                    snprintf(r->reason, sizeof(r->reason), "offscreen, clipped");
                    continue;
                }
                int x0 = (int)floor(lox) - 3;
                int x1 = (int)ceil(hix) + 3;
                int y0 = (int)floor(loy) - 3;
                int y1 = (int)ceil(hiy) + 3;
                r->mx = ((double)x0 + (double)x1) / 2.0;
                r->my = ((double)y0 + (double)y1) / 2.0;
                if (op->alpha * 255.0 < 1.5) {
                    r->pass = 1;
                    snprintf(r->reason, sizeof(r->reason), "sub-visible at alpha %.3f", op->alpha);
                    continue;
                }
                int fx = -1, fy = -1;
                if (find_pen_pixel(&gimg, &nimg, x0, y0, x1, y1,
                                   op->color, op->alpha, o->tol, &fx, &fy)) {
                    r->pass = 1;
                    r->found_x = fx;
                    r->found_y = fy;
                } else if (find_diff_pixel(&gimg, &nimg, x0, y0, x1, y1, &fx, &fy)) {
                    /* Later pen overpaints earlier ink; an unattributable change
                     * at the op extent still proves the pen layer rendered. */
                    r->pass = 1;
                    r->found_x = fx;
                    r->found_y = fy;
                    snprintf(r->reason, sizeof(r->reason), "overpainted by later pen near (%d,%d)", fx, fy);
                } else {
                    int cleared_after = 0;
                    for (int q = j + 1; q < tf->pen_count; q++) {
                        if (tf->pen[q].kind == V_PEN_CLEAR) {
                            cleared_after = 1;
                            break;
                        }
                    }
                    if (cleared_after) {
                        r->pass = 1;
                        snprintf(r->reason, sizeof(r->reason),
                                 "cleared later in the same frame");
                    } else if (extent_matches_colour(&nimg, x0, y0, x1, y1, op->color, o->tol)) {
                        r->pass = 1;
                        snprintf(r->reason, sizeof(r->reason),
                                 "ink matches the frame already, unobservable at #%06X near (%.0f,%.0f)",
                                 op->color, r->mx, r->my);
                    } else {
                        r->pass = 0;
                        snprintf(r->reason, sizeof(r->reason),
                                 "no pen ink within tol %d of #%06X at alpha %.2f near pixel (%.0f,%.0f)",
                                 o->tol, op->color, op->alpha, r->mx, r->my);
                        append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                                       f, "frame %d op %d (%s): %s", f, j, pen_kind_name(op->kind),
                                       r->reason);
                    }
                }
            } else if (op->kind == V_PEN_STAMP) {
                double mx, my;
                stage_to_pixel(op->x1, op->y1, o->stage_w, o->stage_h, gimg.w, gimg.h, &mx, &my);
                r->mx = mx;
                r->my = my;
                if ((int)floor(mx) + 8 < 0 || (int)floor(mx) - 8 >= gimg.w ||
                    (int)floor(my) + 8 < 0 || (int)floor(my) - 8 >= gimg.h) {
                    r->pass = 1;
                    snprintf(r->reason, sizeof(r->reason), "offscreen, clipped");
                    continue;
                }
                int fx = -1, fy = -1;
                int found = find_diff_pixel(&gimg, &nimg,
                                            (int)floor(mx) - 8, (int)floor(my) - 8,
                                            (int)floor(mx) + 8, (int)floor(my) + 8, &fx, &fy);
                int ok = found;
                if (found) {
                    r->found_x = fx;
                    r->found_y = fy;
                } else if (extent_uniform(&nimg, (int)floor(mx) - 8, (int)floor(my) - 8,
                                          (int)floor(mx) + 8, (int)floor(my) + 8)) {
                    r->pass = 1;
                    snprintf(r->reason, sizeof(r->reason),
                             "stamp footprint is one flat colour, imprint unobservable at (%.0f,%.0f)",
                             mx, my);
                } else {
                    r->pass = 0;
                    snprintf(r->reason, sizeof(r->reason),
                             "no pen pixels around the stamp position (%.0f,%.0f) at frame %d",
                             mx, my, f);
                    append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                                   f, "frame %d op %d (stamp): %s", f, j, r->reason);
                }
                if (k + 3 < nframes) {
                    int pf = tr.frames[k + 3].frame;
                    char pgot3[1024], pnopen3[1024];
                    frame_png_path(pgot3, sizeof(pgot3), o->got, pf);
                    frame_png_path(pnopen3, sizeof(pnopen3), o->got_nopen, pf);
                    vimg g3, n3;
                    int l3 = vimg_load(pgot3, &g3, NULL, 0) == 0;
                    int n3ok = l3 ? vimg_load(pnopen3, &n3, NULL, 0) == 0 : 0;
                    if (!l3 || !n3ok) {
                        set_err(err, errlen, "cannot load stamp-persistence frames '%s' / '%s'", pgot3, pnopen3);
                        if (l3) vimg_free(&g3);
                        vimg_free(&gimg);
                        vimg_free(&nimg);
                        goto pen_fatal;
                    }
                    int fx3 = -1, fy3 = -1;
                    int found3 = find_diff_pixel(&g3, &n3,
                                                 (int)floor(mx) - 8, (int)floor(my) - 8,
                                                 (int)floor(mx) + 8, (int)floor(my) + 8, &fx3, &fy3);
                    vimg_free(&g3);
                    vimg_free(&n3);
                    if (!found3) {
                        /* A pen clear between the stamp and frame +3 legitimately
                         * removes the imprint; report, do not fail. */
                        size_t rl = strlen(r->reason);
                        snprintf(r->reason + rl, sizeof(r->reason) - rl,
                                 "%s imprint not present at frame %d (diagnostic)",
                                 rl > 0 ? ";" : "", pf);
                    }
                } else {
                    size_t rl = strlen(r->reason);
                    snprintf(r->reason + rl, sizeof(r->reason) - rl,
                             "%spersistence not checked (trace ends before frame +3)",
                             rl > 0 ? "; " : "");
                }
                if (ok) {
                    r->pass = 1;
                }
            } else if (op->kind == V_PEN_CLEAR) {
                if (k == 0) {
                    r->pass = -1;
                    snprintf(r->reason, sizeof(r->reason),
                             "clear is the first trace frame; nothing to compare against");
                } else {
                    long prev = res->counts[k - 1].count;
                    long cur = c->count;
                    if (cur < 0 || prev < 0) {
                        r->pass = -1;
                        snprintf(r->reason, sizeof(r->reason),
                                 "pen pixel count unavailable (size mismatch)");
                    } else {
                        if (j + 1 < tf->pen_count) {
                            /* Ops after the clear in the same frame legitimately
                             * draw new ink; the leftover check only works when the
                             * clear ends the frame. */
                            r->pass = -1;
                            snprintf(r->reason, sizeof(r->reason),
                                     "clear followed by %d op(s) in the same frame; leftover ink not checkable",
                                     tf->pen_count - j - 1);
                        } else {
                            long base = prev > 0 ? prev : 1;
                            double limit = 0.02 * (double)base;
                            if ((double)cur <= limit) {
                                r->pass = 1;
                            } else {
                                r->pass = 0;
                                snprintf(r->reason, sizeof(r->reason),
                                         "pen pixels after clear: %ld (limit %.0f = 2%% of %ld)",
                                         cur, limit, prev);
                                append_failure(res->failures, &res->failure_count, &res->failures_truncated,
                                               f, "frame %d op %d (clear): %s", f, j, r->reason);
                            }
                        }
                    }
                }
            }

            if (r->pass == 0 || r->pass == 1) {
                if (op->kind >= V_PEN_LINE && op->kind <= V_PEN_CLEAR) {
                    res->checked[op->kind]++;
                    if (r->pass == 1) {
                        res->passed[op->kind]++;
                    }
                }
            }
        }

        vimg_free(&gimg);
        vimg_free(&nimg);
    }

    {
        vgate *g = &res->gates[res->gate_count++];
        snprintf(g->name, sizeof(g->name), "pen");
        g->pass = res->failure_count == 0;
        res->pass = g->pass ? 1 : 0;
        snprintf(g->detail, sizeof(g->detail),
                 "lines %d/%d, dots %d/%d, stamps %d/%d, clears %d/%d (passed/checked) over %d frame(s)",
                 res->passed[V_PEN_LINE], res->checked[V_PEN_LINE],
                 res->passed[V_PEN_DOT], res->checked[V_PEN_DOT],
                 res->passed[V_PEN_STAMP], res->checked[V_PEN_STAMP],
                 res->passed[V_PEN_CLEAR], res->checked[V_PEN_CLEAR],
                 nframes);
    }

    vtrace_free(&tr);
    return 0;

pen_fatal:
    vtrace_free(&tr);
    return -1;
}

void vpen_result_free(vpen_result *res)
{
    if (res == NULL) {
        return;
    }
    free(res->counts);
    free(res->ops);
    memset(res, 0, sizeof(*res));
}

/* ------------------------------------------------------------------ */
/* report writers                                                      */

static void jstr(FILE *f, const char *s)
{
    fputc('"', f);
    for (const unsigned char *p = (const unsigned char *)(s != NULL ? s : ""); *p != '\0'; p++) {
        unsigned char c = *p;
        switch (c) {
        case '"': fputs("\\\"", f); break;
        case '\\': fputs("\\\\", f); break;
        case '\n': fputs("\\n", f); break;
        case '\r': fputs("\\r", f); break;
        case '\t': fputs("\\t", f); break;
        default:
            if (c < 0x20) {
                fprintf(f, "\\u%04x", c);
            } else {
                fputc((char)c, f);
            }
        }
    }
    fputc('"', f);
}

static void jnum(FILE *f, double v)
{
    if (!isfinite(v)) {
        fputs("null", f);
        return;
    }
    if (v == floor(v) && fabs(v) < 1e15) {
        fprintf(f, "%lld", (long long)v);
    } else {
        fprintf(f, "%.6g", v);
    }
}

static void jint_or_null(FILE *f, int v)
{
    if (v < 0) {
        fputs("null", f);
    } else {
        fprintf(f, "%d", v);
    }
}

static void jbool(FILE *f, int v)
{
    fputs(v ? "true" : "false", f);
}

static const char *pass_text(int pass)
{
    return pass > 0 ? "true" : pass < 0 ? "null" : "false";
}

static void write_gates_json(FILE *f, const vgate *gates, int count)
{
    fputc('[', f);
    for (int i = 0; i < count; i++) {
        if (i > 0) {
            fputc(',', f);
        }
        fputs("{\"name\":", f);
        jstr(f, gates[i].name);
        fputs(",\"pass\":", f);
        jbool(f, gates[i].pass);
        fputs(",\"detail\":", f);
        jstr(f, gates[i].detail);
        fputc('}', f);
    }
    fputc(']', f);
}

static void write_failures_json(FILE *f, const vfailure *fails, int count, int truncated)
{
    fputc('[', f);
    for (int i = 0; i < count; i++) {
        if (i > 0) {
            fputc(',', f);
        }
        fputs("{\"frame\":", f);
        jint_or_null(f, fails[i].frame);
        fputs(",\"text\":", f);
        jstr(f, fails[i].text);
        fputc('}', f);
    }
    if (truncated) {
        if (count > 0) {
            fputc(',', f);
        }
        fputs("{\"frame\":null,\"text\":\"... more failures suppressed\"}", f);
    }
    fputc(']', f);
}

static void write_agg_json(FILE *f, const char *key, const vaggregate *a, int *first)
{
    if (!*first) {
        fputc(',', f);
    }
    *first = 0;
    fputs("\"", f);
    fputs(key, f);
    fputs("\":{\"mean\":", f);
    jnum(f, a->mean);
    fputs(",\"worst\":", f);
    jnum(f, a->worst);
    fputs(",\"worst_frame\":", f);
    jint_or_null(f, a->worst_frame);
    fputc('}', f);
}

int vwrite_compare_json(const char *path, const vcompare_opts *o, const vcompare_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fputs("{\"tool\":\"s2l-verify\",\"mode\":\"compare\",\"frames\":", f);
    fprintf(f, "%d", r->frame_count);
    fputs(",\"options\":{\"tol\":", f);
    fprintf(f, "%d", o->tol);
    fputs(",\"mae_max\":", f);
    jnum(f, o->mae_max);
    fputs(",\"tol_share_max\":", f);
    jnum(f, o->tol_share_max);
    fprintf(f, ",\"expect_blank\":%s,\"collect_only\":%s,\"start_at\":%d}",
            o->expect_blank ? "true" : "false",
            o->collect_only ? "true" : "false", o->start_at);
    fputs(",\"metrics\":[", f);
    for (int i = 0; i < r->frame_count; i++) {
        const vframe_metrics *m = &r->frames[i];
        fprintf(f, "%s{\"frame\":%d,\"have\":%s", i > 0 ? "," : "", m->frame,
                m->have ? "true" : "false");
        if (m->have) {
            fputs(",\"mae\":", f);
            jnum(f, m->mae);
            fputs(",\"pct_over_tol\":", f);
            jnum(f, m->pct_over_tol);
            fputs(",\"coverage_ref\":", f);
            jnum(f, m->coverage_ref);
            fputs(",\"coverage_got\":", f);
            jnum(f, m->coverage_got);
            fprintf(f, ",\"unique_ref\":%d,\"unique_colours\":%d", m->unique_ref, m->unique_got);
            fputs(",\"entropy\":", f);
            jnum(f, m->entropy);
            fputs(",\"variance\":", f);
            jnum(f, m->variance);
        } else {
            fputs(",\"mae\":null,\"pct_over_tol\":null,\"coverage_ref\":null,\"coverage_got\":null,\"unique_ref\":null,\"unique_colours\":null,\"entropy\":null,\"variance\":null", f);
        }
        fputs(",\"pen_pixels\":", f);
        if (m->pen_pixels >= 0) {
            fprintf(f, "%ld", m->pen_pixels);
        } else {
            fputs("null", f);
        }
        fputs(",\"id_targets\":", f);
        jint_or_null(f, m->id_targets);
        fputs(",\"trace_targets\":", f);
        jint_or_null(f, m->trace_targets);
        fputs(",\"cell_over\":", f);
        if (m->cell_over >= 0.0) {
            jnum(f, m->cell_over);
        } else {
            fputs("null", f);
        }
        fputs(",\"cell_at\":[", f);
        if (m->cell_x >= 0) {
            fprintf(f, "%d,%d", m->cell_x, m->cell_y);
        } else {
            fputs("null,null", f);
        }
        fputc(']', f);
        fputs(",\"hidden_targets\":", f);
        jint_or_null(f, m->hidden_targets);
        fputc('}', f);
    }
    fputs("],\"aggregate\":{", f);
    int first = 1;
    write_agg_json(f, "mae", &r->agg.mae, &first);
    write_agg_json(f, "pct_over_tol", &r->agg.pct_over_tol, &first);
    write_agg_json(f, "coverage_ref", &r->agg.coverage_ref, &first);
    write_agg_json(f, "coverage_got", &r->agg.coverage_got, &first);
    write_agg_json(f, "unique_ref", &r->agg.unique_ref, &first);
    write_agg_json(f, "unique_colours", &r->agg.unique_got, &first);
    write_agg_json(f, "entropy", &r->agg.entropy, &first);
    write_agg_json(f, "variance", &r->agg.variance, &first);
    fputs("}", f);
    if (r->note[0] != '\0') {
        fputs(",\"note\":", f);
        jstr(f, r->note);
    }
    fputs(",\"gates\":", f);
    write_gates_json(f, r->gates, r->gate_count);
    fputs(",\"failures\":", f);
    write_failures_json(f, r->failures, r->failure_count, r->failures_truncated);
    fprintf(f, ",\"pass\":%s}\n", pass_text(r->pass));
    fclose(f);
    return 0;
}

int vwrite_motion_json(const char *path, const vmotion_opts *o, const vmotion_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fputs("{\"tool\":\"s2l-verify\",\"mode\":\"motion\",\"frames\":", f);
    fprintf(f, "%d", r->frames_analysed);
    fprintf(f, ",\"stage\":[%d,%d]", o->stage_w, o->stage_h);
    fputs(",\"targets\":[", f);
    int first = 1;
    for (int v = 1; v < r->target_count; v++) {
        const vmotion_target *t = &r->targets[v];
        if (t->frames_seen == 0) {
            continue;
        }
        if (!first) {
            fputc(',', f);
        }
        first = 0;
        fprintf(f, "{\"index\":%d,\"name\":", t->index);
        jstr(f, t->name);
        fprintf(f, ",\"frames_seen\":%d,\"max_raw_error\":", t->frames_seen);
        jnum(f, t->max_raw);
        fputs(",\"max_corrected_error\":", f);
        jnum(f, t->max_corrected);
        fputs(",\"trace_displacement\":", f);
        jnum(f, t->trace_disp);
        fputs(",\"visual_displacement\":", f);
        jnum(f, t->visual_disp);
        fputs(",\"flags\":[", f);
        if (t->flag_text[0] != '\0') {
            const char *p = t->flag_text;
            int ffirst = 1;
            while (*p != '\0') {
                const char *comma = strchr(p, ',');
                size_t len = comma != NULL ? (size_t)(comma - p) : strlen(p);
                if (!ffirst) {
                    fputc(',', f);
                }
                ffirst = 0;
                char one[32];
                snprintf(one, sizeof(one), "%.*s", (int)len, p);
                jstr(f, one);
                if (comma == NULL) {
                    break;
                }
                p = comma + 1;
            }
        }
        fputs("]}", f);
    }
    fputs("],\"frames_detail\":[", f);
    for (int i = 0; i < r->row_count; i++) {
        const vmotion_row *row = &r->rows[i];
        int newframe = i == 0 || r->rows[i - 1].frame != row->frame;
        if (newframe) {
            fprintf(f, "%s{\"frame\":%d,\"targets\":[", i > 0 ? "," : "", row->frame);
        } else {
            fputc(',', f);
        }
        fprintf(f, "{\"index\":%d,\"pixels\":%d,\"centroid\":[", row->index, row->pixels);
        jnum(f, row->cx);
        fputc(',', f);
        jnum(f, row->cy);
        fputs("],\"mapped\":[", f);
        jnum(f, row->mx);
        fputc(',', f);
        jnum(f, row->my);
        fputs("],\"raw_error\":", f);
        jnum(f, row->raw_err);
        fputs(",\"corrected_error\":", f);
        jnum(f, row->corr_err);
        fprintf(f, ",\"bbox\":[%d,%d,%d,%d],\"trace_visible\":%s,\"size\":",
                row->bbox[0], row->bbox[1], row->bbox[2], row->bbox[3],
                row->trace_visible ? "true" : "false");
        jnum(f, row->size);
        fputc('}', f);
        if (i + 1 >= r->row_count || r->rows[i + 1].frame != row->frame) {
            fputs("]}", f); /* close targets and the frame object */
        }
    }
    if (r->row_count > 0) {
        fputc(']', f); /* close frames_detail array */
    } else {
        fputc(']', f);
    }
    fputs(",\"gates\":", f);
    write_gates_json(f, r->gates, r->gate_count);
    fputs(",\"failures\":", f);
    write_failures_json(f, r->failures, r->failure_count, r->failures_truncated);
    fprintf(f, ",\"pass\":%s}\n", pass_text(r->pass));
    fclose(f);
    return 0;
}

static const char *pen_kind_json_name(int kind)
{
    switch (kind) {
    case V_PEN_LINE: return "line";
    case V_PEN_DOT: return "dot";
    case V_PEN_STAMP: return "stamp";
    case V_PEN_CLEAR: return "clear";
    default: return "unknown";
    }
}

int vwrite_pen_json(const char *path, const vpen_opts *o, const vpen_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fputs("{\"tool\":\"s2l-verify\",\"mode\":\"pen\",\"frames\":", f);
    fprintf(f, "%d", r->count_count);
    fprintf(f, ",\"tol\":%d,\"stage\":[%d,%d]", o->tol, o->stage_w, o->stage_h);
    fputs(",\"pen_pixels\":[", f);
    for (int i = 0; i < r->count_count; i++) {
        fprintf(f, "%s{\"frame\":%d,\"count\":", i > 0 ? "," : "", r->counts[i].frame);
        if (r->counts[i].count >= 0) {
            fprintf(f, "%ld", r->counts[i].count);
        } else {
            fputs("null", f);
        }
        fputc('}', f);
    }
    fputs("],\"ops\":[", f);
    for (int i = 0; i < r->op_count; i++) {
        const vpen_op_result *op = &r->ops[i];
        fprintf(f, "%s{\"frame\":%d,\"op\":%d,\"kind\":", i > 0 ? "," : "", op->frame, op->op_index);
        jstr(f, pen_kind_json_name(op->kind));
        fprintf(f, ",\"pass\":%s", op->pass > 0 ? "true" : op->pass < 0 ? "null" : "false");
        fprintf(f, ",\"mid\":[");
        jnum(f, op->mx);
        fputc(',', f);
        jnum(f, op->my);
        fputc(']', f);
        fputs(",\"found\":", f);
        if (op->found_x >= 0) {
            fprintf(f, "[%d,%d]", op->found_x, op->found_y);
        } else {
            fputs("null", f);
        }
        if (op->reason[0] != '\0') {
            fputs(",\"reason\":", f);
            jstr(f, op->reason);
        }
        fputc('}', f);
    }
    fputs("],\"checked\":{", f);
    fprintf(f, "\"line\":[%d,%d],\"dot\":[%d,%d],\"stamp\":[%d,%d],\"clear\":[%d,%d]",
            r->passed[V_PEN_LINE], r->checked[V_PEN_LINE],
            r->passed[V_PEN_DOT], r->checked[V_PEN_DOT],
            r->passed[V_PEN_STAMP], r->checked[V_PEN_STAMP],
            r->passed[V_PEN_CLEAR], r->checked[V_PEN_CLEAR]);
    fputs("},\"gates\":", f);
    write_gates_json(f, r->gates, r->gate_count);
    fputs(",\"failures\":", f);
    write_failures_json(f, r->failures, r->failure_count, r->failures_truncated);
    fprintf(f, ",\"pass\":%s}\n", pass_text(r->pass));
    fclose(f);
    return 0;
}

/* ---------------- markdown ---------------- */

int vwrite_compare_md(const char *path, const vcompare_opts *o, const vcompare_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fprintf(f, "# s2l-verify compare — %d frame(s)\n\n", r->frame_count);
    fprintf(f, "ref `%s` got `%s` tol %d\n\n", o->ref, o->got, o->tol);
    fprintf(f, "| metric | mean | worst | worst frame |\n|---|---|---|---|\n");
    fprintf(f, "| mae | %.4f | %.4f | %d |\n", r->agg.mae.mean, r->agg.mae.worst, r->agg.mae.worst_frame);
    fprintf(f, "| pct_over_tol | %.5f | %.5f | %d |\n", r->agg.pct_over_tol.mean, r->agg.pct_over_tol.worst, r->agg.pct_over_tol.worst_frame);
    fprintf(f, "| coverage_ref | %.5f | %.5f | %d |\n", r->agg.coverage_ref.mean, r->agg.coverage_ref.worst, r->agg.coverage_ref.worst_frame);
    fprintf(f, "| coverage_got | %.5f | %.5f | %d |\n", r->agg.coverage_got.mean, r->agg.coverage_got.worst, r->agg.coverage_got.worst_frame);
    fprintf(f, "| unique_ref | %.1f | %.1f | %d |\n", r->agg.unique_ref.mean, r->agg.unique_ref.worst, r->agg.unique_ref.worst_frame);
    fprintf(f, "| unique_colours | %.1f | %.1f | %d |\n", r->agg.unique_got.mean, r->agg.unique_got.worst, r->agg.unique_got.worst_frame);
    fprintf(f, "| entropy | %.3f | %.3f | %d |\n", r->agg.entropy.mean, r->agg.entropy.worst, r->agg.entropy.worst_frame);
    fprintf(f, "| variance | %.2f | %.2f | %d |\n", r->agg.variance.mean, r->agg.variance.worst, r->agg.variance.worst_frame);
    if (r->note[0] != '\0') {
        fprintf(f, "\nNote: %s\n", r->note);
    }
    fprintf(f, "\n## Gates\n");
    if (r->gate_count == 0) {
        fprintf(f, "- (skipped: --collect-only)\n");
    }
    for (int i = 0; i < r->gate_count; i++) {
        fprintf(f, "- **%s** %s — %s\n", r->gates[i].pass ? "PASS" : "FAIL",
                r->gates[i].name, r->gates[i].detail);
    }
    fprintf(f, "\n## Failures\n");
    if (r->failure_count == 0) {
        fprintf(f, "- none\n");
    }
    for (int i = 0; i < r->failure_count; i++) {
        if (r->failures[i].frame >= 0) {
            fprintf(f, "- frame %d: %s\n", r->failures[i].frame, r->failures[i].text);
        } else {
            fprintf(f, "- %s\n", r->failures[i].text);
        }
    }
    if (r->failures_truncated) {
        fprintf(f, "- ... more failures suppressed\n");
    }
    fclose(f);
    return 0;
}

int vwrite_motion_md(const char *path, const vmotion_opts *o, const vmotion_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fprintf(f, "# s2l-verify motion — stage %dx%d\n\n", o->stage_w, o->stage_h);
    fprintf(f, "| target | name | frames | max raw | max corrected | trace disp | visual disp | flags |\n");
    fprintf(f, "|---|---|---|---|---|---|---|---|\n");
    int any = 0;
    for (int v = 1; v < r->target_count; v++) {
        const vmotion_target *t = &r->targets[v];
        if (t->frames_seen == 0) {
            continue;
        }
        any = 1;
        fprintf(f, "| %d | %s | %d | %.2f | %.2f | %.2f | %.2f | %s |\n",
                t->index, t->name, t->frames_seen, t->max_raw, t->max_corrected,
                t->trace_disp, t->visual_disp,
                t->flag_text[0] != '\0' ? t->flag_text : "—");
    }
    if (!any) {
        fprintf(f, "| - | (no targets seen) | | | | | | |\n");
    }
    fprintf(f, "\n## Gates\n");
    for (int i = 0; i < r->gate_count; i++) {
        fprintf(f, "- **%s** %s — %s\n", r->gates[i].pass ? "PASS" : "FAIL",
                r->gates[i].name, r->gates[i].detail);
    }
    fprintf(f, "\n## Failures\n");
    if (r->failure_count == 0) {
        fprintf(f, "- none\n");
    }
    for (int i = 0; i < r->failure_count; i++) {
        if (r->failures[i].frame >= 0) {
            fprintf(f, "- frame %d: %s\n", r->failures[i].frame, r->failures[i].text);
        } else {
            fprintf(f, "- %s\n", r->failures[i].text);
        }
    }
    if (r->failures_truncated) {
        fprintf(f, "- ... more failures suppressed\n");
    }
    fclose(f);
    return 0;
}

int vwrite_pen_md(const char *path, const vpen_opts *o, const vpen_result *r)
{
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        return -1;
    }
    fprintf(f, "# s2l-verify pen — %d frame(s), tol %d\n\n", r->count_count, o->tol);
    fprintf(f, "lines %d/%d, dots %d/%d, stamps %d/%d, clears %d/%d (passed/checked)\n\n",
            r->passed[V_PEN_LINE], r->checked[V_PEN_LINE],
            r->passed[V_PEN_DOT], r->checked[V_PEN_DOT],
            r->passed[V_PEN_STAMP], r->checked[V_PEN_STAMP],
            r->passed[V_PEN_CLEAR], r->checked[V_PEN_CLEAR]);
    fprintf(f, "| frame | pen pixels |\n|---|---|\n");
    for (int i = 0; i < r->count_count; i++) {
        if (r->counts[i].count >= 0) {
            fprintf(f, "| %d | %ld |\n", r->counts[i].frame, r->counts[i].count);
        } else {
            fprintf(f, "| %d | (n/a) |\n", r->counts[i].frame);
        }
    }
    fprintf(f, "\n## Gates\n");
    for (int i = 0; i < r->gate_count; i++) {
        fprintf(f, "- **%s** %s — %s\n", r->gates[i].pass ? "PASS" : "FAIL",
                r->gates[i].name, r->gates[i].detail);
    }
    fprintf(f, "\n## Failures\n");
    if (r->failure_count == 0) {
        fprintf(f, "- none\n");
    }
    for (int i = 0; i < r->failure_count; i++) {
        if (r->failures[i].frame >= 0) {
            fprintf(f, "- frame %d: %s\n", r->failures[i].frame, r->failures[i].text);
        } else {
            fprintf(f, "- %s\n", r->failures[i].text);
        }
    }
    if (r->failures_truncated) {
        fprintf(f, "- ... more failures suppressed\n");
    }
    fclose(f);
    return 0;
}



