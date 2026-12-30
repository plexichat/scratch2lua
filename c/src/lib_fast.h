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

/* Parse a JavaScript radix literal (0b/0o/0x) with optional surrounding
 * whitespace, no sign, and no whitespace inside the digits.  Returns 1 and
 * stores the value in *out when the whole trimmed string is a valid literal. */
static inline int fast_parse_radix_str(const char *p, size_t len, TValue *out) {
  size_t a = 0, b = len;
  while (a < b && is_space_byte((unsigned char)p[a])) a++;
  while (b > a && is_space_byte((unsigned char)p[b - 1])) b--;
  if (b - a < 3 || p[a] != '0') return 0;
  unsigned char kind = (unsigned char)p[a + 1];
  int base;
  if (kind == 'b' || kind == 'B') base = 2;
  else if (kind == 'o' || kind == 'O') base = 8;
  else if (kind == 'x' || kind == 'X') base = 16;
  else return 0;
  double value = 0;
  for (size_t i = a + 2; i < b; i++) {
    unsigned char c = (unsigned char)p[i];
    int digit;
    if (c >= '0' && c <= '9') digit = c - '0';
    else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
    else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
    else return 0;
    if (digit >= base) return 0;
    value = value * base + digit;
  }
  if (value >= -9223372036854775808.0 && value < 9223372036854775808.0) {
    int64_t i = (int64_t)value;
    if ((double)i == value) {
      *out = tv_int(i);
      return 1;
    }
  }
  *out = tv_num(value);
  return 1;
}

/* True when the trimmed string starts with a radix prefix (optionally after a
 * sign).  JavaScript rejects signed radix literals and hex floats, which Lua's
 * parser accepts, so fast_tonumber uses this to reject them. */
static inline int fast_has_radix_prefix(const char *p, size_t len) {
  size_t a = 0, b = len;
  while (a < b && is_space_byte((unsigned char)p[a])) a++;
  while (b > a && is_space_byte((unsigned char)p[b - 1])) b--;
  size_t i = a;
  if (i < b && (p[i] == '+' || p[i] == '-')) i++;
  if (i + 1 >= b || p[i] != '0') return 0;
  unsigned char kind = (unsigned char)p[i + 1];
  return kind == 'b' || kind == 'B' || kind == 'o' || kind == 'O' ||
         kind == 'x' || kind == 'X';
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
    if (fast_parse_radix_str(s->data, s->len, out)) return 1;
    if (fast_has_radix_prefix(s->data, s->len)) return 0;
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

/* Exact numeric ordering helpers matching the Lua implementation's results
 * (int/float conversions are compared without rounding the integer). */
static inline int fast_cmp_int_float(int64_t i, double f, int *eq) {
  *eq = 0;
  if (isnan(f)) return 0;
  if (f >= 9223372036854775808.0) return -1;
  if (f < -9223372036854775808.0) return 1;
  int64_t fi = (int64_t)f;
  if (i < fi) return -1;
  if (i > fi) return 1;
  double di = (double)i;
  if (di < f) return -1;
  if (di > f) return 1;
  *eq = 1;
  return 0;
}

static inline int fast_num_lt(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i < b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n < b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return fast_cmp_int_float(a.u.i, b.u.n, &eq) < 0;
  }
  int eq;
  return fast_cmp_int_float(b.u.i, a.u.n, &eq) > 0;
}

static inline int fast_num_le(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i <= b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n <= b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return fast_cmp_int_float(a.u.i, b.u.n, &eq) <= 0;
  }
  int eq;
  return fast_cmp_int_float(b.u.i, a.u.n, &eq) >= 0;
}

static inline int fast_num_eq(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i == b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n == b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    fast_cmp_int_float(a.u.i, b.u.n, &eq);
    return eq;
  }
  int eq;
  fast_cmp_int_float(b.u.i, a.u.n, &eq);
  return eq;
}

