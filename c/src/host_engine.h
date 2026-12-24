#ifndef SLC_HOST_ENGINE_H
#define SLC_HOST_ENGINE_H

/* Engine-side copy of the host contract.  The host owns src/host/host_engine.h;
 * keep this file byte-for-byte compatible with the declarations there.
 *
 * Two consumption paths share one frame payload:
 *   - `s2l_host_frame` fills a C struct per frame; the live host renders from
 *     it directly and nothing is serialised.
 *   - `s2l_host_snapshot` renders the same payload as one JSON object for
 *     trace files and the replay path only.
 */
#include <stddef.h>

typedef struct s2l_engine s2l_engine;

typedef struct s2l_input {
    const char *keys_down;   /* newline separated key names held this frame */
    int click;               /* a click happened this frame */
    int mouse_down;
    double mouse_x, mouse_y; /* stage coordinates */
    const char *answer;      /* answer to an ask-and-wait, or NULL */
    const char *username;    /* resolved username for sensing_username, or NULL */
} s2l_input;

typedef struct s2l_engine_config {
    int fps;
    unsigned seed;
    const char *project_dir; /* directory holding project.lua and stdlib/ */
    const char *main_lua;    /* entry point; NULL means <project_dir>/main.lua */
    int trace_pen;           /* include pen geometry in snapshots */
    int trace_lists;         /* include variables and lists in snapshots */
    int pen_merge;           /* coalesce opaque colinear pen lines for rendering */
    int fencing;             /* keep sprites on stage (1) or let them leave (0) */
    int misc_limits;         /* TurboWarp misc limits on (1) or off (0) */
    int max_clones;          /* clone limit; 0 means the default 300 */
    int turbo;               /* turbo mode: run frames without frame pacing */
    int stage_width, stage_height; /* stage size in pixels (480x360 default) */
    int interpolation;       /* interpolate costume motion between frames */
    double work_time;        /* per-frame work budget as a fraction of the step
                              * interval (0.75 = TurboWarp's WORK_TIME); 0 off */
} s2l_engine_config;

/* ---- per-frame payload structs ----
 *
 * Every pointer is borrowed, not owned: strings point into engine-owned
 * tables and stay valid until the next `s2l_engine_step` or `close`.  The
 * arrays are pre-sized by the engine; the host never reallocates them.
 */

typedef enum {
    S2L_PEN_LINE = 0,
    S2L_PEN_DOT,
    S2L_PEN_STAMP,
    S2L_PEN_CLEAR,
    S2L_PEN_TEXT,
} s2l_pen_kind;

typedef struct s2l_pen_op {
    s2l_pen_kind op;
    double x1, y1, x2, y2;   /* line endpoints (unused for dot/stamp/text) */
    double x, y;             /* dot/stamp/text position */
    double size;             /* pen size / stamp scale / text size */
    double direction;        /* stamp rotation */
    long color;              /* 0xRRGGBB (no alpha bits) */
    double a;                /* alpha 0..1 */
    const char *text;        /* pen text payload, NULL otherwise */
    int target;              /* target index for stamp */
    int costume;             /* 1-based costume number for stamp */
} s2l_pen_op;

typedef struct s2l_sound_event {
    const char *asset;       /* md5ext file name in assets/ */
    double volume;           /* 0..100 */
    int loops;               /* -1 loop forever, 0 play once */
    int target;              /* target index that started the sound */
} s2l_sound_event;

typedef enum {
    S2L_THREAD_RUNNING = 0,
    S2L_THREAD_WAITING,
    S2L_THREAD_DONE,
} s2l_thread_state;

typedef struct s2l_thread_info {
    int target;              /* target index */
    const char *script;      /* hat description */
    s2l_thread_state state;
    int line;                /* current source line, -1 when unknown */
    int warp;                /* 1 when the thread is inside a warp procedure */
} s2l_thread_info;

typedef enum {
    S2L_SAY_NONE = 0,
    S2L_SAY_SAY,
    S2L_SAY_THINK,
} s2l_say_kind;

