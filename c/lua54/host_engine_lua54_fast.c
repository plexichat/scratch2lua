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
 * (nan_zero, to_number, list_item, lt, gt, eq, list_set, sin, cos) run in C
 * for the common cases and delegate to the original Lua function otherwise.
 * monitors.snapshot is also wrapped so the lean snapshot skips building the
 * monitor table the host does not read. */

#include "host_engine_lua54.h"

#include <math.h>
#include <string.h>

/* The fast layer uses Lua 5.4's C API (lua_compare, lua_stringtonumber,
 * lua_isinteger); the LuaJIT backend compiles this file too and keeps the
 * runtime's Lua proxy and helpers. */
#if LUA_VERSION_NUM >= 504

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

    lua_pushvalue(L, key);
    lua_rawget(L, shadow);
    int prev = lua_gettop(L);

    if (!lua_isnil(L, value) && lua_type(L, value) == LUA_TNUMBER &&
        lua_type(L, prev) == LUA_TNUMBER &&
        lua_compare(L, prev, value, LUA_OPEQ)) {
        lua_pushvalue(L, key);
        lua_rawget(L, raw);
        int raw_value = lua_gettop(L);
        if (!lua_isnil(L, raw_value)) {
            int update = 0;
            if (!lua_compare(L, raw_value, value, LUA_OPEQ)) {
                update = 1;
            } else if (lua_type(L, raw_value) == LUA_TNUMBER) {
                double v = (double)lua_tonumber(L, value);
                if (v == 0.0) {
                    double r = (double)lua_tonumber(L, raw_value);
                    if (r != 0.0 || (1.0 / r) != (1.0 / v)) {
                        update = 1;
                    }
                }
                if (!update && lua_isinteger(L, raw_value) != lua_isinteger(L, value)) {
                    update = 1;
                }
            } else {
                update = 1;
            }
            if (update) {
                lua_pushvalue(L, key);
                lua_pushvalue(L, value);
                lua_settable(L, raw);
            }
        }
        lua_settop(L, top);
        return 0;
    }

    if (lua_type(L, value) == LUA_TNUMBER) {
        if (lua_isnil(L, prev)) {
            lua_pushvalue(L, key);
            lua_gettable(L, raw);
            int raw_nil = lua_isnil(L, -1);
            lua_pop(L, 1);
            if (raw_nil) {
                add_variable_name(L, names, key);
            }
        }
        lua_pushvalue(L, key);
        lua_pushvalue(L, value);
        lua_settable(L, raw);
        lua_pushvalue(L, key);
        double v = (double)lua_tonumber(L, value);
        if (v != v) {
            lua_pushnumber(L, 0.0);
        } else {
            lua_pushvalue(L, value);
        }
        lua_settable(L, shadow);
        lua_settop(L, top);
        return 0;
    }

    if (lua_isnil(L, prev)) {
        lua_pushvalue(L, key);
        lua_gettable(L, raw);
        int raw_nil = lua_isnil(L, -1);
        lua_pop(L, 1);
        if (raw_nil) {
            add_variable_name(L, names, key);
        }
    }
    if (lua_isnil(L, value)) {
        lua_pushvalue(L, key);
        lua_pushliteral(L, "");
        lua_settable(L, raw);
    } else {
        lua_pushvalue(L, key);
        lua_pushvalue(L, value);
        lua_settable(L, raw);
    }
    if (lua_type(L, value) == LUA_TSTRING &&
        lua_stringtonumber(L, lua_tostring(L, value)) != 0) {
        double v = (double)lua_tonumber(L, -1);
        if (v != v) {
            lua_pop(L, 1);
            lua_pushnumber(L, 0.0);
        }
    } else {
        lua_pushvalue(L, to_number);
        if (lua_isnil(L, value)) {
            lua_pushliteral(L, "");
        } else {
            lua_pushvalue(L, value);
        }
        lua_call(L, 1, 1);
    }
    lua_pushvalue(L, key);
    lua_insert(L, -2);
    lua_settable(L, shadow);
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

/* ---------------- generated helper fast paths ---------------- */

/* The decompiled project's helpers.lua defines the pure-Lua Scratch value
 * helpers (to_number, nan_zero, list_item, lt, gt, eq).  require("helpers")
 * is wrapped so the generated module's hot helpers become C closures that
 * handle the common numeric cases directly and delegate everything else to
 * the original Lua function (kept as the closure's upvalue). */

