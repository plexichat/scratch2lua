#ifndef S2L_VERIFY_METRICS_H
#define S2L_VERIFY_METRICS_H

#include <stddef.h>
#include <stdint.h>

#include "pngio.h"

/* s2l-verify core: per-frame pixel metrics, gates, motion and pen analysis,
 * trace parsing and report writers. verify_main.c drives these; selftest
 * calls the same entry points on synthetic fixtures. */

#define V_MAX_GATES 10
#define V_MAX_FAILURES 96
#define V_MAX_TARGETS 256 /* ID map R byte bounds analyzable targets at 254 */

typedef struct vfailure {
    int frame;              /* trace/frame index, -1 when not frame-bound */
    char text[240];
} vfailure;

typedef struct vgate {
    char name[40];
    int pass;
    char detail[420];
} vgate;

/* ------------------------------------------------------------------ */
/* compare mode                                                        */

typedef struct vframe_metrics {
    int frame;              /* file index */
    int have;               /* 0 when the frame pair could not be compared */
    double mae;             /* mean |diff| over pixels and RGB, 0..255 */
    double pct_over_tol;    /* share of pixels with any |diff| > tol */
    double coverage_ref;    /* share of ref pixels != ref modal colour */
    double coverage_got;    /* share of got pixels != ref modal colour */
    int unique_ref;         /* distinct RGB555 buckets, reference frame */
    int unique_got;         /* distinct RGB555 buckets, got frame */
    double entropy;         /* got luminance entropy, 32 bins, bits */
    double variance;        /* got luminance variance */
    long pen_pixels;        /* pixels differing got vs got-nopen, -1 = n/a */
    int id_targets;         /* distinct targets in the ID map, -1 = n/a */
    int trace_targets;      /* targets on the trace line, -1 = no trace */
    double cell_over;       /* worst cell over-tolerance share, -1 = no cells */
    int cell_x;             /* worst cell top-left x, -1 = no cells */
    int cell_y;             /* worst cell top-left y, -1 = no cells */
    int hidden_targets;     /* trace-visible targets that drew no pixels, -1 = n/a */
    unsigned *cell_counts;  /* per-cell over-tolerance pixels, cell_cw*cell_ch */
    int cell_cw, cell_ch;   /* cell grid size; 0 when unused */
    int cell_size;          /* cell edge length in px */
} vframe_metrics;

typedef struct vaggregate {
    double mean;
    double worst;           /* direction fixed per metric, see metrics.c */
    int worst_frame;
} vaggregate;

typedef struct vaggregate_set {
    vaggregate mae;             /* worst = max */
    vaggregate pct_over_tol;    /* worst = max */
    vaggregate coverage_ref;    /* worst = min */
    vaggregate coverage_got;    /* worst = min */
    vaggregate unique_ref;      /* worst = min */
    vaggregate unique_got;      /* worst = min */
    vaggregate entropy;         /* worst = min */
    vaggregate variance;        /* worst = min */
} vaggregate_set;

typedef struct vcompare_opts {
    const char *ref;
    const char *got;
    const char *got_nopen;  /* optional */
    const char *ids;        /* optional */
    const char *trace;      /* optional */
    int frames;             /* 0 = all frames present */
    int start_at;           /* default 0 */
    int tol;                /* default 32 */
    double mae_max;         /* default 12 */
    double tol_share_max;   /* default 0.10 */
    int cell;               /* per-region cell size in px, default 20 */
    double cell_share_max;  /* worst cell over-tolerance share limit, default 0.75 */
    int target_min_px;      /* min ID-map px a trace-visible target must draw */
    int expect_blank;
    int collect_only;
    const char *missing_file; /* host-written missing-assets.txt, optional */
} vcompare_opts;

typedef struct vcompare_result {
    vframe_metrics *frames;
    int frame_count;
    vaggregate_set agg;
    vgate gates[V_MAX_GATES];
    int gate_count;
    vfailure failures[V_MAX_FAILURES];
    int failure_count;
    int failures_truncated;
    int pass;               /* 1 pass, 0 fail, -1 no verdict (collect-only) */
    char note[256];         /* truncation and other non-gate notices */
} vcompare_result;

int vcompare_run(const vcompare_opts *opts, vcompare_result *res, char *err, size_t errlen);
void vcompare_result_free(vcompare_result *res);

/* ------------------------------------------------------------------ */
/* trace                                                               */

#define V_PEN_NONE 0
#define V_PEN_LINE 1
#define V_PEN_DOT 2
#define V_PEN_STAMP 3
#define V_PEN_CLEAR 4

typedef struct vtrace_target {
    char name[64];
    int clone;
    double x, y, size;
    int visible;
} vtrace_target;

