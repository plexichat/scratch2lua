/* C fast paths for the generated helpers.lua functions of the stock Lua 5.4
 * backend.  Each helper handles its common numeric/string cases directly and
 * delegates everything else to the original Lua function (the closure's
 * upvalue). */

#include "host_engine_lua54.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

#if LUA_VERSION_NUM >= 504

#include "host_engine_lua54_inline.h"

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

/* Formats a number the way helpers.lua number_string does for the integer
 * cases (|v| < 1e16), returning 1 when it pushed the string. */
static int push_number_string(lua_State *L, double v)
{
    if (v != v) {
        lua_pushliteral(L, "NaN");
        return 1;
    }
    if (v == (double)INFINITY) {
        lua_pushliteral(L, "Infinity");
        return 1;
    }
    if (v == -(double)INFINITY) {
        lua_pushliteral(L, "-Infinity");
        return 1;
    }
    if (v == 0.0) {
        lua_pushliteral(L, "0");
        return 1;
    }
    double magnitude = v < 0.0 ? -v : v;
    if (magnitude < 1e16 && magnitude == floor(magnitude)) {
        char buf[32];
        int n = snprintf(buf, sizeof(buf), "%lld", (long long)v);
        lua_pushlstring(L, buf, (size_t)n);
        return 1;
    }
    return 0;
}

