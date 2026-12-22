#include "metrics_internal.h"

#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