/* S.num: Scratch's numeric coercion. */
static inline TValue fast_num_value(TValue v) {
  if (v.tt == TV_INT) return v;
  if (v.tt == TV_NUM) return v.u.n != v.u.n ? tv_int(0) : v;
  if (v.tt == TV_BOOL) return tv_int(v.u.b ? 1 : 0);
  if (v.tt == TV_STR) {
    TString *s = vstr(v);
    TValue num;
    if (fast_tonumber(v, &num)) return is_nan(num) ? tv_int(0) : num;
    if (s->len == 0) return tv_int(0);
    unsigned char first = (unsigned char)s->data[0];
    if (!((first >= 48 && first <= 57) || first == 73 || first == 43 ||
          first == 45 || first == 46 || first == 32 ||
          (first >= 9 && first <= 13)))
      return tv_int(0);
    size_t a = 0, b = s->len;
    while (a < b && is_space_byte((unsigned char)s->data[a])) a++;
    while (b > a && is_space_byte((unsigned char)s->data[b - 1])) b--;
    size_t tlen = b - a;
    if (tlen == 0) return tv_int(0);
    if ((tlen == 8 && memcmp(s->data + a, "Infinity", 8) == 0) ||
        (tlen == 9 && memcmp(s->data + a, "+Infinity", 9) == 0))
      return tv_num(INFINITY);
    if (tlen == 9 && memcmp(s->data + a, "-Infinity", 9) == 0)
      return tv_num(-INFINITY);
    return tv_int(0);
  }
  return tv_int(0);
}

/* floor()/ceil() of a numeric TValue, keeping integer results as TV_INT.
 * In-range doubles convert through a truncating cast and a one-step fixup,
 * which avoids a libm call on the common fractional operands. */
static inline TValue fast_floor_value(TValue num) {
  if (num.tt == TV_INT) return num;
  double d = num.u.n;
  if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
    int64_t i = (int64_t)d;
    if ((double)i > d) i--;
    return tv_int(i);
  }
  return tv_num(floor(d));
}

static inline TValue fast_ceil_value(TValue num) {
  if (num.tt == TV_INT) return num;
  double d = num.u.n;
  if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
    int64_t i = (int64_t)d;
    if ((double)i < d) i++;
    return tv_int(i);
  }
  return tv_num(ceil(d));
}

/* S.bool */
static inline int fast_bool_value(TValue v) {
  switch (v.tt) {
    case TV_BOOL:
      return v.u.b;
    case TV_STR: {
      TString *s = vstr(v);
      if (s->len == 0) return 0;
      if (s->len == 1 && s->data[0] == '0') return 0;
      if (s->len == 5 && (s->data[0] == 'f' || s->data[0] == 'F') &&
          (s->data[1] == 'a' || s->data[1] == 'A') &&
          (s->data[2] == 'l' || s->data[2] == 'L') &&
          (s->data[3] == 's' || s->data[3] == 'S') &&
          (s->data[4] == 'e' || s->data[4] == 'E'))
        return 0;
      return 1;
    }
    case TV_INT:
      return v.u.i != 0;
    case TV_NUM:
      return v.u.n != 0 && v.u.n == v.u.n;
    case TV_NIL:
      return 0;
    default:
      return 1;
  }
}

/* Comparison helper: kind 0 eq, 1 lt, 2 gt, 3 le, 4 ge. Returns 1 and stores
 * the boolean result in *out, or 0 when the operands need the Lua fallback
 * (non-numeric values other than an eq match). */
static inline int fast_cmp_value(TValue a, TValue b, int kind, TValue *out) {
  TValue na, nb;
  if (fast_tonumber(a, &na) && fast_tonumber(b, &nb) &&
      !is_nan(na) && !is_nan(nb)) {
    int res;
    switch (kind) {
      case 0: res = fast_num_eq(na, nb); break;
      case 1: res = fast_num_lt(na, nb); break;
      case 2: res = fast_num_lt(nb, na); break;
      case 3: res = fast_num_le(na, nb); break;
      default: res = fast_num_le(nb, na); break;
    }
    *out = tv_bool(res);
    return 1;
  }
  if (kind == 0 && raw_equal(a, b)) {
    *out = tv_bool(1);
    return 1;
  }
  return 0;
}

/* Evaluate a plain builtin intrinsic (INTR_TONUMBER .. INTR_ABS and the
 * INTR_SQRT/INTR_SIN/INTR_COS/INTR_TAN group) without entering the C call
 * machinery. Returns 1 and stores the result in *out (*nres is 0 or 1), or 0
 * when the call must take the ordinary C path. */
