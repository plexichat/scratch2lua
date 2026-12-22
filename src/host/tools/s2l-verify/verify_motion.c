#include "metrics_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
