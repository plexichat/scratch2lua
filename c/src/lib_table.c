#include "lua.h"

#include <stdlib.h>
#include <string.h>

static int table_insert(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  int64_t len = table_len(t);
  if (nargs == 2) {
    table_set(L, t, tv_int(len + 1), args[1]);
    return 0;
  }
  if (nargs < 3) lua_argerror(L, 2, "wrong number of arguments to 'insert'");
  int64_t pos = lua_checkinteger(L, args, nargs, 2);
  if (pos < 1 || pos > len + 1) lua_runerror(L, "position out of bounds");
  for (int64_t i = len; i >= pos; i--)
    table_set(L, t, tv_int(i + 1), table_get(t, tv_int(i)));
  table_set(L, t, tv_int(pos), args[2]);
  return 0;
}

static int table_remove(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  int64_t len = table_len(t);
  int64_t pos = nargs >= 2 ? lua_checkinteger(L, args, nargs, 2) : len;
  if (pos < 0 || pos > len) {
    if (pos == 0 && len == 0) { lua_ts_push(L, tv_nil()); return 1; }
    lua_runerror(L, "position out of bounds");
  }
  if (pos == 0) { lua_ts_push(L, tv_nil()); return 1; }
  TValue v = table_get(t, tv_int(pos));
  for (int64_t i = pos; i < len; i++)
    table_set(L, t, tv_int(i), table_get(t, tv_int(i + 1)));
  table_set(L, t, tv_int(len), tv_nil());
  lua_ts_push(L, v);
  return 1;
}

static inline void concat_add(Buf *b, const char *s, size_t len) {
  if (!len) return;
  if (b->len + len + 1 <= b->cap) {
    memcpy(b->b + b->len, s, len);
    b->len += len;
    b->b[b->len] = '\0';
  } else {
    buf_add(b, s, len);
  }
}

static int table_concat(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  size_t seplen = 0;
  const char *sep = lua_optlstring(L, args, nargs, 2, "", &seplen);
  int64_t i = lua_optinteger(L, args, nargs, 3, 1);
  int64_t j = nargs >= 4 && !ttisnil(args[3]) ? lua_checkinteger(L, args, nargs, 4) : (int64_t)table_len(t);
  Buf b;
  buf_init(&b, L->vm);
  int64_t asize = t->asize;
  for (int64_t k = i; k <= j; k++) {
    TValue v = (k >= 1 && k <= asize) ? t->array[k - 1] : table_get(t, tv_int(k));
    if (v.tt == TV_STR) {
      concat_add(&b, vstr(v)->data, vstr(v)->len);
    } else if (v.tt == TV_INT || v.tt == TV_NUM) {
      TString *s = v_num2str(L->vm, v);
      concat_add(&b, s->data, s->len);
    } else {
      lua_runerror(L, "invalid value (%s) at index %lld in table for 'concat'",
                   v_typename(v), (long long)k);
    }
    if (k < j) concat_add(&b, sep, seplen);
  }
  TString *r = buf_str(&b);
  buf_free(&b);
  lua_ts_push(L, tv_str(r));
  return 1;
}

static int sort_less(lua_State *L, TValue comp, TValue a, TValue b) {
  if (ttisnil(comp)) return v_lessthan(L, a, b, 0, NULL, NULL);
  if (comp.tt == TV_LCLOSURE) {
    TValue args[2] = {a, b};
    TValue r;
    vm_call_lua(L, vcl(comp), args, 2, &r, 1);
    return truthy(r);
  }
  int base = L->tstop;
  lua_ts_push(L, comp);
  int abase = L->tstop;
  lua_ts_push(L, a);
  lua_ts_push(L, b);
  lua_call_at(L, comp, abase, 2);
  TValue r = L->tstop > abase ? L->ts[abase] : tv_nil();
  lua_pop_to(L, base);
  return truthy(r);
}

/* Sorting a sequence touches the array part directly; only a key past the
 * array part needs the generic table path. */
static inline TValue sort_get(Table *t, int64_t i) {
  if (i >= 1 && i <= t->asize) return t->array[i - 1];
  return table_get(t, tv_int(i));
}

static inline void sort_set(lua_State *L, Table *t, int64_t i, TValue v) {
  if (i >= 1 && i <= t->asize) {
    t->array[i - 1] = v;
    return;
  }
  table_set(L, t, tv_int(i), v);
}

static void sort_swap(lua_State *L, Table *t, int64_t i, int64_t j) {
  TValue a = sort_get(t, i);
  TValue b = sort_get(t, j);
  sort_set(L, t, i, b);
  sort_set(L, t, j, a);
}

