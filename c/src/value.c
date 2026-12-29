#include "value_internal.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdio.h>

int raw_equal(TValue a, TValue b) { return key_equal_fast(a, b); }

int value_rawequal(TValue a, TValue b) { return raw_equal(a, b); }

/* ---------------- type names ---------------- */

const char *v_typename(TValue v) {
  switch (v.tt) {
    case TV_NIL: return "nil";
    case TV_BOOL: return "boolean";
    case TV_INT: case TV_NUM: return "number";
    case TV_STR: return "string";
    case TV_TABLE: return "table";
    case TV_LCLOSURE: case TV_CCLOSURE: return "function";
    case TV_THREAD: return "thread";
    case TV_USERDATA: return "userdata";
    default: return "?";
  }
}

const char *v_typename_full(TValue v) { return v_typename(v); }

/* ---------------- metatables ---------------- */

TValue v_getmetatable(lua_State *L, TValue v) {
  if (v.tt == TV_TABLE) return vtable(v)->meta;
  if (v.tt == TV_USERDATA) return ((Userdata *)v.u.gc)->meta;
  if (v.tt == TV_STR) return L->vm->stringmeta ? tv_table(L->vm->stringmeta) : tv_nil();
  return tv_nil();
}

TValue v_metamethod(lua_State *L, TValue v, const char *name) {
  TValue mt = v_getmetatable(L, v);
  if (!ttistable(mt)) return tv_nil();
  TString *s = ts_newz(L->vm, name);
  return table_get(vtable(mt), tv_str(s));
}

Table *v_metatable_table(lua_State *L, TValue v) {
  TValue mt = v_getmetatable(L, v);
  return ttistable(mt) ? vtable(mt) : NULL;
}

/* ---------------- errors ---------------- */

l_noret lua_typeerror(lua_State *L, TValue v, const char *op, const char *desc) {
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "attempt to %s a %s value", op, v_typename(v));
  if (desc && *desc) buf_addf(&b, " (%s)", desc);
  lua_error_msg(L, buf_cstr(&b));
}

/* ---------------- indexing ---------------- */

TValue value_call_meta1(lua_State *L, TValue fn, TValue a, TValue b, int nargs) {
  if (fn.tt == TV_LCLOSURE) {
    TValue args[2] = {a, b};
    TValue r;
    vm_call_lua(L, vcl(fn), args, nargs, &r, 1);
    return r;
  }
  int base = L->tstop;
  lua_ts_push(L, a);
  if (nargs > 1) lua_ts_push(L, b);
  lua_call_at(L, fn, base, nargs);
  TValue r = (L->tstop > base) ? L->ts[base] : tv_nil();
  lua_pop_to(L, base);
  return r;
}

TValue v_getindex(lua_State *L, TValue t, TValue key, const char *desc) {
  for (int loop = 0; loop < 200; loop++) {
    if (t.tt == TV_TABLE) {
      TValue raw = table_get(vtable(t), key);
      if (!ttisnil(raw)) return raw;
      TValue mt = vtable(t)->meta;
      if (!ttistable(mt)) return tv_nil();
      TValue idx = table_get(vtable(mt), tv_str(L->vm->mm_index));
      if (ttisnil(idx)) return tv_nil();
      if (ttisfunction(idx)) return value_call_meta1(L, idx, t, key, 2);
      t = idx;
    } else {
      TValue mt = v_getmetatable(L, t);
      if (!ttistable(mt)) lua_typeerror(L, t, "index", desc);
      TValue idx = table_get(vtable(mt), tv_str(L->vm->mm_index));
      if (ttisnil(idx)) {
        if (t.tt == TV_STR) return tv_nil();
        lua_typeerror(L, t, "index", desc);
      }
      if (ttisfunction(idx)) return value_call_meta1(L, idx, t, key, 2);
      t = idx;
    }
  }
  lua_runerror(L, "'__index' chain too long; possible loop");
}

static void call_c_meta_void(lua_State *L, CClosure *c, TValue *args, int nargs) {
  int base = L->tstop;
  const char *oldname = L->cfuncname;
  CClosure *oldcfunc = L->cfunc;
  int oldcstate = L->cstate;
  L->cfuncname = c->name ? c->name->data : "?";
  L->cfunc = c;
  L->cstate = 1 | ((oldcstate & 1) << 1);
  c->fn(L, args, nargs);
  L->tstop = base;
  L->cfuncname = oldname;
  L->cfunc = oldcfunc;
  L->cstate = oldcstate;
}

