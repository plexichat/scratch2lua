#ifndef HOST_RUN_H
#define HOST_RUN_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "host_audio.h"
#include "host_chrome.h"
#include "host_frame.h"
#include "host_keymap.h"
#include "host_project.h"
#include "host_render.h"
#include "host_win32.h"
#include "tw/tw_debug.h"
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
    const char *answer;   /* auto-answer the first pending ask with this text */
    const char *answers;  /* "frame:text,..." answers for a live run */
    int paused;           /* start paused */
    int pause_at;         /* pause when frame.frame >= pause_at; -1 off */
    const char *ask_text; /* pre-fill the ask box */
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
void apply_answer_plan(trace_source *source, const run_options *options, int index);
void apply_auto_answer(trace_source *source, const run_options *options, const host_frame *frame,
                       int *answered);
int host_rect_contains(double px, double py, double x, double y, double w, double h);
int host_pause_shortcut(const host_window_events *events);
double host_stage_from_client(int client_px, int view_origin, double scale);
void host_compute_layout(int client_w, int client_h, int stage_w, int stage_h, int panel_w,
                         double *scale, int *view_x, int *view_y);

/* Text typed into the ask box while a question is pending. */
typedef struct host_ask_input {
    char text[201];
    int len;
    int was_asking;
} host_ask_input;

void host_ask_input_init(host_ask_input *ask, const char *prefill);
void host_ask_input_reset(host_ask_input *ask, const char *prefill);
void host_ask_input_clear(host_ask_input *ask);
int host_ask_input_asking(const host_frame *frame);
void host_ask_input_sync(host_ask_input *ask, int asking);
int host_ask_input_type(host_ask_input *ask, const host_window_events *events);

/* Window diagnostics: answer, question and pause transitions in the log. */
typedef struct host_window_log {
    char last_answer[256];
    char last_question[256];
    int last_paused;
    int logged_controls;
    int logged_stage;
} host_window_log;

void host_window_log_init(host_window_log *log);
void host_window_log_frame(host_window_log *log, FILE *file, const host_frame *frame, int paused,
                           double elapsed, const host_chrome_rect *pause_rect,
                           const host_chrome_rect *stage_rect);
void host_window_set_paused(tw_debug *debug, host_audio *audio, int paused);
void host_dispatch_sounds(host_audio *audio, const host_frame *frame, const host_project *project,
                          FILE *log_file, double started, int *errors);
int write_png(const char *dir, const char *prefix, int index, const uint8_t *rgba, int width,
              int height);
int run_offscreen(trace_source *source, const host_project *project,
                  const run_options *options);
int run_window(trace_source *source, const host_project *project, const run_options *options);

void startup_begin(void);
void startup_mark(const char *what);

#endif
