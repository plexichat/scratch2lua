#ifndef S2L_HOST_ENGINE_LUA54_INLINE_H
#define S2L_HOST_ENGINE_LUA54_INLINE_H

/* Inline forms of the Lua 5.4 C API calls the fast layer makes on every
 * generated helper call and variable write.  Lua and the backend are separate
 * translation units, so the public API wrappers (lua_type, lua_tonumberx,
 * lua_pushvalue, ...) are real wasm calls; these read the stack directly with
 * the vendored Lua internals instead.  Only compiled on the Lua 5.4 backend. */

#include "lstate.h"
#include "lobject.h"
#include "ltable.h"
#include "lvm.h"
#include "lgc.h"
#include "lstring.h"
#include "lfunc.h"

static inline TValue *s2l_l54_index2value(lua_State *L, int idx)
{
    CallInfo *ci = L->ci;
    if (idx > 0) {
        StkId o = ci->func.p + idx;
        if (o >= L->top.p) {
            return &G(L)->nilvalue;
        }
        return s2v(o);
    }
    if (idx > LUA_REGISTRYINDEX) {
        return s2v(L->top.p + idx);
    }
    if (idx == LUA_REGISTRYINDEX) {
        return &G(L)->l_registry;
    }
    idx = LUA_REGISTRYINDEX - idx;
    if (ttisCclosure(s2v(ci->func.p))) {
        CClosure *func = clCvalue(s2v(ci->func.p));
        return (idx <= func->nupvalues) ? &func->upvalue[idx - 1] : &G(L)->nilvalue;
    }
    return &G(L)->nilvalue;
}

static inline int s2l_l54_type(lua_State *L, int idx)
{
    const TValue *o = s2l_l54_index2value(L, idx);
    if (ttisnil(o) && o == &G(L)->nilvalue) {
        return LUA_TNONE;
    }
    return ttype(o);
}

static inline int s2l_l54_gettop(lua_State *L)
{
    return cast_int(L->top.p - (L->ci->func.p + 1));
}

static inline void s2l_l54_settop(lua_State *L, int idx)
{
    CallInfo *ci = L->ci;
    StkId func = ci->func.p;
    ptrdiff_t diff;
    if (idx >= 0) {
        diff = ((func + 1) + idx) - L->top.p;
        for (; diff > 0; diff--) {
            setnilvalue(s2v(L->top.p++));
        }
    } else {
        diff = idx + 1;
    }
    if (diff < 0) {
        StkId newtop = L->top.p + diff;
        if (L->tbclist.p >= newtop) {
            newtop = luaF_close(L, newtop, CLOSEKTOP, 0);
        }
        L->top.p = newtop;
    }
}

static inline void s2l_l54_pushvalue(lua_State *L, int idx)
{
    setobj2s(L, L->top.p, s2l_l54_index2value(L, idx));
    L->top.p++;
}

static inline lua_Number s2l_l54_tonumberx(lua_State *L, int idx, int *pisnum)
{
    lua_Number n = 0;
    const TValue *o = s2l_l54_index2value(L, idx);
    int isnum = tonumber(o, &n);
    if (pisnum != NULL) {
        *pisnum = isnum;
    }
    return n;
}

static inline int s2l_l54_isinteger(lua_State *L, int idx)
{
    return ttisinteger(s2l_l54_index2value(L, idx));
}

static inline int s2l_l54_toboolean(lua_State *L, int idx)
{
    return !l_isfalse(s2l_l54_index2value(L, idx));
}

static inline const char *s2l_l54_tolstring(lua_State *L, int idx, size_t *len)
{
    const TValue *o = s2l_l54_index2value(L, idx);
    if (ttisstring(o)) {
        if (len != NULL) {
            *len = tsslen(tsvalue(o));
        }
        return getstr(tsvalue(o));
    }
    return lua_tolstring(L, idx, len);
}

static inline void s2l_l54_pushnil(lua_State *L)
{
    setnilvalue(s2v(L->top.p));
    L->top.p++;
}

static inline void s2l_l54_pushnumber(lua_State *L, lua_Number n)
{
    setfltvalue(s2v(L->top.p), n);
    L->top.p++;
}

static inline void s2l_l54_pushinteger(lua_State *L, lua_Integer n)
{
    setivalue(s2v(L->top.p), n);
    L->top.p++;
}

static inline void s2l_l54_pushboolean(lua_State *L, int b)
{
    if (b) {
        setbtvalue(s2v(L->top.p));
    } else {
        setbfvalue(s2v(L->top.p));
    }
    L->top.p++;
}

