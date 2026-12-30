/* lib_fast.c - native fast paths for the scratch stdlib hot helpers.
 *
 * The stdlib is plain Lua and runs unchanged on stock Lua 5.4.  When it runs
 * on this engine, lua_open_base installs a `__s2l_fast` table of C closures
 * and scratch.lua binds them over the Lua implementations.  The C versions
 * must produce exactly the same values as the Lua ones: the trace oracle
 * compares frames byte for byte.
 */
#include "lib_fast.h"

#include <stdio.h>

static int fast_num(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  lua_ts_push(L, fast_num_value(v));
  return 1;
}

/* S.round */
static int fast_round(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  TValue num;
  if (!fast_tonumber(v, &num)) {
    num = fast_num_value(v);
  } else if (is_nan(num)) {
    num = tv_int(0);
  }
  double d = tv_double(num);
  if (isinf(d)) {
    lua_ts_push(L, tv_num(d));
    return 1;
  }
  double r = floor(d + 0.5);
  if (r >= -9223372036854775808.0 && r < 9223372036854775808.0) {
    int64_t i = (int64_t)r;
    if ((double)i == r) {
      lua_ts_push(L, tv_int(i));
      return 1;
    }
  }
  lua_ts_push(L, tv_num(r));
  return 1;
}

/* Scratch's toFixed(10) rounding used by sin/cos/tan. */
static TValue fast_format_to_number(double value) {
  char buf[64];
  int n = snprintf(buf, sizeof(buf), "%.10f", value);
  if (n <= 0 || (size_t)n >= sizeof(buf)) return tv_num(value);
  TValue out;
  if (lua_str2num(buf, (size_t)n, &out)) return tv_num(tv_double(out));
  return tv_num(value);
}

static TValue fast_to_fixed_10(double value) {
  if (isnan(value)) return tv_num(value);
  if (isinf(value)) return tv_num(value);
  if (value >= 100000.0 || value <= -100000.0)
    return fast_format_to_number(value);
  double scaled = value * 1e10;
  double frac = scaled - floor(scaled);
  if (frac > 0.4999 && frac < 0.5001)
    return fast_format_to_number(value);
  double rounded;
  if (scaled >= 0) rounded = floor(scaled + 0.5);
  else rounded = -floor(-scaled + 0.5);
  return tv_num(rounded / 1e10);
}

static double fast_angle_number(TValue v) {
  TValue num;
  if (fast_tonumber(v, &num)) {
    if (is_nan(num)) return 0.0;
    return tv_double(num);
  }
  return tv_double(to_number_lua(v));
}

#define FAST_PI 3.14159265358979323846

static int fast_sin(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  double angle = fast_angle_number(v);
  lua_ts_push(L, fast_to_fixed_10(sin((FAST_PI * angle) / 180.0)));
  return 1;
}

static int fast_cos(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  double angle = fast_angle_number(v);
  lua_ts_push(L, fast_to_fixed_10(cos((FAST_PI * angle) / 180.0)));
  return 1;
}

static int fast_tan(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  double number = fast_angle_number(v);
  double angle = fmod(number, 360.0);
  if (angle == 90.0 || angle == -270.0) {
    lua_ts_push(L, tv_num(INFINITY));
    return 1;
  }
  if (angle == -90.0 || angle == 270.0) {
    lua_ts_push(L, tv_num(-INFINITY));
    return 1;
  }
  lua_ts_push(L, fast_to_fixed_10(tan((FAST_PI * angle) / 180.0)));
  return 1;
}

static int fast_abs(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  TValue num = to_number_lua(v);
  if (num.tt == TV_INT) {
    int64_t i = num.u.i;
    if (i < 0) i = (int64_t)(0 - (uint64_t)i);
    lua_ts_push(L, tv_int(i));
  } else {
    lua_ts_push(L, tv_num(fabs(num.u.n)));
  }
  return 1;
}

static int fast_floor(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  lua_ts_push(L, fast_floor_value(to_number_lua(v)));
  return 1;
}

static int fast_ceil(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  lua_ts_push(L, fast_ceil_value(to_number_lua(v)));
  return 1;
}

static int fast_sqrt(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  double d = tv_double(to_number_lua(v));
  lua_ts_push(L, tv_num(sqrt(d)));
  return 1;
}

static int fast_bool(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  lua_ts_push(L, tv_bool(fast_bool_value(v)));
  return 1;
}

/* Comparison helpers: kind 0 eq, 1 lt, 2 gt, 3 le, 4 ge.  Upvalue 0 is the
 * kind, upvalue 1 the Lua implementation used for non-numeric operands. */
