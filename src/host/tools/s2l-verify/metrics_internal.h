#ifndef S2L_VERIFY_METRICS_INTERNAL_H
#define S2L_VERIFY_METRICS_INTERNAL_H

#include "metrics.h"

/* quantised colour histogram for the coverage metric: 5 bits per channel
 * (32768 buckets) so +-1 rounding on a gradient stays inside one bucket */
#define QHIST_BUCKETS (1u << 15)

void set_err(char *err, size_t errlen, const char *fmt, ...);
void frame_png_path(char *buf, size_t buflen, const char *dir, int index);
void ids_png_path(char *buf, size_t buflen, const char *dir, int index);
void stage_to_pixel(double x, double y, int stage_w, int stage_h,
                    int img_w, int img_h, double *px, double *py);
void append_failure(vfailure *failures, int *count, int *truncated,
                    int frame, const char *fmt, ...);

void compute_frame_metrics(const vimg *ref, const vimg *got, uint32_t *qhist,
                           unsigned char *bits_ref, unsigned char *bits_got,
                           int tol, int cell, vframe_metrics *m);
int id_target_count(const vimg *ids);
long pen_pixel_count(const vimg *a, const vimg *b);

void agg_fill(vaggregate *a, const vframe_metrics *frames, int count,
              double get(const vframe_metrics *), int worst_is_max);
double mae_of(const vframe_metrics *f);
double pct_of(const vframe_metrics *f);
double cov_ref_of(const vframe_metrics *f);
double cov_got_of(const vframe_metrics *f);
double uniq_ref_of(const vframe_metrics *f);
double uniq_got_of(const vframe_metrics *f);
double entropy_of(const vframe_metrics *f);
double variance_of(const vframe_metrics *f);

int trace_find_frame(const vtrace *tr, int frameno);

#endif