static int helper_nan_zero(lua_State *L)
{
    const TValue *o = s2l_l54_index2value(L, 1);
    if (ttisnumber(o)) {
        double v = nvalue(o);
        if (v != v) {
            lua_pushnumber(L, 0.0);
            return 1;
        }
        lua_pushvalue(L, 1);
        return 1;
    }
    if (s2l_l54_gettop(L) < 1) {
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
    if (s2l_l54_gettop(L) >= 2) {
        const TValue *o1 = s2l_l54_index2value(L, 1);
        const TValue *o2 = s2l_l54_index2value(L, 2);
        if (ttisnumber(o1) && ttisnumber(o2)) {
            double a = nvalue(o1);
            double b = nvalue(o2);
            lua_pushboolean(L, b != b ? a == a : a < b);
            return 1;
        }
    }
    return delegate_to_original(L);
}

static int helper_gt(lua_State *L)
{
    if (s2l_l54_gettop(L) >= 2) {
        const TValue *o1 = s2l_l54_index2value(L, 1);
        const TValue *o2 = s2l_l54_index2value(L, 2);
        if (ttisnumber(o1) && ttisnumber(o2)) {
            double a = nvalue(o1);
            double b = nvalue(o2);
            lua_pushboolean(L, a != a ? b == b : a > b);
            return 1;
        }
    }
    return delegate_to_original(L);
}

static int helper_eq(lua_State *L)
{
    if (s2l_l54_gettop(L) >= 2) {
        const TValue *o1 = s2l_l54_index2value(L, 1);
        const TValue *o2 = s2l_l54_index2value(L, 2);
        if (ttisnumber(o1) && ttisnumber(o2)) {
            double a = nvalue(o1);
            double b = nvalue(o2);
            lua_pushboolean(L, a == b || (a != a && b != b));
            return 1;
        }
        if (ttisstring(o1) && ttisstring(o2)) {
            TString *a = tsvalue(o1);
            TString *b = tsvalue(o2);
            if (a == b) {
                lua_pushboolean(L, 1);
                return 1;
            }
            size_t la = tsslen(a);
            size_t lb = tsslen(b);
            if (la == lb && memcmp(getstr(a), getstr(b), la) == 0) {
                lua_pushboolean(L, 1);
                return 1;
            }
        } else if (ttisnil(o1) && ttisnil(o2)) {
            lua_pushboolean(L, 1);
            return 1;
        } else if (ttisboolean(o1) && ttisboolean(o2)) {
            if (ttistrue(o1) == ttistrue(o2)) {
                lua_pushboolean(L, 1);
                return 1;
            }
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
            if (s2l_l54_has_metatable(L, 1)) {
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

static int helper_to_string(lua_State *L)
{
    if (lua_gettop(L) >= 1) {
        int t = lua_type(L, 1);
        if (t == LUA_TSTRING) {
            lua_pushvalue(L, 1);
            return 1;
        }
        if (t == LUA_TBOOLEAN) {
            if (lua_toboolean(L, 1)) {
                lua_pushliteral(L, "true");
            } else {
                lua_pushliteral(L, "false");
            }
            return 1;
        }
        if (t == LUA_TNIL) {
            lua_pushliteral(L, "null");
            return 1;
        }
        if (t == LUA_TNUMBER) {
            if (push_number_string(L, (double)lua_tonumber(L, 1))) {
                return 1;
            }
        }
    }
    return delegate_to_original(L);
}

static int helper_join(lua_State *L)
{
    if (lua_gettop(L) >= 2) {
        int t1 = lua_type(L, 1);
        int t2 = lua_type(L, 2);
        if ((t1 == LUA_TSTRING || t1 == LUA_TNUMBER) &&
            (t2 == LUA_TSTRING || t2 == LUA_TNUMBER)) {
            int top = lua_gettop(L);
            int ok = 1;
            if (t1 == LUA_TSTRING) {
                lua_pushvalue(L, 1);
            } else if (!push_number_string(L, (double)lua_tonumber(L, 1))) {
                ok = 0;
            }
            if (ok) {
                if (t2 == LUA_TSTRING) {
                    lua_pushvalue(L, 2);
                } else if (!push_number_string(L, (double)lua_tonumber(L, 2))) {
                    ok = 0;
                }
            }
            if (ok) {
                lua_concat(L, 2);
                return 1;
            }
            lua_settop(L, top);
        }
    }
    return delegate_to_original(L);
}

static int helper_letter_of(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TNUMBER && lua_type(L, 2) == LUA_TSTRING) {
        double index = (double)lua_tonumber(L, 1);
        if (index >= 1.0 && index < 9007199254740992.0) {
            double position = floor(index);
            size_t len = 0;
            const char *text = lua_tolstring(L, 2, &len);
            if (position <= (double)len) {
                if (len == 1) {
                    lua_pushvalue(L, 2);
                } else {
                    lua_pushlstring(L, text + (size_t)position - 1, 1);
                }
                return 1;
            }
        }
        lua_pushliteral(L, "");
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_length(lua_State *L)
{
    if (lua_gettop(L) >= 1 && lua_type(L, 1) == LUA_TSTRING) {
        size_t len = 0;
        lua_tolstring(L, 1, &len);
        lua_pushinteger(L, (lua_Integer)len);
        return 1;
    }
    return delegate_to_original(L);
}

static int ascii_lower_byte(unsigned char c)
{
    return (c >= 'A' && c <= 'Z') ? (int)(c + 32) : (int)c;
}

static int helper_contains(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TSTRING && lua_type(L, 2) == LUA_TSTRING) {
        size_t nlen = 0;
        size_t hlen = 0;
        const unsigned char *text = (const unsigned char *)lua_tolstring(L, 1, &nlen);
        const unsigned char *needle = (const unsigned char *)lua_tolstring(L, 2, &hlen);
        int ascii = 1;
        for (size_t i = 0; i < nlen; i++) {
            if (text[i] >= 0x80) {
                ascii = 0;
                break;
            }
        }
        if (ascii) {
            for (size_t i = 0; i < hlen; i++) {
                if (needle[i] >= 0x80) {
                    ascii = 0;
                    break;
                }
            }
        }
        if (ascii) {
            if (hlen == 0 || (nlen == hlen && memcmp(text, needle, nlen) == 0)) {
                lua_pushboolean(L, 1);
                return 1;
            }
            if (hlen > nlen) {
                lua_pushboolean(L, 0);
                return 1;
            }
            for (size_t i = 0; i + hlen <= nlen; i++) {
                size_t j = 0;
                while (j < hlen && ascii_lower_byte(text[i + j]) == ascii_lower_byte(needle[j])) {
                    j++;
                }
                if (j == hlen) {
                    lua_pushboolean(L, 1);
                    return 1;
                }
            }
            lua_pushboolean(L, 0);
            return 1;
        }
    }
    return delegate_to_original(L);
}

static int helper_tan(lua_State *L)
{
    if (lua_gettop(L) >= 1 && lua_type(L, 1) == LUA_TNUMBER) {
        double n = (double)lua_tonumber(L, 1);
        if (n != n) {
            n = 0.0;
        }
        double angle = fmod(n, 360.0);
        if (angle == 90.0 || angle == -270.0) {
            lua_pushnumber(L, (double)INFINITY);
            return 1;
        }
        if (angle == -90.0 || angle == 270.0) {
            lua_pushnumber(L, -(double)INFINITY);
            return 1;
        }
        double r = tan((3.14159265358979323846 * angle) / 180.0);
        if (r != r) {
            lua_pushnumber(L, r);
            return 1;
        }
        if (r >= 100000.0 || r <= -100000.0) {
            return delegate_to_original(L);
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

static int helper_asin(lua_State *L)
{
    if (lua_gettop(L) >= 1 && lua_type(L, 1) == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 1);
        if (v != v) {
            v = 0.0;
        }
        lua_pushnumber(L, asin(v) * 180.0 / 3.14159265358979323846);
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_acos(lua_State *L)
{
    if (lua_gettop(L) >= 1 && lua_type(L, 1) == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 1);
        if (v != v) {
            v = 0.0;
        }
        lua_pushnumber(L, acos(v) * 180.0 / 3.14159265358979323846);
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_atan(lua_State *L)
{
    if (lua_gettop(L) >= 1 && lua_type(L, 1) == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 1);
        if (v != v) {
            v = 0.0;
        }
        lua_pushnumber(L, atan(v) * 180.0 / 3.14159265358979323846);
        return 1;
    }
    return delegate_to_original(L);
}

static int helper_gt_num(lua_State *L)
{
    if (lua_gettop(L) >= 2 && lua_type(L, 1) == LUA_TNUMBER) {
        double a = (double)lua_tonumber(L, 1);
        int tb = lua_type(L, 2);
        if (tb == LUA_TNUMBER) {
            double b = (double)lua_tonumber(L, 2);
            lua_pushboolean(L, a != a ? b == b : a > b);
            return 1;
        }
        if (tb == LUA_TNIL) {
            lua_pushboolean(L, 1);
            return 1;
        }
        if (tb == LUA_TSTRING) {
            size_t len = 0;
            const char *s = lua_tolstring(L, 2, &len);
            if (len == 0) {
                lua_pushboolean(L, 1);
                return 1;
            }
            unsigned char f = (unsigned char)s[0];
            if (f >= '0' && f <= '9') {
                int radix = f == '0' && len > 1 &&
                    (s[1] == 'b' || s[1] == 'B' || s[1] == 'o' || s[1] == 'O' ||
                     s[1] == 'x' || s[1] == 'X');
                if (!radix) {
                    size_t sz = lua_stringtonumber(L, s);
                    if (sz == len + 1) {
                        double nb = (double)lua_tonumber(L, -1);
                        lua_pop(L, 1);
                        lua_pushboolean(L, a != a ? 1 : a > nb);
                        return 1;
                    }
                    if (sz != 0) {
                        lua_pop(L, 1);
                    }
                }
            }
        }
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

void s2l_l54_wrap_helpers(lua_State *L, int idx)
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
    wrap_helper(L, idx, "to_string", helper_to_string);
    wrap_helper(L, idx, "join", helper_join);
    wrap_helper(L, idx, "letter_of", helper_letter_of);
    wrap_helper(L, idx, "length", helper_length);
    wrap_helper(L, idx, "contains", helper_contains);
    wrap_helper(L, idx, "tan", helper_tan);
    wrap_helper(L, idx, "asin", helper_asin);
    wrap_helper(L, idx, "acos", helper_acos);
    wrap_helper(L, idx, "atan", helper_atan);
    wrap_helper(L, idx, "gt_num", helper_gt_num);
}

#endif /* LUA_VERSION_NUM >= 504 */