static inline void s2l_l54_rawget(lua_State *L, int idx)
{
    const TValue *t = s2l_l54_index2value(L, idx);
    const TValue *val = luaH_get(hvalue(t), s2v(L->top.p - 1));
    L->top.p--;
    if (isempty(val)) {
        setnilvalue(s2v(L->top.p));
    } else {
        setobj2s(L, L->top.p, val);
    }
    L->top.p++;
}

static inline void s2l_l54_geti(lua_State *L, int idx, lua_Integer n)
{
    TValue *t = s2l_l54_index2value(L, idx);
    const TValue *slot;
    if (luaV_fastgeti(L, t, n, slot)) {
        setobj2s(L, L->top.p, slot);
    } else {
        TValue aux;
        setivalue(&aux, n);
        luaV_finishget(L, t, &aux, L->top.p, slot);
    }
    L->top.p++;
}

static inline void s2l_l54_settable(lua_State *L, int idx)
{
    TValue *t = s2l_l54_index2value(L, idx);
    const TValue *slot;
    if (luaV_fastget(L, t, s2v(L->top.p - 2), slot, luaH_get)) {
        luaV_finishfastset(L, t, slot, s2v(L->top.p - 1));
    } else {
        luaV_finishset(L, t, s2v(L->top.p - 2), s2v(L->top.p - 1), slot);
    }
    L->top.p -= 2;
}

static inline void s2l_l54_rawseti(lua_State *L, int idx, lua_Integer n)
{
    TValue *t = s2l_l54_index2value(L, idx);
    Table *table = hvalue(t);
    luaH_setint(L, table, n, s2v(L->top.p - 1));
    luaC_barrierback(L, obj2gco(table), s2v(L->top.p - 1));
    L->top.p--;
}

static inline lua_Unsigned s2l_l54_rawlen(lua_State *L, int idx)
{
    const TValue *o = s2l_l54_index2value(L, idx);
    switch (ttypetag(o)) {
    case LUA_VSHRSTR:
        return tsvalue(o)->shrlen;
    case LUA_VLNGSTR:
        return tsvalue(o)->u.lnglen;
    case LUA_VTABLE:
        return luaH_getn(hvalue(o));
    default:
        return 0;
    }
}

static inline const TValue *s2l_l54_table_get(Table *t, const TValue *key)
{
    if (ttisstring(key)) {
        return luaH_getstr(t, tsvalue(key));
    }
    return luaH_get(t, key);
}

static inline void s2l_l54_table_set(lua_State *L, Table *t, const TValue *key,
                                     const TValue *val)
{
    const TValue *slot = s2l_l54_table_get(t, key);
    TValue tmp;
    setobj(L, &tmp, val);
    luaH_finishset(L, t, key, slot, &tmp);
    invalidateTMcache(t);
    luaC_barrierback(L, obj2gco(t), &tmp);
}

static inline int s2l_l54_has_metatable(lua_State *L, int idx)
{
    const TValue *o = s2l_l54_index2value(L, idx);
    if (ttistable(o)) {
        return hvalue(o)->metatable != NULL;
    }
    return lua_getmetatable(L, idx);
}

#define lua_gettop(L) s2l_l54_gettop(L)
#define lua_settop(L, i) s2l_l54_settop((L), (i))
#define lua_pushvalue(L, i) s2l_l54_pushvalue((L), (i))
#define lua_type(L, i) s2l_l54_type((L), (i))
#define lua_tonumberx(L, i, p) s2l_l54_tonumberx((L), (i), (p))
#define lua_isinteger(L, i) s2l_l54_isinteger((L), (i))
#define lua_toboolean(L, i) s2l_l54_toboolean((L), (i))
#define lua_tolstring(L, i, l) s2l_l54_tolstring((L), (i), (l))
#define lua_pushnil(L) s2l_l54_pushnil(L)
#define lua_pushnumber(L, n) s2l_l54_pushnumber((L), (n))
#define lua_pushinteger(L, n) s2l_l54_pushinteger((L), (n))
#define lua_pushboolean(L, b) s2l_l54_pushboolean((L), (b))
#define lua_rawget(L, i) s2l_l54_rawget((L), (i))
#define lua_geti(L, i, n) s2l_l54_geti((L), (i), (n))
#define lua_settable(L, i) s2l_l54_settable((L), (i))
#define lua_rawseti(L, i, n) s2l_l54_rawseti((L), (i), (n))
#define lua_rawlen(L, i) s2l_l54_rawlen((L), (i))

#endif
