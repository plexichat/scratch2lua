/* vm_index.h - table index fast paths used by the VM dispatch loop.
 *
 * Included only by vm.c so the noinline slow wrappers stay private to the
 * interpreter translation unit while keeping vm.c under the file-size limit.
 */
#ifndef SLC_VM_INDEX_H
#define SLC_VM_INDEX_H

#include "vm_internal.h"

/* Dense array index for an integer or an integral float key. */
SLC_INLINE int array_index_of(TValue k, int asize, int64_t *out) {
  if (k.tt == TV_INT) {
    int64_t i = k.u.i;
    if (i >= 1 && i <= asize) { *out = i; return 1; }
    return 0;
  }
  if (k.tt == TV_NUM) {
    double d = k.u.n;
    if (d >= 1.0 && d <= (double)asize) {
      int64_t i = (int64_t)d;
      if ((double)i == d) { *out = i; return 1; }
    }
  }
  return 0;
}

static __attribute__((noinline)) TValue getindex_slow(lua_State *L, TValue t, TValue k) {
  return v_getindex(L, t, k, "");
}

SLC_INLINE TValue getindex_fast(lua_State *L, TValue t, TValue k) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      TableNode *n = table_find_node(tb, k, ts_hash_fast(vstr(k)));
      if (n) {
        TValue v = n->value;
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else if (tb->meta.tt == TV_NIL) {
        return tv_nil();
      }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        TValue v = tb->array[i - 1];
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else {
        TValue v = table_get(tb, k);
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      }
    }
  }
  return getindex_slow(L, t, k);
}

SLC_INLINE void setindex_fast(lua_State *L, TValue t, TValue k, TValue v) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      TableNode *n = table_find_node(tb, k, ts_hash_fast(vstr(k)));
      if (n && !ttisnil(n->value)) {
        n->value = v;
        if (v.tt >= TV_STR) tb->gc.pad |= TABLE_GC_HASH;
        return;
      }
      if (tb->meta.tt == TV_NIL) { table_set(L, tb, k, v); return; }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        if (tb->meta.tt == TV_NIL || !ttisnil(tb->array[i - 1])) {
          tb->array[i - 1] = v;
          if (v.tt >= TV_STR) tb->gc.pad |= TABLE_GC_ARRAY;
          return;
        }
      } else if (tb->meta.tt == TV_NIL) {
        table_set(L, tb, k, v);
        return;
      } else if (table_set_if_present(tb, k, v)) {
        return;
      }
    }
  }
  v_setindex(L, t, k, v, "");
}

/* v_getindex with the descriptor resolved only when the lookup fails. A raw
 * hit is the answer even when the table has a metatable: __index only runs
 * for a missing key. Target objects carry a metatable for computed properties
 * and methods, yet every stable field (n, vars, lists, methods) is a raw
 * field, so this keeps the hot self.n / self:method reads off the slow path. */
static __attribute__((noinline)) TValue getindex_r_slow(lua_State *L, TValue t, TValue k,
                                                       VMFrame *f, int reg) {
  char buf[96];
  return v_getindex(L, t, k, vm_reg_desc_internal(f, reg, buf, sizeof(buf)));
}

/* Kept out of the VM loop so its 96-byte descriptor buffer does not enlarge
 * every frame's stack allocation. */
static __attribute__((noinline)) TValue bnot_slow(lua_State *L, TValue b, VMFrame *f, int reg) {
  char d[96];
  return v_bnot(L, b, vm_reg_desc_internal(f, reg, d, sizeof(d)));
}

SLC_INLINE TValue getindex_r(lua_State *L, TValue t, TValue k, VMFrame *f, int reg) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      uint32_t kh = ts_hash_fast(vstr(k));
      TableNode *n = table_find_node(tb, k, kh);
      if (n) {
        TValue v = n->value;
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else if (tb->meta.tt == TV_NIL) {
        return tv_nil();
      }
      if (tb->meta.tt == TV_TABLE) {
        Table *mt = vtable(tb->meta);
        TString *mmi = L->vm->mm_index;
        TableNode *mn = table_find_node(mt, tv_str(mmi), ts_hash_fast(mmi));
        TValue idx = mn != NULL ? mn->value : tv_nil();
        if (idx.tt == TV_TABLE) {
          Table *it = vtable(idx);
          TableNode *rn = table_find_node(it, k, kh);
          TValue v = rn != NULL ? rn->value : tv_nil();
          if (!ttisnil(v) || it->meta.tt == TV_NIL) return v;
        }
      }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        TValue v = tb->array[i - 1];
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else {
        TValue v = table_get(tb, k);
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      }
      /* A raw miss on a table whose metatable's __index is itself a table is
       * the common method/property lookup (Vec.__index = Vec). Resolve it here
       * instead of redoing the raw lookup inside v_getindex. */
      if (tb->meta.tt == TV_TABLE) {
        Table *mt = vtable(tb->meta);
        TValue idx = table_get(mt, tv_str(L->vm->mm_index));
        if (idx.tt == TV_TABLE) {
          Table *it = vtable(idx);
          TValue v = table_get(it, k);
          if (!ttisnil(v) || it->meta.tt == TV_NIL) return v;
        }
      }
    }
  }
  return getindex_r_slow(L, t, k, f, reg);
}

#endif
