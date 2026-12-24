/* Input table updates and host input for the stock Lua 5.4 / LuaJIT backend. */

#include "host_engine_lua54.h"

#include <stdlib.h>
#include <string.h>

void s2l_l54_update_inputs_table(s2l_engine *e, int inputs)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_newtable(L);
    int keys = lua_gettop(L);
    int index = 0;
    if (e->keys != NULL) {
        const char *p = e->keys;
        while (*p != '\0') {
            const char *end = strchr(p, '\n');
            size_t n = end != NULL ? (size_t)(end - p) : strlen(p);
            if (n > 0) {
                index++;
                lua_pushlstring(L, p, n);
                lua_seti(L, keys, index);
            }
            if (end == NULL) {
                break;
            }
            p = end + 1;
        }
    }
    lua_setfield(L, inputs, "keys");
    lua_pushnumber(L, e->mouse_x);
    lua_setfield(L, inputs, "mouse_x");
    lua_pushnumber(L, e->mouse_y);
    lua_setfield(L, inputs, "mouse_y");
    lua_pushboolean(L, e->mouse_down);
    lua_setfield(L, inputs, "mouse_down");
    lua_pushboolean(L, e->click);
    lua_setfield(L, inputs, "click");
    if (e->answer != NULL) {
        lua_pushstring(L, e->answer);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, inputs, "answer");
    if (e->username != NULL) {
        lua_pushstring(L, e->username);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, inputs, "username");
    lua_settop(L, top);
}

void s2l_host_input(s2l_engine *e, const s2l_input *input)
{
    if (e == NULL) {
        return;
    }
    if (input == NULL) {
        free(e->keys);
        e->keys = NULL;
        free(e->answer);
        e->answer = NULL;
        free(e->username);
        e->username = NULL;
        e->click = 0;
        e->mouse_down = 0;
        return;
    }
    free(e->keys);
    e->keys = s2l_l54_dupz(input->keys_down);
    free(e->answer);
    e->answer = s2l_l54_dupz(input->answer);
    free(e->username);
    e->username = s2l_l54_dupz(input->username);
    e->click = input->click;
    e->mouse_down = input->mouse_down;
    e->mouse_x = input->mouse_x;
    e->mouse_y = input->mouse_y;
}
