/* Monitor and ask-state extraction for the stock Lua 5.4 / LuaJIT backend.
 *
 * Reads the snapshot's `monitors` array and `question` / `question_in_bubble`
 * fields into the borrowed-view s2l_frame payload defined in
 * c/src/host_engine.h. */

#include "host_engine_lua54.h"

#include <stdlib.h>
#include <string.h>

static int grow_monitors(s2l_engine *e, int need)
{
    if (need <= e->monitor_cap) {
        return 0;
    }
    int cap = e->monitor_cap ? e->monitor_cap : 8;
    while (cap < need) {
        cap *= 2;
    }
    s2l_monitor *grown = (s2l_monitor *)realloc(e->monitors, (size_t)cap * sizeof(s2l_monitor));
    if (grown == NULL) {
        return -1;
    }
    e->monitors = grown;
    e->monitor_cap = cap;
    return 0;
}

static int grow_monitor_items(s2l_engine *e, int need)
{
    if (need <= e->monitor_item_cap) {
        return 0;
    }
    int cap = e->monitor_item_cap ? e->monitor_item_cap : 32;
    while (cap < need) {
        cap *= 2;
    }
    const char **grown = (const char **)realloc(e->monitor_items,
                                                (size_t)cap * sizeof(const char *));
    if (grown == NULL) {
        return -1;
    }
    e->monitor_items = grown;
    e->monitor_item_cap = cap;
    return 0;
}

int s2l_l54_fill_monitors(s2l_engine *e, int snapshot)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    int monitors = 0;
    int count = 0;
    if (s2l_l54_push_table_field(L, snapshot, "monitors")) {
        monitors = lua_gettop(L);
        count = (int)lua_rawlen(L, monitors);
    }
    if (grow_monitors(e, count) != 0) {
        lua_settop(L, top);
        return -1;
    }
    int total_items = 0;
    for (int i = 0; i < count; i++) {
        lua_geti(L, monitors, i + 1);
        int st = lua_gettop(L);
        if (lua_istable(L, st) && s2l_l54_push_table_field(L, st, "items")) {
            total_items += (int)lua_rawlen(L, lua_gettop(L));
            lua_pop(L, 1);
        }
        lua_pop(L, 1);
    }
    if (grow_monitor_items(e, total_items) != 0) {
        lua_settop(L, top);
        return -1;
    }
    int item_offset = 0;
    int made = 0;
    for (int i = 0; i < count; i++) {
        lua_geti(L, monitors, i + 1);
        int st = lua_gettop(L);
        if (!lua_istable(L, st)) {
            lua_pop(L, 1);
            continue;
        }
        s2l_monitor *dst = &e->monitors[made];
        memset(dst, 0, sizeof(*dst));
        dst->id = s2l_l54_tbl_str(L, st, "id");
        dst->opcode = s2l_l54_tbl_str(L, st, "opcode");
        dst->label = s2l_l54_tbl_str(L, st, "label");
        dst->sprite_name = s2l_l54_tbl_str(L, st, "sprite_name");
        dst->mode = s2l_l54_tbl_str(L, st, "mode");
        dst->category = (int)s2l_l54_tbl_num(L, st, "category", 0);
        dst->x = s2l_l54_tbl_num(L, st, "x", 0);
        dst->y = s2l_l54_tbl_num(L, st, "y", 0);
        dst->has_position = s2l_l54_tbl_bool(L, st, "has_position", 0);
        dst->visible = s2l_l54_tbl_bool(L, st, "visible", 1);
        dst->width = s2l_l54_tbl_num(L, st, "width", 0);
        dst->height = s2l_l54_tbl_num(L, st, "height", 0);
        dst->slider_min = s2l_l54_tbl_num(L, st, "slider_min", 0);
        dst->slider_max = s2l_l54_tbl_num(L, st, "slider_max", 100);
        dst->is_discrete = s2l_l54_tbl_bool(L, st, "is_discrete", 1);
        dst->value = s2l_l54_tbl_str(L, st, "value");
        if (s2l_l54_push_table_field(L, st, "items")) {
            int items = lua_gettop(L);
            int n = (int)lua_rawlen(L, items);
            if (n > 0) {
                dst->items = e->monitor_items + item_offset;
                int at = 0;
                for (int k = 0; k < n; k++) {
                    lua_geti(L, items, k + 1);
                    dst->items[at++] = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : "";
                    lua_pop(L, 1);
                }
                dst->item_count = at;
                item_offset += at;
            }
            lua_pop(L, 1);
        }
        lua_pop(L, 1);
        made++;
    }
    e->frame.monitor_count = made;
    e->frame.monitors = e->monitors;
    e->frame.question = s2l_l54_tbl_str(L, snapshot, "question");
    e->frame.question_in_bubble = s2l_l54_tbl_bool(L, snapshot, "question_in_bubble", 0);
    lua_settop(L, top);
    return 0;
}
