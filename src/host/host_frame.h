#ifndef HOST_FRAME_H
#define HOST_FRAME_H

#include <stddef.h>
#include <stdint.h>

/* One frame of project state, as produced by a frame source (the engine, or a
 * recorded trace.jsonl). This is the only thing the renderer and the debug UI
 * read, so a windowed run and an offscreen run of the same source are
 * pixel-identical by construction. */

typedef enum host_val_kind {
    HOST_VAL_NULL = 0,
    HOST_VAL_NUM,
    HOST_VAL_STR,
    HOST_VAL_BOOL
} host_val_kind;

typedef struct host_val {
    host_val_kind kind;
    double num;
    char *str;      /* owned when kind == HOST_VAL_STR */
} host_val;

typedef struct host_named_val {
    char *key;      /* owned */
    host_val val;
} host_named_val;

typedef struct host_list {
    char *key;              /* owned */
    host_val *items;        /* owned array; NULL until materialised */
    int count;
    /* Lazy form: the JSON array this list was read from, borrowed from the
     * frame source's line buffer and valid until the next parse. The renderer
     * never reads list contents, and on a software-3D project they are most of
     * a frame's bytes, so the trace reader records the range instead of
     * building values for it. */
    const char *raw;
    int raw_len;
    int materialised;       /* items[] is populated (or the list is empty) */
} host_list;

enum {
    HOST_FX_COLOR = 1u << 0,
    HOST_FX_GHOST = 1u << 1,
    HOST_FX_BRIGHTNESS = 1u << 2,
    HOST_FX_SATURATION = 1u << 3,
    HOST_FX_PIXELATE = 1u << 4,
    HOST_FX_FISHEYE = 1u << 5,
    HOST_FX_WHIRL = 1u << 6,
    HOST_FX_MOSAIC = 1u << 7
};

typedef struct host_effects {
    unsigned have;
    double color, ghost, brightness, saturation, pixelate, fisheye, whirl, mosaic;
} host_effects;

typedef struct host_target_state {
    char *name;         /* owned */
    int clone;
    int def_index;      /* index into host_project.targets, -1 for a clone */
    double x, y, direction, size, volume;
    int visible;
    int pen_down;
    int costume;        /* 1-based costume index */
    host_effects fx;
    char *say;          /* owned, NULL when no bubble */
    int say_think;
    host_named_val *vars;
    int var_count;
    host_list *lists;
    int list_count;
} host_target_state;

typedef enum host_pen_kind {
    HOST_PEN_NONE = 0,
    HOST_PEN_LINE,
    HOST_PEN_DOT,
    HOST_PEN_STAMP,
    HOST_PEN_CLEAR
} host_pen_kind;

typedef struct host_pen_op {
    host_pen_kind kind;
    double x1, y1, x2, y2;
    unsigned color;     /* 0xRRGGBB */
    double alpha;       /* pen opacity 0..1; 1.0 when the trace omits it */
    double size;
    int target;         /* stamp only: index into frame targets */
    int costume;        /* stamp only: 1-based costume of that target */
    double stamp_size;  /* stamp only: sprite size percentage */
    double direction;   /* stamp only: sprite direction */
} host_pen_op;

typedef struct host_sound_event {
    char *asset;        /* owned md5ext */
    double volume;
    int loops;
    int target;         /* index into frame targets, -1 unknown */
} host_sound_event;

typedef enum host_thread_state {
    HOST_THREAD_RUNNING = 0,
    HOST_THREAD_WAITING = 1,
    HOST_THREAD_DONE = 2
} host_thread_state;

typedef struct host_thread_info {
    char *target;       /* owned target name */
    char *script;       /* owned script description */
    host_thread_state state;
    int line;
    int warp;           /* thread is running in warp mode (TurboWarp debugger) */
} host_thread_info;

/* Monitor category, matching the Scratch block palette colour group. */
typedef enum host_monitor_category {
    HOST_MONITOR_DATA = 0,   /* variable: orange #FF8C1A */
    HOST_MONITOR_LIST,       /* list: red-orange #FF661A */
    HOST_MONITOR_MOTION,     /* blue #4C97FF */
    HOST_MONITOR_LOOKS,      /* purple #9966FF */
    HOST_MONITOR_SOUND,      /* pink #CF63CF */
    HOST_MONITOR_SENSING,    /* cyan #5CB1D6 */
    HOST_MONITOR_OTHER
} host_monitor_category;

/* One on-stage monitor as Scratch 3.0 renders it: a variable pill, a list
 * box, or a built-in reporter (x position, timer, ...). x/y are stage
 * coordinates with the top-left origin (0..480, 0..360); has_position is 0
 * when the project left them null and the renderer auto-places the monitor. */
typedef struct host_monitor {
    char *id;           /* owned */
    char *opcode;       /* owned, e.g. "data_variable", "motion_xposition" */
    char *label;        /* owned, display label, e.g. "Sprite1: x position" */
    char *sprite_name;  /* owned, NULL for global/stage monitors */
    char *mode;         /* owned: "default", "large", "slider", "list" */
    int category;       /* host_monitor_category */
    double x, y;
    int has_position;
    int visible;
    double width, height;   /* list monitor box size in stage pixels */
    double slider_min, slider_max;
    int is_discrete;
    char *value;        /* owned, formatted scalar value */
    char **items;       /* owned array of owned strings (list monitors) */
    int item_count;
} host_monitor;

typedef struct host_frame {
    int frame;
    host_target_state *targets;
    int target_count;

    /* Pen operations applied during this frame, in order. When
     * pen_cumulative is set the array is the stage's whole stroke list
     * (section 4.1 form) rather than a per-frame delta. */
    host_pen_op *pen;
    int pen_count;
    int pen_cumulative;

    host_sound_event *sounds;
    int sound_count;
    host_thread_info *threads;
    int thread_count;

    double timer;
    char *answer;       /* owned */
    double mouse_x, mouse_y;
    int mouse_down;
    int clones;

    /* On-stage monitors (visible and hidden) and the pending ask prompt. */
    host_monitor *monitors;
    int monitor_count;
    char *question;          /* owned, NULL when no ask is pending */
    int question_in_bubble;  /* prompt is shown in the asking sprite's bubble */
} host_frame;

void host_frame_init(host_frame *frame);
void host_frame_free(host_frame *frame);
void host_frame_reset(host_frame *frame);

/* Parse one trace line (docs/SPEC.md 4.1, plus the host extensions documented in
 * host_engine.h). Accepts both per-frame pen deltas and cumulative pen lists.
 * Returns 0 on success, -1 on error with a message in err.
 *
 * want_lists gates per-target list contents: big list dumps dominate capture
 * traces (a 256x256 framebuffer list costs tens of milliseconds per line), so
 * consumers that never display lists skip them. */
int host_trace_parse_opts(const char *line, size_t len, int want_lists, host_frame *out,
                          char *err, size_t errlen);
int host_trace_parse(const char *line, size_t len, host_frame *out, char *err, size_t errlen);

/* Fill in one target's list contents from the byte ranges the trace reader
 * recorded. The renderer never needs this; the inspector calls it for the
 * selected target only. Returns 0 on success, -1 when the range is gone or
 * unparseable. Idempotent. */
int host_frame_materialise_lists(host_frame *frame, int target_index);

/* Index of the target in a frame by name and clone flag, -1 if absent. */
int host_frame_find_target(const host_frame *frame, const char *name, int clone);

struct host_project;

/* Fill each target's def_index from the project's target table. Names that the
 * project does not declare keep def_index -1. */
void host_frame_bind(host_frame *frame, const struct host_project *project);

#endif