static int delegate_to_original(lua_State *L)
{
    int nargs = lua_gettop(L);
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_insert(L, 1);
    lua_call(L, nargs, LUA_MULTRET);
    return lua_gettop(L);
}

static int helper_nan_zero(lua_State *L)
{
    if (lua_type(L, 1) == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 1);
        if (v != v) {
            lua_pushnumber(L, 0.0);
            return 1;
        }
    }
    if (lua_gettop(L) < 1) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushvalue(L, 1);
    return 1;
}

static int helper_to_number(lua_State *L)
{
    int t = lua_type(L, 1);
    if (t == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 1);
        if (v != v) {
            lua_pushnumber(L, 0.0);
            return 1;
        }
        lua_pushvalue(L, 1);
        return 1;
    }
    if (t == LUA_TNIL || t == LUA_TNONE) {
        lua_pushnumber(L, 0.0);
        return 1;
    }
    if (t == LUA_TBOOLEAN) {
        lua_pushnumber(L, lua_toboolean(L, 1) ? 1.0 : 0.0);
        return 1;
    }
    if (t == LUA_TSTRING) {
        size_t len = 0;
        const char *s = lua_tolstring(L, 1, &len);
        if (len > 0 && (unsigned char)s[0] >= '0' && (unsigned char)s[0] <= '9') {
            int radix = s[0] == '0' && len > 1 &&
                (s[1] == 'b' || s[1] == 'B' || s[1] == 'o' || s[1] == 'O' ||
                 s[1] == 'x' || s[1] == 'X');
            if (!radix) {
                size_t sz = lua_stringtonumber(L, s);
                if (sz == len + 1) {
                    double v = (double)lua_tonumber(L, -1);
                    if (v != v) {
                        lua_pop(L, 1);
                        lua_pushnumber(L, 0.0);
                    }
                    return 1;
                }
                if (sz != 0) {
                    lua_pop(L, 1);
                }
                lua_pushnumber(L, 0.0);
                return 1;
            }
        }
        lua_pushvalue(L, lua_upvalueindex(1));
        lua_pushvalue(L, 1);
        lua_call(L, 1, 1);
        return 1;
    }
    lua_pushnumber(L, 0.0);
    return 1;
}

