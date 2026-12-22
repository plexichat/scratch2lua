#include "metrics.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
