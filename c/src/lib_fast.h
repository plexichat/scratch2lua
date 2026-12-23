/* lib_fast.h - shared helpers for the native scratch fast paths. */
#ifndef S2L_LIB_FAST_H
#define S2L_LIB_FAST_H

#include "lua.h"

#include <math.h>
#include <string.h>

static inline int is_space_byte(unsigned char c) {
  return c == ' ' || (c >= 9 && c <= 13);
}

/* Parse a plain decimal integer ("3", "-12") without the general number
 * parser.  Returns 1 and stores the integer in *out when the whole string is
 * an optionally signed run of at most 18 digits. */
static inline int fast_parse_int_str(const char *p, size_t len, TValue *out) {
  if (len == 0 || len > 18) return 0;
  size_t i = 0;
  int neg = 0;
  if (p[0] == '-') {
    neg = 1;
    i = 1;
    if (len == 1) return 0;
  }
  uint64_t acc = 0;
  for (; i < len; i++) {
    unsigned char c = (unsigned char)p[i];
    if (c < '0' || c > '9') return 0;
    acc = acc * 10u + (uint64_t)(c - '0');
  }
  *out = tv_int(neg ? -(int64_t)acc : (int64_t)acc);
  return 1;
}

/* tonumber() for the scalar types Scratch uses.  Returns 1 and stores the
 * parsed number (integer or float) in *out when the value is numeric. */
static inline int fast_tonumber(TValue v, TValue *out) {
  if (v.tt == TV_INT || v.tt == TV_NUM) {
    *out = v;
    return 1;
  }
  if (v.tt == TV_STR) {
    TString *s = vstr(v);
    if (fast_parse_int_str(s->data, s->len, out)) return 1;
    return lua_str2num(s->data, s->len, out);
  }
  return 0;
}

static inline int is_nan(TValue v) {
  return v.tt == TV_NUM && v.u.n != v.u.n;
}

static inline double tv_double(TValue v) {
  return v.tt == TV_INT ? (double)v.u.i : v.u.n;
}

static inline TValue num_add(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT)
    return tv_int((int64_t)((uint64_t)a.u.i + (uint64_t)b.u.i));
  return tv_num(tv_double(a) + tv_double(b));
}

/* to_number(): tonumber() with js_number_raw's Infinity/boolean rules and
 * NaN mapped to 0. */
static inline TValue to_number_lua(TValue v) {
  TValue num;
  if (fast_tonumber(v, &num)) return is_nan(num) ? tv_int(0) : num;
  if (v.tt == TV_BOOL) return tv_int(v.u.b ? 1 : 0);
  if (v.tt == TV_STR) {
    TString *s = vstr(v);
    if (s->len > 0) {
      unsigned char first = (unsigned char)s->data[0];
      if ((first >= 48 && first <= 57) || first == 73 || first == 43 ||
          first == 45 || first == 46 || first == 32 ||
          (first >= 9 && first <= 13)) {
        size_t a = 0, b = s->len;
        while (a < b && is_space_byte((unsigned char)s->data[a])) a++;
        while (b > a && is_space_byte((unsigned char)s->data[b - 1])) b--;
        size_t tlen = b - a;
        if ((tlen == 8 && memcmp(s->data + a, "Infinity", 8) == 0) ||
            (tlen == 9 && memcmp(s->data + a, "+Infinity", 9) == 0))
          return tv_num(INFINITY);
        if (tlen == 9 && memcmp(s->data + a, "-Infinity", 9) == 0)
          return tv_num(-INFINITY);
      }
    }
  }
  return tv_int(0);
}

/* Evaluate a native scratch fast path (INTR_FAST_* in lua.h) whose result is
 * a pure function of its arguments. Returns 1 and stores the single result in
 * *out, or 0 when the call must take the ordinary C path (a fallback to the
 * Lua implementation). */
int fast_intrinsic_value(lua_State *L, CClosure *c, TValue *args, int nargs, TValue *out);

#endif