void v_setindex(lua_State *L, TValue t, TValue key, TValue val, const char *desc) {
  for (int loop = 0; loop < 200; loop++) {
    if (t.tt == TV_TABLE) {
      Table *tab = vtable(t);
      TValue raw = (tab->nnode == 0 && tab->asize == 0) ? tv_nil() : table_get(tab, key);
      TValue mt = tab->meta;
      if (ttisnil(raw) && ttistable(mt)) {
        TString *mni = L->vm->mm_newindex;
        TableNode *mn = table_find_node(vtable(mt), tv_str(mni), ts_hash_fast(mni));
        TValue idx = mn != NULL ? mn->value : tv_nil();
        if (!ttisnil(idx)) {
          if (ttisfunction(idx)) {
            if (idx.tt == TV_CCLOSURE) {
              TValue args[3] = {t, key, val};
              call_c_meta_void(L, vccl(idx), args, 3);
              return;
            }
            int base = L->tstop;
            lua_ts_push(L, t);
            lua_ts_push(L, key);
            lua_ts_push(L, val);
            lua_call_at(L, idx, base, 3);
            lua_pop_to(L, base);
            return;
          }
          t = idx;
          continue;
        }
      }
      table_set(L, tab, key, val);
      return;
    }
    TValue mt = v_getmetatable(L, t);
    if (!ttistable(mt)) lua_typeerror(L, t, "index", desc);
    TString *mni = L->vm->mm_newindex;
    TableNode *mn = table_find_node(vtable(mt), tv_str(mni), ts_hash_fast(mni));
    TValue idx = mn != NULL ? mn->value : tv_nil();
    if (ttisnil(idx)) lua_typeerror(L, t, "index", desc);
    if (ttisfunction(idx)) {
      if (idx.tt == TV_CCLOSURE) {
        TValue args[3] = {t, key, val};
        call_c_meta_void(L, vccl(idx), args, 3);
        return;
      }
      int base = L->tstop;
      lua_ts_push(L, t);
      lua_ts_push(L, key);
      lua_ts_push(L, val);
      lua_call_at(L, idx, base, 3);
      lua_pop_to(L, base);
      return;
    }
    t = idx;
  }
  lua_runerror(L, "'__newindex' chain too long; possible loop");
}

TValue v_getfield(lua_State *L, TValue t, const char *field, const char *desc) {
  TString *s = ts_newz(L->vm, field);
  return v_getindex(L, t, tv_str(s), desc);
}

void v_setfield(lua_State *L, TValue t, const char *field, TValue val) {
  TString *s = ts_newz(L->vm, field);
  v_setindex(L, t, tv_str(s), val, NULL);
}

/* ---------------- calls ---------------- */

void v_call(lua_State *L, TValue fn, TValue *args, int nargs, int base, const char *desc) {
  (void)args;
  if (ttisfunction(fn)) {
    lua_call_at(L, fn, base, nargs);
    return;
  }
  TValue mt = v_getmetatable(L, fn);
  if (ttistable(mt)) {
    TValue mm = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__call")));
    if (ttisfunction(mm)) {
      lua_ts_reserve(L, 1);
      memmove(L->ts + base + 1, L->ts + base, (size_t)nargs * sizeof(TValue));
      L->ts[base] = fn;
      L->tstop = base + nargs + 1;
      lua_call_at(L, mm, base, nargs + 1);
      return;
    }
  }
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "attempt to call a %s value", v_typename(fn));
  if (desc && *desc) buf_addf(&b, " (%s)", desc);
  lua_error_msg(L, buf_cstr(&b));
}

/* ---------------- concat ---------------- */

TValue v_concat(lua_State *L, TValue a, TValue b, const char *da, const char *db) {
  int astr = (a.tt == TV_STR || a.tt == TV_INT || a.tt == TV_NUM);
  int bstr = (b.tt == TV_STR || b.tt == TV_INT || b.tt == TV_NUM);
  if (astr && bstr) {
    TString *sa = (a.tt == TV_STR) ? vstr(a) : v_num2str(L->vm, a);
    TString *sb = (b.tt == TV_STR) ? vstr(b) : v_num2str(L->vm, b);
    return tv_str(ts_cat(L->vm, sa, sb));
  }
  TValue mm = v_metamethod(L, a, "__concat");
  if (ttisnil(mm)) mm = v_metamethod(L, b, "__concat");
  if (ttisfunction(mm)) return value_call_meta1(L, mm, a, b, 2);
  TValue bad = astr ? b : a;
  const char *bd = astr ? db : da;
  lua_typeerror(L, bad, "concatenate", bd);
}

