/* s2l-verify — C pixel-comparison and gate tool for the scratch2lua host.
 *
 * Subcommands: compare, motion, pen, selftest. See README.md in this
 * directory for the CLI contract, metric definitions and report shapes.
 *
 * Exit codes: 0 all gates pass, 1 a gate failed, 2 usage/IO error.
 */

#include "metrics.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <direct.h>
#include <process.h>
#define V_MKDIR(p) _mkdir(p)
#define V_GETPID (int)_getpid()
#else
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#define V_MKDIR(p) mkdir(p, 0777)
#define V_GETPID (int)getpid()
#endif

/* fixtures.c */
int vfix_write_solid(const char *dir, int index, int w, int h, int r, int g, int b);
int vfix_write_pattern(const char *dir, int index, int w, int h, int shift);
int vfix_write_noise(const char *dir, int index, int w, int h, unsigned seed);
int vfix_write_ids_square(const char *dir, int index, int w, int h,
                          int cx, int cy, int half, int target_index);
void vfix_draw_thick_line(vimg *img, double x1, double y1, double x2, double y2,
                          double size, int r, int g, int b);

/* ------------------------------------------------------------------ */
/* CLI plumbing                                                        */

static void usage(FILE *f)
{
    fprintf(f,
            "usage:\n"
            "  s2l-verify compare --ref REFDIR --got GOTDIR [--frames N] [--start-at F]\n"
            "                     [--got-nopen DIR] [--ids DIR] [--trace FILE.jsonl]\n"
            "                     [--tol 32] [--mae-max 12] [--tol-share-max 0.10]\n"
            "                     [--cell 20] [--cell-share-max 0.75] [--target-min-px 24]\n"
            "                     [--missing FILE] [--expect-blank] [--json OUT.json]\n"
            "                     [--markdown OUT.md]\n"
            "                     [--collect-only]\n"
            "  s2l-verify motion --trace FILE.jsonl --ids DIR [--frames N]\n"
            "                    [--stage 480x360] [--json OUT.json] [--markdown OUT.md]\n"
            "  s2l-verify pen --trace FILE.jsonl --got DIR --got-nopen DIR [--frames N]\n"
            "                 [--stage 480x360] [--tol 48] [--json OUT.json]\n"
            "                 [--markdown OUT.md]\n"
            "  s2l-verify selftest\n"
            "\n"
            "Frames are frame_%%04u.png in every frame directory; ID maps are\n"
            "ids_%%04u.png (R = frame target index + 1, 0 = no target, G = 255 for\n"
            "clones). Exit codes: 0 all gates pass, 1 a gate failed, 2 usage/IO error.\n");
}

static int parse_int(const char *s, int *out)
{
    if (s == NULL || *s == '\0') {
        return -1;
    }
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (end == s || *end != '\0') {
        return -1;
    }
    *out = (int)v;
    return 0;
}

static int parse_double(const char *s, double *out)
{
    if (s == NULL || *s == '\0') {
        return -1;
    }
    char *end = NULL;
    double v = strtod(s, &end);
    if (end == s || *end != '\0') {
        return -1;
    }
    *out = v;
    return 0;
}

static int parse_stage(const char *s, int *w, int *h)
{
    if (s == NULL) {
        return -1;
    }
    int tw = 0, th = 0;
    if (sscanf(s, "%dx%d", &tw, &th) != 2 || tw <= 0 || th <= 0) {
        return -1;
    }
    *w = tw;
    *h = th;
    return 0;
}

static void print_gates_and_failures(const vgate *gates, int gate_count,
                                     const vfailure *failures, int failure_count,
                                     int truncated)
{
    for (int i = 0; i < gate_count; i++) {
        printf("%s %s: %s\n", gates[i].pass ? "PASS" : "FAIL", gates[i].name,
               gates[i].detail);
    }
    int shown = failure_count < 5 ? failure_count : 5;
    for (int i = 0; i < shown; i++) {
        if (failures[i].frame >= 0) {
            printf("  frame %d: %s\n", failures[i].frame, failures[i].text);
        } else {
            printf("  %s\n", failures[i].text);
        }
    }
    if (failure_count > shown) {
        printf("  ... %d more failure(s)\n", failure_count - shown);
    }
    if (truncated) {
        printf("  ... more failures suppressed\n");
    }
}

