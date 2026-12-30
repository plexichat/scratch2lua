/* Native helpers for the stock Lua 5.4 engine backend.
 *
 * The stdlib checks `__s2l_fast` for C versions of its hottest helpers
 * (stdlib/scratch/runtime/target.lua).  The custom VM in c/src installs the
 * full table; this backend installs the variable-write proxy, which sits on
 * every variable assignment in emitted code and every runtime write.  The
 * table is installed after require("scratch") has run, so the runtime keeps
 * its Lua math helpers and only the variable proxy switches to C.
 *
 * The generated helpers.lua is wrapped on require: its hot scalar helpers
 * run in C for the common cases and delegate to the original Lua function
 * otherwise (see host_engine_lua54_helpers.c).
 * monitors.snapshot is also wrapped so the lean snapshot skips building the
 * monitor table the host does not read. */

#include "host_engine_lua54.h"

#include <math.h>
#include <string.h>

/* The fast layer uses Lua 5.4's C API (lua_compare, lua_stringtonumber,
 * lua_isinteger); the LuaJIT backend compiles this file too and keeps the
 * runtime's Lua proxy and helpers. */
#if LUA_VERSION_NUM >= 504

#include "host_engine_lua54_inline.h"

/* Leaves values.to_number on the stack (returns 1) when the runtime module is
 * loaded, otherwise leaves the stack unchanged (returns 0). */
static int push_values_to_number(lua_State *L)
{
    int top = lua_gettop(L);
    lua_getglobal(L, "package");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return 0;
    }
    lua_getfield(L, -1, "loaded");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return 0;
    }
    lua_getfield(L, -1, "scratch.runtime.values");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return 0;
    }
    lua_getfield(L, -1, "to_number");
    if (!lua_isfunction(L, -1)) {
        lua_settop(L, top);
        return 0;
    }
    lua_replace(L, top + 1);
    lua_settop(L, top + 1);
    return 1;
}

static int l54_missing_to_number(lua_State *L)
{
    (void)L;
    lua_pushnumber(L, 0.0);
    return 1;
}

static void add_variable_name(lua_State *L, int names, int key)
{
    lua_Integer len = (lua_Integer)lua_rawlen(L, names);
    for (lua_Integer i = 1; i <= len; i++) {
        lua_rawgeti(L, names, i);
        int equal = lua_rawequal(L, -1, key);
        lua_pop(L, 1);
        if (equal) {
            return;
        }
    }
    lua_pushvalue(L, key);
    lua_rawseti(L, names, len + 1);
    lua_getglobal(L, "table");
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        return;
    }
    lua_getfield(L, -1, "sort");
    lua_remove(L, -2);
    if (!lua_isfunction(L, -1)) {
        lua_pop(L, 1);
        return;
    }
    lua_pushvalue(L, names);
    if (lua_pcall(L, 1, 0, 0) != LUA_OK) {
        lua_pop(L, 1);
    }
}

/* __newindex(proxy, key, value) for state.vars, mirroring the Lua proxy in
 * stdlib/scratch/runtime/target.lua.  Upvalues: raw, n (numeric shadow),
 * names (sorted variable name list), to_number. */
