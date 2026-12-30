#ifndef S2L_HOST_ENGINE_LUA54_H
#define S2L_HOST_ENGINE_LUA54_H

/* Engine-side host bridge backed by stock Lua 5.4 (vendored under
 * c/vendor/lua54).  Implements the contract in c/src/host_engine.h: the host
 * consumes the same s2l_frame payload and snapshot JSON as the custom VM,
 * driven through the stock Lua C API. */

#include "host_engine.h"

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include "lua_compat.h"

#include <stddef.h>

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

typedef struct arena_chunk {
    struct arena_chunk *next;
    size_t used;
    size_t cap;
    char data[];
} arena_chunk;

struct s2l_engine {
    lua_State *L;
    int root_ref; /* registry reference to the __s2l_engine table */

    int fps;
    unsigned seed;
    int trace_pen;
    int trace_lists;
    int pen_merge;
    int snapshot_lean;
    int opened;
    int live;
    int gc_startup;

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

    char *project_dir;
    char *main_lua;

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

    /* ordered runtime targets, rebuilt each frame; registry references */
    int *ordered;
    int ordered_cap;
    int ordered_count_cached;

    /* formatted strings, valid until the next frame */
    arena_chunk *arena;
    arena_chunk *arena_cur;

    /* snapshot JSON, built on demand by s2l_host_snapshot */
    char *json;
    size_t json_len;
    size_t json_cap;
    int json_valid;

    /* pen bookkeeping */
    int pen_seen;
    long pen_count_seen;

    pending_sound *pending;
    int pending_count;
    int pending_cap;

    thread_mark *marks;
    int mark_count;
    int mark_cap;
};

/* host_engine_lua54.c helpers shared with the frame and JSON modules */
char *s2l_l54_dupz(const char *s);
void s2l_l54_set_error(s2l_engine *e, const char *fmt, ...);
void s2l_l54_set_op_error(s2l_engine *e, const char *fmt, ...);
const char *s2l_l54_error_from_stack(s2l_engine *e, lua_State *L, int idx);
void s2l_l54_push_root(s2l_engine *e);
int s2l_l54_push_table_field(lua_State *L, int idx, const char *key);
double s2l_l54_tbl_num(lua_State *L, int idx, const char *key, double def);
int s2l_l54_tbl_bool(lua_State *L, int idx, const char *key, int def);
const char *s2l_l54_tbl_str(lua_State *L, int idx, const char *key);
int s2l_l54_tbl_is_set(lua_State *L, int idx, const char *key);
int s2l_l54_build_ordered_targets(s2l_engine *e, int runtime_idx);
int s2l_l54_ordered_index_of(s2l_engine *e, int count, int target_idx);
int s2l_l54_project_line(lua_State *co);
int s2l_l54_grow_pending(s2l_engine *e, int need);

/* host_engine_lua54_json.c */
void s2l_l54_arena_reset(s2l_engine *e);
char *s2l_l54_arena_put(s2l_engine *e, const char *s, size_t n);
char *s2l_l54_arena_str(s2l_engine *e, const char *s);
void s2l_l54_arena_free(s2l_engine *e);
void s2l_l54_js_number(char *out, size_t cap, double value);
void s2l_l54_build_json(s2l_engine *e);

/* host_engine_lua54_frame.c */
void s2l_l54_free_marks(s2l_engine *e);
int s2l_l54_fill_frame(s2l_engine *e);
void s2l_l54_set_lean_snapshot(s2l_engine *e, int on);

/* host_engine_lua54_monitor.c */
int s2l_l54_fill_monitors(s2l_engine *e, int snapshot);

/* host_engine_lua54_input.c */
void s2l_l54_update_inputs_table(s2l_engine *e, int inputs);

/* host_engine_lua54_fast.c and host_engine_lua54_helpers.c */
void s2l_l54_install_fast(s2l_engine *e);
void s2l_l54_wrap_helpers(lua_State *L, int idx);

#endif