/* ------------------------------------------------------------------ */
/* compare                                                             */

static int cmd_compare(int argc, char **argv)
{
    vcompare_opts o;
    memset(&o, 0, sizeof(o));
    o.tol = 32;
    o.mae_max = 12.0;
    o.tol_share_max = 0.10;
    o.cell = 20;
    o.cell_share_max = 0.75;
    o.target_min_px = 24;
    const char *json = NULL, *md = NULL;

    for (int i = 0; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--ref") == 0 || strcmp(a, "--got") == 0 ||
            strcmp(a, "--got-nopen") == 0 || strcmp(a, "--ids") == 0 ||
            strcmp(a, "--trace") == 0 || strcmp(a, "--json") == 0 ||
            strcmp(a, "--markdown") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            const char *val = argv[++i];
            if (strcmp(a, "--ref") == 0) o.ref = val;
            else if (strcmp(a, "--got") == 0) o.got = val;
            else if (strcmp(a, "--got-nopen") == 0) o.got_nopen = val;
            else if (strcmp(a, "--ids") == 0) o.ids = val;
            else if (strcmp(a, "--trace") == 0) o.trace = val;
            else if (strcmp(a, "--json") == 0) json = val;
            else md = val;
        } else if (strcmp(a, "--frames") == 0 || strcmp(a, "--start-at") == 0 ||
                   strcmp(a, "--tol") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            int v = 0;
            if (parse_int(argv[++i], &v) != 0 || v < 0) {
                fprintf(stderr, "s2l-verify: bad value for %s\n", a);
                return 2;
            }
            if (strcmp(a, "--frames") == 0) o.frames = v;
            else if (strcmp(a, "--start-at") == 0) o.start_at = v;
            else o.tol = v;
        } else if (strcmp(a, "--mae-max") == 0 || strcmp(a, "--tol-share-max") == 0 ||
                   strcmp(a, "--cell-share-max") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            double v = 0.0;
            if (parse_double(argv[++i], &v) != 0 || v < 0.0) {
                fprintf(stderr, "s2l-verify: bad value for %s\n", a);
                return 2;
            }
            if (strcmp(a, "--mae-max") == 0) o.mae_max = v;
            else if (strcmp(a, "--tol-share-max") == 0) o.tol_share_max = v;
            else o.cell_share_max = v;
        } else if (strcmp(a, "--cell") == 0 || strcmp(a, "--target-min-px") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            int v = 0;
            if (parse_int(argv[++i], &v) != 0 || v < 0) {
                fprintf(stderr, "s2l-verify: bad value for %s\n", a);
                return 2;
            }
            if (strcmp(a, "--cell") == 0) o.cell = v;
            else o.target_min_px = v;
        } else if (strcmp(a, "--missing") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            o.missing_file = argv[++i];
        } else if (strcmp(a, "--expect-blank") == 0) {
            o.expect_blank = 1;
        } else if (strcmp(a, "--collect-only") == 0) {
            o.collect_only = 1;
        } else {
            fprintf(stderr, "s2l-verify: unknown option '%s'\n", a);
            usage(stderr);
            return 2;
        }
    }

    if (o.ref == NULL || o.got == NULL) {
        fprintf(stderr, "s2l-verify compare needs --ref and --got\n");
        return 2;
    }

    char err[512];
    vcompare_result res;
    if (vcompare_run(&o, &res, err, sizeof(err)) != 0) {
        fprintf(stderr, "s2l-verify: %s\n", err);
        return 2;
    }
    int rc = 0;
    if (json != NULL && vwrite_compare_json(json, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", json);
        rc = 2;
    }
    if (rc == 0 && md != NULL && vwrite_compare_md(md, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", md);
        rc = 2;
    }
    if (rc == 0) {
        printf("compare: %d frame(s) from %d (tol %d)\n", res.frame_count, o.start_at, o.tol);
        printf("mae mean %.4f worst %.4f (frame %d); pct_over_tol mean %.5f worst %.5f (frame %d)\n",
               res.agg.mae.mean, res.agg.mae.worst, res.agg.mae.worst_frame,
               res.agg.pct_over_tol.mean, res.agg.pct_over_tol.worst,
               res.agg.pct_over_tol.worst_frame);
        if (res.note[0] != '\0') {
            printf("note:%s\n", res.note);
        }
        print_gates_and_failures(res.gates, res.gate_count, res.failures,
                                 res.failure_count, res.failures_truncated);
        rc = res.pass > 0 ? 0 : res.pass == 0 ? 1 : 0; /* -1 = collect-only */
    }
    vcompare_result_free(&res);
    return rc;
}

/* ------------------------------------------------------------------ */
/* motion                                                              */

static int cmd_motion(int argc, char **argv)
{
    vmotion_opts o;
    memset(&o, 0, sizeof(o));
    o.stage_w = 480;
    o.stage_h = 360;
    const char *json = NULL, *md = NULL;

    for (int i = 0; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--trace") == 0 || strcmp(a, "--ids") == 0 ||
            strcmp(a, "--json") == 0 || strcmp(a, "--markdown") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            const char *val = argv[++i];
            if (strcmp(a, "--trace") == 0) o.trace = val;
            else if (strcmp(a, "--ids") == 0) o.ids = val;
            else if (strcmp(a, "--json") == 0) json = val;
            else md = val;
        } else if (strcmp(a, "--frames") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: --frames needs a value\n");
                return 2;
            }
            int v = 0;
            if (parse_int(argv[++i], &v) != 0 || v < 0) {
                fprintf(stderr, "s2l-verify: bad value for --frames\n");
                return 2;
            }
            o.frames = v;
        } else if (strcmp(a, "--stage") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: --stage needs a value\n");
                return 2;
            }
            if (parse_stage(argv[++i], &o.stage_w, &o.stage_h) != 0) {
                fprintf(stderr, "s2l-verify: bad value for --stage\n");
                return 2;
            }
        } else {
            fprintf(stderr, "s2l-verify: unknown option '%s'\n", a);
            usage(stderr);
            return 2;
        }
    }

    if (o.trace == NULL || o.ids == NULL) {
        fprintf(stderr, "s2l-verify motion needs --trace and --ids\n");
        return 2;
    }

    char err[512];
    vmotion_result res;
    if (vmotion_run(&o, &res, err, sizeof(err)) != 0) {
        fprintf(stderr, "s2l-verify: %s\n", err);
        return 2;
    }
    int rc = 0;
    if (json != NULL && vwrite_motion_json(json, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", json);
        rc = 2;
    }
    if (rc == 0 && md != NULL && vwrite_motion_md(md, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", md);
        rc = 2;
    }
    if (rc == 0) {
        printf("motion: stage %dx%d\n", o.stage_w, o.stage_h);
        for (int v = 1; v < res.target_count; v++) {
            const vmotion_target *t = &res.targets[v];
            if (t->frames_seen == 0) {
                continue;
            }
            printf("target %d (%s): %d frame(s), max raw %.2f px, max corrected %.2f px, trace %.2f px vs visual %.2f px%s%s\n",
                   t->index, t->name, t->frames_seen, t->max_raw, t->max_corrected,
                   t->trace_disp, t->visual_disp,
                   t->flag_text[0] != '\0' ? " flags: " : "",
                   t->flag_text[0] != '\0' ? t->flag_text : "");
        }
        print_gates_and_failures(res.gates, res.gate_count, res.failures,
                                 res.failure_count, res.failures_truncated);
        rc = res.pass ? 0 : 1;
    }
    vmotion_result_free(&res);
    return rc;
}

/* ------------------------------------------------------------------ */
/* pen                                                                 */

static int cmd_pen(int argc, char **argv)
{
    vpen_opts o;
    memset(&o, 0, sizeof(o));
    o.stage_w = 480;
    o.stage_h = 360;
    o.tol = 48;
    const char *json = NULL, *md = NULL;

    for (int i = 0; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--trace") == 0 || strcmp(a, "--got") == 0 ||
            strcmp(a, "--got-nopen") == 0 || strcmp(a, "--json") == 0 ||
            strcmp(a, "--markdown") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            const char *val = argv[++i];
            if (strcmp(a, "--trace") == 0) o.trace = val;
            else if (strcmp(a, "--got") == 0) o.got = val;
            else if (strcmp(a, "--got-nopen") == 0) o.got_nopen = val;
            else if (strcmp(a, "--json") == 0) json = val;
            else md = val;
        } else if (strcmp(a, "--frames") == 0 || strcmp(a, "--tol") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: %s needs a value\n", a);
                return 2;
            }
            int v = 0;
            if (parse_int(argv[++i], &v) != 0 || v < 0) {
                fprintf(stderr, "s2l-verify: bad value for %s\n", a);
                return 2;
            }
            if (strcmp(a, "--frames") == 0) o.frames = v;
            else o.tol = v;
        } else if (strcmp(a, "--stage") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "s2l-verify: --stage needs a value\n");
                return 2;
            }
            if (parse_stage(argv[++i], &o.stage_w, &o.stage_h) != 0) {
                fprintf(stderr, "s2l-verify: bad value for --stage\n");
                return 2;
            }
        } else {
            fprintf(stderr, "s2l-verify: unknown option '%s'\n", a);
            usage(stderr);
            return 2;
        }
    }

    if (o.trace == NULL || o.got == NULL || o.got_nopen == NULL) {
        fprintf(stderr, "s2l-verify pen needs --trace, --got and --got-nopen\n");
        return 2;
    }

    char err[512];
    vpen_result res;
    if (vpen_run(&o, &res, err, sizeof(err)) != 0) {
        fprintf(stderr, "s2l-verify: %s\n", err);
        return 2;
    }
    int rc = 0;
    if (json != NULL && vwrite_pen_json(json, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", json);
        rc = 2;
    }
    if (rc == 0 && md != NULL && vwrite_pen_md(md, &o, &res) != 0) {
        fprintf(stderr, "s2l-verify: cannot write '%s'\n", md);
        rc = 2;
    }
    if (rc == 0) {
        printf("pen: %d frame(s), tol %d, stage %dx%d\n", res.count_count, o.tol,
               o.stage_w, o.stage_h);
        print_gates_and_failures(res.gates, res.gate_count, res.failures,
                                 res.failure_count, res.failures_truncated);
        rc = res.pass ? 0 : 1;
    }
    vpen_result_free(&res);
    return rc;
}