SLC_INLINE int fast_builtin_value(lua_State *L, int id, TValue *args, int nargs,
                                  TValue *out, int *nres) {
  *nres = 1;
  switch (id) {
    case INTR_TYPE: {
      if (nargs != 1) return 0;
      TValue a = args[0];
      int tt = a.tt;
      int slot = tt <= TV_USERDATA ? tt : 10;
      TString *name = L->vm->type_names[slot];
      if (name == NULL) {
        name = ts_newz(L->vm, v_typename(a));
        L->vm->type_names[slot] = name;
      }
      *out = tv_str(name);
      return 1;
    }
    case INTR_FLOOR:
    case INTR_CEIL: {
      if (nargs != 1) return 0;
      TValue a = args[0];
      if (a.tt != TV_INT && a.tt != TV_NUM) return 0;
      *out = id == INTR_FLOOR ? fast_floor_value(a) : fast_ceil_value(a);
      return 1;
    }
    case INTR_ABS: {
      if (nargs != 1) return 0;
      TValue a = args[0];
      if (a.tt == TV_INT) {
        int64_t i = a.u.i;
        if (i < 0) i = (int64_t)((uint64_t)0 - (uint64_t)i);
        *out = tv_int(i);
        return 1;
      }
      if (a.tt == TV_NUM) {
        *out = tv_num(fabs(a.u.n));
        return 1;
      }
      return 0;
    }
    case INTR_TONUMBER: {
      if (nargs == 0) {
        *out = tv_nil();
        return 1;
      }
      if (nargs != 1) return 0;
      TValue a = args[0];
      if (a.tt == TV_INT || a.tt == TV_NUM) {
        *out = a;
        return 1;
      }
      if (a.tt == TV_NIL) {
        *out = tv_nil();
        return 1;
      }
      if (a.tt == TV_STR) {
        if (lua_str2num(vstr(a)->data, vstr(a)->len, out)) return 1;
        *nres = 0;
        return 1;
      }
      *nres = 0;
      return 1;
    }
    case INTR_SQRT:
    case INTR_SIN:
    case INTR_COS:
    case INTR_TAN: {
      if (nargs != 1) return 0;
      TValue a = args[0];
      double d;
      if (a.tt == TV_NUM) d = a.u.n;
      else if (a.tt == TV_INT) d = (double)a.u.i;
      else return 0;
      double r;
      if (id == INTR_SQRT) r = sqrt(d);
      else if (id == INTR_SIN) r = sin(d);
      else if (id == INTR_COS) r = cos(d);
      else r = tan(d);
      *out = tv_num(r);
      return 1;
    }
    default:
      return 0;
  }
}

/* decimal_number()'s string branch: strings that start with a digit and are
 * not a JavaScript radix literal parse through tonumber(). */
SLC_INLINE int fast_decimal_str(TValue v, TValue *out) {
  if (v.tt != TV_STR) return 0;
  TString *s = vstr(v);
  if (s->len == 0) return 0;
  unsigned char first = (unsigned char)s->data[0];
  if (first < '0' || first > '9') return 0;
  if (s->data[0] == '0' && s->len >= 2) {
    unsigned char second = (unsigned char)s->data[1];
    if (second == 'b' || second == 'B' || second == 'o' || second == 'O' ||
        second == 'x' || second == 'X')
      return 0;
  }
  return lua_str2num(s->data, s->len, out);
}

/* The pure Lua helper replacements patched over helpers.lua by FAST.helpers.
 * Returns 1 and stores the result, or 0 to fall back to the Lua function. */
