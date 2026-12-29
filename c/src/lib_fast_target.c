/* lib_fast_target.c - native fast paths for the scratch target methods.
 *
 * The stdlib is plain Lua and runs unchanged on stock Lua 5.4.  When it runs
 * on this engine, lua_open_base installs a `__s2l_fast` table of C closures
 * and scratch.lua binds them over the Lua implementations.  The C versions
 * must produce exactly the same values as the Lua ones: the trace oracle
 * compares frames byte for byte.
 */
#include "lib_fast.h"
#include "lib_fast_pen.h"

#include <stdlib.h>

/* Field slots for the per-table node cache.  Each table kind keeps its own
 * cache, so a slot only has to be unique within the table it is used on. */
enum {
  SLOT_STATE = 0,
  SLOT_X, SLOT_Y, SLOT_PEN, SLOT_RUNTIME, SLOT_IS_STAGE, SLOT_PEN_DOWN,
  SLOT_FENCE_VERSION, SLOT_APPEARANCE_VERSION, SLOT_FENCE_SW, SLOT_FENCE_SH,
  SLOT_FENCE_A, SLOT_FENCE_B, SLOT_FENCE_C, SLOT_FENCE_D,
  SLOT_PEN_FX_X, SLOT_PEN_FX, SLOT_PEN_FY_Y, SLOT_PEN_FY,
  SLOT_PEN_ACTIVE, SLOT_PEN_MERGE, SLOT_PEN_STORE, SLOT_PEN_COUNT, SLOT_PEN_HASH,
  SLOT_PEN_FLAT, SLOT_PEN_N, SLOT_PEN_SEGMENTS,
  SLOT_DOWN, SLOT_DOWN_X, SLOT_DOWN_Y, SLOT_CS, SLOT_DECIMAL, SLOT_SIZE,
  SLOT_TRANSPARENCY, SLOT_LAST_COLOR, SLOT_COLOR_CACHE, SLOT_COLOR_CACHE_COUNT,
  SLOT_FENCING, SLOT_STAGE_WIDTH, SLOT_STAGE_HEIGHT,
  SLOT_COUNT
};

typedef struct fast_fields {
  Table *table;
  TableNode *nodes;
  int32_t nnode;
  int32_t nused;
  int32_t lastfree;
  TableNode *slot[SLOT_COUNT];
} fast_fields;

enum { FF_OBJ = 0, FF_STATE, FF_CONFIG, FF_RUNTIME, FF_PEN, FF_COUNT };

/* Resolve `k` in `t` through the cache.  The table's node array is checked
 * for a rebuild, and the cached node for its key because inserting another
 * key can move a node inside the same array. */
static __attribute__((noinline)) void ff_reset(fast_fields *ff, Table *t) {
  ff->table = t;
  ff->nodes = t->node;
  ff->nnode = t->nnode;
  ff->nused = t->nused;
  ff->lastfree = t->lastfree;
  memset(ff->slot, 0, sizeof(ff->slot));
}

static __attribute__((noinline)) TableNode *ff_lookup(fast_fields *ff, Table *t, TString *k,
                                                      int slot) {
  TableNode *n = table_find_node(t, tv_str(k), ts_hash_fast(k));
  ff->slot[slot] = n;
  return n;
}

SLC_INLINE TableNode *ff_node(fast_fields *ff, Table *t, TString *k, int slot) {
  if (__builtin_expect(ff->table != t || ff->nodes != t->node || ff->nnode != t->nnode ||
                       ff->nused != t->nused || ff->lastfree != t->lastfree, 0))
    ff_reset(ff, t);
  TableNode *n = ff->slot[slot];
  if (__builtin_expect(n != NULL && n->key.tt == TV_STR && (TString *)n->key.u.gc == k, 1))
    return n;
  return ff_lookup(ff, t, k, slot);
}

SLC_INLINE TValue ff_get(fast_fields *ff, Table *t, TString *k, int slot) {
  TableNode *n = ff_node(ff, t, k, slot);
  return n != NULL ? n->value : tv_nil();
}

static __attribute__((noinline)) void ff_insert(lua_State *L, fast_fields *ff, Table *t,
                                                TString *k, TValue v) {
  ff->table = NULL;
  table_set(L, t, tv_str(k), v);
}