/* ---------------- comparison ---------------- */

static int cmp_int_float(int64_t i, double f, int *eq) {
  /* returns -1,0,1 for i <=> f; *eq set if equal */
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

static int str_cmp(TString *a, TString *b) {
  size_t n = a->len < b->len ? a->len : b->len;
  int c = n ? memcmp(a->data, b->data, n) : 0;
  if (c) return c < 0 ? -1 : 1;
  if (a->len == b->len) return 0;
  return a->len < b->len ? -1 : 1;
}

static l_noret compare_error(lua_State *L, TValue a, TValue b) {
  Buf buf;
  buf_init(&buf, L->vm);
  if (a.tt == b.tt)
    buf_addf(&buf, "attempt to compare two %s values", v_typename(a));
  else
    buf_addf(&buf, "attempt to compare %s with %s", v_typename(a), v_typename(b));
  lua_error_msg(L, buf_cstr(&buf));
}

int v_lessthan(lua_State *L, TValue a, TValue b, int eq, const char *da, const char *db) {
  (void)da; (void)db;
  if (a.tt == TV_INT || a.tt == TV_NUM) {
    if (b.tt == TV_INT || b.tt == TV_NUM)
      return eq ? num_le(a, b) : num_lt(a, b);
    compare_error(L, a, b);
  }
  if (a.tt == TV_STR && b.tt == TV_STR) {
    int c = str_cmp(vstr(a), vstr(b));
    return eq ? c <= 0 : c < 0;
  }
  const char *name = eq ? "__le" : "__lt";
  TValue mm = v_metamethod(L, a, name);
  if (ttisnil(mm)) mm = v_metamethod(L, b, name);
  if (ttisfunction(mm)) {
    TValue r = value_call_meta1(L, mm, a, b, 2);
    return truthy(r);
  }
  if (eq) {
    TValue lm = v_metamethod(L, b, "__lt");
    if (ttisnil(lm)) lm = v_metamethod(L, a, "__lt");
    if (ttisfunction(lm)) {
      TValue r = value_call_meta1(L, lm, b, a, 2);
      return !truthy(r);
    }
  }
  compare_error(L, a, b);
}

int v_equal(lua_State *L, TValue a, TValue b) {
  if (raw_equal(a, b)) return 1;
  int both_tables = (a.tt == TV_TABLE && b.tt == TV_TABLE);
  int both_ud = (a.tt == TV_USERDATA && b.tt == TV_USERDATA);
  if (!both_tables && !both_ud) return 0;
  TValue mm = v_metamethod(L, a, "__eq");
  if (ttisnil(mm)) mm = v_metamethod(L, b, "__eq");
  if (!ttisfunction(mm)) return 0;
  TValue r = value_call_meta1(L, mm, a, b, 2);
  return truthy(r);
}

/* ---------------- length / tostring ---------------- */

TValue v_len(lua_State *L, TValue v, const char *desc) {
  if (v.tt == TV_STR) return tv_int((int64_t)vstr(v)->len);
  if (v.tt == TV_TABLE) {
    TValue mm = v_metamethod(L, v, "__len");
    if (!ttisnil(mm)) {
      if (!ttisfunction(mm)) lua_runerror(L, "attempt to get length of a %s value", v_typename(v));
      return value_call_meta1(L, mm, v, tv_nil(), 1);
    }
    return tv_int(table_len(vtable(v)));
  }
  TValue mm = v_metamethod(L, v, "__len");
  if (ttisfunction(mm)) return value_call_meta1(L, mm, v, tv_nil(), 1);
  lua_typeerror(L, v, "get length of", desc);
}

TString *v_tostring(lua_State *L, TValue v) {
  switch (v.tt) {
    case TV_NIL: return ts_newz(L->vm, "nil");
    case TV_BOOL: return ts_newz(L->vm, v.u.b ? "true" : "false");
    case TV_INT: case TV_NUM: return v_num2str(L->vm, v);
    case TV_STR: return vstr(v);
    default: break;
  }
  TValue mm = v_metamethod(L, v, "__tostring");
  if (!ttisnil(mm)) {
    if (!ttisfunction(mm)) lua_runerror(L, "'__tostring' must return a string");
    TValue r = value_call_meta1(L, mm, v, tv_nil(), 1);
    if (r.tt != TV_STR) lua_runerror(L, "'__tostring' must return a string");
    return vstr(r);
  }
  char buf[64];
  snprintf(buf, sizeof(buf), "%s: %p", v_typename(v), v.u.gc);
  return ts_newz(L->vm, buf);
}
