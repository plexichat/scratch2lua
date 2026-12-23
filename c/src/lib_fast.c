/* lib_fast.c - native fast paths for the scratch stdlib hot helpers.
 *
 * The stdlib is plain Lua and runs unchanged on stock Lua 5.4.  When it runs
 * on this engine, lua_open_base installs a `__s2l_fast` table of C closures
 * and scratch.lua binds them over the Lua implementations.  The C versions
 * must produce exactly the same values as the Lua ones: the trace oracle
 * compares frames byte for byte.
 */
#include "lua.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

static int is_space_byte(unsigned char c) {
  return c == ' ' || (c >= 9 && c <= 13);
}

/* tonumber() for the scalar types Scratch uses.  Returns 1 and stores the
 * parsed number (integer or float) in *out when the value is numeric. */
static int fast_tonumber(TValue v, TValue *out) {
  if (v.tt == TV_INT || v.tt == TV_NUM) {
    *out = v;
    return 1;
  }
  if (v.tt == TV_STR) {
    TString *s = vstr(v);
    return lua_str2num(s->data, s->len, out);
  }
  return 0;
}

static int is_nan(TValue v) {
  return v.tt == TV_NUM && v.u.n != v.u.n;
}

static double tv_double(TValue v) {
  return v.tt == TV_INT ? (double)v.u.i : v.u.n;
}

static TValue num_add(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT)
    return tv_int((int64_t)((uint64_t)a.u.i + (uint64_t)b.u.i));
  return tv_num(tv_double(a) + tv_double(b));
}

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

/* to_number(): tonumber() with js_number_raw's Infinity/boolean rules and
 * NaN mapped to 0. */