/* ------------------------------------------------------------------ */
/* selftest                                                            */

typedef struct vselfcase {
    char name[48];
    int ok;
    char detail[240];
} vselfcase;

static void case_check(vselfcase *c, int cond, const char *fmt, ...)
{
    if (cond || c->ok == 0) {
        return; /* keep the first failure only */
    }
    c->ok = 0;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(c->detail, sizeof(c->detail), fmt, ap);
    va_end(ap);
}

static int make_dir(const char *path)
{
    if (V_MKDIR(path) == 0 || errno == EEXIST) {
        return 0;
    }
    return -1;
}

static void compare_defaults(vcompare_opts *o)
{
    memset(o, 0, sizeof(*o));
    o->tol = 32;
    o->mae_max = 12.0;
    o->tol_share_max = 0.10;
    o->cell = 20;
    o->cell_share_max = 0.75;
    o->target_min_px = 24;
}

static int selftest(void)
{
    vselfcase cases[6];
    memset(cases, 0, sizeof(cases));
    for (int i = 0; i < 6; i++) {
        cases[i].ok = 1;
    }

    const char *tmp = getenv("TEMP");
    if (tmp == NULL || tmp[0] == '\0') tmp = getenv("TMP");
    if (tmp == NULL || tmp[0] == '\0') tmp = getenv("TMPDIR");
    if (tmp == NULL || tmp[0] == '\0') tmp = ".";
    char base[512];
    snprintf(base, sizeof(base), "%s/s2l-verify-selftest-%d", tmp, V_GETPID);
    if (make_dir(base) != 0) {
        fprintf(stderr, "s2l-verify selftest: cannot create scratch dir '%s'\n", base);
        return 2;
    }
    printf("s2l-verify selftest: scratch dir %s\n", base);

    char err[512];
    char dr[600], dg[600], dn[600], di[600], dt[600];

    /* ---- case 1: identical images ---- */
    snprintf(cases[0].name, sizeof(cases[0].name), "1 identical-images");
    snprintf(dr, sizeof(dr), "%s/c1-ref", base);
    snprintf(dg, sizeof(dg), "%s/c1-got", base);
    if (make_dir(dr) != 0 || make_dir(dg) != 0) {
        case_check(&cases[0], 0, "cannot create case dirs");
    } else {
        int wrote = 0;
        for (int f = 0; f < 2 && wrote == 0; f++) {
            wrote = vfix_write_pattern(dr, f, 96, 72, 0) != 0 ||
                    vfix_write_pattern(dg, f, 96, 72, 0) != 0;
        }
        vcompare_opts o;
        compare_defaults(&o);
        o.ref = dr;
        o.got = dg;
        vcompare_result r;
        int rc = wrote == 0 && vcompare_run(&o, &r, err, sizeof(err)) == 0;
        case_check(&cases[0], rc, "run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[0], r.pass == 1, "gates failed (pass=%d)", r.pass);
            case_check(&cases[0], r.frame_count == 2, "expected 2 frames, got %d", r.frame_count);
            if (r.frame_count > 0) {
                case_check(&cases[0], r.frames[0].mae == 0.0, "mae %.4f != 0", r.frames[0].mae);
                case_check(&cases[0], r.frames[0].pct_over_tol == 0.0, "pct_over_tol %.5f != 0",
                           r.frames[0].pct_over_tol);
            }
            snprintf(cases[0].detail, sizeof(cases[0].detail), "mae 0, pct_over_tol 0");
        }
        vcompare_result_free(&r);
    }

    /* ---- case 2: image shifted 4 px ---- */
    snprintf(cases[1].name, sizeof(cases[1].name), "2 shifted-4px");
    snprintf(dr, sizeof(dr), "%s/c2-ref", base);
    snprintf(dg, sizeof(dg), "%s/c2-got", base);
    if (make_dir(dr) != 0 || make_dir(dg) != 0) {
        case_check(&cases[1], 0, "cannot create case dirs");
    } else {
        int wrote = 0;
        for (int f = 0; f < 2 && wrote == 0; f++) {
            wrote = vfix_write_pattern(dr, f, 96, 72, 0) != 0 ||
                    vfix_write_pattern(dg, f, 96, 72, 4) != 0;
        }
        vcompare_opts o;
        compare_defaults(&o);
        o.ref = dr;
        o.got = dg;
        vcompare_result r;
        int rc = wrote == 0 && vcompare_run(&o, &r, err, sizeof(err)) == 0;
        case_check(&cases[1], rc, "run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[1], r.frame_count > 0, "no frames");
            if (r.frame_count > 0) {
                case_check(&cases[1], r.frames[0].mae > 0.0, "mae %.4f not > 0", r.frames[0].mae);
                case_check(&cases[1], r.frames[0].mae < o.mae_max, "mae %.4f >= limit %.2f",
                           r.frames[0].mae, o.mae_max);
                case_check(&cases[1], r.frames[0].pct_over_tol >= 0.0, "pct_over_tol missing");
            }
            case_check(&cases[1], r.pass == 1, "agreement gates failed (pass=%d)", r.pass);
            if (r.frame_count > 0 && cases[1].ok) {
                snprintf(cases[1].detail, sizeof(cases[1].detail),
                         "mae %.2f, pct_over_tol %.4f", r.frames[0].mae, r.frames[0].pct_over_tol);
            }
        }
        vcompare_result_free(&r);
    }

    /* ---- case 3: blank sanity ---- */
    snprintf(cases[2].name, sizeof(cases[2].name), "3 blank-sanity");
    snprintf(dr, sizeof(dr), "%s/c3-ref", base);
    snprintf(dg, sizeof(dg), "%s/c3-got", base);
    snprintf(dn, sizeof(dn), "%s/c3-got-noise", base);
    if (make_dir(dr) != 0 || make_dir(dg) != 0 || make_dir(dn) != 0) {
        case_check(&cases[2], 0, "cannot create case dirs");
    } else {
        int wrote = 0;
        for (int f = 0; f < 2 && wrote == 0; f++) {
            wrote = vfix_write_solid(dr, f, 48, 36, 255, 255, 255) != 0 ||
                    vfix_write_solid(dg, f, 48, 36, 255, 255, 255) != 0 ||
                    vfix_write_noise(dn, f, 48, 36, 7u + (unsigned)f) != 0;
        }
        vcompare_opts o;
        compare_defaults(&o);
        o.ref = dr;
        o.expect_blank = 1;
        o.got = dg;
        vcompare_result r;
        int rc = wrote == 0 && vcompare_run(&o, &r, err, sizeof(err)) == 0;
        case_check(&cases[2], rc, "blank run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[2], r.pass == 1, "blank vs blank should pass (pass=%d)", r.pass);
            if (cases[2].ok) {
                snprintf(cases[2].detail, sizeof(cases[2].detail), "blank-vs-blank passes");
            }
        }
        vcompare_result_free(&r);

        o.got = dn;
        vcompare_result r2;
        rc = vcompare_run(&o, &r2, err, sizeof(err)) == 0;
        case_check(&cases[2], rc, "noise run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[2], r2.pass == 0, "noisy vs blank should fail (pass=%d)", r2.pass);
            if (cases[2].ok) {
                snprintf(cases[2].detail, sizeof(cases[2].detail),
                         "blank passes, noisy fails as expected");
            }
        }
        vcompare_result_free(&r2);
    }

    /* ---- case 4: blank got vs detailed ref ---- */
    snprintf(cases[3].name, sizeof(cases[3].name), "4 blank-got-fails");
    snprintf(dr, sizeof(dr), "%s/c4-ref", base);
    snprintf(dg, sizeof(dg), "%s/c4-got", base);
    if (make_dir(dr) != 0 || make_dir(dg) != 0) {
        case_check(&cases[3], 0, "cannot create case dirs");
    } else {
        int wrote = 0;
        for (int f = 0; f < 2 && wrote == 0; f++) {
            wrote = vfix_write_pattern(dr, f, 96, 72, 0) != 0 ||
                    vfix_write_solid(dg, f, 96, 72, 0, 0, 0) != 0;
        }
        vcompare_opts o;
        compare_defaults(&o);
        o.ref = dr;
        o.got = dg;
        vcompare_result r;
        int rc = wrote == 0 && vcompare_run(&o, &r, err, sizeof(err)) == 0;
        case_check(&cases[3], rc, "run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[3], r.pass == 0, "blank got should fail (pass=%d)", r.pass);
            int found = 0;
            for (int i = 0; i < r.gate_count; i++) {
                if (strcmp(r.gates[i].name, "not-blank") == 0 && !r.gates[i].pass) {
                    found = 1;
                }
            }
            case_check(&cases[3], found, "not-blank gate did not fail");
            if (cases[3].ok) {
                snprintf(cases[3].detail, sizeof(cases[3].detail),
                         "not-blank gate failed as expected");
            }
        }
        vcompare_result_free(&r);
    }

    /* ---- case 5: motion ---- */
    snprintf(cases[4].name, sizeof(cases[4].name), "5 motion-tracking");
    snprintf(di, sizeof(di), "%s/c5-ids-ok", base);
    snprintf(dt, sizeof(dt), "%s/c5-trace-ok.jsonl", base);
    if (make_dir(di) != 0) {
        case_check(&cases[4], 0, "cannot create case dirs");
    } else {
        int wrote = 0;
        for (int f = 0; f < 5 && wrote == 0; f++) {
            wrote = vfix_write_ids_square(di, f, 480, 360, 280 + 3 * f, 180, 20, 1) != 0;
        }
        FILE *fp = fopen(dt, "wb");
        int trace_ok = fp != NULL;
        if (trace_ok) {
            for (int f = 0; f < 5; f++) {
                fprintf(fp,
                        "{\"frame\":%d,\"targets\":[{\"name\":\"Stage\",\"clone\":false,\"x\":0,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1},{\"name\":\"Square\",\"clone\":false,\"x\":%d,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1}]}\n",
                        f, 40 + 3 * f);
            }
            fclose(fp);
        }
        vmotion_opts mo;
        memset(&mo, 0, sizeof(mo));
        mo.trace = dt;
        mo.ids = di;
        mo.stage_w = 480;
        mo.stage_h = 360;
        vmotion_result mr;
        int rc = wrote == 0 && trace_ok && vmotion_run(&mo, &mr, err, sizeof(err)) == 0;
        case_check(&cases[4], rc, "run failed: %s", rc ? "" : err);
        if (rc) {
            case_check(&cases[4], mr.pass == 1, "tracking should pass (pass=%d, %d failures)",
                       mr.pass, mr.failure_count);
            int found = 0;
            for (int v = 1; v < mr.target_count; v++) {
                if (mr.targets[v].frames_seen == 5 && mr.targets[v].flags == 0 &&
                    mr.targets[v].max_raw < 1.5) {
                    found = 1;
                }
            }
            case_check(&cases[4], found, "no clean moving target found");
            if (cases[4].ok) {
                snprintf(cases[4].detail, sizeof(cases[4].detail),
                         "square tracked, 0 flags");
            }
        }
        vmotion_result_free(&mr);

        /* trace says it moves, identical ID frames -> MOVES_INVISIBLY */
        snprintf(di, sizeof(di), "%s/c5-ids-still", base);
        snprintf(dt, sizeof(dt), "%s/c5-trace-still.jsonl", base);
        if (make_dir(di) != 0) {
            case_check(&cases[4], 0, "cannot create still-ids dir");
        } else {
            wrote = 0;
            for (int f = 0; f < 5 && wrote == 0; f++) {
                wrote = vfix_write_ids_square(di, f, 480, 360, 280, 180, 20, 1) != 0;
            }
            fp = fopen(dt, "wb");
            trace_ok = fp != NULL;
            if (trace_ok) {
                for (int f = 0; f < 5; f++) {
                    fprintf(fp,
                            "{\"frame\":%d,\"targets\":[{\"name\":\"Stage\",\"clone\":false,\"x\":0,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1},{\"name\":\"Square\",\"clone\":false,\"x\":%d,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1}]}\n",
                            f, 40 + 3 * f);
                }
                fclose(fp);
            }
            mo.trace = dt;
            mo.ids = di;
            vmotion_result mr2;
            rc = wrote == 0 && trace_ok && vmotion_run(&mo, &mr2, err, sizeof(err)) == 0;
            case_check(&cases[4], rc, "still run failed: %s", rc ? "" : err);
            if (rc) {
                case_check(&cases[4], mr2.pass == 0, "invisible motion should fail (pass=%d)",
                           mr2.pass);
                int flagged = 0;
                for (int v = 1; v < mr2.target_count; v++) {
                    if (mr2.targets[v].flags & V_FLAG_MOVES_INVISIBLY) {
                        flagged = 1;
                    }
                }
                case_check(&cases[4], flagged, "MOVES_INVISIBLY not flagged");
                if (cases[4].ok) {
                    snprintf(cases[4].detail, sizeof(cases[4].detail),
                             "tracked ok; MOVES_INVISIBLY detected as expected");
                }
            }
            vmotion_result_free(&mr2);
        }
    }

    /* ---- case 6: pen ---- */
    snprintf(cases[5].name, sizeof(cases[5].name), "6 pen-ops");
    snprintf(dt, sizeof(dt), "%s/c6-trace.jsonl", base);
    int trace_ok = 0;
    {
        FILE *fp = fopen(dt, "wb");
        trace_ok = fp != NULL;
        if (trace_ok) {
            fprintf(fp,
                    "{\"frame\":0,\"targets\":[{\"name\":\"Stage\",\"clone\":false,\"x\":0,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1}],\"pen\":[{\"op\":\"line\",\"x1\":-100,\"y1\":-50,\"x2\":100,\"y2\":50,\"color\":16711680,\"size\":4}]}\n");
            fprintf(fp,
                    "{\"frame\":1,\"targets\":[{\"name\":\"Stage\",\"clone\":false,\"x\":0,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1}],\"pen\":[]}\n");
            fprintf(fp,
                    "{\"frame\":2,\"targets\":[{\"name\":\"Stage\",\"clone\":false,\"x\":0,\"y\":0,\"direction\":90,\"size\":100,\"visible\":true,\"costume\":1}],\"pen\":[{\"op\":\"clear\"}]}\n");
            fclose(fp);
        }
    }
    const char *pen_case_dirs[3] = {"c6-pass", "c6-missing", "c6-notcleared"};
    int pen_expect_pass[3] = {1, 0, 0};
    for (int pc = 0; pc < 3; pc++) {
        snprintf(dg, sizeof(dg), "%s/%s-got", base, pen_case_dirs[pc]);
        snprintf(dn, sizeof(dn), "%s/%s-nopen", base, pen_case_dirs[pc]);
        if (!trace_ok || make_dir(dg) != 0 || make_dir(dn) != 0) {
            case_check(&cases[5], 0, "cannot create pen case dirs");
            break;
        }
        int wrote = 0;
        for (int f = 0; f < 3 && wrote == 0; f++) {
            /* no-pen frames: always plain white */
            wrote = vfix_write_solid(dn, f, 480, 360, 255, 255, 255) != 0;
            /* with-pen frames: case 0 (pass) draws the stroke on frames 0
             * and 1 and clears it on frame 2; case 1 never draws it;
             * case 2 keeps it on frame 2 despite the clear op */
            vimg img;
            if (!wrote && vimg_alloc_solid(&img, 480, 360, 255, 255, 255) != 0) {
                wrote = 1;
            }
            if (!wrote) {
                int stroke = pc == 0 ? (f <= 1) : (pc == 1 ? 0 : 1);
                if (stroke) {
                    vfix_draw_thick_line(&img, 140, 180, 340, 180, 5, 255, 0, 0);
                }
                char path[1024];
                snprintf(path, sizeof(path), "%s/frame_%04u.png", dg, (unsigned)f);
                if (vimg_save(path, &img) != 0) {
                    wrote = 1;
                }
                vimg_free(&img);
            }
        }
        vpen_opts po;
        memset(&po, 0, sizeof(po));
        po.trace = dt;
        po.got = dg;
        po.got_nopen = dn;
        po.stage_w = 480;
        po.stage_h = 360;
        po.tol = 48;
        vpen_result pr;
        int rc = wrote == 0 && vpen_run(&po, &pr, err, sizeof(err)) == 0;
        case_check(&cases[5], rc, "pen run %d failed: %s", pc, rc ? "" : err);
        if (rc) {
            case_check(&cases[5], pr.pass == pen_expect_pass[pc],
                       "case %d: pass=%d expected %d (%d failures)", pc, pr.pass,
                       pen_expect_pass[pc], pr.failure_count);
            if (pen_expect_pass[pc] == 0 && pr.pass == 0 && cases[5].ok) {
                case_check(&cases[5], pr.failure_count > 0, "no failure recorded");
            }
            if (pc == 0) {
                case_check(&cases[5], pr.checked[V_PEN_LINE] == 1 && pr.passed[V_PEN_LINE] == 1,
                           "line 1/1 expected (got %d/%d)", pr.passed[V_PEN_LINE],
                           pr.checked[V_PEN_LINE]);
                case_check(&cases[5], pr.checked[V_PEN_CLEAR] == 1 && pr.passed[V_PEN_CLEAR] == 1,
                           "clear 1/1 expected (got %d/%d)", pr.passed[V_PEN_CLEAR],
                           pr.checked[V_PEN_CLEAR]);
                if (pr.count_count == 3) {
                    case_check(&cases[5], pr.counts[2].count == 0, "cleared frame has %ld pen pixels",
                               pr.counts[2].count);
                }
            }
            if (cases[5].ok && pc == 0) {
                snprintf(cases[5].detail, sizeof(cases[5].detail),
                         "stroke passes; missing and not-cleared detected");
            }
        }
        vpen_result_free(&pr);
    }

    int passed = 0;
    printf("\n");
    for (int i = 0; i < 6; i++) {
        printf("%-28s %s%s%s\n", cases[i].name, cases[i].ok ? "PASS" : "FAIL",
               cases[i].detail[0] != '\0' ? "  (" : "",
               cases[i].detail[0] != '\0' ? cases[i].detail : "");
        passed += cases[i].ok;
    }
    printf("selftest: %d/6 passed\n", passed);
    printf("scratch dir kept for inspection: %s\n", base);
    return passed == 6 ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        usage(stderr);
        return 2;
    }
    if (strcmp(argv[1], "selftest") == 0) {
        return selftest();
    }
    if (strcmp(argv[1], "compare") == 0) {
        return cmd_compare(argc - 2, argv + 2);
    }
    if (strcmp(argv[1], "motion") == 0) {
        return cmd_motion(argc - 2, argv + 2);
    }
    if (strcmp(argv[1], "pen") == 0) {
        return cmd_pen(argc - 2, argv + 2);
    }
    fprintf(stderr, "s2l-verify: unknown command '%s'\n", argv[1]);
    usage(stderr);
    return 2;
}
