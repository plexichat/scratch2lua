/* lib_fast.c - native fast paths for the scratch stdlib hot helpers.
 *
 * The stdlib is plain Lua and runs unchanged on stock Lua 5.4.  When it runs
 * on this engine, lua_open_base installs a `__s2l_fast` table of C closures
 * and scratch.lua binds them over the Lua implementations.  The C versions
 * must produce exactly the same values as the Lua ones: the trace oracle
 * compares frames byte for byte.
 */
#include "lib_fast.h"

static int cmp_int_float(int64_t i, double f, int *eq) {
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

static int num_lt(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i < b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n < b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return cmp_int_float(a.u.i, b.u.n, &eq) < 0;
  }
  int eq;
  return cmp_int_float(b.u.i, a.u.n, &eq) > 0;
}

static int num_le(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i <= b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n <= b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return cmp_int_float(a.u.i, b.u.n, &eq) <= 0;
  }
  int eq;
  return cmp_int_float(b.u.i, a.u.n, &eq) >= 0;
}

static int num_eq(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i == b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n == b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    cmp_int_float(a.u.i, b.u.n, &eq);
    return eq;
  }
  int eq;
  cmp_int_float(b.u.i, a.u.n, &eq);
  return eq;
}

/* S.num: Scratch's numeric coercion. */
static TValue fast_num_value(TValue v) {
  if (v.tt == TV_INT) return v;
  if (v.tt == TV_NUM) return v.u.n != v.u.n ? tv_int(0) : v;
  if (v.tt == TV_BOOL) return tv_int(v.u.b ? 1 : 0);
  if (v.tt == TV_STR) {
    TString *s = vstr(v);
    TValue num;
    if (fast_parse_int_str(s->data, s->len, &num)) return num;
    if (lua_str2num(s->data, s->len, &num))
      return is_nan(num) ? tv_int(0) : num;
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
    if (lua_str2num(s->data + a, tlen, &num))
      return is_nan(num) ? tv_int(0) : num;
    return tv_int(0);
  }
  return tv_int(0);
}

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

/* S.bool */
static int fast_bool(lua_State *L, TValue *args, int nargs) {
  TValue v = nargs > 0 ? args[0] : tv_nil();
  int b;
  switch (v.tt) {
    case TV_BOOL:
      b = v.u.b;
      break;
    case TV_STR: {
      TString *s = vstr(v);
      if (s->len == 0) b = 0;
      else if (s->len == 1 && s->data[0] == '0') b = 0;
      else if (s->len == 5 && (s->data[0] == 'f' || s->data[0] == 'F') &&
               (s->data[1] == 'a' || s->data[1] == 'A') &&
               (s->data[2] == 'l' || s->data[2] == 'L') &&
               (s->data[3] == 's' || s->data[3] == 'S') &&
               (s->data[4] == 'e' || s->data[4] == 'E'))
        b = 0;
      else b = 1;
      break;
    }
    case TV_INT:
      b = v.u.i != 0;
      break;
    case TV_NUM:
      b = v.u.n != 0 && v.u.n == v.u.n;
      break;
    case TV_NIL:
      b = 0;
      break;
    default:
      b = 1;
      break;
  }
  lua_ts_push(L, tv_bool(b));
  return 1;
}

/* Comparison helpers: kind 0 eq, 1 lt, 2 gt, 3 le, 4 ge.  Upvalue 0 is the
 * kind, upvalue 1 the Lua implementation used for non-numeric operands. */
static int fast_cmp(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  int kind = (int)c->up[0].u.i;
  TValue a = nargs > 0 ? args[0] : tv_nil();
  TValue b = nargs > 1 ? args[1] : tv_nil();
  TValue na, nb;
  if (fast_tonumber(a, &na) && fast_tonumber(b, &nb) &&
      !is_nan(na) && !is_nan(nb)) {
    int res;
    switch (kind) {
      case 0: res = num_eq(na, nb); break;
      case 1: res = num_lt(na, nb); break;
      case 2: res = num_lt(nb, na); break;
      case 3: res = num_le(na, nb); break;
      default: res = num_le(nb, na); break;
    }
    lua_ts_push(L, tv_bool(res));
    return 1;
  }
  if (kind == 0 && raw_equal(a, b)) {
    lua_ts_push(L, tv_bool(1));
    return 1;
  }
  TValue fb = c->up[1];
  int base = L->tstop;
  lua_ts_reserve(L, 2);
  L->ts[base] = a;
  L->ts[base + 1] = b;
  L->tstop = base + 2;
  lua_call_at(L, fb, base, 2);
  TValue res = L->tstop > base ? L->ts[base] : tv_nil();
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
  lua_ts_push(L, tv_cclosure(c));
  return 1;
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
  TValue old = table_get(raw, key);
  if (!table_set_if_present(raw, key, value)) table_set(L, raw, key, value);
  if (old.tt == TV_NIL) {
    int len = table_len(names);
    table_set(L, names, tv_int(len + 1), key);
    sort_names(L, names);
  }
  TValue cur = table_get(n, key);
  if (!raw_equal(cur, value)) {
    TValue nv;
    if (fast_tonumber(value, &nv)) {
      if (is_nan(nv)) nv = tv_int(0);
    } else {
      nv = to_number_lua(value);
    }
    if (!table_set_if_present(n, key, nv)) table_set(L, n, key, nv);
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
  Table *mt = table_new_hint(L->vm, 0, 2);
  table_setstr(L->vm, mt, "__index", raw);
  table_setstr(L->vm, mt, "__newindex", tv_cclosure(c));
  Table *proxy = table_new(L->vm);
  proxy->meta = tv_table(mt);
  lua_ts_push(L, tv_table(proxy));
  return 1;
}

void lua_open_fast_targets(lua_State *L, Table *fast);

void lua_open_fast(lua_State *L) {
  VM *vm = L->vm;
  Table *fast = table_new(vm);
  lua_register_field(vm, fast, "num", fast_num);
  lua_register_field(vm, fast, "round", fast_round);
  lua_register_field(vm, fast, "bool", fast_bool);
  lua_register_field(vm, fast, "cmp", fast_cmp_factory);
  lua_register_field(vm, fast, "var_proxy", fast_var_proxy);
  lua_open_fast_targets(L, fast);
  table_setstr(vm, vm->globals, "__s2l_fast", tv_table(fast));
}