static int fast_cmp(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  int kind = (int)c->up[0].u.i;
  TValue a = nargs > 0 ? args[0] : tv_nil();
  TValue b = nargs > 1 ? args[1] : tv_nil();
  TValue res;
  if (fast_cmp_value(a, b, kind, &res)) {
    lua_ts_push(L, res);
    return 1;
  }
  TValue fb = c->up[1];
  int base = L->tstop;
  lua_ts_reserve(L, 2);
  L->ts[base] = a;
  L->ts[base + 1] = b;
  L->tstop = base + 2;
  lua_call_at(L, fb, base, 2);
  res = L->tstop > base ? L->ts[base] : tv_nil();
  L->tstop = base;
  lua_ts_push(L, res);
  return 1;
}

static int fast_cmp_factory(lua_State *L, TValue *args, int nargs) {
  const char *name = nargs > 0 && args[0].tt == TV_STR ? vstr(args[0])->data : "";
  int kind = 0;
  if (strcmp(name, "lt") == 0) kind = 1;
  else if (strcmp(name, "gt") == 0) kind = 2;
  else if (strcmp(name, "le") == 0) kind = 3;
  else if (strcmp(name, "ge") == 0) kind = 4;
  CClosure *c = lua_new_cclosure(L->vm, fast_cmp, name, 2);
  c->up[0] = tv_int(kind);
  c->up[1] = nargs > 1 ? args[1] : tv_nil();
  c->intrinsic = INTR_FAST_CMP;
  c->fastcall = 1;
  lua_ts_push(L, tv_cclosure(c));
  return 1;
}

static int fast_nan_zero_fn(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  lua_ts_push(L, is_nan(v) ? tv_int(0) : v);
  return 1;
}

static int fast_helper_fallback(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  TValue fb = c->up[0];
  int base = L->tstop;
  lua_ts_reserve(L, nargs);
  for (int i = 0; i < nargs; i++) L->ts[base + i] = args[i];
  L->tstop = base + nargs;
  lua_call_at(L, fb, base, nargs);
  TValue res = L->tstop > base ? L->ts[base] : tv_nil();
  L->tstop = base;
  lua_ts_push(L, res);
  return 1;
}

static void fast_patch_helper(lua_State *L, Table *t, const char *name, int id, CFunc fn) {
  TValue orig = table_getstr(L->vm, t, name);
  if (!ttisfunction(orig) || ttisCclosure(orig)) return;
  CClosure *c = lua_new_cclosure(L->vm, fn, name, 1);
  c->up[0] = orig;
  c->intrinsic = (uint8_t)id;
  c->fastcall = 1;
  table_setstr(L->vm, t, name, tv_cclosure(c));
}

static int fast_helpers(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1 || args[0].tt != TV_TABLE) return 0;
  Table *t = vtable(args[0]);
  fast_patch_helper(L, t, "nan_zero", INTR_FAST_NAN_ZERO, fast_nan_zero_fn);
  fast_patch_helper(L, t, "to_number", INTR_FAST_TO_NUMBER, fast_helper_fallback);
  fast_patch_helper(L, t, "eq", INTR_FAST_EQ, fast_helper_fallback);
  fast_patch_helper(L, t, "gt_num", INTR_FAST_GT_NUM, fast_helper_fallback);
  fast_patch_helper(L, t, "gt", INTR_FAST_GT, fast_helper_fallback);
  fast_patch_helper(L, t, "lt", INTR_FAST_LT, fast_helper_fallback);
  return 0;
}