static TValue to_number_lua(TValue v) {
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
    int found = 0;
    for (int i = 1; i <= len; i++) {
      if (raw_equal(table_get(names, tv_int(i)), key)) { found = 1; break; }
    }
    if (!found) {
      table_set(L, names, tv_int(len + 1), key);
      sort_names(L, names);
    }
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

/* ---------------- target methods ---------------- */

typedef struct fast_state {
  TString *k_state, *k_x, *k_y, *k_pen, *k_pen_down, *k_is_stage, *k_runtime;
  TString *k_pen_count, *k_pen_hash, *k_pen_entries, *k_pen_store, *k_pen_trace;
  TString *k_down, *k_color, *k_saturation, *k_brightness, *k_transparency;
  TString *k_shade, *k_size, *k_r, *k_g, *k_b, *k_decimal, *k_last_color;
  TString *k_fast_cache, *k_fast_cache_count, *k_down_x, *k_down_y;
  TString *k_fence_version, *k_appearance_version, *k_fence_sw, *k_fence_sh;
  TString *k_fence_a, *k_fence_b, *k_fence_c, *k_fence_d;
  TString *k_pen_fx_x, *k_pen_fx, *k_pen_fy_y, *k_pen_fy;
  TString *k_op, *k_x1, *k_y1, *k_x2, *k_y2, *k_a;
  TString *k_fencing, *k_stage_width, *k_stage_height;
} fast_state;

static void fast_state_finalizer(Userdata *ud) {
  free(ud->data);
  ud->data = NULL;
}

static fast_state *fast_state_new(VM *vm) {
  fast_state *fs = (fast_state *)calloc(1, sizeof(fast_state));
  if (fs == NULL) return NULL;
#define KEY(field, name) fs->field = ts_newz(vm, name)
  KEY(k_state, "__state");
  KEY(k_x, "x");
  KEY(k_y, "y");
  KEY(k_pen, "pen");
  KEY(k_pen_down, "_pen_down");
  KEY(k_is_stage, "is_stage");
  KEY(k_runtime, "__runtime");
  KEY(k_pen_count, "pen_count");
  KEY(k_pen_hash, "pen_hash");
  KEY(k_pen_entries, "pen_entries");
  KEY(k_pen_store, "pen_store");
  KEY(k_pen_trace, "pen_trace");
  KEY(k_down, "down");
  KEY(k_color, "color");
  KEY(k_saturation, "saturation");
  KEY(k_brightness, "brightness");
  KEY(k_transparency, "transparency");
  KEY(k_shade, "shade");
  KEY(k_size, "size");
  KEY(k_r, "r");
  KEY(k_g, "g");
  KEY(k_b, "b");
  KEY(k_decimal, "_decimal");
  KEY(k_last_color, "_last_color");
  KEY(k_fast_cache, "_fast_cache");
  KEY(k_fast_cache_count, "_fast_cache_count");
  KEY(k_down_x, "down_x");
  KEY(k_down_y, "down_y");
  KEY(k_fence_version, "_fence_version");
  KEY(k_appearance_version, "_appearance_version");
  KEY(k_fence_sw, "_fence_sw");
  KEY(k_fence_sh, "_fence_sh");
  KEY(k_fence_a, "_fence_a");
  KEY(k_fence_b, "_fence_b");
  KEY(k_fence_c, "_fence_c");
  KEY(k_fence_d, "_fence_d");
  KEY(k_pen_fx_x, "_pen_fx_x");
  KEY(k_pen_fx, "_pen_fx");
  KEY(k_pen_fy_y, "_pen_fy_y");
  KEY(k_pen_fy, "_pen_fy");
  KEY(k_op, "op");
  KEY(k_x1, "x1");
  KEY(k_y1, "y1");
  KEY(k_x2, "x2");
  KEY(k_y2, "y2");
  KEY(k_a, "a");
  KEY(k_fencing, "fencing");
  KEY(k_stage_width, "stage_width");
  KEY(k_stage_height, "stage_height");
#undef KEY
  return fs;
}

static inline TValue tget(Table *t, TString *k) {
  return table_get(t, tv_str(k));
}

static inline void tset(lua_State *L, Table *t, TString *k, TValue v) {
  TValue key = tv_str(k);
  if (!table_set_if_present(t, key, v)) table_set(L, t, key, v);
}

static fast_state *fast_state_of(CClosure *c) {
  return (fast_state *)((Userdata *)c->up[1].u.gc)->data;
}

static Table *fast_state_obj(fast_state *fs, TValue obj) {
  if (obj.tt != TV_TABLE) return NULL;
  TValue st = tget(vtable(obj), fs->k_state);
  return st.tt == TV_TABLE ? vtable(st) : NULL;
}

static int fast_fallback(lua_State *L, CClosure *c, TValue *args, int nargs) {
  TValue fb = c->up[2];
  int base = L->tstop;
  lua_ts_reserve(L, nargs);
  for (int i = 0; i < nargs; i++) L->ts[base + i] = args[i];
  L->tstop = base + nargs;
  lua_call_at(L, fb, base, nargs);
  return L->tstop - base;
}

static int fence_cache_valid(fast_state *fs, Table *config, Table *state) {
  if (!truthy(tget(config, fs->k_fencing))) return 1;
  TValue sw = tget(config, fs->k_stage_width);
  TValue sh = tget(config, fs->k_stage_height);
  return raw_equal(tget(state, fs->k_fence_version), tget(state, fs->k_appearance_version)) &&
         raw_equal(tget(state, fs->k_fence_sw), sw) &&
         raw_equal(tget(state, fs->k_fence_sh), sh);
}

static void fast_pen_record(lua_State *L, fast_state *fs, Table *state, Table *runtime,
                            Table *pen, TValue old_xv, TValue old_yv,
                            TValue new_xv, TValue new_yv) {
  if (!truthy(tget(runtime, fs->k_pen_trace)) &&
      !truthy(tget(runtime, fs->k_pen_store)))
    return;
  double old_x = tv_double(old_xv);
  double old_y = tv_double(old_yv);
  double x = tv_double(new_xv);
  double y = tv_double(new_yv);
  TValue colorv = tget(pen, fs->k_decimal);
  tset(L, runtime, fs->k_pen_count, num_add(tget(runtime, fs->k_pen_count), tv_int(1)));
  TValue old_fx, old_fy;
  if (raw_equal(tget(state, fs->k_pen_fx_x), old_xv)) old_fx = tget(state, fs->k_pen_fx);
  else old_fx = tv_int((int64_t)floor(old_x * 1000.0));
  if (raw_equal(tget(state, fs->k_pen_fy_y), old_yv)) old_fy = tget(state, fs->k_pen_fy);
  else old_fy = tv_int((int64_t)floor(old_y * 1000.0));
  TValue new_fx, new_fy;
  if (raw_equal(new_xv, old_xv)) {
    new_fx = old_fx;
  } else {
    new_fx = tv_int((int64_t)floor(x * 1000.0));
    tset(L, state, fs->k_pen_fx_x, new_xv);
    tset(L, state, fs->k_pen_fx, new_fx);
  }
  if (raw_equal(new_yv, old_yv)) {
    new_fy = old_fy;
  } else {
    new_fy = tv_int((int64_t)floor(y * 1000.0));
    tset(L, state, fs->k_pen_fy_y, new_yv);
    tset(L, state, fs->k_pen_fy, new_fy);
  }
  TValue sizev = tget(pen, fs->k_size);
  TValue hash;
  if (old_fx.tt == TV_INT && old_fy.tt == TV_INT && new_fx.tt == TV_INT &&
      new_fy.tt == TV_INT && colorv.tt == TV_INT && sizev.tt == TV_INT) {
    int64_t h = old_fx.u.i + old_fy.u.i * 7 + new_fx.u.i * 13 + new_fy.u.i * 31 +
                colorv.u.i * 37 + sizev.u.i * 101;
    hash = tv_int(h);
  } else {
    double h = tv_double(old_fx) + tv_double(old_fy) * 7.0 + tv_double(new_fx) * 13.0 +
               tv_double(new_fy) * 31.0 + tv_double(colorv) * 37.0 + tv_double(sizev) * 101.0;
    hash = tv_num(h);
  }
  TValue hmod;
  if (hash.tt == TV_INT) {
    int64_t m = hash.u.i % 2147483647LL;
    if (m < 0) m += 2147483647LL;
    hmod = tv_int(m);
  } else {
    double m = fmod(hash.u.n, 2147483647.0);
    if (m != 0 && m < 0) m += 2147483647.0;
    hmod = tv_num(m);
  }
  TValue sum = num_add(tget(runtime, fs->k_pen_hash), hmod);
  if (tv_double(sum) >= 2147483647.0) {
    if (sum.tt == TV_INT) sum = tv_int(sum.u.i - 2147483647LL);
    else sum = tv_num(sum.u.n - 2147483647.0);
  }
  tset(L, runtime, fs->k_pen_hash, sum);
  if (truthy(tget(runtime, fs->k_pen_store))) {
    TValue entriesv = tget(runtime, fs->k_pen_entries);
    if (entriesv.tt == TV_TABLE) {
      Table *entries = vtable(entriesv);
      int count = table_len(entries);
      if (count < 200000) {
        Table *e = table_new_hint(L->vm, 0, 8);
        tset(L, e, fs->k_op, tv_str(ts_newz(L->vm, "line")));
        tset(L, e, fs->k_x1, old_xv);
        tset(L, e, fs->k_y1, old_yv);
        tset(L, e, fs->k_x2, new_xv);
        tset(L, e, fs->k_y2, new_yv);
        tset(L, e, fs->k_color, colorv);
        tset(L, e, fs->k_size, sizev);
        double td = tv_double(tget(pen, fs->k_transparency));
        tset(L, e, fs->k_a, tv_num((100.0 - td) / 100.0));
        table_set(L, entries, tv_int(count + 1), tv_table(e));
      }
    }
  }
}

static void fast_set_xy(lua_State *L, fast_state *fs, Table *config, Table *state,
                        TValue xv, TValue yv, int numeric, int known_sprite) {
  if (!known_sprite && truthy(tget(state, fs->k_is_stage))) return;
  if (!numeric) {
    xv = to_number_lua(xv);
    yv = to_number_lua(yv);
  } else {
    if (xv.tt == TV_NUM && xv.u.n != xv.u.n) xv = tv_int(0);
    if (yv.tt == TV_NUM && yv.u.n != yv.u.n) yv = tv_int(0);
  }
  if (truthy(tget(config, fs->k_fencing))) {
    double xd = tv_double(xv);
    double yd = tv_double(yv);
    double fad = tv_double(tget(state, fs->k_fence_a));
    double fbd = tv_double(tget(state, fs->k_fence_b));
    double fcd = tv_double(tget(state, fs->k_fence_c));
    double fdd = tv_double(tget(state, fs->k_fence_d));
    if (xd < -fad) xv = tv_int((int64_t)ceil(-fad));
    else if (xd > fbd) xv = tv_int((int64_t)floor(fbd));
    if (yd < -fcd) yv = tv_int((int64_t)ceil(-fcd));
    else if (yd > fdd) yv = tv_int((int64_t)floor(fdd));
  }
  if (!truthy(tget(state, fs->k_pen_down))) {
    tset(L, state, fs->k_x, xv);
    tset(L, state, fs->k_y, yv);
    return;
  }
  TValue rtv = tget(state, fs->k_runtime);
  if (rtv.tt != TV_TABLE) {
    tset(L, state, fs->k_x, xv);
    tset(L, state, fs->k_y, yv);
    return;
  }
  TValue penv = tget(state, fs->k_pen);
  if (penv.tt != TV_TABLE) return;
  Table *pen = vtable(penv);
  TValue old_xv = tget(state, fs->k_x);
  TValue old_yv = tget(state, fs->k_y);
  if (raw_equal(old_xv, xv) && raw_equal(old_yv, yv)) return;
  tset(L, state, fs->k_x, xv);
  tset(L, state, fs->k_y, yv);
  fast_pen_record(L, fs, state, vtable(rtv), pen, old_xv, old_yv, xv, yv);
}

static int fast_goto_xy(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  if (!fence_cache_valid(fs, config, state)) return fast_fallback(L, c, args, nargs);
  TValue x = nargs > 1 ? args[1] : tv_nil();
  TValue y = nargs > 2 ? args[2] : tv_nil();
  fast_set_xy(L, fs, config, state, x, y, 0, 0);
  return 0;
}

static int fast_change_x(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  if (!fence_cache_valid(fs, config, state)) return fast_fallback(L, c, args, nargs);
  TValue step = to_number_lua(nargs > 1 ? args[1] : tv_nil());
  TValue nx = num_add(tget(state, fs->k_x), step);
  fast_set_xy(L, fs, config, state, nx, tget(state, fs->k_y), 1, 1);
  return 0;
}

static int fast_pen_down(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  TValue penv = tget(state, fs->k_pen);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  tset(L, pen, fs->k_down, tv_bool(1));
  tset(L, state, fs->k_pen_down, tv_bool(1));
  tset(L, pen, fs->k_down_x, tget(state, fs->k_x));
  tset(L, pen, fs->k_down_y, tget(state, fs->k_y));
  return 0;
}

static int fast_pen_up(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  TValue penv = tget(state, fs->k_pen);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  if (!truthy(tget(pen, fs->k_down))) {
    tset(L, state, fs->k_pen_down, tv_bool(0));
    return 0;
  }
  TValue rtv = tget(state, fs->k_runtime);
  if (rtv.tt == TV_TABLE) {
    Table *runtime = vtable(rtv);
    if (truthy(tget(runtime, fs->k_pen_store)) &&
        raw_equal(tget(state, fs->k_x), tget(pen, fs->k_down_x)) &&
        raw_equal(tget(state, fs->k_y), tget(pen, fs->k_down_y))) {
      return fast_fallback(L, c, args, nargs);
    }
  }
  tset(L, pen, fs->k_down, tv_bool(0));
  tset(L, state, fs->k_pen_down, tv_bool(0));
  return 0;
}

static int fast_set_pen_color(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  TValue penv = tget(state, fs->k_pen);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  TValue color = nargs > 1 ? args[1] : tv_nil();
  if (color.tt != TV_NIL && raw_equal(tget(pen, fs->k_last_color), color)) return 0;
  TValue num;
  if (!fast_tonumber(color, &num)) return fast_fallback(L, c, args, nargs);
  int cacheable = !is_nan(num);
  Table *cache = NULL;
  if (cacheable) {
    TValue cv = tget(pen, fs->k_fast_cache);
    if (cv.tt == TV_TABLE) {
      cache = vtable(cv);
      TValue ev = table_get(cache, color);
      if (ev.tt == TV_TABLE) {
        Table *e = vtable(ev);
        if (e->asize >= 9) {
          tset(L, pen, fs->k_color, e->array[0]);
          tset(L, pen, fs->k_saturation, e->array[1]);
          tset(L, pen, fs->k_brightness, e->array[2]);
          tset(L, pen, fs->k_transparency, e->array[3]);
          tset(L, pen, fs->k_shade, e->array[4]);
          tset(L, pen, fs->k_r, e->array[5]);
          tset(L, pen, fs->k_g, e->array[6]);
          tset(L, pen, fs->k_b, e->array[7]);
          tset(L, pen, fs->k_decimal, e->array[8]);
          tset(L, pen, fs->k_last_color, color);
          return 0;
        }
      }
    } else {
      cache = table_new_hint(L->vm, 0, 16);
      tset(L, pen, fs->k_fast_cache, tv_table(cache));
      tset(L, pen, fs->k_fast_cache_count, tv_int(0));
    }
  }
  double number = tv_double(num);
  if (number != number) number = 0;
  double value = fmod(number, 4294967296.0);
  if (value < 0) value += 4294967296.0;
  double alpha = floor(value / 16777216.0);
  double r = fmod(floor(value / 65536.0), 256.0);
  double g = fmod(floor(value / 256.0), 256.0);
  double b = fmod(value, 256.0);
  double a = alpha > 0 ? alpha : 255;
  double rn = r / 255.0, gn = g / 255.0, bn = b / 255.0;
  double x = rn;
  if (gn < x) x = gn;
  if (bn < x) x = bn;
  double v = rn;
  if (gn > v) v = gn;
  if (bn > v) v = bn;
  double h = 0, s = 0;
  if (x != v) {
    double f;
    int i;
    if (rn == x) {
      f = gn - bn;
      i = 3;
    } else if (gn == x) {
      f = bn - rn;
      i = 5;
    } else {
      f = rn - gn;
      i = 1;
    }
    h = fmod((i - (f / (v - x))) * 60.0, 360.0);
    if (h < 0) h += 360.0;
    s = (v - x) / v;
  }
  double pen_color = (h / 360.0) * 100.0;
  double pen_sat = s * 100.0;
  double pen_bright = v * 100.0;
  double pen_transp = (a == 255) ? 0.0 : 100.0 * (1.0 - (a / 255.0));
  double pen_shade = pen_bright / 2.0;
  double ph = fmod((pen_color * 360.0) / 100.0, 360.0);
  if (ph < 0) ph += 360.0;
  double ps = pen_sat / 100.0;
  if (ps < 0) ps = 0;
  else if (ps > 1) ps = 1;
  double pv = pen_bright / 100.0;
  if (pv < 0) pv = 0;
  else if (pv > 1) pv = 1;
  double h60 = ph / 60.0;
  double ii = floor(h60);
  double ff = h60 - ii;
  double p = pv * (1.0 - ps);
  double q = pv * (1.0 - (ps * ff));
  double t = pv * (1.0 - (ps * (1.0 - ff)));
  double rr, gg, bb;
  if (ii == 0) {
    rr = pv; gg = t; bb = p;
  } else if (ii == 1) {
    rr = q; gg = pv; bb = p;
  } else if (ii == 2) {
    rr = p; gg = pv; bb = t;
  } else if (ii == 3) {
    rr = p; gg = q; bb = pv;
  } else if (ii == 4) {
    rr = t; gg = p; bb = pv;
  } else {
    rr = pv; gg = p; bb = q;
  }
  int64_t pr = (int64_t)floor(rr * 255.0);
  int64_t pg = (int64_t)floor(gg * 255.0);
  int64_t pb = (int64_t)floor(bb * 255.0);
  int64_t dec = pr * 65536 + pg * 256 + pb;
  tset(L, pen, fs->k_color, tv_num(pen_color));
  tset(L, pen, fs->k_saturation, tv_num(pen_sat));
  tset(L, pen, fs->k_brightness, tv_num(pen_bright));
  tset(L, pen, fs->k_transparency, tv_num(pen_transp));
  tset(L, pen, fs->k_shade, tv_num(pen_shade));
  tset(L, pen, fs->k_r, tv_int(pr));
  tset(L, pen, fs->k_g, tv_int(pg));
  tset(L, pen, fs->k_b, tv_int(pb));
  tset(L, pen, fs->k_decimal, tv_int(dec));
  tset(L, pen, fs->k_last_color, color);
  if (cache != NULL) {
    TValue cntv = tget(pen, fs->k_fast_cache_count);
    int64_t cnt = cntv.tt == TV_INT ? cntv.u.i : (int64_t)tv_double(cntv);
    if (cnt >= 1024) {
      cache = table_new_hint(L->vm, 0, 16);
      tset(L, pen, fs->k_fast_cache, tv_table(cache));
      cnt = 0;
    }
    tset(L, pen, fs->k_fast_cache_count, tv_int(cnt + 1));
    Table *e = table_new_hint(L->vm, 9, 0);
    e->array[0] = tv_num(pen_color);
    e->array[1] = tv_num(pen_sat);
    e->array[2] = tv_num(pen_bright);
    e->array[3] = tv_num(pen_transp);
    e->array[4] = tv_num(pen_shade);
    e->array[5] = tv_int(pr);
    e->array[6] = tv_int(pg);
    e->array[7] = tv_int(pb);
    e->array[8] = tv_int(dec);
    table_set(L, cache, color, tv_table(e));
  }
  return 0;
}

static int fast_set_pen_size(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(tget(state, fs->k_is_stage))) return 0;
  TValue penv = tget(state, fs->k_pen);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  TValue value = to_number_lua(nargs > 1 ? args[1] : tv_nil());
  TValue out;
  if (value.tt == TV_INT) {
    int64_t iv = value.u.i;
    if (iv < 1) iv = 1;
    else if (iv > 1200) iv = 1200;
    out = tv_int(iv);
  } else {
    double dv = value.u.n;
    if (dv < 1) out = tv_int(1);
    else if (dv > 1200) out = tv_int(1200);
    else out = tv_num(dv);
  }
  tset(L, vtable(penv), fs->k_size, out);
  return 0;
}