static void insertion_sort(lua_State *L, Table *t, int64_t lo, int64_t hi, TValue comp) {
  for (int64_t i = lo + 1; i <= hi; i++) {
    TValue v = sort_get(t, i);
    int64_t j = i - 1;
    while (j >= lo && sort_less(L, comp, v, sort_get(t, j))) {
      sort_set(L, t, j + 1, sort_get(t, j));
      j--;
    }
    sort_set(L, t, j + 1, v);
  }
}

static void quick_sort(lua_State *L, Table *t, int64_t lo, int64_t hi, TValue comp) {
  while (hi - lo > 16) {
    int64_t mid = lo + (hi - lo) / 2;
    TValue a = sort_get(t, lo);
    TValue b = sort_get(t, mid);
    TValue c = sort_get(t, hi);
    if (sort_less(L, comp, b, a)) {
      if (sort_less(L, comp, c, b)) sort_swap(L, t, lo, mid);
      else if (sort_less(L, comp, c, a)) sort_swap(L, t, lo, hi);
    } else {
      if (sort_less(L, comp, c, b)) {
        if (sort_less(L, comp, c, a)) sort_swap(L, t, lo, hi);
        else sort_swap(L, t, mid, hi);
      }
    }
    TValue pivot = sort_get(t, mid);
    int64_t i = lo, j = hi;
    while (i <= j) {
      while (sort_less(L, comp, sort_get(t, i), pivot)) i++;
      while (sort_less(L, comp, pivot, sort_get(t, j))) j--;
      if (i <= j) {
        if (i < j) sort_swap(L, t, i, j);
        i++;
        j--;
      }
    }
    if (j - lo < hi - i) {
      if (lo < j) quick_sort(L, t, lo, j, comp);
      lo = i;
    } else {
      if (i < hi) quick_sort(L, t, i, hi, comp);
      hi = j;
    }
  }
  if (lo < hi) insertion_sort(L, t, lo, hi, comp);
}

static int table_sort(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  TValue comp = nargs >= 2 ? args[1] : tv_nil();
  if (!ttisnil(comp) && !ttisfunction(comp)) lua_argerror(L, 2, "function expected");
  int64_t n = table_len(t);
  if (n > 1) quick_sort(L, t, 1, n, comp);
  return 0;
}

static int table_unpack(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  int64_t i = lua_optinteger(L, args, nargs, 2, 1);
  int64_t j = nargs >= 3 && !ttisnil(args[2]) ? lua_checkinteger(L, args, nargs, 3) : (int64_t)table_len(t);
  int n = 0;
  if (i <= j) {
    if ((uint64_t)(j - i) > 1000000u) lua_runerror(L, "too many results to unpack");
    for (int64_t k = i; k <= j; k++) {
      lua_ts_push(L, table_get(t, tv_int(k)));
      n++;
    }
  }
  return n;
}

static int table_pack(lua_State *L, TValue *args, int nargs) {
  Table *t = table_new(L->vm);
  table_ensure_array(t, nargs);
  for (int i = 0; i < nargs; i++) table_set(L, t, tv_int(i + 1), args[i]);
  table_setstr(L->vm, t, "n", tv_int(nargs));
  lua_ts_push(L, tv_table(t));
  return 1;
}

static int table_move(lua_State *L, TValue *args, int nargs) {
  Table *a1 = lua_checktable(L, args, nargs, 1);
  int64_t f = lua_checkinteger(L, args, nargs, 2);
  int64_t e = lua_checkinteger(L, args, nargs, 3);
  int64_t t = lua_checkinteger(L, args, nargs, 4);
  Table *a2 = (nargs >= 5 && !ttisnil(args[4])) ? lua_checktable(L, args, nargs, 5) : a1;
  if (e >= f) {
    if (t > e || t <= f || a1 != a2) {
      for (int64_t i = 0; i <= e - f; i++)
        table_set(L, a2, tv_int(t + i), table_get(a1, tv_int(f + i)));
    } else {
      for (int64_t i = e - f; i >= 0; i--)
        table_set(L, a2, tv_int(t + i), table_get(a1, tv_int(f + i)));
    }
  }
  lua_ts_push(L, tv_table(a2));
  return 1;
}

void lua_open_table(lua_State *L) {
  Table *t = table_new(L->vm);
  table_setstr(L->vm, L->vm->globals, "table", tv_table(t));
  lua_register_field(L->vm, t, "insert", table_insert);
  lua_register_field(L->vm, t, "remove", table_remove);
  lua_register_field(L->vm, t, "concat", table_concat);
  lua_register_field(L->vm, t, "sort", table_sort);
  lua_register_field(L->vm, t, "unpack", table_unpack);
  lua_register_field(L->vm, t, "pack", table_pack);
  lua_register_field(L->vm, t, "move", table_move);
}
