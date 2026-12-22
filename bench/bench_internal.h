#ifndef BENCH_INTERNAL_H
#define BENCH_INTERNAL_H

#include "bench_engine.h"
#include "bench_profile.h"
#include "host_audio.h"
#include "host_engine.h"
#include "host_frame.h"
#include "host_image.h"
#include "host_project.h"
#include "host_render.h"
#include "host_ui.h"
#include "host_win32.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
#endif

#ifndef BENCH_BUILD_FLAGS
#define BENCH_BUILD_FLAGS "unknown"
#endif

/* ------------------------------------------------------------------------- */
/* Small utilities                                                           */
/* ------------------------------------------------------------------------- */

void *xmalloc(size_t n);
char *xstrdup(const char *s);
double now_ms(void);
void raise_priority(void);
int cmp_double(const void *a, const void *b);
double median(double *values, int n);
double peak_rss_mb(void);
void machine_info(char *out, size_t len);

/* ------------------------------------------------------------------------- */
/* Streaming line reader (mast3d trace lines are ~1 MB)                      */
/* ------------------------------------------------------------------------- */

typedef struct line_reader {
    FILE *file;
    char *buf;
    size_t cap;
    size_t len;
    int eof;
} line_reader;

int line_reader_open(line_reader *r, const char *path);
void line_reader_close(line_reader *r);
int line_reader_next(line_reader *r);

/* ------------------------------------------------------------------------- */
/* Options                                                                   */
/* ------------------------------------------------------------------------- */

typedef struct bench_opts {
    const char *project;
    const char *trace;
    int frames;
    int scale;
    int draw_pen;
    int draw_bubbles;
    int repeat;
    const char *renderer;
    int json;
    int quiet;
    int at; /* trace frame index for micro targets */
    int every; /* sampling interval for the leak curve */
    int by_target; /* attribute leak-curve threads and clones to sprites */
    int trace_lists; /* parse variables and lists out of the trace */
    int fencing; /* keep sprites on the stage */
    int work_time; /* TurboWarp's 0.75 * step interval work-time budget */
    int hz; /* sampling frequency for the stack profiler */
    int top; /* rows in each profiler table */
    int dump; /* raw stacks to print before the profiler tables */
    int no_ui; /* skip the debug overlay and inspector, as the host does by default */
    int warmup; /* leading frames to run but not time */
    int verify_present; /* check the direct-present pixels against the readback path */
} bench_opts;

void opts_defaults(bench_opts *o);
host_renderer_kind renderer_kind(const bench_opts *o);

/* ------------------------------------------------------------------------- */
/* Workloads                                                                 */
/* ------------------------------------------------------------------------- */

typedef struct replay_result {
    int frames;
    double parse_ms_total;
    double render_ms_total;
    double audio_ms_total;
    double startup_ms;
    double wall_ms;
    int error;
    char err[512];
} replay_result;

typedef struct clip_cache_entry {
    char *asset;
    host_clip *clip;
    int tried;
} clip_cache_entry;

typedef struct clip_cache {
    clip_cache_entry *entries;
    int count;
    int cap;
} clip_cache;

host_clip *clip_for(clip_cache *cache, const host_project *project, const char *asset,
                    double *decode_ms);
void clip_cache_free(clip_cache *cache);

int run_replay(const bench_opts *opts, replay_result *out);
void build_static_frame(const host_project *project, host_frame *frame);
int run_micro_raster(const bench_opts *opts, replay_result *out);
int run_micro_pen(const bench_opts *opts, replay_result *out);
int run_micro_audio(const bench_opts *opts, replay_result *out);
int run_micro_targets(const bench_opts *opts, replay_result *out);

typedef struct windowed_result {
    int frames;
    double render_ms;
    double zoom_ms;
    double ui_ms;
    double copy_ms;
    double blit_ms;
    double blit_dib_ms;
    double present_ms;      /* swapchain present, direct path only */
    int direct;             /* the frame went to the screen without a readback */
    double startup_ms;
    int error;
    char err[512];
} windowed_result;

int run_windowed(const bench_opts *opts, windowed_result *out);

/* ------------------------------------------------------------------------- */
/* Reporting                                                                 */
/* ------------------------------------------------------------------------- */

void print_header(void);
void report_replay(const char *label, const bench_opts *opts, const replay_result *r);
void report_engine(const char *label, const bench_opts *opts, const bench_engine_result *r);
double windowed_frame_ms(const windowed_result *r);
void report_windowed(const char *label, const bench_opts *opts, const windowed_result *r);

/* ------------------------------------------------------------------------- */
/* CLI                                                                       */
/* ------------------------------------------------------------------------- */

void usage(void);
int parse_int(const char *s, int fallback);
int parse_opts(int argc, char **argv, int start, bench_opts *o);
int check_renderer(const bench_opts *o);

int cmd_replay(const bench_opts *o);
int cmd_engine(const bench_opts *o);
int cmd_profile(const bench_opts *o);
int cmd_windowed(const bench_opts *o);
int cmd_leak(const bench_opts *o);
int cmd_micro(const bench_opts *o, const char *kind);
int cmd_all(const bench_opts *o, const char *root);

#endif
