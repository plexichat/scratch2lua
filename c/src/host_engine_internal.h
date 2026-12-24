#ifndef S2L_HOST_ENGINE_INTERNAL_H
#define S2L_HOST_ENGINE_INTERNAL_H

#include "lua.h"
#include "host_engine.h"

#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct pending_sound {
    char *asset;
    double volume;
    int loops;
    int target;
} pending_sound;

typedef struct thread_mark {
    int sequence;
    int target;
    char *script;
    int line;
} thread_mark;

enum { OP_NONE = 0, OP_OPEN, OP_STEP };

typedef struct arena_chunk {
    struct arena_chunk *next;
    size_t used;
    size_t cap;
    char data[];
} arena_chunk;

struct s2l_engine {
    VM *vm;
    lua_State *L;

    int fps;
    unsigned seed;
    int trace_pen;
    int trace_lists;
    int opened;
    int live;

    /* TurboWarp-compatible engine options.  The runtime exposes no knobs for
     * fencing, misc limits, stage size or interpolation yet, so these are
     * recorded here and applied by the runtime once it grows the options. */
    int fencing;
    int misc_limits;
    int max_clones;
    int turbo;
    int stage_width;
    int stage_height;
    int interpolation;
    double work_time;

    char error[1024];
    char op_error[1024];
    int op;
    int op_result;

    char *project_dir;
    char *main_lua;

    TValue root; /* __s2l_engine table: project, options, inputs, snapshot */

    /* input for the next step */
    char *keys;
    char *answer;
    char *username;
    int click;
    int mouse_down;
    double mouse_x;
    double mouse_y;

    /* payload */
    s2l_frame frame;
    s2l_target *targets;
    int target_cap;
    s2l_var *vars;
    int var_cap;
    s2l_var *lists;
    int list_cap;
    s2l_pen_op *pen_ops;
    int pen_cap;
    s2l_sound_event *sounds;
    int sound_cap;
    s2l_thread_info *threads;
    int thread_cap;
    s2l_monitor *monitors;
    int monitor_cap;
    const char **monitor_items;
    int monitor_item_cap;

    /* ordered runtime targets, rebuilt each frame */
    TValue *ordered;
    int ordered_cap;
    int ordered_count_cached;

    /* formatted strings, valid until the next frame; chunked so growing the
     * arena never moves a string already handed out this frame */
    arena_chunk *arena;
    arena_chunk *arena_cur;

    /* snapshot JSON, built on demand by s2l_host_snapshot. */
    char *json;
    size_t json_len;
    size_t json_cap;
    int json_valid;

    /* pen bookkeeping */
    int pen_seen;
    long pen_count_seen;

    /* sounds captured during the step */
    pending_sound *pending;
    int pending_count;
    int pending_cap;

    /* threads seen last frame, for one frame of DONE */
    thread_mark *marks;
    int mark_count;
    int mark_cap;
};

/* host_engine.c */
char *dupz(const char *s);
void arena_reset(s2l_engine *e);
char *arena_put(s2l_engine *e, const char *s, size_t n);
void arena_free(s2l_engine *e);
char *arena_str(s2l_engine *e, const char *s);
double tbl_num(VM *vm, Table *t, const char *key, double def);
int tbl_bool(VM *vm, Table *t, const char *key, int def);
const char *tbl_str(VM *vm, Table *t, const char *key);
Table *tbl_table(VM *vm, Table *t, const char *key);
void update_inputs_table(s2l_engine *e, Table *inputs);

/* host_engine_frame.c */
int grow_targets(s2l_engine *e, int need);
int grow_vars(s2l_engine *e, int need);
int grow_lists(s2l_engine *e, int need);
int grow_pen(s2l_engine *e, int need);
int grow_sounds(s2l_engine *e, int need);
int grow_threads(s2l_engine *e, int need);
int grow_monitors(s2l_engine *e, int need);
int grow_monitor_items(s2l_engine *e, int need);
int grow_ordered(s2l_engine *e, int need);
int grow_pending(s2l_engine *e, int need);
int build_ordered_targets(s2l_engine *e, Table *runtime);
int ordered_index_of(s2l_engine *e, int count, Table *target);
int fill_frame(s2l_engine *e);
int fill_monitors(s2l_engine *e, Table *snapshot);
void free_marks(s2l_engine *e);

/* host_engine_snapshot.c */
void js_number(char *out, size_t cap, double value);
void build_json(s2l_engine *e);

#endif
