#ifndef HOST_UI_H
#define HOST_UI_H

#include <stdint.h>

#include "host_frame.h"
#include "host_project.h"

/* Debug UI drawn over the stage: overlay, target inspector, thread list, help,
 * selection highlight. Pure drawing: it reads a frame and writes pixels. */
typedef struct host_ui_state {
    int show_overlay;
    int show_inspector;
    int show_threads;
    int show_help;
    int selected;           /* frame target index, -1 for none */
    int paused;
    double speed;
    double fps;
    int demo;               /* replay-only build: the window is a demo, not the game */
    unsigned long long panel_hash; /* content hash of the last drawn panel */
    uint8_t *panel_cache;   /* snapshot of the panel strip for clean frames */
    int panel_cache_w, panel_cache_h;
    double panel_last_draw; /* seconds when the panel was last redrawn */
    const char *source;     /* frame source description */
    const char *error;      /* last error, drawn as a banner */
    /* TurboWarp extras, drawn in the overlay when they are not at their
     * defaults so a baseline run looks exactly as it did before. */
    double mouse_x, mouse_y; /* what the project sees for mouse x/y */
    int mouse_down;
    int mouse_locked;        /* the pointer is captured */
    const char *username;    /* sensing_username */
    const char *settings;    /* tw_settings_describe() */
    int debug_layer;         /* modal debug layer owns the keyboard */
    const char *toggle_label; /* debug layer toggle, e.g. "F1" or "Ctrl+F1" */
    const char *project_keys; /* project's used keys, for the help overlay */
} host_ui_state;

int host_ui_panel_width(void);

/* Whether the UI would write any pixel this frame. When it would not, the
 * caller can skip the readback and present the frame straight from the GPU. */
int host_ui_wants_pixels(const host_ui_state *state);

/* Draw the UI. The stage image must already be in rgba[0..stage_px_w x stage_px_h].
 * state is updated: the inspector panel is only re-rendered when its content
 * changes and is otherwise copied back from a cache. */
void host_ui_draw(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                  const host_project *project, const host_frame *frame, host_ui_state *state);

/* Map a client-space point to a frame target index using the id buffer, or -1. */
int host_ui_pick(const uint8_t *ids, int ids_w, int ids_h, int x, int y);

#endif