typedef struct s2l_var {
    const char *name;
    /* tagged scalar: Lua values a monitor or debug overlay can show */
    int is_number;
    double number;
    const char *string;      /* borrowed */
} s2l_var;

typedef struct s2l_target {
    const char *name;
    int is_clone;
    double x, y, direction, size;
    int visible;
    int costume;             /* 1-based */
    int volume;
    s2l_say_kind say_kind;
    const char *say;         /* bubble text, NULL when none */
    int pen_down;
    int layer_order;
    double ghost, brightness, saturation, hue;  /* graphic effects 0..100 */
    double fisheye, whirl, mosaic, pixelate;    /* 0 = no effect */
    unsigned effect_mask;    /* bit0 ghost, bit1 brightness, bit2 saturation,
                              * bit3 hue, bit4..7 fisheye/whirl/mosaic/pixelate;
                              * a 0 in an unset field means "absent", matching
                              * the binary trace's have_mask. */
    /* variables and lists as pointer views, no copying */
    int var_count;
    s2l_var *vars;           /* borrowed */
    int list_count;
    s2l_var *lists;          /* borrowed; omitted when trace_lists is off */
} s2l_target;

typedef struct s2l_monitor {
    const char *id;
    const char *opcode;
    const char *label;       /* display label, e.g. "Sprite1: x position" */
    const char *sprite_name; /* NULL for global/stage monitors */
    const char *mode;        /* "default", "large", "slider", "list" */
    int category;            /* 0 data, 1 list, 2 motion, 3 looks, 4 sound, 5 sensing */
    double x, y;             /* stage coordinates, top-left origin */
    int has_position;        /* 0 when x/y are null and the host auto-places */
    int visible;
    double width, height;
    double slider_min, slider_max;
    int is_discrete;
    const char *value;       /* formatted scalar value */
    int item_count;
    const char **items;      /* borrowed list item strings */
} s2l_monitor;

typedef struct s2l_frame {
    int frame;               /* 0-based frame index */
    double timer;
    int target_count;
    s2l_target *targets;     /* borrowed; stage is index 0 */
    int clone_count;
    double mouse_x, mouse_y;
    int mouse_down;
    const char *answer;
    long pen_count;
    double pen_hash;
    int pen_op_count;
    s2l_pen_op *pen_ops;     /* borrowed, order-stable within the frame */
    int sound_count;
    s2l_sound_event *sounds; /* borrowed, order-stable within the frame */
    int thread_count;
    s2l_thread_info *threads;/* borrowed */
    int monitor_count;
    s2l_monitor *monitors;   /* borrowed */
    const char *question;    /* NULL when no ask is pending */
    int question_in_bubble;  /* prompt is shown in the asking sprite's bubble */
} s2l_frame;

/* ---- lifecycle ---- */

s2l_engine *s2l_engine_open(const s2l_engine_config *cfg, char *err, size_t errlen);
void s2l_engine_close(s2l_engine *engine);

/* Advance exactly one frame. Returns the number of live script threads after
 * the step, 0 when every thread has finished, or -1 on a Lua runtime error
 * (message via s2l_engine_error). */
int s2l_engine_step(s2l_engine *engine);

const char *s2l_engine_error(s2l_engine *engine);

/* Fill *frame with the current frame's payload.  All pointers inside are
 * borrowed from the engine and valid until the next step or close.  Returns 0
 * on success. */
int s2l_host_frame(s2l_engine *engine, s2l_frame *frame);

/* Trace/replay path only: the same payload as one JSON object in docs/SPEC.md
 * 4.1 form plus the host fields (pen ops with "a", sounds, threads,
 * say_kind).  The pointer stays valid until the next step or close.  Returns
 * 0 on success. */
int s2l_host_snapshot(s2l_engine *engine, const char **json, size_t *len);

/* Input for the next step. The host calls this every frame; the engine must
 * not read wall-clock time or OS input itself, so a windowed run and a
 * headless run of the same inputs produce identical frames. */
void s2l_host_input(s2l_engine *engine, const s2l_input *input);

#endif
