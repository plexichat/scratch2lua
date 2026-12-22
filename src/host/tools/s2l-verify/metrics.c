/* s2l-verify core: per-frame pixel metrics, gates, motion and pen analysis,
 * trace parsing and report writers. See metrics.h and README.md. */

#include "metrics_internal.h"

#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------ */
/* small helpers                                                       */

void set_err(char *err, size_t errlen, const char *fmt, ...)
{
    if (err == NULL || errlen == 0) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
}

void frame_png_path(char *buf, size_t buflen, const char *dir, int index)
{
    snprintf(buf, buflen, "%s/frame_%04u.png", dir, (unsigned)index);
}

void ids_png_path(char *buf, size_t buflen, const char *dir, int index)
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

void stage_to_pixel(double x, double y, int stage_w, int stage_h,
                    int img_w, int img_h, double *px, double *py)
{
    *px = (x + (double)stage_w / 2.0) * (double)img_w / (double)stage_w;
    *py = ((double)stage_h / 2.0 - y) * (double)img_h / (double)stage_h;
}

void append_failure(vfailure *failures, int *count, int *truncated,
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
/* per-frame compare metrics                                           */

void compute_frame_metrics(const vimg *ref, const vimg *got, uint32_t *qhist,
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

int id_target_count(const vimg *ids)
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

long pen_pixel_count(const vimg *a, const vimg *b)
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

void agg_fill(vaggregate *a, const vframe_metrics *frames, int count,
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

double mae_of(const vframe_metrics *f) { return f->mae; }
double pct_of(const vframe_metrics *f) { return f->pct_over_tol; }
double cov_ref_of(const vframe_metrics *f) { return f->coverage_ref; }
double cov_got_of(const vframe_metrics *f) { return f->coverage_got; }
double uniq_ref_of(const vframe_metrics *f) { return (double)f->unique_ref; }
double uniq_got_of(const vframe_metrics *f) { return (double)f->unique_got; }
double entropy_of(const vframe_metrics *f) { return f->entropy; }
double variance_of(const vframe_metrics *f) { return f->variance; }
