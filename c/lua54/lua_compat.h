#ifndef S2L_LUA_COMPAT_H
#define S2L_LUA_COMPAT_H

/* Small C API compatibility layer so the backend compiles against both stock
 * Lua 5.4 and LuaJIT 2.1 (which reports LUA_VERSION_NUM 501 and omits the
 * Lua 5.2/5.3 convenience functions). */

#include "lua.h"

#ifndef LUA_OK
#define LUA_OK 0
#endif

#if LUA_VERSION_NUM < 502

static inline int lua_absindex(lua_State *L, int idx)
{
    return (idx > 0 || idx <= LUA_REGISTRYINDEX) ? idx : lua_gettop(L) + idx + 1;
}

static inline size_t lua_rawlen(lua_State *L, int idx)
{
    return lua_objlen(L, idx);
}

static inline int lua_geti(lua_State *L, int idx, lua_Integer n)
{
    lua_pushinteger(L, n);
    lua_gettable(L, idx);
    return lua_type(L, -1);
}

static inline void lua_seti(lua_State *L, int idx, lua_Integer n)
{
    lua_pushinteger(L, n);
    lua_insert(L, -2);
    lua_settable(L, idx);
}

#endif

#endif
