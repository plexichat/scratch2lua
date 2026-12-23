#ifndef HOST_TRACE_SOURCE_H
#define HOST_TRACE_SOURCE_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "host_engine_source.h"
#include "host_frame.h"
#include "host_project.h"
#include "host_trace_bin.h"
#include "tw/tw_settings.h"

/* Input handed to the live engine before each step. */
typedef struct live_input_state {
    int valid;
    int click;
    int mouse_down;
    double mouse_x, mouse_y; /* stage coordinates */
    char keys_down[512];     /* newline separated scratch key names */
    char answer[256];        /* answer to an ask-and-wait, one-shot */
} live_input_state;

typedef struct trace_source {
    FILE *file;
    uint8_t *owned_memory;   /* whole-file trace loaded from disk */
    const uint8_t *memory;
    size_t memory_len;
    size_t memory_pos;
    int is_bin;              /* memory image is a .s2ltrace binary */
    const uint8_t *bin_start;
    s2l_bin_cursor bin;
    char *line;
    size_t capacity;
    host_project *project;
    const char *path;
    int want_lists;          /* parse per-target list contents (inspector) */
    engine_source *live;     /* set in live mode */
    live_input_state pending;
    /* live reopen parameters for rewind */
    char live_dir[1024];
    int live_fps;
    unsigned live_seed;
    int live_lists;
    tw_settings live_tw;
} trace_source;

void trace_source_close(trace_source *source);
#ifdef S2L_HAVE_ENGINE
int trace_source_open_live(trace_source *source, const char *project_dir, host_project *project,
                           int fps, unsigned seed, int trace_lists, const tw_settings *tw,
                           char *err, size_t errlen);
#endif
int path_is_project_dir(const char *path);
int trace_source_open(trace_source *source, const char *path, host_project *project,
                      char *err, size_t errlen);
int trace_source_open_memory(trace_source *source, const uint8_t *data, size_t len,
                             host_project *project);
void trace_source_rewind(trace_source *source);
int trace_source_next(trace_source *source, host_frame *frame, char *err, size_t errlen);

#endif