static int l54_var_newindex(lua_State *L)
{
    int raw = lua_upvalueindex(1);
    int shadow = lua_upvalueindex(2);
    int names = lua_upvalueindex(3);
    int to_number = lua_upvalueindex(4);
    int key = 2;
    int value = 3;
    int top = lua_gettop(L);
    Table *raw_t = hvalue(s2l_l54_index2value(L, raw));
    Table *shadow_t = hvalue(s2l_l54_index2value(L, shadow));
    const TValue *keyv = s2l_l54_index2value(L, key);
    const TValue *val = s2l_l54_index2value(L, value);
    const TValue *prev = s2l_l54_table_get(shadow_t, keyv);

    if (ttisnumber(val) && ttisnumber(prev) && nvalue(prev) == nvalue(val)) {
        double v = nvalue(val);
        const TValue *raw_slot = s2l_l54_table_get(raw_t, keyv);
        if (!ttisnil(raw_slot)) {
            int update = 0;
            if (ttisnumber(raw_slot)) {
                double r = nvalue(raw_slot);
                if (r != v || (v == 0.0 && (1.0 / r) != (1.0 / v)) ||
                    ttisinteger(raw_slot) != ttisinteger(val)) {
                    update = 1;
                }
            } else {
                update = 1;
            }
            if (update) {
                TValue tmp;
                setobj(L, &tmp, val);
                luaH_finishset(L, raw_t, keyv, raw_slot, &tmp);
                invalidateTMcache(raw_t);
                luaC_barrierback(L, obj2gco(raw_t), &tmp);
            }
        }
        return 0;
    }

    if (ttisnumber(val)) {
        double v = nvalue(val);
        const TValue *raw_slot = s2l_l54_table_get(raw_t, keyv);
        if (ttisnil(prev) && ttisnil(raw_slot)) {
            add_variable_name(L, names, key);
            keyv = s2l_l54_index2value(L, key);
            val = s2l_l54_index2value(L, value);
        }
        TValue raw_val;
        setobj(L, &raw_val, val);
        luaH_finishset(L, raw_t, keyv, raw_slot, &raw_val);
        invalidateTMcache(raw_t);
        luaC_barrierback(L, obj2gco(raw_t), &raw_val);
        TValue shadow_val;
        if (v != v) {
            setfltvalue(&shadow_val, 0.0);
        } else {
            setobj(L, &shadow_val, val);
        }
        luaH_finishset(L, shadow_t, keyv, prev, &shadow_val);
        invalidateTMcache(shadow_t);
        luaC_barrierback(L, obj2gco(shadow_t), &shadow_val);
        return 0;
    }

    const TValue *raw_slot = s2l_l54_table_get(raw_t, keyv);
    if (ttisnil(prev) && ttisnil(raw_slot)) {
        add_variable_name(L, names, key);
        keyv = s2l_l54_index2value(L, key);
        val = s2l_l54_index2value(L, value);
        raw_slot = s2l_l54_table_get(raw_t, keyv);
    }
    TValue raw_val;
    if (ttisnil(val)) {
        lua_pushliteral(L, "");
        setobj(L, &raw_val, s2l_l54_index2value(L, -1));
        lua_pop(L, 1);
    } else {
        setobj(L, &raw_val, val);
    }
    luaH_finishset(L, raw_t, keyv, raw_slot, &raw_val);
    invalidateTMcache(raw_t);
    luaC_barrierback(L, obj2gco(raw_t), &raw_val);
    if (ttisstring(val)) {
        const char *s = getstr(tsvalue(val));
        unsigned char first = (unsigned char)s[0];
        if (!((first >= '0' && first <= '9') || first == 'I' || first == '+' ||
              first == '-' || first == '.' || first == ' ' ||
              (first >= 9 && first <= 13))) {
            lua_pushnumber(L, 0.0);
        } else if (lua_stringtonumber(L, s) != 0) {
            double v = (double)lua_tonumber(L, -1);
            if (v != v) {
                lua_pop(L, 1);
                lua_pushnumber(L, 0.0);
            }
        } else {
            lua_pushvalue(L, to_number);
            lua_pushvalue(L, value);
            lua_call(L, 1, 1);
        }
    } else {
        lua_pushvalue(L, to_number);
        if (ttisnil(val)) {
            lua_pushliteral(L, "");
        } else {
            lua_pushvalue(L, value);
        }
        lua_call(L, 1, 1);
    }
    keyv = s2l_l54_index2value(L, key);
    TValue shadow_val;
    setobj(L, &shadow_val, s2l_l54_index2value(L, -1));
    luaH_finishset(L, shadow_t, keyv, prev, &shadow_val);
    invalidateTMcache(shadow_t);
    luaC_barrierback(L, obj2gco(shadow_t), &shadow_val);
    lua_settop(L, top);
    return 0;
}

/* var_proxy(raw, n, names) -> table whose __index is raw and whose
 * __newindex is the C writer above. */
static int l54_var_proxy(lua_State *L)
{
    if (!lua_istable(L, 1) || !lua_istable(L, 2) || !lua_istable(L, 3)) {
        return luaL_error(L, "var_proxy expects three tables");
    }
    int top = lua_gettop(L);
    if (!push_values_to_number(L)) {
        lua_pushcfunction(L, l54_missing_to_number);
    }
    lua_pushvalue(L, 1);
    lua_pushvalue(L, 2);
    lua_pushvalue(L, 3);
    lua_pushvalue(L, top + 1);
    lua_pushcclosure(L, l54_var_newindex, 4);
    int closure = lua_gettop(L);
    lua_createtable(L, 0, 2);
    int mt = lua_gettop(L);
    lua_pushvalue(L, 1);
    lua_setfield(L, mt, "__index");
    lua_pushvalue(L, closure);
    lua_setfield(L, mt, "__newindex");
    lua_newtable(L);
    lua_pushvalue(L, mt);
    lua_setmetatable(L, -2);
    return 1;
}