SLC_INLINE int fast_helper_value(int id, TValue v, TValue b, int nargs, TValue *out) {
  if (id == INTR_FAST_NAN_ZERO) {
    *out = is_nan(v) ? tv_int(0) : v;
    return 1;
  }
  if (id == INTR_FAST_TO_NUMBER) {
    if (nargs != 1) return 0;
    if (v.tt == TV_INT || v.tt == TV_NUM) {
      *out = is_nan(v) ? tv_int(0) : v;
      return 1;
    }
    return 0;
  }
  if (id == INTR_FAST_EQ) {
    if (nargs < 2) return 0;
    if ((v.tt == TV_INT || v.tt == TV_NUM) && (b.tt == TV_INT || b.tt == TV_NUM)) {
      *out = tv_bool(fast_num_eq(v, b) || (is_nan(v) && is_nan(b)));
      return 1;
    }
    if (raw_equal(v, b)) { *out = tv_bool(1); return 1; }
    if ((v.tt == TV_INT || v.tt == TV_NUM) && b.tt == TV_STR) {
      TValue nb;
      if (fast_decimal_str(b, &nb)) { *out = tv_bool(fast_num_eq(v, nb)); return 1; }
      return 0;
    }
    if (v.tt == TV_STR && (b.tt == TV_INT || b.tt == TV_NUM)) {
      TValue na;
      if (fast_decimal_str(v, &na)) { *out = tv_bool(fast_num_eq(na, b)); return 1; }
      return 0;
    }
    if (v.tt == TV_STR && b.tt == TV_STR) {
      TString *sa = vstr(v), *sb = vstr(b);
      if (sb->len == 0) { *out = tv_bool(sa->len == 0); return 1; }
      if (sa->len == 0) { *out = tv_bool(0); return 1; }
      TValue na, nb;
      if (fast_decimal_str(v, &na) && fast_decimal_str(b, &nb)) {
        *out = tv_bool(fast_num_eq(na, nb));
        return 1;
      }
      return 0;
    }
    if (v.tt == TV_NIL || b.tt == TV_NIL) {
      if (b.tt == TV_NIL)
        *out = tv_bool(v.tt == TV_NIL || (v.tt == TV_STR && vstr(v)->len == 0));
      else
        *out = tv_bool(b.tt == TV_STR && vstr(b)->len == 0);
      return 1;
    }
    if ((v.tt == TV_STR && vstr(v)->len == 0) ||
        (b.tt == TV_STR && vstr(b)->len == 0)) {
      *out = tv_bool(0);
      return 1;
    }
    return 0;
  }
  if (id == INTR_FAST_GT_NUM || id == INTR_FAST_GT) {
    if (nargs < 2) return 0;
    if ((v.tt == TV_INT || v.tt == TV_NUM) && (b.tt == TV_INT || b.tt == TV_NUM)) {
      *out = tv_bool(is_nan(v) ? !is_nan(b) : fast_num_lt(b, v));
      return 1;
    }
    if (v.tt == TV_INT || v.tt == TV_NUM) {
      if (b.tt == TV_NIL) { *out = tv_bool(1); return 1; }
      if (b.tt == TV_STR) {
        TString *sb = vstr(b);
        if (sb->len == 0) { *out = tv_bool(1); return 1; }
        TValue nb;
        if (fast_decimal_str(b, &nb)) {
          *out = tv_bool(is_nan(v) || fast_num_lt(nb, v));
          return 1;
        }
      }
    }
    return 0;
  }
  if (id == INTR_FAST_LT) {
    if (nargs < 2) return 0;
    if ((v.tt == TV_INT || v.tt == TV_NUM) && (b.tt == TV_INT || b.tt == TV_NUM)) {
      *out = tv_bool(is_nan(b) ? !is_nan(v) : fast_num_lt(v, b));
      return 1;
    }
    if (v.tt == TV_INT || v.tt == TV_NUM) {
      if (b.tt == TV_NIL) { *out = tv_bool(0); return 1; }
      if (b.tt == TV_STR) {
        TString *sb = vstr(b);
        if (sb->len == 0) { *out = tv_bool(0); return 1; }
        TValue nb;
        if (fast_decimal_str(b, &nb)) {
          *out = tv_bool(fast_num_lt(v, nb));
          return 1;
        }
      }
    }
    return 0;
  }
  return 0;
}

/* Evaluate a native scratch fast path (INTR_FAST_* in lua.h) whose result is
 * a pure function of its arguments. Returns 1 and stores the single result in
 * *out, or 0 when the call must take the ordinary C path (a fallback to the
 * Lua implementation). */
int fast_intrinsic_value(lua_State *L, CClosure *c, TValue *args, int nargs, TValue *out);

#endif