int fast_intrinsic_value(lua_State *L, CClosure *c, TValue *args, int nargs, TValue *out) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  if (c->intrinsic >= INTR_FAST_NAN_ZERO)
    return fast_helper_value(c->intrinsic, v, nargs > 1 ? args[1] : tv_nil(), nargs, out);
  switch (c->intrinsic) {
    case INTR_FAST_NUM:
      *out = fast_num_value(v);
      return 1;
    case INTR_FAST_ROUND: {
      TValue num;
      if (!fast_tonumber(v, &num)) num = fast_num_value(v);
      else if (is_nan(num)) num = tv_int(0);
      double d = tv_double(num);
      if (isinf(d)) { *out = tv_num(d); return 1; }
      double r = floor(d + 0.5);
      if (r >= -9223372036854775808.0 && r < 9223372036854775808.0) {
        int64_t i = (int64_t)r;
        if ((double)i == r) { *out = tv_int(i); return 1; }
      }
      *out = tv_num(r);
      return 1;
    }
    case INTR_FAST_BOOL:
      *out = tv_bool(fast_bool_value(v));
      return 1;
    case INTR_FAST_CMP: {
      int kind = (int)c->up[0].u.i;
      TValue b = nargs > 1 ? args[1] : tv_nil();
      return fast_cmp_value(v, b, kind, out);
    }
    case INTR_FAST_SIN:
      *out = fast_to_fixed_10(sin((FAST_PI * fast_angle_number(v)) / 180.0));
      return 1;
    case INTR_FAST_COS:
      *out = fast_to_fixed_10(cos((FAST_PI * fast_angle_number(v)) / 180.0));
      return 1;
    case INTR_FAST_TAN: {
      double angle = fmod(fast_angle_number(v), 360.0);
      if (angle == 90.0 || angle == -270.0) { *out = tv_num(INFINITY); return 1; }
      if (angle == -90.0 || angle == 270.0) { *out = tv_num(-INFINITY); return 1; }
      *out = fast_to_fixed_10(tan((FAST_PI * angle) / 180.0));
      return 1;
    }
    case INTR_FAST_ABS: {
      TValue num = to_number_lua(v);
      if (num.tt == TV_INT) {
        int64_t i = num.u.i;
        if (i < 0) i = (int64_t)(0 - (uint64_t)i);
        *out = tv_int(i);
      } else {
        *out = tv_num(fabs(num.u.n));
      }
      return 1;
    }
    case INTR_FAST_FLOOR:
      *out = fast_floor_value(to_number_lua(v));
      return 1;
    case INTR_FAST_CEIL:
      *out = fast_ceil_value(to_number_lua(v));
      return 1;
    case INTR_FAST_SQRT:
      *out = tv_num(sqrt(tv_double(to_number_lua(v))));
      return 1;
    case INTR_FAST_LETTER_OF: {
      TValue text = nargs > 1 ? args[1] : tv_nil();
      if ((v.tt == TV_INT || v.tt == TV_NUM) && text.tt == TV_STR) {
        double number = v.tt == TV_INT ? (double)v.u.i : v.u.n;
        if (number >= 1.0 && number < 9007199254740992.0) {
          double floored = floor(number);
          if (floored >= 1.0) {
            size_t pos = (size_t)floored;
            TString *s = vstr(text);
            if (pos <= s->len) {
              *out = tv_str(ts_new(L->vm, s->data + pos - 1, 1));
              return 1;
            }
          }
        }
        *out = tv_str(ts_newz(L->vm, ""));
        return 1;
      }
      return 0;
    }
    default:
      return 0;
  }
}

/* ---------------- variable proxy ---------------- */

static int str_cmp_t(TString *a, TString *b) {
  size_t n = a->len < b->len ? a->len : b->len;
  int c = n ? memcmp(a->data, b->data, n) : 0;
  if (c) return c < 0 ? -1 : 1;
  if (a->len == b->len) return 0;
  return a->len < b->len ? -1 : 1;
}

static void sort_names(lua_State *L, Table *names) {
  int n = table_len(names);
  for (int i = 2; i <= n; i++) {
    TValue key = table_get(names, tv_int(i));
    int j = i - 1;
    while (j >= 1) {
      TValue prev = table_get(names, tv_int(j));
      int c = 0;
      if (prev.tt == TV_STR && key.tt == TV_STR) c = str_cmp_t(vstr(prev), vstr(key));
      else c = raw_equal(prev, key) ? 0 : (prev.tt < key.tt ? -1 : 1);
      if (c <= 0) break;
      table_set(L, names, tv_int(j + 1), prev);
      j--;
    }
    table_set(L, names, tv_int(j + 1), key);
  }
}

static int fast_var_newindex(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  Table *raw = vtable(c->up[0]);
  Table *n = vtable(c->up[1]);
  Table *names = vtable(c->up[2]);
  TValue key = nargs > 1 ? args[1] : tv_nil();
  TValue value = nargs > 2 ? args[2] : tv_nil();
  if (value.tt == TV_NIL) value = tv_str(ts_newz(L->vm, ""));
  int strkey = key.tt == TV_STR;
  uint32_t kh = strkey ? ts_hash_fast(vstr(key)) : 0;
  TableNode *rn = strkey ? table_find_node(raw, key, kh) : NULL;
  int is_new;
  if (__builtin_expect(rn != NULL, 1)) {
    is_new = ttisnil(rn->value);
    rn->value = value;
    if (value.tt >= TV_STR) raw->gc.pad |= TABLE_GC_HASH;
  } else {
    is_new = ttisnil(table_get(raw, key));
    if (!table_set_if_present(raw, key, value)) table_set(L, raw, key, value);
  }
  if (__builtin_expect(is_new, 0)) {
    int len = table_len(names);
    int found = 0;
    for (int i = 1; i <= len; i++) {
      if (key_equal_fast(table_get(names, tv_int(i)), key)) { found = 1; break; }
    }
    if (!found) {
      table_set(L, names, tv_int(len + 1), key);
      sort_names(L, names);
    }
  }
  TableNode *nn = NULL;
  TValue cur;
  if (strkey) {
    nn = table_find_node(n, key, kh);
    cur = nn != NULL ? nn->value : tv_nil();
  } else {
    cur = table_get(n, key);
  }
  if (key_equal_fast(cur, value)) return 0;
  TValue nv;
  if (value.tt == TV_INT || value.tt == TV_NUM) {
    nv = (value.tt == TV_NUM && value.u.n != value.u.n) ? tv_int(0) : value;
  } else if (fast_tonumber(value, &nv)) {
    if (is_nan(nv)) nv = tv_int(0);
  } else {
    nv = to_number_lua(value);
  }
  if (strkey) {
    if (nn != NULL) {
      nn->value = nv;
      if (nv.tt >= TV_STR) n->gc.pad |= TABLE_GC_HASH;
    } else if (!table_set_if_present(n, key, nv)) {
      table_set(L, n, key, nv);
    }
  } else if (!table_set_if_present(n, key, nv)) {
    table_set(L, n, key, nv);
  }
  return 0;
}