typedef struct vtrace_pen {
    int kind;               /* V_PEN_* */
    double x1, y1, x2, y2;  /* stage coordinates */
    uint32_t color;         /* 0xRRGGBB */
    double alpha;           /* 0..1 opacity; 1.0 when the trace omits it */
    double size;
    int target;             /* stamp: frame target index, -1 unknown */
} vtrace_pen;

typedef struct vtrace_frame {
    int frame;              /* value of the "frame" field, else line index */
    vtrace_target *targets;
    int target_count;
    vtrace_pen *pen;
    int pen_count;
} vtrace_frame;

typedef struct vtrace {
    vtrace_frame *frames;
    int frame_count;
} vtrace;

/* Load a trace.jsonl (docs/SPEC.md 4.1 plus host pen ops). Frames beyond
 * max_frames (when > 0) are not parsed. Returns 0 on success. */
int vtrace_load(const char *path, int max_frames, vtrace *out, char *err, size_t errlen);
void vtrace_free(vtrace *tr);

/* ------------------------------------------------------------------ */
/* motion mode                                                         */

#define V_FLAG_MOVES_INVISIBLY 1u
#define V_FLAG_TELEPORT 2u
#define V_FLAG_SIZE_UNCHANGED 4u

typedef struct vmotion_target {
    int index;              /* frame target index (ID map R = index + 1) */
    char name[64];
    int frames_seen;
    double max_raw;         /* max |centroid - mapped| over frames seen */
    double max_corrected;   /* max corrected error after the first frame */
    double trace_disp;      /* net mapped displacement, first to last seen */
    double visual_disp;     /* net centroid displacement, first to last seen */
    unsigned flags;
    char flag_text[96];
} vmotion_target;

typedef struct vmotion_row {
    int frame;
    int index;
    int pixels;
    double cx, cy;          /* centroid, pixels */
    double mx, my;          /* mapped trace position, pixels */
    double raw_err;
    double corr_err;        /* after offset correction, first frame raw */
    int bbox[4];            /* min x, min y, max x, max y */
    int trace_visible;
    double size;            /* trace size percent on that frame */
} vmotion_row;

typedef struct vmotion_opts {
    const char *trace;
    const char *ids;
    int frames;             /* 0 = all trace frames */
    int stage_w, stage_h;   /* default 480x360 */
} vmotion_opts;

typedef struct vmotion_result {
    vmotion_target targets[V_MAX_TARGETS];
    int target_count;
    vmotion_row *rows;
    int row_count;
    int frames_analysed;
    vgate gates[V_MAX_GATES];
    int gate_count;
    vfailure failures[V_MAX_FAILURES];
    int failure_count;
    int failures_truncated;
    int pass;
    char note[256];
} vmotion_result;

int vmotion_run(const vmotion_opts *opts, vmotion_result *res, char *err, size_t errlen);
void vmotion_result_free(vmotion_result *res);

/* ------------------------------------------------------------------ */
/* pen mode                                                            */

typedef struct vpen_count {
    int frame;
    long count;
} vpen_count;

typedef struct vpen_op_result {
    int frame;
    int op_index;
    int kind;               /* V_PEN_* */
    int pass;               /* 1 pass, 0 fail, -1 not checked */
    double mx, my;          /* mapped op midpoint, pixels */
    int found_x, found_y;   /* matching pen pixel, -1 when none */
    char reason[200];
} vpen_op_result;

typedef struct vpen_opts {
    const char *trace;
    const char *got;        /* frames rendered with the pen layer */
    const char *got_nopen;  /* same frames, pen layer off */
    int frames;             /* 0 = all trace frames */
    int stage_w, stage_h;
    int tol;                /* default 48 */
} vpen_opts;

typedef struct vpen_result {
    vpen_count *counts;
    int count_count;
    vpen_op_result *ops;
    int op_count;
    int checked[5];         /* indexed by V_PEN_* (1..4); slot 0 unused */
    int passed[5];
    vgate gates[V_MAX_GATES];
    int gate_count;
    vfailure failures[V_MAX_FAILURES];
    int failure_count;
    int failures_truncated;
    int pass;
    char note[256];
} vpen_result;

int vpen_run(const vpen_opts *opts, vpen_result *res, char *err, size_t errlen);
void vpen_result_free(vpen_result *res);

/* ------------------------------------------------------------------ */
/* reports                                                             */

/* Write JSON / Markdown reports for a filled result. All return 0 on
 * success, -1 when the file cannot be written. */
int vwrite_compare_json(const char *path, const vcompare_opts *o, const vcompare_result *r);
int vwrite_compare_md(const char *path, const vcompare_opts *o, const vcompare_result *r);
int vwrite_motion_json(const char *path, const vmotion_opts *o, const vmotion_result *r);
int vwrite_motion_md(const char *path, const vmotion_opts *o, const vmotion_result *r);
int vwrite_pen_json(const char *path, const vpen_opts *o, const vpen_result *r);
int vwrite_pen_md(const char *path, const vpen_opts *o, const vpen_result *r);

#endif
