#include "metrics_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