static int fast_var_proxy(lua_State *L, TValue *args, int nargs) {
  TValue raw = nargs > 0 ? args[0] : tv_nil();
  TValue n = nargs > 1 ? args[1] : tv_nil();
  TValue names = nargs > 2 ? args[2] : tv_nil();
  if (raw.tt != TV_TABLE || n.tt != TV_TABLE || names.tt != TV_TABLE)
    lua_argerror(L, 1, "table expected");
  CClosure *c = lua_new_cclosure(L->vm, fast_var_newindex, "var_newindex", 3);
  c->up[0] = raw;
  c->up[1] = n;
  c->up[2] = names;
  c->fastcall = 1;
  Table *mt = table_new_hint(L->vm, 0, 2);
  table_setstr(L->vm, mt, "__index", raw);
  table_setstr(L->vm, mt, "__newindex", tv_cclosure(c));
  Table *proxy = table_new(L->vm);
  proxy->meta = tv_table(mt);
  lua_ts_push(L, tv_table(proxy));
  return 1;
}

void lua_open_fast_targets(lua_State *L, Table *fast);
void lua_open_fast_text(lua_State *L, Table *fast);

static void fast_intrinsic(VM *vm, Table *t, const char *name, int id) {
  CClosure *c = vccl(table_getstr(vm, t, name));
  c->intrinsic = (uint8_t)id;
  c->fastcall = 1;
}

void lua_open_fast(lua_State *L) {
  VM *vm = L->vm;
  Table *fast = table_new(vm);
  lua_register_field(vm, fast, "num", fast_num);
  lua_register_field(vm, fast, "round", fast_round);
  lua_register_field(vm, fast, "sin", fast_sin);
  lua_register_field(vm, fast, "cos", fast_cos);
  lua_register_field(vm, fast, "tan", fast_tan);
  lua_register_field(vm, fast, "abs", fast_abs);
  lua_register_field(vm, fast, "floor", fast_floor);
  lua_register_field(vm, fast, "ceil", fast_ceil);
  lua_register_field(vm, fast, "sqrt", fast_sqrt);
  lua_register_field(vm, fast, "bool", fast_bool);
  lua_register_field(vm, fast, "cmp", fast_cmp_factory);
  lua_register_field(vm, fast, "helpers", fast_helpers);
  lua_register_field(vm, fast, "var_proxy", fast_var_proxy);
  fast_intrinsic(vm, fast, "num", INTR_FAST_NUM);
  fast_intrinsic(vm, fast, "round", INTR_FAST_ROUND);
  fast_intrinsic(vm, fast, "sin", INTR_FAST_SIN);
  fast_intrinsic(vm, fast, "cos", INTR_FAST_COS);
  fast_intrinsic(vm, fast, "tan", INTR_FAST_TAN);
  fast_intrinsic(vm, fast, "abs", INTR_FAST_ABS);
  fast_intrinsic(vm, fast, "floor", INTR_FAST_FLOOR);
  fast_intrinsic(vm, fast, "ceil", INTR_FAST_CEIL);
  fast_intrinsic(vm, fast, "sqrt", INTR_FAST_SQRT);
  fast_intrinsic(vm, fast, "bool", INTR_FAST_BOOL);
  vccl(table_getstr(vm, fast, "var_proxy"))->fastcall = 1;
  lua_open_fast_targets(L, fast);
  lua_open_fast_text(L, fast);
  table_setstr(vm, vm->globals, "__s2l_fast", tv_table(fast));
}