static CClosure *make_method(lua_State *L, Table *config, TValue fsud, TValue fallback,
                             CFunc fn, const char *name) {
  CClosure *c = lua_new_cclosure(L->vm, fn, name, 3);
  c->up[0] = tv_table(config);
  c->up[1] = fsud;
  c->up[2] = fallback;
  return c;
}

static int fast_methods(lua_State *L, TValue *args, int nargs) {
  if (nargs < 2 || args[0].tt != TV_TABLE || args[1].tt != TV_TABLE)
    lua_argerror(L, 1, "table expected");
  Table *config = vtable(args[0]);
  Table *methods = vtable(args[1]);
  fast_state *fs = fast_state_new(L->vm);
  if (fs == NULL) lua_runerror(L, "out of memory");
  Userdata *ud = (Userdata *)gc_alloc(L->vm, sizeof(Userdata), GC_USERDATA);
  ud->data = fs;
  ud->meta = tv_nil();
  ud->final = fast_state_finalizer;
  TValue fsud = tv_userdata(ud);
  Table *out = table_new_hint(L->vm, 0, 8);
  struct { const char *name; CFunc fn; } defs[] = {
    {"goto_xy", fast_goto_xy},
    {"change_x", fast_change_x},
    {"pen_down", fast_pen_down},
    {"pen_up", fast_pen_up},
    {"set_pen_color", fast_set_pen_color},
    {"set_pen_size", fast_set_pen_size},
  };
  for (size_t i = 0; i < sizeof(defs) / sizeof(defs[0]); i++) {
    TValue fb = table_getstr(L->vm, methods, defs[i].name);
    if (!ttisfunction(fb)) continue;
    CClosure *c = make_method(L, config, fsud, fb, defs[i].fn, defs[i].name);
    table_setstr(L->vm, out, defs[i].name, tv_cclosure(c));
  }
  lua_ts_push(L, tv_table(out));
  return 1;
}

void lua_open_fast(lua_State *L) {
  VM *vm = L->vm;
  Table *fast = table_new(vm);
  lua_register_field(vm, fast, "num", fast_num);
  lua_register_field(vm, fast, "round", fast_round);
  lua_register_field(vm, fast, "bool", fast_bool);
  lua_register_field(vm, fast, "cmp", fast_cmp_factory);
  lua_register_field(vm, fast, "var_proxy", fast_var_proxy);
  lua_register_field(vm, fast, "methods", fast_methods);
  table_setstr(vm, vm->globals, "__s2l_fast", tv_table(fast));
}