SLC_INLINE void ff_set(lua_State *L, fast_fields *ff, Table *t, TString *k, int slot,
                       TValue v) {
  TableNode *n = ff_node(ff, t, k, slot);
  if (__builtin_expect(n != NULL && !ttisnil(n->value), 1)) {
    n->value = v;
    if (v.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
    return;
  }
  ff_insert(L, ff, t, k, v);
}

/* The helpers below skip the per-field cache metadata check when the caller
 * has already verified `t` and no operation since could have rebuilt its node
 * array or moved a node.  Inserting a key changes nused/lastfree, so a ready
 * cache's slot pointers stay valid and need no per-field key check. */
SLC_INLINE int ff_ready(const fast_fields *ff, const Table *t) {
  return ff->table == t && ff->nodes == t->node && ff->nnode == t->nnode &&
         ff->nused == t->nused && ff->lastfree == t->lastfree;
}

SLC_INLINE TableNode *ff_hit(const fast_fields *ff, int slot) {
  return ff->slot[slot];
}

static __attribute__((noinline)) TValue ff_get_slow(fast_fields *ff, Table *t, TString *k,
                                                    int slot) {
  return ff_get(ff, t, k, slot);
}

static __attribute__((noinline)) void ff_set_slow(lua_State *L, fast_fields *ff, Table *t,
                                                  TString *k, int slot, TValue v) {
  ff_set(L, ff, t, k, slot, v);
}

SLC_INLINE TValue ff_get_r(fast_fields *ff, Table *t, TString *k, int slot, int ready) {
  if (__builtin_expect(ready, 1)) {
    TableNode *n = ff_hit(ff, slot);
    if (__builtin_expect(n != NULL, 1)) return n->value;
  }
  return ff_get_slow(ff, t, k, slot);
}

SLC_INLINE void ff_set_r(lua_State *L, fast_fields *ff, Table *t, TString *k, int slot,
                         TValue v, int *ready) {
  if (__builtin_expect(*ready, 1)) {
    TableNode *n = ff_hit(ff, slot);
    if (__builtin_expect(n != NULL, 1)) {
      n->value = v;
      if (v.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
      return;
    }
  }
  ff_set_slow(L, ff, t, k, slot, v);
  *ready = 0;
}

typedef struct fast_state {
  TString *k_state, *k_x, *k_y, *k_pen, *k_pen_down, *k_is_stage, *k_runtime;
  TString *k_pen_count, *k_pen_hash, *k_pen_flat, *k_pen_n, *k_pen_segments;
  TString *k_pen_store, *k_pen_active, *k_pen_merge;
  TString *k_down, *k_color, *k_saturation, *k_brightness, *k_transparency;
  TString *k_shade, *k_size, *k_r, *k_g, *k_b, *k_decimal, *k_last_color, *k_cs;
  TString *k_color_cache, *k_color_cache_count, *k_down_x, *k_down_y;
  TString *k_fence_version, *k_appearance_version, *k_fence_sw, *k_fence_sh;
  TString *k_fence_a, *k_fence_b, *k_fence_c, *k_fence_d;
  TString *k_pen_fx_x, *k_pen_fx, *k_pen_fy_y, *k_pen_fy;
  TString *k_fencing, *k_stage_width, *k_stage_height;
  Table *fence_state;
  TValue fence_version, fence_sw, fence_sh;
  TValue fence_x_lo, fence_x_hi, fence_y_lo, fence_y_hi;
  TValue fence_x_min, fence_x_max, fence_y_min, fence_y_max;
  fast_fields ff[FF_COUNT];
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
  KEY(k_pen_flat, "pen_flat");
  KEY(k_pen_n, "pen_n");
  KEY(k_pen_segments, "pen_segments");
  KEY(k_pen_store, "pen_store");
  KEY(k_pen_active, "pen_active");
  KEY(k_pen_merge, "pen_merge");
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
  KEY(k_cs, "cs");
  KEY(k_color_cache, "_color_cache");
  KEY(k_color_cache_count, "_color_cache_count");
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
  KEY(k_fencing, "fencing");
  KEY(k_stage_width, "stage_width");
  KEY(k_stage_height, "stage_height");
#undef KEY
  return fs;
}

static fast_state *fast_state_of(CClosure *c) {
  return (fast_state *)((Userdata *)c->up[1].u.gc)->data;
}

SLC_INLINE Table *fast_state_obj(fast_state *fs, TValue obj) {
  if (obj.tt != TV_TABLE) return NULL;
  Table *t = vtable(obj);
  fast_fields *of = &fs->ff[FF_OBJ];
  if (__builtin_expect(ff_ready(of, t), 1)) {
    TableNode *n = ff_hit(of, SLOT_STATE);
    if (__builtin_expect(n != NULL, 1)) {
      TValue st = n->value;
      return st.tt == TV_TABLE ? vtable(st) : NULL;
    }
  }
  TValue st = ff_get_slow(of, t, fs->k_state, SLOT_STATE);
  return st.tt == TV_TABLE ? vtable(st) : NULL;
}

SLC_INLINE int tv_is_num(TValue v) {
  return v.tt == TV_INT || v.tt == TV_NUM;
}

SLC_INLINE int same_stored_value(TValue a, TValue b) {
  if (a.tt != b.tt) return 0;
  if (a.tt == TV_NUM) {
    uint64_t ba, bb;
    memcpy(&ba, &a.u.n, sizeof(ba));
    memcpy(&bb, &b.u.n, sizeof(bb));
    return ba == bb;
  }
  return key_equal_fast(a, b);
}

/* floor(v * 1000) with Lua's integer/float arithmetic rules. */
SLC_INLINE TValue pen_fixed(TValue v) {
  if (v.tt == TV_INT) return tv_int((int64_t)((uint64_t)v.u.i * 1000u));
  double scaled = v.u.n * 1000.0;
  if (scaled >= -9223372036854775808.0 && scaled < 9223372036854775808.0) {
    int64_t i = (int64_t)scaled;
    return tv_int((double)i > scaled ? i - 1 : i);
  }
  return tv_num(floor(scaled));
}

static __attribute__((noinline)) int fast_fallback(lua_State *L, CClosure *c, TValue *args,
                                                   int nargs) {
  TValue fb = c->up[2];
  int base = L->tstop;
  int oldcstate = L->cstate;
  L->cstate = 1 | ((oldcstate & 1) << 1);
  L->cframes++;
  lua_ts_reserve(L, nargs);
  for (int i = 0; i < nargs; i++) L->ts[base + i] = args[i];
  L->tstop = base + nargs;
  lua_call_at(L, fb, base, nargs);
  L->cframes--;
  L->cstate = oldcstate;
  return L->tstop - base;
}

static __attribute__((noinline)) int fence_cache_fill(fast_state *fs, Table *state, TValue ver,
                                                      TValue sw, TValue sh, int sready) {
  fast_fields *sf = &fs->ff[FF_STATE];
  TValue av = ff_get_r(sf, state, fs->k_fence_a, SLOT_FENCE_A, sready);
  TValue bv = ff_get_r(sf, state, fs->k_fence_b, SLOT_FENCE_B, sready);
  TValue cv = ff_get_r(sf, state, fs->k_fence_c, SLOT_FENCE_C, sready);
  TValue dv = ff_get_r(sf, state, fs->k_fence_d, SLOT_FENCE_D, sready);
  if (!tv_is_num(av) || !tv_is_num(bv) || !tv_is_num(cv) || !tv_is_num(dv) ||
      !tv_is_num(sw) || !tv_is_num(sh))
    return 0;
  double fa = tv_double(av);
  double fb = tv_double(bv);
  double fc = tv_double(cv);
  double fd = tv_double(dv);
  fs->fence_state = state;
  fs->fence_version = ver;
  fs->fence_sw = sw;
  fs->fence_sh = sh;
  fs->fence_x_lo = tv_num(-fa);
  fs->fence_x_hi = tv_num(fb);
  fs->fence_y_lo = tv_num(-fc);
  fs->fence_y_hi = tv_num(fd);
  fs->fence_x_min = fast_ceil_value(tv_num(-fa));
  fs->fence_x_max = fast_floor_value(tv_num(fb));
  fs->fence_y_min = fast_ceil_value(tv_num(-fc));
  fs->fence_y_max = fast_floor_value(tv_num(fd));
  return 1;
}

SLC_INLINE int fence_cache_valid(fast_state *fs, Table *config, Table *state, int *fenced,
                                 int sready) {
  fast_fields *cf = &fs->ff[FF_CONFIG];
  fast_fields *sf = &fs->ff[FF_STATE];
  int cready = ff_ready(cf, config);
  if (!truthy(ff_get_r(cf, config, fs->k_fencing, SLOT_FENCING, cready))) {
    *fenced = 0;
    return 1;
  }
  TValue sw = ff_get_r(cf, config, fs->k_stage_width, SLOT_STAGE_WIDTH, cready);
  TValue sh = ff_get_r(cf, config, fs->k_stage_height, SLOT_STAGE_HEIGHT, cready);
  TValue ver = ff_get_r(sf, state, fs->k_fence_version, SLOT_FENCE_VERSION, sready);
  if (!key_equal_fast(ver, ff_get_r(sf, state, fs->k_appearance_version,
                                     SLOT_APPEARANCE_VERSION, sready)) ||
      !key_equal_fast(ff_get_r(sf, state, fs->k_fence_sw, SLOT_FENCE_SW, sready), sw) ||
      !key_equal_fast(ff_get_r(sf, state, fs->k_fence_sh, SLOT_FENCE_SH, sready), sh))
    return 0;
  *fenced = 1;
  if (fs->fence_state == state && key_equal_fast(fs->fence_version, ver) &&
      key_equal_fast(fs->fence_sw, sw) && key_equal_fast(fs->fence_sh, sh))
    return 1;
  return fence_cache_fill(fs, state, ver, sw, sh, sready);
}

/* Store eight consecutive pen slots starting at n.  The normal flat array
 * has no hash keys, so one capacity reservation matches the repeated
 * table_set growth and writes the slots directly. */
static int pen_flat_put(Table *flat, int64_t n, const TValue *vals) {
  const int64_t max_key = (int64_t)1 << 30;
  if (n < 0 || n > max_key - 8) return 0;
  if (ttisnil(vals[5]) || ttisnil(vals[6])) return 0;
  if (n + 8 <= flat->asize) {
    TValue *a = flat->array + n;
    for (int i = 0; i < 8; i++) a[i] = vals[i];
  } else if (flat->asize >= n && flat->nused == 0) {
    int oldcap = flat->acap;
    int need = (int)(n + 8);
    if (need > oldcap) {
      int ncap = oldcap ? oldcap : 4;
      while (ncap < need) ncap *= 2;
      TValue *na = (TValue *)gc_block_alloc((size_t)ncap * sizeof(TValue));
      if (oldcap) memcpy(na, flat->array, (size_t)oldcap * sizeof(TValue));
      for (int i = oldcap; i < ncap; i++) na[i] = tv_nil();
      gc_block_free(flat->array, (size_t)oldcap * sizeof(TValue));
      flat->array = na;
      flat->acap = ncap;
    }
    flat->asize = need;
    TValue *a = flat->array + n;
    for (int i = 0; i < 8; i++) a[i] = vals[i];
  } else {
    return 0;
  }
  if (vals[5].tt >= TV_STR || vals[6].tt >= TV_STR) flat->gc.pad |= TABLE_GC_ARRAY;
  return 1;
}

static __attribute__((noinline)) void pen_set_color_fields_slow(lua_State *L, fast_state *fs,
                                                                Table *pen, TValue cs,
                                                                TValue transp, TValue dec,
                                                                TValue color) {
  fast_fields *pf = &fs->ff[FF_PEN];
  ff_set(L, pf, pen, fs->k_cs, SLOT_CS, cs);
  ff_set(L, pf, pen, fs->k_transparency, SLOT_TRANSPARENCY, transp);
  ff_set(L, pf, pen, fs->k_decimal, SLOT_DECIMAL, dec);
  ff_set(L, pf, pen, fs->k_last_color, SLOT_LAST_COLOR, color);
}

/* Write pen.cs, transparency, _decimal and _last_color in one cache validation. */
SLC_INLINE void pen_set_color_fields(lua_State *L, fast_state *fs, Table *pen, TValue cs,
                                     TValue transp, TValue dec, TValue color, int pready) {
  fast_fields *pf = &fs->ff[FF_PEN];
  if (__builtin_expect(pready, 1)) {
    TableNode *ncs = ff_hit(pf, SLOT_CS);
    TableNode *ntr = ff_hit(pf, SLOT_TRANSPARENCY);
    TableNode *ndec = ff_hit(pf, SLOT_DECIMAL);
    TableNode *nlast = ff_hit(pf, SLOT_LAST_COLOR);
    if (__builtin_expect(ncs && ntr && ndec && nlast, 1)) {
      ncs->value = cs;
      if (!key_equal_fast(ntr->value, transp)) ntr->value = transp;
      ndec->value = dec;
      nlast->value = color;
      if (cs.tt >= TV_STR || transp.tt >= TV_STR || dec.tt >= TV_STR || color.tt >= TV_STR)
        pen->gc.pad |= TABLE_GC_HASH;
      return;
    }
  }
  pen_set_color_fields_slow(L, fs, pen, cs, transp, dec, color);
}

static __attribute__((noinline)) int fast_pen_record(lua_State *L, fast_state *fs, Table *state,
                                                     Table *runtime, Table *pen,
                                                     TValue old_xv, TValue old_yv,
                                                     TValue new_xv, TValue new_yv,
                                                     TValue colorv, int sready, int rready,
                                                     int pready) {
  fast_fields *sf = &fs->ff[FF_STATE];
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  fast_fields *pf = &fs->ff[FF_PEN];
  TValue sizev = ff_get_r(pf, pen, fs->k_size, SLOT_SIZE, pready);
  if (!tv_is_num(sizev)) return 1;
  TValue transp = ff_get_r(pf, pen, fs->k_transparency, SLOT_TRANSPARENCY, pready);
  if (!tv_is_num(transp)) return 1;
  int store = truthy(ff_get_r(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE, rready));
  TValue segv = tv_nil(), nv = tv_nil();
  Table *flat = NULL;
  int64_t n = 0;
  if (store) {
    segv = ff_get_r(rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS, rready);
    if (!tv_is_num(segv)) return 1;
    if (tv_double(segv) < 200000.0) {
      TValue flatv = ff_get_r(rf, runtime, fs->k_pen_flat, SLOT_PEN_FLAT, rready);
      if (flatv.tt != TV_TABLE) return 1;
      flat = vtable(flatv);
      nv = ff_get_r(rf, runtime, fs->k_pen_n, SLOT_PEN_N, rready);
      if (nv.tt == TV_INT) n = nv.u.i;
      else if (nv.tt == TV_NUM && nv.u.n >= -9223372036854775808.0 &&
               nv.u.n < 9223372036854775808.0) {
        n = (int64_t)nv.u.n;
        if ((double)n != nv.u.n) return 1;
      } else return 1;
    }
  }
  ff_set_r(L, rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT,
           num_add(ff_get_r(rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT, rready), tv_int(1)),
           &rready);
  TValue old_fx, old_fy;
  if (key_equal_fast(ff_get_r(sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, sready), old_xv)) {
    old_fx = ff_get_r(sf, state, fs->k_pen_fx, SLOT_PEN_FX, sready);
  } else {
    old_fx = pen_fixed(old_xv);
    ff_set_r(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, old_xv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, old_fx, &sready);
  }
  if (key_equal_fast(ff_get_r(sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, sready), old_yv)) {
    old_fy = ff_get_r(sf, state, fs->k_pen_fy, SLOT_PEN_FY, sready);
  } else {
    old_fy = pen_fixed(old_yv);
    ff_set_r(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, old_yv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, old_fy, &sready);
  }
  TValue new_fx, new_fy;
  if (key_equal_fast(new_xv, old_xv)) {
    new_fx = old_fx;
  } else {
    new_fx = pen_fixed(new_xv);
    ff_set_r(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, new_xv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, new_fx, &sready);
  }
  if (key_equal_fast(new_yv, old_yv)) {
    new_fy = old_fy;
  } else {
    new_fy = pen_fixed(new_yv);
    ff_set_r(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, new_yv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, new_fy, &sready);
  }
  TValue hash;
  if (old_fx.tt == TV_INT && old_fy.tt == TV_INT && new_fx.tt == TV_INT &&
      new_fy.tt == TV_INT && colorv.tt == TV_INT && sizev.tt == TV_INT) {
    int64_t h = (int64_t)((uint64_t)old_fx.u.i + (uint64_t)old_fy.u.i * 7 +
                          (uint64_t)new_fx.u.i * 13 + (uint64_t)new_fy.u.i * 31 +
                          (uint64_t)colorv.u.i * 37 + (uint64_t)sizev.u.i * 101);
    hash = tv_int(h);
  } else {
    double h = tv_double(old_fx) + tv_double(old_fy) * 7.0 + tv_double(new_fx) * 13.0 +
               tv_double(new_fy) * 31.0 + tv_double(colorv) * 37.0 + tv_double(sizev) * 101.0;
    hash = tv_num(h);
  }
  TValue hmod;
  if (hash.tt == TV_INT) {
    int64_t hv = hash.u.i;
    if (hv >= 0 && hv < 2147483647LL) {
      hmod = hash;
    } else {
      int64_t m = hv % 2147483647LL;
      if (m < 0) m += 2147483647LL;
      hmod = tv_int(m);
    }
  } else {
    double hv = hash.u.n;
    if (hv >= 0.0 && hv < 2147483647.0) {
      hmod = hash;
    } else {
      double m = fmod(hv, 2147483647.0);
      if (m != 0 && m < 0) m += 2147483647.0;
      hmod = tv_num(m);
    }
  }
  TValue sum = num_add(ff_get_r(rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH, rready), hmod);
  if (tv_double(sum) >= 2147483647.0) {
    if (sum.tt == TV_INT) sum = tv_int(sum.u.i - 2147483647LL);
    else sum = tv_num(sum.u.n - 2147483647.0);
  }
  ff_set_r(L, rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH, sum, &rready);
  if (store && tv_double(segv) < 200000.0) {
    ff_set_r(L, rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS,
             num_add(segv, tv_int(1)), &rready);
    TValue vals[8] = {tv_int(1), old_xv, old_yv, new_xv, new_yv, colorv, sizev,
                      tv_num((100.0 - tv_double(transp)) / 100.0)};
    if (!pen_flat_put(flat, n, vals)) {
      for (int i = 0; i < 8; i++) table_set(L, flat, tv_int(n + 1 + i), vals[i]);
      sready = 0;
      rready = 0;
      pready = 0;
    }
    ff_set_r(L, rf, runtime, fs->k_pen_n, SLOT_PEN_N, num_add(nv, tv_int(8)), &rready);
  }
  return 0;
}

static __attribute__((noinline)) TValue fast_to_number_slow(TValue v) {
  if (v.tt == TV_STR) {
    TValue num;
    if (lua_str2num(vstr(v)->data, vstr(v)->len, &num))
      return is_nan(num) ? tv_int(0) : num;
  }
  return to_number_lua(v);
}

static int fast_set_xy(lua_State *L, fast_state *fs, Table *state,
                       TValue xv, TValue yv, int numeric, int fenced, int sready,
                       TValue old_xv, TValue old_yv, int have_old) {
  fast_fields *sf = &fs->ff[FF_STATE];
  if (!numeric) {
    if (xv.tt != TV_INT && xv.tt != TV_NUM) xv = fast_to_number_slow(xv);
    else if (xv.tt == TV_NUM && xv.u.n != xv.u.n) xv = tv_int(0);
    if (yv.tt != TV_INT && yv.tt != TV_NUM) yv = fast_to_number_slow(yv);
    else if (yv.tt == TV_NUM && yv.u.n != yv.u.n) yv = tv_int(0);
  } else {
    if (xv.tt == TV_NUM && xv.u.n != xv.u.n) xv = tv_int(0);
    if (yv.tt == TV_NUM && yv.u.n != yv.u.n) yv = tv_int(0);
  }
  if (fenced) {
    if (xv.tt == TV_NUM && yv.tt == TV_NUM) {
      double xd = xv.u.n, yd = yv.u.n;
      if (xd < fs->fence_x_lo.u.n) xv = fs->fence_x_min;
      else if (xd > fs->fence_x_hi.u.n) xv = fs->fence_x_max;
      if (yd < fs->fence_y_lo.u.n) yv = fs->fence_y_min;
      else if (yd > fs->fence_y_hi.u.n) yv = fs->fence_y_max;
    } else {
      if (fast_num_lt(xv, fs->fence_x_lo)) xv = fs->fence_x_min;
      else if (fast_num_lt(fs->fence_x_hi, xv)) xv = fs->fence_x_max;
      if (fast_num_lt(yv, fs->fence_y_lo)) yv = fs->fence_y_min;
      else if (fast_num_lt(fs->fence_y_hi, yv)) yv = fs->fence_y_max;
    }
  }
  if (!truthy(ff_get_r(sf, state, fs->k_pen_down, SLOT_PEN_DOWN, sready))) {
    if (have_old && same_stored_value(old_xv, xv) && same_stored_value(old_yv, yv)) return 0;
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    if (!have_old || !same_stored_value(old_yv, yv))
      ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  TValue rtv = ff_get_r(sf, state, fs->k_runtime, SLOT_RUNTIME, sready);
  if (rtv.tt != TV_TABLE) {
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    if (!have_old || !same_stored_value(old_yv, yv))
      ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  Table *runtime = vtable(rtv);
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  int rready = ff_ready(rf, runtime);
  if (!truthy(ff_get_r(rf, runtime, fs->k_pen_active, SLOT_PEN_ACTIVE, rready))) {
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    if (!have_old || !same_stored_value(old_yv, yv))
      ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  if (truthy(ff_get_r(rf, runtime, fs->k_pen_merge, SLOT_PEN_MERGE, rready)))
    return 1;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return 1;
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  if (!have_old) {
    old_xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
    old_yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  }
  if (!tv_is_num(old_xv) || !tv_is_num(old_yv)) return 1;
  if (key_equal_fast(old_xv, xv) && key_equal_fast(old_yv, yv)) return 0;
  TValue colorv = ff_get_r(pf, pen, fs->k_decimal, SLOT_DECIMAL, pready);
  if (!tv_is_num(colorv)) return 1;
  if (fast_pen_record(L, fs, state, runtime, pen, old_xv, old_yv, xv, yv, colorv,
                      sready, rready, pready))
    return 1;
  ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
  if (!same_stored_value(old_yv, yv))
    ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
  return 0;
}

static int fast_goto_xy(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  int fenced;
  if (!fence_cache_valid(fs, config, state, &fenced, sready))
    return fast_fallback(L, c, args, nargs);
  TValue x = nargs > 1 ? args[1] : tv_nil();
  TValue y = nargs > 2 ? args[2] : tv_nil();
  if (fast_set_xy(L, fs, state, x, y, 0, fenced, sready, tv_nil(), tv_nil(), 0))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_change_x(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  int fenced;
  if (!fence_cache_valid(fs, config, state, &fenced, sready))
    return fast_fallback(L, c, args, nargs);
  TValue step = nargs > 1 ? args[1] : tv_nil();
  if (step.tt != TV_INT && step.tt != TV_NUM) step = fast_to_number_slow(step);
  else if (step.tt == TV_NUM && step.u.n != step.u.n) step = tv_int(0);
  TValue old_xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  if (!tv_is_num(old_xv)) return fast_fallback(L, c, args, nargs);
  TValue old_yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  TValue nx = num_add(old_xv, step);
  if (fast_set_xy(L, fs, state, nx, old_yv, 1, fenced, sready, old_xv, old_yv, 1))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_pen_down(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  TValue xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  TValue yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  if (__builtin_expect(pready && sready, 1)) {
    TableNode *nd = ff_hit(pf, SLOT_DOWN);
    TableNode *npd = ff_hit(sf, SLOT_PEN_DOWN);
    TableNode *ndx = ff_hit(pf, SLOT_DOWN_X);
    TableNode *ndy = ff_hit(pf, SLOT_DOWN_Y);
    if (__builtin_expect(nd && npd && ndx && ndy, 1)) {
      nd->value = tv_bool(1);
      npd->value = tv_bool(1);
      ndx->value = xv;
      ndy->value = yv;
      if (xv.tt >= TV_STR || yv.tt >= TV_STR) pen->gc.pad |= TABLE_GC_HASH;
      return 0;
    }
  }
  ff_set_r(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(1), &pready);
  ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(1), &sready);
  ff_set_r(L, pf, pen, fs->k_down_x, SLOT_DOWN_X, xv, &pready);
  ff_set_r(L, pf, pen, fs->k_down_y, SLOT_DOWN_Y, yv, &pready);
  return 0;
}

static int fast_pen_up(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  if (!truthy(ff_get_r(pf, pen, fs->k_down, SLOT_DOWN, pready))) {
    if (__builtin_expect(sready, 1)) {
      TableNode *npd = ff_hit(sf, SLOT_PEN_DOWN);
      if (__builtin_expect(npd != NULL, 1)) {
        npd->value = tv_bool(0);
        return 0;
      }
    }
    ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0), &sready);
    return 0;
  }
  TValue xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  TValue yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  TValue dxv = ff_get_r(pf, pen, fs->k_down_x, SLOT_DOWN_X, pready);
  TValue dyv = ff_get_r(pf, pen, fs->k_down_y, SLOT_DOWN_Y, pready);
  if (key_equal_fast(xv, dxv) && key_equal_fast(yv, dyv)) {
    TValue rtv = ff_get_r(sf, state, fs->k_runtime, SLOT_RUNTIME, sready);
    if (rtv.tt == TV_TABLE) {
      Table *runtime = vtable(rtv);
      fast_fields *rf = &fs->ff[FF_RUNTIME];
      int rready = ff_ready(rf, runtime);
      if (truthy(ff_get_r(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE, rready)))
        return fast_fallback(L, c, args, nargs);
    }
  }
  if (__builtin_expect(pready && sready, 1)) {
    TableNode *nd = ff_hit(pf, SLOT_DOWN);
    TableNode *npd = ff_hit(sf, SLOT_PEN_DOWN);
    if (__builtin_expect(nd && npd, 1)) {
      nd->value = tv_bool(0);
      npd->value = tv_bool(0);
      return 0;
    }
  }
  ff_set_r(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(0), &pready);
  ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0), &sready);
  return 0;
}

static __attribute__((noinline)) int fast_pen_color_slow(lua_State *L, fast_state *fs, Table *pen,
                                                         TValue color, Table *cache,
                                                         int cache_lookup) {
  fast_fields *pf = &fs->ff[FF_PEN];
  TValue num = tv_int(0);
  int cacheable;
  int from_hex = 0;
  double r = 0, g = 0, b = 0, a = 255;
  if (color.tt == TV_INT) { num = color; cacheable = 1; }
  else if (color.tt == TV_NUM) {
    if (color.u.n != color.u.n) { num = tv_int(0); cacheable = 0; }
    else if (isinf(color.u.n)) return 0;
    else { num = color; cacheable = 1; }
  } else if (color.tt == TV_NIL) { num = tv_int(0); cacheable = 0; }
  else if (color.tt == TV_BOOL) { num = tv_int(color.u.b ? 1 : 0); cacheable = 1; }
  else if (color.tt == TV_STR) {
    TString *s = vstr(color);
    if (s->len > 0 && s->data[0] == '#') {
      if (!fast_pen_parse_hex_color(s, &r, &g, &b)) r = g = b = 0;
      a = 255;
      from_hex = 1;
      cacheable = 1;
    } else if (fast_has_radix_prefix(s->data, s->len)) {
      return 0;
    } else if (fast_tonumber(color, &num)) {
      if (is_nan(num)) num = tv_int(0);
      else if (num.tt == TV_NUM && isinf(num.u.n)) return 0;
      cacheable = 1;
    } else if (fast_pen_is_infinity_str(s)) {
      return 0;
    } else {
      num = tv_int(0);
      cacheable = 1;
    }
  } else {
    return 0;
  }
  if (!from_hex && num.tt == TV_INT &&
      (num.u.i > 9007199254740992LL || num.u.i < -9007199254740992LL))
    return 0;
  TValue cntv = tv_int(0);
  if (cache_lookup && cacheable && cache == NULL) {
    cache = table_new_hint(L->vm, 0, 16);
    ff_set(L, pf, pen, fs->k_color_cache, SLOT_COLOR_CACHE, tv_table(cache));
    ff_set(L, pf, pen, fs->k_color_cache_count, SLOT_COLOR_CACHE_COUNT, tv_int(0));
  } else if (cache != NULL) {
    int ready = ff_ready(pf, pen);
    cntv = ff_get_r(pf, pen, fs->k_color_cache_count, SLOT_COLOR_CACHE_COUNT, ready);
    if (!tv_is_num(cntv)) return 0;
  }
  if (!from_hex) {
    double number = tv_double(num);
    if (number != number) number = 0;
    double value = fmod(number, 4294967296.0);
    if (value < 0) value += 4294967296.0;
    double alpha = floor(value / 16777216.0);
    r = fmod(floor(value / 65536.0), 256.0);
    g = fmod(floor(value / 256.0), 256.0);
    b = fmod(value, 256.0);
    a = alpha > 0 ? alpha : 255;
  }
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
  if (ps < 0) ps = 0; else if (ps > 1) ps = 1;
  double pv = pen_bright / 100.0;
  if (pv < 0) pv = 0; else if (pv > 1) pv = 1;
  double h60 = ph / 60.0;
  double ii = floor(h60);
  double ff = h60 - ii;
  double p = pv * (1.0 - ps);
  double q = pv * (1.0 - (ps * ff));
  double t = pv * (1.0 - (ps * (1.0 - ff)));
  double rr, gg, bb;
  if (ii == 0) { rr = pv; gg = t; bb = p; }
  else if (ii == 1) { rr = q; gg = pv; bb = p; }
  else if (ii == 2) { rr = p; gg = pv; bb = t; }
  else if (ii == 3) { rr = p; gg = q; bb = pv; }
  else if (ii == 4) { rr = t; gg = p; bb = pv; }
  else { rr = pv; gg = p; bb = q; }
  int64_t pr = (int64_t)floor(rr * 255.0);
  int64_t pg = (int64_t)floor(gg * 255.0);
  int64_t pb = (int64_t)floor(bb * 255.0);
  int64_t dec_i = pr * 65536 + pg * 256 + pb;
  TValue cs = tv_table(table_new_hint(L->vm, 0, 7));
  Table *cst = vtable(cs);
  table_set(L, cst, tv_str(fs->k_color), tv_num(pen_color));
  table_set(L, cst, tv_str(fs->k_saturation), tv_num(pen_sat));
  table_set(L, cst, tv_str(fs->k_brightness), tv_num(pen_bright));
  table_set(L, cst, tv_str(fs->k_shade), tv_num(pen_shade));
  table_set(L, cst, tv_str(fs->k_r), tv_int(pr));
  table_set(L, cst, tv_str(fs->k_g), tv_int(pg));
  table_set(L, cst, tv_str(fs->k_b), tv_int(pb));
  TValue transp = (a == 255) ? tv_int(0) : tv_num(pen_transp);
  TValue dec = tv_int(dec_i);
  int pready = ff_ready(pf, pen);
  pen_set_color_fields(L, fs, pen, cs, transp, dec, color, pready);
  if (cache != NULL) {
    int ready = ff_ready(pf, pen);
    if (cntv.tt == TV_INT ? cntv.u.i >= 8192 : cntv.u.n >= 8192.0) {
      cache = table_new_hint(L->vm, 0, 16);
      ff_set_r(L, pf, pen, fs->k_color_cache, SLOT_COLOR_CACHE, tv_table(cache), &ready);
      cntv = tv_int(0);
    }
    ff_set_r(L, pf, pen, fs->k_color_cache_count, SLOT_COLOR_CACHE_COUNT,
             num_add(cntv, tv_int(1)), &ready);
    Table *e = table_new_hint(L->vm, 3, 0);
    e->array[0] = cs;
    e->array[1] = transp;
    e->array[2] = dec;
    e->gc.pad |= TABLE_GC_ARRAY;
    table_set(L, cache, color, tv_table(e));
  }
  return 1;
}

static int fast_set_pen_color(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  TValue color = nargs > 1 ? args[1] : tv_nil();
  if (color.tt != TV_NIL &&
      key_equal_fast(ff_get_r(pf, pen, fs->k_last_color, SLOT_LAST_COLOR, pready), color))
    return 0;
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  Table *cache = NULL;
  int cache_lookup = color.tt != TV_NIL &&
                     !(color.tt == TV_NUM && color.u.n != color.u.n);
  if (cache_lookup) {
    TValue cv = ff_get_r(pf, pen, fs->k_color_cache, SLOT_COLOR_CACHE, pready);
    if (cv.tt == TV_TABLE) {
      cache = vtable(cv);
      TValue ev = fast_pen_color_cache_get(cache, color);
      if (ev.tt == TV_TABLE) {
        Table *e = vtable(ev);
        if (__builtin_expect(e->asize >= 3 && e->meta.tt == TV_NIL, 1)) {
          pen_set_color_fields(L, fs, pen, e->array[0], e->array[1], e->array[2],
                               color, pready);
          return 0;
        }
        return fast_fallback(L, c, args, nargs);
      }
      if (ev.tt != TV_NIL) return fast_fallback(L, c, args, nargs);
    } else if (cv.tt != TV_NIL) {
      return fast_fallback(L, c, args, nargs);
    }
  }
  if (!fast_pen_color_slow(L, fs, pen, color, cache, cache_lookup))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_set_pen_size(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  TValue value = nargs > 1 ? args[1] : tv_nil();
  if (value.tt != TV_INT && value.tt != TV_NUM) value = fast_to_number_slow(value);
  else if (value.tt == TV_NUM && value.u.n != value.u.n) value = tv_int(0);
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
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  ff_set_r(L, pf, pen, fs->k_size, SLOT_SIZE, out, &pready);
  return 0;
}

static CClosure *make_method(lua_State *L, Table *config, TValue fsud, TValue fallback,
                             CFunc fn, const char *name) {
  CClosure *c = lua_new_cclosure(L->vm, fn, name, 3);
  c->up[0] = tv_table(config);
  c->up[1] = fsud;
  c->up[2] = fallback;
  c->fastcall = 2;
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

void lua_open_fast_targets(lua_State *L, Table *fast) {
  lua_register_field(L->vm, fast, "methods", fast_methods);
}
