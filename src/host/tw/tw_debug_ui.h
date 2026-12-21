#ifndef TW_DEBUG_UI_H
#define TW_DEBUG_UI_H

#include <stdint.h>

#include "host_frame.h"
#include "host_project.h"
#include "tw_debug.h"

/* The debugger panel, drawn to the right of the stage.
 *
 * TurboWarp's debugger is a floating card with a tab strip (Logs, Threads,
 * Performance, Timing) and a footer of buttons. The host has one panel, so the
 * tabs become stacked sections in the same order the debugger lists them:
 * threads, watchers, breakpoints, log. The visual language follows the
 * existing host overlay (host_ui.c): same palette, same type sizes, same
 * dim/bold conventions, so the two panels read as one UI. */

typedef struct tw_debug_ui_state {
    int show_threads;
    int show_watchers;
    int show_breakpoints;
    int show_log;
    int scroll;          /* first thread row to draw, for long thread lists */
    int selected_thread; /* index into the frame's threads, -1 none */
    double fps;          /* measured fps for the header summary, 0 until known */
} tw_debug_ui_state;

void tw_debug_ui_state_init(tw_debug_ui_state *state);

/* Width of the panel in pixels. */
int tw_debug_ui_panel_width(void);

/* Draw the panel into rgba[0..width x height], starting at panel_x. The stage
 * image is already in the buffer to the left of panel_x. */
void tw_debug_ui_draw(uint8_t *rgba, int width, int height, int panel_x, const host_project *project,
                      const host_frame *frame, const tw_debug *debug,
                      const tw_debug_ui_state *state);

/* Map a client-space point inside the panel to a thread index, or -1. Used by
 * the window loop to select and pause a thread with the mouse. */
int tw_debug_ui_pick_thread(const host_frame *frame, const tw_debug_ui_state *state, int panel_x,
                            int panel_y, int x, int y);

#endif