static int l54_require(lua_State *L)
{
    int nargs = lua_gettop(L);
    int wrap = 0;
    if (nargs >= 1 && lua_type(L, 1) == LUA_TSTRING) {
        if (strcmp(lua_tostring(L, 1), "helpers") == 0) {
            wrap = 1;
        }
    }
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_insert(L, 1);
    lua_call(L, nargs, LUA_MULTRET);
    int nres = lua_gettop(L);
    if (wrap && nres >= 1 && lua_istable(L, 1)) {
        s2l_l54_wrap_helpers(L, 1);
    }
    return nres;
}

/* monitors.snapshot(runtime): the lean snapshot carries no monitors, so the
 * per-frame monitor table is skipped there.  Upvalues: engine, original. */
static int l54_monitor_snapshot(lua_State *L)
{
    s2l_engine *e = (s2l_engine *)lua_touserdata(L, lua_upvalueindex(1));
    if (e != NULL && e->snapshot_lean) {
        lua_createtable(L, 0, 0);
        return 1;
    }
    lua_pushvalue(L, lua_upvalueindex(2));
    lua_pushvalue(L, 1);
    lua_call(L, 1, LUA_MULTRET);
    return lua_gettop(L) - 1;
}

static void wrap_monitor_snapshot(s2l_engine *e)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_getglobal(L, "package");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return;
    }
    lua_getfield(L, -1, "loaded");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return;
    }
    lua_getfield(L, -1, "scratch.runtime.monitors");
    if (!lua_istable(L, -1)) {
        lua_settop(L, top);
        return;
    }
    lua_getfield(L, -1, "snapshot");
    if (!lua_isfunction(L, -1)) {
        lua_settop(L, top);
        return;
    }
    lua_pushlightuserdata(L, e);
    lua_pushvalue(L, -2);
    lua_pushcclosure(L, l54_monitor_snapshot, 2);
    lua_remove(L, -2);
    lua_setfield(L, -2, "snapshot");
    lua_settop(L, top);
}

#endif /* LUA_VERSION_NUM >= 504 */

void s2l_l54_set_lean_snapshot(s2l_engine *e, int on)
{
    if (e == NULL) {
        return;
    }
    e->snapshot_lean = on ? 1 : 0;
    if (e->snapshot_lean && e->opened && e->L != NULL) {
        /* The lean snapshot carries no variables, so the runtime can skip
         * building them in the per-frame snapshot table. */
        lua_State *L = e->L;
        int top = lua_gettop(L);
        s2l_l54_push_root(e);
        if (lua_istable(L, -1)) {
            lua_getfield(L, -1, "project");
            if (lua_istable(L, -1)) {
                lua_getfield(L, -1, "_rt");
                if (lua_istable(L, -1)) {
                    lua_getfield(L, -1, "trace_config");
                    if (lua_istable(L, -1)) {
                        lua_pushboolean(L, 0);
                        lua_setfield(L, -2, "variables");
                    }
                }
            }
        }
        lua_settop(L, top);
    }
}

#if LUA_VERSION_NUM >= 504

void s2l_l54_install_fast(s2l_engine *e)
{
    lua_State *L = e->L;
    int top = lua_gettop(L);
    lua_getglobal(L, "__s2l_fast");
    if (lua_istable(L, -1)) {
        lua_settop(L, top);
        return;
    }
    if (!push_values_to_number(L)) {
        lua_settop(L, top);
        return;
    }
    lua_pop(L, 1);
    lua_createtable(L, 0, 1);
    lua_pushcfunction(L, l54_var_proxy);
    lua_setfield(L, -2, "var_proxy");
    lua_setglobal(L, "__s2l_fast");
    wrap_monitor_snapshot(e);
    lua_getglobal(L, "require");
    if (lua_isfunction(L, -1)) {
        lua_pushcclosure(L, l54_require, 1);
        lua_setglobal(L, "require");
    } else {
        lua_pop(L, 1);
    }
    lua_settop(L, top);
}

#else /* LUA_VERSION_NUM < 504 */

void s2l_l54_install_fast(s2l_engine *e)
{
    (void)e;
}

#endif /* LUA_VERSION_NUM >= 504 */
