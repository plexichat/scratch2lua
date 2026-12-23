#ifndef HOST_RUN_H
#define HOST_RUN_H

#include <stddef.h>
#include <stdint.h>

#include "host_keymap.h"
#include "host_project.h"
#include "tw/tw_settings.h"

typedef struct trace_source trace_source;

typedef struct run_options {    const char *out_dir;
    const char *screenshot;
    const char *log_path;
    int screenshot_frame;
    int frames;
    int start_at;
    int scale;
    int draw_pen;
    int draw_bubbles;
    int draw_ids;
    int quiet;
    int allow_missing;
    int live;
    int trace_lists;
    int loop;
    int window;
    int hidden;         /* window exists but is never shown (input tests) */
    int park;           /* shown window moved off-screen: real input, no desktop */
    int ui_overlay;
    int ui_inspector;
    int stats;
    int timing;         /* print per-frame step/render timing line */
    int no_audio;
    int renderer;       /* 0 = cpu (reference), 1 = gpu */
    const char *keys;   /* "frame:key,..." key taps for a live run */
    const char *ui_preview;      /* write the window's client image here */
    int ui_preview_frame;
    const char *input_log;  /* append received input to this file (diagnostics) */
    char watches[16][128];
    int watch_count;
    char breakpoints[16][256];
    int breakpoint_count;
    host_keymap keymap;
    tw_settings tw;
} run_options;

int parse_int(const char *text, int fallback);
void apply_key_plan(trace_source *source, const run_options *options, int index);
int write_png(const char *dir, const char *prefix, int index, const uint8_t *rgba, int width,
              int height);
int run_offscreen(trace_source *source, const host_project *project,
                  const run_options *options);
int run_window(trace_source *source, const host_project *project, const run_options *options);

void startup_begin(void);
void startup_mark(const char *what);

#endif