static int helper_lt(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TNUMBER && lua_type(L, 2) == LUA_TNUMBER) {
        double b = (double)lua_tonumber(L, 2);
        if (b != b) {
            double a = (double)lua_tonumber(L, 1);
            lua_pushboolean(L, a == a);
            return 1;
        }
        lua_pushboolean(L, lua_compare(L, 1, 2, LUA_OPLT));
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_gt(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TNUMBER && lua_type(L, 2) == LUA_TNUMBER) {
        double a = (double)lua_tonumber(L, 1);
        if (a != a) {
            double b = (double)lua_tonumber(L, 2);
            lua_pushboolean(L, b == b);
            return 1;
        }
        lua_pushboolean(L, lua_compare(L, 2, 1, LUA_OPLT));
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_eq(lua_State *L)
{
    if (lua_gettop(L) >= 2) {
        if (lua_compare(L, 1, 2, LUA_OPEQ)) {
            lua_pushboolean(L, 1);
            return 1;
        }
        if (lua_type(L, 1) == LUA_TNUMBER && lua_type(L, 2) == LUA_TNUMBER) {
            double a = (double)lua_tonumber(L, 1);
            double b = (double)lua_tonumber(L, 2);
            lua_pushboolean(L, a != a && b != b);
            return 1;
        }
    }
    return delegate_to_original(L);
}

static int helper_list_item(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TTABLE) {
        int is_num = 0;
        double number = 0.0;
        int it = lua_type(L, 2);
        if (it == LUA_TNUMBER) {
            number = (double)lua_tonumber(L, 2);
            is_num = 1;
        } else if (it == LUA_TSTRING) {
            size_t len = 0;
            const char *s = lua_tolstring(L, 2, &len);
            size_t sz = lua_stringtonumber(L, s);
            if (sz == len + 1) {
                number = (double)lua_tonumber(L, -1);
                lua_pop(L, 1);
                is_num = 1;
            } else if (sz != 0) {
                lua_pop(L, 1);
            }
        }
        if (is_num) {
            double position = floor(number);
            lua_Unsigned len = lua_rawlen(L, 1);
            if (position >= 1.0 && position <= (double)len) {
                lua_geti(L, 1, (lua_Integer)position);
                return 1;
            }
            lua_pushliteral(L, "");
            return 1;
        }
    }
    return delegate_to_original(L);
}

static int helper_list_set(lua_State *L)
{
    if (lua_gettop(L) >= 3 && lua_type(L, 1) == LUA_TTABLE) {
        int is_num = 0;
        double number = 0.0;
        int it = lua_type(L, 2);
        if (it == LUA_TNUMBER) {
            number = (double)lua_tonumber(L, 2);
            is_num = 1;
        } else if (it == LUA_TSTRING) {
            size_t len = 0;
            const char *s = lua_tolstring(L, 2, &len);
            size_t sz = lua_stringtonumber(L, s);
            if (sz == len + 1) {
                number = (double)lua_tonumber(L, -1);
                lua_pop(L, 1);
                is_num = 1;
            } else if (sz != 0) {
                lua_pop(L, 1);
            }
        }
        if (is_num) {
            if (number != number) {
                return 0;
            }
            /* The list index cache only exists for lists with a metatable,
             * so a plain list skips list_index_set. */
            if (lua_getmetatable(L, 1)) {
                lua_pop(L, 1);
                return delegate_to_original(L);
            }
            double position = floor(number);
            lua_Unsigned len = lua_rawlen(L, 1);
            if (position >= 1.0 && position <= (double)len) {
                lua_pushvalue(L, 3);
                lua_rawseti(L, 1, (lua_Integer)position);
            }
            return 0;
        }
    }
    return delegate_to_original(L);
}

static int helper_sin(lua_State *L)
{
    if (lua_type(L, 1) == LUA_TNUMBER) {
        double n = (double)lua_tonumber(L, 1);
        if (n != n) {
            n = 0.0;
        }
        double r = sin((3.14159265358979323846 * n) / 180.0);
        if (r != r) {
            lua_pushnumber(L, r);
            return 1;
        }
        double scaled = r * 1e10;
        double frac = scaled - floor(scaled);
        if (frac > 0.4999 && frac < 0.5001) {
            return delegate_to_original(L);
        }
        double rounded = scaled >= 0.0 ? floor(scaled + 0.5) : -floor(-scaled + 0.5);
        lua_pushnumber(L, rounded / 1e10);
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_cos(lua_State *L)
{
    if (lua_type(L, 1) == LUA_TNUMBER) {
        double n = (double)lua_tonumber(L, 1);
        if (n != n) {
            n = 0.0;
        }
        double r = cos((3.14159265358979323846 * n) / 180.0);
        if (r != r) {
            lua_pushnumber(L, r);
            return 1;
        }
        double scaled = r * 1e10;
        double frac = scaled - floor(scaled);
        if (frac > 0.4999 && frac < 0.5001) {
            return delegate_to_original(L);
        }
        double rounded = scaled >= 0.0 ? floor(scaled + 0.5) : -floor(-scaled + 0.5);
        lua_pushnumber(L, rounded / 1e10);
        return 1;
    }
    return delegate_to_original(L);
}

static void wrap_helper(lua_State *L, int idx, const char *name, lua_CFunction fn)
{
    lua_getfield(L, idx, name);
    if (!lua_isfunction(L, -1)) {
        lua_pop(L, 1);
        return;
    }
    lua_pushcclosure(L, fn, 1);
    lua_setfield(L, idx, name);
}

static void wrap_helpers_table(lua_State *L, int idx)
{
    int top = lua_gettop(L);
    lua_getfield(L, idx, "to_number");
    int generated = 0;
    if (lua_isfunction(L, -1)) {
        lua_Debug ar;
        if (lua_getinfo(L, ">S", &ar) && ar.source != NULL &&
            strstr(ar.source, "helpers.lua") != NULL) {
            generated = 1;
        }
    } else {
        lua_pop(L, 1);
    }
    lua_settop(L, top);
    if (!generated) {
        return;
    }
    lua_getfield(L, idx, "nan_zero");
    generated = lua_isfunction(L, -1);
    lua_settop(L, top);
    if (!generated) {
        return;
    }
    wrap_helper(L, idx, "nan_zero", helper_nan_zero);
    wrap_helper(L, idx, "to_number", helper_to_number);
    wrap_helper(L, idx, "list_item", helper_list_item);
    wrap_helper(L, idx, "lt", helper_lt);
    wrap_helper(L, idx, "gt", helper_gt);
    wrap_helper(L, idx, "eq", helper_eq);
    wrap_helper(L, idx, "list_set", helper_list_set);
    wrap_helper(L, idx, "sin", helper_sin);
    wrap_helper(L, idx, "cos", helper_cos);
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
        wrap_helpers_table(L, 1);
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
